import AppKit
import CoreGraphics
import Foundation
import Observation
import QuartzCore

/// 单窗防窥状态机与全局协调中枢
/// 严格执行状态优先级：老板键锁定 > 清晰区编辑态 > 按住临时透视 > 前台/超时 > 双屏悬停唤醒 > 失焦全窗强防窥
@MainActor
@Observable
public final class PrivacyStateCoordinator {
    /// 一键老板键是否正处于严格锁死状态
    public private(set) var isBossLocked: Bool = false
    /// 当前是否处于有效临时透视态（老板键锁定时强制为 false）
    public private(set) var isEffectivePeeking: Bool = false
    /// 当前通过双屏鼠标悬停免点击唤醒的窗口编号
    public private(set) var hoverAwakeWindowID: CGWindowID?
    /// 每个受保护窗口当前的防窥阶段（供菜单栏状态徽标实时绑定）
    public private(set) var windowPhases: [CGWindowID: WindowPrivacyPhase] = [:]

    /// 菜单栏快调弹窗是否处于打开状态
    public private(set) var isMenuBarPopoverOpen: Bool = false
    /// 独立偏好设置窗口是否处于前台聚焦状态
    public private(set) var isSettingsWindowFocused: Bool = false

    /// 设置页左侧当前正在预览调节的规则（仅在“受保护规则”页签生效，避免点开设置页点亮其他后台摸鱼窗）
    public var previewingRuleIDInSettings: UUID? = nil {
        didSet {
            guard previewingRuleIDInSettings != oldValue else { return }
            recomputeAndSyncOverlays()
        }
    }

    /// 设置页主动开启“实时预览失焦效果”开关（关闭设置窗或切页后自动复位为 false）
    public var isPreviewingUnfocusedShield: Bool = false {
        didSet {
            guard isPreviewingUnfocusedShield != oldValue else { return }
            recomputeAndSyncOverlays()
        }
    }

    /// 打开菜单栏弹窗前原本处于前台的应用 PID（仅豁免该应用不因点击菜单栏而失焦闪糊）
    @ObservationIgnored
    private var foregroundPIDBeforePopover: pid_t?
    /// 用户在菜单栏弹窗中主动动手调参的目标规则（仅该规则临时预览，其余副屏窗口死守失焦全遮）
    @ObservationIgnored
    private var activelyAdjustingRuleIDInPopover: UUID?

    /// 菜单栏快调弹窗优先自动对准的规则（优先匹配打开弹窗前刚处于系统前台的应用，其次悬停唤醒窗口）
    public var preferredRuleIDForPopover: UUID? {
        let windows = windowTracker.trackedWindows
        if let prevFrontPID = foregroundPIDBeforePopover,
           let matched = windows.first(where: { $0.ownerPID == prevFrontPID && $0.isMainWindow })
               ?? windows.first(where: { $0.ownerPID == prevFrontPID }),
           let ruleID = matched.matchedRuleID {
            return ruleID
        }
        if let active = windows.first(where: { $0.isAppActive })
            ?? windows.first(where: { $0.windowID == hoverAwakeWindowID })
            ?? windows.first,
           let ruleID = active.matchedRuleID {
            return ruleID
        }
        return nil
    }

    /// 老板键、透视或启停态变化时通知状态栏刷新图标
    @ObservationIgnored
    public var onStatusAppearanceChanged: (() -> Void)?

    public let configStore: ConfigStore
    public let permissionMonitor: PermissionMonitor
    public let windowTracker: WindowTracker
    public let overlayPool: OverlayPoolManager
    public let hotKeyService: HotKeyAndPeekService

    @ObservationIgnored
    private var hoverCandidateWindowID: CGWindowID?
    @ObservationIgnored
    private var hoverWakeTask: Task<Void, Never>?
    @ObservationIgnored
    private var hoverLeaveTask: Task<Void, Never>?
    /// 记录前台激活窗口光标移出起始时间（用于前台鼠标移出超时，打字期间自动重置防误杀）
    @ObservationIgnored
    private var foregroundMouseLeftSince: [CGWindowID: Date] = [:]
    @ObservationIgnored
    private var lastPhaseByWindowID: [CGWindowID: WindowPrivacyPhase] = [:]
    @ObservationIgnored
    private var lastClearVisibleByWindowID: [CGWindowID: Bool] = [:]
    /// 记录上一帧鼠标是否停留在各前台可见窗口内，供高频鼠标移动零重算短路判定
    @ObservationIgnored
    private var lastMouseInsideActiveWindowIDs: Set<CGWindowID> = []
    /// 记录是否处于全局静置超时加深态，确保用户再次移动鼠标时首帧立即唤醒不被短路
    @ObservationIgnored
    private var wasGloballyIdleTimedOut: Bool = false
    /// 点击失焦受保护窗后短暂维持预抬升的窗口编号与截止时间（覆盖点击到系统激活的 ~250ms 过渡窗口）
    @ObservationIgnored
    private var preElevatedWindowID: CGWindowID?
    @ObservationIgnored
    private var preElevatedUntil: CFTimeInterval = 0
    /// 鼠标移入旧遮挡区域时的轻量遮挡探针节流时间戳与最小间隔（秒）
    @ObservationIgnored
    private var lastMouseOcclusionProbeTime: CFTimeInterval = 0
    private static let mouseOcclusionProbeIntervalSeconds: CFTimeInterval = 0.30
    @ObservationIgnored
    private var isStarted = false
    /// 显式记录服务已停止，防止停止瞬间尚未取消的异步事件或回调重入创建遮罩
    @ObservationIgnored
    private var isStopped = false

    public init(
        configStore: ConfigStore,
        permissionMonitor: PermissionMonitor,
        windowTracker: WindowTracker,
        overlayPool: OverlayPoolManager,
        hotKeyService: HotKeyAndPeekService
    ) {
        self.configStore = configStore
        self.permissionMonitor = permissionMonitor
        self.windowTracker = windowTracker
        self.overlayPool = overlayPool
        self.hotKeyService = hotKeyService
        bindServiceCallbacks()
    }

    // MARK: - 生命周期与配置联动

    public func start() {
        guard !isStarted else { return }
        isStarted = true
        isStopped = false

        let settings = configStore.globalSettings
        hotKeyService.start(
            bossKey: settings.bossKey,
            peekModifier: settings.peekModifier,
            needsIdleMonitoring: settings.autoShieldOnIdle || settings.autoShieldOnMouseLeave
        )
        permissionMonitor.startMonitoring()
        syncRunningState()
    }

