import CoreFoundation
import CoreGraphics
import Darwin
import Foundation
import QuartzCore

/// 基于 macOS 底层窗口服务（SkyLight）的实时窗口移动直推桥接（仿照 JankyBorders / yabai 架构，SIP 开启态可用）
/// 核心职责：
/// 1. 启动时动态加载 SkyLight 符号，任意必需符号缺失时自动标记不可用并无感降级回公开 AppKit 通道，绝不崩溃；
/// 2. 创建一条与 AppKit 主连接完全隔离的独立 SkyLight 通知连接，并在高优后台 RunLoop 线程上泵取 WindowServer 端口事件，
///    绝不干扰 AppKit 主线程事件流；
/// 3. 收到目标受保护窗口原生移动推送（事件号 806）的同一微秒直查单窗最新坐标，并通过主连接原子事务直接搬运我方遮罩，
///    彻底绕开全桌面窗口表序列化与 AppKit 主线程 6~15ms 移动延迟；
/// 4. 严格只搬运我方进程自身创建的可见遮罩窗口，绝不修改第三方进程窗口状态。
public final class SkyLightWindowBridge: @unchecked Sendable {
    public static let shared = SkyLightWindowBridge()

    /// 活跃遮罩与受保护目标窗口的轻量路由绑定（纯值类型，供 806 实时回调在锁内微秒读取）
    public struct OverlayBinding: Equatable, Sendable {
        public let targetWindowID: CGWindowID
        public let overlayWindowID: UInt32
        public let panelMargin: CGFloat
        public let targetSize: CGSize

        public init(
            targetWindowID: CGWindowID,
            overlayWindowID: UInt32,
            panelMargin: CGFloat,
            targetSize: CGSize
        ) {
            self.targetWindowID = targetWindowID
            self.overlayWindowID = overlayWindowID
            self.panelMargin = panelMargin
            self.targetSize = targetSize
        }
    }

    /// 记录最近一次由底层通道直接完成搬运的精确结果，供主线程避免重复提交并校验是否发生位移
    public struct DirectMoveRecord: Equatable, Sendable {
        public let targetCGBounds: CGRect
        public let overlayCGOrigin: CGPoint
        public let timestamp: CFTimeInterval
    }

    // 源自 FelixKratz/JankyBorders (src/misc/extern.h) 与 koekeishiya/yabai (src/misc/extern.h) 核实的精确 C 签名
    private typealias SLSMainConnectionIDFunc = @convention(c) () -> Int32
    private typealias SLSNewConnectionFunc = @convention(c) (Int32, UnsafeMutablePointer<Int32>) -> CGError
    private typealias SLSReleaseConnectionFunc = @convention(c) (Int32) -> CGError
    private typealias SLSGetWindowBoundsFunc = @convention(c) (Int32, UInt32, UnsafeMutablePointer<CGRect>) -> CGError
    private typealias SLSRequestNotificationsForWindowsFunc = @convention(c) (Int32, UnsafeMutablePointer<UInt32>, Int32) -> CGError
    private typealias SLSRegisterConnectionNotifyProcFunc = @convention(c) (Int32, UnsafeMutableRawPointer, UInt32, UnsafeMutableRawPointer?) -> CGError
    private typealias SLSGetEventPortFunc = @convention(c) (Int32, UnsafeMutablePointer<mach_port_t>) -> CGError
    private typealias SLEventCreateNextEventFunc = @convention(c) (Int32) -> UnsafeMutableRawPointer?
    private typealias CFMachPortSetOptionsFunc = @convention(c) (CFMachPort, Int32) -> Void
    private typealias SLSTransactionCreateFunc = @convention(c) (Int32) -> UnsafeMutableRawPointer?
    private typealias SLSTransactionMoveWindowWithGroupFunc = @convention(c) (UnsafeMutableRawPointer, UInt32, CGPoint) -> CGError
    private typealias SLSTransactionCommitFunc = @convention(c) (UnsafeMutableRawPointer, Int32) -> CGError

    // yabai: void name(uint32_t type, void *data, size_t data_length, void *context, int cid)
    private typealias SLSConnectionNotifyCallback = @convention(c) (
        UInt32,
        UnsafeMutableRawPointer?,
        Int,
        UnsafeMutableRawPointer?,
        Int32
    ) -> Void

