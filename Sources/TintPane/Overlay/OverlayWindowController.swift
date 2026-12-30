import AppKit
import CoreGraphics
import Foundation
import QuartzCore

/// 无边框、无阴影、默认完全穿透且永不抢焦点的防窥遮罩面板
@MainActor
private final class PrivacyOverlayPanel: NSPanel {
    /// 仅在进入清晰区可视化编辑态时临时允许接收键盘事件（Enter 保存 / Esc 取消）
    var allowsKeyFocus: Bool = false

    override var canBecomeKey: Bool { allowsKeyFocus }
    override var canBecomeMain: Bool { false }

    /// 放行常驻 20pt 全透明安全垫外框贴近或跨越屏幕顶栏与多屏边界，防止系统强行把面板顶偏
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

/// 单个受保护窗口对应的夹层穿透遮罩控制器
/// 负责薄夹层层级对齐、完全被挡自动隐身、平滑过渡动画，以及清晰区编辑态的键鼠隔离治理
@MainActor
public final class OverlayWindowController {
    /// 单帧应用结果：供对象池区分“首次显身重排”与“发生视觉/几何提交需立刻冲刷事务”
    public struct ApplyResult: Equatable {
        public let becameVisible: Bool
        public let didMutate: Bool

        public init(becameVisible: Bool, didMutate: Bool) {
            self.becameVisible = becameVisible
            self.didMutate = didMutate
        }
    }

    /// 拖拽防漏扩边最大安全缓冲边距（pt，覆盖高速 20pt 档，拖拽全程外框锁死不变免重建窗口）
    public static let maxDragEdgeExpansion: CGFloat = 20.0

    public private(set) var targetWindowID: CGWindowID

    private let panel: PrivacyOverlayPanel
    private let rootContainerView: NSView
    private let canvasView: PrivacyMaskCanvasView
    private weak var mountedEditorView: RegionEditorOverlayView?

    private var isCurrentlyVisible = false
    private var isInteractiveEditing = false
    private var lastTargetBaseSize: CGSize = .zero
    private var hasSkyLightPositionOverride = false
    private var lastEffectivePanelAppKitOrigin: CGPoint?
    private var lastAppliedLevel: Int?
    private var isInPhysicalSandwich = false
    private var targetPanelAlphaGoal: CGFloat = 1.0
    private var alphaAnimationGeneration: UInt64 = 0
    private var panelAlphaAnimationDeadline: CFTimeInterval = 0
    private var isActiveAlphaAnimationBossLock = false
    private var resignKeyObserver: NSObjectProtocol?
    private var localKeyMonitor: Any?
    private var onEditorResignKey: (() -> Void)?

    /// 当前遮罩面板的系统窗口编号（用于多遮罩相对排序与底层通道直移）
    public var overlayWindowNumber: Int { panel.windowNumber }
    /// 当前是否处于与目标窗同层的物理真夹层态
    public var isInPhysicalSandwichState: Bool { isInPhysicalSandwich }
    /// 当前面板是否处于上屏可见态
    public var isCurrentlyVisibleState: Bool { isCurrentlyVisible }
    /// 当前是否处于清晰区可视化编辑态
    public var isInteractiveEditingState: Bool { isInteractiveEditing }
    /// 最近一次对齐的目标业务窗口尺寸（供底层直推通道过滤缩放事件）
    public var targetBaseSizeState: CGSize { lastTargetBaseSize }

