import AppKit
import Carbon
import CoreGraphics
import Foundation
import Observation
import QuartzCore
import os

/// 全局热键、按住临时透视、鼠标活动与系统级键鼠静置监测服务
/// 老板键采用 Carbon 原生注册（零输入监控权限），透视采用物理键码核验 + 按需低开销防卡死兜底
@MainActor
@Observable
public final class HotKeyAndPeekService {
    /// 当前是否正按住临时透视物理修饰键
    public private(set) var isPeeking: Bool = false
    /// 老板键注册是否发生冲突失败（供设置页提示用户换键）
    public private(set) var bossKeyRegistrationFailed: Bool = false
    /// 最近一次采样的全局鼠标位置（AppKit 全局坐标）
    public private(set) var currentMouseLocation: CGPoint = NSEvent.mouseLocation
    /// 当前是否处于近 4 秒内持续敲击普通键盘按键的活跃打字态（供清晰区“仅打字时显现”模式毫秒级驱动）
    public private(set) var isRecentlyTyping: Bool = false

    @ObservationIgnored
    public var onBossKeyPressed: (() -> Void)?
    @ObservationIgnored
    public var onPeekingChanged: ((Bool) -> Void)?
    @ObservationIgnored
    public var onTypingRevealChanged: ((Bool) -> Void)?
    @ObservationIgnored
    public var onMouseActivity: ((CGPoint) -> Void)?
    @ObservationIgnored
    public var onIdleTick: ((Double) -> Void)?
    /// 供协调器在左键高频拖拽窗口期间暂停每秒 9 次 HID 静置采样，避免抢占主线程帧预算
    @ObservationIgnored
    public var shouldSkipIdleSampling: (() -> Bool)?

    /// 停手超过该时长（秒）后自动平滑合拢“仅打字时显现”的清晰区
    public static let typingRevealHoldSeconds: Double = 4.0
    /// 防单键与偶发误触窗口（秒）：在未点亮前需在此窗口内连续敲击 >= 3 下无修饰键才视为真正打字
    private static let typingBurstWindowSeconds: TimeInterval = 1.0
    /// 修饰键快捷键冷却期（秒）：按下 Command/Control/Option 后该时长内不计为打字，避免松键顺序差造成截屏等快捷键误亮
    private static let shortcutModifierCooldownSeconds: TimeInterval = 0.45

    /// Carbon 热键签名 "TNTP"
    private static let hotKeySignature: OSType = 0x544E_5450
    private static let bossHotKeyID: UInt32 = 1

    @ObservationIgnored
    private var isStarted = false
    @ObservationIgnored
    private var isBossKeySuspendedForRecording = false
    @ObservationIgnored
    private var currentBossKey: HotKeyCombo = .defaultBossKey
    @ObservationIgnored
    private var currentPeekModifier: PeekModifierKey = .rightControl

    @ObservationIgnored
    private var hasVisibleProtectedWindows = false
    @ObservationIgnored
    private var needsIdleMonitoring = false
    @ObservationIgnored
    private var needsTypingRevealMonitoring = false
    @ObservationIgnored
    private var isBossLocked = false

    @ObservationIgnored
    private var hotKeyHandlerRef: EventHandlerRef?
    @ObservationIgnored
    private var bossHotKeyRef: EventHotKeyRef?

    @ObservationIgnored
    private var globalFlagsMonitor: Any?
    @ObservationIgnored
    private var localFlagsMonitor: Any?
    @ObservationIgnored
    private var globalMouseMonitor: Any?
    @ObservationIgnored
    private var localMouseMonitor: Any?

    @ObservationIgnored
    private var peekGuardTask: Task<Void, Never>?
    @ObservationIgnored
    private var idleMonitorTask: Task<Void, Never>?
    @ObservationIgnored
    private var mouseCoalesceTask: Task<Void, Never>?
    /// 跨线程高频鼠标事件合帧门控，确保 500Hz~1000Hz 外接鼠标每帧最多触发一次主线程调度
    @ObservationIgnored
    private let mouseDispatchPendingLock = OSAllocatedUnfairLock(initialState: false)
    @ObservationIgnored
    private var lastMouseEmitTime: CFTimeInterval = 0
    /// 鼠标移动最小合帧间隔（约 120Hz，8ms）
    private static let mouseCoalesceInterval: CFTimeInterval = 0.008

