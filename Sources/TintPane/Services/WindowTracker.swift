import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import Observation
import QuartzCore

/// 零屏幕录制权限窗口追踪引擎
/// 整合进程生命周期监听、辅助功能窗口/标题事件、主副窗稳定记忆、最小化还原动画门控、多屏遮挡与低延迟拖拽前瞻采样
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

    /// 纯平移拖拽直通几何指令（携带坐标、低/中/高速四周扩边像素、缓冲标志及底层直推协调标志）
    public struct FastDragGeometry: Equatable {
        public let frame: CGRect
        public let edgeExpansion: CGFloat
        public let keepBufferAllocated: Bool
        public let skipOriginMoveIfAlreadySynced: Bool
        public let forceSyncAppKitOrigin: Bool

        public init(
            frame: CGRect,
            edgeExpansion: CGFloat = 0,
            keepBufferAllocated: Bool = false,
            skipOriginMoveIfAlreadySynced: Bool = false,
            forceSyncAppKitOrigin: Bool = false
        ) {
            self.frame = frame
            self.edgeExpansion = edgeExpansion
            self.keepBufferAllocated = keepBufferAllocated
            self.skipOriginMoveIfAlreadySynced = skipOriginMoveIfAlreadySynced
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
    /// 当前拖拽预测生效期间各窗口的视觉预测坐标（供协调器全量重算帧复用，避免预测与实测来回跳变）
    @ObservationIgnored
    public private(set) var activePredictedFramesByWindowID: [CGWindowID: CGRect] = [:]
    /// 当前拖拽防漏扩边生效期间各窗口的四周扩边像素量（低速 10 / 中速 15 / 高速 20，供全量重算帧保持同步不闪缩）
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
        isDraggingMouse && dragTranslationPredictor.isActivelyManipulatingWindow
    }

    /// 指定窗口当前是否仍处于拖拽透明缓冲保活期（含标题栏按下预热、抢跑护边与正式拖拽期，供全量同步保留 20pt 透明安全垫免重建外框）
    public func isDragBufferActive(for windowID: CGWindowID) -> Bool {
        isDraggingMouse && dragTranslationPredictor.wantsDragBuffer(for: windowID)
    }

    /// 过滤极小气泡、提示条、右键菜单与迷你悬浮工具的最小窗口边长阈值（pt）
    private nonisolated static let minimumWindowDimension: CGFloat = 80
    /// 最小化点击刚触发时的初始保护窗口（秒），防止尚未真正离屏前被误解除预隐藏
    private static let pendingMinimizeInitialProtectionSeconds: CFTimeInterval = 0.50
    /// 捕获硬件鼠标松开后的宽限时长（秒），防止迟到的合成拖拽事件重新拉起追踪
    private static let hardwareMouseUpGraceSeconds: CFTimeInterval = 0.15
    /// 触控板三指拖移等无物理按压标志的合成左键拖拽保活时长（秒）
    private static let syntheticDragKeepAliveSeconds: CFTimeInterval = 0.12
    /// 拖拽前瞻中最近一次鼠标事件样本的最大有效年龄（秒）
    private static let freshMouseSampleMaxAgeSeconds: CFTimeInterval = 0.15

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
        let appName: String
        let isMainWindow: Bool
        let isStandardWindow: Bool
        let triggerMode: RuleTriggerMode
        let matchedRuleID: UUID
        let matchedRuleName: String
        let lastKnownNormalSize: CGSize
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

    // MARK: - 硬件光标抓点基线 + 35ms 滑动窗口按刷新率自适应输出前瞻拖拽预测器

    private struct DragTranslationPredictor {
        struct AxisVelocityTracker {
            struct Sample {
                let time: CFTimeInterval
                let position: CGFloat
            }

            static let windowSeconds: CFTimeInterval = 0.035
            static let minSpanSeconds: CFTimeInterval = 0.012
            static let significantMoveThreshold: CGFloat = 0.5
            static let stopDecayStartSeconds: CFTimeInterval = 0.020
            static let stopZeroSeconds: CFTimeInterval = 0.026
            static let minEffectiveVelocity: CGFloat = 35.0
            static let fullEffectiveVelocity: CGFloat = 85.0
            static let defaultOutputLeadSeconds: CFTimeInterval = 0.006
            static let maxOutputLead: CGFloat = 12.0
            static let leadRiseTimeConstant: CFTimeInterval = 0.014
            static let leadFallTimeConstant: CFTimeInterval = 0.0065
            static let clearDecelRecentRatio: CGFloat = 0.60
            static let sharpDecelPacketRatio: CGFloat = 0.38

            private var samples: [Sample] = []
            private var lastSignificantPosition: CGFloat
            private var lastSignificantMoveTime: CFTimeInterval
            private(set) var direction: Int = 0
            private var lastReversalTime: CFTimeInterval = -.infinity
            private var smoothedLead: CGFloat = 0

            /// 读取当前轴向瞬时拖拽速率（pt/s，供低/中/高速防漏扩边档位判定）
            func instantaneousSpeed(now: CFTimeInterval) -> CGFloat {
                let idleTime = now - lastSignificantMoveTime
                guard idleTime < Self.stopZeroSeconds,
                      direction != 0,
                      let first = samples.first,
                      let last = samples.last else {
                    return 0
                }
                let span = last.time - first.time
                guard span >= 0.006 else { return 0 }
                return abs(last.position - first.position) / CGFloat(span)
            }

            init(initialPosition: CGFloat, now: CFTimeInterval) {
                self.samples = [Sample(time: now, position: initialPosition)]
                self.lastSignificantPosition = initialPosition
                self.lastSignificantMoveTime = now
                self.direction = 0
                self.lastReversalTime = -.infinity
                self.smoothedLead = 0
            }

            mutating func reset(
                to position: CGFloat,
                now: CFTimeInterval,
                preserveIdleTimestamp: Bool = false
            ) {
                samples = [Sample(time: now, position: position)]
                lastSignificantPosition = position
                if !preserveIdleTimestamp {
                    lastSignificantMoveTime = now
                }
                direction = 0
                lastReversalTime = -.infinity
                smoothedLead = 0
            }

            func isInRecentReversalWindow(now: CFTimeInterval, windowSeconds: CFTimeInterval = 0.045) -> Bool {
                lastReversalTime.isFinite && (now - lastReversalTime) <= windowSeconds
            }

            mutating func recordSample(position: CGFloat, now: CFTimeInterval) {
                let deltaFromSignificant = position - lastSignificantPosition
                var didReverseDirection = false

                if abs(deltaFromSignificant) >= Self.significantMoveThreshold {
                    let newDirection = deltaFromSignificant > 0 ? 1 : -1
                    if direction != 0 && direction != newDirection {
                        didReverseDirection = true
                        lastReversalTime = now
                        smoothedLead = 0
                    }
                    direction = newDirection
                    lastSignificantPosition = position
                    lastSignificantMoveTime = now
                }

                if didReverseDirection {
                    if let pivot = samples.last, pivot.time < now, (now - pivot.time) <= 0.020 {
                        samples = [pivot, Sample(time: now, position: position)]
                    } else {
                        samples = [Sample(time: now, position: position)]
                    }
                    return
                }

                if let last = samples.last {
                    if abs(position - last.position) >= 0.01 {
                        if now > last.time {
                            samples.append(Sample(time: now, position: position))
                        } else {
                            samples[samples.count - 1] = Sample(time: now, position: position)
                        }
                    }
                } else {
                    samples.append(Sample(time: now, position: position))
                }
                pruneSamples(now: now)
            }

            mutating func computeOutputLead(
                now: CFTimeInterval,
                dt: CFTimeInterval,
                realStallScale: CGFloat,
                outputLeadSeconds: CFTimeInterval = Self.defaultOutputLeadSeconds
            ) -> CGFloat {
                let idleTime = now - lastSignificantMoveTime
                if idleTime >= Self.stopZeroSeconds || direction == 0 || realStallScale <= 0 {
                    smoothedLead = 0
                    if idleTime >= Self.stopZeroSeconds {
                        direction = 0
                    }
                    return 0
                }

                let stopDecay: CGFloat
                if idleTime <= Self.stopDecayStartSeconds {
                    stopDecay = 1.0
                } else {
                    let progress = (idleTime - Self.stopDecayStartSeconds)
                        / (Self.stopZeroSeconds - Self.stopDecayStartSeconds)
                    stopDecay = CGFloat(max(0, 1.0 - progress))
                }

                if stopDecay < 1.0 {
                    if smoothedLead == 0 {
                        return 0
                    }
                    smoothedLead *= stopDecay * realStallScale
                    if abs(smoothedLead) < 0.25 {
                        smoothedLead = 0
                    }
                    return smoothedLead
                }

                pruneSamples(now: now)
                guard let first = samples.first, let last = samples.last else {
                    smoothedLead = 0
                    return 0
                }

                let span = last.time - first.time
                guard span >= Self.minSpanSeconds else {
                    if realStallScale < 1.0 && smoothedLead != 0 {
                        let alpha = CGFloat(1.0 - exp(-dt / Self.leadFallTimeConstant))
                        smoothedLead += (0 - smoothedLead) * alpha
                        if abs(smoothedLead) < 0.25 { smoothedLead = 0 }
                    }
                    return smoothedLead
                }

                let dirSign = CGFloat(direction)
                let vFull = (last.position - first.position) / CGFloat(span)
                guard vFull * dirSign > 0 else {
                    smoothedLead = 0
                    return 0
                }

                var effectiveVelocity = vFull
                var clearlyDecelerating = false

                // 近端滑动子窗增速/减速判定：急刹时立即收窄前瞻，防止停手前过冲
                if samples.count >= 3 {
                    var recentAnchorIndex: Int?
                    for idx in stride(from: samples.count - 2, through: 0, by: -1) {
                        if last.time - samples[idx].time >= Self.minSpanSeconds {
                            recentAnchorIndex = idx
                            break
                        }
                    }
                    if let anchorIdx = recentAnchorIndex {
                        let recentSpan = last.time - samples[anchorIdx].time
                        let vRecent = (last.position - samples[anchorIdx].position) / CGFloat(recentSpan)
                        if vRecent * dirSign <= 0 {
                            smoothedLead = 0
                            return 0
                        }
                        if abs(vRecent) < abs(vFull) * Self.clearDecelRecentRatio {
                            clearlyDecelerating = true
                            effectiveVelocity = vRecent
                        } else if abs(vRecent) < abs(vFull) {
                            effectiveVelocity = vRecent
                        } else if abs(vRecent) > abs(vFull) * 1.2 {
                            effectiveVelocity = vFull * 1.2
                        }
                    }
                }

                // 末包骤降速检测：当最后一个硬件采样包速率跌破 38% 时按 1.52 倍封顶防过冲
                if samples.count >= 2 {
                    let prev = samples[samples.count - 2]
                    let lastHopSpan = last.time - prev.time
                    if lastHopSpan >= 0.007 {
                        let vLastPacket = (last.position - prev.position) / CGFloat(lastHopSpan)
                        if vLastPacket * dirSign <= 0 {
                            smoothedLead = 0
                            return 0
                        }
                        if abs(vLastPacket) < abs(effectiveVelocity) * Self.sharpDecelPacketRatio {
                            let cappedMag = min(abs(effectiveVelocity), abs(vLastPacket) * 1.52)
                            effectiveVelocity = dirSign * cappedMag
                            clearlyDecelerating = true
                        }
                    }
                }

                let speed = abs(effectiveVelocity)
                let rawLead: CGFloat
                if speed <= Self.minEffectiveVelocity {
                    rawLead = 0
                } else {
                    let deadzoneScale: CGFloat
                    if speed >= Self.fullEffectiveVelocity {
                        deadzoneScale = 1.0
                    } else {
                        deadzoneScale = (speed - Self.minEffectiveVelocity)
                            / (Self.fullEffectiveVelocity - Self.minEffectiveVelocity)
                    }
                    let unclamped = effectiveVelocity * outputLeadSeconds * deadzoneScale * realStallScale
                    rawLead = max(-Self.maxOutputLead, min(Self.maxOutputLead, unclamped))
                }

                // 加速温和建立（14ms），减速与急刹敏捷回落（6.5ms）
                let tc: CFTimeInterval = (clearlyDecelerating || abs(rawLead) < abs(smoothedLead) || realStallScale < 1.0)
                    ? Self.leadFallTimeConstant
                    : Self.leadRiseTimeConstant
                let alpha = CGFloat(1.0 - exp(-dt / tc))
                smoothedLead += (rawLead - smoothedLead) * alpha
                if abs(smoothedLead) < 0.25 {
                    smoothedLead = 0
                }
                return smoothedLead
            }

            private mutating func pruneSamples(now: CFTimeInterval) {
                while samples.count > 2, (now - samples[1].time) > Self.windowSeconds {
                    samples.removeFirst()
                }
                let maxAnchorAge = Self.windowSeconds + Self.minSpanSeconds
                while samples.count > 1, (now - samples[0].time) > maxAnchorAge {
                    samples.removeFirst()
                }
                if samples.count > 24 {
                    samples.removeFirst(samples.count - 24)
                }
            }
        }

        /// 拖拽防漏四周速度档位：慢挪微调 0px / 低速 10px / 中速 15px / 高速 20px，停手归零缩回正常尺寸
        enum DragSpeedTier: Int, Equatable {
            case stationary = 0
            case low = 1
            case medium = 2
            case high = 3

            var edgeExpansion: CGFloat {
                switch self {
                case .stationary: return 0
                case .low: return 10.0
                case .medium: return 15.0
                case .high: return 20.0
                }
            }
        }

        struct AnchorState {
            let windowID: CGWindowID
            var initialAnchorOffset: CGPoint
            var anchorOffset: CGPoint
            var initialRealOrigin: CGPoint
            var initialMouseLocation: CGPoint
            var lastRealOrigin: CGPoint
            var lastMouseLocation: CGPoint
            var isConfirmedTranslating: Bool
            /// 左键按下是否命中顶部标题栏拖动安全带（0ms 预撑 10px 护边并在松手前持续保活）
            var isTitleBarPreArmed: Bool
            /// 标题栏预撑态下鼠标首次明显移动的时刻（移动超过 120ms 窗口仍无位移自动熔断回弹）
            var preMoveStartedAt: CFTimeInterval = 0
            /// 预撑护边是否已因超时静止或无位移熔断撤销（本次按压期间不再重复预撑）
            var preExpansionAborted: Bool = false
            var lastRealMoveTimeX: CFTimeInterval
            var lastRealMoveTimeY: CFTimeInterval
            /// 单轴鼠标真实位移时间戳（与撞墙重置解耦，确保顶着菜单栏或屏边停手时仍按真实静止时长缩回）
            var lastMouseMoveTimeX: CFTimeInterval
            var lastMouseMoveTimeY: CFTimeInterval
            /// 单轴鼠标与实窗产生偏离的起始时刻（0 表示未偏离），用于精准识别撞墙且避免直角拐弯首帧误判
            var divergenceStartTimeX: CFTimeInterval = 0
            var divergenceStartTimeY: CFTimeInterval = 0
            var isWallReanchoringX: Bool
            var isWallReanchoringY: Bool
            var wallReanchorResidualX: CGFloat = 0
            var wallReanchorResidualY: CGFloat = 0
            var isWallClampedX: Bool
            var isWallClampedY: Bool
            var velocityTrackerX: AxisVelocityTracker
            var velocityTrackerY: AxisVelocityTracker
            var lastSampleTime: CFTimeInterval
            var lastPredictedOffset: CGVector
            var currentSpeedTier: DragSpeedTier = .stationary
            var pendingDemoteStartedAt: CFTimeInterval = 0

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
                titleBarPreArmed: Bool,
                now: CFTimeInterval
            ) -> AnchorState {
                let offset = CGPoint(
                    x: windowOrigin.x - mouseLocation.x,
                    y: windowOrigin.y - mouseLocation.y
                )
                return AnchorState(
                    windowID: windowID,
                    initialAnchorOffset: offset,
                    anchorOffset: offset,
                    initialRealOrigin: windowOrigin,
                    initialMouseLocation: mouseLocation,
                    lastRealOrigin: windowOrigin,
                    lastMouseLocation: mouseLocation,
                    isConfirmedTranslating: confirmedTranslating,
                    isTitleBarPreArmed: titleBarPreArmed,
                    preMoveStartedAt: 0,
                    preExpansionAborted: false,
                    lastRealMoveTimeX: now,
                    lastRealMoveTimeY: now,
                    lastMouseMoveTimeX: now,
                    lastMouseMoveTimeY: now,
                    divergenceStartTimeX: 0,
                    divergenceStartTimeY: 0,
                    isWallReanchoringX: false,
                    isWallReanchoringY: false,
                    isWallClampedX: false,
                    isWallClampedY: false,
                    velocityTrackerX: AxisVelocityTracker(initialPosition: mouseLocation.x, now: now),
                    velocityTrackerY: AxisVelocityTracker(initialPosition: mouseLocation.y, now: now),
                    lastSampleTime: now,
                    lastPredictedOffset: .zero,
                    currentSpeedTier: titleBarPreArmed ? .low : .stationary,
                    pendingDemoteStartedAt: 0
                )
            }
        }

        /// 单轴总预测偏移上限（pt）：覆盖高速猛甩与急停反向时系统窗口表 20~35ms 合法滞后，防止黑罩掉队落后
        static let maxOffset: CGFloat = 160.0
        /// 顶住屏幕顶部菜单栏时的快速撞墙重锚时长（秒），防止遮罩穿入菜单栏
        static let menuBarWallReanchorSeconds: CFTimeInterval = 0.040
        /// 屏幕自由区域防误判撞墙重锚时长（秒），远大于急停折返时的窗口表滞后周期，杜绝误污染抓点锚定
        static let freeSpaceWallReanchorSeconds: CFTimeInterval = 0.115
        /// 实窗短暂无新坐标时的额外前瞻预衰减起点与归零点（秒）
        static let realStallPreDecayStartSeconds: CFTimeInterval = 0.024
        static let realStallPreDecayZeroSeconds: CFTimeInterval = 0.036
        /// 触发撞墙平滑重锚的最小分歧阈值（pt）
        static let wallDivergenceThreshold: CGFloat = 2.0
        /// 撞墙重锚残差指数衰减时间常数（15ms，平滑贴回不生硬跳变）
        static let wallReanchorTimeConstant: CFTimeInterval = 0.015
        /// 已命中按压目标时的平移确认实窗位移门槛（pt，早 1 帧确认）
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
        /// 单帧瞬时步长兜底测速门槛（pt），确保停手或起拖首帧即可即时拉起对应档位护边
        static let instantStepSpeedFallbackThreshold: CGFloat = 0.8
        /// 急停 180° 折返后仅抑制额外前瞻的保护窗口（秒），保留完整鼠标抓点基线不掉队
        static let reversalLeadSuppressSeconds: CFTimeInterval = 0.045
        /// 急停 180° 折返后豁免误判撞墙的保护窗口（秒）
        static let reversalWallExemptSeconds: CFTimeInterval = 0.075
        /// 四周三档防漏扩边合速度门槛与滞回回落线（pt/s）；低于 60pt/s 极慢微调对位保持 0px 贴合不挡边
        static let lowTierEnterSpeed: CGFloat = 60.0
        static let lowTierExitSpeed: CGFloat = 35.0
        static let mediumTierEnterSpeed: CGFloat = 650.0
        static let mediumTierExitSpeed: CGFloat = 500.0
        static let highTierEnterSpeed: CGFloat = 1500.0
        static let highTierExitSpeed: CGFloat = 1200.0
        /// 降档稳态保持时长（秒），避免速度在档位线附近小幅波动引起频繁跳档
        static let tierDemoteHoldSeconds: CFTimeInterval = 0.085
        /// 按住左键拖拽中途鼠标与实窗均静止超过该时长（秒）后自动缩回正常窗口尺寸
        static let dragStopShrinkHoldSeconds: CFTimeInterval = 0.065

        private var state: AnchorState?
        private var isLockedAsResize = false

        var hasAnyState: Bool { state != nil || isLockedAsResize }
        /// 是否已确认正在平移、标题栏预撑起拖移动或缩放受保护窗口（普通划选文字/单击焦点时为 false）
        var isActivelyManipulatingWindow: Bool {
            isLockedAsResize || (state?.isConfirmedTranslating == true) || (state?.isPreMoving == true)
        }
        var hasActivePrediction: Bool { (state?.lastPredictedOffset ?? .zero) != .zero }
        var hasActiveExpansion: Bool { (state?.currentSpeedTier ?? .stationary) != .stationary }
        /// 当前是否已为任意窗口分配或预热了透明安全垫缓冲
        var hasBufferAllocation: Bool {
            guard !isLockedAsResize, let state else { return false }
            return state.isConfirmedTranslating || state.isPreArmedActive
        }

        func wantsDragBuffer(for windowID: CGWindowID) -> Bool {
            guard !isLockedAsResize, let state, state.windowID == windowID else { return false }
            return state.isConfirmedTranslating || state.isPreArmedActive
        }

        func currentEdgeExpansion(for windowID: CGWindowID) -> CGFloat {
            guard !isLockedAsResize,
                  let state,
                  state.windowID == windowID,
                  (state.isConfirmedTranslating || state.isPreArmedActive) else {
                return 0
            }
            return state.currentSpeedTier.edgeExpansion
        }

        func hadPreviousPrediction(for windowID: CGWindowID) -> Bool {
            guard let state, state.windowID == windowID else { return false }
            return state.lastPredictedOffset != .zero
        }

        func matchesTarget(_ windowID: CGWindowID) -> Bool {
            state?.windowID == windowID
        }

        /// 判断是否应在收到标题栏预撑期拖拽首事件时不等 VSync 立即同步推一帧跟手预移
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
            mouseLocation: CGPoint,
            now: CFTimeInterval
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
                titleBarPreArmed: inTitleBar,
                now: now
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
            allowNearWindowFallback: Bool,
            now: CFTimeInterval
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
                titleBarPreArmed: false,
                now: now
            )
            return true
        }

        mutating func predictFrame(
            windowID: CGWindowID,
            realAppKitFrame: CGRect,
            currentMouse: CGPoint,
            outputLeadSeconds: CFTimeInterval,
            nearTopMenuBar: Bool,
            useSkyLightDirectTracking: Bool,
            now: CFTimeInterval
        ) -> CGRect {
            guard !isLockedAsResize else { return realAppKitFrame }

            guard var state, state.windowID == windowID else {
                self.state = AnchorState.make(
                    windowID: windowID,
                    windowOrigin: realAppKitFrame.origin,
                    mouseLocation: currentMouse,
                    confirmedTranslating: false,
                    titleBarPreArmed: false,
                    now: now
                )
                return realAppKitFrame
            }

            let dt = max(0.001, min(0.080, now - state.lastSampleTime))
            let realDX = realAppKitFrame.origin.x - state.lastRealOrigin.x
            let realDY = realAppKitFrame.origin.y - state.lastRealOrigin.y
            let mouseDX = currentMouse.x - state.lastMouseLocation.x
            let mouseDY = currentMouse.y - state.lastMouseLocation.y
            if abs(mouseDX) >= 0.5 {
                state.lastMouseMoveTimeX = now
            }
            if abs(mouseDY) >= 0.5 {
                state.lastMouseMoveTimeY = now
            }

            if !state.isConfirmedTranslating {
                let totalRealDX = realAppKitFrame.origin.x - state.initialRealOrigin.x
                let totalRealDY = realAppKitFrame.origin.y - state.initialRealOrigin.y
                let totalMouseDX = currentMouse.x - state.initialMouseLocation.x
                let totalMouseDY = currentMouse.y - state.initialMouseLocation.y
                let totalMouseDistance = hypot(totalMouseDX, totalMouseDY)

                // 仅在非标题栏预撑态且极微抖动（< 0.5pt）时微调抓点基准，绝不在标题栏按压后偷移起点吃掉起步位移
                if !state.isPreArmedActive
                    && totalMouseDistance < 0.5
                    && abs(totalRealDX) < 0.5
                    && abs(totalRealDY) < 0.5 {
                    let calibratedOffset = CGPoint(
                        x: realAppKitFrame.origin.x - currentMouse.x,
                        y: realAppKitFrame.origin.y - currentMouse.y
                    )
                    state.initialAnchorOffset = calibratedOffset
                    state.anchorOffset = calibratedOffset
                    state.initialRealOrigin = realAppKitFrame.origin
                    state.initialMouseLocation = currentMouse
                    state.lastRealOrigin = realAppKitFrame.origin
                    state.lastMouseLocation = currentMouse
                    state.lastRealMoveTimeX = now
                    state.lastRealMoveTimeY = now
                    state.lastMouseMoveTimeX = now
                    state.lastMouseMoveTimeY = now
                    state.velocityTrackerX.reset(to: currentMouse.x, now: now)
                    state.velocityTrackerY.reset(to: currentMouse.y, now: now)
                    state.lastSampleTime = now
                    state.lastPredictedOffset = .zero
                    self.state = state
                    return realAppKitFrame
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
                    if abs(totalRealDX) >= 0.5 {
                        state.lastRealMoveTimeX = now
                    } else if abs(totalMouseDX) >= 4.0 && !state.isTitleBarPreArmed {
                        state.anchorOffset.x = realAppKitFrame.origin.x - currentMouse.x
                        state.velocityTrackerX.reset(to: currentMouse.x, now: now, preserveIdleTimestamp: true)
                    }
                    if abs(totalRealDY) >= 0.5 {
                        state.lastRealMoveTimeY = now
                    } else if abs(totalMouseDY) >= 4.0 && !state.isTitleBarPreArmed {
                        state.anchorOffset.y = realAppKitFrame.origin.y - currentMouse.y
                        state.velocityTrackerY.reset(to: currentMouse.y, now: now, preserveIdleTimestamp: true)
                    }
                } else {
                    state.velocityTrackerX.recordSample(position: currentMouse.x, now: now)
                    state.velocityTrackerY.recordSample(position: currentMouse.y, now: now)

                    // 标题栏按压 0ms 预撑护边与起手零等待跟手：
                    // 1. 按住静止不动时始终保持 10px 护边不自动缩回，直到松开左键才缩回，杜绝停顿后再拖露白；
                    // 2. 手指刚动过 1pt 即随速升档护边（公开降级通道同步跟手预移）；
                    // 3. 若移动超过 120ms 窗口依然纹丝不动（误拖顶栏不可拖窗控件），才熔断收回避免挡视野
                    var preOffsetX: CGFloat = 0
                    var preOffsetY: CGFloat = 0
                    if state.isPreArmedActive {
                        if state.preMoveStartedAt <= 0 && totalMouseDistance >= Self.preMoveStartThreshold {
                            state.preMoveStartedAt = now
                        }

                        if state.isPreMoving {
                            if (now - state.preMoveStartedAt) > Self.preMoveNoWindowMotionTimeoutSeconds {
                                state.preExpansionAborted = true
                                state.preMoveStartedAt = 0
                                state.currentSpeedTier = .stationary
                                state.pendingDemoteStartedAt = 0
                            } else {
                                let rawSpeedX = state.velocityTrackerX.instantaneousSpeed(now: now)
                                let rawSpeedY = state.velocityTrackerY.instantaneousSpeed(now: now)
                                let instSpeedX = (rawSpeedX > 0 || abs(mouseDX) < Self.instantStepSpeedFallbackThreshold)
                                    ? rawSpeedX
                                    : abs(mouseDX) / CGFloat(dt)
                                let instSpeedY = (rawSpeedY > 0 || abs(mouseDY) < Self.instantStepSpeedFallbackThreshold)
                                    ? rawSpeedY
                                    : abs(mouseDY) / CGFloat(dt)
                                let preSpeed = hypot(instSpeedX, instSpeedY)
                                if preSpeed >= Self.highTierEnterSpeed {
                                    state.currentSpeedTier = .high
                                } else if preSpeed >= Self.mediumTierEnterSpeed && state.currentSpeedTier.rawValue < DragSpeedTier.medium.rawValue {
                                    state.currentSpeedTier = .medium
                                } else if state.currentSpeedTier == .stationary {
                                    state.currentSpeedTier = .low
                                }

                                if !useSkyLightDirectTracking {
                                    let rawPreDX = currentMouse.x + state.anchorOffset.x - realAppKitFrame.origin.x
                                    var rawPreDY = currentMouse.y + state.anchorOffset.y - realAppKitFrame.origin.y
                                    // 顶住菜单栏时禁止预移穿透菜单栏
                                    if nearTopMenuBar && rawPreDY > 0 {
                                        rawPreDY = 0
                                    }
                                    preOffsetX = max(-Self.maxOffset, min(Self.maxOffset, rawPreDX))
                                    preOffsetY = max(-Self.maxOffset, min(Self.maxOffset, rawPreDY))
                                }
                            }
                        }
                    }

                    state.lastRealOrigin = realAppKitFrame.origin
                    state.lastMouseLocation = currentMouse
                    state.lastSampleTime = now
                    state.lastPredictedOffset = CGVector(dx: preOffsetX, dy: preOffsetY)
                    self.state = state

                    guard preOffsetX != 0 || preOffsetY != 0 else { return realAppKitFrame }
                    return CGRect(
                        x: realAppKitFrame.origin.x + preOffsetX,
                        y: realAppKitFrame.origin.y + preOffsetY,
                        width: realAppKitFrame.width,
                        height: realAppKitFrame.height
                    )
                }
            }

            // 1. 先同步本帧鼠标速度采样并按真实位移预判解墙状态，确保本帧护边档位即时准确
            state.velocityTrackerX.recordSample(position: currentMouse.x, now: now)
            state.velocityTrackerY.recordSample(position: currentMouse.y, now: now)

            let previewWallLockedX = (state.isWallClampedX || state.isWallReanchoringX) && abs(realDX) < 0.5
            let previewWallLockedY = (state.isWallClampedY || state.isWallReanchoringY) && abs(realDY) < 0.5
            let rawSpeedX = previewWallLockedX ? 0 : state.velocityTrackerX.instantaneousSpeed(now: now)
            let rawSpeedY = previewWallLockedY ? 0 : state.velocityTrackerY.instantaneousSpeed(now: now)
            let effectiveSpeedX = (previewWallLockedX || rawSpeedX > 0 || abs(mouseDX) < Self.instantStepSpeedFallbackThreshold)
                ? rawSpeedX
                : abs(mouseDX) / CGFloat(dt)
            let effectiveSpeedY = (previewWallLockedY || rawSpeedY > 0 || abs(mouseDY) < Self.instantStepSpeedFallbackThreshold)
                ? rawSpeedY
                : abs(mouseDY) / CGFloat(dt)
            let combinedSpeed = hypot(effectiveSpeedX, effectiveSpeedY)

            // 仅统计未撞墙活跃轴的真实鼠标/窗口移动时间，确保顶着菜单栏停手时 65ms 必定缩回正常尺寸
            let lastActivityAt: CFTimeInterval = {
                var latest = max(
                    abs(realDX) >= 0.25 ? now : state.lastRealMoveTimeX,
                    abs(realDY) >= 0.25 ? now : state.lastRealMoveTimeY
                )
                if !previewWallLockedX {
                    latest = max(latest, state.lastMouseMoveTimeX)
                }
                if !previewWallLockedY {
                    latest = max(latest, state.lastMouseMoveTimeY)
                }
                return latest
            }()

            Self.updateCombinedSpeedTier(
                speed: combinedSpeed,
                lastActivityAt: lastActivityAt,
                allAxesWallLocked: previewWallLockedX && previewWallLockedY,
                currentTier: &state.currentSpeedTier,
                pendingDemoteStartedAt: &state.pendingDemoteStartedAt,
                now: now
            )

            // 2. 按住左键停手期间保底保持 10px 护边不缩回（松手才缩回原尺寸），同时在停手 65ms 时重校准抓点基准防公开通道残留偏置
            let isPausedWhileHolding = (previewWallLockedX && previewWallLockedY)
                || (max(0, now - lastActivityAt) >= Self.dragStopShrinkHoldSeconds && combinedSpeed < Self.lowTierExitSpeed)
            if isPausedWhileHolding {
                let calibratedOffset = CGPoint(
                    x: realAppKitFrame.origin.x - currentMouse.x,
                    y: realAppKitFrame.origin.y - currentMouse.y
                )
                state.anchorOffset = calibratedOffset
                state.initialAnchorOffset = calibratedOffset
                state.divergenceStartTimeX = 0
                state.divergenceStartTimeY = 0
                state.wallReanchorResidualX = 0
                state.wallReanchorResidualY = 0
                if abs(realDX) >= 0.25 {
                    state.lastRealMoveTimeX = now
                    state.isWallClampedX = false
                    state.isWallReanchoringX = false
                }
                if abs(realDY) >= 0.25 {
                    state.lastRealMoveTimeY = now
                    state.isWallClampedY = false
                    state.isWallReanchoringY = false
                }
                state.lastRealOrigin = realAppKitFrame.origin
                state.lastMouseLocation = currentMouse
                state.lastSampleTime = now
                state.lastPredictedOffset = .zero
                self.state = state
                return realAppKitFrame
            }

            // 2.5 SkyLight 底层实时直推生效时，位置由 806 推送 + 单窗直查亚毫秒驱动，绝不叠加猜测性大偏移预测，
            //     彻底杜绝急停反向飞车或撞墙漂移，并保留三档四周护边（10/15/20px）吞掉最后 0~1 帧异步差
            if useSkyLightDirectTracking {
                if abs(realDX) >= 0.25 {
                    state.lastRealMoveTimeX = now
                }
                if abs(realDY) >= 0.25 {
                    state.lastRealMoveTimeY = now
                }
                state.lastRealOrigin = realAppKitFrame.origin
                state.lastMouseLocation = currentMouse
                state.lastSampleTime = now
                state.lastPredictedOffset = .zero
                self.state = state
                return realAppKitFrame
            }

            // 3. 降级至公开通道时：以精确硬件鼠标抓点基线为主干 + 极轻合成微补偿计算单轴预测偏移，
            //    急停反向时完整保留新方向鼠标抓点基线绝不截断掉队，仅在顶住菜单栏时启用 40ms 快速撞墙贴回
            let reanchorDecay = CGFloat(exp(-dt / Self.wallReanchorTimeConstant))
            let predictX = Self.stepAxis(
                realOrigin: realAppKitFrame.origin.x,
                realDelta: realDX,
                currentMouse: currentMouse.x,
                initialAnchorOffset: state.initialAnchorOffset.x,
                anchorOffset: &state.anchorOffset.x,
                lastRealMoveTime: &state.lastRealMoveTimeX,
                divergenceStartTime: &state.divergenceStartTimeX,
                isWallReanchoring: &state.isWallReanchoringX,
                wallReanchorResidual: &state.wallReanchorResidualX,
                isWallClamped: &state.isWallClampedX,
                velocityTracker: &state.velocityTrackerX,
                reanchorDecay: reanchorDecay,
                outputLeadSeconds: outputLeadSeconds,
                wallReanchorSeconds: Self.freeSpaceWallReanchorSeconds,
                dt: dt,
                now: now
            )
            let yWallThreshold = (nearTopMenuBar && (currentMouse.y + state.anchorOffset.y - realAppKitFrame.origin.y) > 0)
                ? Self.menuBarWallReanchorSeconds
                : Self.freeSpaceWallReanchorSeconds
            let predictY = Self.stepAxis(
                realOrigin: realAppKitFrame.origin.y,
                realDelta: realDY,
                currentMouse: currentMouse.y,
                initialAnchorOffset: state.initialAnchorOffset.y,
                anchorOffset: &state.anchorOffset.y,
                lastRealMoveTime: &state.lastRealMoveTimeY,
                divergenceStartTime: &state.divergenceStartTimeY,
                isWallReanchoring: &state.isWallReanchoringY,
                wallReanchorResidual: &state.wallReanchorResidualY,
                isWallClamped: &state.isWallClampedY,
                velocityTracker: &state.velocityTrackerY,
                reanchorDecay: reanchorDecay,
                outputLeadSeconds: outputLeadSeconds,
                wallReanchorSeconds: yWallThreshold,
                dt: dt,
                now: now
            )

            if (state.isWallClampedX || state.isWallReanchoringX)
                && (state.isWallClampedY || state.isWallReanchoringY) {
                state.currentSpeedTier = .low
                state.pendingDemoteStartedAt = 0
            }

            state.lastRealOrigin = realAppKitFrame.origin
            state.lastMouseLocation = currentMouse
            state.lastSampleTime = now
            state.lastPredictedOffset = CGVector(dx: predictX, dy: predictY)
            self.state = state

            guard predictX != 0 || predictY != 0 else { return realAppKitFrame }
            return CGRect(
                x: realAppKitFrame.origin.x + predictX,
                y: realAppKitFrame.origin.y + predictY,
                width: realAppKitFrame.width,
                height: realAppKitFrame.height
            )
        }

        /// 按二维合速度更新拖拽期间四周扩边档位：按住未松手全程保底 10px（低速 10 / 中速 15 / 高速 20），仅松手后缩回原尺寸
        private static func updateCombinedSpeedTier(
            speed: CGFloat,
            lastActivityAt: CFTimeInterval,
            allAxesWallLocked: Bool,
            currentTier: inout DragSpeedTier,
            pendingDemoteStartedAt: inout CFTimeInterval,
            now: CFTimeInterval
        ) {
            if allAxesWallLocked {
                currentTier = .low
                pendingDemoteStartedAt = 0
                return
            }

            let idleDuration = max(0, now - lastActivityAt)
            if idleDuration >= Self.dragStopShrinkHoldSeconds && speed < Self.lowTierExitSpeed {
                currentTier = .low
                pendingDemoteStartedAt = 0
                return
            }

            // 升档即时生效，确保起甩或加速瞬间立即撑开对应护边；已进入拖拽态至少保底 .low (10px)
            if speed >= Self.highTierEnterSpeed {
                currentTier = .high
                pendingDemoteStartedAt = 0
                return
            }
            if speed >= Self.mediumTierEnterSpeed && currentTier.rawValue < DragSpeedTier.medium.rawValue {
                currentTier = .medium
                pendingDemoteStartedAt = 0
                return
            }
            if currentTier == .stationary {
                currentTier = .low
                pendingDemoteStartedAt = 0
                return
            }

            // 降档采用滞回线 + 稳态确认窗，且按住期间最低只回落至 .low (10px)，绝不中途归零缩回
            switch currentTier {
            case .high:
                if speed < Self.highTierExitSpeed {
                    if pendingDemoteStartedAt <= 0 {
                        pendingDemoteStartedAt = now
                    } else if (now - pendingDemoteStartedAt) >= Self.tierDemoteHoldSeconds {
                        currentTier = (speed >= Self.mediumTierExitSpeed) ? .medium : .low
                        pendingDemoteStartedAt = 0
                    }
                } else {
                    pendingDemoteStartedAt = 0
                }
            case .medium:
                if speed < Self.mediumTierExitSpeed {
                    if pendingDemoteStartedAt <= 0 {
                        pendingDemoteStartedAt = now
                    } else if (now - pendingDemoteStartedAt) >= Self.tierDemoteHoldSeconds {
                        currentTier = .low
                        pendingDemoteStartedAt = 0
                    }
                } else {
                    pendingDemoteStartedAt = 0
                }
            case .low, .stationary:
                pendingDemoteStartedAt = 0
            }
        }

        private static func stepAxis(
            realOrigin: CGFloat,
            realDelta: CGFloat,
            currentMouse: CGFloat,
            initialAnchorOffset: CGFloat,
            anchorOffset: inout CGFloat,
            lastRealMoveTime: inout CFTimeInterval,
            divergenceStartTime: inout CFTimeInterval,
            isWallReanchoring: inout Bool,
            wallReanchorResidual: inout CGFloat,
            isWallClamped: inout Bool,
            velocityTracker: inout AxisVelocityTracker,
            reanchorDecay: CGFloat,
            outputLeadSeconds: CFTimeInterval,
            wallReanchorSeconds: CFTimeInterval,
            dt: CFTimeInterval,
            now: CFTimeInterval
        ) -> CGFloat {
            let realOffset = realOrigin - currentMouse

            if abs(realDelta) >= 0.5 {
                lastRealMoveTime = now
                divergenceStartTime = 0
                if isWallClamped || isWallReanchoring {
                    isWallClamped = false
                    isWallReanchoring = false
                    wallReanchorResidual = 0
                    let candidateDelta = currentMouse + initialAnchorOffset - realOrigin
                    if candidateDelta * realDelta > 0 && abs(candidateDelta) <= Self.maxOffset {
                        anchorOffset = initialAnchorOffset
                    } else {
                        anchorOffset = realOffset
                    }
                    velocityTracker.reset(to: currentMouse, now: now)
                }
            } else if abs(realDelta) >= 0.25 && !isWallClamped {
                lastRealMoveTime = now
                divergenceStartTime = 0
            }

            if isWallClamped {
                anchorOffset = realOffset
                wallReanchorResidual = 0
                divergenceStartTime = 0
                velocityTracker.reset(to: currentMouse, now: now, preserveIdleTimestamp: true)
                return 0
            }

            var baselineDelta = currentMouse + anchorOffset - realOrigin
            let inLeadSuppressWindow = velocityTracker.isInRecentReversalWindow(
                now: now,
                windowSeconds: Self.reversalLeadSuppressSeconds
            )
            let inWallExemptWindow = velocityTracker.isInRecentReversalWindow(
                now: now,
                windowSeconds: Self.reversalWallExemptSeconds
            )

            // 180° 急转弯窗口保护：仅清理仍指向旧方向的基线残差；新方向鼠标抓点基线 100% 完整保留，杜绝遮罩掉队落后
            let isOldDirectionBaselineLag = inLeadSuppressWindow
                && velocityTracker.direction != 0
                && (baselineDelta * CGFloat(velocityTracker.direction) < 0)
            if isOldDirectionBaselineLag {
                if abs(realDelta) >= 0.5 && (realDelta * CGFloat(velocityTracker.direction) < -0.5) {
                    baselineDelta = 0
                }
            }

            // 单轴撞墙检测：顶住菜单栏走 40ms 快速贴回，屏幕自由区域放宽至 115ms 且折返保护期内豁免，杜绝急停折返误重锚
            if !isWallReanchoring
                && !isOldDirectionBaselineLag
                && !inWallExemptWindow
                && abs(baselineDelta) >= Self.wallDivergenceThreshold {
                if divergenceStartTime <= 0 {
                    divergenceStartTime = now
                }
                if (now - divergenceStartTime) >= wallReanchorSeconds {
                    isWallReanchoring = true
                    divergenceStartTime = 0
                    wallReanchorResidual = max(-Self.maxOffset, min(Self.maxOffset, baselineDelta))
                    anchorOffset = realOffset
                }
            } else if !isWallReanchoring {
                divergenceStartTime = 0
            }

            if isWallReanchoring {
                velocityTracker.reset(to: currentMouse, now: now, preserveIdleTimestamp: true)
                wallReanchorResidual *= reanchorDecay
                if abs(wallReanchorResidual) <= 0.25 {
                    wallReanchorResidual = 0
                    isWallReanchoring = false
                    isWallClamped = true
                    return 0
                }
                return wallReanchorResidual
            }

            // 若刚在该轴起步产生偏离（如横拖后直角拐弯），停滞预衰减从偏离起点算起，不因旧轴静止时间砍掉起步前瞻
            let rawRealIdle = max(0, now - lastRealMoveTime)
            let effectiveStall = divergenceStartTime > 0
                ? min(rawRealIdle, max(0, now - divergenceStartTime))
                : rawRealIdle
            let realStallScale: CGFloat
            if effectiveStall <= Self.realStallPreDecayStartSeconds {
                realStallScale = 1.0
            } else if effectiveStall >= Self.realStallPreDecayZeroSeconds {
                realStallScale = 0
            } else {
                let progress = (effectiveStall - Self.realStallPreDecayStartSeconds)
                    / (Self.realStallPreDecayZeroSeconds - Self.realStallPreDecayStartSeconds)
                realStallScale = CGFloat(max(0, 1.0 - progress))
            }

            var outputLead = velocityTracker.computeOutputLead(
                now: now,
                dt: dt,
                realStallScale: realStallScale,
                outputLeadSeconds: outputLeadSeconds
            )

            // 急停反向头 45ms 内仅抑制额外叠加的速度外推（绝不重置鼠标速度追踪器、绝不砍掉鼠标抓点基线），
            // 让遮罩紧贴精确鼠标抓点 + 四周 20px 护边同步跟手，既不落后也不飞车
            if inLeadSuppressWindow
                || (abs(realDelta) >= 0.5 && (realDelta * outputLead < -0.5)) {
                outputLead = 0
            }

            var predicted = max(-Self.maxOffset, min(Self.maxOffset, baselineDelta + outputLead))
            if abs(predicted) < 0.25 {
                predicted = 0
            }
            return predicted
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
    private var dragTranslationPredictor = DragTranslationPredictor()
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
        SkyLightWindowBridge.shared.startMonitoring { [weak self] _, isResize in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning else { return }
                if isResize {
                    self.syncEngine.requestOneShotSync()
                    self.syncEngine.triggerPulse(durationMs: 280, prioritizeFastFirstFrame: true)
                } else if !self.isDraggingMouse {
                    self.syncEngine.triggerPulse(durationMs: 240, prioritizeFastFirstFrame: true)
                }
            }
        }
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
        SkyLightWindowBridge.shared.stopMonitoring()
        resetDragSessionState()
        lastDragGeometryChangeTime = 0
        armedMinimizeButton = nil
        lastPulseFullSyncTime = 0

        browserFallbackTask?.cancel()
        browserFallbackTask = nil
        wakeRecoveryTask?.cancel()
        wakeRecoveryTask = nil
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
            activePredictedFramesByWindowID.removeValue(forKey: wid)
            activeDragExpansionsByWindowID.removeValue(forKey: wid)
            ruleMatcher.invalidateWindow(wid)
            revivalBrowserVerifyTasksByWindowID.removeValue(forKey: wid)?.cancel()
            if dragTranslationPredictor.matchesTarget(wid) {
                dragTranslationPredictor.reset()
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

    // MARK: - 拖拽活跃期零跨进程快轨、光标抓点前瞻预测与最小化/程序坞预判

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
            hardwareMouseUpConsumedAt = 0
            lastLeftMouseEventLocation = location
            lastLeftMouseEventAt = now
            previousMouseLocationForClaim = location
            sawHardwareLeftButtonDuringDrag = (NSEvent.pressedMouseButtons & 1) != 0

            // 检测是否按下某受保护窗口左上角最小化按钮，准备松手零延迟收起遮罩
            armedMinimizeButton = probeMinimizeButtonIfHit(at: location)
            dragTranslationPredictor.reset()
            activePredictedFramesByWindowID.removeAll()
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
                    dragTranslationPredictor.beginPress(
                        hitWindowID: hitWindow?.windowID,
                        windowFrame: hitWindow?.appKitFrame,
                        mouseLocation: location,
                        now: now
                    )
                    // 命中标题栏拖动安全带时 0ms 立即预撑四周 10px 护边（透明外框已常驻零重建），
                    // 抢在窗口真正移动之前几十毫秒把护边画上屏，彻底跨越合成器最后 1 帧延迟
                    if let hitWindow {
                        let preArmExpansion = dragTranslationPredictor.currentEdgeExpansion(for: hitWindow.windowID)
                        if preArmExpansion > 0 {
                            activeDragExpansionsByWindowID[hitWindow.windowID] = preArmExpansion
                            onFastOriginSync?([
                                hitWindow.windowID: FastDragGeometry(
                                    frame: hitWindow.appKitFrame,
                                    edgeExpansion: preArmExpansion,
                                    keepBufferAllocated: true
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
            } else if dragTranslationPredictor.hasAnyState {
                // 按住受保护窗停顿超过 320ms 后再起拖时，立刻从 30Hz 低功耗探针唤醒回满刷节拍
                lastDragGeometryChangeTime = now
                syncEngine.setDragLowPowerProbe(false)
            }

            // 标题栏预撑态刚跨过 1pt 移动起点时不等下一次屏幕刷新节拍，当微秒立刻开始同步跟手预移（全会话最多触发 1 次）
            if dragTranslationPredictor.shouldTriggerImmediatePreMoveSync(mouseLocation: location) {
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

            let hadPredictedOrExpandedState = !activePredictedFramesByWindowID.isEmpty
                || !activeDragExpansionsByWindowID.isEmpty
                || dragTranslationPredictor.hasActivePrediction
                || dragTranslationPredictor.hasActiveExpansion
                || dragTranslationPredictor.hasBufferAllocation
            let wasDragging = isDraggingMouse
            let wasActivelyDraggingProtected = isLeftMouseDragging

            resetDragSessionState()

            let hadSkyLightDirectTracking = SkyLightWindowBridge.shared.isAvailable && wasDragging
            if wasDragging {
                syncEngine.setContinuousTracking(false)
                if hadPredictedOrExpandedState || wasActivelyDraggingProtected || hadSkyLightDirectTracking {
                    // 松手瞬间立刻归位至 100% 精确的系统真实坐标、缩回正常应用尺寸并同步 AppKit 内部面板缓存
                    _ = performFastGeometrySync(
                        dragActive: false,
                        forceSyncAllOrigins: true
                    )
                }
                if wasActivelyDraggingProtected {
                    onDragSessionEnded?()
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
        dragTranslationPredictor.reset()
        activePredictedFramesByWindowID.removeAll()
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
                appName: app.localizedName ?? bid,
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
            var forceResetPredictedOrigins = false
            var endedDragInTick = false
            if isDraggingMouse && !dragActive {
                // 防御 WindowServer 吞掉 .leftMouseUp：硬件左键松开且无合成拖拽时立即退出保活、归正预测坐标并缩回正常尺寸
                forceResetPredictedOrigins = !activePredictedFramesByWindowID.isEmpty
                    || !activeDragExpansionsByWindowID.isEmpty
                    || dragTranslationPredictor.hasActivePrediction
                    || dragTranslationPredictor.hasActiveExpansion
                    || dragTranslationPredictor.hasBufferAllocation
                    || isLeftMouseDragging
                    || SkyLightWindowBridge.shared.isAvailable
                endedDragInTick = isLeftMouseDragging
                resetDragSessionState()
                syncEngine.setContinuousTracking(false)
            }
            let fastResult = performFastGeometrySync(
                dragActive: dragActive,
                forceSyncAllOrigins: forceResetPredictedOrigins
            )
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
    /// 1. 直接读取 WindowServer 实时坐标、叠放序与上层遮挡；
    /// 2. 跨最小化还原的老整应用与浏览器窗口经动画门控放行后首帧零 AX 阻塞直接复活盖罩，再异步单窗复核；
    /// 3. 纯平移拓扑校验通过后走零重算直通快道 + 硬件光标抓点前瞻补偿，突破跨进程 40ms 延迟墙
    @discardableResult
    private func performFastGeometrySync(
        dragActive: Bool,
        forceSyncAllOrigins: Bool = false
    ) -> FastSyncResult {
        guard isRunning else {
            return FastSyncResult(hasUnclaimedNewWindow: false, revivedWindows: [], anyGeometryChanged: false)
        }
        guard configStore.globalSettings.isGlobalEnabled else {
            activePredictedFramesByWindowID.removeAll()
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
                if let meta = rememberedProtectedWindowMetaByID[existing.windowID] {
                    rememberedProtectedWindowMetaByID[existing.windowID] = RememberedProtectedWindowMeta(
                        ownerPID: meta.ownerPID,
                        bundleIdentifier: meta.bundleIdentifier,
                        appName: meta.appName,
                        isMainWindow: meta.isMainWindow,
                        isStandardWindow: meta.isStandardWindow,
                        triggerMode: meta.triggerMode,
                        matchedRuleID: meta.matchedRuleID,
                        matchedRuleName: meta.matchedRuleName,
                        lastKnownNormalSize: liveCGBounds.size
                    )
                }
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

        let previousPredictedFramesByWindowID = activePredictedFramesByWindowID
        let previousDragExpansionsByWindowID = activeDragExpansionsByWindowID

        // 拖拽预测器状态维护：非拖拽立刻清零；发现任意缩放立即锁定为缩放禁用平移前瞻与扩边；支持迟到平移认领（三指拖移）
        if !dragActive {
            if dragTranslationPredictor.hasAnyState
                || !activePredictedFramesByWindowID.isEmpty
                || !activeDragExpansionsByWindowID.isEmpty {
                dragTranslationPredictor.reset()
                activePredictedFramesByWindowID.removeAll()
                activeDragExpansionsByWindowID.removeAll()
            }
        } else if anySizeChanged {
            if dragTranslationPredictor.hasAnyState {
                dragTranslationPredictor.lockAsResize()
            }
            activePredictedFramesByWindowID.removeAll()
            activeDragExpansionsByWindowID.removeAll()
        } else if !dragTranslationPredictor.hasAnyState && movedPureTranslationCandidates.count == 1 {
            let candidate = movedPureTranslationCandidates[0]
            let claimed = dragTranslationPredictor.tryClaimLateTranslation(
                windowID: candidate.windowID,
                windowFrame: candidate.appKitFrame,
                realDX: candidate.realDX,
                realDY: candidate.realDY,
                currentMouse: currentMouse,
                previousMouse: previousMouseForClaim,
                allowNearWindowFallback: !sawHardwareLeftButtonDuringDrag,
                now: now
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
        var nextPredictedFramesByWindowID: [CGWindowID: CGRect] = [:]
        var nextDragExpansionsByWindowID: [CGWindowID: CGFloat] = [:]

        for item in survivingFrames {
            let existing = item.existing

            // 精细拓扑校验：仅当“是否完全遮挡 / 是否有同层压盖 / 物理夹层漂移 / 非夹层挖洞区变更”时才回退全量发布
            let hadSameLayerOccluder = existing.occlusions.contains(where: \.needsMaskCutout)
            let hasSameLayerOccluder = item.occlusions.contains(where: \.needsMaskCutout)
            if hadSameLayerOccluder != hasSameLayerOccluder {
                anyGeometryChanged = true
                anyStructureOrMetadataChanged = true
            }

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

            let sandwichState = overlaySandwichStateProvider?(existing.windowID)
            if let sandwichState {
                if sandwichState.needsFullSync {
                    anyStructureOrMetadataChanged = true
                }
                if sandwichState.isInPhysicalSandwich {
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

            let useSkyLightDirectTracking = SkyLightWindowBridge.shared.isAvailable
            let hadPreviousPrediction = dragTranslationPredictor.hadPreviousPrediction(for: existing.windowID)
                || previousPredictedFramesByWindowID[existing.windowID] != nil
            let previousExpansion = previousDragExpansionsByWindowID[existing.windowID] ?? 0
            let displayAppKitFrame: CGRect
            let edgeExpansion: CGFloat
            let keepDragBuffer: Bool
            if dragActive && !item.sizeChanged && dragTranslationPredictor.matchesTarget(existing.windowID) {
                let outputLeadSeconds = resolveOutputLeadSeconds(for: item.appKitFrame)
                let nearTopMenuBar = isWindowNearTopMenuBar(item.appKitFrame)
                displayAppKitFrame = dragTranslationPredictor.predictFrame(
                    windowID: existing.windowID,
                    realAppKitFrame: item.appKitFrame,
                    currentMouse: currentMouse,
                    outputLeadSeconds: outputLeadSeconds,
                    nearTopMenuBar: nearTopMenuBar,
                    useSkyLightDirectTracking: useSkyLightDirectTracking,
                    now: now
                )
                edgeExpansion = dragTranslationPredictor.currentEdgeExpansion(for: existing.windowID)
                keepDragBuffer = true
            } else {
                displayAppKitFrame = item.appKitFrame
                edgeExpansion = 0
                keepDragBuffer = true
            }

            if displayAppKitFrame != item.appKitFrame {
                nextPredictedFramesByWindowID[existing.windowID] = displayAppKitFrame
            }
            if edgeExpansion > 0 {
                nextDragExpansionsByWindowID[existing.windowID] = edgeExpansion
            }
            let expansionChanged = abs(edgeExpansion - previousExpansion) >= 0.25
            let recentlyMovedBySkyLight: Bool = {
                guard useSkyLightDirectTracking,
                      dragActive,
                      !forceSyncAllOrigins,
                      let directMove = SkyLightWindowBridge.shared.latestDirectMove(for: existing.windowID) else {
                    return false
                }
                return (now - directMove.timestamp) <= 0.015
            }()
            if item.frameMoved
                || displayAppKitFrame != item.appKitFrame
                || hadPreviousPrediction
                || expansionChanged
                || forceSyncAllOrigins {
                anyOriginChanged = true
                fastGeometriesByWindowID[existing.windowID] = FastDragGeometry(
                    frame: displayAppKitFrame,
                    edgeExpansion: edgeExpansion,
                    keepBufferAllocated: keepDragBuffer,
                    skipOriginMoveIfAlreadySynced: recentlyMovedBySkyLight,
                    forceSyncAppKitOrigin: forceSyncAllOrigins
                )
            }

            updated.append(
                TrackedWindowInfo(
                    windowID: existing.windowID,
                    ownerPID: existing.ownerPID,
                    bundleIdentifier: existing.bundleIdentifier,
                    appName: existing.appName,
                    layer: item.entry.layer,
                    cgFrame: item.cgFrame,
                    appKitFrame: item.appKitFrame,
                    isMainWindow: existing.isMainWindow,
                    isFocusedWindow: existing.isFocusedWindow,
                    isAppActive: item.isAppActive,
                    windowTitle: existing.windowTitle,
                    cachedURL: existing.cachedURL,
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

        let hadActivePredictionsBefore = !previousPredictedFramesByWindowID.isEmpty
        let hadActiveExpansionsBefore = !previousDragExpansionsByWindowID.isEmpty
        activePredictedFramesByWindowID = nextPredictedFramesByWindowID
        activeDragExpansionsByWindowID = nextDragExpansionsByWindowID

        // 纯平移直通快道：仅鼠标拖拽中或松手归正时直接提交位置与扩边档位；快捷键/分屏工具瞬移窗口走常规发布，同步刷新聚光灯与悬停态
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
            let forceNotify = !nextPredictedFramesByWindowID.isEmpty
                || hadActivePredictionsBefore
                || !nextDragExpansionsByWindowID.isEmpty
                || hadActiveExpansionsBefore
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

    /// 按目标窗口当前所在显示器的刷新周期自适应计算额外合成输出微补偿时长（秒）
    /// 因硬件鼠标抓点基线已抵消窗口表 20~35ms 滞后，此处仅保留轻度半帧微补偿（180Hz 约 4.8ms、120Hz 约 6.2ms、60Hz 约 10.3ms）
    private func resolveOutputLeadSeconds(for appKitFrame: CGRect) -> CFTimeInterval {
        let screen = resolveScreen(for: appKitFrame)
        let fps = Double(max(60, screen?.maximumFramesPerSecond ?? 60))
        let adaptive = 0.0020 + (0.5 / fps)
        return max(0.004, min(0.011, adaptive))
    }

    /// 判定目标窗口顶边是否已紧贴所在显示器顶部菜单栏下沿（用于区分真实撞顶栏与屏幕自由区急停折返）
    private func isWindowNearTopMenuBar(_ appKitFrame: CGRect) -> Bool {
        guard let screen = resolveScreen(for: appKitFrame) else { return false }
        let menuBarHeight = screen.frame.maxY - screen.visibleFrame.maxY
        guard menuBarHeight >= 16 else { return false }
        return appKitFrame.maxY >= (screen.visibleFrame.maxY - 4.0)
    }

    private func resolveScreen(for appKitFrame: CGRect) -> NSScreen? {
        let center = CGPoint(x: appKitFrame.midX, y: appKitFrame.midY)
        return NSScreen.screens.first(where: { $0.frame.contains(center) })
            ?? NSScreen.screens.max { lhs, rhs in
                let lhsOverlap = lhs.frame.intersection(appKitFrame)
                let rhsOverlap = rhs.frame.intersection(appKitFrame)
                let lhsArea = lhsOverlap.isNull ? 0 : lhsOverlap.width * lhsOverlap.height
                let rhsArea = rhsOverlap.isNull ? 0 : rhsOverlap.width * rhsOverlap.height
                return lhsArea < rhsArea
            }
            ?? NSScreen.screens.first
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
            let existingMeta = rememberedProtectedWindowMetaByID[item.windowID]
            let updatedInfo = TrackedWindowInfo(
                windowID: current.windowID,
                ownerPID: current.ownerPID,
                bundleIdentifier: current.bundleIdentifier,
                appName: current.appName,
                layer: current.layer,
                cgFrame: current.cgFrame,
                appKitFrame: current.appKitFrame,
                isMainWindow: current.isMainWindow,
                isFocusedWindow: current.isFocusedWindow,
                isAppActive: current.isAppActive,
                windowTitle: title,
                cachedURL: matchResult.resolvedURL,
                matchedRuleID: matchResult.ruleID,
                matchedRuleName: matchResult.ruleName,
                screenLabel: current.screenLabel,
                occlusions: current.occlusions,
                zOrderIndex: current.zOrderIndex
            )
            rememberedProtectedWindowMetaByID[item.windowID] = RememberedProtectedWindowMeta(
                ownerPID: current.ownerPID,
                bundleIdentifier: current.bundleIdentifier,
                appName: current.appName,
                isMainWindow: current.isMainWindow,
                isStandardWindow: existingMeta?.isStandardWindow ?? current.isMainWindow,
                triggerMode: matchedRule?.triggerMode ?? item.triggerMode,
                matchedRuleID: matchResult.ruleID,
                matchedRuleName: matchResult.ruleName,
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
        activePredictedFramesByWindowID.removeAll()
        if !isEffectiveLeftDragActive(now: CACurrentMediaTime()) {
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
            let appName = info.appName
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

                let liveCGFrame = cgEntry.cgBounds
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
                    appName: appName,
                    isMainWindow: isMainWindow,
                    isStandardWindow: candidate.isStandardWindow,
                    triggerMode: triggerMode,
                    matchedRuleID: matchResult.ruleID,
                    matchedRuleName: matchResult.ruleName,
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
        if !activePredictedFramesByWindowID.isEmpty || !activeDragExpansionsByWindowID.isEmpty {
            let liveIDs = Set(results.map(\.windowID))
            activePredictedFramesByWindowID = activePredictedFramesByWindowID.filter { liveIDs.contains($0.key) }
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