    public init(targetWindowID: CGWindowID, initialFrame: CGRect) {
        self.targetWindowID = targetWindowID

        // 创建之初即常驻四周 20pt 全透明穿透外框显存，内部画布严格居中对齐应用原尺寸；
        // 任意位置起拖、三指拖移及松手归位全程零面板尺寸重建、零显存重分配
        let margin = Self.maxDragEdgeExpansion
        let bufferedPanelFrame = initialFrame.insetBy(dx: -margin, dy: -margin)
        let overlayPanel = PrivacyOverlayPanel(
            contentRect: bufferedPanelFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        overlayPanel.isOpaque = false
        overlayPanel.backgroundColor = .clear
        overlayPanel.hasShadow = false
        overlayPanel.ignoresMouseEvents = true
        overlayPanel.hidesOnDeactivate = false
        overlayPanel.canHide = false
        overlayPanel.isReleasedWhenClosed = false
        overlayPanel.animationBehavior = .none
        overlayPanel.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle
        ]

        let root = NSView(frame: CGRect(origin: .zero, size: bufferedPanelFrame.size))
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.clear.cgColor
        root.autoresizingMask = [.width, .height]

        let canvas = PrivacyMaskCanvasView(
            frame: CGRect(x: margin, y: margin, width: initialFrame.width, height: initialFrame.height)
        )
        // 由控制器统一管理画布在常驻透明缓冲容器中的精确定位与三档扩边尺寸，避免自动缩放撑满透明边距
        canvas.autoresizingMask = []
        root.addSubview(canvas)

        overlayPanel.contentView = root

        self.panel = overlayPanel
        self.rootContainerView = root
        self.canvasView = canvas
        self.lastTargetBaseSize = initialFrame.size
        self.lastEffectivePanelAppKitOrigin = bufferedPanelFrame.origin
    }