    public func stop() {
        guard isStarted else { return }
        isStarted = false
        isStopped = true
        clearHoverTimersAndState()
        foregroundMouseLeftSince.removeAll()
        lastPhaseByWindowID.removeAll()
        lastClearVisibleByWindowID.removeAll()
        lastMouseInsideActiveWindowIDs.removeAll()
        wasGloballyIdleTimedOut = false
        preElevatedWindowID = nil
        preElevatedUntil = 0
        lastMouseOcclusionProbeTime = 0
        windowPhases.removeAll()
        isBossLocked = false
        isEffectivePeeking = false
        isMenuBarPopoverOpen = false
        isSettingsWindowFocused = false
        foregroundPIDBeforePopover = nil
        activelyAdjustingRuleIDInPopover = nil
        previewingRuleIDInSettings = nil
        isPreviewingUnfocusedShield = false

        hotKeyService.stop()
        windowTracker.stop()
        overlayPool.destroyAll()
        permissionMonitor.stopMonitoring()
    }

    /// 菜单栏或设置页修改规则与全局配置后调用（按变更作用域精准分流，拖滑块改暗度绝不触发全量窗口观察者重建）
    public func handleConfigurationChanged(_ changeKind: ConfigChangeKind = .trackingTargetsChanged) {
        let settings = configStore.globalSettings
        hotKeyService.updateBossKey(settings.bossKey)
        hotKeyService.updatePeekModifier(settings.peekModifier)

        syncRunningState()
        if changeKind == .trackingTargetsChanged {
            windowTracker.reloadConfiguration()
        }
        let windows = windowTracker.trackedWindows
        hotKeyService.setVisibleProtectedWindowPresence(
            !windows.isEmpty,
            needsIdleMonitoring: settings.autoShieldOnIdle || settings.autoShieldOnMouseLeave,
            needsTypingRevealMonitoring: needsForegroundTypingRevealMonitoring(in: windows),
            isBossLocked: isBossLocked
        )
        recomputeAndSyncOverlays()
        onStatusAppearanceChanged?()
    }

    /// 主动刷新权限与窗口快照
    public func refreshNow() {
        permissionMonitor.refreshStatus()
        syncRunningState()
        windowTracker.requestRefresh()
        recomputeAndSyncOverlays()
    }

    /// 供设置窗口显隐、移动、缩放及子弹窗开关时触发遮挡矩形即时重算
    public func requestWindowRefresh(withSettledFollowUp: Bool = false) {
        windowTracker.requestRefresh(withSettledFollowUp: withSettledFollowUp)
    }

    /// 供设置窗口拖动/缩放期间轻量刷新遮挡几何，不引发跨进程全量重扫
    public func requestFastGeometryRefresh() {
        windowTracker.requestFastGeometryRefresh()
    }

    /// 打开菜单栏弹窗之前记录当前前台应用（此时尚未切焦点至私幕，防止副屏原本糊严实的窗口意外亮起）
    public func prepareForMenuBarPopoverOpen() {
        let selfPID = getpid()
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        foregroundPIDBeforePopover = (frontPID != selfPID) ? frontPID : nil
        activelyAdjustingRuleIDInPopover = nil
    }

    /// 更新菜单栏弹窗显示状态
    public func setMenuBarPopoverOpen(_ open: Bool) {
        guard isMenuBarPopoverOpen != open else { return }
        isMenuBarPopoverOpen = open
        if !open {
            foregroundPIDBeforePopover = nil
            activelyAdjustingRuleIDInPopover = nil
        }
        recomputeAndSyncOverlays()
    }

    /// 标记用户在菜单栏弹窗中开始主动调节指定规则的参数，仅对该规则提供所见即所得预览
    public func markPopoverActivelyAdjustingRule(_ ruleID: UUID) {
        guard isMenuBarPopoverOpen, activelyAdjustingRuleIDInPopover != ruleID else { return }
        activelyAdjustingRuleIDInPopover = ruleID
        recomputeAndSyncOverlays()
    }

    /// 更新独立偏好设置窗口的聚焦状态
    public func setSettingsWindowFocused(_ focused: Bool) {
        guard isSettingsWindowFocused != focused else { return }
        isSettingsWindowFocused = focused
        if !focused && isPreviewingUnfocusedShield {
            isPreviewingUnfocusedShield = false
        }
        recomputeAndSyncOverlays()
    }

    // MARK: - 一键老板键控制

    public func toggleBossLock() {
        setBossLocked(!isBossLocked)
    }

    public func setBossLocked(_ locked: Bool) {
        guard isBossLocked != locked else { return }
        isBossLocked = locked
        AppLogger.lifecycle.notice("一键老板键锁定状态变更: locked=\(locked, privacy: .public)")

        if locked {
            // 老板键拥有最高优先级：立即终止编辑态、强制清零双屏悬停与临时透视
            if overlayPool.isEditingRegion {
                overlayPool.cancelRegionEditing()
            }
            clearHoverTimersAndState()
            isEffectivePeeking = false
        } else {
            isEffectivePeeking = hotKeyService.isPeeking
        }

        let windows = windowTracker.trackedWindows
        let settings = configStore.globalSettings
        hotKeyService.setVisibleProtectedWindowPresence(
            !windows.isEmpty,
            needsIdleMonitoring: settings.autoShieldOnIdle || settings.autoShieldOnMouseLeave,
            needsTypingRevealMonitoring: needsForegroundTypingRevealMonitoring(in: windows),
            isBossLocked: isBossLocked
        )
        recomputeAndSyncOverlays()
        onStatusAppearanceChanged?()
    }

    // MARK: - 清晰区可视化编辑调度

