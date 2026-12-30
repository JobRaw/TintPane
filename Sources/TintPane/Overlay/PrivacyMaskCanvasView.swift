import AppKit
import CoreGraphics
import Foundation
import QuartzCore

/// 单个遮罩窗口的双层合成画布
/// 底层为系统原生深色毛玻璃（纯圆角采用九宫格微蒙版、挖洞采用 Retina RGBA 双缓冲蒙版），上层为纯中性深黑压暗层
@MainActor
public final class PrivacyMaskCanvasView: NSView {
    private let blurView = NSVisualEffectView()
    private let dimmingView = DimmingLayerView()

    private struct QuantizedCutout: Equatable {
        let rect: CGRect
        let cornerRadius: Int
    }

    /// 记录上次用于生成毛玻璃蒙版的量化状态键，避免无变化或亚像素抖动时重复重建位图
    private struct BlurMaskCacheKey: Equatable {
        /// 纯圆角无挖洞时启用九宫格微蒙版（与窗口尺寸解耦，缩放全程零重建）
        let isNineSlice: Bool
        let pointWidth: Int
        let pointHeight: Int
        let scalePercent: Int
        let cornerRadius: Int
        let clearRect: CGRect?
        let clearCornerRadius: Int
        let spotlightActive: Bool
        let quantizedSpotlightCenter: CGPoint?
        let spotlightInnerRadius: Int
        let spotlightOuterRadius: Int
        let cutoutOcclusions: [QuantizedCutout]
    }

    private var lastSnapshot: OverlayRenderSnapshot?
    private var lastBlurMaskKey: BlurMaskCacheKey?
    private var lastLaidOutSize: CGSize = .zero
    private var currentEdgeExpansion: CGFloat = 0
    private var blurHideGeneration: UInt64 = 0
    /// 双缓冲交替复用的离屏位图上下文，彻底避开旧 maskImage 仍被引用导致的 CoreGraphics 写时复制全图拷贝
    private var reusableBlurMaskContexts: [CGContext?] = [nil, nil]
    private var reusableBlurMaskSlotIndex: Int = 0
    private var reusableBlurMaskPixelWidth: Int = 0
    private var reusableBlurMaskPixelHeight: Int = 0

