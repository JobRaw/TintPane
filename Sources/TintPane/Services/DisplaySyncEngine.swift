import AppKit
import Foundation
import QuartzCore

/// 对齐屏幕刷新节拍的合帧调度引擎（基于 macOS 14+ 原生 CADisplayLink，加入 .common 模式）
/// 平时静止自动暂停零功耗；事件爆发按帧合并；窗口拖拽与动画脉冲期间绑定最高刷物理屏并声明防节能交互态，结束自动休眠
@MainActor
public final class DisplaySyncEngine: NSObject {
    /// 单帧同步触发原因（供追踪引擎区分零跨进程快轨与全量校准）
    public enum TickMode: Equatable {
        /// 连续拖拽跟手帧（极速纯 WindowServer 坐标与遮挡快轨）
        case dragTracking
        /// 窗口最小化/还原/切换/移动动画短脉冲帧
        case lifecyclePulse
        /// 单次合批全量同步或拖拽松手收尾校准
        case fullSync
    }

    /// 每帧需要同步时触发的回调（传入当前节拍模式及是否有挂起的全量校验请求）
    public var onFrameTick: ((TickMode, Bool) -> Void)?

    /// 显示器热插拔、分辨率或排列变更时触发的回调
    public var onScreenParametersChanged: (() -> Void)?

    /// 当前是否处于拖拽连续跟手态
    public var isContinuousTrackingActive: Bool { isContinuousTracking }

    /// 当前是否处于动态生命周期脉冲窗口内
    public var isPulseActive: Bool { CACurrentMediaTime() < pulseDeadline }

    /// 当前生命周期脉冲剩余时长（秒）
    public var remainingPulseSeconds: CFTimeInterval {
        max(0, pulseDeadline - CACurrentMediaTime())
    }

    private var displayLink: CADisplayLink?
    private var isStarted = false
    private var isContinuousTracking = false
    private var isDragLowPowerProbe = false
    private var lastLowPowerProbeTickTime: CFTimeInterval = 0
    private var hasPendingFullSync = false
    private var pulseDeadline: CFTimeInterval = 0
    /// 标记下一脉冲帧优先走零跨进程快轨，避免动态事件首帧被同步触发的全量 AX 扫窗拖慢
    private var prioritizeNextPulseFastFrame = false
    private var cooldownTask: Task<Void, Never>?
    private var screenParametersObserver: NSObjectProtocol?
    /// 拖拽与脉冲活跃期间的高优先级交互声明，防止后台进程被系统 App Nap / 定时合并降频
    private var highPriorityActivity: NSObjectProtocol?

    private static let lowPowerProbeInterval: CFTimeInterval = 0.033

    public override init() {
        super.init()
    }

    /// 启动调度引擎（初始处于暂停休眠状态，仅在有同步需求时唤醒）
    public func start() {
        guard !isStarted else { return }
        isStarted = true
        rebuildDisplayLink()
        observeScreenParameters()
        AppLogger.tracker.info("屏幕刷新合帧引擎已启动")
    }

    /// 彻底停止并释放 CADisplayLink 与通知监听
    public func stop() {
        guard isStarted else { return }
        isStarted = false
        isContinuousTracking = false
        isDragLowPowerProbe = false
        lastLowPowerProbeTickTime = 0
        hasPendingFullSync = false
        pulseDeadline = 0
        prioritizeNextPulseFastFrame = false
        cooldownTask?.cancel()
        cooldownTask = nil
        endHighPriorityActivityIfNeeded()

        if let observer = screenParametersObserver {
            NotificationCenter.default.removeObserver(observer)
            screenParametersObserver = nil
        }

        displayLink?.invalidate()
        displayLink = nil
        AppLogger.tracker.info("屏幕刷新合帧引擎已停止")
    }

    /// 请求在下一屏幕刷新帧合并执行一次全量同步（多次调用自动合批，执行后若无拖拽与脉冲自动休眠）
    public func requestOneShotSync() {
        guard isStarted else { return }
        hasPendingFullSync = true
        ensureDisplayLinkExists()
        displayLink?.isPaused = false
    }

    /// 触发一段限时按帧动态脉冲（用于窗口最小化/还原、切空间、快捷键移窗等短动画实时捕获）
    public func triggerPulse(durationMs: Int, prioritizeFastFirstFrame: Bool = true) {
        guard isStarted, durationMs > 0 else { return }
        let targetDeadline = CACurrentMediaTime() + Double(durationMs) / 1000.0
        if targetDeadline > pulseDeadline {
            pulseDeadline = targetDeadline
        }
        if prioritizeFastFirstFrame {
            prioritizeNextPulseFastFrame = true
        }
        beginHighPriorityActivityIfNeeded()
        ensureDisplayLinkExists()
        displayLink?.isPaused = false
    }