    /// 同步最新单窗渲染快照；返回本帧是否新上屏及是否产生实际视觉/几何变更
    @discardableResult
    public func apply(snapshot: OverlayRenderSnapshot, needsSandwichReorder: Bool = false) -> ApplyResult {
        let shouldHide = snapshot.phase == .hidden
            || snapshot.frame.width < 1
            || snapshot.frame.height < 1
            || (!isInteractiveEditing && OcclusionCalculator.isFullyOccluded(
                frameAppKit: snapshot.frame,
                occlusions: snapshot.occlusions
            ))

        if shouldHide {
            let didHide = hideIfNeeded()
            return ApplyResult(becameVisible: false, didMutate: didHide)
        }

        var didMutate = false
        let wasVisible = isCurrentlyVisible

        // 1. 动态双层对齐：
        //    - 物理真夹层态（失焦或上方有同层工作窗）：与目标窗同层（level = targetLayer）并紧贴锚定于目标窗正上方，上层工作窗自然压在遮罩之上（0ms 免挖洞）
        //    - 前台防闪白态（前台激活且上方无同层窗）：高出目标窗 1 级（level = targetLayer + 1），点击目标窗绝不闪白
        let wantsSandwich = !isInteractiveEditing && snapshot.usesPhysicalSandwich
        let desiredLevelRaw: Int
        if isInteractiveEditing {
            desiredLevelRaw = Int(CGWindowLevelForKey(.floatingWindow))
        } else if wantsSandwich {
            desiredLevelRaw = snapshot.windowLevel
        } else {
            desiredLevelRaw = snapshot.windowLevel + 1
        }

        let levelChanged = (lastAppliedLevel != desiredLevelRaw)
        if levelChanged {
            panel.level = NSWindow.Level(rawValue: desiredLevelRaw)
            lastAppliedLevel = desiredLevelRaw
            didMutate = true
        }
        isInPhysicalSandwich = wantsSandwich

        // 2. 几何位置与尺寸极速对齐（先同步画布扩边偏移，再统一落位常驻透明外框与画布框，消除布局时读取旧偏移）
        let desiredExpansion: CGFloat = isInteractiveEditing
            ? 0
            : min(Self.maxDragEdgeExpansion, max(0, snapshot.edgeExpansion))
        let keepBuffer = !isInteractiveEditing
        let useSkyLightMove = !isInteractiveEditing
            && (desiredExpansion > 0 || snapshot.keepDragBuffer)
            && SkyLightWindowBridge.shared.isAvailable
        _ = canvasView.prepareDragEdgeExpansion(desiredExpansion)
        let geometryResult = applyPanelAndCanvasGeometry(
            baseFrame: snapshot.frame,
            edgeExpansion: desiredExpansion,
            keepBufferAllocated: keepBuffer,
            preferSkyLightDirectMove: useSkyLightMove,
            forceSyncAppKitOrigin: !useSkyLightMove
        )
        if geometryResult.didMutate {
            didMutate = true
        }
        let didResize = geometryResult.didResize

        // 3. 非编辑态下更新底层毛玻璃与上层中性深黑压暗画布（缩放帧、扩边切档与首显帧同步刷出，消除滞后一拍）
        if !isInteractiveEditing {
            let canvasMutated = canvasView.apply(snapshot: snapshot)
            if canvasMutated {
                didMutate = true
            }
            if !wasVisible || didResize {
                canvasView.flushDisplayIfNeeded()
            }
        }

        // 4. 控制窗口显隐、物理夹层锚定与防打断平滑过渡
        let targetPanelAlpha: CGFloat = (!isInteractiveEditing && snapshot.phase == .peeking) ? 0.0 : 1.0
        let duration = isInteractiveEditing ? 0 : snapshot.transitionDuration
        var becameVisible = false

        let orderPanelIntoPosition: () -> Void = {
            if wantsSandwich {
                // 物理夹层态严禁调用 orderFrontRegardless()，必须精准锚定在目标窗口紧上方、所有上层工作窗之下
                self.panel.order(.above, relativeTo: Int(self.targetWindowID))
            } else {
                self.panel.orderFrontRegardless()
            }
        }

        if !isCurrentlyVisible {
            isCurrentlyVisible = true
            becameVisible = true
            didMutate = true
            let now = CACurrentMediaTime()
            if duration > 0 && targetPanelAlpha > 0 {
                let effectiveDuration = (snapshot.phase == .bossLocked) ? min(duration, 0.04) : duration
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0
                    panel.animator().alphaValue = 0
                }
                panel.alphaValue = 0
                orderPanelIntoPosition()
                applyPanelAlpha(
                    targetPanelAlpha,
                    duration: effectiveDuration,
                    isBossLock: snapshot.phase == .bossLocked,
                    now: now
                )
            } else {
                applyPanelAlpha(targetPanelAlpha, duration: 0, isBossLock: false, now: now)
                orderPanelIntoPosition()
            }
        } else {
            if levelChanged || (wantsSandwich && needsSandwichReorder) {
                orderPanelIntoPosition()
                didMutate = true
            }
            let now = CACurrentMediaTime()
            let alphaGoalChanged = abs(targetPanelAlpha - targetPanelAlphaGoal) > 0.01
            let inActiveFadeToSameGoal = !alphaGoalChanged && now < panelAlphaAnimationDeadline
            // 最小化 90ms 柔滑淡入中途紧急按下老板键时，立即抢占覆盖慢速淡入防止隐私短时半透明暴露
            let bossLockPreemptsFade = (snapshot.phase == .bossLocked)
                && inActiveFadeToSameGoal
                && !isActiveAlphaAnimationBossLock
            let needsAlphaUpdate = alphaGoalChanged
                || bossLockPreemptsFade
                || (!inActiveFadeToSameGoal && abs(panel.alphaValue - targetPanelAlpha) > 0.01)

            if needsAlphaUpdate {
                didMutate = true
                let effectiveDuration = (snapshot.phase == .bossLocked) ? min(duration, 0.04) : duration
                applyPanelAlpha(
                    targetPanelAlpha,
                    duration: effectiveDuration,
                    isBossLock: snapshot.phase == .bossLocked,
                    now: now
                )
            }
        }

        return ApplyResult(becameVisible: becameVisible, didMutate: didMutate)
    }

    /// 按下左键命中失焦受保护窗的 0ms 预抬升：抢在系统提拔目标窗之前将遮罩抬高 1 级，消灭点击唤醒瞬间的单帧闪白
    @discardableResult
    public func preElevateForIncomingFocus(targetLayer: Int) -> Bool {
        guard isCurrentlyVisible, !isInteractiveEditing, isInPhysicalSandwich else { return false }
        let elevatedLevel = targetLayer + 1
        panel.level = NSWindow.Level(rawValue: elevatedLevel)
        lastAppliedLevel = elevatedLevel
        isInPhysicalSandwich = false
        panel.orderFrontRegardless()
        return true
    }

