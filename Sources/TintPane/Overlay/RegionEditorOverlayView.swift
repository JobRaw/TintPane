import AppKit
import CoreGraphics
import Foundation

/// 清晰区可视化 8 控点拖拽编辑器视图（纯 AppKit 实现，与窗口左下角局部坐标系完全一致）
/// 支持：已有区域微调、框外暗区直接重画、四边/八控点缩放、方向键 1pt/10pt 微调以及自适应防越界悬浮工具条
@MainActor
public final class RegionEditorOverlayView: NSView {
    private enum DragOperation {
        case topLeft
        case top
        case topRight
        case right
        case bottomRight
        case bottom
        case bottomLeft
        case left
        case move(startPoint: CGPoint, initialRect: CGRect)
        case drawNew(anchorPoint: CGPoint)
    }

    private static let minExtent = ClearRegionAnchor.minimumEffectiveExtent
    private static let handleVisualRadius: CGFloat = 5.5
    private static let handleHitRadius: CGFloat = 11.0
    private static let edgeHitTolerance: CGFloat = 6.0

    private var selectionRect: CGRect
    private var horizontalMode: HorizontalAnchorMode
    private var verticalMode: VerticalAnchorMode
    private var userLockedAnchorMode = false
    private let clearCornerRadius: Double
    private let windowCornerRadius: CGFloat
    private let hasBuiltInPreset: Bool

    private var activeDrag: DragOperation?
    private var trackingArea: NSTrackingArea?

    // 回调闭包
    private let onSave: (ClearRegionAnchor) -> Void
    private let onClear: () -> Void
    private let onCancel: () -> Void
    private let onResetPreset: ((CGSize) -> (CGRect, ClearRegionAnchor)?)?

    // 悬浮操作工具条控件
    private let toolbarContainer = NSVisualEffectView()
    private let sizeLabel = NSTextField(labelWithString: "")
    private let horizontalAnchorButton = NSButton(title: "", target: nil, action: nil)
    private let verticalAnchorButton = NSButton(title: "", target: nil, action: nil)
    private let resetPresetButton = NSButton(title: "微信预设", target: nil, action: nil)
    private let clearButton = NSButton(title: "清除", target: nil, action: nil)
    private let cancelButton = NSButton(title: "取消", target: nil, action: nil)
    private let saveButton = NSButton(title: "保存", target: nil, action: nil)

    public override var isFlipped: Bool { false }
    public override var isOpaque: Bool { false }
    public override var acceptsFirstResponder: Bool { true }