    /// 秒级离座静置采样缓存（避免高频鼠标路径重复调用 9 次内核 CGEventSource）
    @ObservationIgnored
    private var cachedSystemIdleSeconds: Double = 0
    @ObservationIgnored
    private var lastSystemIdleSampleTime: CFTimeInterval = 0
    @ObservationIgnored
    private var cachedKeyboardIdleSeconds: Double = .greatestFiniteMagnitude
    @ObservationIgnored
    private var lastKeyboardIdleSampleTime: CFTimeInterval = 0
    private static let idleSampleCacheTTL: CFTimeInterval = 0.35

    /// 记录最近一次达到有效位移（>= 4pt）的鼠标锚点与时间，防止高 DPI 鼠标传感器微抖或 0px 合成事件重置静置计时
    @ObservationIgnored
    private var lastSignificantMouseLocation: CGPoint = NSEvent.mouseLocation
    @ObservationIgnored
    private var lastSignificantMouseMoveAt: Date = Date()
    private static let significantMouseMoveThreshold: CGFloat = 4.0

    /// 防单键/快捷键误触的打字节奏状态（零输入监控权限）
    @ObservationIgnored
    private var lastObservedKeyDownIdle: Double = .greatestFiniteMagnitude
    @ObservationIgnored
    private var lastShortcutModifierSeenAt: Date = .distantPast
    @ObservationIgnored
    private var recentUnmodifiedKeystrokeDates: [Date] = []
    @ObservationIgnored
    private var typingRevealExpiresAt: Date?

    public init() {}

    // MARK: - 生命周期与动态参数更新

    /// 启动全局热键与事件监听服务
    public func start(bossKey: HotKeyCombo, peekModifier: PeekModifierKey, needsIdleMonitoring: Bool) {
        guard !isStarted else { return }
        isStarted = true
        self.currentBossKey = bossKey
        self.currentPeekModifier = peekModifier
        self.needsIdleMonitoring = needsIdleMonitoring
        self.lastSignificantMouseLocation = NSEvent.mouseLocation
        self.lastSignificantMouseMoveAt = Date()

        installCarbonHotKeyHandler()
        registerBossKey(bossKey)
        installFlagsMonitors()
        reconcileActivePollingTasks()
        AppLogger.hotkey.notice("全局热键与透视服务已启动: bossKey=\(bossKey.displayText, privacy: .public), peek=\(peekModifier.displayName, privacy: .public)")
    }

    /// 彻底停止服务并释放全部系统热键与事件监听器
    public func stop() {
        guard isStarted else { return }
        isStarted = false
        hasVisibleProtectedWindows = false
        needsTypingRevealMonitoring = false
        isBossLocked = false
        isBossKeySuspendedForRecording = false
        bossKeyRegistrationFailed = false
        cachedSystemIdleSeconds = 0
        lastSystemIdleSampleTime = 0
        cachedKeyboardIdleSeconds = .greatestFiniteMagnitude
        lastKeyboardIdleSampleTime = 0
        lastMouseEmitTime = 0

        stopPeekGuardTask()
        stopIdleMonitorTask()
        uninstallMouseMonitors()
        uninstallFlagsMonitors()
        unregisterBossKey()
        removeCarbonHotKeyHandler()

        if isPeeking {
            isPeeking = false
            onPeekingChanged?(false)
        }
        if isRecentlyTyping {
            isRecentlyTyping = false
        }
        resetTypingRevealTracking()
        AppLogger.hotkey.notice("全局热键与透视服务已停止")
    }

    /// 热更新一键老板键组合（设置页改键后立即生效）
    public func updateBossKey(_ combo: HotKeyCombo) {
        guard combo != currentBossKey else { return }
        currentBossKey = combo
        guard isStarted else { return }
        unregisterBossKey()
        if !isBossKeySuspendedForRecording {
            registerBossKey(combo)
        }
    }

