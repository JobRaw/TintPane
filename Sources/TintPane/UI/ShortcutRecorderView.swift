import AppKit
import Carbon
import SwiftUI

/// 原生硬件键码全局快捷键录制控件
/// 通过 AppKit 捕获真实虚拟键码与修饰键，天然规避 SwiftUI 无法取得硬件键码的限制
public struct ShortcutRecorderView: NSViewRepresentable {
    public let combo: HotKeyCombo
    public let onRecordingChanged: (Bool) -> Void
    public let onRecorded: (HotKeyCombo) -> Void

    public init(
        combo: HotKeyCombo,
        onRecordingChanged: @escaping (Bool) -> Void,
        onRecorded: @escaping (HotKeyCombo) -> Void
    ) {
        self.combo = combo
        self.onRecordingChanged = onRecordingChanged
        self.onRecorded = onRecorded
    }

    public func makeNSView(context: Context) -> ShortcutRecorderControl {
        let control = ShortcutRecorderControl()
        control.combo = combo
        control.onRecordingChanged = onRecordingChanged
        control.onRecorded = onRecorded
        return control
    }

    public func updateNSView(_ nsView: ShortcutRecorderControl, context: Context) {
        nsView.combo = combo
        nsView.onRecordingChanged = onRecordingChanged
        nsView.onRecorded = onRecorded
    }
}

/// 底层 AppKit 快捷键录制按钮视图
@MainActor
public final class ShortcutRecorderControl: NSView {
    public var combo: HotKeyCombo = .defaultBossKey {
        didSet {
            if !isRecording {
                needsDisplay = true
            }
        }
    }

    public var onRecordingChanged: ((Bool) -> Void)?
    public var onRecorded: ((HotKeyCombo) -> Void)?

    private var isRecording = false
    private var invalidHint: String?
    private var isHovered = false
    private var trackingArea: NSTrackingArea?
    private var windowObservers: [NSObjectProtocol] = []

    /// 纯修饰键虚拟键码集合，单独按下时不视作有效目标键
    private static let modifierOnlyKeyCodes: Set<UInt16> = [
        UInt16(kVK_Command),
        UInt16(kVK_RightCommand),
        UInt16(kVK_Shift),
        UInt16(kVK_RightShift),
        UInt16(kVK_Option),
        UInt16(kVK_RightOption),
        UInt16(kVK_Control),
        UInt16(kVK_RightControl),
        UInt16(kVK_Function),
        UInt16(kVK_CapsLock)
    ]

    public override var acceptsFirstResponder: Bool { true }
    public override var intrinsicContentSize: NSSize { NSSize(width: 210, height: 28) }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        toolTip = "点击后按下新快捷键组合，按 Esc 取消"
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("不支持从归档文件初始化 ShortcutRecorderControl")
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        clearWindowObservers()
        if newWindow == nil && isRecording {
            stopRecording()
        }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let hostWindow = window else { return }
        let center = NotificationCenter.default
        let resignObs = center.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: hostWindow,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.stopRecording()
            }
        }
        let closeObs = center.addObserver(
            forName: NSWindow.willCloseNotification,
            object: hostWindow,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.stopRecording()
            }
        }
        windowObservers = [resignObs, closeObs]
    }

    private func clearWindowObservers() {
        let center = NotificationCenter.default
        for observer in windowObservers {
            center.removeObserver(observer)
        }
        windowObservers.removeAll()
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    public override func mouseEntered(with event: NSEvent) {
        isHovered = true
        needsDisplay = true
    }

    public override func mouseExited(with event: NSEvent) {
        isHovered = false
        needsDisplay = true
    }

    public override func mouseDown(with event: NSEvent) {
        if isRecording {
            stopRecording()
        } else {
            beginRecording()
        }
    }

    public override func resignFirstResponder() -> Bool {
        if isRecording {
            stopRecording()
        }
        return super.resignFirstResponder()
    }

    public override func keyDown(with event: NSEvent) {
        guard isRecording else {
            super.keyDown(with: event)
            return
        }

        // Escape 直接取消录制
        if event.keyCode == UInt16(kVK_Escape) {
            stopRecording()
            return
        }

        // 忽略单独按下的修饰键
        if Self.modifierOnlyKeyCodes.contains(event.keyCode) {
            return
        }

        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let hasPrimaryModifier = flags.contains(.command) || flags.contains(.option) || flags.contains(.control)

        // 防止把单个字母或纯 Shift+字母注册成全局热键干扰日常打字
        guard hasPrimaryModifier else {
            invalidHint = "请配合 ⌘ / ⌥ / ⌃ 使用"
            NSSound.beep()
            needsDisplay = true
            return
        }

        var carbonModifiers: UInt32 = 0
        if flags.contains(.command) { carbonModifiers |= UInt32(cmdKey) }
        if flags.contains(.shift) { carbonModifiers |= UInt32(shiftKey) }
        if flags.contains(.option) { carbonModifiers |= UInt32(optionKey) }
        if flags.contains(.control) { carbonModifiers |= UInt32(controlKey) }

        let newCombo = HotKeyCombo(keyCode: UInt32(event.keyCode), carbonModifiers: carbonModifiers)
        combo = newCombo
        stopRecording()
        onRecorded?(newCombo)
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // 录制期间拦截 Cmd+任意键，防止系统菜单抢走组合键（如 Cmd+Shift+P / Cmd+W）
        if isRecording && event.type == .keyDown {
            keyDown(with: event)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    public override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 1, dy: 1)
        let path = NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7)

        if isRecording {
            NSColor.controlAccentColor.withAlphaComponent(0.14).setFill()
            path.fill()
            NSColor.controlAccentColor.setStroke()
            path.lineWidth = 1.5
            path.stroke()
        } else {
            let bgColor = isHovered
                ? NSColor.controlBackgroundColor
                : NSColor.controlBackgroundColor.withAlphaComponent(0.75)
            bgColor.setFill()
            path.fill()
            NSColor.separatorColor.setStroke()
            path.lineWidth = 1.0
            path.stroke()
        }

        let displayText: String
        let textColor: NSColor
        let font: NSFont

        if isRecording {
            displayText = invalidHint ?? "按下组合键… (Esc 取消)"
            textColor = invalidHint != nil ? .systemOrange : .controlAccentColor
            font = .systemFont(ofSize: 12, weight: .medium)
        } else {
            displayText = combo.displayText
            textColor = .labelColor
            font = .monospacedSystemFont(ofSize: 12.5, weight: .semibold)
        }

        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: textColor
        ]
        let nsText = displayText as NSString
        let size = nsText.size(withAttributes: attrs)
        let drawPoint = NSPoint(
            x: (bounds.width - size.width) / 2,
            y: (bounds.height - size.height) / 2
        )
        nsText.draw(at: drawPoint, withAttributes: attrs)
    }

    private func beginRecording() {
        isRecording = true
        invalidHint = nil
        window?.makeFirstResponder(self)
        onRecordingChanged?(true)
        needsDisplay = true
    }

    private func stopRecording() {
        guard isRecording else { return }
        isRecording = false
        invalidHint = nil
        onRecordingChanged?(false)
        needsDisplay = true
    }
}
