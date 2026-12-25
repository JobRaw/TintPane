import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import Observation
import QuartzCore

/// 零屏幕录制权限窗口追踪引擎
/// 整合进程生命周期监听、辅助功能窗口/标题事件、主副窗稳定记忆、多屏遮挡与拖拽实时跟手采样
@MainActor
@Observable
public final class WindowTracker {
    /// 当前全部命中防窥规则且处于活跃桌面可见的窗口快照列表
    public private(set) var trackedWindows: [TrackedWindowInfo] = []
    /// 追踪引擎是否处于运行状态
    public private(set) var isRunning: Bool = false

    /// 命中窗口快照发生变化时触发（供遮罩对象池与防窥状态机订阅）
    @ObservationIgnored
    public var onWindowsUpdated: (([TrackedWindowInfo]) -> Void)?
    /// 纯平移跟手直通回调（仅窗口坐标平移且尺寸/遮挡/成员均未变化时，绕过全量重算直接同步遮罩原点并即时提交）
    @ObservationIgnored
    public var onFastOriginSync: (([CGWindowID: CGRect]) -> Void)?
    /// 左键按下命中失焦或非顶层受保护窗可见区时 0ms 触发，供协调器提前抬升遮罩防激活首帧闪白
    @ObservationIgnored
    public var onWillFocusWindowByClick: ((CGWindowID, Int) -> Void)?
    /// 左键按下落在所有当前前台受保护窗之外（准备切去其他应用）时 0ms 触发，供协调器提前将遮罩沉入物理夹层
    @ObservationIgnored
    public var onWillFocusOtherAppByClick: (() -> Void)?
    /// 最新一帧系统全部在屏窗口的从前到后真实 Z 轴编号映射（供遮罩对象池 O(1) 校验物理夹层是否偏离）
    @ObservationIgnored
    public private(set) var latestSystemZOrderByWindowID: [CGWindowID: Int] = [:]
    /// 最新一帧系统全部在屏窗口从前到后有序编号列表
    @ObservationIgnored
    public private(set) var latestFrontToBackWindowIDs: [CGWindowID] = []
    /// 系统即将休眠/熄屏（true）或唤醒/亮屏恢复（false）时触发
    @ObservationIgnored
    public var onSystemSleepStateChanged: ((Bool) -> Void)?
    /// 查询系统辅助功能接口返回无权限错误时触发（零常驻轮询感知权限被撤销）
    @ObservationIgnored
    public var onAccessibilityErrorDetected: (() -> Void)?
    /// 提供本应用自身遮罩窗口编号集合，供遮挡计算精准排除遮罩面板但保留偏好设置窗扣空
    @ObservationIgnored
    public var excludedOcclusionWindowIDsProvider: (() -> Set<CGWindowID>)?

    /// 过滤极小气泡、提示条、右键菜单与迷你悬浮工具的最小窗口边长阈值（pt）
    private static let minimumWindowDimension: CGFloat = 80

    /// 动态解析系统窗口编号映射符号，避免硬链接风险；不可用时自动降级几何匹配兜底
    private typealias AXGetWindowFunction = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    @ObservationIgnored
    private static let axGetWindowSymbol: AXGetWindowFunction? = {
        guard let handle = dlopen(nil, RTLD_LAZY),
              let sym = dlsym(handle, "_AXUIElementGetWindow") else {
            return nil
        }
        return unsafeBitCast(sym, to: AXGetWindowFunction.self)
    }()

    @ObservationIgnored
    private let configStore: ConfigStore
    @ObservationIgnored
    private let ruleMatcher = BrowserRuleMatcher()
    @ObservationIgnored
    private let syncEngine = DisplaySyncEngine()

    /// 已挂载监听的受保护运行进程轻量缓存（避免每次快照遍历全系统近 200 个进程向 launchservicesd 发同步 XPC）
    private struct RunningTargetAppInfo {
        let pid: pid_t
        let bundleIdentifier: String
        let appName: String
        let app: NSRunningApplication
    }

    /// 每个目标进程的辅助功能观察者
    @ObservationIgnored
    private var observersByPID: [pid_t: AXObserver] = [:]
    /// 受保护运行进程轻量缓存表（仅在应用启停、规则变更或新进程抢捕时维护，平时只有 2~3 条）
    @ObservationIgnored
    private var targetAppsByPID: [pid_t: RunningTargetAppInfo] = [:]
    /// 已在全量快照中检阅过且本轮无需盖罩（如 Chrome 工作标签页或非标准透明辅助窗）的在屏窗口集合
    /// 防止脉冲期内快轨把已知未命中窗口反复误当成“新冒出窗口”每秒 25 次触发全量跨进程查询；窗口一旦离屏即自动移除
    @ObservationIgnored
    private var inspectedUnmatchedOnScreenWindowIDs: Set<CGWindowID> = []
    /// 浏览器后台轻量标题比对缓存（标题无变化时不唤醒刷新引擎、不跑全量快照）
    @ObservationIgnored
    private var lastBrowserTitleFingerprintByPID: [pid_t: [String]] = [:]
    /// 已核验标准业务窗口资格缓存（避免每次全量快照重复跨进程查询子角色与关闭按钮）
    private struct VerifiedWindowKind {
        let isEligible: Bool
        let isStandardWindow: Bool
    }

    /// 鼠标按下命中左上角最小化按钮时暂存的目标信息（松手确认命中后零延迟收起遮罩）
    private struct ArmedMinimizeButton {
        let windowID: CGWindowID
        let buttonAppKitFrame: CGRect
    }

    /// 跨最小化/切空间持久保留的整应用窗口元数据（进程退出前不清理，供还原首帧 0ms 零 AX 复活盖罩）
    private struct RememberedWholeAppWindowMeta {
        let ownerPID: pid_t
        let bundleIdentifier: String
        let appName: String
        let isMainWindow: Bool
        let isStandardWindow: Bool
        let matchedRuleID: UUID
        let matchedRuleName: String
    }

    /// 单窗左键平移拖拽时的硬件光标同步预测态（抵消跨进程合成管线延迟，撞墙或停手瞬时归零不越界）
    private struct DragTranslationState {
        let windowID: CGWindowID
        var lastRealOrigin: CGPoint
        var lastMouseLocation: CGPoint
        var lastSampleTime: CFTimeInterval
        var consecutiveFollowFrames: Int
        var smoothedVelocity: CGVector
        var lastPredictedOffset: CGVector
    }

    /// 拖拽前瞻补偿时间（秒）：抵消“窗口表读取 → 坐标提交 → 合成器下帧上屏”约 2 帧管线延迟，保守设 30ms 防过冲
    private static let dragPredictionLeadSeconds: CGFloat = 0.030
    /// 单轴最大预测补偿上限（pt），防止极端速度下出现明显越界
    private static let dragPredictionMaxOffset: CGFloat = 88.0

    /// 已挂载窗口级通知的窗口元素集合，避免重复注册
    @ObservationIgnored
    private var observedWindowsByPID: [pid_t: Set<AXUIElement>] = [:]
    /// 整应用模式主窗口编号稳定记忆表（防止微信主窗最小化或弹出大图预览窗时副窗夺走主窗身份）
    @ObservationIgnored
    private var rememberedMainWindowIDByPID: [pid_t: CGWindowID] = [:]
    /// 整应用已认证窗口元数据记忆表（跨越最小化与空间切换，支持还原首帧 0ms 直接复活）
    @ObservationIgnored
    private var rememberedWholeAppWindowMetaByID: [CGWindowID: RememberedWholeAppWindowMeta] = [:]
    /// 最小化按钮中心相对于窗口左上角 (minX, maxY) 的稳定偏移缓存（彻底免疫拖动后 Qt 按钮绝对坐标滞后偏移）
    @ObservationIgnored
    private var cachedMinimizeButtonOffsetByWindowID: [CGWindowID: CGSize] = [:]
    /// 窗口静态业务资格缓存（窗口消失后自动回收，冷启动属性未就绪时绝不缓存拒绝结果）
    @ObservationIgnored
    private var verifiedWindowKindByID: [CGWindowID: VerifiedWindowKind] = [:]
    /// 正在执行最小化动画的窗口预隐藏截止时间（防止窗口飞进程序坞时遮罩僵在原地）
    @ObservationIgnored
    private var pendingMinimizingWindows: [CGWindowID: CFTimeInterval] = [:]
    /// 已确认为非受保护目标的运行进程缓存，供快轨在毫秒级抢捕刚冷启动的目标新进程
    @ObservationIgnored
    private var knownNonTargetPIDs: Set<pid_t> = []

    @ObservationIgnored
    private var workspaceObservers: [NSObjectProtocol] = []
    @ObservationIgnored
    private var dragEventMonitor: Any?
    @ObservationIgnored
    private var localDragEventMonitor: Any?
    @ObservationIgnored
    private var browserFallbackTask: Task<Void, Never>?
    @ObservationIgnored
    private var wakeRecoveryTask: Task<Void, Never>?
    @ObservationIgnored
    private var isDraggingMouse = false
    @ObservationIgnored
    private var dragCandidateWindowID: CGWindowID?
    @ObservationIgnored
    private var dragTranslationState: DragTranslationState?
    @ObservationIgnored
    private var lastDragGeometryChangeTime: CFTimeInterval = 0
    @ObservationIgnored
    private var armedMinimizeButton: ArmedMinimizeButton?
    /// 脉冲与拖拽期内全量核验节流时间戳，既毫秒级捕获新窗现身又防止高频跨进程阻塞
    @ObservationIgnored
    private var lastPulseFullSyncTime: CFTimeInterval = 0
    /// 记录上次命中摘要，确保仅在窗口集合或规则命中变化时记录日志，杜绝帧循环刷屏
    @ObservationIgnored
    private var lastLoggedWindowSummary: [String] = []