    /// 快捷键录制期间临时挂起当前全局老板键，避免重录相同组合键时误触锁屏
    public func setBossKeySuspendedForRecording(_ suspended: Bool) {
        guard isBossKeySuspendedForRecording != suspended else { return }
        isBossKeySuspendedForRecording = suspended
        guard isStarted else { return }
        if suspended {
            unregisterBossKey()
        } else {
            registerBossKey(currentBossKey)
        }
    }

    /// 热更新按住临时透视物理修饰键
    public func updatePeekModifier(_ modifier: PeekModifierKey) {
        guard modifier != currentPeekModifier else { return }
        currentPeekModifier = modifier
        guard isStarted else { return }
        syncPeekKeyStateNow()
    }

    /// 辅助功能权限从无变有后重建全局事件监听器，避免启动前未授权导致监听器永久静默
    public func refreshGlobalMonitorsAfterTrustChange() {
        guard isStarted else { return }
        uninstallFlagsMonitors()
        installFlagsMonitors()
        if hasVisibleProtectedWindows {
            uninstallMouseMonitors()
            installMouseMonitorsIfNeeded()
        }
        syncPeekKeyStateNow()
    }

    /// 更新当前屏幕上是否存在可见受保护窗口（无可见窗口时自动停止鼠标监听与键位保底任务，零空转）
    public func setVisibleProtectedWindowPresence(
        _ present: Bool,
        needsIdleMonitoring: Bool,
        needsTypingRevealMonitoring: Bool = false,
        isBossLocked: Bool = false
    ) {
        let changed = (hasVisibleProtectedWindows != present)
            || (self.needsIdleMonitoring != needsIdleMonitoring)
            || (self.needsTypingRevealMonitoring != needsTypingRevealMonitoring)
            || (self.isBossLocked != isBossLocked)
        hasVisibleProtectedWindows = present
        self.needsIdleMonitoring = needsIdleMonitoring
        self.needsTypingRevealMonitoring = needsTypingRevealMonitoring
        self.isBossLocked = isBossLocked
        guard isStarted, changed else { return }
        reconcileActivePollingTasks()
    }