    public init(
        frame: CGRect,
        initialRect: CGRect,
        initialAnchor: ClearRegionAnchor?,
        windowCornerRadius: CGFloat,
        hasBuiltInPreset: Bool,
        onSave: @escaping (ClearRegionAnchor) -> Void,
        onClear: @escaping () -> Void,
        onCancel: @escaping () -> Void,
        onResetPreset: ((CGSize) -> (CGRect, ClearRegionAnchor)?)? = nil
    ) {
        let clampedRect = Self.clampRect(initialRect, within: CGRect(origin: .zero, size: frame.size))
        self.selectionRect = clampedRect
        self.clearCornerRadius = initialAnchor?.cornerRadius ?? 8
        self.windowCornerRadius = windowCornerRadius
        self.hasBuiltInPreset = hasBuiltInPreset
        self.onSave = onSave
        self.onClear = onClear
        self.onCancel = onCancel
        self.onResetPreset = onResetPreset

        if let initialAnchor {
            self.horizontalMode = initialAnchor.horizontalMode
            self.verticalMode = initialAnchor.verticalMode
        } else {
            let smart = ClearRegionAnchor.makeSmartAnchor(from: clampedRect, in: frame.size)
            self.horizontalMode = smart.horizontalMode
            self.verticalMode = smart.verticalMode
        }

        super.init(frame: frame)
        setupToolbar()
        refreshToolbarState()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("不支持从归档文件初始化 RegionEditorOverlayView")
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    public override func layout() {
        super.layout()
        selectionRect = Self.clampRect(selectionRect, within: bounds)
        layoutToolbar()
        needsDisplay = true
    }

    // MARK: - 公开保存与取消入口（供外层按键拦截器直接触发）

    public func confirmSave() {
        let anchor = buildCurrentAnchor()
        onSave(anchor)
    }

    public func cancelEditing() {
        onCancel()
    }

    /// 处理方向键微调（由局部按键拦截器直达调用，避免点完工具条按钮后方向键失灵）
    public func handleArrowKeyEvent(_ event: NSEvent) {
        let step: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
        let resizeWithOption = event.modifierFlags.contains(.option)
        switch event.keyCode {
        case 123: // 左方向键
            adjustSelection(dx: resizeWithOption ? 0 : -step, dy: 0, dw: resizeWithOption ? -step : 0, dh: 0)
        case 124: // 右方向键
            adjustSelection(dx: resizeWithOption ? 0 : step, dy: 0, dw: resizeWithOption ? step : 0, dh: 0)
        case 125: // 下方向键
            adjustSelection(dx: 0, dy: resizeWithOption ? 0 : -step, dw: 0, dh: resizeWithOption ? -step : 0)
        case 126: // 上方向键
            adjustSelection(dx: 0, dy: resizeWithOption ? 0 : step, dw: 0, dh: resizeWithOption ? step : 0)
        default:
            break
        }
    }

    // MARK: - 悬浮工具条构建与防越界停靠

    private func setupToolbar() {
        toolbarContainer.blendingMode = .withinWindow
        toolbarContainer.material = .hudWindow
        toolbarContainer.state = .active
        toolbarContainer.appearance = NSAppearance(named: .darkAqua)
        toolbarContainer.wantsLayer = true
        toolbarContainer.layer?.cornerRadius = 10
        toolbarContainer.layer?.masksToBounds = true
        toolbarContainer.layer?.borderWidth = 1
        toolbarContainer.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor

        sizeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        sizeLabel.textColor = NSColor.white.withAlphaComponent(0.92)

        configureAnchorButton(horizontalAnchorButton, action: #selector(cycleHorizontalAnchor))
        configureAnchorButton(verticalAnchorButton, action: #selector(cycleVerticalAnchor))

        configureActionButton(resetPresetButton, style: .rounded, action: #selector(handleResetPreset))
        resetPresetButton.isHidden = !hasBuiltInPreset

        configureActionButton(clearButton, style: .rounded, action: #selector(handleClear))
        configureActionButton(cancelButton, style: .rounded, action: #selector(handleCancel))
        configureActionButton(saveButton, style: .rounded, action: #selector(handleSave))
        saveButton.keyEquivalent = "\r"
        saveButton.bezelColor = .controlAccentColor

        let topRow = NSStackView(views: [sizeLabel, horizontalAnchorButton, verticalAnchorButton])
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.spacing = 6

        var bottomViews: [NSView] = []
        if hasBuiltInPreset {
            bottomViews.append(resetPresetButton)
        }
        bottomViews.append(contentsOf: [clearButton, cancelButton, saveButton])
        let bottomRow = NSStackView(views: bottomViews)
        bottomRow.orientation = .horizontal
        bottomRow.alignment = .centerY
        bottomRow.spacing = 6

        let mainStack = NSStackView(views: [topRow, bottomRow])
        mainStack.orientation = .vertical
        mainStack.alignment = .centerX
        mainStack.spacing = 6
        mainStack.translatesAutoresizingMaskIntoConstraints = false

        toolbarContainer.addSubview(mainStack)
        NSLayoutConstraint.activate([
            mainStack.leadingAnchor.constraint(equalTo: toolbarContainer.leadingAnchor, constant: 10),
            mainStack.trailingAnchor.constraint(equalTo: toolbarContainer.trailingAnchor, constant: -10),
            mainStack.topAnchor.constraint(equalTo: toolbarContainer.topAnchor, constant: 8),
            mainStack.bottomAnchor.constraint(equalTo: toolbarContainer.bottomAnchor, constant: -8)
        ])

        addSubview(toolbarContainer)
    }

    private func configureAnchorButton(_ button: NSButton, action: Selector) {
        button.target = self
        button.action = action
        button.bezelStyle = .inline
        button.controlSize = .small
        button.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        button.toolTip = "点击切换窗口缩放时该方向的吸附规则"
    }

    private func configureActionButton(_ button: NSButton, style: NSButton.BezelStyle, action: Selector) {
        button.target = self
        button.action = action
        button.bezelStyle = style
        button.controlSize = .small
        button.font = NSFont.systemFont(ofSize: 11, weight: .medium)
    }

    private func refreshToolbarState() {
        let widthInt = Int(selectionRect.width.rounded())
        let heightInt = Int(selectionRect.height.rounded())
        sizeLabel.stringValue = "\(widthInt) × \(heightInt)"
        horizontalAnchorButton.title = "水平: \(shortHorizontalTitle(horizontalMode))"
        verticalAnchorButton.title = "垂直: \(shortVerticalTitle(verticalMode))"
        layoutToolbar()
    }

    private func layoutToolbar() {
        toolbarContainer.layoutSubtreeIfNeeded()
        let fitted = toolbarContainer.fittingSize
        let maxW = max(180, bounds.width - 16)
        let toolbarWidth = min(max(fitted.width, 280), maxW)
        let toolbarHeight = max(fitted.height, 60)

        let gap: CGFloat = 10
        let edgeMargin: CGFloat = 8

        // 垂直智能停靠：优先框外下方 → 空间不够翻到框外上方 → 上下都不够内嵌至选框顶部内侧
        let y: CGFloat
        if selectionRect.minY - gap - toolbarHeight >= edgeMargin {
            y = selectionRect.minY - gap - toolbarHeight
        } else if selectionRect.maxY + gap + toolbarHeight <= bounds.height - edgeMargin {
            y = selectionRect.maxY + gap
        } else {
            let insideTop = selectionRect.maxY - gap - toolbarHeight
            y = min(max(edgeMargin, insideTop), max(edgeMargin, bounds.height - edgeMargin - toolbarHeight))
        }

        // 水平居中对齐选框，同时确保永不越过窗口左右边界
        let desiredX = selectionRect.midX - toolbarWidth / 2
        let clampedX = min(max(edgeMargin, desiredX), max(edgeMargin, bounds.width - edgeMargin - toolbarWidth))

        toolbarContainer.frame = CGRect(x: clampedX, y: y, width: toolbarWidth, height: toolbarHeight)
    }

    private func shortHorizontalTitle(_ mode: HorizontalAnchorMode) -> String {
        switch mode {
        case .pinnedLeftRight: return "左右自适应"
        case .pinnedLeftWidth: return "靠左定宽"
        case .pinnedRightWidth: return "靠右定宽"
        }
    }

    private func shortVerticalTitle(_ mode: VerticalAnchorMode) -> String {
        switch mode {
        case .pinnedBottomHeight: return "靠底定高"
        case .pinnedTopBottom: return "上下自适应"
        case .pinnedTopHeight: return "靠顶定高"
        }
    }

    // MARK: - 按钮响应

    @objc private func cycleHorizontalAnchor() {
        let all = HorizontalAnchorMode.allCases
        if let idx = all.firstIndex(of: horizontalMode) {
            horizontalMode = all[(idx + 1) % all.count]
            userLockedAnchorMode = true
            refreshToolbarState()
            needsDisplay = true
        }
    }

    @objc private func cycleVerticalAnchor() {
        let all = VerticalAnchorMode.allCases
        if let idx = all.firstIndex(of: verticalMode) {
            verticalMode = all[(idx + 1) % all.count]
            userLockedAnchorMode = true
            refreshToolbarState()
            needsDisplay = true
        }
    }

    @objc private func handleResetPreset() {
        guard let (presetRect, presetAnchor) = onResetPreset?(bounds.size) else { return }
        selectionRect = Self.clampRect(presetRect, within: bounds)
        horizontalMode = presetAnchor.horizontalMode
        verticalMode = presetAnchor.verticalMode
        userLockedAnchorMode = false
        refreshToolbarState()
        needsDisplay = true
    }

    @objc private func handleClear() {
        onClear()
    }

    @objc private func handleCancel() {
        onCancel()
    }

    @objc private func handleSave() {
        confirmSave()
    }

    // MARK: - 绘制外衬、清晰透视框、锚定引导虚线与 8 控点

    public override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)

        let outerRadius = min(windowCornerRadius, bounds.width / 2, bounds.height / 2)
        let outerPath = CGPath(roundedRect: bounds, cornerWidth: outerRadius, cornerHeight: outerRadius, transform: nil)

        ctx.saveGState()
        ctx.addPath(outerPath)
        ctx.clip()

        // 1. 柔和半透明暗衬，衬托清晰框边界同时看清整个应用布局
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.54))
        ctx.fill(bounds)

        // 2. 选框内部彻底挖透，100% 清晰露出底层微信输入框或网页时间线
        let clearRadius = min(CGFloat(clearCornerRadius), selectionRect.width / 2, selectionRect.height / 2)
        let selectionPath = CGPath(
            roundedRect: selectionRect,
            cornerWidth: clearRadius,
            cornerHeight: clearRadius,
            transform: nil
        )
        ctx.saveGState()
        ctx.setBlendMode(.clear)
        ctx.addPath(selectionPath)
        ctx.fillPath()
        ctx.restoreGState()

        // 3. 锚定边缘虚线指引：直觉化展示窗口缩放时清晰区紧贴的窗口边
        drawAnchorGuides(in: ctx)

        // 4. 冰蓝色清晰框描边
        ctx.setStrokeColor(CGColor(red: 0.35, green: 0.78, blue: 0.98, alpha: 0.96))
        ctx.setLineWidth(2.0)
        ctx.addPath(selectionPath)
        ctx.strokePath()

        // 5. 绘制 8 个白色带蓝边圆点控点
        drawHandles(in: ctx)

        // 6. 顶部轻提示条（极简操作指引，避免用户摸索快捷键）
        drawTopHintBadge()

        ctx.restoreGState()
    }

    private func drawAnchorGuides(in ctx: CGContext) {
        ctx.saveGState()
        ctx.setStrokeColor(CGColor(red: 0.35, green: 0.78, blue: 0.98, alpha: 0.55))
        ctx.setLineWidth(1.0)
        ctx.setLineDash(phase: 0, lengths: [4, 4])

        // 水平吸附引导线
        let midY = selectionRect.midY
        if horizontalMode == .pinnedLeftRight || horizontalMode == .pinnedLeftWidth {
            ctx.move(to: CGPoint(x: 0, y: midY))
            ctx.addLine(to: CGPoint(x: selectionRect.minX, y: midY))
        }
        if horizontalMode == .pinnedLeftRight || horizontalMode == .pinnedRightWidth {
            ctx.move(to: CGPoint(x: selectionRect.maxX, y: midY))
            ctx.addLine(to: CGPoint(x: bounds.width, y: midY))
        }

        // 垂直吸附引导线
        let midX = selectionRect.midX
        if verticalMode == .pinnedBottomHeight || verticalMode == .pinnedTopBottom {
            ctx.move(to: CGPoint(x: midX, y: 0))
            ctx.addLine(to: CGPoint(x: midX, y: selectionRect.minY))
        }
        if verticalMode == .pinnedTopHeight || verticalMode == .pinnedTopBottom {
            ctx.move(to: CGPoint(x: midX, y: selectionRect.maxY))
            ctx.addLine(to: CGPoint(x: midX, y: bounds.height))
        }

        ctx.strokePath()
        ctx.restoreGState()
    }

    private func drawHandles(in ctx: CGContext) {
        let r = Self.handleVisualRadius
        for point in handlePoints(for: selectionRect).values {
            let dotRect = CGRect(x: point.x - r, y: point.y - r, width: r * 2, height: r * 2)
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            ctx.fillEllipse(in: dotRect)
            ctx.setStrokeColor(CGColor(red: 0.16, green: 0.58, blue: 0.88, alpha: 1))
            ctx.setLineWidth(1.5)
            ctx.strokeEllipse(in: dotRect)
        }
    }

    private func drawTopHintBadge() {
        let rawText: String
        if bounds.width >= 470 {
            rawText = "拖动四边调整清晰区 · 暗区拖拽可重画 · 方向键微调 · Enter 保存 / Esc 取消"
        } else if bounds.width >= 310 {
            rawText = "拖四边调整 · 暗区重画 · Enter 保存 / Esc 取消"
        } else {
            rawText = "Enter 保存 · Esc 取消"
        }
        let text = rawText as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.92)
        ]
        let textSize = text.size(withAttributes: attrs)
        let padX: CGFloat = 12
        let padY: CGFloat = 5
        let badgeWidth = min(textSize.width + padX * 2, bounds.width - 20)
        let badgeHeight = textSize.height + padY * 2
        let badgeRect = CGRect(
            x: (bounds.width - badgeWidth) / 2,
            y: bounds.height - badgeHeight - 12,
            width: badgeWidth,
            height: badgeHeight
        )
        // 若顶部提示与悬浮工具条重叠则自动隐藏提示，避免遮挡按钮
        guard !badgeRect.intersects(toolbarContainer.frame.insetBy(dx: -4, dy: -4)) else { return }

        let bgPath = NSBezierPath(roundedRect: badgeRect, xRadius: badgeHeight / 2, yRadius: badgeHeight / 2)
        NSColor.black.withAlphaComponent(0.68).setFill()
        bgPath.fill()

        let textRect = CGRect(
            x: badgeRect.minX + padX,
            y: badgeRect.minY + padY,
            width: badgeRect.width - padX * 2,
            height: textSize.height
        )
        text.draw(in: textRect, withAttributes: attrs)
    }

    // MARK: - 双模式鼠标交互（8 控点 + 平移 + 框外重画）

    public override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if toolbarContainer.frame.contains(point) {
            NSCursor.arrow.set()
            return
        }
        updateCursor(for: hitTestOperation(at: point))
    }

