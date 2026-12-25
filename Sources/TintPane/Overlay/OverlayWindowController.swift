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
}

/// 单个受保护窗口对应的夹层穿透遮罩控制器
/// 负责薄夹层层级对齐、完全被挡自动隐身、平滑过渡动画，以及清晰区编辑态的键鼠隔离治理
@MainActor
public final class OverlayWindowController {
    public let targetWindowID: CGWindowID

    private let panel: PrivacyOverlayPanel
    private let rootContainerView: NSView
    private let canvasView: PrivacyMaskCanvasView
    private weak var mountedEditorView: RegionEditorOverlayView?

    private var isCurrentlyVisible = false
    private var isInteractiveEditing = false
    private var lastAppliedLevel: Int?
    private var isInPhysicalSandwich = false
    private var resignKeyObserver: NSObjectProtocol?
    private var localKeyMonitor: Any?
    private var onEditorResignKey: (() -> Void)?

    /// 当前遮罩面板的系统窗口编号（用于多遮罩相对排序）
    public var overlayWindowNumber: Int { panel.windowNumber }

    public init(targetWindowID: CGWindowID, initialFrame: CGRect) {
        self.targetWindowID = targetWindowID

        let overlayPanel = PrivacyOverlayPanel(
            contentRect: initialFrame,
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

        let root = NSView(frame: CGRect(origin: .zero, size: initialFrame.size))
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.clear.cgColor
        root.autoresizingMask = [.width, .height]

        let canvas = PrivacyMaskCanvasView(frame: root.bounds)
        canvas.autoresizingMask = [.width, .height]
        root.addSubview(canvas)

        overlayPanel.contentView = root

        self.panel = overlayPanel
        self.rootContainerView = root
        self.canvasView = canvas
    }

    /// 同步最新单窗渲染快照；返回值表示本帧是否刚从隐藏态重新显身上屏（供对象池重排同层多遮罩叠放序）
    @discardableResult
    public func apply(snapshot: OverlayRenderSnapshot, needsSandwichReorder: Bool = false) -> Bool {
        let shouldHide = snapshot.phase == .hidden
            || snapshot.frame.width < 1
            || snapshot.frame.height < 1
            || (!isInteractiveEditing && Self.isFullyOccluded(snapshot: snapshot))

        if shouldHide {
            hideIfNeeded()
            return false
        }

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
        }
        isInPhysicalSandwich = wantsSandwich

        // 2. 几何位置与尺寸极速对齐：纯平移走零重绘原点位移，缩放当帧禁用隐式动画并同步提交绘制
        let sameSize = abs(panel.frame.width - snapshot.frame.width) < 0.5
            && abs(panel.frame.height - snapshot.frame.height) < 0.5
        let sameOrigin = abs(panel.frame.origin.x - snapshot.frame.origin.x) < 0.5
            && abs(panel.frame.origin.y - snapshot.frame.origin.y) < 0.5

        var didResize = false
        if sameSize {
            if !sameOrigin {
                panel.setFrameOrigin(snapshot.frame.origin)
            }
        } else {
            didResize = true
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            panel.setFrame(snapshot.frame, display: false)
            CATransaction.commit()
        }

        // 3. 非编辑态下更新底层毛玻璃与上层中性深黑压暗画布（缩放帧当帧同步刷出，消除尺寸滞后一拍）
        if !isInteractiveEditing {
            canvasView.apply(snapshot: snapshot)
            if didResize {
                panel.displayIfNeeded()
            }
        }

        // 4. 控制窗口显隐、物理夹层锚定与透视平滑过渡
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
            if duration > 0 && targetPanelAlpha > 0 {
                panel.alphaValue = 0
                orderPanelIntoPosition()
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = duration
                    panel.animator().alphaValue = targetPanelAlpha
                }
            } else {
                panel.alphaValue = targetPanelAlpha
                orderPanelIntoPosition()
            }
        } else {
            if levelChanged || (wantsSandwich && needsSandwichReorder) {
                orderPanelIntoPosition()
            }
            if abs(panel.alphaValue - targetPanelAlpha) > 0.01 {
                if duration > 0 {
                    NSAnimationContext.runAnimationGroup { context in
                        context.duration = duration
                        panel.animator().alphaValue = targetPanelAlpha
                    }
                } else {
                    panel.alphaValue = targetPanelAlpha
                }
            }
        }

        return becameVisible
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

    /// 纯平移拖拽直通更新：仅移动面板原点，零重绘、零对象分配
    @discardableResult
    public func applyFastOrigin(_ origin: CGPoint) -> Bool {
        guard isCurrentlyVisible, !isInteractiveEditing else { return false }
        let current = panel.frame.origin
        guard abs(current.x - origin.x) >= 0.5 || abs(current.y - origin.y) >= 0.5 else {
            return false
        }
        panel.setFrameOrigin(origin)
        return true
    }

    /// 即时对齐遮罩坐标（进入编辑态前置同步调用）
    public func syncFrameImmediately(_ frame: CGRect) {
        if !Self.framesApproximatelyEqual(panel.frame, frame) {
            panel.setFrame(frame, display: false)
        }
    }

    /// 临时隐藏遮罩（总开关关闭或目标窗口被 100% 压盖时调用）
    public func hideIfNeeded() {
        guard isCurrentlyVisible else { return }
        isCurrentlyVisible = false
        panel.orderOut(nil)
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
        panel.orderOut(nil)
        panel.close()
    }

    // MARK: - 几何辅助判定

    private static func framesApproximatelyEqual(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.origin.x - rhs.origin.x) < 0.5 &&
        abs(lhs.origin.y - rhs.origin.y) < 0.5 &&
        abs(lhs.width - rhs.width) < 0.5 &&
        abs(lhs.height - rhs.height) < 0.5
    }

    /// 判断目标窗口在物理显示器内的实际可见部分是否已被前方实体窗口 100% 覆盖
    /// 先裁剪掉超出屏幕边界的不可见部分（如窗口底边拖出显示器外），避免被全屏工作窗盖死后仍残留空透明遮罩
    private static func isFullyOccluded(snapshot: OverlayRenderSnapshot) -> Bool {
        guard !snapshot.occlusions.isEmpty else { return false }
        let fullBounds = CGRect(origin: .zero, size: snapshot.frame.size)
        let visibleLocalBounds = computeVisibleBoundsOnScreens(for: snapshot.frame) ?? fullBounds
        guard visibleLocalBounds.width >= 1, visibleLocalBounds.height >= 1 else {
            return true
        }
        return snapshot.occlusions.contains { region in
            region.localFrame.insetBy(dx: -1.0, dy: -1.0).contains(visibleLocalBounds)
        }
    }

    /// 计算目标窗口在所有物理显示器区域内的可见局部边界（AppKit 窗口局部坐标）
    private static func computeVisibleBoundsOnScreens(for appKitFrame: CGRect) -> CGRect? {
        var visibleGlobal = CGRect.null
        for screen in NSScreen.screens {
            let overlap = screen.frame.intersection(appKitFrame)
            if !overlap.isNull && overlap.width >= 1 && overlap.height >= 1 {
                visibleGlobal = visibleGlobal.isNull ? overlap : visibleGlobal.union(overlap)
            }
        }
        guard !visibleGlobal.isNull else { return nil }
        return CGRect(
            x: visibleGlobal.minX - appKitFrame.minX,
            y: visibleGlobal.minY - appKitFrame.minY,
            width: visibleGlobal.width,
            height: visibleGlobal.height
        ).standardized
    }
}