    /// 切换连续按帧追踪态（用于鼠标左键拖拽/缩放窗口期间满帧跟手，松手短暂收尾后触发全量校准并休眠；immediately=true 时立刻结束）
    public func setContinuousTracking(_ active: Bool, immediately: Bool = false) {
        guard isStarted else { return }

        if active {
            cooldownTask?.cancel()
            cooldownTask = nil
            isDragLowPowerProbe = false
            lastLowPowerProbeTickTime = 0
            beginHighPriorityActivityIfNeeded()
            ensureDisplayLinkExists()
            guard !isContinuousTracking else { return }
            isContinuousTracking = true
            displayLink?.isPaused = false
        } else {
            cooldownTask?.cancel()
            cooldownTask = nil
            isDragLowPowerProbe = false
            guard isContinuousTracking else { return }
            if immediately {
                isContinuousTracking = false
                let keepRunning = hasPendingFullSync || (CACurrentMediaTime() < pulseDeadline)
                if !keepRunning {
                    displayLink?.isPaused = true
                    endHighPriorityActivityIfNeeded()
                }
                return
            }
            cooldownTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(120))
                } catch {
                    return
                }
                guard let self, self.isStarted else { return }
                self.isContinuousTracking = false
                // 松手收尾补刷一帧全量同步，确保最终窗口归属与元数据完全对齐
                self.hasPendingFullSync = true
                self.displayLink?.isPaused = false
            }
        }
    }

    /// 切换左键保活期的低功耗守望模式（在无关软件长按框选文字无窗口位移时降至约 30Hz，一旦有位移立刻恢复满帧）
    public func setDragLowPowerProbe(_ lowPower: Bool) {
        guard isDragLowPowerProbe != lowPower else { return }
        isDragLowPowerProbe = lowPower
        if !lowPower {
            lastLowPowerProbeTickTime = 0
        }
    }

    // MARK: - 内部维护

    private func beginHighPriorityActivityIfNeeded() {
        guard highPriorityActivity == nil else { return }
        highPriorityActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInteractive, .latencyCritical],
            reason: "TintPane 窗口拖拽与动画高频跟手同步"
        )
    }

    private func endHighPriorityActivityIfNeeded() {
        guard let token = highPriorityActivity else { return }
        highPriorityActivity = nil
        ProcessInfo.processInfo.endActivity(token)
    }

    private func ensureDisplayLinkExists() {
        if displayLink == nil {
            rebuildDisplayLink()
        }
    }

    private func rebuildDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil

        // 优先绑定当前刷新率最高的物理显示器（如本机 180Hz 外接高刷屏 / 120Hz ProMotion 主屏），榨干跟手帧率上限
        let bestScreen = NSScreen.screens.max { $0.maximumFramesPerSecond < $1.maximumFramesPerSecond }
            ?? NSScreen.screens.first(where: { $0.frame.origin == .zero })
            ?? NSScreen.screens.first
        guard let screen = bestScreen else {
            AppLogger.tracker.error("未找到可用显示器，无法创建刷新节拍链路")
            return
        }

        let link = screen.displayLink(target: self, selector: #selector(handleDisplayLinkTick(_:)))
        let maxFPS = Float(max(60, screen.maximumFramesPerSecond))
        link.preferredFrameRateRange = CAFrameRateRange(
            minimum: min(120, maxFPS),
            maximum: maxFPS,
            preferred: maxFPS
        )
        // 加入 .common 模式，确保拖拽窗口或展开菜单期间不被主线程事件追踪循环挂起
        link.add(to: .main, forMode: .common)
        let active = isContinuousTracking || hasPendingFullSync || (CACurrentMediaTime() < pulseDeadline)
        link.isPaused = !active
        displayLink = link
    }

    private func observeScreenParameters() {
        guard screenParametersObserver == nil else { return }
        screenParametersObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isStarted else { return }
                AppLogger.tracker.notice("检测到显示器配置或排列变化，重建合帧链路并重算双屏坐标")
                self.rebuildDisplayLink()
                self.onScreenParametersChanged?()
                self.requestOneShotSync()
            }
        }
    }

    @objc
    private func handleDisplayLinkTick(_ sender: CADisplayLink) {
        guard isStarted else {
            sender.isPaused = true
            endHighPriorityActivityIfNeeded()
            return
        }

        let now = CACurrentMediaTime()
        let inPulse = now < pulseDeadline
        if !inPulse && pulseDeadline > 0 {
            // 脉冲自然结束时补跑一次全量收尾校验后彻底休眠
            pulseDeadline = 0
            prioritizeNextPulseFastFrame = false
            hasPendingFullSync = true
        }

        let mode: TickMode?
        let consumeFullSync: Bool
        if isContinuousTracking {
            if isDragLowPowerProbe
                && !hasPendingFullSync
                && !prioritizeNextPulseFastFrame
                && (now - lastLowPowerProbeTickTime) < Self.lowPowerProbeInterval {
                return
            }
            if isDragLowPowerProbe {
                lastLowPowerProbeTickTime = now
            }
            if prioritizeNextPulseFastFrame {
                prioritizeNextPulseFastFrame = false
            }
            // 按住左键快轨期间绝不被全量跨进程 AX 抢占，把挂起标记交给追踪器自行在空闲或新窗出现时按需处理
            consumeFullSync = hasPendingFullSync
            hasPendingFullSync = false
            mode = .dragTracking
        } else if inPulse && prioritizeNextPulseFastFrame {
            // 动态脉冲首帧优先走零跨进程快轨，保留挂起的全量校验留待下一帧执行
            prioritizeNextPulseFastFrame = false
            consumeFullSync = false
            mode = .lifecyclePulse
        } else if hasPendingFullSync {
            consumeFullSync = true
            hasPendingFullSync = false
            mode = .fullSync
        } else if inPulse {
            consumeFullSync = false
            mode = .lifecyclePulse
        } else {
            consumeFullSync = false
            mode = nil
        }

        if let mode {
            onFrameTick?(mode, consumeFullSync)
        }

        let keepRunning = isContinuousTracking || hasPendingFullSync || (CACurrentMediaTime() < pulseDeadline)
        if !keepRunning {
            sender.isPaused = true
            endHighPriorityActivityIfNeeded()
        }
    }
}