    /// 按下左键点击其他应用时的 0ms 预沉入夹层：抢在工作窗盖过来前将原前台遮罩降回同层并锚定目标窗紧上方，杜绝切换首帧黑膜压到工作窗
    @discardableResult
    public func preDemoteIntoPhysicalSandwich(targetLayer: Int) -> Bool {
        guard isCurrentlyVisible, !isInteractiveEditing, !isInPhysicalSandwich else { return false }
        panel.level = NSWindow.Level(rawValue: targetLayer)
        lastAppliedLevel = targetLayer
        isInPhysicalSandwich = true
        panel.order(.above, relativeTo: Int(targetWindowID))
        return true
    }

    /// 纯平移拖拽直通更新：透明外框常驻锁死尺寸，优先走 SkyLight 原子事务亚毫秒直移（跳过 AppKit 6~15ms 延迟），松手时强制回齐 AppKit 缓存
    @discardableResult
    public func applyFastDragGeometry(
        baseFrame: CGRect,
        edgeExpansion: CGFloat,
        keepBufferAllocated: Bool,
        skipOriginMoveIfAlreadySynced: Bool = false,
        forceSyncAppKitOrigin: Bool = false
    ) -> Bool {
        guard isCurrentlyVisible, !isInteractiveEditing else { return false }
        let clampedExpansion = min(Self.maxDragEdgeExpansion, max(0, edgeExpansion))
        let canvasExpanded = canvasView.prepareDragEdgeExpansion(clampedExpansion)
        let geometry = applyPanelAndCanvasGeometry(
            baseFrame: baseFrame,
            edgeExpansion: clampedExpansion,
            keepBufferAllocated: keepBufferAllocated,
            preferSkyLightDirectMove: !forceSyncAppKitOrigin && SkyLightWindowBridge.shared.isAvailable,
            skipOriginMove: skipOriginMoveIfAlreadySynced && !forceSyncAppKitOrigin,
            forceSyncAppKitOrigin: forceSyncAppKitOrigin
        )
        if canvasExpanded || geometry.didResize {
            canvasView.finalizeDragEdgeExpansionLayout()
            canvasView.flushDisplayIfNeeded()
        }
        return geometry.didMutate || canvasExpanded
    }

    /// 拖拽结束松手或静置时将 AppKit 内部面板原点缓存与底层窗口服务坐标 100% 对齐
    public func reconcileAppKitOriginIfNeeded(baseFrame: CGRect) {
        guard isCurrentlyVisible, !isInteractiveEditing, hasSkyLightPositionOverride else { return }
        _ = applyPanelAndCanvasGeometry(
            baseFrame: baseFrame,
            edgeExpansion: 0,
            keepBufferAllocated: true,
            preferSkyLightDirectMove: false,
            forceSyncAppKitOrigin: true
        )
    }