    /// 启动指定规则的清晰区可视化编辑态；若条件不满足则返回友好中文提示文案
    public func beginRegionEditing(for ruleID: UUID, beforePresent: () -> Void) -> String? {
        guard permissionMonitor.isAccessibilityTrusted else {
            return "请先授予“辅助功能”权限后再框选清晰区"
        }
        guard configStore.globalSettings.isGlobalEnabled else {
            return "请先开启顶部防窥总开关后再框选清晰区"
        }
        guard let rule = configStore.rules.first(where: { $0.id == ruleID }) else {
            return nil
        }

        if isBossLocked {
            setBossLocked(false)
        }

        let wasRuleDisabled = !rule.isEnabled
        if wasRuleDisabled {
            configStore.toggleRuleEnabled(id: ruleID)
        }
        // 同步刷新一次最新窗口快照，消除刚开启规则或刚新建规则后的异步竞态
        windowTracker.refreshImmediately()

        let targetWindow = windowTracker.trackedWindows.first(where: {
            $0.matchedRuleID == ruleID && $0.isMainWindow
        }) ?? windowTracker.trackedWindows.first(where: {
            $0.matchedRuleID == ruleID
        })

        guard let targetWindow else {
            // 若原规则为关闭态且未找到目标窗口，自动回滚回关闭态，不悄悄帮用户打开
            if wasRuleDisabled {
                configStore.toggleRuleEnabled(id: ruleID)
            }
            if rule.triggerMode == .browserKeywords {
                return "未检测到命中“\(rule.displayName)”的可见浏览器窗口，请先切到目标网页标签"
            }
            return "未检测到“\(rule.displayName)”的可见主窗口，请先打开该应用"
        }

        beforePresent()
        clearHoverTimersAndState()

        let targetApp = NSRunningApplication(processIdentifier: targetWindow.ownerPID)
        targetApp?.activate()

        Task { @MainActor [weak self] in
            let rollbackDisabledRuleIfNeeded: @MainActor (PrivacyStateCoordinator) -> Void = { coordinator in
                if wasRuleDisabled,
                   let current = coordinator.configStore.rules.first(where: { $0.id == ruleID }),
                   current.isEnabled {
                    coordinator.configStore.toggleRuleEnabled(id: ruleID)
                }
            }

            do {
                try await Task.sleep(for: .milliseconds(90))
            } catch {
                if let self { rollbackDisabledRuleIfNeeded(self) }
                return
            }
            guard let self, !self.isStopped else { return }
            guard !self.isBossLocked,
                  self.configStore.globalSettings.isGlobalEnabled else {
                rollbackDisabledRuleIfNeeded(self)
                return
            }
            self.windowTracker.refreshImmediately()

            guard let latestWindow = self.windowTracker.trackedWindows.first(where: {
                $0.windowID == targetWindow.windowID
            }),
            let latestRule = self.configStore.rules.first(where: { $0.id == ruleID }) else {
                rollbackDisabledRuleIfNeeded(self)
                return
            }

            self.overlayPool.beginRegionEditing(
                for: latestWindow,
                rule: latestRule,
                onSave: { [weak self] anchor in
                    guard let self, var updated = self.configStore.rules.first(where: { $0.id == ruleID }) else {
                        return
                    }
                    updated.clearRegionEnabled = true
                    updated.clearRegionAnchor = anchor
                    self.configStore.updateRule(updated)
                    self.configStore.saveImmediately()
                    AppLogger.config.notice("已保存清晰区锚定配置: rule=\(updated.displayName, privacy: .public)")
                },
                onClear: { [weak self] in
                    guard let self, var updated = self.configStore.rules.first(where: { $0.id == ruleID }) else {
                        return
                    }
                    updated.clearRegionEnabled = false
                    self.configStore.updateRule(updated)
                    self.configStore.saveImmediately()
                    AppLogger.config.notice("已清除规则清晰区: rule=\(updated.displayName, privacy: .public)")
                },
                onFinish: { [weak self] in
                    targetApp?.activate()
                    guard let self else { return }
                    self.windowTracker.requestRefresh()
                    self.recomputeAndSyncOverlays()
                }
            )
            self.recomputeAndSyncOverlays()
        }
        return nil
    }

    // MARK: - 服务回调绑定

    private func bindServiceCallbacks() {
        windowTracker.excludedOcclusionWindowIDsProvider = { [weak self] in
            self?.overlayPool.activeOverlayWindowIDs ?? []
        }

        windowTracker.overlaySandwichStateProvider = { [weak self] windowID in
            guard let self,
                  let state = self.overlayPool.sandwichState(for: windowID) else {
                return nil
            }
            let expiredPreElevate = (self.preElevatedWindowID == windowID)
                && (CACurrentMediaTime() >= self.preElevatedUntil)
            return WindowTracker.OverlaySandwichState(
                isInPhysicalSandwich: state.isInPhysicalSandwich,
                overlayWindowNumber: state.overlayWindowNumber,
                needsFullSync: expiredPreElevate
            )
        }

        windowTracker.onDragSessionEnded = { [weak self] in
            self?.handleDragSessionEnded()
        }

        windowTracker.onTargetProcessTerminated = { [weak self] pid in
            self?.handleTargetProcessTerminated(pid: pid)
        }

        windowTracker.onAccessibilityErrorDetected = { [weak self] in
            self?.permissionMonitor.refreshStatus()
        }

        windowTracker.onWindowsUpdated = { [weak self] _ in
            self?.handleWindowsOrMouseChanged()
        }

        windowTracker.onFastOriginSync = { [weak self] fastGeometries in
            guard let self,
                  !self.isStopped,
                  self.permissionMonitor.isAccessibilityTrusted,
                  self.configStore.globalSettings.isGlobalEnabled else {
                return
            }
            self.overlayPool.applyFastDragGeometries(fastGeometries)
        }

        windowTracker.onWillFocusWindowByClick = { [weak self] windowID, targetLayer in
            guard let self,
                  !self.isStopped,
                  self.permissionMonitor.isAccessibilityTrusted,
                  self.configStore.globalSettings.isGlobalEnabled,
                  !self.overlayPool.isEditingRegion else {
                return
            }
            self.preElevatedWindowID = windowID
            self.preElevatedUntil = CACurrentMediaTime() + 0.25
            self.overlayPool.preElevateWindowForClick(windowID, targetLayer: targetLayer)
        }

        windowTracker.onWillFocusOtherAppByClick = { [weak self] in
            guard let self,
                  !self.isStopped,
                  self.permissionMonitor.isAccessibilityTrusted,
                  self.configStore.globalSettings.isGlobalEnabled,
                  !self.overlayPool.isEditingRegion else {
                return
            }
            self.preElevatedWindowID = nil
            self.preElevatedUntil = 0
            let targets = self.windowTracker.trackedWindows
                .filter(\.isAppActive)
                .map { (windowID: $0.windowID, layer: $0.layer) }
            guard !targets.isEmpty else { return }
            self.overlayPool.preDemoteWindowsIntoSandwich(targets)
        }

        windowTracker.onSystemSleepStateChanged = { [weak self] isSleeping in
            guard let self else { return }
            if isSleeping {
                if self.overlayPool.isEditingRegion {
                    self.overlayPool.cancelRegionEditing()
                }
                self.clearHoverTimersAndState()
                self.isEffectivePeeking = false
                self.foregroundMouseLeftSince.removeAll()
                self.onStatusAppearanceChanged?()
            } else {
                self.recomputeAndSyncOverlays()
            }
        }

        configStore.onConfigChanged = { [weak self] changeKind in
            self?.handleConfigurationChanged(changeKind)
        }

        permissionMonitor.onTrustStateChanged = { [weak self] trusted in
            if trusted {
                self?.hotKeyService.refreshGlobalMonitorsAfterTrustChange()
            }
            self?.syncRunningState()
            self?.onStatusAppearanceChanged?()
        }

        hotKeyService.onBossKeyPressed = { [weak self] in
            self?.toggleBossLock()
        }

        hotKeyService.onPeekingChanged = { [weak self] rawPeeking in
            guard let self else { return }
            // 老板键锁死期间严格禁止临时透视
            let effective = rawPeeking && !self.isBossLocked && !self.overlayPool.isEditingRegion
            guard effective != self.isEffectivePeeking else { return }
            self.isEffectivePeeking = effective
            let refreshedByTracker = effective && self.windowTracker.refreshOcclusionsIfNeededForInteraction()
            if !refreshedByTracker {
                self.recomputeAndSyncOverlays()
            }
            self.onStatusAppearanceChanged?()
        }

        hotKeyService.onTypingRevealChanged = { [weak self] _ in
            self?.recomputeAndSyncOverlays()
        }

        hotKeyService.onMouseActivity = { [weak self] loc in
            self?.handleMouseActivityChanged(mouseLocation: loc)
        }

        hotKeyService.onIdleTick = { [weak self] _ in
            self?.handleIdleTick()
        }

        hotKeyService.shouldSkipIdleSampling = { [weak self] in
            self?.windowTracker.isLeftMouseDragging ?? false
        }
    }