    public override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard !toolbarContainer.frame.contains(point) else {
            super.mouseDown(with: event)
            return
        }

        window?.makeFirstResponder(self)
        let op = hitTestOperation(at: point)
        activeDrag = op
        if case .move = op {
            NSCursor.closedHand.set()
        } else if case .drawNew = op {
            NSCursor.crosshair.set()
        } else {
            updateCursor(for: op)
        }
    }

    public override func mouseDragged(with event: NSEvent) {
        guard let op = activeDrag else { return }
        let rawPoint = convert(event.locationInWindow, from: nil)
        let point = CGPoint(
            x: min(max(0, rawPoint.x), bounds.width),
            y: min(max(0, rawPoint.y), bounds.height)
        )

        var rect = selectionRect
        switch op {
        case .move(let startPoint, let initialRect):
            let dx = point.x - startPoint.x
            let dy = point.y - startPoint.y
            let maxX = max(0, bounds.width - initialRect.width)
            let maxY = max(0, bounds.height - initialRect.height)
            rect = CGRect(
                x: min(max(0, initialRect.origin.x + dx), maxX),
                y: min(max(0, initialRect.origin.y + dy), maxY),
                width: initialRect.width,
                height: initialRect.height
            )

        case .drawNew(let anchor):
            let width = max(Self.minExtent, abs(point.x - anchor.x))
            let height = max(Self.minExtent, abs(point.y - anchor.y))
            // 按拖拽方向固定锚点边，避免反向拖动不足最小边长时起点跳动
            let originX = (point.x >= anchor.x) ? anchor.x : (anchor.x - width)
            let originY = (point.y >= anchor.y) ? anchor.y : (anchor.y - height)
            rect = Self.clampRect(CGRect(x: originX, y: originY, width: width, height: height), within: bounds)

        case .left:
            let newMinX = min(point.x, rect.maxX - Self.minExtent)
            rect = CGRect(x: newMinX, y: rect.minY, width: rect.maxX - newMinX, height: rect.height)

        case .right:
            let newMaxX = max(point.x, rect.minX + Self.minExtent)
            rect = CGRect(x: rect.minX, y: rect.minY, width: newMaxX - rect.minX, height: rect.height)

        case .bottom:
            let newMinY = min(point.y, rect.maxY - Self.minExtent)
            rect = CGRect(x: rect.minX, y: newMinY, width: rect.width, height: rect.maxY - newMinY)

        case .top:
            let newMaxY = max(point.y, rect.minY + Self.minExtent)
            rect = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: newMaxY - rect.minY)

        case .topLeft:
            let newMinX = min(point.x, rect.maxX - Self.minExtent)
            let newMaxY = max(point.y, rect.minY + Self.minExtent)
            rect = CGRect(x: newMinX, y: rect.minY, width: rect.maxX - newMinX, height: newMaxY - rect.minY)

        case .topRight:
            let newMaxX = max(point.x, rect.minX + Self.minExtent)
            let newMaxY = max(point.y, rect.minY + Self.minExtent)
            rect = CGRect(x: rect.minX, y: rect.minY, width: newMaxX - rect.minX, height: newMaxY - rect.minY)

        case .bottomLeft:
            let newMinX = min(point.x, rect.maxX - Self.minExtent)
            let newMinY = min(point.y, rect.maxY - Self.minExtent)
            rect = CGRect(x: newMinX, y: newMinY, width: rect.maxX - newMinX, height: rect.maxY - newMinY)

        case .bottomRight:
            let newMaxX = max(point.x, rect.minX + Self.minExtent)
            let newMinY = min(point.y, rect.maxY - Self.minExtent)
            rect = CGRect(x: rect.minX, y: newMinY, width: newMaxX - rect.minX, height: rect.maxY - newMinY)
        }

        selectionRect = Self.clampRect(rect, within: bounds)
        if !userLockedAnchorMode {
            let smart = ClearRegionAnchor.makeSmartAnchor(from: selectionRect, in: bounds.size)
            horizontalMode = smart.horizontalMode
            verticalMode = smart.verticalMode
        }
        refreshToolbarState()
        needsDisplay = true
    }

    public override func mouseUp(with event: NSEvent) {
        activeDrag = nil
        let point = convert(event.locationInWindow, from: nil)
        if toolbarContainer.frame.contains(point) {
            NSCursor.arrow.set()
        } else {
            updateCursor(for: hitTestOperation(at: point))
        }
    }

    // MARK: - 键盘微调与快捷键（Enter 保存 / Esc 取消 / 方向键像素微调）

    public override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76: // Return / 小键盘 Enter
            confirmSave()
        case 53: // Escape
            cancelEditing()
        case 123, 124, 125, 126:
            handleArrowKeyEvent(event)
        default:
            super.keyDown(with: event)
        }
    }

    private func adjustSelection(dx: CGFloat, dy: CGFloat, dw: CGFloat, dh: CGFloat) {
        var rect = selectionRect
        rect.origin.x += dx
        rect.origin.y += dy
        rect.size.width = max(Self.minExtent, rect.size.width + dw)
        rect.size.height = max(Self.minExtent, rect.size.height + dh)
        selectionRect = Self.clampRect(rect, within: bounds)
        if !userLockedAnchorMode {
            let smart = ClearRegionAnchor.makeSmartAnchor(from: selectionRect, in: bounds.size)
            horizontalMode = smart.horizontalMode
            verticalMode = smart.verticalMode
        }
        refreshToolbarState()
        needsDisplay = true
    }

    // MARK: - 几何命中与锚定组装

    private func buildCurrentAnchor() -> ClearRegionAnchor {
        let rect = Self.clampRect(selectionRect, within: bounds)
        return ClearRegionAnchor(
            horizontalMode: horizontalMode,
            verticalMode: verticalMode,
            leadingInset: Double(max(0, rect.minX)),
            trailingInset: Double(max(0, bounds.width - rect.maxX)),
            topInset: Double(max(0, bounds.height - rect.maxY)),
            bottomInset: Double(max(0, rect.minY)),
            fixedWidth: Double(max(Self.minExtent, rect.width)),
            fixedHeight: Double(max(Self.minExtent, rect.height)),
            cornerRadius: clearCornerRadius
        ).clamped()
    }

    private enum HandleKey {
        case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left
    }

    private func handlePoints(for rect: CGRect) -> [HandleKey: CGPoint] {
        [
            .topLeft: CGPoint(x: rect.minX, y: rect.maxY),
            .top: CGPoint(x: rect.midX, y: rect.maxY),
            .topRight: CGPoint(x: rect.maxX, y: rect.maxY),
            .right: CGPoint(x: rect.maxX, y: rect.midY),
            .bottomRight: CGPoint(x: rect.maxX, y: rect.minY),
            .bottom: CGPoint(x: rect.midX, y: rect.minY),
            .bottomLeft: CGPoint(x: rect.minX, y: rect.minY),
            .left: CGPoint(x: rect.minX, y: rect.midY)
        ]
    }

    private func hitTestOperation(at point: CGPoint) -> DragOperation {
        let handles = handlePoints(for: selectionRect)
        let cornerOrder: [(HandleKey, DragOperation)] = [
            (.topLeft, .topLeft), (.topRight, .topRight),
            (.bottomLeft, .bottomLeft), (.bottomRight, .bottomRight),
            (.top, .top), (.bottom, .bottom), (.left, .left), (.right, .right)
        ]
        for (key, op) in cornerOrder {
            if let hp = handles[key], hypot(point.x - hp.x, point.y - hp.y) <= Self.handleHitRadius {
                return op
            }
        }

        // 四条边线上额外放宽命中带，拖边即可直接缩放
        let tol = Self.edgeHitTolerance
        if point.y >= selectionRect.minY - tol && point.y <= selectionRect.maxY + tol {
            if abs(point.x - selectionRect.minX) <= tol { return .left }
            if abs(point.x - selectionRect.maxX) <= tol { return .right }
        }
        if point.x >= selectionRect.minX - tol && point.x <= selectionRect.maxX + tol {
            if abs(point.y - selectionRect.minY) <= tol { return .bottom }
            if abs(point.y - selectionRect.maxY) <= tol { return .top }
        }

        if selectionRect.contains(point) {
            return .move(startPoint: point, initialRect: selectionRect)
        }
        return .drawNew(anchorPoint: point)
    }

    private func updateCursor(for operation: DragOperation) {
        switch operation {
        case .left, .right:
            NSCursor.resizeLeftRight.set()
        case .top, .bottom:
            NSCursor.resizeUpDown.set()
        case .topLeft, .topRight, .bottomLeft, .bottomRight, .drawNew:
            NSCursor.crosshair.set()
        case .move:
            NSCursor.openHand.set()
        }
    }

    private static func clampRect(_ rect: CGRect, within bounds: CGRect) -> CGRect {
        guard bounds.width >= minExtent, bounds.height >= minExtent else {
            return bounds
        }
        let width = min(max(minExtent, rect.width), bounds.width)
        let height = min(max(minExtent, rect.height), bounds.height)
        let x = min(max(0, rect.origin.x), bounds.width - width)
        let y = min(max(0, rect.origin.y), bounds.height - height)
        return CGRect(x: x, y: y, width: width, height: height)
    }
}