    /// 即时对齐遮罩坐标（进入编辑态前置同步调用）
    public func syncFrameImmediately(_ frame: CGRect) {
        _ = canvasView.prepareDragEdgeExpansion(0)
        lastTargetBaseSize = frame.size
        hasSkyLightPositionOverride = false
        lastEffectivePanelAppKitOrigin = frame.origin
        if !Self.framesApproximatelyEqual(panel.frame, frame) {
            panel.setFrame(frame, display: false)
        }
        let fullBounds = CGRect(origin: .zero, size: frame.size)
        if !Self.framesApproximatelyEqual(canvasView.frame, fullBounds) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            canvasView.frame = fullBounds
            rootContainerView.layoutSubtreeIfNeeded()
            CATransaction.commit()
        }
        canvasView.finalizeDragEdgeExpansionLayout()
    }

    /// 临时隐藏遮罩（总开关关闭或目标窗口被 100% 压盖时调用）；返回是否实际隐藏了面板
    @discardableResult
    public func hideIfNeeded() -> Bool {
        guard isCurrentlyVisible else { return false }
        isCurrentlyVisible = false
        _ = canvasView.prepareDragEdgeExpansion(0)
        targetPanelAlphaGoal = 1.0
        alphaAnimationGeneration &+= 1
        panelAlphaAnimationDeadline = 0
        isActiveAlphaAnimationBossLock = false
        panel.orderOut(nil)
        return true
    }

    /// 停泊至对象池热备队列：离屏隐藏并取消挂起动画，保留同窗毛玻璃蒙版供瞬时复用
    public func parkForWarmStandby() {
        detachEditorView()
        isCurrentlyVisible = false
        isInPhysicalSandwich = false
        lastAppliedLevel = nil
        targetPanelAlphaGoal = 1.0
        alphaAnimationGeneration &+= 1
        panelAlphaAnimationDeadline = 0
        isActiveAlphaAnimationBossLock = false
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            panel.animator().alphaValue = 1.0
        }
        panel.alphaValue = 1.0
        panel.orderOut(nil)
        canvasView.prepareForSameWindowReuse()
    }

    /// 热备空闲超期时释放大尺寸双缓冲上下文，降低内存占用
    public func releaseIdleBuffersIfNeeded() {
        canvasView.releaseIdleBuffers()
    }

    /// 从热备池取出复用：同窗保留蒙版零重建复用，异窗彻底重置画布杜绝残影
    public func prepareForReuse(targetWindowID: CGWindowID, initialFrame: CGRect) {
        let isSameWindow = (self.targetWindowID == targetWindowID)
        detachEditorView()
        self.targetWindowID = targetWindowID
        isCurrentlyVisible = false
        isInPhysicalSandwich = false
        lastAppliedLevel = nil
        targetPanelAlphaGoal = 1.0
        alphaAnimationGeneration &+= 1
        panelAlphaAnimationDeadline = 0
        isActiveAlphaAnimationBossLock = false
        panel.allowsKeyFocus = false
        panel.ignoresMouseEvents = true
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            panel.animator().alphaValue = 1.0
        }
        panel.alphaValue = 1.0

        let margin = Self.maxDragEdgeExpansion
        let bufferedPanelFrame = initialFrame.insetBy(dx: -margin, dy: -margin)
        let centeredCanvasFrame = CGRect(x: margin, y: margin, width: initialFrame.width, height: initialFrame.height)
        lastTargetBaseSize = initialFrame.size
        hasSkyLightPositionOverride = false
        lastEffectivePanelAppKitOrigin = bufferedPanelFrame.origin
        if isSameWindow {
            canvasView.prepareForSameWindowReuse()
            if !Self.framesApproximatelyEqual(panel.frame, bufferedPanelFrame)
                || !Self.framesApproximatelyEqual(canvasView.frame, centeredCanvasFrame) {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                panel.setFrame(bufferedPanelFrame, display: false)
                canvasView.frame = centeredCanvasFrame
                rootContainerView.layoutSubtreeIfNeeded()
                CATransaction.commit()
            }
        } else {
            canvasView.resetForReuse()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            panel.setFrame(bufferedPanelFrame, display: false)
            canvasView.frame = centeredCanvasFrame
            rootContainerView.needsLayout = true
            rootContainerView.layoutSubtreeIfNeeded()
            CATransaction.commit()
        }
    }

    /// 调整本遮罩相对于另一块受保护窗口遮罩的前后叠放次序
    public func orderAbove(otherOverlayWindowNumber: Int) {
        guard isCurrentlyVisible, otherOverlayWindowNumber > 0 else { return }
        panel.order(.above, relativeTo: otherOverlayWindowNumber)
    }

    // MARK: - 清晰区可视化编辑态接管与防卡死治理

    public func attachEditorView(
        _ editorView: RegionEditorOverlayView,
        onResignKey: @escaping () -> Void
    ) {
        detachEditorView()
        isInteractiveEditing = true

        // 隐藏常规遮罩画布，由清晰区编辑器全权接管外衬与透视清晰窗绘制
        canvasView.isHidden = true

        panel.allowsKeyFocus = true
        panel.ignoresMouseEvents = false
        panel.level = .floating
        lastAppliedLevel = Int(CGWindowLevelForKey(.floatingWindow))

        editorView.frame = rootContainerView.bounds
        editorView.autoresizingMask = [.width, .height]
        rootContainerView.addSubview(editorView)
        mountedEditorView = editorView

        isCurrentlyVisible = true
        panel.alphaValue = 1.0

        // 主动激活本应用并接管键盘焦点，防止按回车保存时误发底层微信草稿
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(editorView)

        // 用户切去其他应用时自动安全退出编辑态，杜绝残留阻塞点击的悬浮层
        onEditorResignKey = onResignKey
        resignKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isInteractiveEditing else { return }
                AppLogger.overlay.info("编辑面板失去焦点，自动安全退出清晰区编辑态")
                self.onEditorResignKey?()
            }
        }

        // 局部键盘拦截：无论当前焦点在画布还是工具条按钮上，Enter/Esc 与方向键微调均稳定生效且不向下透传
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isInteractiveEditing, let editor = self.mountedEditorView else {
                return event
            }
            switch event.keyCode {
            case 36, 76: // Return / Enter
                editor.confirmSave()
                return nil
            case 53: // Escape
                editor.cancelEditing()
                return nil
            case 123, 124, 125, 126: // 方向键（含 Shift 10pt / Option 改宽高）
                editor.handleArrowKeyEvent(event)
                return nil
            default:
                return event
            }
        }
    }

    public func detachEditorView() {
        onEditorResignKey = nil
        if let observer = resignKeyObserver {
            NotificationCenter.default.removeObserver(observer)
            resignKeyObserver = nil
        }
        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
            localKeyMonitor = nil
        }

        mountedEditorView?.removeFromSuperview()
        mountedEditorView = nil
        canvasView.isHidden = false

        guard isInteractiveEditing else { return }
        isInteractiveEditing = false
        isInPhysicalSandwich = false
        panel.allowsKeyFocus = false
        panel.ignoresMouseEvents = true
        lastAppliedLevel = nil
        NSCursor.arrow.set()
    }

    /// 窗口关闭或退出防窥时彻底销毁面板，杜绝僵尸遮罩残留
    public func closeAndCleanup() {
        detachEditorView()
        isCurrentlyVisible = false
        isInPhysicalSandwich = false
        lastAppliedLevel = nil
        targetPanelAlphaGoal = 1.0
        alphaAnimationGeneration &+= 1
        panelAlphaAnimationDeadline = 0
        isActiveAlphaAnimationBossLock = false
        panel.orderOut(nil)
        panel.close()
    }

    // MARK: - 面板透明度过渡与几何辅助

    private func applyPanelAndCanvasGeometry(
        baseFrame: CGRect,
        edgeExpansion: CGFloat,
        keepBufferAllocated: Bool,
        preferSkyLightDirectMove: Bool = false,
        skipOriginMove: Bool = false,
        forceSyncAppKitOrigin: Bool = false
    ) -> (didMutate: Bool, didResize: Bool) {
        lastTargetBaseSize = baseFrame.size
        let desiredMargin: CGFloat = (!isInteractiveEditing && (keepBufferAllocated || edgeExpansion > 0))
            ? Self.maxDragEdgeExpansion
            : 0
        let desiredPanelFrame = baseFrame.insetBy(dx: -desiredMargin, dy: -desiredMargin)
        let desiredCanvasFrame = CGRect(
            x: desiredMargin - edgeExpansion,
            y: desiredMargin - edgeExpansion,
            width: baseFrame.width + edgeExpansion * 2,
            height: baseFrame.height + edgeExpansion * 2
        )

        let samePanelSize = abs(panel.frame.width - desiredPanelFrame.width) < 0.25
            && abs(panel.frame.height - desiredPanelFrame.height) < 0.25
        let currentEffectiveOrigin = hasSkyLightPositionOverride
            ? (lastEffectivePanelAppKitOrigin ?? panel.frame.origin)
            : panel.frame.origin
        let sameEffectiveOrigin = abs(currentEffectiveOrigin.x - desiredPanelFrame.origin.x) < 0.25
            && abs(currentEffectiveOrigin.y - desiredPanelFrame.origin.y) < 0.25
        let sameAppKitOrigin = abs(panel.frame.origin.x - desiredPanelFrame.origin.x) < 0.25
            && abs(panel.frame.origin.y - desiredPanelFrame.origin.y) < 0.25
        let sameCanvasFrame = Self.framesApproximatelyEqual(canvasView.frame, desiredCanvasFrame)

        var didMutate = false
        var didResize = false

        if samePanelSize {
            if !skipOriginMove {
                if preferSkyLightDirectMove && !forceSyncAppKitOrigin {
                    if !sameEffectiveOrigin {
                        let primaryHeight = OcclusionCalculator.primaryScreenHeight()
                        let cgOrigin = CGPoint(
                            x: desiredPanelFrame.origin.x,
                            y: primaryHeight - desiredPanelFrame.maxY
                        )
                        let overlayWID = panel.windowNumber > 0 ? UInt32(panel.windowNumber) : 0
                        if overlayWID > 0
                            && SkyLightWindowBridge.shared.moveOverlayWindow(
                                overlayWindowID: overlayWID,
                                toCGOrigin: cgOrigin
                            ) {
                            hasSkyLightPositionOverride = true
                            lastEffectivePanelAppKitOrigin = desiredPanelFrame.origin
                        } else {
                            panel.setFrameOrigin(desiredPanelFrame.origin)
                            hasSkyLightPositionOverride = false
                            lastEffectivePanelAppKitOrigin = desiredPanelFrame.origin
                            didMutate = true
                        }
                    }
                } else if hasSkyLightPositionOverride || !sameAppKitOrigin {
                    panel.setFrameOrigin(desiredPanelFrame.origin)
                    hasSkyLightPositionOverride = false
                    lastEffectivePanelAppKitOrigin = desiredPanelFrame.origin
                    didMutate = true
                }
            } else if hasSkyLightPositionOverride {
                lastEffectivePanelAppKitOrigin = desiredPanelFrame.origin
            }

            if !sameCanvasFrame {
                didResize = true
                didMutate = true
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                canvasView.frame = desiredCanvasFrame
                rootContainerView.layoutSubtreeIfNeeded()
                CATransaction.commit()
            }
        } else {
            didResize = true
            didMutate = true
            hasSkyLightPositionOverride = false
            lastEffectivePanelAppKitOrigin = desiredPanelFrame.origin
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            panel.setFrame(desiredPanelFrame, display: false)
            canvasView.frame = desiredCanvasFrame
            rootContainerView.layoutSubtreeIfNeeded()
            CATransaction.commit()
        }

        return (didMutate, didResize)
    }

    private func applyPanelAlpha(
        _ targetAlpha: CGFloat,
        duration: TimeInterval,
        isBossLock: Bool,
        now: CFTimeInterval
    ) {
        targetPanelAlphaGoal = targetAlpha
        alphaAnimationGeneration &+= 1
        let expectedGen = alphaAnimationGeneration

        if duration > 0 {
            panelAlphaAnimationDeadline = now + duration + 0.03
            isActiveAlphaAnimationBossLock = isBossLock
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = duration
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = targetAlpha
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self,
                          self.isCurrentlyVisible,
                          self.alphaAnimationGeneration == expectedGen else {
                        return
                    }
                    self.panelAlphaAnimationDeadline = 0
                    self.isActiveAlphaAnimationBossLock = false
                    if abs(self.panel.alphaValue - targetAlpha) > 0.005 {
                        self.panel.alphaValue = targetAlpha
                    }
                }
            })
        } else {
            panelAlphaAnimationDeadline = 0
            isActiveAlphaAnimationBossLock = false
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                panel.animator().alphaValue = targetAlpha
            }
            panel.alphaValue = targetAlpha
        }
    }

    private static func framesApproximatelyEqual(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.origin.x - rhs.origin.x) < 0.25 &&
        abs(lhs.origin.y - rhs.origin.y) < 0.25 &&
        abs(lhs.width - rhs.width) < 0.25 &&
        abs(lhs.height - rhs.height) < 0.25
    }
}