    /// 目标应用进程退出时同步清理关联临时状态并彻底销毁热备池中该进程的残留遮罩
    private func handleTargetProcessTerminated(pid: pid_t) {
        if foregroundPIDBeforePopover == pid {
            foregroundPIDBeforePopover = nil
        }
        let remainingIDs = Set(windowTracker.trackedWindows.map(\.windowID))
        if let preID = preElevatedWindowID, !remainingIDs.contains(preID) {
            preElevatedWindowID = nil
            preElevatedUntil = 0
        }
        if let candID = hoverCandidateWindowID, !remainingIDs.contains(candID) {
            hoverWakeTask?.cancel()
            hoverWakeTask = nil
            hoverCandidateWindowID = nil
        }
        if let awakeID = hoverAwakeWindowID, !remainingIDs.contains(awakeID) {
            hoverLeaveTask?.cancel()
            hoverLeaveTask = nil
            hoverAwakeWindowID = nil
        }
        overlayPool.evictWarmStandbyOverlays(forOwnerPID: pid)
    }

    /// 每秒离座静置轻短路：拖拽期或所有受保护窗均已处于失焦全遮/老板锁且无需唤醒复原时直接跳过重算
    private func handleIdleTick() {
        guard !isStopped, !windowTracker.isLeftMouseDragging else { return }
        let windows = windowTracker.trackedWindows
        guard !windows.isEmpty, !isBossLocked else { return }
        let needsRecompute = wasGloballyIdleTimedOut
            || hoverAwakeWindowID != nil
            || windows.contains(where: \.isAppActive)
            || windowPhases.values.contains(where: { $0 == .activeProtected || $0 == .hoverAwake })
        guard needsRecompute else { return }
        recomputeAndSyncOverlays()
    }

    private func syncRunningState() {
        let shouldRun = permissionMonitor.isAccessibilityTrusted && configStore.globalSettings.isGlobalEnabled
        if shouldRun {
            windowTracker.start()
        } else {
            // 主动暂停防窥保护时同步解除老板键锁定，避免重新开启时停留在红色锁死态
            if !configStore.globalSettings.isGlobalEnabled && isBossLocked {
                isBossLocked = false
            }
            clearHoverTimersAndState()
            foregroundMouseLeftSince.removeAll()
            lastPhaseByWindowID.removeAll()
            lastClearVisibleByWindowID.removeAll()
            lastMouseInsideActiveWindowIDs.removeAll()
            wasGloballyIdleTimedOut = false
            preElevatedWindowID = nil
            preElevatedUntil = 0
            lastMouseOcclusionProbeTime = 0
            windowPhases.removeAll()
            isEffectivePeeking = false
            hotKeyService.setVisibleProtectedWindowPresence(
                false,
                needsIdleMonitoring: false,
                needsTypingRevealMonitoring: false,
                isBossLocked: false
            )
            overlayPool.destroyAll()
            windowTracker.stop()
        }
    }

    // MARK: - 双屏悬停免点击唤醒状态机与快照仲裁

    private func handleWindowsOrMouseChanged() {
        guard !isStopped else { return }
        let windows = windowTracker.trackedWindows
        let settings = configStore.globalSettings
        hotKeyService.setVisibleProtectedWindowPresence(
            !windows.isEmpty,
            needsIdleMonitoring: settings.autoShieldOnIdle || settings.autoShieldOnMouseLeave,
            needsTypingRevealMonitoring: needsForegroundTypingRevealMonitoring(in: windows),
            isBossLocked: isBossLocked
        )

        if !windowTracker.isLeftMouseDragging {
            updateHoverWakeState(windows: windows, mouseLocation: NSEvent.mouseLocation)
        }
        recomputeAndSyncOverlays()
    }

    /// 左键拖拽结束后立刻补做一次当前光标位置评估，恢复悬停唤醒、聚光灯与鼠标移出计时
    private func handleDragSessionEnded() {
        guard !isStopped,
              permissionMonitor.isAccessibilityTrusted,
              configStore.globalSettings.isGlobalEnabled else {
            return
        }
        handleMouseActivityChanged(mouseLocation: NSEvent.mouseLocation)
    }