    public init(configStore: ConfigStore) {
        self.configStore = configStore
        syncEngine.onFrameTick = { [weak self] mode, requestedFullSync in
            self?.handleFrameTick(mode: mode, requestedFullSync: requestedFullSync)
        }
        syncEngine.onScreenParametersChanged = { [weak self] in
            self?.syncEngine.requestOneShotSync()
        }
    }

    // MARK: - 生命周期控制

    /// 启动窗口追踪（需先具备系统“辅助功能”授权且总开关开启）
    public func start() {
        guard !isRunning else { return }
        guard AXIsProcessTrusted() else {
            AppLogger.tracker.notice("尚未获得辅助功能权限，跳过启动窗口追踪")
            return
        }

        isRunning = true
        syncEngine.start()
        subscribeWorkspaceNotifications()
        installDragMonitor()
        reconcileTargetObservers()
        updateBrowserFallbackPolling()
        performSyncSnapshot()
        AppLogger.tracker.notice("窗口追踪引擎已启动")
    }

    /// 停止追踪并彻底释放全部系统观察者与缓存
    public func stop() {
        guard isRunning else { return }
        isRunning = false
        isDraggingMouse = false
        dragCandidateWindowID = nil
        dragTranslationState = nil
        lastDragGeometryChangeTime = 0
        armedMinimizeButton = nil
        lastPulseFullSyncTime = 0

        browserFallbackTask?.cancel()
        browserFallbackTask = nil
        wakeRecoveryTask?.cancel()
        wakeRecoveryTask = nil

        if let monitor = dragEventMonitor {
            NSEvent.removeMonitor(monitor)
            dragEventMonitor = nil
        }
        if let localMonitor = localDragEventMonitor {
            NSEvent.removeMonitor(localMonitor)
            localDragEventMonitor = nil
        }

        let center = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            center.removeObserver(observer)
        }
        workspaceObservers.removeAll()

        detachAllProcessObservers()
        syncEngine.stop()
        ruleMatcher.invalidateAll()
        targetAppsByPID.removeAll()
        inspectedUnmatchedOnScreenWindowIDs.removeAll()
        lastBrowserTitleFingerprintByPID.removeAll()
        rememberedMainWindowIDByPID.removeAll()
        rememberedWholeAppWindowMetaByID.removeAll()
        cachedMinimizeButtonOffsetByWindowID.removeAll()
        verifiedWindowKindByID.removeAll()
        pendingMinimizingWindows.removeAll()
        knownNonTargetPIDs.removeAll()
        latestSystemZOrderByWindowID.removeAll()
        latestFrontToBackWindowIDs.removeAll()
        lastLoggedWindowSummary.removeAll()

