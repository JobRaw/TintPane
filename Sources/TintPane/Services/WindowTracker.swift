import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import Observation
import QuartzCore

/// 零屏幕录制权限窗口追踪引擎
/// 整合进程生命周期监听、辅助功能窗口/标题事件、主副窗稳定记忆、最小化还原动画门控、多屏遮挡与底层单窗实时跟手护边
@MainActor
@Observable
public final class WindowTracker {
    /// 供追踪快轨校对当前活跃遮罩物理夹层状态的轻量快照
    public struct OverlaySandwichState: Equatable {
        public let isInPhysicalSandwich: Bool
        public let overlayWindowNumber: Int
        public let needsFullSync: Bool

        public init(
            isInPhysicalSandwich: Bool,
            overlayWindowNumber: Int,
            needsFullSync: Bool = false
        ) {
            self.isInPhysicalSandwich = isInPhysicalSandwich
            self.overlayWindowNumber = overlayWindowNumber
            self.needsFullSync = needsFullSync
        }
    }

    /// 纯平移拖拽直通几何指令（携带系统实时坐标、四周固定护边像素及松手回齐 AppKit 缓存标志）
    public struct FastDragGeometry: Equatable {
        public let frame: CGRect
        public let edgeExpansion: CGFloat
        public let forceSyncAppKitOrigin: Bool

        public init(
            frame: CGRect,
            edgeExpansion: CGFloat = 0,
            forceSyncAppKitOrigin: Bool = false
        ) {
            self.frame = frame
            self.edgeExpansion = edgeExpansion
            self.forceSyncAppKitOrigin = forceSyncAppKitOrigin
        }
    }

    /// 当前全部命中防窥规则且处于活跃桌面可见的窗口快照列表
    public private(set) var trackedWindows: [TrackedWindowInfo] = []
    /// 追踪引擎是否处于运行状态
    public private(set) var isRunning: Bool = false

    /// 命中窗口快照发生变化时触发（供遮罩对象池与防窥状态机订阅）
    @ObservationIgnored
    public var onWindowsUpdated: (([TrackedWindowInfo]) -> Void)?
    /// 纯平移跟手直通回调（仅窗口坐标平移且尺寸/遮挡/成员均未变化时，绕过全量重算直接同步遮罩原点/扩边并即时提交）
    @ObservationIgnored
    public var onFastOriginSync: (([CGWindowID: FastDragGeometry]) -> Void)?
    /// 左键按下命中失焦或非顶层受保护窗可见区时 0ms 触发，供协调器提前抬升遮罩防激活首帧闪白
    @ObservationIgnored
    public var onWillFocusWindowByClick: ((CGWindowID, Int) -> Void)?
    /// 左键按下落在所有当前前台受保护窗之外（准备切去其他应用）时 0ms 触发，供协调器提前将遮罩沉入物理夹层
    @ObservationIgnored
    public var onWillFocusOtherAppByClick: (() -> Void)?
    /// 左键拖拽会话结束时触发，供协调器在松手后立刻补做一次当前鼠标悬停与聚光灯评估
    @ObservationIgnored
    public var onDragSessionEnded: (() -> Void)?
    /// 受保护目标进程退出时触发，供协调器清理关联状态并彻底销毁热备池残留遮罩
    @ObservationIgnored
    public var onTargetProcessTerminated: ((pid_t) -> Void)?
    /// 最新一帧系统全部在屏窗口的从前到后真实 Z 轴编号映射（供遮罩对象池 O(1) 校验物理夹层是否偏离）
    @ObservationIgnored
    public private(set) var latestSystemZOrderByWindowID: [CGWindowID: Int] = [:]
    /// 最新一帧系统全部在屏窗口从前到后有序编号列表
    @ObservationIgnored
    public private(set) var latestFrontToBackWindowIDs: [CGWindowID] = []
    /// 当前拖拽防漏扩边生效期间各窗口的四周护边像素量（固定 30pt，供全量重算帧保持同步不闪缩）
    @ObservationIgnored
    public private(set) var activeDragExpansionsByWindowID: [CGWindowID: CGFloat] = [:]
    /// 系统即将休眠/熄屏（true）或唤醒/亮屏恢复（false）时触发
    @ObservationIgnored
    public var onSystemSleepStateChanged: ((Bool) -> Void)?
    /// 查询系统辅助功能接口返回无权限错误时触发（零常驻轮询感知权限被撤销）
    @ObservationIgnored
    public var onAccessibilityErrorDetected: (() -> Void)?
    /// 提供本应用自身遮罩窗口编号集合，供遮挡计算精准排除遮罩面板但保留偏好设置窗扣空
    @ObservationIgnored
    public var excludedOcclusionWindowIDsProvider: (() -> Set<CGWindowID>)?
    /// 查询指定窗口当前活跃遮罩的物理夹层状态，供纯平移快道自检是否需要切回全量重锚
    @ObservationIgnored
    public var overlaySandwichStateProvider: ((CGWindowID) -> OverlaySandwichState?)?

    /// 当前是否处于真正在拖拽平移、标题栏抢跑护边或缩放受保护窗口的高频操作期（普通划选文字、拖滚动条或跨屏拖文件时返回 false）
    public var isLeftMouseDragging: Bool {
        isDraggingMouse && dragEdgeController.isActivelyManipulatingWindow
    }