    /// 鼠标移动专属轻路径：拖拽期与未开启聚光灯且未跨越窗口边界时直接短路，避免高频重算遮罩
    private func handleMouseActivityChanged(mouseLocation: CGPoint) {
        guard !isStopped, !windowTracker.isLeftMouseDragging else { return }
        var windows = windowTracker.trackedWindows
        guard !windows.isEmpty else { return }

        let settings = configStore.globalSettings
        let hoverWakeActive = !isBossLocked
            && !overlayPool.isEditingRegion
            && settings.autoShieldOnUnfocus
            && settings.hoverWakeEnabled
        let hasActiveSpotlight = configStore.rules.contains { $0.isEnabled && $0.spotlightEnabled }
        let tracksActiveMouseLeave = settings.autoShieldOnMouseLeave && windows.contains(where: \.isAppActive)

        // 光标进入“旧快照认为被上层挡住”的受保护窗区域时，按 300ms 轻节流校准窗口遮挡，
        // 兜底上层工作窗经快捷键最小化或关闭后的悬停唤醒、聚光灯、透视与移出超时恢复
        if hoverWakeActive || hasActiveSpotlight || isEffectivePeeking || tracksActiveMouseLeave {
            let now = CACurrentMediaTime()
            if (now - lastMouseOcclusionProbeTime) >= Self.mouseOcclusionProbeIntervalSeconds {
                let hasStaleCandidate = windows.contains { win in
                    !win.occlusions.isEmpty
                        && win.appKitFrame.contains(mouseLocation)
                        && !win.containsVisiblePoint(mouseLocation)
                }
                if hasStaleCandidate {
                    lastMouseOcclusionProbeTime = now
                    if windowTracker.refreshOcclusionsIfNeededForInteraction(at: mouseLocation) {
                        // 快照变更已通过 onWindowsUpdated 完成悬停与遮罩重算，直接返回避免重复重算
                        return
                    }
                    windows = windowTracker.trackedWindows
                }
            }
        }

        let previousHoverAwakeID = hoverAwakeWindowID
        updateHoverWakeState(windows: windows, mouseLocation: mouseLocation)

        // 1. 悬停唤醒态变更、按住透视跨窗切目标、或正从全局静置超时中唤醒时，必须立刻重算
        if hoverAwakeWindowID != previousHoverAwakeID || isEffectivePeeking || wasGloballyIdleTimedOut {
            recomputeAndSyncOverlays()
            return
        }

        // 2. 任意可见受保护规则开启了鼠标跟随聚光灯时，必须重算聚光灯中心
        if hasActiveSpotlight {
            recomputeAndSyncOverlays()
            return
        }

        // 3. 仅当前台窗口的光标进出边界发生变化（影响鼠标移出超时重置或触发）时才重算
        let currentInsideActive = computeMouseInsideActiveWindowIDs(at: mouseLocation, in: windows)
        if currentInsideActive != lastMouseInsideActiveWindowIDs {
            recomputeAndSyncOverlays()
        }
    }

    private func computeMouseInsideActiveWindowIDs(
        at mouseGlobal: CGPoint,
        in windows: [TrackedWindowInfo]
    ) -> Set<CGWindowID> {
        var inside = Set<CGWindowID>()
        for win in windows where win.isAppActive && win.containsVisiblePoint(mouseGlobal) {
            inside.insert(win.windowID)
        }
        return inside
    }

    private func updateHoverWakeState(windows: [TrackedWindowInfo], mouseLocation: CGPoint) {
        let settings = configStore.globalSettings
        guard !isBossLocked,
              !overlayPool.isEditingRegion,
              settings.autoShieldOnUnfocus,
              settings.hoverWakeEnabled else {
            clearHoverTimersAndState()
            return
        }

        let visibleIDs = Set(windows.map(\.windowID))
        // 已唤醒窗口若已关闭或切入前台，立即释放其悬停态
        if let awakeID = hoverAwakeWindowID {
            if !visibleIDs.contains(awakeID) ||
                windows.first(where: { $0.windowID == awakeID })?.isAppActive == true {
                hoverLeaveTask?.cancel()
                hoverLeaveTask = nil
                hoverAwakeWindowID = nil
            }
        }

        let hoveredWin = hitVisibleProtectedWindow(at: mouseLocation, in: windows)
        let hoveredUnfocusedID: CGWindowID? = {
            guard let win = hoveredWin, !win.isAppActive, !isWindowPreviewedByOwnUI(win) else { return nil }
            return win.windowID
        }()

        if let targetID = hoveredUnfocusedID {
            if targetID == hoverAwakeWindowID {
                // 鼠标仍在已唤醒窗口内或防抖期内及时返回，保持唤醒
                hoverLeaveTask?.cancel()
                hoverLeaveTask = nil
                hoverWakeTask?.cancel()
                hoverWakeTask = nil
                hoverCandidateWindowID = nil
            } else if hoverCandidateWindowID != targetID {
                // 鼠标刚进入某块失焦副屏窗口，启动防横穿延迟（默认 40ms）
                hoverWakeTask?.cancel()
                hoverCandidateWindowID = targetID
                let delayMs = settings.hoverWakeDelayMs
                hoverWakeTask = Task { [weak self] in
                    if delayMs > 0 {
                        do {
                            try await Task.sleep(for: .milliseconds(delayMs))
                        } catch {
                            return
                        }
                    }
                    guard let self,
                          !self.isBossLocked,
                          !self.overlayPool.isEditingRegion,
                          self.hoverCandidateWindowID == targetID else {
                        return
                    }
                    self.hoverLeaveTask?.cancel()
                    self.hoverLeaveTask = nil
                    self.hoverCandidateWindowID = nil
                    self.hoverWakeTask = nil
                    self.hoverAwakeWindowID = targetID
                    AppLogger.overlay.info("双屏鼠标悬停唤醒窗口: windowID=\(targetID, privacy: .public)")
                    self.recomputeAndSyncOverlays()
                }
            }
        } else {
            // 鼠标已离开所有失焦受保护窗口（如滑回主屏写代码）
            hoverWakeTask?.cancel()
            hoverWakeTask = nil
            hoverCandidateWindowID = nil

            if let awakeID = hoverAwakeWindowID, hoverLeaveTask == nil {
                let leaveDelayMs = settings.hoverLeaveDelayMs
                hoverLeaveTask = Task { [weak self] in
                    if leaveDelayMs > 0 {
                        do {
                            try await Task.sleep(for: .milliseconds(leaveDelayMs))
                        } catch {
                            return
                        }
                    }
                    guard let self, self.hoverAwakeWindowID == awakeID else { return }
                    self.hoverAwakeWindowID = nil
                    self.hoverLeaveTask = nil
                    AppLogger.overlay.info("鼠标移出副屏窗口，恢复失焦强防窥: windowID=\(awakeID, privacy: .public)")
                    self.recomputeAndSyncOverlays()
                }
            }
        }
    }