        if !trackedWindows.isEmpty {
            trackedWindows = []
            onWindowsUpdated?([])
        }
        AppLogger.tracker.notice("窗口追踪引擎已停止")
    }

    /// 配置规则变更后重新对齐监听的目标进程并立即刷新快照
    public func reloadConfiguration() {
        guard isRunning else { return }
        ruleMatcher.invalidateAll()
        inspectedUnmatchedOnScreenWindowIDs.removeAll()
        lastBrowserTitleFingerprintByPID.removeAll()
        rememberedWholeAppWindowMetaByID.removeAll()
        verifiedWindowKindByID.removeAll()
        knownNonTargetPIDs.removeAll()
        reconcileTargetObservers()
        updateBrowserFallbackPolling()
        syncEngine.requestOneShotSync()
    }

    /// 供外部请求轻量几何校准（如拖动本应用偏好设置窗时，避免误触发跨进程全量重扫）
    public func requestFastGeometryRefresh() {
        guard isRunning else { return }
        if !syncEngine.isContinuousTrackingActive {
            _ = performFastGeometrySync(isDragTrackingTick: false, leftButtonDown: false)
        }
    }

    /// 供外部请求立即合帧刷新一次窗口状态（可选启动短时按帧动态脉冲确保动画收尾）
    public func requestRefresh(withSettledFollowUp: Bool = false) {
        guard isRunning else { return }
        syncEngine.requestOneShotSync()
        if withSettledFollowUp {
            syncEngine.triggerPulse(durationMs: 320)
        }
    }

    /// 供关键交互（如启用规则后立刻进入清晰区框选）同步刷新一次最新窗口快照
    public func refreshImmediately() {
        guard isRunning else { return }
        reconcileTargetObservers()
        updateBrowserFallbackPolling()
        performSyncSnapshot()
    }

    // MARK: - 系统进程与空间通知订阅

    private func subscribeWorkspaceNotifications() {
        let center = NSWorkspace.shared.notificationCenter
        let names: [NSNotification.Name] = [
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didHideApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification,
            NSWorkspace.activeSpaceDidChangeNotification,
            NSWorkspace.willSleepNotification,
            NSWorkspace.didWakeNotification,
            NSWorkspace.screensDidSleepNotification,
            NSWorkspace.screensDidWakeNotification
        ]

        for name in names {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                let notifName = notification.name
                let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                let appPID = app?.processIdentifier
                let appBundleID = app?.bundleIdentifier
                MainActor.assumeIsolated {
                    self?.handleWorkspaceNotification(
                        name: notifName,
                        app: app,
                        appPID: appPID,
                        appBundleID: appBundleID
                    )
                }
            }
            workspaceObservers.append(token)
        }
    }

    private func handleWorkspaceNotification(
        name: NSNotification.Name,
        app: NSRunningApplication?,
        appPID: pid_t?,
        appBundleID: String?
    ) {
        guard isRunning else { return }
        switch name {
        case NSWorkspace.didLaunchApplicationNotification:
            // 仅当新启动的进程命中受保护规则时才挂载观察者并同步，忽略海量系统后台 XPC 助手进程启停
            if let bid = appBundleID {
                guard configStore.activeTargetBundleIdentifiers.contains(bid) else {
                    if let pid = appPID {
                        knownNonTargetPIDs.insert(pid)
                    }
                    return
                }
                if let app, let pid = appPID, !app.isTerminated {
                    knownNonTargetPIDs.remove(pid)
                    targetAppsByPID[pid] = RunningTargetAppInfo(
                        pid: pid,
                        bundleIdentifier: bid,
                        appName: app.localizedName ?? bid,
                        app: app
                    )
                    if observersByPID[pid] == nil {
                        attachObserver(for: app)
                    }
                    updateBrowserFallbackPolling()
                    syncEngine.requestOneShotSync()
                    syncEngine.triggerPulse(durationMs: 450)
                    return
                }
            }
            reconcileTargetObservers()
            updateBrowserFallbackPolling()
            syncEngine.requestOneShotSync()

        case NSWorkspace.didTerminateApplicationNotification:
            if let pid = appPID {
                let wasTarget = (observersByPID[pid] != nil) || (targetAppsByPID[pid] != nil)
                detachObserver(for: pid)
                targetAppsByPID.removeValue(forKey: pid)
                lastBrowserTitleFingerprintByPID.removeValue(forKey: pid)
                rememberedMainWindowIDByPID.removeValue(forKey: pid)
                let staleWindowIDs = Set(
                    rememberedWholeAppWindowMetaByID
                        .filter { $0.value.ownerPID == pid }
                        .map(\.key)
                )
                for wid in staleWindowIDs {
                    rememberedWholeAppWindowMetaByID.removeValue(forKey: wid)
                    cachedMinimizeButtonOffsetByWindowID.removeValue(forKey: wid)
                    inspectedUnmatchedOnScreenWindowIDs.remove(wid)
                }
                knownNonTargetPIDs.remove(pid)
                OcclusionCalculator.invalidatePIDCache(for: pid)
                if wasTarget {
                    updateBrowserFallbackPolling()
                    syncEngine.requestOneShotSync()
                }
            }

        case NSWorkspace.didActivateApplicationNotification,
             NSWorkspace.didHideApplicationNotification,
             NSWorkspace.didUnhideApplicationNotification,
             NSWorkspace.activeSpaceDidChangeNotification:
            // 用 650ms 轻量按帧动态脉冲替代单一盲等，第一时间捕获还原/切空间窗口并消除白屏裸露
            syncEngine.requestOneShotSync()
            syncEngine.triggerPulse(durationMs: 650)

        case NSWorkspace.willSleepNotification,
             NSWorkspace.screensDidSleepNotification:
            wakeRecoveryTask?.cancel()
            wakeRecoveryTask = nil
            AppLogger.tracker.notice("检测到系统休眠或显示器熄屏，暂挂临时交互态")
            onSystemSleepStateChanged?(true)

        case NSWorkspace.didWakeNotification,
             NSWorkspace.screensDidWakeNotification:
            AppLogger.tracker.notice("检测到系统唤醒或显示器亮屏，延迟校准双屏坐标与窗口观察者")
            wakeRecoveryTask?.cancel()
            wakeRecoveryTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(450))
                } catch {
                    return
                }
                guard let self, self.isRunning else { return }
                self.onSystemSleepStateChanged?(false)
                self.reconcileTargetObservers()
                self.updateBrowserFallbackPolling()
                self.syncEngine.requestOneShotSync()
            }

        default:
            break
        }
    }

    // MARK: - 拖拽活跃期零跨进程快轨、光标同步预测与最小化/程序坞预判

    private func installDragMonitor() {
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
        if dragEventMonitor == nil {
            dragEventMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
                let eventType = event.type
                // 全局鼠标事件无所属窗口，event.locationInWindow 即为按下/松手那一微秒固化的精确 AppKit 全局坐标，
                // 彻底避免异步切回主线程后再读 NSEvent.mouseLocation 时光标已被快速甩离按钮导致漏判
                let eventLocation = event.locationInWindow
                let isCommandDown = event.modifierFlags.contains(.command)
                Task { @MainActor [weak self] in
                    self?.handleGlobalDragEvent(
                        eventType,
                        location: eventLocation,
                        isCommandDown: isCommandDown
                    )
                }
            }
        }
        if localDragEventMonitor == nil {
            localDragEventMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
                let eventLocation = event.window?.convertPoint(toScreen: event.locationInWindow)
                    ?? NSEvent.mouseLocation
                self?.handleGlobalDragEvent(
                    event.type,
                    location: eventLocation,
                    isCommandDown: event.modifierFlags.contains(.command)
                )
                return event
            }
        }
    }

    private func handleGlobalDragEvent(
        _ type: NSEvent.EventType,
        location: CGPoint,
        isCommandDown: Bool
    ) {
        guard isRunning else { return }
        let hasActiveRules = !configStore.activeTargetBundleIdentifiers.isEmpty

        switch type {
        case .leftMouseDown:
            guard hasActiveRules else { return }
            // 检测是否按下某受保护窗口左上角最小化按钮，准备松手零延迟收起遮罩
            armedMinimizeButton = probeMinimizeButtonIfHit(at: location)
            dragTranslationState = nil

            if !trackedWindows.isEmpty {
                // 记录光标按下的最靠前可见受保护窗口，供平移直通快道做硬件光标同步补偿
                let hitWindow = trackedWindows
                    .filter { $0.containsVisiblePoint(location) }
                    .min(by: { $0.zOrderIndex < $1.zOrderIndex })
                dragCandidateWindowID = hitWindow?.windowID

                // 动态物理真夹层双向 0ms 预切换（忽略按住 Command 后台拖窗及即将点击最小化按钮）
                if !isCommandDown && armedMinimizeButton == nil {
                    if let hitWindow {
                        // 点中失焦或正被上层压盖的受保护窗可见区域：抢在系统提拔前 0ms 预抬升，杜绝唤醒首帧闪白
                        if !hitWindow.isAppActive || hitWindow.occlusions.contains(where: \.needsMaskCutout) {
                            onWillFocusWindowByClick?(hitWindow.windowID, hitWindow.layer)
                        }
                    } else if trackedWindows.contains(where: \.isAppActive) {
                        // 点在所有受保护窗之外（准备切去企业微信/IDE等其他应用）：0ms 预先将原前台遮罩沉入物理夹层
                        onWillFocusOtherAppByClick?()
                    }
                }

                lastDragGeometryChangeTime = CACurrentMediaTime()
                // 仅当屏幕确有可见受保护窗口时开启高速跟手快轨；持续无窗口位移时自动降频为低功耗守望探针
                if !isDraggingMouse {
                    isDraggingMouse = true
                    syncEngine.setContinuousTracking(true)
                } else {
                    syncEngine.setDragLowPowerProbe(false)
                }
            } else {
                dragCandidateWindowID = nil
                if isLocationInDockZone(location) {
                    syncEngine.triggerPulse(durationMs: 900)
                } else {
                    syncEngine.requestOneShotSync()
                }
            }

        case .leftMouseDragged:
            guard hasActiveRules, !trackedWindows.isEmpty else { return }
            if !isDraggingMouse {
                isDraggingMouse = true
                lastDragGeometryChangeTime = CACurrentMediaTime()
                syncEngine.setContinuousTracking(true)
            }

        case .leftMouseUp:
            // 1. 若松手确认点中最小化按钮（采用松手瞬间固化坐标并贴合系统交通灯边缘容差），0ms 立即预隐藏该窗口遮罩
            if let armed = armedMinimizeButton {
                armedMinimizeButton = nil
                if armed.buttonAppKitFrame.insetBy(dx: -8, dy: -8).contains(location) {
                    markWindowPendingMinimize(armed.windowID, graceSeconds: 0.72)
                    syncEngine.triggerPulse(durationMs: 750)
                }
            }

            // 2. 若点击落在程序坞边缘区域（还原或冷启动受保护应用），解除旧的最小化预隐藏宽限并启动 950ms 动态脉冲首帧盖罩
            if hasActiveRules && isLocationInDockZone(location) {
                pendingMinimizingWindows.removeAll()
                syncEngine.triggerPulse(durationMs: 950)
            }

            let hadPredictedOffset = dragTranslationState != nil
            dragCandidateWindowID = nil
            dragTranslationState = nil

            if isDraggingMouse {
                isDraggingMouse = false
                syncEngine.setContinuousTracking(false)
                if hadPredictedOffset {
                    // 松手瞬间立刻归位至 100% 精确的系统真实坐标，杜绝任何微像素残留偏移
                    _ = performFastGeometrySync(
                        isDragTrackingTick: false,
                        leftButtonDown: false,
                        forceSyncAllOrigins: true
                    )
                }
            } else if hasActiveRules {
                syncEngine.requestOneShotSync()
            }

        default:
            break
        }
    }

    /// 命中受保护窗口左上角交通灯区域时，优先采用相对窗口左上角的稳定偏移计算最小化按钮矩形
    /// 彻底规避微信等 Qt 应用拖动窗口后子按钮绝对 AX 坐标滞后导致的第一次点击漏判
    private func probeMinimizeButtonIfHit(at mouseAppKit: CGPoint) -> ArmedMinimizeButton? {
        let target = trackedWindows
            .filter { $0.containsVisiblePoint(mouseAppKit) }
            .min(by: { $0.zOrderIndex < $1.zOrderIndex })

        guard let target else { return nil }
        let localX = mouseAppKit.x - target.appKitFrame.minX
        let distFromTop = target.appKitFrame.maxY - mouseAppKit.y
        guard localX >= 0, localX <= 96, distFromTop >= 0, distFromTop <= 42 else {
            return nil
        }

        // 1. 优先命中已缓存的相对左上角偏移（0ms、零跨进程 IPC 且 100% 免疫拖动坐标漂移）
        if let offset = cachedMinimizeButtonOffsetByWindowID[target.windowID] {
            let center = CGPoint(
                x: target.appKitFrame.minX + offset.width,
                y: target.appKitFrame.maxY - offset.height
            )
            let rect = CGRect(x: center.x - 8, y: center.y - 8, width: 16, height: 16)
            if rect.insetBy(dx: -4, dy: -4).contains(mouseAppKit) {
                return ArmedMinimizeButton(windowID: target.windowID, buttonAppKitFrame: rect)
            }
            return nil
        }

        // 2. 首次探测时通过“按钮 CG 坐标 - 窗口 AX 坐标”求相对偏移，完美抵消整体坐标滞后
        let axApp = AXUIElementCreateApplication(target.ownerPID)
        let axWindows = fetchAXWindows(for: axApp)
        for axWin in axWindows {
            guard let wid = fastResolveAXWindowID(axWin), wid == target.windowID else { continue }
            if let minBtn = fetchSingleAXElement(from: axWin, attribute: kAXMinimizeButtonAttribute as CFString),
               let btnCGFrame = readAXWindowFrame(from: minBtn),
               btnCGFrame.width >= 6, btnCGFrame.height >= 6 {
                let referenceOrigin = readAXWindowFrame(from: axWin)?.origin ?? target.cgFrame.origin
                let dx = btnCGFrame.midX - referenceOrigin.x
                let dyDown = btnCGFrame.midY - referenceOrigin.y
                if dx >= 16, dx <= 72, dyDown >= 4, dyDown <= 34 {
                    cachedMinimizeButtonOffsetByWindowID[wid] = CGSize(width: dx, height: dyDown)
                    let center = CGPoint(
                        x: target.appKitFrame.minX + dx,
                        y: target.appKitFrame.maxY - dyDown
                    )
                    let w = max(14, btnCGFrame.width)
                    let h = max(14, btnCGFrame.height)
                    let rect = CGRect(x: center.x - w / 2, y: center.y - h / 2, width: w, height: h)
                    if rect.insetBy(dx: -4, dy: -4).contains(mouseAppKit) {
                        return ArmedMinimizeButton(windowID: wid, buttonAppKitFrame: rect)
                    }
                    return nil
                }
            }
            break
        }

        // 3. 标准业务窗交通灯热区兜底（macOS 标准黄灯中心约位于左上角 +34pt, 距顶 14pt）
        let fallbackRect = CGRect(
            x: target.appKitFrame.minX + 26,
            y: target.appKitFrame.maxY - 22,
            width: 16,
            height: 16
        )
        if fallbackRect.insetBy(dx: -4, dy: -4).contains(mouseAppKit) {
            return ArmedMinimizeButton(windowID: target.windowID, buttonAppKitFrame: fallbackRect)
        }
        return nil
    }

    private func isLocationInDockZone(_ point: CGPoint) -> Bool {
        let edgeMargin: CGFloat = 96
        for screen in NSScreen.screens {
            let f = screen.frame
            guard f.contains(point) else { continue }
            if point.y - f.minY <= edgeMargin
                || point.x - f.minX <= edgeMargin
                || f.maxX - point.x <= edgeMargin {
                return true
            }
        }
        return false
    }

    private func markWindowPendingMinimize(_ windowID: CGWindowID, graceSeconds: CFTimeInterval) {
        pendingMinimizingWindows[windowID] = CACurrentMediaTime() + graceSeconds
        if trackedWindows.contains(where: { $0.windowID == windowID }) {
            let filtered = trackedWindows.filter { $0.windowID != windowID }
            publishSnapshots(filtered)
        }
    }

    private func fastResolveAXWindowID(_ axWindow: AXUIElement) -> CGWindowID? {
        guard let fn = Self.axGetWindowSymbol else { return nil }
        var wid: CGWindowID = 0
        return (fn(axWindow, &wid) == .success && wid != 0) ? wid : nil
    }

    // MARK: - 后台浏览器标签页标题防漏兜底（1.5s 极轻标题指纹比对，无变化零唤醒）

    private func updateBrowserFallbackPolling() {
        let activeBrowserBundleIDs = Set(
            configStore.rules
                .filter { $0.isEnabled && $0.triggerMode == .browserKeywords }
                .map(\.bundleIdentifier)
        )

        let hasRunningTargetBrowser = targetAppsByPID.values.contains { info in
            activeBrowserBundleIDs.contains(info.bundleIdentifier) && !info.app.isTerminated
        }

        if hasRunningTargetBrowser {
            guard browserFallbackTask == nil else { return }
            browserFallbackTask = Task { [weak self] in
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: .milliseconds(1500))
                    } catch {
                        break
                    }
                    guard let self, self.isRunning else { break }
                    self.pollBrowserTitlesLightweight()
                }
            }
        } else {
            browserFallbackTask?.cancel()
            browserFallbackTask = nil
            lastBrowserTitleFingerprintByPID.removeAll()
        }
    }

    /// 极轻浏览器标题指纹探测：仅读取目标浏览器的窗口标题字符串，若与上次完全一致则不唤醒刷新引擎、不跑全量快照
    private func pollBrowserTitlesLightweight() {
        guard configStore.globalSettings.isGlobalEnabled else { return }
        let activeBrowserBundleIDs = Set(
            configStore.rules
                .filter { $0.isEnabled && $0.triggerMode == .browserKeywords }
                .map(\.bundleIdentifier)
        )
        guard !activeBrowserBundleIDs.isEmpty else { return }

        var anyBrowserChanged = false
        for info in targetAppsByPID.values where activeBrowserBundleIDs.contains(info.bundleIdentifier) {
            guard !info.app.isTerminated else { continue }
            if info.app.isHidden {
                if let prev = lastBrowserTitleFingerprintByPID[info.pid], !prev.isEmpty {
                    lastBrowserTitleFingerprintByPID[info.pid] = []
                    anyBrowserChanged = true
                }
                continue
            }

            let axApp = AXUIElementCreateApplication(info.pid)
            let axWindows = fetchAXWindows(for: axApp)
            var titles: [String] = []
            titles.reserveCapacity(axWindows.count)
            for axWin in axWindows {
                if let title = readStringAttribute(from: axWin, attribute: kAXTitleAttribute as CFString) {
                    titles.append(title)
                }
            }

            if let previous = lastBrowserTitleFingerprintByPID[info.pid] {
                if previous != titles {
                    lastBrowserTitleFingerprintByPID[info.pid] = titles
                    anyBrowserChanged = true
                }
            } else {
                // 首次建立基线不重复触发全量快照（启动时已由主同步完成）
                lastBrowserTitleFingerprintByPID[info.pid] = titles
            }
        }

        if anyBrowserChanged {
            syncEngine.requestOneShotSync()
        }
    }

    // MARK: - 辅助功能进程与窗口观察者管理

    private func reconcileTargetObservers() {
        let targetBundleIDs = configStore.activeTargetBundleIdentifiers
        let runningTargets = NSWorkspace.shared.runningApplications.filter { app in
            guard let bid = app.bundleIdentifier else { return false }
            return targetBundleIDs.contains(bid) && !app.isTerminated
        }

        var nextTargetApps: [pid_t: RunningTargetAppInfo] = [:]
        nextTargetApps.reserveCapacity(runningTargets.count)
        for app in runningTargets {
            guard let bid = app.bundleIdentifier else { continue }
            let pid = app.processIdentifier
            nextTargetApps[pid] = RunningTargetAppInfo(
                pid: pid,
                bundleIdentifier: bid,
                appName: app.localizedName ?? bid,
                app: app
            )
            knownNonTargetPIDs.remove(pid)
        }
        targetAppsByPID = nextTargetApps

        let desiredPIDs = Set(nextTargetApps.keys)
        let existingPIDs = Set(observersByPID.keys)

        // 卸载不再需要追踪或已退出的进程观察者
        for obsoletePID in existingPIDs.subtracting(desiredPIDs) {
            detachObserver(for: obsoletePID)
            rememberedMainWindowIDByPID.removeValue(forKey: obsoletePID)
            lastBrowserTitleFingerprintByPID.removeValue(forKey: obsoletePID)
        }

        // 为新出现的目标进程挂载观察者
        for app in runningTargets where !existingPIDs.contains(app.processIdentifier) {
            attachObserver(for: app)
        }
    }

    private func attachObserver(for app: NSRunningApplication) {
        let pid = app.processIdentifier
        let callback: AXObserverCallback = { _, element, notification, refcon in
            guard let refcon else { return }
            let notifName = notification as String
            MainActor.assumeIsolated {
                let tracker = Unmanaged<WindowTracker>.fromOpaque(refcon).takeUnretainedValue()
                tracker.handleAXNotification(element: element, name: notifName)
            }
        }

        var rawObserver: AXObserver?
        let createResult = AXObserverCreate(pid, callback, &rawObserver)
        guard createResult == .success, let observer = rawObserver else {
            AppLogger.tracker.error("为进程创建辅助功能观察者失败: pid=\(pid, privacy: .public), err=\(createResult.rawValue, privacy: .public)")
            if createResult == .apiDisabled {
                onAccessibilityErrorDetected?()
            }
            return
        }

        let axApp = AXUIElementCreateApplication(pid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let appNotifications: [String] = [
            kAXWindowCreatedNotification,
            kAXFocusedWindowChangedNotification,
            kAXMainWindowChangedNotification,
            kAXApplicationActivatedNotification,
            kAXApplicationDeactivatedNotification,
            kAXTitleChangedNotification
        ]

        for notif in appNotifications {
            AXObserverAddNotification(observer, axApp, notif as CFString, refcon)
        }

        let source = AXObserverGetRunLoopSource(observer)
        // 使用 .commonModes 确保滚动或拖拽追踪期间依然准时投递通知
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)

        observersByPID[pid] = observer
        observedWindowsByPID[pid] = []
        let initialWindows = fetchAXWindows(for: axApp)
        attachWindowLevelNotifications(for: pid, windows: initialWindows, observer: observer)

        AppLogger.tracker.info("已挂载辅助功能观察者: app=\(app.localizedName ?? "", privacy: .public), pid=\(pid, privacy: .public)")
    }

    private func attachWindowLevelNotifications(for pid: pid_t, windows: [AXUIElement], observer: AXObserver) {
        var trackedSet = observedWindowsByPID[pid] ?? []
        let currentSet = Set(windows)
        let refcon = Unmanaged.passUnretained(self).toOpaque()

        // 仅向新增窗口补挂窗口级通知（尤其是 kAXTitleChangedNotification 与移动缩放）
        let windowNotifications: [String] = [
            kAXMovedNotification,
            kAXResizedNotification,
            kAXWindowMiniaturizedNotification,
            kAXWindowDeminiaturizedNotification,
            kAXTitleChangedNotification,
            kAXUIElementDestroyedNotification
        ]

        for win in windows where !trackedSet.contains(win) {
            for notif in windowNotifications {
                AXObserverAddNotification(observer, win, notif as CFString, refcon)
            }
            trackedSet.insert(win)
        }

        // 清理已销毁的窗口元素引用
        trackedSet = trackedSet.intersection(currentSet)
        observedWindowsByPID[pid] = trackedSet
    }

    private func detachObserver(for pid: pid_t) {
        guard let observer = observersByPID.removeValue(forKey: pid) else { return }
        let source = AXObserverGetRunLoopSource(observer)
        CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        observedWindowsByPID.removeValue(forKey: pid)
        AppLogger.tracker.info("已卸载辅助功能观察者: pid=\(pid, privacy: .public)")
    }

    private func detachAllProcessObservers() {
        for pid in Array(observersByPID.keys) {
            detachObserver(for: pid)
        }
    }

    private func handleAXNotification(element: AXUIElement, name: String) {
        guard isRunning else { return }
        switch name {
        case kAXWindowCreatedNotification, kAXUIElementDestroyedNotification:
            // 仅刷新发出通知的对应进程窗口级监听，避免浏览器高频弹窗时拖累其他受保护进程
            var notifPID: pid_t = 0
            if AXUIElementGetPid(element, &notifPID) == .success,
               let observer = observersByPID[notifPID] {
                let axApp = AXUIElementCreateApplication(notifPID)
                let windows = fetchAXWindows(for: axApp)
                attachWindowLevelNotifications(for: notifPID, windows: windows, observer: observer)
            } else {
                for (pid, observer) in observersByPID {
                    let axApp = AXUIElementCreateApplication(pid)
                    let windows = fetchAXWindows(for: axApp)
                    attachWindowLevelNotifications(for: pid, windows: windows, observer: observer)
                }
            }
            syncEngine.requestOneShotSync()
            syncEngine.triggerPulse(durationMs: 450)

        case kAXWindowMiniaturizedNotification:
            // 最小化通知到达即刻移除对应窗口遮罩，杜绝空黑框滞留
            if let wid = fastResolveAXWindowID(element) {
                markWindowPendingMinimize(wid, graceSeconds: 0.72)
            }
            syncEngine.triggerPulse(durationMs: 600)

        case kAXWindowDeminiaturizedNotification:
            // 还原通知到达立即解除预隐藏、立刻同步并持续短脉冲补捕
            if let wid = fastResolveAXWindowID(element) {
                pendingMinimizingWindows.removeValue(forKey: wid)
            }
            performSyncSnapshot()
            syncEngine.triggerPulse(durationMs: 650)

        case kAXMovedNotification, kAXResizedNotification:
            // 仅当窗口真实坐标或遮挡确实变动时才续期高频脉冲，防止 Qt/Chromium 内部布局微调无意义空刷高帧率
            if !isDraggingMouse {
                let fastResult = performFastGeometrySync(isDragTrackingTick: false, leftButtonDown: false)
                if fastResult.anyGeometryChanged {
                    syncEngine.triggerPulse(durationMs: 360)
                }
            }

        default:
            syncEngine.requestOneShotSync()
        }
    }

    // MARK: - 快慢双轨帧调度（快轨 0 次跨进程 AX IPC，全量轨结构/规则校准）

    private func handleFrameTick(mode: DisplaySyncEngine.TickMode, requestedFullSync: Bool) {
        guard isRunning else { return }
        let leftButtonDown = (NSEvent.pressedMouseButtons & 1) != 0

        switch mode {
        case .dragTracking:
            var forceResetPredictedOrigins = false
            if isDraggingMouse && !leftButtonDown {
                // 防御 WindowServer 吞掉 .leftMouseUp：硬件左键一旦松开立即退出拖拽保活并清零预测补偿
                forceResetPredictedOrigins = (dragTranslationState?.lastPredictedOffset ?? .zero) != .zero
                isDraggingMouse = false
                dragCandidateWindowID = nil
                dragTranslationState = nil
                syncEngine.setContinuousTracking(false)
            }
            let fastResult = performFastGeometrySync(
                isDragTrackingTick: true,
                leftButtonDown: leftButtonDown,
                forceSyncAllOrigins: forceResetPredictedOrigins
            )
            let now = CACurrentMediaTime()
            if fastResult.anyGeometryChanged {
                lastDragGeometryChangeTime = now
                syncEngine.setDragLowPowerProbe(false)
            } else if leftButtonDown && (now - lastDragGeometryChangeTime) > 0.32 {
                // 在无关软件长按框选文字且超过 320ms 无受保护窗口变动时，自动降频至 30Hz 轻探针省电
                syncEngine.setDragLowPowerProbe(true)
            }
            // 拖拽期若有新业务窗口冒头（或点击激活了此前未追踪窗），按需补一次轻量认领
            if fastResult.hasUnclaimedNewWindow || (requestedFullSync && !fastResult.anyGeometryChanged && !leftButtonDown) {
                if now - lastPulseFullSyncTime >= 0.055 {
                    lastPulseFullSyncTime = now
                    performSyncSnapshot()
                }
            }

        case .lifecyclePulse:
            let fastResult = performFastGeometrySync(isDragTrackingTick: false, leftButtonDown: leftButtonDown)
            // 只要监测到窗口坐标、尺寸或遮挡仍在持续变化（如三指拖移或分屏滑入动画），自动续期满帧快轨绝不断流
            if fastResult.anyGeometryChanged {
                syncEngine.triggerPulse(durationMs: 360)
            }
            // 脉冲期内一旦发现受保护进程（含刚冷启动的新进程）冒出新在屏窗口，毫秒级触发全量认领 0ms 盖罩
            if fastResult.hasUnclaimedNewWindow {
                let now = CACurrentMediaTime()
                if now - lastPulseFullSyncTime >= 0.04 {
                    lastPulseFullSyncTime = now
                    performSyncSnapshot()
                }
            }

        case .fullSync:
            lastPulseFullSyncTime = CACurrentMediaTime()
            performSyncSnapshot()
        }
    }

    private struct FastSyncResult {
        let hasUnclaimedNewWindow: Bool
        let anyGeometryChanged: Bool
    }

    /// 零跨进程 AX IPC 几何快轨（单帧 < 1ms）：
    /// 1. 直接读取 WindowServer 实时坐标、叠放序与上层遮挡；
    /// 2. 跨最小化还原的老整应用窗口首帧零 AX 等待直接复活盖罩；
    /// 3. 纯平移拖拽走零重算直通快道 + 硬件光标同步前瞻补偿，突破跨进程 40ms 延迟墙
    @discardableResult
    private func performFastGeometrySync(
        isDragTrackingTick: Bool,
        leftButtonDown: Bool,
        forceSyncAllOrigins: Bool = false
    ) -> FastSyncResult {
        guard isRunning else {
            return FastSyncResult(hasUnclaimedNewWindow: false, anyGeometryChanged: false)
        }
        guard configStore.globalSettings.isGlobalEnabled else {
            publishSnapshots([])
            return FastSyncResult(hasUnclaimedNewWindow: false, anyGeometryChanged: false)
        }

        let now = CACurrentMediaTime()
        if !pendingMinimizingWindows.isEmpty {
            pendingMinimizingWindows = pendingMinimizingWindows.filter { $0.value > now }
        }

        let excludedOverlayIDs = excludedOcclusionWindowIDsProvider?() ?? []
        let primaryHeight = OcclusionCalculator.primaryScreenHeight()
        let frontToBackWindows = OcclusionCalculator.captureOnScreenWindows()

        var onScreenByWindowID: [CGWindowID: SystemWindowEntry] = [:]
        var zOrderByWindowID: [CGWindowID: Int] = [:]
        var orderedWindowIDs: [CGWindowID] = []
        onScreenByWindowID.reserveCapacity(frontToBackWindows.count)
        zOrderByWindowID.reserveCapacity(frontToBackWindows.count)
        orderedWindowIDs.reserveCapacity(frontToBackWindows.count)

        for (index, entry) in frontToBackWindows.enumerated() {
            onScreenByWindowID[entry.windowID] = entry
            zOrderByWindowID[entry.windowID] = index
            orderedWindowIDs.append(entry.windowID)
        }
        latestSystemZOrderByWindowID = zOrderByWindowID
        latestFrontToBackWindowIDs = orderedWindowIDs

        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let currentMouse = NSEvent.mouseLocation

        var updated: [TrackedWindowInfo] = []
        updated.reserveCapacity(trackedWindows.count)
        var trackedIDs = Set<CGWindowID>()
        var anyGeometryChanged = false
        var anyStructureOrMetadataChanged = false
        var anyOriginChanged = false
        var fastOriginsByWindowID: [CGWindowID: CGRect] = [:]

        for existing in trackedWindows {
            if pendingMinimizingWindows[existing.windowID] != nil {
                anyGeometryChanged = true
                anyStructureOrMetadataChanged = true
                continue
            }
            guard let entry = onScreenByWindowID[existing.windowID],
                  entry.layer == 0,
                  entry.alpha > 0.01,
                  entry.cgBounds.width >= Self.minimumWindowDimension,
                  entry.cgBounds.height >= Self.minimumWindowDimension else {
                anyGeometryChanged = true
                anyStructureOrMetadataChanged = true
                continue
            }

            trackedIDs.insert(existing.windowID)
            let frameMoved = (entry.cgBounds != existing.cgFrame)
            let sizeChanged = abs(entry.cgBounds.width - existing.cgFrame.width) >= 0.5
                || abs(entry.cgBounds.height - existing.cgFrame.height) >= 0.5
            if frameMoved {
                anyGeometryChanged = true
            }
            if sizeChanged {
                anyStructureOrMetadataChanged = true
                if dragTranslationState?.windowID == existing.windowID {
                    dragTranslationState = nil
                }
            }

            let appKitFrame = frameMoved
                ? OcclusionCalculator.cgRectToAppKit(entry.cgBounds, primaryHeight: primaryHeight)
                : existing.appKitFrame
            let screenLabel = frameMoved
                ? OcclusionCalculator.screenLabel(for: appKitFrame)
                : existing.screenLabel
            let targetIdx = zOrderByWindowID[existing.windowID]
            let occlusions = OcclusionCalculator.computeOcclusions(
                for: existing.windowID,
                targetFrameAppKit: appKitFrame,
                targetLayer: entry.layer,
                excludedWindowIDs: excludedOverlayIDs,
                frontToBackWindows: frontToBackWindows,
                primaryHeight: primaryHeight,
                knownTargetIndex: targetIdx
            )
            if occlusions != existing.occlusions {
                anyGeometryChanged = true
                anyStructureOrMetadataChanged = true
            }

            let isAppActive = (existing.ownerPID == frontmostPID)
            let newZOrder = targetIdx ?? existing.zOrderIndex
            if isAppActive != existing.isAppActive || newZOrder != existing.zOrderIndex {
                anyStructureOrMetadataChanged = true
            }

            // 仅对确认正在左键纯平移的目标窗口计算硬件光标同步前瞻坐标，停手或撞墙瞬间自动回正
            let hadPreviousPrediction = (dragTranslationState?.windowID == existing.windowID)
                && ((dragTranslationState?.lastPredictedOffset ?? .zero) != .zero)
            let displayAppKitFrame: CGRect
            if isDragTrackingTick && leftButtonDown && !sizeChanged &&
                (dragCandidateWindowID == existing.windowID || dragTranslationState?.windowID == existing.windowID) {
                displayAppKitFrame = computePredictedDragFrame(
                    windowID: existing.windowID,
                    realAppKitFrame: appKitFrame,
                    currentMouse: currentMouse,
                    now: now
                )
            } else {
                displayAppKitFrame = appKitFrame
            }

            if frameMoved || displayAppKitFrame != appKitFrame || hadPreviousPrediction || forceSyncAllOrigins {
                anyOriginChanged = true
                fastOriginsByWindowID[existing.windowID] = displayAppKitFrame
            }

            updated.append(
                TrackedWindowInfo(
                    windowID: existing.windowID,
                    ownerPID: existing.ownerPID,
                    bundleIdentifier: existing.bundleIdentifier,
                    appName: existing.appName,
                    layer: entry.layer,
                    cgFrame: entry.cgBounds,
                    appKitFrame: appKitFrame,
                    isMainWindow: existing.isMainWindow,
                    isFocusedWindow: existing.isFocusedWindow,
                    isAppActive: isAppActive,
                    windowTitle: existing.windowTitle,
                    cachedURL: existing.cachedURL,
                    matchedRuleID: existing.matchedRuleID,
                    matchedRuleName: existing.matchedRuleName,
                    screenLabel: screenLabel,
                    occlusions: occlusions,
                    zOrderIndex: newZOrder
                )
            )
        }

        // 扫描在屏普通窗口：
        // 1. 若属于跨最小化记忆的整应用老窗口，首帧零 AX 阻塞直接复活盖罩（砍掉还原落位后 200ms+ 白屏）；
        // 2. 其余未认领窗口或刚冷启动新进程触发脉冲全量认领
        let activeTargetBundles = configStore.activeTargetBundleIdentifiers
        let enabledWholeAppRulesByID: [UUID: AppPrivacyRule] = Dictionary(
            uniqueKeysWithValues: configStore.rules
                .filter { $0.isEnabled && $0.triggerMode == .wholeApp }
                .map { ($0.id, $0) }
        )
        if knownNonTargetPIDs.count > 256 {
            knownNonTargetPIDs.removeAll(keepingCapacity: true)
        }

        var foundUnclaimed = false
        var needsObserverReconcile = false
        var anyRevived = false

        if !activeTargetBundles.isEmpty {
            for (index, entry) in frontToBackWindows.enumerated() {
                guard entry.ownerPID > 0,
                      entry.layer == 0,
                      entry.alpha > 0.01,
                      entry.cgBounds.width >= Self.minimumWindowDimension,
                      entry.cgBounds.height >= Self.minimumWindowDimension,
                      !trackedIDs.contains(entry.windowID),
                      pendingMinimizingWindows[entry.windowID] == nil else {
                    continue
                }

                // 跨最小化老窗口零等待首帧复活：不阻塞等目标 App 主线程回复 AX 属性
                if let meta = rememberedWholeAppWindowMetaByID[entry.windowID],
                   meta.ownerPID == entry.ownerPID,
                   let liveRule = enabledWholeAppRulesByID[meta.matchedRuleID] {
                    let appKitFrame = OcclusionCalculator.cgRectToAppKit(entry.cgBounds, primaryHeight: primaryHeight)
                    let screenLabel = OcclusionCalculator.screenLabel(for: appKitFrame)
                    let occlusions = OcclusionCalculator.computeOcclusions(
                        for: entry.windowID,
                        targetFrameAppKit: appKitFrame,
                        targetLayer: entry.layer,
                        excludedWindowIDs: excludedOverlayIDs,
                        frontToBackWindows: frontToBackWindows,
                        primaryHeight: primaryHeight,
                        knownTargetIndex: index
                    )
                    updated.append(
                        TrackedWindowInfo(
                            windowID: entry.windowID,
                            ownerPID: entry.ownerPID,
                            bundleIdentifier: meta.bundleIdentifier,
                            appName: meta.appName,
                            layer: entry.layer,
                            cgFrame: entry.cgBounds,
                            appKitFrame: appKitFrame,
                            isMainWindow: meta.isMainWindow,
                            isFocusedWindow: entry.ownerPID == frontmostPID,
                            isAppActive: entry.ownerPID == frontmostPID,
                            windowTitle: "",
                            cachedURL: nil,
                            matchedRuleID: liveRule.id,
                            matchedRuleName: liveRule.displayName,
                            screenLabel: screenLabel,
                            occlusions: occlusions,
                            zOrderIndex: index
                        )
                    )
                    trackedIDs.insert(entry.windowID)
                    anyRevived = true
                    anyGeometryChanged = true
                    anyStructureOrMetadataChanged = true
                    foundUnclaimed = true
                    continue
                }

                if observersByPID[entry.ownerPID] != nil {
                    // 跳过本轮已检阅确认无需盖罩的在屏老窗（如 Chrome 工作标签页、透明辅助窗），彻底消灭脉冲期每秒 25 次假新窗空跑
                    if inspectedUnmatchedOnScreenWindowIDs.contains(entry.windowID) {
                        continue
                    }
                    if let cached = verifiedWindowKindByID[entry.windowID], !cached.isEligible {
                        continue
                    }
                    foundUnclaimed = true
                    break
                } else if !knownNonTargetPIDs.contains(entry.ownerPID) {
                    if let app = NSRunningApplication(processIdentifier: entry.ownerPID),
                       let bid = app.bundleIdentifier {
                        if activeTargetBundles.contains(bid) {
                            needsObserverReconcile = true
                            foundUnclaimed = true
                            break
                        } else {
                            knownNonTargetPIDs.insert(entry.ownerPID)
                        }
                    }
                }
            }
        }

        if needsObserverReconcile {
            reconcileTargetObservers()
            updateBrowserFallbackPolling()
        }

        if anyRevived {
            updated.sort { lhs, rhs in
                if lhs.bundleIdentifier != rhs.bundleIdentifier {
                    return lhs.bundleIdentifier < rhs.bundleIdentifier
                }
                if lhs.isMainWindow != rhs.isMainWindow {
                    return lhs.isMainWindow && !rhs.isMainWindow
                }
                return lhs.windowID < rhs.windowID
            }
        }

        // 纯平移直通快道：绕过整套状态表重建与 SwiftUI 通知，直接同步遮罩原点并当帧提交给合成器
        if !anyStructureOrMetadataChanged && anyOriginChanged && !fastOriginsByWindowID.isEmpty,
           let fastSync = onFastOriginSync {
            trackedWindows = updated
            fastSync(fastOriginsByWindowID)
        } else {
            publishSnapshots(updated)
            // 若存在预测坐标偏移且走了完整发布，顺手立刻把预测原点覆写到遮罩上，消除切换帧跳动
            if !fastOriginsByWindowID.isEmpty && dragTranslationState != nil {
                onFastOriginSync?(fastOriginsByWindowID)
            }
        }

        return FastSyncResult(hasUnclaimedNewWindow: foundUnclaimed, anyGeometryChanged: anyGeometryChanged)
    }

    /// 计算受限幅、分轴撞墙保护与停手零过冲的硬件光标同步前瞻矩形
    private func computePredictedDragFrame(
        windowID: CGWindowID,
        realAppKitFrame: CGRect,
        currentMouse: CGPoint,
        now: CFTimeInterval
    ) -> CGRect {
        guard var state = dragTranslationState, state.windowID == windowID else {
            dragTranslationState = DragTranslationState(
                windowID: windowID,
                lastRealOrigin: realAppKitFrame.origin,
                lastMouseLocation: currentMouse,
                lastSampleTime: now,
                consecutiveFollowFrames: 0,
                smoothedVelocity: .zero,
                lastPredictedOffset: .zero
            )
            return realAppKitFrame
        }

        let dt = now - state.lastSampleTime
        let realDX = realAppKitFrame.origin.x - state.lastRealOrigin.x
        let realDY = realAppKitFrame.origin.y - state.lastRealOrigin.y
        let mouseDX = currentMouse.x - state.lastMouseLocation.x
        let mouseDY = currentMouse.y - state.lastMouseLocation.y

        let windowMoved = abs(realDX) >= 0.5 || abs(realDY) >= 0.5
        let sameDirectionX = (realDX == 0 && abs(mouseDX) < 0.5) || (realDX * mouseDX > 0)
        let sameDirectionY = (realDY == 0 && abs(mouseDY) < 0.5) || (realDY * mouseDY > 0)

        if windowMoved && (sameDirectionX || sameDirectionY) {
            state.consecutiveFollowFrames = min(state.consecutiveFollowFrames + 1, 10)
        } else if abs(mouseDX) < 0.4 && abs(mouseDY) < 0.4 && !windowMoved {
            state.consecutiveFollowFrames = max(0, state.consecutiveFollowFrames - 1)
        }

        var vx = state.smoothedVelocity.dx
        var vy = state.smoothedVelocity.dy

        if dt >= 0.002 && dt <= 0.080 {
            let safeDt = CGFloat(dt)
            // X 轴独立判断：撞墙（鼠标动但窗不动）、停手或急转弯立刻清零速度防过冲
            if abs(mouseDX) < 0.35 || (abs(realDX) < 0.25 && abs(mouseDX) >= 1.5) || (mouseDX * vx < 0) {
                vx = 0
            } else if abs(realDX) >= 0.25 && (realDX * mouseDX > 0) {
                let instVX = realDX / safeDt
                vx = (vx == 0) ? instVX : (vx * 0.35 + instVX * 0.65)
            } else {
                vx *= 0.4
            }

            // Y 轴独立判断：顶部撞菜单栏时 Y 轴立刻归零而 X 轴继续跟手
            if abs(mouseDY) < 0.35 || (abs(realDY) < 0.25 && abs(mouseDY) >= 1.5) || (mouseDY * vy < 0) {
                vy = 0
            } else if abs(realDY) >= 0.25 && (realDY * mouseDY > 0) {
                let instVY = realDY / safeDt
                vy = (vy == 0) ? instVY : (vy * 0.35 + instVY * 0.65)
            } else {
                vy *= 0.4
            }
        } else {
            vx = 0
            vy = 0
        }

        var predictX: CGFloat = 0
        var predictY: CGFloat = 0
        if state.consecutiveFollowFrames >= 2 {
            predictX = max(-Self.dragPredictionMaxOffset, min(Self.dragPredictionMaxOffset, vx * Self.dragPredictionLeadSeconds))
            predictY = max(-Self.dragPredictionMaxOffset, min(Self.dragPredictionMaxOffset, vy * Self.dragPredictionLeadSeconds))
            if abs(predictX) < 1.0 { predictX = 0 }
            if abs(predictY) < 1.0 { predictY = 0 }
        }

        state.lastRealOrigin = realAppKitFrame.origin
        state.lastMouseLocation = currentMouse
        state.lastSampleTime = now
        state.smoothedVelocity = CGVector(dx: vx, dy: vy)
        state.lastPredictedOffset = CGVector(dx: predictX, dy: predictY)
        dragTranslationState = state

        guard predictX != 0 || predictY != 0 else { return realAppKitFrame }
        return CGRect(
            x: realAppKitFrame.origin.x + predictX,
            y: realAppKitFrame.origin.y + predictY,
            width: realAppKitFrame.width,
            height: realAppKitFrame.height
        )
    }

    // MARK: - 核心快照融合计算

    private func performSyncSnapshot() {
        guard isRunning else { return }
        guard configStore.globalSettings.isGlobalEnabled else {
            publishSnapshots([])
            return
        }

        let targetBundleIDs = configStore.activeTargetBundleIdentifiers
        guard !targetBundleIDs.isEmpty else {
            publishSnapshots([])
            return
        }

        let now = CACurrentMediaTime()
        if !pendingMinimizingWindows.isEmpty {
            pendingMinimizingWindows = pendingMinimizingWindows.filter { $0.value > now }
        }

        let excludedOverlayIDs = excludedOcclusionWindowIDsProvider?() ?? []
        let primaryHeight = OcclusionCalculator.primaryScreenHeight()
        let frontToBackWindows = OcclusionCalculator.captureOnScreenWindows()

        // 按进程分组在屏普通窗口，并记录系统从前到后真实叠放序号
        var onScreenByWindowID: [CGWindowID: SystemWindowEntry] = [:]
        var zOrderByWindowID: [CGWindowID: Int] = [:]
        var orderedWindowIDs: [CGWindowID] = []
        var onScreenByPID: [pid_t: [SystemWindowEntry]] = [:]
        onScreenByWindowID.reserveCapacity(frontToBackWindows.count)
        zOrderByWindowID.reserveCapacity(frontToBackWindows.count)
        orderedWindowIDs.reserveCapacity(frontToBackWindows.count)

        for (index, entry) in frontToBackWindows.enumerated() {
            onScreenByWindowID[entry.windowID] = entry
            zOrderByWindowID[entry.windowID] = index
            orderedWindowIDs.append(entry.windowID)
            if entry.ownerPID > 0, entry.layer == 0, entry.alpha > 0.01 {
                onScreenByPID[entry.ownerPID, default: []].append(entry)
            }
        }
        latestSystemZOrderByWindowID = zOrderByWindowID
        latestFrontToBackWindowIDs = orderedWindowIDs

        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        // 直接使用仅含 2~3 条的受保护进程缓存表，彻底消除每次全量同步遍历全系统近 200 个进程向 launchservicesd 发同步 XPC
        let runningTargets = targetAppsByPID.values.filter { info in
            targetBundleIDs.contains(info.bundleIdentifier) && !info.app.isTerminated && !info.app.isHidden
        }

        var results: [TrackedWindowInfo] = []
        var activeOnScreenIDs = Set<CGWindowID>()
        var nextInspectedUnmatchedIDs = Set<CGWindowID>()

        for info in runningTargets {
            let bundleID = info.bundleIdentifier
            let pid = info.pid
            let appName = info.appName
            let isAppActive = (pid == frontmostPID)

            // 先检查该进程当前活跃空间是否至少有一个可见普通窗口，避免在其它桌面空间白查 AX
            let pidCGWindows = onScreenByPID[pid] ?? []
            guard !pidCGWindows.isEmpty else { continue }

            let axApp = AXUIElementCreateApplication(pid)
            let axWindows = fetchAXWindows(for: axApp)
            if let observer = observersByPID[pid] {
                attachWindowLevelNotifications(for: pid, windows: axWindows, observer: observer)
            }

            let focusedAXWindow = fetchSingleAXElement(from: axApp, attribute: kAXFocusedWindowAttribute as CFString)
            let mainAXWindow = fetchSingleAXElement(from: axApp, attribute: kAXMainWindowAttribute as CFString)

            // 收集当前进程经过尺寸/可见性过滤的标准业务窗口（严格跳过 Qt 透明阴影下拉浮层、搜索气泡与菜单）
            let enabledRulesForApp = configStore.enabledRules(for: bundleID)
            let needsWindowTitle = enabledRulesForApp.contains { $0.triggerMode == .browserKeywords }

            struct RawCandidate {
                let windowID: CGWindowID
                let axWindow: AXUIElement?
                let cgEntry: SystemWindowEntry
                let cgFrame: CGRect
                let isAXMain: Bool
                let isAXFocused: Bool
                let isStandardWindow: Bool
                let title: String
            }

            var candidates: [RawCandidate] = []
            var claimedWindowIDs = Set<CGWindowID>()
            var aliveAXWindowIDs = Set<CGWindowID>()
            var deferredUnreadyWindowIDs = Set<CGWindowID>()
            var matchedWindowIDsForPID = Set<CGWindowID>()

            for axWin in axWindows {
                // 优先直接通过高速符号解析窗口编号，不再白发两次跨进程位置/尺寸 IPC
                let fallbackAXFrame: CGRect? = (Self.axGetWindowSymbol == nil) ? readAXWindowFrame(from: axWin) : nil
                let resolvedID = resolveWindowID(
                    axWindow: axWin,
                    axFrame: fallbackAXFrame,
                    pidCGWindows: pidCGWindows,
                    alreadyClaimed: claimedWindowIDs
                )
                if let resolvedID {
                    aliveAXWindowIDs.insert(resolvedID)
                }

                // 已严格以 WindowServer 在屏列表为准（排除最小化动画中的预隐藏窗），不再因 Qt 滞后翻转的 kAXMinimizedAttribute 拦截还原真窗
                guard let windowID = resolvedID,
                      pendingMinimizingWindows[windowID] == nil,
                      let cgEntry = onScreenByWindowID[windowID],
                      cgEntry.layer == 0,
                      cgEntry.alpha > 0.01 else {
                    continue
                }

                // 始终以 WindowServer 实时合成坐标为准，彻底消除微信等应用 AXPosition 滞后 300ms 引起的拖拽拖影
                let liveCGFrame = cgEntry.cgBounds
                guard liveCGFrame.width >= Self.minimumWindowDimension,
                      liveCGFrame.height >= Self.minimumWindowDimension else {
                    continue
                }

                // 复用已核验标准业务窗资格缓存，减少跨进程查询；冷启动属性未就绪时绝不写入永久拒绝缓存防漏罩
                let verifiedKind: VerifiedWindowKind
                if let cached = verifiedWindowKindByID[windowID] {
                    verifiedKind = cached
                } else {
                    let subrole = readStringAttribute(from: axWin, attribute: kAXSubroleAttribute as CFString)
                    let isStandard = (subrole == (kAXStandardWindowSubrole as String))
                    let isDialog = (subrole == (kAXDialogSubrole as String))
                    let hasCloseButton = fetchSingleAXElement(from: axWin, attribute: kAXCloseButtonAttribute as CFString) != nil
                    let computed = VerifiedWindowKind(
                        isEligible: isStandard || isDialog || hasCloseButton,
                        isStandardWindow: isStandard
                    )
                    if computed.isEligible || subrole != nil {
                        verifiedWindowKindByID[windowID] = computed
                    } else {
                        deferredUnreadyWindowIDs.insert(windowID)
                    }
                    verifiedKind = computed
                }
                guard verifiedKind.isEligible else {
                    continue
                }

                claimedWindowIDs.insert(windowID)
                let isAXMain = (readBoolAttribute(from: axWin, attribute: kAXMainAttribute as CFString) == true)
                    || (mainAXWindow != nil && CFEqual(axWin, mainAXWindow))
                let isAXFocused = (focusedAXWindow != nil && CFEqual(axWin, focusedAXWindow))
                // 仅浏览器关键词规则需要读取窗口标题，整应用规则跳过无意义的跨进程标题查询
                let title = needsWindowTitle
                    ? (readStringAttribute(from: axWin, attribute: kAXTitleAttribute as CFString) ?? "")
                    : ""

                candidates.append(
                    RawCandidate(
                        windowID: windowID,
                        axWindow: axWin,
                        cgEntry: cgEntry,
                        cgFrame: liveCGFrame,
                        isAXMain: isAXMain,
                        isAXFocused: isAXFocused,
                        isStandardWindow: verifiedKind.isStandardWindow,
                        title: title
                    )
                )
            }

            // 整应用模式主窗稳定记忆选举（主窗仅最小化而未关闭时绝不被副窗/设置窗夺权）
            let stableMainWindowID = candidates.isEmpty ? nil : resolveStableMainWindowID(
                pid: pid,
                candidates: candidates.map { ($0.windowID, $0.isAXMain, $0.isStandardWindow, $0.cgFrame.width * $0.cgFrame.height) },
                aliveWindowIDs: aliveAXWindowIDs
            )

            for candidate in candidates {
                activeOnScreenIDs.insert(candidate.windowID)

                guard let matchResult = ruleMatcher.match(
                    bundleIdentifier: bundleID,
                    windowID: candidate.windowID,
                    windowTitle: candidate.title,
                    axWindow: candidate.axWindow,
                    rules: enabledRulesForApp
                ) else {
                    continue
                }

                matchedWindowIDsForPID.insert(candidate.windowID)
                let matchedRule = enabledRulesForApp.first { $0.id == matchResult.ruleID }
                // 浏览器定向模式下每个命中的标准浏览器窗均视为主视图窗（支持副屏独立 X 窗设置中间阅读带）；
                // 整应用模式严格采用稳定主窗口编号记忆
                let isMainWindow: Bool
                if matchedRule?.triggerMode == .browserKeywords {
                    isMainWindow = candidate.isStandardWindow
                } else {
                    isMainWindow = (candidate.windowID == stableMainWindowID)
                    // 缓存整应用认证窗口元数据，确保最小化还原时快轨首帧 0ms 零 AX 复活盖罩
                    rememberedWholeAppWindowMetaByID[candidate.windowID] = RememberedWholeAppWindowMeta(
                        ownerPID: pid,
                        bundleIdentifier: bundleID,
                        appName: appName,
                        isMainWindow: isMainWindow,
                        isStandardWindow: candidate.isStandardWindow,
                        matchedRuleID: matchResult.ruleID,
                        matchedRuleName: matchResult.ruleName
                    )
                }

                let appKitFrame = OcclusionCalculator.cgRectToAppKit(candidate.cgFrame, primaryHeight: primaryHeight)
                let screenLabel = OcclusionCalculator.screenLabel(for: appKitFrame)
                let targetIdx = zOrderByWindowID[candidate.windowID]
                let occlusions = OcclusionCalculator.computeOcclusions(
                    for: candidate.windowID,
                    targetFrameAppKit: appKitFrame,
                    targetLayer: candidate.cgEntry.layer,
                    excludedWindowIDs: excludedOverlayIDs,
                    frontToBackWindows: frontToBackWindows,
                    primaryHeight: primaryHeight,
                    knownTargetIndex: targetIdx
                )

                results.append(
                    TrackedWindowInfo(
                        windowID: candidate.windowID,
                        ownerPID: pid,
                        bundleIdentifier: bundleID,
                        appName: appName,
                        layer: candidate.cgEntry.layer,
                        cgFrame: candidate.cgFrame,
                        appKitFrame: appKitFrame,
                        isMainWindow: isMainWindow,
                        isFocusedWindow: candidate.isAXFocused,
                        isAppActive: isAppActive,
                        windowTitle: candidate.title,
                        cachedURL: matchResult.resolvedURL,
                        matchedRuleID: matchResult.ruleID,
                        matchedRuleName: matchResult.ruleName,
                        screenLabel: screenLabel,
                        occlusions: occlusions,
                        zOrderIndex: targetIdx ?? Int.max
                    )
                )
            }

            // 仅当该进程 AX 窗口树已就绪（非冷启动空树），将本轮已检阅且未盖罩的在屏窗口（如 Chrome 普通工作标签窗、透明辅助窗）登记为已知未命中，
            // 彻底杜绝脉冲期快轨把已知未命中老窗反复当成新窗口疯狂重查；窗口离屏后自动移出，不影响最小化还原秒捕
            if !axWindows.isEmpty {
                for entry in pidCGWindows where !matchedWindowIDsForPID.contains(entry.windowID)
                    && !deferredUnreadyWindowIDs.contains(entry.windowID)
                    && pendingMinimizingWindows[entry.windowID] == nil {
                    nextInspectedUnmatchedIDs.insert(entry.windowID)
                }
            }
        }

        // 按窗口编号稳定排序，避免列表顺序抖动导致界面闪烁
        results.sort { lhs, rhs in
            if lhs.bundleIdentifier != rhs.bundleIdentifier {
                return lhs.bundleIdentifier < rhs.bundleIdentifier
            }
            if lhs.isMainWindow != rhs.isMainWindow {
                return lhs.isMainWindow && !rhs.isMainWindow
            }
            return lhs.windowID < rhs.windowID
        }

        ruleMatcher.pruneCache(keeping: activeOnScreenIDs)
        // 清理已离屏窗口的资格缓存与已检阅未命中缓存
        let onScreenIDSet = Set(onScreenByWindowID.keys)
        inspectedUnmatchedOnScreenWindowIDs = nextInspectedUnmatchedIDs.intersection(onScreenIDSet)
        if !verifiedWindowKindByID.isEmpty {
            verifiedWindowKindByID = verifiedWindowKindByID.filter { onScreenIDSet.contains($0.key) }
        }
        publishSnapshots(results)
    }

    private func publishSnapshots(_ next: [TrackedWindowInfo]) {
        guard next != trackedWindows else { return }
        trackedWindows = next
        onWindowsUpdated?(next)

        // 仅在命中窗口集合或规则切换时记录摘要日志，杜绝移动坐标时刷屏
        let summary = next.map { win in
            "\(win.windowID):\(win.matchedRuleName ?? "-"):\(win.isMainWindow ? "主窗" : "副窗"):\(win.screenLabel)"
        }
        if summary != lastLoggedWindowSummary {
            lastLoggedWindowSummary = summary
            let joined = summary.isEmpty ? "无" : summary.joined(separator: ", ")
            AppLogger.tracker.info("命中防窥窗口更新(\(next.count, privacy: .public)): \(joined, privacy: .public)")
        }
    }

    // MARK: - 主窗口稳定记忆与窗口编号解析

    private func resolveStableMainWindowID(
        pid: pid_t,
        candidates: [(windowID: CGWindowID, isAXMain: Bool, isStandard: Bool, area: CGFloat)],
        aliveWindowIDs: Set<CGWindowID>
    ) -> CGWindowID? {
        // 1. 原主窗依然在屏，直接沿用，不受临时弹出的大图预览窗干扰
        if let existingID = rememberedMainWindowIDByPID[pid] {
            if candidates.contains(where: { $0.windowID == existingID }) {
                return existingID
            }
            // 2. 原主窗只是暂时最小化或切去另一桌面空间（仍在进程存活窗口表中），保留主窗记忆不让在屏副窗/设置窗夺权
            if aliveWindowIDs.contains(existingID) {
                return existingID
            }
        }

        // 3. 原主窗已销毁或首次见到该应用：仅在标准业务窗内优先选举，避免纯对话框/设置窗被封为主窗
        let standardCandidates = candidates.filter(\.isStandard)
        let pool = standardCandidates.isEmpty ? candidates : standardCandidates
        let elected = pool.max { lhs, rhs in
            let lhsRank = (lhs.isAXMain && lhs.isStandard ? 3 : (lhs.isStandard ? 2 : (lhs.isAXMain ? 1 : 0)))
            let rhsRank = (rhs.isAXMain && rhs.isStandard ? 3 : (rhs.isStandard ? 2 : (rhs.isAXMain ? 1 : 0)))
            if lhsRank != rhsRank {
                return lhsRank < rhsRank
            }
            return lhs.area < rhs.area
        }

        if let elected, elected.isStandard {
            rememberedMainWindowIDByPID[pid] = elected.windowID
            return elected.windowID
        }
        return nil
    }

    private func resolveWindowID(
        axWindow: AXUIElement,
        axFrame: CGRect?,
        pidCGWindows: [SystemWindowEntry],
        alreadyClaimed: Set<CGWindowID>
    ) -> CGWindowID? {
        // 优先通过动态解析的 _AXUIElementGetWindow 精确获取窗口编号
        if let fn = Self.axGetWindowSymbol {
            var wid: CGWindowID = 0
            if fn(axWindow, &wid) == .success, wid != 0 {
                return wid
            }
        }

        // 公开兜底：按同进程未认领窗口的几何中心与宽高距离最小匹配
        guard let axFrame else { return nil }
        var bestID: CGWindowID?
        var bestScore = CGFloat.greatestFiniteMagnitude

        for entry in pidCGWindows where !alreadyClaimed.contains(entry.windowID) {
            let dx = abs(entry.cgBounds.origin.x - axFrame.origin.x)
            let dy = abs(entry.cgBounds.origin.y - axFrame.origin.y)
            let dw = abs(entry.cgBounds.width - axFrame.width)
            let dh = abs(entry.cgBounds.height - axFrame.height)
            let score = dx + dy + dw + dh
            if score < bestScore && score <= 48 {
                bestScore = score
                bestID = entry.windowID
            }
        }
        return bestID
    }

    // MARK: - 辅助功能属性轻量读取工具

    private func fetchAXWindows(for axApp: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &value)
        if err == .apiDisabled {
            onAccessibilityErrorDetected?()
            return []
        }
        guard err == .success, let list = value as? [AXUIElement] else {
            return []
        }
        return list
    }

    private func fetchSingleAXElement(from parent: AXUIElement, attribute: CFString) -> AXUIElement? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(parent, attribute, &value)
        guard err == .success, let raw = value, CFGetTypeID(raw) == AXUIElementGetTypeID() else {
            return nil
        }
        return unsafeDowncast(raw, to: AXUIElement.self)
    }

    private func readAXWindowFrame(from axWindow: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axWindow, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(axWindow, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRaw = posRef,
              let sizeRaw = sizeRef,
              CFGetTypeID(posRaw) == AXValueGetTypeID(),
              CFGetTypeID(sizeRaw) == AXValueGetTypeID() else {
            return nil
        }

        let posVal = unsafeDowncast(posRaw, to: AXValue.self)
        let sizeVal = unsafeDowncast(sizeRaw, to: AXValue.self)
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posVal, .cgPoint, &origin),
              AXValueGetValue(sizeVal, .cgSize, &size) else {
            return nil
        }
        return CGRect(origin: origin, size: size)
    }

    private func readStringAttribute(from element: AXUIElement, attribute: CFString) -> String? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard err == .success else { return nil }
        return value as? String
    }

    private func readBoolAttribute(from element: AXUIElement, attribute: CFString) -> Bool? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard err == .success else { return nil }
        if let flag = value as? Bool { return flag }
        if let number = value as? NSNumber { return number.boolValue }
        return nil
    }
}