    private static let skyLightFrameworkPath = "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"
    private static let eventWindowMove: UInt32 = 806
    private static let eventWindowResize: UInt32 = 807

    private struct ResolvedSymbols {
        let mainConnectionID: Int32
        let getWindowBounds: SLSGetWindowBoundsFunc
        let transactionCreate: SLSTransactionCreateFunc
        let transactionMoveWindowWithGroup: SLSTransactionMoveWindowWithGroupFunc
        let transactionCommit: SLSTransactionCommitFunc

        // 独立通知推送事件泵所需符号（缺省时仍可保留单窗直查 + 原子直移加速能力）
        let newConnection: SLSNewConnectionFunc?
        let releaseConnection: SLSReleaseConnectionFunc?
        let requestNotifications: SLSRequestNotificationsForWindowsFunc?
        let registerConnectionNotifyProc: SLSRegisterConnectionNotifyProcFunc?
        let getEventPort: SLSGetEventPortFunc?
        let createNextEvent: SLEventCreateNextEventFunc?
        let setMachPortOptions: CFMachPortSetOptionsFunc?
    }

    private let symbols: ResolvedSymbols?
    private let lock = NSLock()
    private var isMonitoringActive = false
    private var notifyConnectionID: Int32 = 0
    private var hasStartedEventPumpThread = false
    private var hasLoggedFirstDirectMove = false
    private var bindingsByTargetWID: [CGWindowID: OverlayBinding] = [:]
    private var subscribedTargetWIDs: Set<CGWindowID> = []
    private var latestDirectMovesByTargetWID: [CGWindowID: DirectMoveRecord] = [:]
    private var onTargetWindowMovedOrResized: (@Sendable (CGWindowID, Bool) -> Void)?

    /// 底层窗口直推通道在当前系统版本上是否完整可用
    public var isAvailable: Bool { symbols != nil }

    private init() {
        self.symbols = Self.loadSymbols()
    }

    private static func loadSymbols() -> ResolvedSymbols? {
        guard let handle = dlopen(skyLightFrameworkPath, RTLD_LAZY) else {
            AppLogger.tracker.notice("未能加载底层窗口服务动态库，自动降级使用公开窗口追踪通道")
            return nil
        }

        func resolveRequired<T>(_ name: String, as type: T.Type) -> T? {
            guard let ptr = dlsym(handle, name) else {
                AppLogger.tracker.notice("缺少底层窗口服务核心符号 \(name, privacy: .public)，自动降级使用公开窗口追踪通道")
                return nil
            }
            return unsafeBitCast(ptr, to: T.self)
        }

        func resolveOptional<T>(_ name: String, as type: T.Type, from lib: UnsafeMutableRawPointer? = handle) -> T? {
            guard let ptr = dlsym(lib, name) else { return nil }
            return unsafeBitCast(ptr, to: T.self)
        }

        guard let mainConn = resolveRequired("SLSMainConnectionID", as: SLSMainConnectionIDFunc.self),
              let getBounds = resolveRequired("SLSGetWindowBounds", as: SLSGetWindowBoundsFunc.self),
              let txCreate = resolveRequired("SLSTransactionCreate", as: SLSTransactionCreateFunc.self),
              let txMove = resolveRequired("SLSTransactionMoveWindowWithGroup", as: SLSTransactionMoveWindowWithGroupFunc.self),
              let txCommit = resolveRequired("SLSTransactionCommit", as: SLSTransactionCommitFunc.self) else {
            return nil
        }

        let mainCID = mainConn()
        guard mainCID != 0 else {
            AppLogger.tracker.notice("底层窗口服务主连接号无效，自动降级使用公开窗口追踪通道")
            return nil
        }

        let cfHandle = dlopen(nil, RTLD_LAZY)
        let resolved = ResolvedSymbols(
            mainConnectionID: mainCID,
            getWindowBounds: getBounds,
            transactionCreate: txCreate,
            transactionMoveWindowWithGroup: txMove,
            transactionCommit: txCommit,
            newConnection: resolveOptional("SLSNewConnection", as: SLSNewConnectionFunc.self),
            releaseConnection: resolveOptional("SLSReleaseConnection", as: SLSReleaseConnectionFunc.self),
            requestNotifications: resolveOptional("SLSRequestNotificationsForWindows", as: SLSRequestNotificationsForWindowsFunc.self),
            registerConnectionNotifyProc: resolveOptional("SLSRegisterConnectionNotifyProc", as: SLSRegisterConnectionNotifyProcFunc.self),
            getEventPort: resolveOptional("SLSGetEventPort", as: SLSGetEventPortFunc.self),
            createNextEvent: resolveOptional("SLEventCreateNextEvent", as: SLEventCreateNextEventFunc.self),
            setMachPortOptions: resolveOptional("_CFMachPortSetOptions", as: CFMachPortSetOptionsFunc.self, from: cfHandle)
        )

        let supportsPushPump = resolved.newConnection != nil
            && resolved.requestNotifications != nil
            && resolved.registerConnectionNotifyProc != nil
            && resolved.getEventPort != nil
            && resolved.createNextEvent != nil
        AppLogger.tracker.notice(
            "底层窗口服务直推通道初始化成功: mainCID=\(mainCID, privacy: .public), pushPump=\(supportsPushPump, privacy: .public)"
        )
        return resolved
    }