    private func clearHoverTimersAndState() {
        hoverWakeTask?.cancel()
        hoverWakeTask = nil
        hoverLeaveTask?.cancel()
        hoverLeaveTask = nil
        hoverCandidateWindowID = nil
        hoverAwakeWindowID = nil
    }

    private func hitVisibleProtectedWindow(
        at mouseGlobal: CGPoint,
        in windows: [TrackedWindowInfo]
    ) -> TrackedWindowInfo? {
        let candidates = windows.filter { $0.containsVisiblePoint(mouseGlobal) }
        guard !candidates.isEmpty else { return nil }
        if candidates.count == 1 { return candidates[0] }
        // 若多块受保护窗重叠，严格按系统真实从前到后叠放序命中真正最靠前的窗口
        return candidates.min(by: { $0.zOrderIndex < $1.zOrderIndex })
    }

    /// 汇总全部输入信号，按严格优先级计算单窗渲染快照并同步至对象池
    public func recomputeAndSyncOverlays() {
        guard !isStopped else { return }
        guard permissionMonitor.isAccessibilityTrusted,
              configStore.globalSettings.isGlobalEnabled else {
            overlayPool.destroyAll()
            windowPhases.removeAll()
            return
        }

        let windows = windowTracker.trackedWindows
        let settings = configStore.globalSettings
        let rulesByID = Dictionary(uniqueKeysWithValues: configStore.rules.map { ($0.id, $0) })
        let mouseGlobal = NSEvent.mouseLocation
        let editingWindowID = overlayPool.editingWindowID
        let now = Date()
        let nowMono = CACurrentMediaTime()
        let isLeftDragging = windowTracker.isLeftMouseDragging
        if preElevatedWindowID != nil && nowMono >= preElevatedUntil {
            preElevatedWindowID = nil
            preElevatedUntil = 0
        }
        let idleSeconds = (!isLeftDragging && settings.autoShieldOnIdle)
            ? hotKeyService.sampleSystemIdleSeconds()
            : 0
        let keyboardIdleSeconds = (!isLeftDragging && settings.autoShieldOnMouseLeave)
            ? hotKeyService.sampleKeyboardIdleSeconds()
            : .greatestFiniteMagnitude

        var snapshots: [OverlayRenderSnapshot] = []
        snapshots.reserveCapacity(windows.count)
        var nextPhases: [CGWindowID: WindowPrivacyPhase] = [:]
        var nextClearVisible: [CGWindowID: Bool] = [:]
        var nextInsideActive = Set<CGWindowID>()
        var anyGloballyIdleTimedOut = false
        let activeIDs = Set(windows.map(\.windowID))
        foregroundMouseLeftSince = foregroundMouseLeftSince.filter { activeIDs.contains($0.key) }

        // 按住临时透视仅精准作用于单一目标窗口（优先鼠标指向的可见受保护窗口，其次当前前台聚焦的受保护窗口），
        // 绝不把其他失焦副屏摸鱼窗一并暴露
        let peekTargetWindowID: CGWindowID? = isEffectivePeeking
            ? resolvePeekTargetWindowID(at: mouseGlobal, in: windows, rulesByID: rulesByID)
            : nil

        for win in windows {
            guard let ruleID = win.matchedRuleID,
                  let rule = rulesByID[ruleID],
                  rule.isEnabled else {
                continue
            }

            let isMouseInVisibleArea = win.containsVisiblePoint(mouseGlobal)
            if win.isAppActive && isMouseInVisibleArea {
                nextInsideActive.insert(win.windowID)
            }

            let isPreviewedByOwnUI = isWindowPreviewedByOwnUI(win)
            let isPreviewedBySettings = isSettingsWindowFocused
                && previewingRuleIDInSettings != nil
                && win.matchedRuleID == previewingRuleIDInSettings
            let isGloballyIdleTimedOut = !isPreviewedByOwnUI
                && settings.autoShieldOnIdle
                && idleSeconds >= settings.idleTimeoutSeconds
            if isGloballyIdleTimedOut {
                anyGloballyIdleTimedOut = true
            }

            // 按严格优先级仲裁当前单窗状态（全局静置超时覆盖前台、副屏悬停唤醒及后台常规防窥窗）
            let phase: WindowPrivacyPhase
            if isBossLocked {
                phase = .bossLocked
            } else if editingWindowID == win.windowID {
                phase = .editingClearRegion
            } else if isEffectivePeeking && peekTargetWindowID == win.windowID {
                phase = .peeking
            } else if isPreviewedBySettings && isPreviewingUnfocusedShield {
                // 设置页对当前选中规则开启失焦预览时，仅该规则窗口展示失焦强防窥样式
                phase = .unfocusedShielded
            } else if isGloballyIdleTimedOut {
                if hoverAwakeWindowID == win.windowID {
                    clearHoverTimersAndState()
                }
                phase = .unfocusedShielded
            } else if win.isAppActive || isPreviewedByOwnUI {
                // 前台窗口：检查鼠标移出超时（仅在持续敲键盘打字 < 2 秒时暂缓移出计时，鼠标在窗口外晃动绝不重置计时）
                let timedOutByMouseLeave: Bool
                if !isPreviewedByOwnUI && settings.autoShieldOnMouseLeave {
                    if isMouseInVisibleArea || keyboardIdleSeconds < 2.0 {
                        foregroundMouseLeftSince.removeValue(forKey: win.windowID)
                        timedOutByMouseLeave = false
                    } else {
                        let leftAt = foregroundMouseLeftSince[win.windowID] ?? now
                        foregroundMouseLeftSince[win.windowID] = leftAt
                        timedOutByMouseLeave = now.timeIntervalSince(leftAt) >= settings.mouseLeaveTimeoutSeconds
                    }
                } else {
                    foregroundMouseLeftSince.removeValue(forKey: win.windowID)
                    timedOutByMouseLeave = false
                }

                phase = timedOutByMouseLeave ? .unfocusedShielded : .activeProtected
            } else {
                foregroundMouseLeftSince.removeValue(forKey: win.windowID)
                if settings.autoShieldOnUnfocus {
                    if settings.hoverWakeEnabled && hoverAwakeWindowID == win.windowID {
                        phase = .hoverAwake
                    } else {
                        phase = .unfocusedShielded
                    }
                } else {
                    phase = .activeProtected
                }
            }

            let allowClearRegionThisFrame: Bool
            if (phase == .activeProtected || phase == .hoverAwake)
                && win.isMainWindow
                && rule.clearRegionEnabled
                && rule.clearRegionAnchor != nil {
                switch rule.clearRegionVisibilityMode {
                case .always:
                    allowClearRegionThisFrame = true
                case .typingOnly:
                    // 仅打字时显现：正在前台敲键盘时毫秒级亮出，调参预览期也临时亮出方便看清晰区暗度
                    allowClearRegionThisFrame = isPreviewedByOwnUI
                        || (win.isAppActive && hotKeyService.isRecentlyTyping)
                }
            } else {
                allowClearRegionThisFrame = false
            }

            let previousPhase = lastPhaseByWindowID[win.windowID]
            let phaseChanged = (previousPhase != nil && previousPhase != phase)
            let previousClearVisible = lastClearVisibleByWindowID[win.windowID]
            let clearVisibilityChanged = (previousClearVisible != nil && previousClearVisible != allowClearRegionThisFrame)
            let restoreFadeDuration = windowTracker.consumePendingRestoreFadeDuration(for: win.windowID)
            if phaseChanged && phase == .unfocusedShielded && (isGloballyIdleTimedOut || win.isAppActive) {
                let reason = isGloballyIdleTimedOut ? "全局键鼠静置超时" : "鼠标离开前台窗口超时"
                AppLogger.overlay.info("触发自动强防窥(\(reason, privacy: .public)): windowID=\(win.windowID, privacy: .public)")
            }
            let transitionDuration: TimeInterval = {
                if previousPhase == nil && restoreFadeDuration > 0 {
                    switch phase {
                    case .bossLocked, .peeking, .editingClearRegion:
                        return 0
                    default:
                        return restoreFadeDuration
                    }
                }
                if phaseChanged {
                    switch phase {
                    case .peeking:
                        return 0.05
                    case .bossLocked:
                        return 0.04
                    case .editingClearRegion:
                        return 0
                    default:
                        return 0.07
                    }
                }
                if clearVisibilityChanged {
                    return allowClearRegionThisFrame ? 0.08 : 0.12
                }
                return 0
            }()

            let hasSameLayerOccluder = win.occlusions.contains(where: \.needsMaskCutout)
            let isPreElevated = (preElevatedWindowID == win.windowID && nowMono < preElevatedUntil)
            // 动态物理真夹层：点击预抬升期或前台且无同层压盖时升至 level + 1 防点击闪白；
            // 其余失焦态与被压盖态一律沉入与目标窗同层的物理真夹层，由系统合成器原生裁切上层工作窗（0ms 零重绘免挖洞）
            let usesPhysicalSandwich = !(isPreElevated || (win.isAppActive && !hasSameLayerOccluder))

            let edgeExpansion = windowTracker.activeDragExpansionsByWindowID[win.windowID] ?? 0
            let localMousePoint = win.localPoint(from: mouseGlobal)

            nextPhases[win.windowID] = phase
            nextClearVisible[win.windowID] = allowClearRegionThisFrame
            snapshots.append(
                buildSnapshot(
                    for: win,
                    edgeExpansion: edgeExpansion,
                    rule: rule,
                    settings: settings,
                    phase: phase,
                    allowClearRegion: allowClearRegionThisFrame,
                    localMousePoint: localMousePoint,
                    isMouseInVisibleArea: isMouseInVisibleArea,
                    usesPhysicalSandwich: usesPhysicalSandwich,
                    transitionDuration: transitionDuration
                )
            )
        }

        lastPhaseByWindowID = nextPhases
        lastClearVisibleByWindowID = nextClearVisible
        lastMouseInsideActiveWindowIDs = nextInsideActive
        wasGloballyIdleTimedOut = anyGloballyIdleTimedOut
        if nextPhases != windowPhases {
            windowPhases = nextPhases
        }
        overlayPool.sync(
            snapshots: snapshots,
            systemZOrderByWindowID: windowTracker.latestSystemZOrderByWindowID,
            frontToBackWindowIDs: windowTracker.latestFrontToBackWindowIDs
        )
    }