    public override var isFlipped: Bool { false }
    public override var isOpaque: Bool { false }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupLayers()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("不支持从归档文件初始化 PrivacyMaskCanvasView")
    }

    private func setupLayers() {
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        // 底层：强制深色外观的系统原生背后毛玻璃视图
        // 选用 .fullScreenUI 纯净模糊材质，规避 macOS 26 下 .hudWindow 在圆角处自带的 1px 高光细弧线残留
        blurView.blendingMode = .behindWindow
        blurView.state = .active
        blurView.material = .fullScreenUI
        blurView.appearance = NSAppearance(named: .darkAqua)
        // 由画布按九宫格/挖洞模式精确控位：挖洞态切档期间锁死毛玻璃在原窗框内，彻底消除全尺寸离屏大图重建
        blurView.autoresizingMask = []
        blurView.frame = bounds
        blurView.isHidden = true
        addSubview(blurView)

        // 上层：纯中性深黑双区压暗与柔边聚光灯绘制层（启用图层托管以支持状态切换平滑淡变）
        dimmingView.wantsLayer = true
        dimmingView.autoresizingMask = [.width, .height]
        dimmingView.frame = bounds
        addSubview(dimmingView)
    }

    public override func layout() {
        super.layout()
        let newSize = bounds.size
        let targetBlurFrame = resolveBlurViewFrame(in: bounds, for: lastSnapshot)
        let sizeChanged = abs(newSize.width - lastLaidOutSize.width) >= 0.25
            || abs(newSize.height - lastLaidOutSize.height) >= 0.25
        let blurFrameChanged = abs(blurView.frame.origin.x - targetBlurFrame.origin.x) >= 0.25
            || abs(blurView.frame.origin.y - targetBlurFrame.origin.y) >= 0.25
            || abs(blurView.frame.width - targetBlurFrame.width) >= 0.25
            || abs(blurView.frame.height - targetBlurFrame.height) >= 0.25
        guard sizeChanged || blurFrameChanged else { return }
        lastLaidOutSize = newSize

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        blurView.frame = targetBlurFrame
        dimmingView.frame = bounds
        CATransaction.commit()

        if sizeChanged {
            dimmingView.handleBoundsSizeChanged()
        }
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        // 跨不同缩放倍率（如 1x 外接屏 ↔ 2x Retina 屏）拖动时立即重建对应倍率毛玻璃蒙版
        if let snapshot = lastSnapshot {
            lastBlurMaskKey = nil
            updateBlurLayer(for: snapshot, animatedDuration: 0)
            dimmingView.forceRefreshDisplay()
        }
    }

    /// 应用最新渲染快照（内置增量比对与平滑透明度过渡，几何尺寸始终即时对齐）
    /// 返回值表示本帧是否实际修改了画布视觉状态
    @discardableResult
    public func apply(snapshot: OverlayRenderSnapshot) -> Bool {
        // 临时透视期间保留当前画布内容与毛玻璃蒙版不变，由外层面板统一线性淡出/淡入，避免三重动画叠加与重复光栅化
        if snapshot.phase == .peeking {
            return false
        }

        let previous = lastSnapshot
        let clampedExpansion = max(0, snapshot.edgeExpansion)
        let expansionChanged = abs(clampedExpansion - currentEdgeExpansion) >= 0.25
        let hasVisualChange = expansionChanged || shouldRedraw(previous: previous, current: snapshot)
        currentEdgeExpansion = clampedExpansion
        dimmingView.setEdgeExpansion(clampedExpansion)
        lastSnapshot = snapshot

        let targetBlurFrame = resolveBlurViewFrame(in: bounds, for: snapshot)
        if abs(blurView.frame.origin.x - targetBlurFrame.origin.x) >= 0.25
            || abs(blurView.frame.origin.y - targetBlurFrame.origin.y) >= 0.25
            || abs(blurView.frame.width - targetBlurFrame.width) >= 0.25
            || abs(blurView.frame.height - targetBlurFrame.height) >= 0.25 {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            blurView.frame = targetBlurFrame
            CATransaction.commit()
        }

        guard hasVisualChange || previous == nil else { return false }

        // 首次出现或热备复用首帧（previous == nil）由外层面板统一淡入，内层画布绝不叠加第二层淡变
        let shouldAnimateTransition = previous != nil && snapshot.transitionDuration > 0 && (
            previous?.blurEnabled != snapshot.blurEnabled ||
            previous?.phase != snapshot.phase ||
            (previous?.clearRegionRect == nil) != (snapshot.clearRegionRect == nil)
        )
        let transitionDuration = shouldAnimateTransition ? snapshot.transitionDuration : 0

        updateBlurLayer(for: snapshot, animatedDuration: transitionDuration)
        dimmingView.apply(snapshot: snapshot, transitionDuration: transitionDuration)
        return true
    }

    /// 拖拽快轨档位切换专用（须在修改画布 frame 前调用）：仅同步四周扩边偏移状态；
    /// 挖洞毛玻璃尺寸始终锁死为原窗大小、零离屏大图重建，由压暗层承接外扩护边并保持清晰区纹丝不动
    @discardableResult
    public func prepareDragEdgeExpansion(_ expansion: CGFloat) -> Bool {
        let clamped = max(0, expansion)
        guard abs(clamped - currentEdgeExpansion) >= 0.25 else {
            return false
        }
        currentEdgeExpansion = clamped
        dimmingView.setEdgeExpansion(clamped)
        return true
    }

    /// 拖拽快轨修改画布尺寸后补齐子视图对齐与脏区标记
    public func finalizeDragEdgeExpansionLayout() {
        let targetBlurFrame = resolveBlurViewFrame(in: bounds, for: lastSnapshot)
        if abs(blurView.frame.origin.x - targetBlurFrame.origin.x) >= 0.25
            || abs(blurView.frame.origin.y - targetBlurFrame.origin.y) >= 0.25
            || abs(blurView.frame.width - targetBlurFrame.width) >= 0.25
            || abs(blurView.frame.height - targetBlurFrame.height) >= 0.25 {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            blurView.frame = targetBlurFrame
            CATransaction.commit()
        }
        if let snapshot = lastSnapshot, snapshot.phase != .peeking {
            updateBlurLayer(for: snapshot, animatedDuration: 0)
            dimmingView.handleBoundsSizeChanged()
        }
    }

    /// 立刻将当前画布布局与脏区同步绘制到位，避免窗口缩放或热备首帧显身落后一帧
    public func flushDisplayIfNeeded() {
        layoutSubtreeIfNeeded()
        dimmingView.flushDisplayIfNeeded()
    }

    /// 停泊热备池或同窗复用前清理挂起动画并重置快照比对基线，保留毛玻璃蒙版实现同窗零重建瞬时复现
    public func prepareForSameWindowReuse() {
        blurHideGeneration &+= 1
        lastSnapshot = nil
        currentEdgeExpansion = 0
        dimmingView.setEdgeExpansion(0)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        blurView.layer?.removeAllAnimations()
        dimmingView.cancelPendingAnimations()
        CATransaction.commit()
    }

    /// 热备池空闲超过阈值时主动释放全尺寸双缓冲离屏上下文与非九宫格大蒙版，保持极低常驻内存
    public func releaseIdleBuffers() {
        if reusableBlurMaskPixelWidth > 0 || reusableBlurMaskPixelHeight > 0 {
            releaseReusableBlurMaskBuffers()
        }
        if let key = lastBlurMaskKey, !key.isNineSlice {
            lastBlurMaskKey = nil
            lastSnapshot = nil
            blurView.maskImage = nil
        }
    }

    /// 跨不同目标窗口复用热备控制器前彻底清空画布缓存、蒙版与离屏上下文，杜绝旧窗残影闪现
    public func resetForReuse() {
        blurHideGeneration &+= 1
        lastSnapshot = nil
        lastBlurMaskKey = nil
        lastLaidOutSize = .zero
        currentEdgeExpansion = 0
        releaseReusableBlurMaskBuffers()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        blurView.layer?.removeAllAnimations()
        blurView.maskImage = nil
        blurView.alphaValue = 0
        blurView.isHidden = true
        dimmingView.resetForReuse()
        CATransaction.commit()
    }

    // MARK: - 增量变更判定

    /// 仅当遮罩未沉入同层物理夹层时才需要在蒙版中手工挖空上层同层窗口；物理夹层态由系统合成器原生裁切，零重绘零延迟
    fileprivate static func effectiveCutoutOcclusions(for snapshot: OverlayRenderSnapshot) -> [OcclusionRegion] {
        guard !snapshot.usesPhysicalSandwich else { return [] }
        return snapshot.occlusions.filter(\.needsMaskCutout)
    }

    private func shouldRedraw(previous: OverlayRenderSnapshot?, current: OverlayRenderSnapshot) -> Bool {
        guard let previous else { return true }
        if previous.phase != current.phase ||
            previous.usesPhysicalSandwich != current.usesPhysicalSandwich ||
            previous.blurEnabled != current.blurEnabled ||
            abs(previous.blurIntensity - current.blurIntensity) > 0.005 ||
            abs(previous.dimOpacity - current.dimOpacity) > 0.005 ||
            abs(previous.cornerRadius - current.cornerRadius) > 0.5 ||
            previous.clearRegionRect != current.clearRegionRect ||
            abs(previous.clearRegionCornerRadius - current.clearRegionCornerRadius) > 0.5 ||
            abs(previous.clearRegionDimOpacity - current.clearRegionDimOpacity) > 0.005 ||
            previous.spotlightActive != current.spotlightActive ||
            abs(previous.spotlightInnerRadius - current.spotlightInnerRadius) > 0.5 ||
            abs(previous.spotlightOuterRadius - current.spotlightOuterRadius) > 0.5 ||
            Self.effectiveCutoutOcclusions(for: previous) != Self.effectiveCutoutOcclusions(for: current) ||
            abs(previous.edgeExpansion - current.edgeExpansion) >= 0.25 ||
            abs(previous.frame.width - current.frame.width) >= 0.25 ||
            abs(previous.frame.height - current.frame.height) >= 0.25 {
            return true
        }

        // 光标聚光灯按 1.5pt 阈值防抖，减少静止微抖重绘
        if current.spotlightActive {
            switch (previous.spotlightCenter, current.spotlightCenter) {
            case (nil, nil):
                return false
            case (let lhs?, let rhs?):
                return hypot(lhs.x - rhs.x, lhs.y - rhs.y) >= 1.5
            default:
                return true
            }
        }
        return false
    }

    // MARK: - 底层原生毛玻璃层（纯圆角九宫格 0.02ms 微蒙版 + 挖洞态 2x Retina 蒙版 + 隐藏期缓存复用）

    private func updateBlurLayer(for snapshot: OverlayRenderSnapshot, animatedDuration: TimeInterval) {
        let wantsBlur = snapshot.blurEnabled && snapshot.blurIntensity > 0.005 && snapshot.phase != .peeking
        guard wantsBlur else {
            if !blurView.isHidden {
                blurHideGeneration &+= 1
                let expectedGeneration = blurHideGeneration
                if animatedDuration > 0 {
                    NSAnimationContext.runAnimationGroup { context in
                        context.duration = animatedDuration
                        blurView.animator().alphaValue = 0
                    } completionHandler: { [weak self] in
                        Task { @MainActor [weak self] in
                            guard let self, self.blurHideGeneration == expectedGeneration else { return }
                            let stillDisabled = (self.lastSnapshot?.blurEnabled == false)
                                || ((self.lastSnapshot?.blurIntensity ?? 0) <= 0.005)
                            if stillDisabled {
                                // 隐藏时保留已有蒙版缓存，下次移出切回失焦毛玻璃零光栅化瞬时复用
                                self.blurView.isHidden = true
                            }
                        }
                    }
                } else {
                    NSAnimationContext.runAnimationGroup { context in
                        context.duration = 0
                        blurView.animator().alphaValue = 0
                    }
                    blurView.isHidden = true
                }
            }
            return
        }

        blurHideGeneration &+= 1
        let targetAlpha = CGFloat(min(max(0, snapshot.blurIntensity), 1))
        let targetBlurFrame = resolveBlurViewFrame(in: bounds, for: snapshot)
        let effectiveSize = (targetBlurFrame.width >= 1 && targetBlurFrame.height >= 1)
            ? targetBlurFrame.size
            : snapshot.frame.size
        let backingScale = resolveBackingScaleFactor(for: snapshot.frame)
        let maskKey = makeBlurMaskKey(for: snapshot, canvasSize: effectiveSize, scale: backingScale)
        if maskKey != lastBlurMaskKey {
            lastBlurMaskKey = maskKey
            if maskKey.isNineSlice {
                // 切入九宫格微蒙版后主动释放全尺寸双缓冲上下文，保持空闲极低内存占用
                releaseReusableBlurMaskBuffers()
                blurView.maskImage = Self.buildNineSliceRoundedMask(
                    cornerRadius: CGFloat(maskKey.cornerRadius),
                    scale: backingScale
                )
            } else {
                blurView.maskImage = renderRetinaSafeBlurMaskWithReusableContext(
                    size: effectiveSize,
                    scale: backingScale,
                    snapshot: snapshot
                )
            }
        }

        if blurView.isHidden {
            blurView.alphaValue = animatedDuration > 0 ? 0 : targetAlpha
            blurView.isHidden = false
        }

        if animatedDuration > 0 {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = animatedDuration
                blurView.animator().alphaValue = targetAlpha
            }
        } else {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                blurView.animator().alphaValue = targetAlpha
            }
        }
    }

    /// 计算毛玻璃视图在画布中的布局：纯圆角九宫格态直接铺满扩边画布（零重绘）；
    /// 含清晰区/聚光灯/上层扣空的挖洞态下始终锁死在原窗口区域，彻底避免拖拽切档重建全尺寸离屏大图
    private func resolveBlurViewFrame(
        in containerBounds: CGRect,
        for snapshot: OverlayRenderSnapshot?
    ) -> CGRect {
        guard currentEdgeExpansion >= 0.25,
              let snapshot else {
            return containerBounds
        }
        let hasCutout = snapshot.clearRegionRect != nil
            || snapshot.spotlightActive
            || !Self.effectiveCutoutOcclusions(for: snapshot).isEmpty
        guard hasCutout else {
            return containerBounds
        }
        let insetX = min(currentEdgeExpansion, max(0, (containerBounds.width - 1) / 2))
        let insetY = min(currentEdgeExpansion, max(0, (containerBounds.height - 1) / 2))
        return CGRect(
            x: insetX,
            y: insetY,
            width: max(1, containerBounds.width - insetX * 2),
            height: max(1, containerBounds.height - insetY * 2)
        )
    }

    private func resolveBackingScaleFactor(for appKitFrame: CGRect) -> CGFloat {
        if let winScale = window?.backingScaleFactor, winScale > 0 {
            return winScale
        }
        let center = CGPoint(x: appKitFrame.midX, y: appKitFrame.midY)
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
            return max(1.0, screen.backingScaleFactor)
        }
        return max(1.0, NSScreen.screens.first?.backingScaleFactor ?? 2.0)
    }

    private func makeBlurMaskKey(
        for snapshot: OverlayRenderSnapshot,
        canvasSize: CGSize,
        scale: CGFloat
    ) -> BlurMaskCacheKey {
        let cutoutOcclusions = Self.effectiveCutoutOcclusions(for: snapshot)
            .map { region in
                let rect = region.localFrame
                return QuantizedCutout(
                    rect: CGRect(
                        x: rect.origin.x.rounded(),
                        y: rect.origin.y.rounded(),
                        width: rect.width.rounded(),
                        height: rect.height.rounded()
                    ),
                    cornerRadius: max(0, Int(region.cornerRadius.rounded()))
                )
            }

        let roundedCorner = max(0, Int(snapshot.cornerRadius.rounded()))
        let minSideForSlice = CGFloat(roundedCorner * 2 + 4)
        // 无清晰区、无聚光灯、无上层普通窗口扣空且尺寸容纳圆角时，走九宫格可拉伸微蒙版（缩放全程零重建）
        let canUseNineSlice = snapshot.clearRegionRect == nil
            && !snapshot.spotlightActive
            && cutoutOcclusions.isEmpty
            && canvasSize.width >= minSideForSlice
            && canvasSize.height >= minSideForSlice

        if canUseNineSlice {
            return BlurMaskCacheKey(
                isNineSlice: true,
                pointWidth: 0,
                pointHeight: 0,
                scalePercent: Int((scale * 100).rounded()),
                cornerRadius: roundedCorner,
                clearRect: nil,
                clearCornerRadius: 0,
                spotlightActive: false,
                quantizedSpotlightCenter: nil,
                spotlightInnerRadius: 0,
                spotlightOuterRadius: 0,
                cutoutOcclusions: []
            )
        }

        let quantizedCenter: CGPoint? = snapshot.spotlightCenter.map { pt in
            CGPoint(x: (pt.x / 1.5).rounded() * 1.5, y: (pt.y / 1.5).rounded() * 1.5)
        }
        let quantizedClear = snapshot.clearRegionRect.map { rect in
            CGRect(
                x: rect.origin.x.rounded(),
                y: rect.origin.y.rounded(),
                width: rect.width.rounded(),
                height: rect.height.rounded()
            )
        }

        return BlurMaskCacheKey(
            isNineSlice: false,
            pointWidth: max(1, Int(ceil(canvasSize.width))),
            pointHeight: max(1, Int(ceil(canvasSize.height))),
            scalePercent: Int((scale * 100).rounded()),
            cornerRadius: roundedCorner,
            clearRect: quantizedClear,
            clearCornerRadius: Int(snapshot.clearRegionCornerRadius.rounded()),
            spotlightActive: snapshot.spotlightActive,
            quantizedSpotlightCenter: snapshot.spotlightActive ? quantizedCenter : nil,
            spotlightInnerRadius: Int(snapshot.spotlightInnerRadius.rounded()),
            spotlightOuterRadius: Int(snapshot.spotlightOuterRadius.rounded()),
            cutoutOcclusions: cutoutOcclusions
        )
    }

    /// 生成严格匹配屏幕 Retina 缩放倍率的九宫格可拉伸微圆角蒙版（耗时约 0.02ms，窗口缩放全程零重建）
    private static func buildNineSliceRoundedMask(
        cornerRadius: CGFloat,
        scale: CGFloat
    ) -> NSImage? {
        guard cornerRadius > 0.5 else { return nil }
        let safeScale = max(1.0, scale)
        let r = cornerRadius
        let side = ceil(r * 2 + 4)
        let pixelSide = max(1, Int(ceil(side * safeScale)))

        guard let ctx = CGContext(
            data: nil,
            width: pixelSide,
            height: pixelSide,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        ctx.scaleBy(x: safeScale, y: safeScale)
        let rect = CGRect(origin: .zero, size: CGSize(width: side, height: side))
        ctx.clear(rect)
        let path = CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1.0))
        ctx.addPath(path)
        ctx.fillPath()

        guard let cgImage = ctx.makeImage() else { return nil }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        rep.size = rect.size
        let image = NSImage(size: rect.size)
        image.addRepresentation(rep)
        let inset = r + 1
        image.capInsets = NSEdgeInsets(top: inset, left: inset, bottom: inset, right: inset)
        image.resizingMode = .stretch
        return image
    }

    private func releaseReusableBlurMaskBuffers() {
        reusableBlurMaskContexts = [nil, nil]
        reusableBlurMaskSlotIndex = 0
        reusableBlurMaskPixelWidth = 0
        reusableBlurMaskPixelHeight = 0
    }

    /// 双缓冲交替复用离屏 CGContext 绘制全尺寸 Retina RGBA 毛玻璃挖洞蒙版
    /// 每一帧写入另一块空闲槽位再切换 maskImage，避免上一帧仍被引用触发写时复制全图拷贝
    private func renderRetinaSafeBlurMaskWithReusableContext(
        size: CGSize,
        scale: CGFloat,
        snapshot: OverlayRenderSnapshot
    ) -> NSImage? {
        guard size.width >= 1, size.height >= 1 else { return nil }
        let safeScale = max(1.0, scale)
        let pixelWidth = max(1, Int(ceil(size.width * safeScale)))
        let pixelHeight = max(1, Int(ceil(size.height * safeScale)))

        if reusableBlurMaskPixelWidth != pixelWidth || reusableBlurMaskPixelHeight != pixelHeight {
            reusableBlurMaskContexts = [nil, nil]
            reusableBlurMaskSlotIndex = 0
            reusableBlurMaskPixelWidth = pixelWidth
            reusableBlurMaskPixelHeight = pixelHeight
        }

        let slot = reusableBlurMaskSlotIndex
        reusableBlurMaskSlotIndex = 1 - slot

        let ctx: CGContext
        if let existing = reusableBlurMaskContexts[slot] {
            ctx = existing
        } else {
            // 使用标准 RGBA 预乘透明 + bytesPerRow: 0 自动内存对齐，100% 满足 NSVisualEffectView.maskImage 底层契约
            guard let created = CGContext(
                data: nil,
                width: pixelWidth,
                height: pixelHeight,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                return nil
            }
            reusableBlurMaskContexts[slot] = created
            ctx = created
        }

        ctx.saveGState()
        ctx.scaleBy(x: safeScale, y: safeScale)
        let rect = CGRect(origin: .zero, size: size)
        ctx.setBlendMode(.copy)
        ctx.clear(rect)
        ctx.setBlendMode(.normal)

        // 1. 外框圆角内填满完全不透明（保留原生毛玻璃）
        let outerRadius = min(CGFloat(snapshot.cornerRadius), rect.width / 2, rect.height / 2)
        let outerPath = CGPath(roundedRect: rect, cornerWidth: outerRadius, cornerHeight: outerRadius, transform: nil)
        ctx.addPath(outerPath)
        ctx.clip()

        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1.0))
        ctx.fill(rect)

        // 2. 清晰区完全挖空，保证打字区字迹 100% 锐利不模糊（挖洞毛玻璃尺寸始终对齐原窗，无需偏移）
        if let clearRect = snapshot.clearRegionRect {
            let clearRadius = min(
                CGFloat(snapshot.clearRegionCornerRadius),
                clearRect.width / 2,
                clearRect.height / 2
            )
            let clearPath = CGPath(roundedRect: clearRect, cornerWidth: clearRadius, cornerHeight: clearRadius, transform: nil)
            ctx.saveGState()
            ctx.setBlendMode(.clear)
            ctx.addPath(clearPath)
            ctx.fillPath()
            ctx.restoreGState()
        }

        // 3. 鼠标跟随柔边聚光灯：利用 destinationOut 按光学缓动停点平滑擦除毛玻璃（仅操作 Alpha 防黑圈）
        if snapshot.spotlightActive, let center = snapshot.spotlightCenter {
            Self.drawFeatheredSpotlightPunch(
                in: ctx,
                center: center,
                innerRadius: CGFloat(snapshot.spotlightInnerRadius),
                outerRadius: CGFloat(snapshot.spotlightOuterRadius)
            )
        }

        // 4. 仅在非物理夹层态下对上层同层窗口按完整局部矩形 + 圆角路径挖空（物理夹层态由系统原生硬件裁切，无需挖洞）
        let cutoutRegions = Self.effectiveCutoutOcclusions(for: snapshot)
        if !cutoutRegions.isEmpty {
            ctx.saveGState()
            ctx.setBlendMode(.clear)
            for region in cutoutRegions {
                let r = min(
                    CGFloat(region.cornerRadius),
                    region.localFrame.width / 2,
                    region.localFrame.height / 2
                )
                let path = CGPath(roundedRect: region.localFrame, cornerWidth: r, cornerHeight: r, transform: nil)
                ctx.addPath(path)
                ctx.fillPath()
            }
            ctx.restoreGState()
        }

        ctx.restoreGState()

        guard let cgImage = ctx.makeImage() else { return nil }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        rep.size = size
        let image = NSImage(size: size)
        image.addRepresentation(rep)
        return image
    }

    /// 统一的柔边光学透镜径向擦除绘制（毛玻璃蒙版与压暗层共用，确保双层羽化曲线完全同步）
    fileprivate static func drawFeatheredSpotlightPunch(
        in ctx: CGContext,
        center: CGPoint,
        innerRadius: CGFloat,
        outerRadius: CGFloat
    ) {
        let safeInner = max(0, innerRadius)
        let safeOuter = max(safeInner + 12, outerRadius)

        // 始终保持纯白 RGB 仅衰减 Alpha，彻底规避半透明边界发灰发黑
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let colors: [CGColor] = [
            CGColor(red: 1, green: 1, blue: 1, alpha: 1.0),
            CGColor(red: 1, green: 1, blue: 1, alpha: 0.72),
            CGColor(red: 1, green: 1, blue: 1, alpha: 0.24),
            CGColor(red: 1, green: 1, blue: 1, alpha: 0.0)
        ]
        let locations: [CGFloat] = [0.0, 0.35, 0.72, 1.0]

        guard let gradient = CGGradient(
            colorsSpace: colorSpace,
            colors: colors as CFArray,
            locations: locations
        ) else {
            return
        }

        ctx.saveGState()
        ctx.setBlendMode(.destinationOut)
        ctx.drawRadialGradient(
            gradient,
            startCenter: center,
            startRadius: safeInner,
            endCenter: center,
            endRadius: safeOuter,
            options: [.drawsBeforeStartLocation]
        )
        ctx.restoreGState()
    }
}