    /// 过滤极小气泡、提示条、右键菜单与迷你悬浮工具的最小窗口边长阈值（pt）
    private nonisolated static let minimumWindowDimension: CGFloat = 80
    /// 最小化点击刚触发时的初始保护窗口（秒），防止尚未真正离屏前被误解除预隐藏
    private static let pendingMinimizeInitialProtectionSeconds: CFTimeInterval = 0.50
    /// 捕获硬件鼠标松开后的宽限时长（秒），防止迟到的合成拖拽事件重新拉起追踪
    private static let hardwareMouseUpGraceSeconds: CFTimeInterval = 0.15
    /// 触控板三指拖移等无物理按压标志的合成左键拖拽保活时长（秒）
    private static let syntheticDragKeepAliveSeconds: CFTimeInterval = 0.12
    /// 迟到平移认领中最近一次鼠标事件样本的最大有效年龄（秒）
    private static let freshMouseSampleMaxAgeSeconds: CFTimeInterval = 0.15
    /// 外部点击松手后针对非受保护上层窗最小化动画（约 350~450ms）的单点延迟补检时长（毫秒）
    private static let postClickOcclusionVerifyDelayMs: Int = 520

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
        let app: NSRunningApplication
    }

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

    /// 正在执行最小化动画的窗口预隐藏记录
    private struct PendingMinimizeEntry {
        let startedAt: CFTimeInterval
        let deadline: CFTimeInterval
        let ownerPID: pid_t
    }

    /// 跨最小化/切空间持久保留的已认证受保护窗口元数据（支持整应用与浏览器双模式零等待首帧复活）
    private struct RememberedProtectedWindowMeta {
        let ownerPID: pid_t
        let bundleIdentifier: String
        let isMainWindow: Bool
        let triggerMode: RuleTriggerMode
        let matchedRuleID: UUID
        var lastKnownNormalSize: CGSize
    }

    /// 快轨零等待复活窗口后的异步复核任务描述
    private struct RevivedWindowVerification {
        let windowID: CGWindowID
        let ownerPID: pid_t
        let bundleIdentifier: String
        let triggerMode: RuleTriggerMode
    }

    // MARK: - 最小化还原动画门控（拦截程序坞还原过程过渡小黑块 + 落位后 90ms 柔滑淡入）

    private struct MinimizeRestoreGate {
        struct Entry: Equatable {
            let windowID: CGWindowID
            let ownerPID: pid_t
            let preMinimizeSize: CGSize
            let minimizedAt: CFTimeInterval
            var hasObservedOffScreen: Bool
            var restoreDetectedAt: CFTimeInterval?
        }

        enum Evaluation: Equatable {
            case notTracked
            case suppress(remainingSeconds: CFTimeInterval, isFirstDetection: Bool)
            case allowWithoutSoftFade
            case allowWithSoftFade
        }

        /// 程序坞最小化还原动画等待时长（秒），避开神奇效果/缩放拉伸变形期再落罩
        static let restoreAnimationDuration: CFTimeInterval = 0.33
        /// 判定窗口尺寸已恢复正常的最小宽高占比（80%）
        static let minimumNormalSizeRatio: CGFloat = 0.80
        /// 落位放行后外层遮罩面板单层柔滑淡入时长（90ms）
        static let softRestoreFadeDuration: TimeInterval = 0.09
        /// 柔滑淡入凭证的有效消费窗口（秒）
        static let softFadeConsumeTTLSeconds: CFTimeInterval = 1.0
        /// 最长门控拦截安全上限（秒），防止异常缩窗窗口被无限期隐藏
        static let maxSuppressSafetySeconds: CFTimeInterval = 0.75

        private(set) var entriesByWindowID: [CGWindowID: Entry] = [:]
        private var pendingSoftFadeDeadlinesByWindowID: [CGWindowID: CFTimeInterval] = [:]

        var isEmpty: Bool { entriesByWindowID.isEmpty }
        var hasAnyState: Bool { !entriesByWindowID.isEmpty || !pendingSoftFadeDeadlinesByWindowID.isEmpty }

        func isMinimized(_ windowID: CGWindowID) -> Bool {
            entriesByWindowID[windowID] != nil
        }

        func hasObservedOffScreen(_ windowID: CGWindowID) -> Bool {
            entriesByWindowID[windowID]?.hasObservedOffScreen == true
        }

        mutating func recordMinimized(
            windowID: CGWindowID,
            ownerPID: pid_t,
            preMinimizeSize: CGSize,
            confirmedMinimized: Bool = false,
            now: CFTimeInterval
        ) {
            pendingSoftFadeDeadlinesByWindowID.removeValue(forKey: windowID)
            let existing = entriesByWindowID[windowID]
            let resolvedPID = ownerPID > 0 ? ownerPID : (existing?.ownerPID ?? 0)
            let resolvedSize: CGSize
            if let prev = existing,
               prev.preMinimizeSize.width >= WindowTracker.minimumWindowDimension,
               prev.preMinimizeSize.height >= WindowTracker.minimumWindowDimension {
                let currentPlausiblyNormal = preMinimizeSize.width >= prev.preMinimizeSize.width * Self.minimumNormalSizeRatio
                    && preMinimizeSize.height >= prev.preMinimizeSize.height * Self.minimumNormalSizeRatio
                resolvedSize = currentPlausiblyNormal ? preMinimizeSize : prev.preMinimizeSize
            } else {
                resolvedSize = preMinimizeSize
            }

            entriesByWindowID[windowID] = Entry(
                windowID: windowID,
                ownerPID: resolvedPID,
                preMinimizeSize: resolvedSize,
                minimizedAt: existing?.minimizedAt ?? now,
                hasObservedOffScreen: confirmedMinimized || (existing?.hasObservedOffScreen == true),
                restoreDetectedAt: nil
            )
        }

        mutating func markReadyForRestore(windowID: CGWindowID) {
            guard var entry = entriesByWindowID[windowID] else { return }
            entry.hasObservedOffScreen = true
            entriesByWindowID[windowID] = entry
        }

        mutating func syncOffScreenWindows(
            onScreenWindowIDs: Set<CGWindowID>,
            now: CFTimeInterval = CACurrentMediaTime()
        ) {
            if !pendingSoftFadeDeadlinesByWindowID.isEmpty {
                pendingSoftFadeDeadlinesByWindowID = pendingSoftFadeDeadlinesByWindowID.filter { $0.value > now }
            }
            guard !entriesByWindowID.isEmpty else { return }
            for wid in Array(entriesByWindowID.keys) {
                guard !onScreenWindowIDs.contains(wid),
                      var entry = entriesByWindowID[wid] else {
                    continue
                }
                var changed = false
                if !entry.hasObservedOffScreen {
                    entry.hasObservedOffScreen = true
                    changed = true
                }
                if entry.restoreDetectedAt != nil {
                    entry.restoreDetectedAt = nil
                    changed = true
                }
                if changed {
                    entriesByWindowID[wid] = entry
                }
            }
        }

        mutating func evaluateOnScreen(
            windowID: CGWindowID,
            currentSize: CGSize,
            reduceMotion: Bool = false,
            now: CFTimeInterval
        ) -> Evaluation {
            guard var entry = entriesByWindowID[windowID] else {
                return .notTracked
            }

            let hasValidBaseline = entry.preMinimizeSize.width >= WindowTracker.minimumWindowDimension
                && entry.preMinimizeSize.height >= WindowTracker.minimumWindowDimension
            let meetsNormalSize: Bool
            if hasValidBaseline {
                meetsNormalSize = currentSize.width >= entry.preMinimizeSize.width * Self.minimumNormalSizeRatio
                    && currentSize.height >= entry.preMinimizeSize.height * Self.minimumNormalSizeRatio
            } else {
                meetsNormalSize = true
            }

            // 若从未真正离开屏幕且尺寸保持正常（例如点击最小化但被系统取消），立即解除门控防误隐藏
            if !entry.hasObservedOffScreen && meetsNormalSize {
                entriesByWindowID.removeValue(forKey: windowID)
                pendingSoftFadeDeadlinesByWindowID.removeValue(forKey: windowID)
                return .allowWithoutSoftFade
            }

            // 系统开启“减弱动态效果”时最小化还原瞬间满屏呈现，0ms 直接盖罩避免隐私短暂裸露
            if reduceMotion && meetsNormalSize {
                entriesByWindowID.removeValue(forKey: windowID)
                pendingSoftFadeDeadlinesByWindowID.removeValue(forKey: windowID)
                return .allowWithoutSoftFade
            }

            let isFirstDetection = (entry.restoreDetectedAt == nil)
            let detectedAt = entry.restoreDetectedAt ?? now
            if isFirstDetection {
                entry.restoreDetectedAt = detectedAt
                entriesByWindowID[windowID] = entry
            }

            let elapsed = max(0, now - detectedAt)
            if !reduceMotion && elapsed < Self.restoreAnimationDuration {
                return .suppress(
                    remainingSeconds: Self.restoreAnimationDuration - elapsed,
                    isFirstDetection: isFirstDetection
                )
            }

            if !meetsNormalSize && elapsed < Self.maxSuppressSafetySeconds {
                return .suppress(
                    remainingSeconds: min(0.05, Self.maxSuppressSafetySeconds - elapsed),
                    isFirstDetection: false
                )
            }

            entriesByWindowID.removeValue(forKey: windowID)
            if reduceMotion {
                pendingSoftFadeDeadlinesByWindowID.removeValue(forKey: windowID)
                return .allowWithoutSoftFade
            }
            pendingSoftFadeDeadlinesByWindowID[windowID] = now + Self.softFadeConsumeTTLSeconds
            return .allowWithSoftFade
        }

        mutating func consumeSoftFadeDuration(
            for windowID: CGWindowID,
            now: CFTimeInterval = CACurrentMediaTime()
        ) -> TimeInterval {
            guard let deadline = pendingSoftFadeDeadlinesByWindowID.removeValue(forKey: windowID),
                  deadline > now else {
                return 0
            }
            return Self.softRestoreFadeDuration
        }

        mutating func removeWindow(_ windowID: CGWindowID) {
            entriesByWindowID.removeValue(forKey: windowID)
            pendingSoftFadeDeadlinesByWindowID.removeValue(forKey: windowID)
        }

        mutating func removeProcess(_ ownerPID: pid_t) {
            let staleIDs = entriesByWindowID.compactMap { $0.value.ownerPID == ownerPID ? $0.key : nil }
            for wid in staleIDs {
                entriesByWindowID.removeValue(forKey: wid)
                pendingSoftFadeDeadlinesByWindowID.removeValue(forKey: wid)
            }
        }

        mutating func reset() {
            entriesByWindowID.removeAll()
            pendingSoftFadeDeadlinesByWindowID.removeAll()
        }
    }

    // MARK: - 拖拽固定护边控制器（标题栏 0ms 预撑 30pt，按住全程恒定保持，松手才缩回）

    private struct DragEdgeExpansionController {
        struct AnchorState {
            let windowID: CGWindowID
            var initialRealOrigin: CGPoint
            var initialMouseLocation: CGPoint
            var isConfirmedTranslating: Bool
            /// 左键按下是否命中顶部标题栏拖动安全带（0ms 预撑固定中档护边并在松手前持续保活）
            var isTitleBarPreArmed: Bool
            /// 标题栏预撑态下鼠标首次明显移动的时刻（移动超过 120ms 窗口仍无位移自动熔断收回）
            var preMoveStartedAt: CFTimeInterval = 0
            /// 预撑护边是否已因无位移熔断撤销（本次按压期间不再重复预撑）
            var preExpansionAborted: Bool = false

            var isPreArmedActive: Bool {
                !isConfirmedTranslating && isTitleBarPreArmed && !preExpansionAborted
            }

            var isPreMoving: Bool {
                isPreArmedActive && preMoveStartedAt > 0
            }

            static func make(
                windowID: CGWindowID,
                windowOrigin: CGPoint,
                mouseLocation: CGPoint,
                confirmedTranslating: Bool,
                titleBarPreArmed: Bool
            ) -> AnchorState {
                AnchorState(
                    windowID: windowID,
                    initialRealOrigin: windowOrigin,
                    initialMouseLocation: mouseLocation,
                    isConfirmedTranslating: confirmedTranslating,
                    isTitleBarPreArmed: titleBarPreArmed,
                    preMoveStartedAt: 0,
                    preExpansionAborted: false
                )
            }
        }

        /// 拖拽防漏四周固定护边宽度（pt，固定采用 30pt，全程不随速度变化免重绘画布）
        static let fixedEdgeExpansion: CGFloat = OverlayWindowController.maxDragEdgeExpansion
        /// 已命中按压目标时的平移确认实窗位移门槛（pt）
        static let translationConfirmThreshold: CGFloat = 0.5
        /// 未捕获按压起点时迟到平移认领（三指拖移）的最小实窗位移门槛（pt）
        static let lateClaimTranslationThreshold: CGFloat = 1.0
        /// 顶部标题栏安全带边界：避开顶边 6pt 纵向缩放区、左右 8pt 横向缩放区与左上角红黄绿按钮区
        static let titleBarTopMinDistance: CGFloat = 7.0
        static let titleBarTopMaxDistance: CGFloat = 64.0
        static let titleBarHorizontalMargin: CGFloat = 8.0
        static let trafficLightZoneWidth: CGFloat = 74.0
        static let trafficLightZoneHeight: CGFloat = 30.0
        /// 标题栏预撑开始移动后窗口仍无位移的防误触熔断时长（120ms，按住不动绝不自动缩回，直到松手才缩回）
        static let preMoveNoWindowMotionTimeoutSeconds: CFTimeInterval = 0.120
        static let preMoveStartThreshold: CGFloat = 1.0

        private var state: AnchorState?
        private var isLockedAsResize = false

        var hasAnyState: Bool { state != nil || isLockedAsResize }
        /// 是否已确认正在平移、标题栏预撑起拖移动或缩放受保护窗口（普通划选文字/单击焦点时为 false）
        var isActivelyManipulatingWindow: Bool {
            isLockedAsResize || (state?.isConfirmedTranslating == true) || (state?.isPreMoving == true)
        }
        /// 当前是否处于标题栏预撑、已确认拖窗或缩放态（仅此类操作在停顿后再移动时需立刻从 30Hz 探针唤醒回满刷）
        var shouldWakeFullRateOnDragMove: Bool {
            isLockedAsResize || (state?.isConfirmedTranslating == true) || (state?.isPreArmedActive == true)
        }

        func currentEdgeExpansion(for windowID: CGWindowID) -> CGFloat {
            guard !isLockedAsResize,
                  let state,
                  state.windowID == windowID,
                  (state.isConfirmedTranslating || state.isPreArmedActive) else {
                return 0
            }
            return Self.fixedEdgeExpansion
        }

        func matchesTarget(_ windowID: CGWindowID) -> Bool {
            state?.windowID == windowID
        }

        /// 判断是否应在收到标题栏预撑期拖拽首事件时不等 VSync 立即同步推一帧
        func shouldTriggerImmediatePreMoveSync(mouseLocation: CGPoint) -> Bool {
            guard !isLockedAsResize,
                  let state,
                  state.isPreArmedActive,
                  state.preMoveStartedAt <= 0 else {
                return false
            }
            return hypot(
                mouseLocation.x - state.initialMouseLocation.x,
                mouseLocation.y - state.initialMouseLocation.y
            ) >= Self.preMoveStartThreshold
        }

        private static func isInTitleBarDragZone(mouse: CGPoint, windowFrame: CGRect) -> Bool {
            guard windowFrame.width >= 120, windowFrame.height >= 120 else { return false }
            let distFromTop = windowFrame.maxY - mouse.y
            let localX = mouse.x - windowFrame.minX
            let distFromRight = windowFrame.maxX - mouse.x
            guard distFromTop >= Self.titleBarTopMinDistance,
                  distFromTop <= Self.titleBarTopMaxDistance,
                  localX >= Self.titleBarHorizontalMargin,
                  distFromRight >= Self.titleBarHorizontalMargin else {
                return false
            }
            // 避开左上角红黄绿三个窗口控制按钮区域
            if localX <= Self.trafficLightZoneWidth && distFromTop <= Self.trafficLightZoneHeight {
                return false
            }
            return true
        }

        mutating func beginPress(
            hitWindowID: CGWindowID?,
            windowFrame: CGRect?,
            mouseLocation: CGPoint
        ) {
            isLockedAsResize = false
            guard let hitWindowID, let windowFrame else {
                state = nil
                return
            }
            let inTitleBar = Self.isInTitleBarDragZone(mouse: mouseLocation, windowFrame: windowFrame)
            state = AnchorState.make(
                windowID: hitWindowID,
                windowOrigin: windowFrame.origin,
                mouseLocation: mouseLocation,
                confirmedTranslating: false,
                titleBarPreArmed: inTitleBar
            )
        }

        mutating func lockAsResize() {
            isLockedAsResize = true
            state = nil
        }

        /// 针对未捕获到 leftMouseDown（如触控板三指拖移或边缘快速起拖）的迟到平移认领
        mutating func tryClaimLateTranslation(
            windowID: CGWindowID,
            windowFrame: CGRect,
            realDX: CGFloat,
            realDY: CGFloat,
            currentMouse: CGPoint,
            previousMouse: CGPoint?,
            allowNearWindowFallback: Bool
        ) -> Bool {
            guard !isLockedAsResize, state == nil else { return false }
            guard abs(realDX) >= Self.lateClaimTranslationThreshold
                    || abs(realDY) >= Self.lateClaimTranslationThreshold else {
                return false
            }

            let mouseDX = previousMouse.map { currentMouse.x - $0.x } ?? 0
            let mouseDY = previousMouse.map { currentMouse.y - $0.y } ?? 0
            let dot = realDX * mouseDX + realDY * mouseDY
            let mouseMoved = abs(mouseDX) >= 0.5 || abs(mouseDY) >= 0.5
            let mouseNearWindow = windowFrame.insetBy(dx: -16, dy: -16).contains(currentMouse)
            let directionMatched = mouseMoved && dot > 0

            guard directionMatched || (allowNearWindowFallback && mouseNearWindow) else {
                return false
            }

            state = AnchorState.make(
                windowID: windowID,
                windowOrigin: windowFrame.origin,
                mouseLocation: currentMouse,
                confirmedTranslating: true,
                titleBarPreArmed: false
            )
            return true
        }

        /// 依据实时窗口坐标推进拖拽确认与防误触熔断状态，并返回当前固定护边宽度（0 或 30pt）
        mutating func updateEdgeExpansion(
            windowID: CGWindowID,
            realAppKitFrame: CGRect,
            currentMouse: CGPoint,
            now: CFTimeInterval
        ) -> CGFloat {
            guard !isLockedAsResize else { return 0 }

            guard var state, state.windowID == windowID else {
                self.state = AnchorState.make(
                    windowID: windowID,
                    windowOrigin: realAppKitFrame.origin,
                    mouseLocation: currentMouse,
                    confirmedTranslating: false,
                    titleBarPreArmed: false
                )
                return 0
            }

            if !state.isConfirmedTranslating {
                let totalRealDX = realAppKitFrame.origin.x - state.initialRealOrigin.x
                let totalRealDY = realAppKitFrame.origin.y - state.initialRealOrigin.y
                let totalMouseDX = currentMouse.x - state.initialMouseLocation.x
                let totalMouseDY = currentMouse.y - state.initialMouseLocation.y
                let totalMouseDistance = hypot(totalMouseDX, totalMouseDY)

                // 非标题栏按压时的极微手抖校准起点，避免污染后续平移方向判定
                if !state.isPreArmedActive
                    && totalMouseDistance < 0.5
                    && abs(totalRealDX) < 0.5
                    && abs(totalRealDY) < 0.5 {
                    state.initialRealOrigin = realAppKitFrame.origin
                    state.initialMouseLocation = currentMouse
                    self.state = state
                    return 0
                }

                let movedEnough = abs(totalRealDX) >= Self.translationConfirmThreshold
                    || abs(totalRealDY) >= Self.translationConfirmThreshold
                let dot = totalRealDX * totalMouseDX + totalRealDY * totalMouseDY
                let conflictX = abs(totalRealDX) >= 2.0 && abs(totalMouseDX) >= 2.0 && (totalRealDX * totalMouseDX < 0)
                let conflictY = abs(totalRealDY) >= 2.0 && abs(totalMouseDY) >= 2.0 && (totalRealDY * totalMouseDY < 0)

                if movedEnough && dot > 0 && !conflictX && !conflictY {
                    state.isConfirmedTranslating = true
                    state.preMoveStartedAt = 0
                    state.preExpansionAborted = false
                    self.state = state
                    return Self.fixedEdgeExpansion
                }

                // 标题栏按压 0ms 预撑护边：按住不动绝不缩回，直到松手才缩回；
                // 仅当开始移动超过 120ms 窗口仍纹丝不动（误拖顶栏不可拖窗控件）时才熔断收回
                if state.isPreArmedActive {
                    if state.preMoveStartedAt <= 0 && totalMouseDistance >= Self.preMoveStartThreshold {
                        state.preMoveStartedAt = now
                    }
                    if state.isPreMoving && (now - state.preMoveStartedAt) > Self.preMoveNoWindowMotionTimeoutSeconds {
                        state.preExpansionAborted = true
                        state.preMoveStartedAt = 0
                    }
                }

                self.state = state
                return state.isPreArmedActive ? Self.fixedEdgeExpansion : 0
            }

            return Self.fixedEdgeExpansion
        }

        mutating func reset() {
            state = nil
            isLockedAsResize = false
        }
    }

    /// 每个目标进程的辅助功能观察者
    @ObservationIgnored
    private var observersByPID: [pid_t: AXObserver] = [:]
    /// 受保护运行进程轻量缓存表（仅在应用启停、规则变更或新进程抢捕时维护，平时只有 2~3 条）
    @ObservationIgnored
    private var targetAppsByPID: [pid_t: RunningTargetAppInfo] = [:]
    /// 已在全量快照中检阅过且本轮无需盖罩（如 Chrome 工作标签页或非标准透明辅助窗）的在屏窗口集合
    @ObservationIgnored
    private var inspectedUnmatchedOnScreenWindowIDs: Set<CGWindowID> = []
    /// 浏览器后台轻量标题比对缓存（标题无变化时不唤醒刷新引擎、不跑全量快照）
    @ObservationIgnored
    private var lastBrowserTitleFingerprintByPID: [pid_t: [String]] = [:]
    /// 已挂载窗口级通知的窗口元素集合，避免重复注册
    @ObservationIgnored
    private var observedWindowsByPID: [pid_t: Set<AXUIElement>] = [:]
    /// 整应用模式主窗口编号稳定记忆表（防止微信主窗最小化或弹出大图预览窗时副窗夺走主窗身份）
    @ObservationIgnored
    private var rememberedMainWindowIDByPID: [pid_t: CGWindowID] = [:]
    /// 已认证受保护窗口元数据记忆表（跨越最小化与空间切换，支持整应用与浏览器双模式还原首帧 0ms 直接复活）
    @ObservationIgnored
    private var rememberedProtectedWindowMetaByID: [CGWindowID: RememberedProtectedWindowMeta] = [:]
    /// 最小化按钮中心相对于窗口左上角 (minX, maxY) 的稳定偏移缓存（彻底免疫拖动后 Qt 按钮绝对坐标滞后偏移）
    @ObservationIgnored
    private var cachedMinimizeButtonOffsetByWindowID: [CGWindowID: CGSize] = [:]
    /// 窗口静态业务资格缓存（窗口消失后自动回收，冷启动属性未就绪时绝不缓存拒绝结果）
    @ObservationIgnored
    private var verifiedWindowKindByID: [CGWindowID: VerifiedWindowKind] = [:]
    /// 正在执行最小化动画的窗口预隐藏记录（防止窗口飞进程序坞时遮罩僵在原地）
    @ObservationIgnored
    private var pendingMinimizingWindows: [CGWindowID: PendingMinimizeEntry] = [:]
    /// 最小化还原动画门控状态机
    @ObservationIgnored
    private var minimizeRestoreGate = MinimizeRestoreGate()
    /// 最小化还原门控定时兜底唤醒任务
    @ObservationIgnored
    private var minimizeRestoreWakeTask: Task<Void, Never>?
    @ObservationIgnored
    private var minimizeRestoreWakeTargetTime: CFTimeInterval = 0
    /// 复活后浏览器单窗异步复核任务表
    @ObservationIgnored
    private var revivalBrowserVerifyTasksByWindowID: [CGWindowID: Task<Void, Never>] = [:]
    /// 复活后整应用进程补挂窗口监听异步任务表
    @ObservationIgnored
    private var revivalWholeAppReconcileTasksByPID: [pid_t: Task<Void, Never>] = [:]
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
    /// 外部点击松手后用于捕获非受保护上层窗最小化动画结束的单点延迟补检任务
    @ObservationIgnored
    private var postClickOcclusionVerifyTask: Task<Void, Never>?
    @ObservationIgnored
    private var isDraggingMouse = false
    @ObservationIgnored
    private var sawHardwareLeftButtonDuringDrag = false
    @ObservationIgnored
    private var lastLeftMouseDraggedEventAt: CFTimeInterval = 0
    @ObservationIgnored
    private var hardwareMouseUpConsumedAt: CFTimeInterval = 0
    @ObservationIgnored
    private var lastLeftMouseEventLocation: CGPoint?
    @ObservationIgnored
    private var lastLeftMouseEventAt: CFTimeInterval = 0
    @ObservationIgnored
    private var previousMouseLocationForClaim: CGPoint?
    @ObservationIgnored
    private var dragEdgeController = DragEdgeExpansionController()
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

    /// 停止追踪并彻底释放全部系统观察者、异步任务与缓存
    public func stop() {
        guard isRunning else { return }
        isRunning = false
        resetDragSessionState()
        lastDragGeometryChangeTime = 0
        armedMinimizeButton = nil
        lastPulseFullSyncTime = 0

        browserFallbackTask?.cancel()
        browserFallbackTask = nil
        wakeRecoveryTask?.cancel()
        wakeRecoveryTask = nil
        cancelPostClickOcclusionVerify()
        cancelMinimizeRestoreWakeTask()
        cancelAllRevivalVerificationTasks()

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
        rememberedProtectedWindowMetaByID.removeAll()
        cachedMinimizeButtonOffsetByWindowID.removeAll()
        verifiedWindowKindByID.removeAll()
        pendingMinimizingWindows.removeAll()
        minimizeRestoreGate.reset()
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
        cancelPostClickOcclusionVerify()
        cancelMinimizeRestoreWakeTask()
        cancelAllRevivalVerificationTasks()
        inspectedUnmatchedOnScreenWindowIDs.removeAll()
        lastBrowserTitleFingerprintByPID.removeAll()
        rememberedProtectedWindowMetaByID.removeAll()
        verifiedWindowKindByID.removeAll()
        pendingMinimizingWindows.removeAll()
        minimizeRestoreGate.reset()
        knownNonTargetPIDs.removeAll()
        reconcileTargetObservers()
        updateBrowserFallbackPolling()
        syncEngine.requestOneShotSync()
    }

    /// 消费指定窗口刚从最小化还原落位后的柔滑淡入时长（秒；非最小化还原场景返回 0）
    public func consumePendingRestoreFadeDuration(for windowID: CGWindowID) -> TimeInterval {
        minimizeRestoreGate.consumeSoftFadeDuration(for: windowID)
    }

    /// 供外部请求轻量几何校准（如拖动本应用偏好设置窗时，避免误触发跨进程全量重扫）
    public func requestFastGeometryRefresh() {
        guard isRunning else { return }
        if !syncEngine.isContinuousTrackingActive {
            _ = performFastGeometrySync(dragActive: false)
        }
    }

    /// 供交互入口（临时透视、悬停唤醒与聚光灯）按需执行零跨进程轻量遮挡校准；返回是否实际更新了窗口快照
    @discardableResult
    public func refreshOcclusionsIfNeededForInteraction(at point: CGPoint? = nil) -> Bool {
        guard isRunning, !isDraggingMouse else { return false }
        let needsCheck: Bool
        if let point {
            needsCheck = hasStaleOcclusionCandidate(at: point)
        } else {
            needsCheck = trackedWindows.contains { !$0.occlusions.isEmpty }
        }
        guard needsCheck else { return false }
        let previous = trackedWindows
        _ = performFastGeometrySync(dragActive: false)
        return trackedWindows != previous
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
                handleApplicationTerminated(pid: pid)
            }

        case NSWorkspace.didActivateApplicationNotification,
             NSWorkspace.didUnhideApplicationNotification:
            let now = CACurrentMediaTime()
            if let pid = appPID {
                clearPendingMinimizingWindows(forOwnerPID: pid, now: now)
            }
            let dragActive = isEffectiveLeftDragActive(now: now)
            _ = performFastGeometrySync(dragActive: dragActive)
            syncEngine.requestOneShotSync()
            syncEngine.triggerPulse(durationMs: 650, prioritizeFastFirstFrame: true)

        case NSWorkspace.didHideApplicationNotification,
             NSWorkspace.activeSpaceDidChangeNotification:
            let now = CACurrentMediaTime()
            let dragActive = isEffectiveLeftDragActive(now: now)
            _ = performFastGeometrySync(dragActive: dragActive)
            syncEngine.requestOneShotSync()
            syncEngine.triggerPulse(durationMs: 650, prioritizeFastFirstFrame: true)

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

    /// 进程退出时彻底清理观察者、窗口记忆、异步复核任务、门控条目，并回调协调器销毁对象池热备残留
    private func handleApplicationTerminated(pid: pid_t) {
        guard isRunning else { return }

        let hadTrackedForPID = trackedWindows.contains { $0.ownerPID == pid }
        let wasTarget = hadTrackedForPID
            || (observersByPID[pid] != nil)
            || (targetAppsByPID[pid] != nil)

        detachObserver(for: pid)
        targetAppsByPID.removeValue(forKey: pid)
        lastBrowserTitleFingerprintByPID.removeValue(forKey: pid)
        rememberedMainWindowIDByPID.removeValue(forKey: pid)
        revivalWholeAppReconcileTasksByPID.removeValue(forKey: pid)?.cancel()

        var staleWindowIDs = Set(
            rememberedProtectedWindowMetaByID
                .filter { $0.value.ownerPID == pid }
                .map(\.key)
        )
        for win in trackedWindows where win.ownerPID == pid {
            staleWindowIDs.insert(win.windowID)
        }
        for (wid, entry) in pendingMinimizingWindows where entry.ownerPID == pid {
            staleWindowIDs.insert(wid)
        }
        for (wid, entry) in minimizeRestoreGate.entriesByWindowID where entry.ownerPID == pid {
            staleWindowIDs.insert(wid)
        }

        for wid in staleWindowIDs {
            rememberedProtectedWindowMetaByID.removeValue(forKey: wid)
            cachedMinimizeButtonOffsetByWindowID.removeValue(forKey: wid)
            inspectedUnmatchedOnScreenWindowIDs.remove(wid)
            pendingMinimizingWindows.removeValue(forKey: wid)
            minimizeRestoreGate.removeWindow(wid)
            verifiedWindowKindByID.removeValue(forKey: wid)
            activeDragExpansionsByWindowID.removeValue(forKey: wid)
            ruleMatcher.invalidateWindow(wid)
            revivalBrowserVerifyTasksByWindowID.removeValue(forKey: wid)?.cancel()
            if dragEdgeController.matchesTarget(wid) {
                dragEdgeController.reset()
            }
        }

        minimizeRestoreGate.removeProcess(pid)
        if minimizeRestoreGate.isEmpty {
            cancelMinimizeRestoreWakeTask()
        }
        if let armed = armedMinimizeButton, staleWindowIDs.contains(armed.windowID) {
            armedMinimizeButton = nil
        }

        knownNonTargetPIDs.remove(pid)
        OcclusionCalculator.invalidatePIDCache(for: pid)

        if hadTrackedForPID {
            trackedWindows = trackedWindows.filter { $0.ownerPID != pid }
            if trackedWindows.isEmpty {
                cancelPostClickOcclusionVerify()
                resetDragSessionState()
                syncEngine.setContinuousTracking(false, immediately: true)
            }
        }

        if wasTarget || !staleWindowIDs.isEmpty {
            onTargetProcessTerminated?(pid)
            guard isRunning else { return }
            if hadTrackedForPID {
                publishSnapshots(trackedWindows, forceNotify: true)
            }
            updateBrowserFallbackPolling()
            syncEngine.requestOneShotSync()
        }
    }

    // MARK: - 拖拽活跃期零跨进程快轨、固定中档护边与最小化/程序坞预判

    private func installDragMonitor() {
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
        if dragEventMonitor == nil {
            dragEventMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
                let eventType = event.type
                // 全局鼠标事件在主线程 RunLoop 分发，直接同步处理消除额外 Task 排队延迟
                let eventLocation = event.locationInWindow
                let isCommandDown = event.modifierFlags.contains(.command)
                MainActor.assumeIsolated {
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
            let now = CACurrentMediaTime()
            cancelPostClickOcclusionVerify()
            hardwareMouseUpConsumedAt = 0
            lastLeftMouseEventLocation = location
            lastLeftMouseEventAt = now
            previousMouseLocationForClaim = location
            sawHardwareLeftButtonDuringDrag = (NSEvent.pressedMouseButtons & 1) != 0

            // 若点击落在某受保护窗口外框内但旧快照认为被上层窗挡住，先执行一次零跨进程快轨刷新，
            // 避免上层工作窗刚经快捷键最小化或关闭导致最小化按钮命中、点击预抬升与标题栏护边漏判
            if hasStaleOcclusionCandidate(at: location) {
                _ = performFastGeometrySync(dragActive: false)
            }

            // 检测是否按下某受保护窗口左上角最小化按钮，准备松手零延迟收起遮罩
            armedMinimizeButton = probeMinimizeButtonIfHit(at: location)
            dragEdgeController.reset()
            activeDragExpansionsByWindowID.removeAll()

            if !trackedWindows.isEmpty {
                let hitWindow = trackedWindows
                    .filter { $0.containsVisiblePoint(location) }
                    .min(by: { $0.zOrderIndex < $1.zOrderIndex })

                // 动态物理真夹层双向 0ms 预切换（忽略按住 Command 后台拖窗及即将点击最小化按钮）
                if !isCommandDown && armedMinimizeButton == nil {
                    if let hitWindow {
                        if !hitWindow.isAppActive || hitWindow.occlusions.contains(where: \.needsMaskCutout) {
                            onWillFocusWindowByClick?(hitWindow.windowID, hitWindow.layer)
                        }
                    } else if trackedWindows.contains(where: \.isAppActive) {
                        onWillFocusOtherAppByClick?()
                    }
                }

                if armedMinimizeButton == nil {
                    dragEdgeController.beginPress(
                        hitWindowID: hitWindow?.windowID,
                        windowFrame: hitWindow?.appKitFrame,
                        mouseLocation: location
                    )
                    // 命中标题栏拖动安全带时 0ms 立即预撑四周固定 30pt 护边（透明外框已常驻零重建），
                    // 抢在窗口真正移动之前几十毫秒把护边画上屏，拖拽全程不再切档重绘
                    if let hitWindow {
                        let preArmExpansion = dragEdgeController.currentEdgeExpansion(for: hitWindow.windowID)
                        if preArmExpansion > 0 {
                            activeDragExpansionsByWindowID[hitWindow.windowID] = preArmExpansion
                            onFastOriginSync?([
                                hitWindow.windowID: FastDragGeometry(
                                    frame: hitWindow.appKitFrame,
                                    edgeExpansion: preArmExpansion
                                )
                            ])
                        }
                    }
                }

                lastDragGeometryChangeTime = now
                if !isDraggingMouse {
                    isDraggingMouse = true
                    syncEngine.setContinuousTracking(true)
                } else {
                    syncEngine.setDragLowPowerProbe(false)
                }
            } else {
                if isLocationInDockZone(location) {
                    syncEngine.triggerPulse(durationMs: 900, prioritizeFastFirstFrame: true)
                } else {
                    syncEngine.requestOneShotSync()
                }
            }

        case .leftMouseDragged:
            guard hasActiveRules, !trackedWindows.isEmpty else { return }
            let now = CACurrentMediaTime()
            if (NSEvent.pressedMouseButtons & 1) != 0 {
                sawHardwareLeftButtonDuringDrag = true
            } else if hardwareMouseUpConsumedAt > 0
                && (now - hardwareMouseUpConsumedAt) < Self.hardwareMouseUpGraceSeconds {
                // 丢弃松手瞬间迟到主线程队列的尾部拖拽事件，防止重新开启连续追踪
                return
            }

            if let prev = lastLeftMouseEventLocation, (now - lastLeftMouseEventAt) <= 1.2 {
                previousMouseLocationForClaim = prev
            } else {
                previousMouseLocationForClaim = location
            }
            lastLeftMouseEventLocation = location
            lastLeftMouseEventAt = now
            lastLeftMouseDraggedEventAt = now

            if !isDraggingMouse {
                isDraggingMouse = true
                lastDragGeometryChangeTime = now
                syncEngine.setContinuousTracking(true)
            } else if dragEdgeController.shouldWakeFullRateOnDragMove {
                // 标题栏预撑或拖窗/缩放中途停顿超过 320ms 后再起动时，立刻从 30Hz 低功耗探针唤醒回满刷节拍
                lastDragGeometryChangeTime = now
                syncEngine.setDragLowPowerProbe(false)
            }

            // 标题栏预撑态刚跨过 1pt 移动起点时不等下一次屏幕刷新节拍，当微秒立刻同步推一帧（全会话最多触发 1 次）
            if dragEdgeController.shouldTriggerImmediatePreMoveSync(mouseLocation: location) {
                _ = performFastGeometrySync(dragActive: true)
            }

        case .leftMouseUp:
            let now = CACurrentMediaTime()
            if (NSEvent.pressedMouseButtons & 1) == 0 {
                hardwareMouseUpConsumedAt = now
            }

            // 1. 若松手确认点中最小化按钮，0ms 立即预隐藏该窗口遮罩并登记最小化门控
            if let armed = armedMinimizeButton {
                armedMinimizeButton = nil
                if armed.buttonAppKitFrame.insetBy(dx: -8, dy: -8).contains(location) {
                    markWindowPendingMinimize(
                        armed.windowID,
                        graceSeconds: 0.72,
                        confirmedMinimized: false
                    )
                    syncEngine.triggerPulse(durationMs: 750, prioritizeFastFirstFrame: true)
                }
            }

            // 2. 若点击落在程序坞区域（还原或冷启动受保护应用），仅对已真实离屏的窗口解除预隐藏宽限并启动 950ms 动态脉冲
            if hasActiveRules && isLocationInDockZone(location) {
                clearPendingMinimizingWindowsForDockClick()
                syncEngine.triggerPulse(durationMs: 950, prioritizeFastFirstFrame: true)
            }

            let wasDragging = isDraggingMouse
            let wasActivelyDraggingProtected = isLeftMouseDragging

            resetDragSessionState()

            if wasDragging {
                syncEngine.setContinuousTracking(false)
                // 松手瞬间立刻归位至系统真实坐标、缩回正常应用尺寸并回齐 AppKit 内部面板缓存
                _ = performFastGeometrySync(
                    dragActive: false,
                    forceSyncAllOrigins: true
                )
                if wasActivelyDraggingProtected {
                    onDragSessionEnded?()
                }
            } else if hasActiveRules {
                syncEngine.requestOneShotSync()
            }

            // 当仍有受保护窗口处于被上层压盖状态时，预约一次 520ms 单点轻量补检，
            // 覆盖非受保护上层工作窗最小化动画（约 350~450ms）结束后离屏的过期遮挡清理
            if hasActiveRules && trackedWindows.contains(where: { !$0.occlusions.isEmpty }) {
                schedulePostClickOcclusionVerify()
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

        // 2. 首次探测时通过“按钮 CG 坐标 - 窗口 AX 坐标”求相对偏移，并核对按钮是否处于启用状态
        let axApp = AXUIElementCreateApplication(target.ownerPID)
        let axWindows = fetchAXWindows(for: axApp)
        for axWin in axWindows {
            guard let wid = fastResolveAXWindowID(axWin), wid == target.windowID else { continue }
            if let minBtn = fetchSingleAXElement(from: axWin, attribute: kAXMinimizeButtonAttribute as CFString) {
                if readBoolAttribute(from: minBtn, attribute: kAXEnabledAttribute as CFString) == false {
                    return nil
                }
                if let btnCGFrame = readAXWindowFrame(from: minBtn),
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
            }
            break
        }

        // 3. 标准业务窗交通灯热区兜底（仅对已知标准窗生效，防止把无最小化按钮的弹窗误拦）
        if let verified = verifiedWindowKindByID[target.windowID], !verified.isStandardWindow {
            return nil
        }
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

    /// 结合物理屏 visibleFrame 差值与系统程序坞方位偏好精准判定点击是否落在程序坞区域
    private func isLocationInDockZone(_ point: CGPoint) -> Bool {
        // 1. 常驻程序坞：直接比对 screen.frame 与 screen.visibleFrame 的边缘占用条带
        for screen in NSScreen.screens {
            let f = screen.frame
            let vf = screen.visibleFrame
            let bottomBand = vf.minY - f.minY
            let leftBand = vf.minX - f.minX
            let rightBand = f.maxX - vf.maxX
            let hasVisibleDock = bottomBand >= 12 || leftBand >= 12 || rightBand >= 12
            guard hasVisibleDock, f.contains(point) else { continue }
            if bottomBand >= 12 && point.y <= vf.minY + 12 {
                return true
            }
            if leftBand >= 12 && point.x <= vf.minX + 12 {
                return true
            }
            if rightBand >= 12 && point.x >= vf.maxX - 12 {
                return true
            }
        }

        // 2. 自动隐藏程序坞：按系统 com.apple.dock 的 orientation 方位偏好判定边缘热区
        let orientation = UserDefaults(suiteName: "com.apple.dock")?.string(forKey: "orientation")
        for screen in NSScreen.screens {
            let f = screen.frame
            guard f.contains(point) else { continue }
            switch orientation {
            case "left":
                return (point.x - f.minX) <= 64
            case "right":
                return (f.maxX - point.x) <= 64
            case "bottom":
                return (point.y - f.minY) <= 72
            default:
                return (point.y - f.minY) <= 72
                    || (point.x - f.minX) <= 56
                    || (f.maxX - point.x) <= 56
            }
        }
        return false
    }

    private func markWindowPendingMinimize(
        _ windowID: CGWindowID,
        graceSeconds: CFTimeInterval,
        ownerPID: pid_t = 0,
        fallbackSize: CGSize? = nil,
        confirmedMinimized: Bool = false
    ) {
        let now = CACurrentMediaTime()
        let existingTracked = trackedWindows.first { $0.windowID == windowID }
        let rememberedMeta = rememberedProtectedWindowMetaByID[windowID]
        let resolvedPID: pid_t = {
            if ownerPID > 0 { return ownerPID }
            if let existingTracked { return existingTracked.ownerPID }
            if let rememberedMeta { return rememberedMeta.ownerPID }
            return 0
        }()
        let resolvedSize: CGSize = {
            if let existingTracked,
               existingTracked.cgFrame.width >= Self.minimumWindowDimension,
               existingTracked.cgFrame.height >= Self.minimumWindowDimension {
                return existingTracked.cgFrame.size
            }
            if let rememberedMeta,
               rememberedMeta.lastKnownNormalSize.width >= Self.minimumWindowDimension,
               rememberedMeta.lastKnownNormalSize.height >= Self.minimumWindowDimension {
                return rememberedMeta.lastKnownNormalSize
            }
            if let fallbackSize,
               fallbackSize.width >= Self.minimumWindowDimension,
               fallbackSize.height >= Self.minimumWindowDimension {
                return fallbackSize
            }
            return .zero
        }()

        pendingMinimizingWindows[windowID] = PendingMinimizeEntry(
            startedAt: now,
            deadline: now + graceSeconds,
            ownerPID: resolvedPID
        )
        minimizeRestoreGate.recordMinimized(
            windowID: windowID,
            ownerPID: resolvedPID,
            preMinimizeSize: resolvedSize,
            confirmedMinimized: confirmedMinimized,
            now: now
        )
        AppLogger.tracker.info(
            "登记最小化离屏与还原门控: windowID=\(windowID, privacy: .public), pid=\(resolvedPID, privacy: .public), preSize=\(Int(resolvedSize.width), privacy: .public)x\(Int(resolvedSize.height), privacy: .public), confirmed=\(confirmedMinimized, privacy: .public)"
        )

        if existingTracked != nil {
            let filtered = trackedWindows.filter { $0.windowID != windowID }
            publishSnapshots(filtered)
        }
    }

    /// 维持最小化还原门控期间的合帧脉冲与精确定时唤醒，确保落位瞬间立刻放行并触发 90ms 柔滑淡入
    private func maintainMinimizeRestoreKeepAlive(
        hasSuppressed: Bool,
        minRemainingSeconds: CFTimeInterval,
        now: CFTimeInterval
    ) {
        guard hasSuppressed else {
            if minimizeRestoreGate.isEmpty {
                cancelMinimizeRestoreWakeTask()
            }
            return
        }

        let remaining = max(0.016, minRemainingSeconds)
        if syncEngine.remainingPulseSeconds < remaining + 0.08 {
            let pulseMs = max(380, Int(ceil((remaining + 0.12) * 1000.0)))
            syncEngine.triggerPulse(durationMs: pulseMs, prioritizeFastFirstFrame: true)
        }

        let targetWakeTime = now + remaining + 0.012
        if minimizeRestoreWakeTask == nil || abs(targetWakeTime - minimizeRestoreWakeTargetTime) > 0.015 {
            minimizeRestoreWakeTask?.cancel()
            minimizeRestoreWakeTargetTime = targetWakeTime
            let delayMs = max(20, Int(ceil((remaining + 0.012) * 1000.0)))
            minimizeRestoreWakeTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(delayMs))
                } catch {
                    return
                }
                guard let self, self.isRunning else { return }
                self.minimizeRestoreWakeTask = nil
                self.minimizeRestoreWakeTargetTime = 0
                let wakeNow = CACurrentMediaTime()
                let dragActive = self.isEffectiveLeftDragActive(now: wakeNow)
                _ = self.performFastGeometrySync(dragActive: dragActive)
                self.syncEngine.requestOneShotSync()
            }
        }
    }

    private func cancelMinimizeRestoreWakeTask() {
        minimizeRestoreWakeTask?.cancel()
        minimizeRestoreWakeTask = nil
        minimizeRestoreWakeTargetTime = 0
    }

    private func hasStaleOcclusionCandidate(at point: CGPoint) -> Bool {
        trackedWindows.contains { win in
            !win.occlusions.isEmpty
                && win.appKitFrame.contains(point)
                && !win.containsVisiblePoint(point)
        }
    }

    private func schedulePostClickOcclusionVerify() {
        postClickOcclusionVerifyTask?.cancel()
        postClickOcclusionVerifyTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(Self.postClickOcclusionVerifyDelayMs))
            } catch {
                return
            }
            guard let self, self.isRunning else { return }
            self.postClickOcclusionVerifyTask = nil
            guard !self.isDraggingMouse,
                  self.trackedWindows.contains(where: { !$0.occlusions.isEmpty }) else {
                return
            }
            _ = self.performFastGeometrySync(dragActive: false)
        }
    }

    private func cancelPostClickOcclusionVerify() {
        postClickOcclusionVerifyTask?.cancel()
        postClickOcclusionVerifyTask = nil
    }

    private func cancelAllRevivalVerificationTasks() {
        for task in revivalBrowserVerifyTasksByWindowID.values {
            task.cancel()
        }
        revivalBrowserVerifyTasksByWindowID.removeAll()
        for task in revivalWholeAppReconcileTasksByPID.values {
            task.cancel()
        }
        revivalWholeAppReconcileTasksByPID.removeAll()
    }

    /// 进程重新激活或取消隐藏时，为已确认离屏或超出初始保护期的待最小化窗口放行还原检测
    private func clearPendingMinimizingWindows(forOwnerPID pid: pid_t, now: CFTimeInterval) {
        guard !pendingMinimizingWindows.isEmpty else { return }
        var candidateIDs = Set<CGWindowID>()
        for (wid, entry) in pendingMinimizingWindows where entry.ownerPID == pid {
            candidateIDs.insert(wid)
        }
        for (wid, meta) in rememberedProtectedWindowMetaByID where meta.ownerPID == pid {
            candidateIDs.insert(wid)
        }
        for win in trackedWindows where win.ownerPID == pid {
            candidateIDs.insert(win.windowID)
        }

        for wid in candidateIDs {
            guard let entry = pendingMinimizingWindows[wid] else { continue }
            let observedOffScreen = minimizeRestoreGate.hasObservedOffScreen(wid)
            let pastInitialProtection = (now - entry.startedAt) >= Self.pendingMinimizeInitialProtectionSeconds
            if observedOffScreen || pastInitialProtection {
                pendingMinimizingWindows.removeValue(forKey: wid)
                minimizeRestoreGate.markReadyForRestore(windowID: wid)
            }
        }
    }

    /// 点击程序坞图标时，仅对已确认真正离屏的最小化窗口立刻放行还原检测（尚未离屏的缩小动画不受干扰）
    private func clearPendingMinimizingWindowsForDockClick() {
        guard !pendingMinimizingWindows.isEmpty else { return }
        for wid in Array(pendingMinimizingWindows.keys) {
            if minimizeRestoreGate.hasObservedOffScreen(wid) {
                pendingMinimizingWindows.removeValue(forKey: wid)
                minimizeRestoreGate.markReadyForRestore(windowID: wid)
            }
        }
    }

    /// 综合物理左键按下态与触控板三指拖移等合成左键拖拽保活窗，判定当前左键拖拽是否仍活跃
    private func isEffectiveLeftDragActive(now: CFTimeInterval) -> Bool {
        if (NSEvent.pressedMouseButtons & 1) != 0 {
            return true
        }
        if !sawHardwareLeftButtonDuringDrag
            && lastLeftMouseDraggedEventAt > 0
            && (now - lastLeftMouseDraggedEventAt) <= Self.syntheticDragKeepAliveSeconds {
            return true
        }
        return false
    }

    private func resetDragSessionState() {
        isDraggingMouse = false
        sawHardwareLeftButtonDuringDrag = false
        lastLeftMouseDraggedEventAt = 0
        lastLeftMouseEventLocation = nil
        lastLeftMouseEventAt = 0
        previousMouseLocationForClaim = nil
        dragEdgeController.reset()
        activeDragExpansionsByWindowID.removeAll()
    }

    private func fastResolveAXWindowID(_ axWindow: AXUIElement) -> CGWindowID? {
        guard let fn = Self.axGetWindowSymbol else { return nil }
        var wid: CGWindowID = 0
        return (fn(axWindow, &wid) == .success && wid != 0) ? wid : nil
    }

    /// 解析 AX 通知对应窗口编号（优先 _AXUIElementGetWindow，不可用时按同进程在屏窗口几何兜底）
    private func resolveNotificationWindowID(
        for axWindow: AXUIElement,
        pid: pid_t,
        axFrame: CGRect?
    ) -> CGWindowID? {
        if let wid = fastResolveAXWindowID(axWindow) {
            return wid
        }
        guard let axFrame else { return nil }
        var bestID: CGWindowID?
        var bestScore = CGFloat.greatestFiniteMagnitude
        for win in trackedWindows where win.ownerPID == pid {
            let score = abs(win.cgFrame.origin.x - axFrame.origin.x)
                + abs(win.cgFrame.origin.y - axFrame.origin.y)
                + abs(win.cgFrame.width - axFrame.width)
                + abs(win.cgFrame.height - axFrame.height)
            if score < bestScore && score <= 48 {
                bestScore = score
                bestID = win.windowID
            }
        }
        return bestID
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
                app: app
            )
            knownNonTargetPIDs.remove(pid)
        }
        targetAppsByPID = nextTargetApps

        let desiredPIDs = Set(nextTargetApps.keys)
        let existingPIDs = Set(observersByPID.keys)

        for obsoletePID in existingPIDs.subtracting(desiredPIDs) {
            detachObserver(for: obsoletePID)
            rememberedMainWindowIDByPID.removeValue(forKey: obsoletePID)
            lastBrowserTitleFingerprintByPID.removeValue(forKey: obsoletePID)
            revivalWholeAppReconcileTasksByPID.removeValue(forKey: obsoletePID)?.cancel()
            pendingMinimizingWindows = pendingMinimizingWindows.filter { $0.value.ownerPID != obsoletePID }
            minimizeRestoreGate.removeProcess(obsoletePID)
        }
        if minimizeRestoreGate.isEmpty {
            cancelMinimizeRestoreWakeTask()
        }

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
            if name == kAXUIElementDestroyedNotification,
               let destroyedWID = fastResolveAXWindowID(element) {
                rememberedProtectedWindowMetaByID.removeValue(forKey: destroyedWID)
                cachedMinimizeButtonOffsetByWindowID.removeValue(forKey: destroyedWID)
                pendingMinimizingWindows.removeValue(forKey: destroyedWID)
                minimizeRestoreGate.removeWindow(destroyedWID)
                if minimizeRestoreGate.isEmpty {
                    cancelMinimizeRestoreWakeTask()
                }
                revivalBrowserVerifyTasksByWindowID.removeValue(forKey: destroyedWID)?.cancel()
            }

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
            syncEngine.triggerPulse(durationMs: 450, prioritizeFastFirstFrame: true)

        case kAXWindowMiniaturizedNotification:
            var notifPID: pid_t = 0
            let pid = (AXUIElementGetPid(element, &notifPID) == .success) ? notifPID : 0
            let axFrame = readAXWindowFrame(from: element)
            if let wid = resolveNotificationWindowID(for: element, pid: pid, axFrame: axFrame) {
                markWindowPendingMinimize(
                    wid,
                    graceSeconds: 0.72,
                    ownerPID: pid,
                    fallbackSize: axFrame?.size,
                    confirmedMinimized: true
                )
            }
            syncEngine.triggerPulse(durationMs: 600, prioritizeFastFirstFrame: true)

        case kAXWindowDeminiaturizedNotification:
            var notifPID: pid_t = 0
            let pid = (AXUIElementGetPid(element, &notifPID) == .success) ? notifPID : 0
            if let wid = fastResolveAXWindowID(element) {
                pendingMinimizingWindows.removeValue(forKey: wid)
                minimizeRestoreGate.markReadyForRestore(windowID: wid)
            } else if pid > 0 {
                for wid in Array(pendingMinimizingWindows.keys) {
                    if pendingMinimizingWindows[wid]?.ownerPID == pid {
                        pendingMinimizingWindows.removeValue(forKey: wid)
                        minimizeRestoreGate.markReadyForRestore(windowID: wid)
                    }
                }
                for (wid, entry) in minimizeRestoreGate.entriesByWindowID where entry.ownerPID == pid {
                    minimizeRestoreGate.markReadyForRestore(windowID: wid)
                }
            }
            let now = CACurrentMediaTime()
            let dragActive = isEffectiveLeftDragActive(now: now)
            _ = performFastGeometrySync(dragActive: dragActive)
            syncEngine.triggerPulse(durationMs: 650, prioritizeFastFirstFrame: true)

        case kAXMovedNotification, kAXResizedNotification:
            let now = CACurrentMediaTime()
            if !isDraggingMouse {
                let dragActive = isEffectiveLeftDragActive(now: now)
                let fastResult = performFastGeometrySync(dragActive: dragActive)
                if fastResult.anyGeometryChanged {
                    syncEngine.triggerPulse(durationMs: 360, prioritizeFastFirstFrame: true)
                }
            }

        default:
            syncEngine.requestOneShotSync()
        }
    }

    // MARK: - 快慢双轨帧调度（快轨 0 次跨进程 AX IPC，全量轨结构/规则校准）

    private func handleFrameTick(mode: DisplaySyncEngine.TickMode, requestedFullSync: Bool) {
        guard isRunning else { return }
        let now = CACurrentMediaTime()
        let dragActive = isEffectiveLeftDragActive(now: now)

        switch mode {
        case .dragTracking:
            var forceResetOrigins = false
            var endedDragInTick = false
            if isDraggingMouse && !dragActive {
                // 防御 WindowServer 吞掉 .leftMouseUp：硬件左键松开且无合成拖拽时立即退出保活、缩回原尺寸并回齐 AppKit 缓存
                forceResetOrigins = true
                endedDragInTick = isLeftMouseDragging
                resetDragSessionState()
                syncEngine.setContinuousTracking(false)
            }
            let fastResult = performFastGeometrySync(
                dragActive: dragActive,
                forceSyncAllOrigins: forceResetOrigins
            )
            if forceResetOrigins && trackedWindows.contains(where: { !$0.occlusions.isEmpty }) {
                schedulePostClickOcclusionVerify()
            }
            if endedDragInTick {
                onDragSessionEnded?()
            }

            let tickEndNow = CACurrentMediaTime()
            if fastResult.anyGeometryChanged {
                lastDragGeometryChangeTime = tickEndNow
                syncEngine.setDragLowPowerProbe(false)
            } else if dragActive && (tickEndNow - lastDragGeometryChangeTime) > 0.32 {
                // 在无关软件长按框选文字且超过 320ms 无受保护窗口变动时，自动降频至 30Hz 轻探针省电
                syncEngine.setDragLowPowerProbe(true)
            }

            if fastResult.hasUnclaimedNewWindow
                || (requestedFullSync && !fastResult.anyGeometryChanged && !dragActive && fastResult.revivedWindows.isEmpty) {
                if tickEndNow - lastPulseFullSyncTime >= 0.055 {
                    lastPulseFullSyncTime = tickEndNow
                    performSyncSnapshot()
                }
            }

        case .lifecyclePulse:
            let fastResult = performFastGeometrySync(dragActive: dragActive)
            if fastResult.anyGeometryChanged {
                syncEngine.triggerPulse(durationMs: 360, prioritizeFastFirstFrame: true)
            }
            if fastResult.hasUnclaimedNewWindow && fastResult.revivedWindows.isEmpty {
                let pulseNow = CACurrentMediaTime()
                if pulseNow - lastPulseFullSyncTime >= 0.040 {
                    lastPulseFullSyncTime = pulseNow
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
        let revivedWindows: [RevivedWindowVerification]
        let anyGeometryChanged: Bool
    }

    /// 零跨进程 AX IPC 几何快轨（单帧 < 1ms）：
    /// 1. 拖拽期直查底层 WindowServer 单窗实时坐标，结合上层遮挡与物理夹层拓扑校验；
    /// 2. 跨最小化还原的老整应用与浏览器窗口经动画门控放行后首帧零 AX 阻塞直接复活盖罩，再异步单窗复核；
    /// 3. 纯平移拓扑校验通过后走零重算直通快道，搭配底层原子直移与四周固定 30pt 护边跟手
    @discardableResult
    private func performFastGeometrySync(
        dragActive: Bool,
        forceSyncAllOrigins: Bool = false
    ) -> FastSyncResult {
        guard isRunning else {
            return FastSyncResult(hasUnclaimedNewWindow: false, revivedWindows: [], anyGeometryChanged: false)
        }
        guard configStore.globalSettings.isGlobalEnabled else {
            activeDragExpansionsByWindowID.removeAll()
            publishSnapshots([])
            return FastSyncResult(hasUnclaimedNewWindow: false, revivedWindows: [], anyGeometryChanged: false)
        }

        let now = CACurrentMediaTime()
        if !pendingMinimizingWindows.isEmpty {
            pendingMinimizingWindows = pendingMinimizingWindows.filter { $0.value.deadline > now }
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

        if minimizeRestoreGate.hasAnyState {
            minimizeRestoreGate.syncOffScreenWindows(
                onScreenWindowIDs: Set(onScreenByWindowID.keys),
                now: now
            )
        }

        var hasSuppressedMinimizeRestore = false
        var minSuppressRemainingSeconds = CFTimeInterval.greatestFiniteMagnitude

        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let currentMouse = NSEvent.mouseLocation
        let previousMouseForClaim: CGPoint? = {
            if let prev = previousMouseLocationForClaim,
               (now - lastLeftMouseEventAt) <= Self.freshMouseSampleMaxAgeSeconds {
                return prev
            }
            return nil
        }()

        struct SurvivingWindowFrame {
            let existing: TrackedWindowInfo
            let entry: SystemWindowEntry
            let cgFrame: CGRect
            let frameMoved: Bool
            let sizeChanged: Bool
            let appKitFrame: CGRect
            let screenLabel: String
            let targetIdx: Int?
            let newZOrder: Int
            let isAppActive: Bool
            let occlusions: [OcclusionRegion]
        }

        var survivingFrames: [SurvivingWindowFrame] = []
        survivingFrames.reserveCapacity(trackedWindows.count)
        var trackedIDs = Set<CGWindowID>()
        var anyGeometryChanged = false
        var anyStructureOrMetadataChanged = false
        var anySizeChanged = false
        var movedPureTranslationCandidates: [(windowID: CGWindowID, appKitFrame: CGRect, realDX: CGFloat, realDY: CGFloat)] = []

        for existing in trackedWindows {
            if pendingMinimizingWindows[existing.windowID] != nil {
                anyGeometryChanged = true
                anyStructureOrMetadataChanged = true
                continue
            }
            if targetAppsByPID[existing.ownerPID]?.app.isHidden == true {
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

            if minimizeRestoreGate.isMinimized(existing.windowID) {
                let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                switch minimizeRestoreGate.evaluateOnScreen(
                    windowID: existing.windowID,
                    currentSize: entry.cgBounds.size,
                    reduceMotion: reduceMotion,
                    now: now
                ) {
                case .suppress(let remainingSeconds, let isFirstDetection):
                    hasSuppressedMinimizeRestore = true
                    minSuppressRemainingSeconds = min(minSuppressRemainingSeconds, remainingSeconds)
                    if isFirstDetection {
                        AppLogger.tracker.info(
                            "最小化窗口还原动画门控拦截(快轨在屏): windowID=\(existing.windowID, privacy: .public), size=\(Int(entry.cgBounds.width), privacy: .public)x\(Int(entry.cgBounds.height), privacy: .public)"
                        )
                    }
                    anyGeometryChanged = true
                    anyStructureOrMetadataChanged = true
                    continue
                case .allowWithSoftFade:
                    AppLogger.tracker.info(
                        "最小化窗口还原落位放行(快轨): windowID=\(existing.windowID, privacy: .public), softFade=true"
                    )
                    anyStructureOrMetadataChanged = true
                case .allowWithoutSoftFade, .notTracked:
                    break
                }
            }

            trackedIDs.insert(existing.windowID)
            // 底层窗口直推通道可用时优先直读 WindowServer 单窗实时坐标（比全桌面窗口表延迟低 15~25ms）
            let liveCGBounds: CGRect
            if (dragActive || forceSyncAllOrigins),
               let slsBounds = SkyLightWindowBridge.shared.windowBoundsCG(for: existing.windowID) {
                liveCGBounds = slsBounds
            } else {
                liveCGBounds = entry.cgBounds
            }
            let frameMoved = (liveCGBounds != existing.cgFrame)
            let sizeChanged = abs(liveCGBounds.width - existing.cgFrame.width) >= 0.25
                || abs(liveCGBounds.height - existing.cgFrame.height) >= 0.25
            if frameMoved {
                anyGeometryChanged = true
            }
            if sizeChanged {
                anySizeChanged = true
                anyStructureOrMetadataChanged = true
                rememberedProtectedWindowMetaByID[existing.windowID]?.lastKnownNormalSize = liveCGBounds.size
            }

            let appKitFrame = frameMoved
                ? OcclusionCalculator.cgRectToAppKit(liveCGBounds, primaryHeight: primaryHeight)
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

            let isAppActive = (existing.ownerPID == frontmostPID)
            let newZOrder = targetIdx ?? existing.zOrderIndex
            if isAppActive != existing.isAppActive {
                anyStructureOrMetadataChanged = true
            }

            if !sizeChanged && frameMoved {
                let realDX = appKitFrame.origin.x - existing.appKitFrame.origin.x
                let realDY = appKitFrame.origin.y - existing.appKitFrame.origin.y
                if abs(realDX) >= 1.0 || abs(realDY) >= 1.0 {
                    movedPureTranslationCandidates.append((existing.windowID, appKitFrame, realDX, realDY))
                }
            }

            survivingFrames.append(
                SurvivingWindowFrame(
                    existing: existing,
                    entry: entry,
                    cgFrame: liveCGBounds,
                    frameMoved: frameMoved,
                    sizeChanged: sizeChanged,
                    appKitFrame: appKitFrame,
                    screenLabel: screenLabel,
                    targetIdx: targetIdx,
                    newZOrder: newZOrder,
                    isAppActive: isAppActive,
                    occlusions: occlusions
                )
            )
        }

        let previousDragExpansionsByWindowID = activeDragExpansionsByWindowID

        // 拖拽护边控制器状态维护：非拖拽立刻清零；发现任意缩放立即锁定为缩放禁用护边；支持迟到平移认领（三指拖移）
        if !dragActive {
            if dragEdgeController.hasAnyState || !activeDragExpansionsByWindowID.isEmpty {
                dragEdgeController.reset()
                activeDragExpansionsByWindowID.removeAll()
            }
        } else if anySizeChanged {
            if dragEdgeController.hasAnyState {
                dragEdgeController.lockAsResize()
            }
            activeDragExpansionsByWindowID.removeAll()
        } else if !dragEdgeController.hasAnyState && movedPureTranslationCandidates.count == 1 {
            let candidate = movedPureTranslationCandidates[0]
            let claimed = dragEdgeController.tryClaimLateTranslation(
                windowID: candidate.windowID,
                windowFrame: candidate.appKitFrame,
                realDX: candidate.realDX,
                realDY: candidate.realDY,
                currentMouse: currentMouse,
                previousMouse: previousMouseForClaim,
                allowNearWindowFallback: !sawHardwareLeftButtonDuringDrag
            )
            if claimed && !isDraggingMouse {
                isDraggingMouse = true
                lastDragGeometryChangeTime = now
                syncEngine.setContinuousTracking(true)
            }
        }

        // 校验受保护窗口之间的相对 Z 序是否发生变化（过滤无关浮窗导致的全局 zOrderIndex 跳动）
        if survivingFrames.count > 1 && !anyStructureOrMetadataChanged {
            let oldOrder = survivingFrames
                .sorted { $0.existing.zOrderIndex < $1.existing.zOrderIndex }
                .map(\.existing.windowID)
            let newOrder = survivingFrames
                .sorted { $0.newZOrder < $1.newZOrder }
                .map(\.existing.windowID)
            if oldOrder != newOrder {
                anyStructureOrMetadataChanged = true
            }
        }

        var updated: [TrackedWindowInfo] = []
        updated.reserveCapacity(survivingFrames.count)
        var anyOriginChanged = false
        var fastGeometriesByWindowID: [CGWindowID: FastDragGeometry] = [:]
        var nextDragExpansionsByWindowID: [CGWindowID: CGFloat] = [:]

        for item in survivingFrames {
            let existing = item.existing

            // 精细拓扑校验：物理夹层态被上层完全压盖时不撤罩，仅检查同层压盖有无、离屏变更与夹层漂移；
            // 非夹层态继续校验是否完全遮挡及同层挖洞区变更
            let hadSameLayerOccluder = existing.occlusions.contains(where: \.needsMaskCutout)
            let hasSameLayerOccluder = item.occlusions.contains(where: \.needsMaskCutout)
            if hadSameLayerOccluder != hasSameLayerOccluder {
                anyGeometryChanged = true
                anyStructureOrMetadataChanged = true
            }

            let sandwichState = overlaySandwichStateProvider?(existing.windowID)
            if let sandwichState {
                if sandwichState.needsFullSync {
                    anyStructureOrMetadataChanged = true
                }
                if sandwichState.isInPhysicalSandwich {
                    let wasOutsideScreens = !NSScreen.screens.isEmpty
                        && OcclusionCalculator.computeVisibleBoundsOnScreens(for: existing.appKitFrame) == nil
                    let isNowOutsideScreens = !NSScreen.screens.isEmpty
                        && OcclusionCalculator.computeVisibleBoundsOnScreens(for: item.appKitFrame) == nil
                    if wasOutsideScreens != isNowOutsideScreens {
                        anyGeometryChanged = true
                        anyStructureOrMetadataChanged = true
                    }
                    if OcclusionCalculator.needsPhysicalSandwichReorder(
                        targetWindowID: existing.windowID,
                        overlayWindowNumber: sandwichState.overlayWindowNumber,
                        systemZOrderByWindowID: zOrderByWindowID,
                        frontToBackWindowIDs: orderedWindowIDs,
                        ownOverlayWindowIDs: excludedOverlayIDs
                    ) {
                        anyStructureOrMetadataChanged = true
                    }
                } else {
                    let wasFullyOccluded = OcclusionCalculator.isFullyOccluded(
                        frameAppKit: existing.appKitFrame,
                        occlusions: existing.occlusions
                    )
                    let isNowFullyOccluded = OcclusionCalculator.isFullyOccluded(
                        frameAppKit: item.appKitFrame,
                        occlusions: item.occlusions
                    )
                    if wasFullyOccluded != isNowFullyOccluded {
                        anyGeometryChanged = true
                        anyStructureOrMetadataChanged = true
                    }
                    let oldCutouts = existing.occlusions.filter(\.needsMaskCutout)
                    let newCutouts = item.occlusions.filter(\.needsMaskCutout)
                    if oldCutouts != newCutouts {
                        anyGeometryChanged = true
                        anyStructureOrMetadataChanged = true
                    }
                }
            } else if item.occlusions != existing.occlusions {
                anyGeometryChanged = true
                anyStructureOrMetadataChanged = true
            }

            let previousExpansion = previousDragExpansionsByWindowID[existing.windowID] ?? 0
            let edgeExpansion: CGFloat
            if dragActive && !item.sizeChanged && dragEdgeController.matchesTarget(existing.windowID) {
                edgeExpansion = dragEdgeController.updateEdgeExpansion(
                    windowID: existing.windowID,
                    realAppKitFrame: item.appKitFrame,
                    currentMouse: currentMouse,
                    now: now
                )
            } else {
                edgeExpansion = 0
            }

            if edgeExpansion > 0 {
                nextDragExpansionsByWindowID[existing.windowID] = edgeExpansion
            }
            let expansionChanged = abs(edgeExpansion - previousExpansion) >= 0.25
            if item.frameMoved || expansionChanged || forceSyncAllOrigins {
                anyOriginChanged = true
                fastGeometriesByWindowID[existing.windowID] = FastDragGeometry(
                    frame: item.appKitFrame,
                    edgeExpansion: edgeExpansion,
                    forceSyncAppKitOrigin: forceSyncAllOrigins
                )
            }

            updated.append(
                TrackedWindowInfo(
                    windowID: existing.windowID,
                    ownerPID: existing.ownerPID,
                    bundleIdentifier: existing.bundleIdentifier,
                    layer: item.entry.layer,
                    cgFrame: item.cgFrame,
                    appKitFrame: item.appKitFrame,
                    isMainWindow: existing.isMainWindow,
                    isFocusedWindow: existing.isFocusedWindow,
                    isAppActive: item.isAppActive,
                    matchedRuleID: existing.matchedRuleID,
                    matchedRuleName: existing.matchedRuleName,
                    screenLabel: item.screenLabel,
                    occlusions: item.occlusions,
                    zOrderIndex: item.newZOrder
                )
            )
        }

        // 扫描在屏普通窗口：
        // 1. 若属于跨最小化记忆的已认证窗口（整应用或浏览器），经动画门控放行后首帧零 AX 阻塞直接复活盖罩；
        // 2. 其余未认领窗口或刚冷启动新进程触发脉冲全量认领
        let activeTargetBundles = configStore.activeTargetBundleIdentifiers
        let enabledRulesByID: [UUID: AppPrivacyRule] = Dictionary(
            uniqueKeysWithValues: configStore.rules
                .filter(\.isEnabled)
                .map { ($0.id, $0) }
        )
        if knownNonTargetPIDs.count > 256 {
            knownNonTargetPIDs.removeAll(keepingCapacity: true)
        }

        var foundUnclaimed = false
        var needsObserverReconcile = false
        var revivedWindows: [RevivedWindowVerification] = []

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
                if targetAppsByPID[entry.ownerPID]?.app.isHidden == true {
                    continue
                }

                // 最小化还原动画门控：处于变形过渡期的窗拦截不提前弹黑框
                if minimizeRestoreGate.isMinimized(entry.windowID) {
                    let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                    switch minimizeRestoreGate.evaluateOnScreen(
                        windowID: entry.windowID,
                        currentSize: entry.cgBounds.size,
                        reduceMotion: reduceMotion,
                        now: now
                    ) {
                    case .suppress(let remainingSeconds, let isFirstDetection):
                        hasSuppressedMinimizeRestore = true
                        minSuppressRemainingSeconds = min(minSuppressRemainingSeconds, remainingSeconds)
                        if isFirstDetection {
                            AppLogger.tracker.info(
                                "检测到最小化窗口开始还原，启动动画门控拦截(快轨): windowID=\(entry.windowID, privacy: .public), waitMs=\(Int(remainingSeconds * 1000), privacy: .public), size=\(Int(entry.cgBounds.width), privacy: .public)x\(Int(entry.cgBounds.height), privacy: .public)"
                            )
                        }
                        continue
                    case .allowWithSoftFade:
                        AppLogger.tracker.info(
                            "最小化窗口还原动画落位放行(快轨复活): windowID=\(entry.windowID, privacy: .public), softFade=true, size=\(Int(entry.cgBounds.width), privacy: .public)x\(Int(entry.cgBounds.height), privacy: .public)"
                        )
                    case .allowWithoutSoftFade, .notTracked:
                        break
                    }
                }

                // 跨最小化/切空间老窗口零等待首帧复活（整应用 + 浏览器双模式）
                if let meta = rememberedProtectedWindowMetaByID[entry.windowID],
                   meta.ownerPID == entry.ownerPID,
                   let liveRule = enabledRulesByID[meta.matchedRuleID] {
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
                            layer: entry.layer,
                            cgFrame: entry.cgBounds,
                            appKitFrame: appKitFrame,
                            isMainWindow: meta.isMainWindow,
                            isFocusedWindow: entry.ownerPID == frontmostPID,
                            isAppActive: entry.ownerPID == frontmostPID,
                            matchedRuleID: liveRule.id,
                            matchedRuleName: liveRule.displayName,
                            screenLabel: screenLabel,
                            occlusions: occlusions,
                            zOrderIndex: index
                        )
                    )
                    trackedIDs.insert(entry.windowID)
                    revivedWindows.append(
                        RevivedWindowVerification(
                            windowID: entry.windowID,
                            ownerPID: entry.ownerPID,
                            bundleIdentifier: meta.bundleIdentifier,
                            triggerMode: liveRule.triggerMode
                        )
                    )
                    anyGeometryChanged = true
                    anyStructureOrMetadataChanged = true
                    continue
                }

                if observersByPID[entry.ownerPID] != nil {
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

        if !revivedWindows.isEmpty {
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

        let hadActiveExpansionsBefore = !previousDragExpansionsByWindowID.isEmpty
        activeDragExpansionsByWindowID = nextDragExpansionsByWindowID

        // 纯平移直通快道：仅鼠标拖拽中或松手归正时直接提交底层实时位置与护边档位；快捷键/分屏工具瞬移窗口走常规发布，同步刷新聚光灯与悬停态
        let canUseFastOriginShortcut = (dragActive || forceSyncAllOrigins)
            && !anyStructureOrMetadataChanged
            && (anyOriginChanged || !fastGeometriesByWindowID.isEmpty)
        if canUseFastOriginShortcut,
           let fastSync = onFastOriginSync {
            if updated != trackedWindows {
                trackedWindows = updated
            }
            if !fastGeometriesByWindowID.isEmpty {
                fastSync(fastGeometriesByWindowID)
            }
        } else {
            // 松手强制归位或检测到物理夹层/结构变更时，即使窗口坐标与上帧相同也必须强制同步，防止护边卡住或夹层重锚被跳过
            let forceNotify = !nextDragExpansionsByWindowID.isEmpty
                || hadActiveExpansionsBefore
                || forceSyncAllOrigins
                || anyStructureOrMetadataChanged
            publishSnapshots(updated, forceNotify: forceNotify)
        }

        if !revivedWindows.isEmpty {
            schedulePostRevivalVerification(for: revivedWindows)
        }

        maintainMinimizeRestoreKeepAlive(
            hasSuppressed: hasSuppressedMinimizeRestore,
            minRemainingSeconds: minSuppressRemainingSeconds,
            now: now
        )

        return FastSyncResult(
            hasUnclaimedNewWindow: foundUnclaimed,
            revivedWindows: revivedWindows,
            anyGeometryChanged: anyGeometryChanged
        )
    }

    // MARK: - 零等待复活后的轻量单窗异步复核

    private func schedulePostRevivalVerification(for revivedWindows: [RevivedWindowVerification]) {
        for item in revivedWindows {
            switch item.triggerMode {
            case .browserKeywords:
                guard revivalBrowserVerifyTasksByWindowID[item.windowID] == nil else { continue }
                revivalBrowserVerifyTasksByWindowID[item.windowID] = Task { [weak self] in
                    do {
                        try await Task.sleep(for: .milliseconds(16))
                    } catch {
                        return
                    }
                    guard let self, self.isRunning else { return }
                    self.revivalBrowserVerifyTasksByWindowID.removeValue(forKey: item.windowID)
                    self.verifyRevivedBrowserWindow(item, attempt: 0)
                }

            case .wholeApp:
                guard revivalWholeAppReconcileTasksByPID[item.ownerPID] == nil else { continue }
                revivalWholeAppReconcileTasksByPID[item.ownerPID] = Task { [weak self] in
                    do {
                        try await Task.sleep(for: .milliseconds(50))
                    } catch {
                        return
                    }
                    guard let self, self.isRunning else { return }
                    self.revivalWholeAppReconcileTasksByPID.removeValue(forKey: item.ownerPID)
                    self.reconcileRevivedWholeAppProcess(pid: item.ownerPID)
                }
            }
        }
    }

    /// 浏览器复活窗口单窗复核：16ms 后读取真实标题并重配规则，若首帧属性未就绪最多再补 2 次 35ms 轻量重试，不再命中则无感撤罩
    private func verifyRevivedBrowserWindow(_ item: RevivedWindowVerification, attempt: Int = 0) {
        guard isRunning,
              let trackedIndex = trackedWindows.firstIndex(where: { $0.windowID == item.windowID }) else {
            return
        }

        func scheduleRetryIfNeeded() {
            guard attempt < 2, revivalBrowserVerifyTasksByWindowID[item.windowID] == nil else {
                return
            }
            revivalBrowserVerifyTasksByWindowID[item.windowID] = Task { [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(35))
                } catch {
                    return
                }
                guard let self, self.isRunning else { return }
                self.revivalBrowserVerifyTasksByWindowID.removeValue(forKey: item.windowID)
                self.verifyRevivedBrowserWindow(item, attempt: attempt + 1)
            }
        }

        let axApp = AXUIElementCreateApplication(item.ownerPID)
        let axWindows = fetchAXWindows(for: axApp)
        if let observer = observersByPID[item.ownerPID] {
            attachWindowLevelNotifications(for: item.ownerPID, windows: axWindows, observer: observer)
        }
        guard !axWindows.isEmpty else {
            scheduleRetryIfNeeded()
            return
        }

        var targetAXWindow: AXUIElement?
        if Self.axGetWindowSymbol != nil {
            for axWin in axWindows {
                if fastResolveAXWindowID(axWin) == item.windowID {
                    targetAXWindow = axWin
                    break
                }
            }
        } else {
            let trackedCGFrame = trackedWindows[trackedIndex].cgFrame
            var bestScore = CGFloat.greatestFiniteMagnitude
            for axWin in axWindows {
                guard let axFrame = readAXWindowFrame(from: axWin) else { continue }
                let score = abs(axFrame.origin.x - trackedCGFrame.origin.x)
                    + abs(axFrame.origin.y - trackedCGFrame.origin.y)
                    + abs(axFrame.width - trackedCGFrame.width)
                    + abs(axFrame.height - trackedCGFrame.height)
                if score < bestScore && score <= 48 {
                    bestScore = score
                    targetAXWindow = axWin
                }
            }
        }

        guard let axWin = targetAXWindow,
              let title = readStringAttribute(from: axWin, attribute: kAXTitleAttribute as CFString) else {
            scheduleRetryIfNeeded()
            return
        }

        ruleMatcher.invalidateWindow(item.windowID)
        let enabledRules = configStore.enabledRules(for: item.bundleIdentifier)
        if let matchResult = ruleMatcher.match(
            bundleIdentifier: item.bundleIdentifier,
            windowID: item.windowID,
            windowTitle: title,
            axWindow: axWin,
            rules: enabledRules
        ) {
            let matchedRule = enabledRules.first { $0.id == matchResult.ruleID }
            guard let liveIndex = trackedWindows.firstIndex(where: { $0.windowID == item.windowID }) else {
                return
            }
            let current = trackedWindows[liveIndex]
            let updatedInfo = TrackedWindowInfo(
                windowID: current.windowID,
                ownerPID: current.ownerPID,
                bundleIdentifier: current.bundleIdentifier,
                layer: current.layer,
                cgFrame: current.cgFrame,
                appKitFrame: current.appKitFrame,
                isMainWindow: current.isMainWindow,
                isFocusedWindow: current.isFocusedWindow,
                isAppActive: current.isAppActive,
                matchedRuleID: matchResult.ruleID,
                matchedRuleName: matchResult.ruleName,
                screenLabel: current.screenLabel,
                occlusions: current.occlusions,
                zOrderIndex: current.zOrderIndex
            )
            rememberedProtectedWindowMetaByID[item.windowID] = RememberedProtectedWindowMeta(
                ownerPID: current.ownerPID,
                bundleIdentifier: current.bundleIdentifier,
                isMainWindow: current.isMainWindow,
                triggerMode: matchedRule?.triggerMode ?? item.triggerMode,
                matchedRuleID: matchResult.ruleID,
                lastKnownNormalSize: current.cgFrame.size
            )
            if updatedInfo != current {
                var next = trackedWindows
                next[liveIndex] = updatedInfo
                publishSnapshots(next)
            }
        } else {
            rememberedProtectedWindowMetaByID.removeValue(forKey: item.windowID)
            inspectedUnmatchedOnScreenWindowIDs.insert(item.windowID)
            let filtered = trackedWindows.filter { $0.windowID != item.windowID }
            AppLogger.tracker.info("浏览器复活单窗复核不再命中规则，已无感撤罩并清除记忆: windowID=\(item.windowID, privacy: .public)")
            publishSnapshots(filtered)
        }
    }

    private func reconcileRevivedWholeAppProcess(pid: pid_t) {
        guard isRunning, let observer = observersByPID[pid] else { return }
        let axApp = AXUIElementCreateApplication(pid)
        let windows = fetchAXWindows(for: axApp)
        if !windows.isEmpty {
            attachWindowLevelNotifications(for: pid, windows: windows, observer: observer)
        }
    }

    // MARK: - 核心快照融合计算

    private func performSyncSnapshot() {
        guard isRunning else { return }
        let now = CACurrentMediaTime()
        let dragActive = isEffectiveLeftDragActive(now: now)
        if !dragActive {
            activeDragExpansionsByWindowID.removeAll()
        }

        guard configStore.globalSettings.isGlobalEnabled else {
            activeDragExpansionsByWindowID.removeAll()
            publishSnapshots([])
            return
        }

        let targetBundleIDs = configStore.activeTargetBundleIdentifiers
        guard !targetBundleIDs.isEmpty else {
            publishSnapshots([])
            return
        }

        if !pendingMinimizingWindows.isEmpty {
            pendingMinimizingWindows = pendingMinimizingWindows.filter { $0.value.deadline > now }
        }

        let excludedOverlayIDs = excludedOcclusionWindowIDsProvider?() ?? []
        let primaryHeight = OcclusionCalculator.primaryScreenHeight()
        let frontToBackWindows = OcclusionCalculator.captureOnScreenWindows()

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

        if minimizeRestoreGate.hasAnyState {
            minimizeRestoreGate.syncOffScreenWindows(
                onScreenWindowIDs: Set(onScreenByWindowID.keys),
                now: now
            )
        }

        var hasSuppressedMinimizeRestore = false
        var minSuppressRemainingSeconds = CFTimeInterval.greatestFiniteMagnitude

        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let runningTargets = targetAppsByPID.values.filter { info in
            targetBundleIDs.contains(info.bundleIdentifier) && !info.app.isTerminated && !info.app.isHidden
        }

        var results: [TrackedWindowInfo] = []
        var activeOnScreenIDs = Set<CGWindowID>()
        var nextInspectedUnmatchedIDs = Set<CGWindowID>()

        for info in runningTargets {
            let bundleID = info.bundleIdentifier
            let pid = info.pid
            let isAppActive = (pid == frontmostPID)

            let pidCGWindows = onScreenByPID[pid] ?? []
            guard !pidCGWindows.isEmpty else { continue }

            let axApp = AXUIElementCreateApplication(pid)
            let axWindows = fetchAXWindows(for: axApp)
            if let observer = observersByPID[pid] {
                attachWindowLevelNotifications(for: pid, windows: axWindows, observer: observer)
            }

            let focusedAXWindow = fetchSingleAXElement(from: axApp, attribute: kAXFocusedWindowAttribute as CFString)
            let mainAXWindow = fetchSingleAXElement(from: axApp, attribute: kAXMainWindowAttribute as CFString)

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
            var gateSuppressedWindowIDsForPID = Set<CGWindowID>()

            for axWin in axWindows {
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

                guard let windowID = resolvedID,
                      pendingMinimizingWindows[windowID] == nil,
                      let cgEntry = onScreenByWindowID[windowID],
                      cgEntry.layer == 0,
                      cgEntry.alpha > 0.01 else {
                    continue
                }

                let liveCGFrame: CGRect
                if dragActive,
                   let slsBounds = SkyLightWindowBridge.shared.windowBoundsCG(for: windowID) {
                    liveCGFrame = slsBounds
                } else {
                    liveCGFrame = cgEntry.cgBounds
                }
                guard liveCGFrame.width >= Self.minimumWindowDimension,
                      liveCGFrame.height >= Self.minimumWindowDimension else {
                    continue
                }

                if minimizeRestoreGate.isMinimized(windowID) {
                    let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                    switch minimizeRestoreGate.evaluateOnScreen(
                        windowID: windowID,
                        currentSize: liveCGFrame.size,
                        reduceMotion: reduceMotion,
                        now: now
                    ) {
                    case .suppress(let remainingSeconds, let isFirstDetection):
                        gateSuppressedWindowIDsForPID.insert(windowID)
                        hasSuppressedMinimizeRestore = true
                        minSuppressRemainingSeconds = min(minSuppressRemainingSeconds, remainingSeconds)
                        if isFirstDetection {
                            AppLogger.tracker.info(
                                "检测到最小化窗口开始还原，启动动画门控拦截(全量轨): windowID=\(windowID, privacy: .public), waitMs=\(Int(remainingSeconds * 1000), privacy: .public), size=\(Int(liveCGFrame.width), privacy: .public)x\(Int(liveCGFrame.height), privacy: .public)"
                            )
                        }
                        continue
                    case .allowWithSoftFade:
                        AppLogger.tracker.info(
                            "最小化窗口还原动画落位放行(全量轨): windowID=\(windowID, privacy: .public), softFade=true, size=\(Int(liveCGFrame.width), privacy: .public)x\(Int(liveCGFrame.height), privacy: .public)"
                        )
                    case .allowWithoutSoftFade, .notTracked:
                        break
                    }
                }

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
                    // 浏览器切回工作标签页后立即清掉该窗跨最小化记忆，防下次误复活
                    if rememberedProtectedWindowMetaByID[candidate.windowID]?.triggerMode == .browserKeywords {
                        rememberedProtectedWindowMetaByID.removeValue(forKey: candidate.windowID)
                    }
                    continue
                }

                matchedWindowIDsForPID.insert(candidate.windowID)
                let matchedRule = enabledRulesForApp.first { $0.id == matchResult.ruleID }
                let triggerMode = matchedRule?.triggerMode ?? .wholeApp
                let isMainWindow: Bool
                if triggerMode == .browserKeywords {
                    isMainWindow = candidate.isStandardWindow
                } else {
                    isMainWindow = (candidate.windowID == stableMainWindowID)
                }

                // 整应用与浏览器定向双模式均持久化已认证窗口记忆（含正常尺寸基线），支撑后续最小化零等待首帧复活与门控校验
                rememberedProtectedWindowMetaByID[candidate.windowID] = RememberedProtectedWindowMeta(
                    ownerPID: pid,
                    bundleIdentifier: bundleID,
                    isMainWindow: isMainWindow,
                    triggerMode: triggerMode,
                    matchedRuleID: matchResult.ruleID,
                    lastKnownNormalSize: candidate.cgFrame.size
                )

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
                        layer: candidate.cgEntry.layer,
                        cgFrame: candidate.cgFrame,
                        appKitFrame: appKitFrame,
                        isMainWindow: isMainWindow,
                        isFocusedWindow: candidate.isAXFocused,
                        isAppActive: isAppActive,
                        matchedRuleID: matchResult.ruleID,
                        matchedRuleName: matchResult.ruleName,
                        screenLabel: screenLabel,
                        occlusions: occlusions,
                        zOrderIndex: targetIdx ?? Int.max
                    )
                )
            }

            // 兜底检查：若某处于最小化门控的在屏窗口尚未出现在 AX 窗口列表里，仍在全量轨同步推进其门控状态并续期唤醒
            var gateReleasedWindowIDsForPID = Set<CGWindowID>()
            let reduceMotionForFallback = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            for entry in pidCGWindows where !aliveAXWindowIDs.contains(entry.windowID)
                && !gateSuppressedWindowIDsForPID.contains(entry.windowID)
                && pendingMinimizingWindows[entry.windowID] == nil
                && entry.cgBounds.width >= Self.minimumWindowDimension
                && entry.cgBounds.height >= Self.minimumWindowDimension
                && minimizeRestoreGate.isMinimized(entry.windowID) {
                switch minimizeRestoreGate.evaluateOnScreen(
                    windowID: entry.windowID,
                    currentSize: entry.cgBounds.size,
                    reduceMotion: reduceMotionForFallback,
                    now: now
                ) {
                case .suppress(let remainingSeconds, let isFirstDetection):
                    gateSuppressedWindowIDsForPID.insert(entry.windowID)
                    hasSuppressedMinimizeRestore = true
                    minSuppressRemainingSeconds = min(minSuppressRemainingSeconds, remainingSeconds)
                    if isFirstDetection {
                        AppLogger.tracker.info(
                            "检测到最小化窗口开始还原(未就绪AX补兜底)，启动动画门控: windowID=\(entry.windowID, privacy: .public), waitMs=\(Int(remainingSeconds * 1000), privacy: .public), size=\(Int(entry.cgBounds.width), privacy: .public)x\(Int(entry.cgBounds.height), privacy: .public)"
                        )
                    }
                case .allowWithSoftFade, .allowWithoutSoftFade:
                    gateReleasedWindowIDsForPID.insert(entry.windowID)
                    hasSuppressedMinimizeRestore = true
                    minSuppressRemainingSeconds = min(minSuppressRemainingSeconds, 0.016)
                case .notTracked:
                    break
                }
            }

            if !axWindows.isEmpty {
                for entry in pidCGWindows where !matchedWindowIDsForPID.contains(entry.windowID)
                    && !deferredUnreadyWindowIDs.contains(entry.windowID)
                    && !gateSuppressedWindowIDsForPID.contains(entry.windowID)
                    && !gateReleasedWindowIDsForPID.contains(entry.windowID)
                    && pendingMinimizingWindows[entry.windowID] == nil
                    && !minimizeRestoreGate.isMinimized(entry.windowID) {
                    nextInspectedUnmatchedIDs.insert(entry.windowID)
                }

                // 清理该进程已彻底关闭（既不在 AX 活窗、也不在屏、也不在最小化门控里）的过期窗口记忆
                if Self.axGetWindowSymbol != nil {
                    let staleMetaIDs = rememberedProtectedWindowMetaByID.compactMap { wid, meta -> CGWindowID? in
                        guard meta.ownerPID == pid else { return nil }
                        guard !aliveAXWindowIDs.contains(wid),
                              onScreenByWindowID[wid] == nil,
                              pendingMinimizingWindows[wid] == nil,
                              !minimizeRestoreGate.isMinimized(wid) else {
                            return nil
                        }
                        return wid
                    }
                    for staleID in staleMetaIDs {
                        rememberedProtectedWindowMetaByID.removeValue(forKey: staleID)
                        cachedMinimizeButtonOffsetByWindowID.removeValue(forKey: staleID)
                    }
                }
            }
        }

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
        let onScreenIDSet = Set(onScreenByWindowID.keys)
        inspectedUnmatchedOnScreenWindowIDs = nextInspectedUnmatchedIDs.intersection(onScreenIDSet)
        if !verifiedWindowKindByID.isEmpty {
            verifiedWindowKindByID = verifiedWindowKindByID.filter { onScreenIDSet.contains($0.key) }
        }
        if !activeDragExpansionsByWindowID.isEmpty {
            let liveIDs = Set(results.map(\.windowID))
            activeDragExpansionsByWindowID = activeDragExpansionsByWindowID.filter { liveIDs.contains($0.key) }
        }

        publishSnapshots(results)
        maintainMinimizeRestoreKeepAlive(
            hasSuppressed: hasSuppressedMinimizeRestore,
            minRemainingSeconds: minSuppressRemainingSeconds,
            now: now
        )
    }

    private func publishSnapshots(_ next: [TrackedWindowInfo], forceNotify: Bool = false) {
        let changed = (next != trackedWindows)
        guard changed || forceNotify else { return }
        if changed {
            trackedWindows = next
        }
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
        if let existingID = rememberedMainWindowIDByPID[pid] {
            if candidates.contains(where: { $0.windowID == existingID }) {
                return existingID
            }
            if aliveWindowIDs.contains(existingID) {
                return existingID
            }
        }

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
        if let fn = Self.axGetWindowSymbol {
            var wid: CGWindowID = 0
            if fn(axWindow, &wid) == .success, wid != 0 {
                return wid
            }
        }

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