    /// 仅当启用了“仅打字时显现”的主窗口当前正处于系统前台激活态时，才开启 70ms 打字节奏检测
    /// 彻底避免在主屏写代码累计打字节奏导致切回微信通讯录/朋友圈误亮 4 秒，同时将日常后台高频轮询归零
    private func needsForegroundTypingRevealMonitoring(in windows: [TrackedWindowInfo]) -> Bool {
        guard !isBossLocked else { return false }
        let typingOnlyRuleIDs = Set(
            configStore.rules
                .filter {
                    $0.isEnabled
                        && $0.clearRegionEnabled
                        && $0.clearRegionAnchor != nil
                        && $0.clearRegionVisibilityMode == .typingOnly
                }
                .map(\.id)
        )
        guard !typingOnlyRuleIDs.isEmpty else { return false }
        return windows.contains { win in
            win.isAppActive
                && win.isMainWindow
                && win.matchedRuleID.map { typingOnlyRuleIDs.contains($0) } == true
        }
    }

    /// 判定按住临时透视时唯一允许透视的窗口：优先鼠标当前所在可见受保护窗口，其次当前前台聚焦的受保护窗口
    private func resolvePeekTargetWindowID(
        at mouseGlobal: CGPoint,
        in windows: [TrackedWindowInfo],
        rulesByID: [UUID: AppPrivacyRule]
    ) -> CGWindowID? {
        let enabledWindows = windows.filter { win in
            guard let ruleID = win.matchedRuleID, let rule = rulesByID[ruleID] else { return false }
            return rule.isEnabled
        }
        guard !enabledWindows.isEmpty else { return nil }

        // 1. 第一优先：鼠标光标正指向的可见受保护窗口（支持主屏办公时悬停副屏单窗透视）
        if let hovered = hitVisibleProtectedWindow(at: mouseGlobal, in: enabledWindows) {
            return hovered.windowID
        }

        // 2. 第二优先：光标略微移出窗外但某受保护应用正处于系统前台时，仅透视该前台聚焦/主窗口
        let activeAppWindows = enabledWindows.filter(\.isAppActive)
        if let focused = activeAppWindows.first(where: \.isFocusedWindow)
            ?? activeAppWindows.first(where: \.isMainWindow)
            ?? activeAppWindows.min(by: { $0.zOrderIndex < $1.zOrderIndex }) {
            return focused.windowID
        }

        // 3. 光标不在受保护窗口且前台为其他工作软件时，不透视任何受保护窗口防误暴露
        return nil
    }