    // MARK: - 生命周期与路由表管理

    /// 启用底层独立连接窗口移动/缩放实时推送事件泵
    public func startMonitoring(
        onTargetGeometryEvent: @escaping @Sendable (CGWindowID, Bool) -> Void
    ) {
        guard let symbols else { return }

        lock.lock()
        onTargetWindowMovedOrResized = onTargetGeometryEvent
        isMonitoringActive = true
        let shouldStartPump = !hasStartedEventPumpThread
        let currentTargets = Array(bindingsByTargetWID.keys)
        let existingNotifyCID = notifyConnectionID
        lock.unlock()

        if shouldStartPump {
            startIndependentNotifyPumpIfSupported(symbols: symbols)
        } else if existingNotifyCID != 0 && !currentTargets.isEmpty {
            subscribeWindowNotifications(for: currentTargets, notifyCID: existingNotifyCID, symbols: symbols)
        }
    }

    /// 停用底层实时监听（保留常驻后台阻塞事件泵但立即静音，防止反复拆建端口引发竞态）
    public func stopMonitoring() {
        lock.lock()
        isMonitoringActive = false
        onTargetWindowMovedOrResized = nil
        bindingsByTargetWID.removeAll()
        subscribedTargetWIDs.removeAll()
        latestDirectMovesByTargetWID.removeAll()
        lock.unlock()
    }

    /// 同步最新活跃可见且非编辑态的受保护窗口与遮罩绑定表，并按需刷新独立连接的窗口通知订阅列表
    public func updateBindings(_ bindings: [OverlayBinding]) {
        guard let symbols else { return }

        var nextMap: [CGWindowID: OverlayBinding] = [:]
        nextMap.reserveCapacity(bindings.count)
        for binding in bindings where binding.overlayWindowID > 0 {
            nextMap[binding.targetWindowID] = binding
        }
        let nextTargetSet = Set(nextMap.keys)

        lock.lock()
        bindingsByTargetWID = nextMap
        let active = isMonitoringActive
        let currentNotifyCID = notifyConnectionID
        let targetsChanged = (nextTargetSet != subscribedTargetWIDs)
        if targetsChanged {
            subscribedTargetWIDs = nextTargetSet
        }
        latestDirectMovesByTargetWID = latestDirectMovesByTargetWID.filter { nextTargetSet.contains($0.key) }
        lock.unlock()

        if active && currentNotifyCID != 0 && targetsChanged && !nextTargetSet.isEmpty {
            subscribeWindowNotifications(for: Array(nextTargetSet), notifyCID: currentNotifyCID, symbols: symbols)
        }
    }

    /// 微秒级直查单个窗口在系统窗口服务中的实时 CG 坐标（左上角原点，避免全桌面窗口表序列化）
    public func windowBoundsCG(for windowID: CGWindowID) -> CGRect? {
        guard let symbols, windowID > 0 else { return nil }
        var frame = CGRect.zero
        let err = symbols.getWindowBounds(symbols.mainConnectionID, windowID, &frame)
        guard err == .success, frame.width >= 1, frame.height >= 1 else {
            return nil
        }
        return frame
    }