    /// 仅采样普通字符/功能键（keyDown，不含修饰键切换）的静置秒数，避免按快捷键时误亮打字清晰区
    public func sampleTypingKeyDownIdleSeconds() -> Double {
        CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown)
    }

    /// 采样距上次物理键盘按键（不含鼠标移动）的静置秒数，供“鼠标移出超时”精准识别持续打字防误杀
    public func sampleKeyboardIdleSeconds(forceRefresh: Bool = false) -> Double {
        let now = CACurrentMediaTime()
        if !forceRefresh && (now - lastKeyboardIdleSampleTime) < Self.idleSampleCacheTTL {
            return cachedKeyboardIdleSeconds
        }
        let keyIdle = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown)
        let flagsIdle = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .flagsChanged)
        let value = min(keyIdle, flagsIdle)
        cachedKeyboardIdleSeconds = value
        lastKeyboardIdleSampleTime = now
        return value
    }

    /// 主动采样一次免疫鼠标微抖的系统级真实键鼠静置秒数（融合按键、点击、滚轮与 >= 4pt 有效光标移动）
    public func sampleSystemIdleSeconds(forceRefresh: Bool = false) -> Double {
        let moved = updateSignificantMouseMovementIfNeeded(at: NSEvent.mouseLocation)
        let now = CACurrentMediaTime()
        if moved {
            cachedSystemIdleSeconds = 0
            lastSystemIdleSampleTime = now
            return 0
        }
        if !forceRefresh && (now - lastSystemIdleSampleTime) < Self.idleSampleCacheTTL {
            return cachedSystemIdleSeconds
        }
        let keyIdle = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown)
        let flagsIdle = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .flagsChanged)
        let leftClickIdle = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .leftMouseDown)
        let rightClickIdle = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .rightMouseDown)
        let otherClickIdle = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .otherMouseDown)
        let scrollIdle = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .scrollWheel)
        let dragIdle = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .leftMouseDragged)
        let significantMoveIdle = max(0, Date().timeIntervalSince(lastSignificantMouseMoveAt))

        let value = min(
            min(keyIdle, flagsIdle),
            min(
                min(leftClickIdle, rightClickIdle),
                min(min(otherClickIdle, scrollIdle), min(dragIdle, significantMoveIdle))
            )
        )
        cachedSystemIdleSeconds = value
        lastSystemIdleSampleTime = now
        return value
    }

    @discardableResult
    private func updateSignificantMouseMovementIfNeeded(at location: CGPoint) -> Bool {
        let distance = hypot(
            location.x - lastSignificantMouseLocation.x,
            location.y - lastSignificantMouseLocation.y
        )
        if distance >= Self.significantMouseMoveThreshold {
            lastSignificantMouseLocation = location
            lastSignificantMouseMoveAt = Date()
            return true
        }
        return false
    }

    // MARK: - Carbon 全局老板键注册（零输入监控权限）

    private func installCarbonHotKeyHandler() {
        guard hotKeyHandlerRef == nil else { return }
        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: OSType(kEventHotKeyPressed)
        )
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let callback: EventHandlerUPP = { _, eventRef, userData -> OSStatus in
            guard let eventRef, let userData else { return OSStatus(eventNotHandledErr) }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                eventRef,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            guard status == noErr,
                  hotKeyID.signature == HotKeyAndPeekService.hotKeySignature,
                  hotKeyID.id == HotKeyAndPeekService.bossHotKeyID else {
                return OSStatus(eventNotHandledErr)
            }

            MainActor.assumeIsolated {
                let service = Unmanaged<HotKeyAndPeekService>.fromOpaque(userData).takeUnretainedValue()
                service.handleBossKeyTriggered()
            }
            return noErr
        }

        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            1,
            &eventSpec,
            refcon,
            &hotKeyHandlerRef
        )
        if installStatus != noErr {
            AppLogger.hotkey.error("安装 Carbon 热键事件处理器失败: status=\(installStatus, privacy: .public)")
        }
    }

    private func removeCarbonHotKeyHandler() {
        if let handler = hotKeyHandlerRef {
            RemoveEventHandler(handler)
            hotKeyHandlerRef = nil
        }
    }

    private func registerBossKey(_ combo: HotKeyCombo) {
        let hotKeyID = EventHotKeyID(signature: Self.hotKeySignature, id: Self.bossHotKeyID)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            combo.keyCode,
            combo.carbonModifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if status == noErr, let ref {
            bossHotKeyRef = ref
            bossKeyRegistrationFailed = false
            AppLogger.hotkey.info("老板键注册成功: \(combo.displayText, privacy: .public)")
        } else {
            bossHotKeyRef = nil
            bossKeyRegistrationFailed = true
            AppLogger.hotkey.error("老板键注册失败（可能被系统或其他应用占用）: \(combo.displayText, privacy: .public), status=\(status, privacy: .public)")
        }
    }

    private func unregisterBossKey() {
        if let ref = bossHotKeyRef {
            UnregisterEventHotKey(ref)
            bossHotKeyRef = nil
        }
    }

    private func handleBossKeyTriggered() {
        guard isStarted else { return }
        AppLogger.hotkey.notice("触发全局老板键: \(self.currentBossKey.displayText, privacy: .public)")
        onBossKeyPressed?()
    }

    // MARK: - 按住临时透视（零输入监控权限：IOKit 左右独立硬件修饰键掩码 + 防卡死核对）

    private func installFlagsMonitors() {
        if globalFlagsMonitor == nil {
            globalFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
                // 优先读取底层 CGEvent 完整 64 位标志位（完整保留低 16 位 IOKit 左右独立修饰键掩码）
                let rawFlags = event.cgEvent?.flags.rawValue
                let keyCode = event.keyCode
                let hasControl = event.modifierFlags.contains(.control)
                let hasOption = event.modifierFlags.contains(.option)
                let hasCommand = event.modifierFlags.contains(.command)
                let hasFunction = event.modifierFlags.contains(.function)
                Task { @MainActor [weak self] in
                    self?.handleFlagsChangedEvent(
                        cgRawFlags: rawFlags,
                        keyCode: keyCode,
                        hasControl: hasControl,
                        hasOption: hasOption,
                        hasCommand: hasCommand,
                        hasFunction: hasFunction
                    )
                }
            }
        }
        if localFlagsMonitor == nil {
            localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
                let rawFlags = event.cgEvent?.flags.rawValue
                self?.handleFlagsChangedEvent(
                    cgRawFlags: rawFlags,
                    keyCode: event.keyCode,
                    hasControl: event.modifierFlags.contains(.control),
                    hasOption: event.modifierFlags.contains(.option),
                    hasCommand: event.modifierFlags.contains(.command),
                    hasFunction: event.modifierFlags.contains(.function)
                )
                return event
            }
        }
    }

    private func uninstallFlagsMonitors() {
        if let monitor = globalFlagsMonitor {
            NSEvent.removeMonitor(monitor)
            globalFlagsMonitor = nil
        }
        if let monitor = localFlagsMonitor {
            NSEvent.removeMonitor(monitor)
            localFlagsMonitor = nil
        }
    }

    private func handleFlagsChangedEvent(
        cgRawFlags: UInt64?,
        keyCode: UInt16,
        hasControl: Bool,
        hasOption: Bool,
        hasCommand: Bool,
        hasFunction: Bool
    ) {
        guard isStarted else { return }
        let pressed: Bool
        if let cgRawFlags {
            pressed = (cgRawFlags & currentPeekModifier.deviceFlagMask) != 0
        } else if keyCode == currentPeekModifier.virtualKeyCode {
            switch currentPeekModifier {
            case .rightControl: pressed = hasControl
            case .rightOption: pressed = hasOption
            case .rightCommand: pressed = hasCommand
            case .functionKey: pressed = hasFunction
            }
        } else {
            pressed = queryPhysicalPeekKeyPressed()
        }
        applyPeekState(hasVisibleProtectedWindows && !isBossLocked && pressed)
    }

    /// 通过 CGEventSource.flagsState 读取系统修饰键状态，并用 IOKit 硬件左右独立掩码精准区分左右键
    /// 相比 CGEventSource.keyState，该接口无需“输入监控”权限，在 macOS 26 仅授“辅助功能”下 100% 可用
    private func queryPhysicalPeekKeyPressed() -> Bool {
        let mask = currentPeekModifier.deviceFlagMask
        let hidRaw = CGEventSource.flagsState(.hidSystemState).rawValue
        let combinedRaw = CGEventSource.flagsState(.combinedSessionState).rawValue
        if ((hidRaw | combinedRaw) & mask) != 0 {
            return true
        }
        if currentPeekModifier == .functionKey {
            return NSEvent.modifierFlags.contains(.function)
        }
        return false
    }

    private func syncPeekKeyStateNow() {
        guard isStarted else { return }
        let pressed = hasVisibleProtectedWindows && !isBossLocked && queryPhysicalPeekKeyPressed()
        applyPeekState(pressed)
    }

    private func applyPeekState(_ pressed: Bool) {
        guard pressed != isPeeking else { return }
        isPeeking = pressed
        AppLogger.hotkey.info("临时透视键状态变化: peeking=\(pressed, privacy: .public), key=\(self.currentPeekModifier.displayName, privacy: .public)")
        reconcileActivePollingTasks()
        onPeekingChanged?(pressed)
    }

    // MARK: - 按需鼠标监听与后台轻保底任务（日常静默零高频空转）

    private func reconcileActivePollingTasks() {
        if hasVisibleProtectedWindows {
            installMouseMonitorsIfNeeded()
            if isBossLocked {
                stopPeekGuardTask()
                if isPeeking {
                    isPeeking = false
                    onPeekingChanged?(false)
                }
                clearTypingRevealStateIfNeeded(notify: true)
            } else {
                if !needsTypingRevealMonitoring {
                    // 目标窗口已离开前台或关闭“仅打字时显现”，立刻清零打字态防后续切换误亮
                    clearTypingRevealStateIfNeeded(notify: true)
                }
                // 仅在“正按住透视键防松手丢事件”或“前台正是仅打字显现主窗”时才开启 70ms 轮询，平时彻底零唤醒
                if isPeeking || needsTypingRevealMonitoring {
                    startPeekGuardTaskIfNeeded()
                    if needsTypingRevealMonitoring {
                        syncTypingRevealStateNow()
                    }
                } else {
                    stopPeekGuardTask()
                }
            }
            if needsIdleMonitoring {
                startIdleMonitorTaskIfNeeded()
            } else {
                stopIdleMonitorTask()
            }
        } else {
            uninstallMouseMonitors()
            stopPeekGuardTask()
            stopIdleMonitorTask()
            if isPeeking {
                isPeeking = false
                onPeekingChanged?(false)
            }
            clearTypingRevealStateIfNeeded(notify: true)
        }
    }

    private func clearTypingRevealStateIfNeeded(notify: Bool) {
        resetTypingRevealTracking()
        if isRecentlyTyping {
            isRecentlyTyping = false
            if notify {
                onTypingRevealChanged?(false)
            }
        }
    }

    private func installMouseMonitorsIfNeeded() {
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .scrollWheel, .leftMouseDragged, .rightMouseDragged]
        if globalMouseMonitor == nil {
            let pendingLock = mouseDispatchPendingLock
            globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] _ in
                let shouldSchedule = pendingLock.withLock { pending -> Bool in
                    if pending { return false }
                    pending = true
                    return true
                }
                guard shouldSchedule else { return }
                Task { @MainActor [weak self] in
                    self?.consumeScheduledMouseEvent()
                }
            }
        }
        if localMouseMonitor == nil {
            localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
                self?.scheduleLocalMouseEvent()
                return event
            }
        }
    }

    private func uninstallMouseMonitors() {
        mouseCoalesceTask?.cancel()
        mouseCoalesceTask = nil
        mouseDispatchPendingLock.withLock { $0 = false }
        if let monitor = globalMouseMonitor {
            NSEvent.removeMonitor(monitor)
            globalMouseMonitor = nil
        }
        if let monitor = localMouseMonitor {
            NSEvent.removeMonitor(monitor)
            localMouseMonitor = nil
        }
    }

    private func consumeScheduledMouseEvent() {
        mouseDispatchPendingLock.withLock { $0 = false }
        scheduleLocalMouseEvent()
    }

    private func scheduleLocalMouseEvent() {
        guard isStarted, hasVisibleProtectedWindows else { return }
        let now = CACurrentMediaTime()
        let elapsed = now - lastMouseEmitTime
        if elapsed >= Self.mouseCoalesceInterval {
            mouseCoalesceTask?.cancel()
            mouseCoalesceTask = nil
            emitCoalescedMouseActivity(at: now)
        } else if mouseCoalesceTask == nil {
            let remainingMs = max(1, Int(((Self.mouseCoalesceInterval - elapsed) * 1000).rounded(.up)))
            mouseCoalesceTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(remainingMs))
                } catch {
                    return
                }
                guard let self, self.isStarted, self.hasVisibleProtectedWindows else { return }
                self.mouseCoalesceTask = nil
                self.emitCoalescedMouseActivity(at: CACurrentMediaTime())
            }
        }
    }

    private func emitCoalescedMouseActivity(at timestamp: CFTimeInterval) {
        lastMouseEmitTime = timestamp
        let loc = NSEvent.mouseLocation
        currentMouseLocation = loc
        if updateSignificantMouseMovementIfNeeded(at: loc) {
            cachedSystemIdleSeconds = 0
            lastSystemIdleSampleTime = timestamp
        }
        onMouseActivity?(loc)
    }

    /// 仅在“按住透视防松手丢事件”或“前台正是仅打字显现主窗”期间按需运行 70ms 硬件键位轻校验
    private func startPeekGuardTaskIfNeeded() {
        guard peekGuardTask == nil else { return }
        peekGuardTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(70))
                } catch {
                    break
                }
                guard let self,
                      self.isStarted,
                      self.hasVisibleProtectedWindows,
                      !self.isBossLocked,
                      (self.isPeeking || self.needsTypingRevealMonitoring) else {
                    break
                }
                if self.isPeeking {
                    self.syncPeekKeyStateNow()
                }
                if self.needsTypingRevealMonitoring {
                    self.syncTypingRevealStateNow()
                }
            }
        }
    }

    private func resetTypingRevealTracking() {
        lastObservedKeyDownIdle = .greatestFiniteMagnitude
        lastShortcutModifierSeenAt = .distantPast
        recentUnmodifiedKeystrokeDates.removeAll()
        typingRevealExpiresAt = nil
    }

    /// 零输入监控权限防误触打字识别：
    /// 1. 过滤携带 Command/Control/Option 的快捷键组合及松键后 450ms 冷却期，彻底杜绝截屏/复制/切窗误亮；
    /// 2. 未亮起前必须 1.0 秒内连续敲击 >= 3 下无修饰键才视为真正打字（随便点鼠标、按 Esc 或误碰 1~2 下绝不亮）；
    /// 3. 亮起后每次续打按键均延长 4 秒，停手 4 秒自动平滑合拢
    private func syncTypingRevealStateNow() {
        guard isStarted, hasVisibleProtectedWindows, !isBossLocked, needsTypingRevealMonitoring else {
            resetTypingRevealTracking()
            if isRecentlyTyping {
                isRecentlyTyping = false
                onTypingRevealChanged?(false)
            }
            return
        }

        let now = Date()
        let flags = CGEventSource.flagsState(.hidSystemState)
            .union(CGEventSource.flagsState(.combinedSessionState))
        let hasShortcutModifier = flags.contains(.maskCommand)
            || flags.contains(.maskControl)
            || flags.contains(.maskAlternate)
        if hasShortcutModifier {
            lastShortcutModifierSeenAt = now
        }

        let keyDownIdle = sampleTypingKeyDownIdleSeconds()
        let detectedNewKeystroke = (keyDownIdle + 0.015 < lastObservedKeyDownIdle)
            || (lastObservedKeyDownIdle == .greatestFiniteMagnitude && keyDownIdle < 0.08)
        lastObservedKeyDownIdle = keyDownIdle

        let inModifierCooldown = hasShortcutModifier
            || now.timeIntervalSince(lastShortcutModifierSeenAt) < Self.shortcutModifierCooldownSeconds

        if detectedNewKeystroke && !inModifierCooldown {
            if isRecentlyTyping {
                // 已在打字态中，任意续打按键均延长 4 秒保持时间
                typingRevealExpiresAt = now.addingTimeInterval(Self.typingRevealHoldSeconds)
            } else {
                recentUnmodifiedKeystrokeDates.append(now)
                let cutoff = now.addingTimeInterval(-Self.typingBurstWindowSeconds)
                recentUnmodifiedKeystrokeDates.removeAll { $0 < cutoff }
                if recentUnmodifiedKeystrokeDates.count >= 3 {
                    typingRevealExpiresAt = now.addingTimeInterval(Self.typingRevealHoldSeconds)
                    recentUnmodifiedKeystrokeDates.removeAll()
                }
            }
        }

        let typingActive: Bool
        if let expiresAt = typingRevealExpiresAt, now < expiresAt {
            typingActive = true
        } else {
            typingRevealExpiresAt = nil
            typingActive = false
        }

        guard typingActive != isRecentlyTyping else { return }
        isRecentlyTyping = typingActive
        onTypingRevealChanged?(typingActive)
    }

    private func stopPeekGuardTask() {
        peekGuardTask?.cancel()
        peekGuardTask = nil
    }

    private func startIdleMonitorTaskIfNeeded() {
        guard idleMonitorTask == nil else { return }
        idleMonitorTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(1))
                } catch {
                    break
                }
                guard let self, self.isStarted, self.hasVisibleProtectedWindows else { break }
                if self.shouldSkipIdleSampling?() == true {
                    continue
                }
                let idle = self.sampleSystemIdleSeconds(forceRefresh: true)
                _ = self.sampleKeyboardIdleSeconds(forceRefresh: true)
                self.onIdleTick?(idle)
            }
        }
    }

    private func stopIdleMonitorTask() {
        idleMonitorTask?.cancel()
        idleMonitorTask = nil
    }
}