    /// 精准判定某个窗口是否正处于本应用调参预览目标中，绝不把其余后台失焦摸鱼窗意外点亮
    private func isWindowPreviewedByOwnUI(_ win: TrackedWindowInfo) -> Bool {
        if isSettingsWindowFocused,
           let targetRuleID = previewingRuleIDInSettings,
           win.matchedRuleID == targetRuleID {
            return true
        }
        if isMenuBarPopoverOpen {
            if let adjustingRuleID = activelyAdjustingRuleIDInPopover,
               win.matchedRuleID == adjustingRuleID {
                return true
            }
            if let prevFrontPID = foregroundPIDBeforePopover,
               win.ownerPID == prevFrontPID {
                return true
            }
        }
        return false
    }

    private func buildSnapshot(
        for win: TrackedWindowInfo,
        edgeExpansion: CGFloat,
        rule: AppPrivacyRule,
        settings: GlobalSettings,
        phase: WindowPrivacyPhase,
        allowClearRegion: Bool,
        localMousePoint: CGPoint,
        isMouseInVisibleArea: Bool,
        usesPhysicalSandwich: Bool,
        transitionDuration: TimeInterval
    ) -> OverlayRenderSnapshot {
        switch phase {
        case .bossLocked:
            // 一键老板键：约 94% 极深磨砂黑 + 最强深色毛玻璃，彻底收起清晰区与聚光灯
            return OverlayRenderSnapshot(
                targetWindowID: win.windowID,
                ownerPID: win.ownerPID,
                phase: .bossLocked,
                frame: win.appKitFrame,
                windowLevel: win.layer,
                dimOpacity: 0.94,
                blurEnabled: true,
                blurIntensity: 1.0,
                cornerRadius: rule.cornerRadius,
                clearRegionRect: nil,
                clearRegionCornerRadius: 8,
                clearRegionDimOpacity: 0,
                spotlightActive: false,
                spotlightCenter: nil,
                spotlightInnerRadius: settings.spotlightInnerRadius,
                spotlightOuterRadius: settings.spotlightOuterRadius,
                occlusions: win.occlusions,
                zOrderIndex: win.zOrderIndex,
                usesPhysicalSandwich: usesPhysicalSandwich,
                transitionDuration: transitionDuration,
                edgeExpansion: edgeExpansion
            )

        case .editingClearRegion:
            return OverlayRenderSnapshot(
                targetWindowID: win.windowID,
                ownerPID: win.ownerPID,
                phase: .editingClearRegion,
                frame: win.appKitFrame,
                windowLevel: win.layer,
                dimOpacity: 0,
                blurEnabled: false,
                blurIntensity: 0,
                cornerRadius: rule.cornerRadius,
                occlusions: [],
                zOrderIndex: win.zOrderIndex,
                usesPhysicalSandwich: false,
                transitionDuration: 0
            )

        case .peeking:
            return OverlayRenderSnapshot(
                targetWindowID: win.windowID,
                ownerPID: win.ownerPID,
                phase: .peeking,
                frame: win.appKitFrame,
                windowLevel: win.layer,
                dimOpacity: 0,
                blurEnabled: false,
                blurIntensity: 0,
                cornerRadius: rule.cornerRadius,
                occlusions: win.occlusions,
                zOrderIndex: win.zOrderIndex,
                usesPhysicalSandwich: usesPhysicalSandwich,
                transitionDuration: transitionDuration,
                edgeExpansion: edgeExpansion
            )

        case .unfocusedShielded:
            return OverlayRenderSnapshot(
                targetWindowID: win.windowID,
                ownerPID: win.ownerPID,
                phase: .unfocusedShielded,
                frame: win.appKitFrame,
                windowLevel: win.layer,
                dimOpacity: rule.unfocusedDimOpacity,
                blurEnabled: rule.unfocusedBlurEnabled,
                blurIntensity: rule.blurIntensity,
                cornerRadius: rule.cornerRadius,
                clearRegionRect: nil,
                clearRegionCornerRadius: 8,
                clearRegionDimOpacity: 0,
                spotlightActive: false,
                spotlightCenter: nil,
                spotlightInnerRadius: settings.spotlightInnerRadius,
                spotlightOuterRadius: settings.spotlightOuterRadius,
                occlusions: win.occlusions,
                zOrderIndex: win.zOrderIndex,
                usesPhysicalSandwich: usesPhysicalSandwich,
                transitionDuration: transitionDuration,
                edgeExpansion: edgeExpansion
            )

        case .activeProtected, .hoverAwake:
            // 前台防窥与双屏悬停唤醒统一按规则的前台常规防窥样式展示
            let clearRect: CGRect?
            let clearCorner: Double
            let clearDim: Double
            if allowClearRegion, let anchor = rule.clearRegionAnchor {
                clearRect = anchor.resolveRect(in: win.appKitFrame.size)
                clearCorner = anchor.cornerRadius
                clearDim = rule.clearRegionDimOpacity
            } else {
                clearRect = nil
                clearCorner = 8
                clearDim = 0
            }

            let spotlightOn = rule.spotlightEnabled && isMouseInVisibleArea
            return OverlayRenderSnapshot(
                targetWindowID: win.windowID,
                ownerPID: win.ownerPID,
                phase: phase,
                frame: win.appKitFrame,
                windowLevel: win.layer,
                dimOpacity: rule.dimOpacity,
                blurEnabled: rule.blurEnabled,
                blurIntensity: rule.blurIntensity,
                cornerRadius: rule.cornerRadius,
                clearRegionRect: clearRect,
                clearRegionCornerRadius: clearCorner,
                clearRegionDimOpacity: clearDim,
                spotlightActive: spotlightOn,
                spotlightCenter: spotlightOn ? localMousePoint : nil,
                spotlightInnerRadius: settings.spotlightInnerRadius,
                spotlightOuterRadius: settings.spotlightOuterRadius,
                occlusions: win.occlusions,
                zOrderIndex: win.zOrderIndex,
                usesPhysicalSandwich: usesPhysicalSandwich,
                transitionDuration: transitionDuration,
                edgeExpansion: edgeExpansion
            )

        case .hidden:
            return OverlayRenderSnapshot(
                targetWindowID: win.windowID,
                ownerPID: win.ownerPID,
                phase: .hidden,
                frame: win.appKitFrame,
                windowLevel: win.layer,
                dimOpacity: 0,
                blurEnabled: false,
                blurIntensity: 0,
                cornerRadius: rule.cornerRadius,
                occlusions: [],
                zOrderIndex: win.zOrderIndex,
                usesPhysicalSandwich: false,
                transitionDuration: 0
            )
        }
    }
}