/// 上层中性深黑双区压暗绘制视图
/// 纯圆角均匀压暗态直出硬件 GPU 圆角纯色层（缩放零 CPU 重绘），含清晰区/聚光灯/上层扣空时自动切入精确矢量裁剪绘制
@MainActor
private final class DimmingLayerView: NSView {
    private var snapshot: OverlayRenderSnapshot?
    private var usesDirectLayerFill: Bool = false
    private var edgeExpansion: CGFloat = 0

    override var isFlipped: Bool { false }
    override var isOpaque: Bool { false }

    func setEdgeExpansion(_ expansion: CGFloat) {
        edgeExpansion = max(0, expansion)
    }

    func apply(snapshot: OverlayRenderSnapshot, transitionDuration: TimeInterval) {
        self.snapshot = snapshot
        let canUseDirectLayer = snapshot.phase != .peeking
            && snapshot.phase != .hidden
            && snapshot.clearRegionRect == nil
            && !snapshot.spotlightActive
            && PrivacyMaskCanvasView.effectiveCutoutOcclusions(for: snapshot).isEmpty

        if canUseDirectLayer, let layer {
            let wasDirect = usesDirectLayerFill
            usesDirectLayerFill = true
            needsDisplay = false
            let targetAlpha = snapshot.dimOpacity > 0.001 ? CGFloat(snapshot.dimOpacity) : 0
            let targetColor = CGColor(red: 0, green: 0, blue: 0, alpha: targetAlpha)
            let clampedRadius = min(
                CGFloat(snapshot.cornerRadius),
                max(0, bounds.width / 2),
                max(0, bounds.height / 2)
            )

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if !wasDirect {
                // 从自定义绘制切入硬件纯色层时同步清空旧位图缓冲，避免旧 contents 与新 backgroundColor 单帧叠加变黑
                layer.contents = nil
            }
            layer.cornerCurve = .circular
            layer.cornerRadius = clampedRadius
            layer.masksToBounds = true
            if transitionDuration > 0 {
                if wasDirect {
                    let anim = CABasicAnimation(keyPath: "backgroundColor")
                    anim.fromValue = layer.presentation()?.backgroundColor ?? layer.backgroundColor
                    anim.toValue = targetColor
                    anim.duration = transitionDuration
                    anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    layer.add(anim, forKey: "tintpane.bgFade")
                } else {
                    layer.removeAnimation(forKey: "tintpane.bgFade")
                    let fade = CATransition()
                    fade.type = .fade
                    fade.duration = transitionDuration
                    fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    layer.add(fade, forKey: "tintpane.phaseFade")
                }
            } else {
                layer.removeAnimation(forKey: "tintpane.bgFade")
                layer.removeAnimation(forKey: "tintpane.phaseFade")
            }
            layer.backgroundColor = targetColor
            CATransaction.commit()
            return
        }

        let wasDirect = usesDirectLayerFill
        usesDirectLayerFill = false
        if let layer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.removeAnimation(forKey: "tintpane.bgFade")
            layer.backgroundColor = NSColor.clear.cgColor
            layer.cornerRadius = 0
            layer.masksToBounds = false
            CATransaction.commit()

            if transitionDuration > 0 {
                let fade = CATransition()
                fade.type = .fade
                fade.duration = transitionDuration
                fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                layer.add(fade, forKey: "tintpane.phaseFade")
            } else if wasDirect {
                layer.removeAnimation(forKey: "tintpane.phaseFade")
            }
        }
        needsDisplay = true
    }

    func handleBoundsSizeChanged() {
        if usesDirectLayerFill {
            guard let snapshot, let layer else { return }
            let clampedRadius = min(
                CGFloat(snapshot.cornerRadius),
                max(0, bounds.width / 2),
                max(0, bounds.height / 2)
            )
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.cornerRadius = clampedRadius
            CATransaction.commit()
        } else {
            needsDisplay = true
        }
    }

    func forceRefreshDisplay() {
        if usesDirectLayerFill {
            handleBoundsSizeChanged()
        } else {
            needsDisplay = true
        }
    }

    func flushDisplayIfNeeded() {
        if !usesDirectLayerFill {
            displayIfNeeded()
        }
    }

    func cancelPendingAnimations() {
        layer?.removeAnimation(forKey: "tintpane.bgFade")
        layer?.removeAnimation(forKey: "tintpane.phaseFade")
    }

    func resetForReuse() {
        snapshot = nil
        usesDirectLayerFill = false
        edgeExpansion = 0
        needsDisplay = false
        if let layer {
            layer.removeAllAnimations()
            layer.contents = nil
            layer.backgroundColor = NSColor.clear.cgColor
            layer.cornerRadius = 0
            layer.masksToBounds = false
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)

        guard !usesDirectLayerFill,
              let snapshot,
              snapshot.phase != .peeking,
              snapshot.phase != .hidden else {
            return
        }

        let outerRadius = min(CGFloat(snapshot.cornerRadius), bounds.width / 2, bounds.height / 2)
        let outerPath = CGPath(roundedRect: bounds, cornerWidth: outerRadius, cornerHeight: outerRadius, transform: nil)

        ctx.saveGState()
        ctx.addPath(outerPath)
        ctx.clip()

        // 1. 填充纯中性深黑主防窥压暗膜（若开启挖洞毛玻璃且暗度很低，外扩防漏护边自动补齐遮蔽浓度防漏白）
        let expand = edgeExpansion
        let hasExpansion = expand >= 0.25
        let baseDimAlpha = snapshot.dimOpacity > 0.001 ? CGFloat(snapshot.dimOpacity) : 0
        let outerGuardAlpha: CGFloat = (hasExpansion && snapshot.blurEnabled && snapshot.blurIntensity > 0.005)
            ? max(baseDimAlpha, CGFloat(min(1.0, snapshot.blurIntensity * 0.65)))
            : baseDimAlpha

        if outerGuardAlpha > 0.001 {
            if hasExpansion && abs(outerGuardAlpha - baseDimAlpha) > 0.01 {
                ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: outerGuardAlpha))
                ctx.fill(bounds)
                let innerRect = CGRect(
                    x: expand,
                    y: expand,
                    width: max(0, bounds.width - expand * 2),
                    height: max(0, bounds.height - expand * 2)
                )
                if innerRect.width > 0 && innerRect.height > 0 {
                    ctx.saveGState()
                    ctx.setBlendMode(.copy)
                    ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: baseDimAlpha))
                    ctx.fill(innerRect)
                    ctx.restoreGState()
                }
            } else if baseDimAlpha > 0.001 {
                ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: baseDimAlpha))
                ctx.fill(bounds)
            }
        }

        // 2. 清晰区使用 .copy 直接替换为独立暗度（四周扩边时同步正向平移局部坐标，保持在屏幕中绝对对齐）
        if let rawClearRect = snapshot.clearRegionRect {
            let clearRect = rawClearRect.offsetBy(dx: expand, dy: expand)
            let clearRadius = min(
                CGFloat(snapshot.clearRegionCornerRadius),
                clearRect.width / 2,
                clearRect.height / 2
            )
            let clearPath = CGPath(roundedRect: clearRect, cornerWidth: clearRadius, cornerHeight: clearRadius, transform: nil)
            ctx.saveGState()
            ctx.addPath(clearPath)
            ctx.clip()
            ctx.setBlendMode(.copy)
            ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: CGFloat(snapshot.clearRegionDimOpacity)))
            ctx.fill(clearRect)
            ctx.restoreGState()
        }

        // 3. 鼠标跟随柔边聚光灯：平滑擦除光标周围压暗膜
        if snapshot.spotlightActive, let rawCenter = snapshot.spotlightCenter {
            let center = CGPoint(x: rawCenter.x + expand, y: rawCenter.y + expand)
            PrivacyMaskCanvasView.drawFeatheredSpotlightPunch(
                in: ctx,
                center: center,
                innerRadius: CGFloat(snapshot.spotlightInnerRadius),
                outerRadius: CGFloat(snapshot.spotlightOuterRadius)
            )
        }

        // 4. 仅在非物理夹层态下对上层同层窗口按完整局部矩形 + 圆角路径挖空（物理夹层态直接跳过）
        let cutoutRegions = PrivacyMaskCanvasView.effectiveCutoutOcclusions(for: snapshot)
        if !cutoutRegions.isEmpty {
            ctx.saveGState()
            ctx.setBlendMode(.clear)
            for region in cutoutRegions {
                let shiftedFrame = region.localFrame.offsetBy(dx: expand, dy: expand)
                let r = min(
                    CGFloat(region.cornerRadius),
                    shiftedFrame.width / 2,
                    shiftedFrame.height / 2
                )
                let path = CGPath(roundedRect: shiftedFrame, cornerWidth: r, cornerHeight: r, transform: nil)
                ctx.addPath(path)
                ctx.fillPath()
            }
            ctx.restoreGState()
        }

        ctx.restoreGState()
    }
}