    /// 读取指定目标窗口最近一次由 806 推送直接搬运完成的记录
    public func latestDirectMove(for targetWindowID: CGWindowID) -> DirectMoveRecord? {
        lock.lock()
        defer { lock.unlock() }
        return latestDirectMovesByTargetWID[targetWindowID]
    }

    /// 通过底层主连接原子事务亚毫秒直接搬运我方遮罩面板至指定 CG 左上角原点（绕过 AppKit setFrameOrigin 延迟）
    @discardableResult
    public func moveOverlayWindow(
        overlayWindowID: UInt32,
        toCGOrigin cgOrigin: CGPoint
    ) -> Bool {
        guard let symbols, overlayWindowID > 0 else { return false }
        guard let tx = symbols.transactionCreate(symbols.mainConnectionID) else {
            return false
        }
        let moveErr = symbols.transactionMoveWindowWithGroup(tx, overlayWindowID, cgOrigin)
        let commitErr = symbols.transactionCommit(tx, 0)
        Unmanaged<AnyObject>.fromOpaque(tx).release()
        return moveErr == .success && commitErr == .success
    }

    // MARK: - 独立连接高优后台推送事件泵（零干扰 AppKit 主线程）

    private func startIndependentNotifyPumpIfSupported(symbols: ResolvedSymbols) {
        guard let newConn = symbols.newConnection,
              let registerProc = symbols.registerConnectionNotifyProc,
              let getEventPort = symbols.getEventPort,
              symbols.createNextEvent != nil else {
            return
        }

        var cid: Int32 = 0
        let connErr = newConn(0, &cid)
        guard connErr == .success, cid != 0 else {
            AppLogger.tracker.notice("创建底层独立推送连接失败: err=\(connErr.rawValue, privacy: .public)，继续使用帧驱动直移")
            return
        }

        let notifyCallback: SLSConnectionNotifyCallback = { event, data, dataLength, context, _ in
            guard let context else { return }
            let bridge = Unmanaged<SkyLightWindowBridge>.fromOpaque(context).takeUnretainedValue()
            bridge.handleRawWindowNotification(event: event, data: data, dataLength: dataLength)
        }
        let rawCallback = unsafeBitCast(notifyCallback, to: UnsafeMutableRawPointer.self)
        let selfContext = Unmanaged.passUnretained(self).toOpaque()
        let moveErr = registerProc(cid, rawCallback, Self.eventWindowMove, selfContext)
        let resizeErr = registerProc(cid, rawCallback, Self.eventWindowResize, selfContext)

        var machPort: mach_port_t = 0
        let portErr = getEventPort(cid, &machPort)
        guard portErr == .success, machPort != 0 else {
            _ = symbols.releaseConnection?(cid)
            AppLogger.tracker.notice("获取底层独立推送事件端口失败: err=\(portErr.rawValue, privacy: .public)")
            return
        }

        lock.lock()
        notifyConnectionID = cid
        hasStartedEventPumpThread = true
        let initialTargets = Array(bindingsByTargetWID.keys)
        lock.unlock()

        AppLogger.tracker.notice(
            "底层独立推送事件泵已启动: notifyCID=\(cid, privacy: .public), moveErr=\(moveErr.rawValue, privacy: .public), resizeErr=\(resizeErr.rawValue, privacy: .public)"
        )

        if !initialTargets.isEmpty {
            subscribeWindowNotifications(for: initialTargets, notifyCID: cid, symbols: symbols)
        }

        let portToWatch = machPort
        let setOptions = symbols.setMachPortOptions
        let thread = Thread { [self] in
            var portContext = CFMachPortContext(
                version: 0,
                info: Unmanaged.passUnretained(self).toOpaque(),
                retain: nil,
                release: nil,
                copyDescription: nil
            )
            let machCallback: CFMachPortCallBack = { _, _, _, info in
                guard let info else { return }
                let bridge = Unmanaged<SkyLightWindowBridge>.fromOpaque(info).takeUnretainedValue()
                bridge.drainPendingNotifyEvents()
            }
            guard let cfMachPort = CFMachPortCreateWithPort(
                kCFAllocatorDefault,
                portToWatch,
                machCallback,
                &portContext,
                nil
            ) else {
                return
            }
            setOptions?(cfMachPort, 0x40)
            guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, cfMachPort, 0) else {
                return
            }
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .defaultMode)
            CFRunLoopRun()
        }
        thread.name = "com.tintpane.skylight.eventpump"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// 清空独立连接上的积压事件队列，驱动 SkyLight 在本高优线程即时派发 806/807 回调
    private func drainPendingNotifyEvents() {
        guard let createNextEvent = symbols?.createNextEvent else { return }
        lock.lock()
        let cid = notifyConnectionID
        lock.unlock()
        guard cid != 0 else { return }
        while let ev = createNextEvent(cid) {
            Unmanaged<AnyObject>.fromOpaque(ev).release()
        }
    }

    private func subscribeWindowNotifications(
        for targetWindowIDs: [CGWindowID],
        notifyCID: Int32,
        symbols: ResolvedSymbols
    ) {
        guard let requestNotifications = symbols.requestNotifications,
              notifyCID != 0,
              !targetWindowIDs.isEmpty else {
            return
        }
        var widList = targetWindowIDs.map { UInt32($0) }
        let err: CGError = widList.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return .failure }
            return requestNotifications(notifyCID, base, Int32(buffer.count))
        }
        AppLogger.tracker.info(
            "更新底层窗口移动订阅: count=\(targetWindowIDs.count, privacy: .public), err=\(err.rawValue, privacy: .public)"
        )
    }

    private func handleRawWindowNotification(
        event: UInt32,
        data: UnsafeMutableRawPointer?,
        dataLength: Int
    ) {
        guard let symbols,
              let data,
              dataLength >= MemoryLayout<UInt32>.size else {
            return
        }

        let movedWID = CGWindowID(data.loadUnaligned(as: UInt32.self))
        guard movedWID > 0 else { return }

        lock.lock()
        let active = isMonitoringActive
        let binding = bindingsByTargetWID[movedWID]
        let callback = onTargetWindowMovedOrResized
        lock.unlock()

        guard active, let binding else { return }

        if event == Self.eventWindowResize {
            callback?(movedWID, true)
            return
        }

        guard event == Self.eventWindowMove else { return }

        var targetBounds = CGRect.zero
        let boundsErr = symbols.getWindowBounds(symbols.mainConnectionID, movedWID, &targetBounds)
        guard boundsErr == .success, targetBounds.width >= 1, targetBounds.height >= 1 else {
            return
        }

        // 若检测到窗口宽高发生变化，属于缩放而非纯平移，交给主线程完整重绘而不盲移旧尺寸遮罩
        let isResizing = abs(targetBounds.width - binding.targetSize.width) >= 0.5
            || abs(targetBounds.height - binding.targetSize.height) >= 0.5
        if isResizing {
            callback?(movedWID, true)
            return
        }

        let overlayOrigin = CGPoint(
            x: targetBounds.origin.x - binding.panelMargin,
            y: targetBounds.origin.y - binding.panelMargin
        )

        guard let tx = symbols.transactionCreate(symbols.mainConnectionID) else {
            callback?(movedWID, false)
            return
        }
        let moveErr = symbols.transactionMoveWindowWithGroup(tx, binding.overlayWindowID, overlayOrigin)
        let commitErr = symbols.transactionCommit(tx, 0)
        Unmanaged<AnyObject>.fromOpaque(tx).release()

        if moveErr == .success && commitErr == .success {
            let now = CACurrentMediaTime()
            lock.lock()
            latestDirectMovesByTargetWID[movedWID] = DirectMoveRecord(
                targetCGBounds: targetBounds,
                overlayCGOrigin: overlayOrigin,
                timestamp: now
            )
            let shouldLogFirst = !hasLoggedFirstDirectMove
            if shouldLogFirst {
                hasLoggedFirstDirectMove = true
            }
            lock.unlock()

            if shouldLogFirst {
                AppLogger.tracker.notice(
                    "底层独立推送首帧搬运成功: targetWID=\(movedWID, privacy: .public), overlayWID=\(binding.overlayWindowID, privacy: .public)"
                )
            }
        }

        callback?(movedWID, false)
    }
}
