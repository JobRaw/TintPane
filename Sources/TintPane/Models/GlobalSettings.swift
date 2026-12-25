import Carbon
import Foundation

/// 按住临时透视所使用的物理修饰键（精确区分左右键，避免误触左侧快捷键）
public enum PeekModifierKey: String, Codable, Sendable, Equatable, CaseIterable {
    /// 右 Option 键（硬件虚拟键码 61）
    case rightOption
    /// 右 Command 键（硬件虚拟键码 54）
    case rightCommand
    /// 右 Control 键（硬件虚拟键码 62）
    case rightControl
    /// Fn / 地球键（硬件虚拟键码 63）
    case functionKey

    public var displayName: String {
        switch self {
        case .rightOption:
            return "右 Option (⌥)"
        case .rightCommand:
            return "右 Command (⌘)"
        case .rightControl:
            return "右 Control (⌃)"
        case .functionKey:
            return "Fn 键"
        }
    }

    /// 对应的 macOS 物理虚拟键码（与 Carbon HIToolbox / CoreGraphics 一致）
    public var virtualKeyCode: UInt16 {
        switch self {
        case .rightOption:
            return UInt16(kVK_RightOption)
        case .rightCommand:
            return UInt16(kVK_RightCommand)
        case .rightControl:
            return UInt16(kVK_RightControl)
        case .functionKey:
            return UInt16(kVK_Function)
        }
    }

    /// 对应的 IOKit 左右独立硬件修饰键位掩码（与 SDK IOLLEvent.h 严格一致，零“输入监控”权限即可通过 flagsState 精准区分左右键）
    public var deviceFlagMask: UInt64 {
        switch self {
        case .rightOption:
            return 0x0000_0040 // NX_DEVICERALTKEYMASK
        case .rightCommand:
            return 0x0000_0010 // NX_DEVICERCMDKEYMASK
        case .rightControl:
            return 0x0000_2000 // NX_DEVICERCTLKEYMASK
        case .functionKey:
            return CGEventFlags.maskSecondaryFn.rawValue
        }
    }
}

/// Carbon 全局热键组合定义（零输入监控权限）
public struct HotKeyCombo: Codable, Sendable, Equatable {
    /// 硬件虚拟键码（例如 kVK_ANSI_P = 35）
    public var keyCode: UInt32
    /// Carbon 修饰键掩码（cmdKey / shiftKey / optionKey / controlKey 的按位组合）
    public var carbonModifiers: UInt32

    public init(keyCode: UInt32, carbonModifiers: UInt32) {
        self.keyCode = keyCode
        self.carbonModifiers = carbonModifiers
    }

    /// 默认一键老板键：Command + Shift + P
    public static let defaultBossKey = HotKeyCombo(
        keyCode: UInt32(kVK_ANSI_P),
        carbonModifiers: UInt32(cmdKey | shiftKey)
    )

    /// 面向界面展示的组合键文案（例如 "⌘⇧P"）
    public var displayText: String {
        var parts = ""
        if (carbonModifiers & UInt32(controlKey)) != 0 { parts += "⌃" }
        if (carbonModifiers & UInt32(optionKey)) != 0 { parts += "⌥" }
        if (carbonModifiers & UInt32(shiftKey)) != 0 { parts += "⇧" }
        if (carbonModifiers & UInt32(cmdKey)) != 0 { parts += "⌘" }
        parts += Self.keyLabel(for: keyCode)
        return parts
    }

    /// 将常用硬件虚拟键码转为可读键名
    public static func keyLabel(for keyCode: UInt32) -> String {
        switch Int(keyCode) {
        case kVK_ANSI_A: return "A"
        case kVK_ANSI_B: return "B"
        case kVK_ANSI_C: return "C"
        case kVK_ANSI_D: return "D"
        case kVK_ANSI_E: return "E"
        case kVK_ANSI_F: return "F"
        case kVK_ANSI_G: return "G"
        case kVK_ANSI_H: return "H"
        case kVK_ANSI_I: return "I"
        case kVK_ANSI_J: return "J"
        case kVK_ANSI_K: return "K"
        case kVK_ANSI_L: return "L"
        case kVK_ANSI_M: return "M"
        case kVK_ANSI_N: return "N"
        case kVK_ANSI_O: return "O"
        case kVK_ANSI_P: return "P"
        case kVK_ANSI_Q: return "Q"
        case kVK_ANSI_R: return "R"
        case kVK_ANSI_S: return "S"
        case kVK_ANSI_T: return "T"
        case kVK_ANSI_U: return "U"
        case kVK_ANSI_V: return "V"
        case kVK_ANSI_W: return "W"
        case kVK_ANSI_X: return "X"
        case kVK_ANSI_Y: return "Y"
        case kVK_ANSI_Z: return "Z"
        case kVK_ANSI_0: return "0"
        case kVK_ANSI_1: return "1"
        case kVK_ANSI_2: return "2"
        case kVK_ANSI_3: return "3"
        case kVK_ANSI_4: return "4"
        case kVK_ANSI_5: return "5"
        case kVK_ANSI_6: return "6"
        case kVK_ANSI_7: return "7"
        case kVK_ANSI_8: return "8"
        case kVK_ANSI_9: return "9"
        case kVK_Space: return "Space"
        case kVK_Escape: return "Esc"
        case kVK_ANSI_Grave: return "`"
        case kVK_ANSI_Minus: return "-"
        case kVK_ANSI_Equal: return "="
        case kVK_ANSI_LeftBracket: return "["
        case kVK_ANSI_RightBracket: return "]"
        case kVK_ANSI_Backslash: return "\\"
        case kVK_ANSI_Semicolon: return ";"
        case kVK_ANSI_Quote: return "'"
        case kVK_ANSI_Comma: return ","
        case kVK_ANSI_Period: return "."
        case kVK_ANSI_Slash: return "/"
        case kVK_Return, kVK_ANSI_KeypadEnter: return "↩"
        case kVK_Tab: return "⇥"
        case kVK_Delete: return "⌫"
        case kVK_ForwardDelete: return "⌦"
        case kVK_LeftArrow: return "←"
        case kVK_RightArrow: return "→"
        case kVK_UpArrow: return "↑"
        case kVK_DownArrow: return "↓"
        case kVK_Home: return "↖"
        case kVK_End: return "↘"
        case kVK_PageUp: return "⇞"
        case kVK_PageDown: return "⇟"
        case kVK_F1: return "F1"
        case kVK_F2: return "F2"
        case kVK_F3: return "F3"
        case kVK_F4: return "F4"
        case kVK_F5: return "F5"
        case kVK_F6: return "F6"
        case kVK_F7: return "F7"
        case kVK_F8: return "F8"
        case kVK_F9: return "F9"
        case kVK_F10: return "F10"
        case kVK_F11: return "F11"
        case kVK_F12: return "F12"
        case kVK_F13: return "F13"
        case kVK_F14: return "F14"
        case kVK_F15: return "F15"
        case kVK_F16: return "F16"
        case kVK_F17: return "F17"
        case kVK_F18: return "F18"
        case kVK_F19: return "F19"
        case kVK_F20: return "F20"
        case kVK_ANSI_Keypad0: return "Num0"
        case kVK_ANSI_Keypad1: return "Num1"
        case kVK_ANSI_Keypad2: return "Num2"
        case kVK_ANSI_Keypad3: return "Num3"
        case kVK_ANSI_Keypad4: return "Num4"
        case kVK_ANSI_Keypad5: return "Num5"
        case kVK_ANSI_Keypad6: return "Num6"
        case kVK_ANSI_Keypad7: return "Num7"
        case kVK_ANSI_Keypad8: return "Num8"
        case kVK_ANSI_Keypad9: return "Num9"
        case kVK_ANSI_KeypadPlus: return "Num+"
        case kVK_ANSI_KeypadMinus: return "Num-"
        case kVK_ANSI_KeypadMultiply: return "Num*"
        case kVK_ANSI_KeypadDivide: return "Num/"
        case kVK_ANSI_KeypadDecimal: return "Num."
        case kVK_ANSI_KeypadEquals: return "Num="
        default:
            return "Key(\(keyCode))"
        }
    }
}

/// 全局防窥行为、双屏悬停唤醒、聚光灯几何与快捷键设置
public struct GlobalSettings: Codable, Sendable, Equatable {
    /// 防窥总开关
    public var isGlobalEnabled: Bool

    /// 失焦后是否立即收起清晰区并切入全窗强防窥
    public var autoShieldOnUnfocus: Bool

    /// 双屏协作：鼠标移入失焦受保护窗口的可见区域时免点击自动唤醒阅读
    public var hoverWakeEnabled: Bool
    /// 防鼠标快速横穿误触延迟（毫秒）
    public var hoverWakeDelayMs: Int
    /// 鼠标移出后恢复强防窥的防抖延迟（毫秒）
    public var hoverLeaveDelayMs: Int

    /// 前台窗口鼠标移出超时后自动切入全窗强防窥
    public var autoShieldOnMouseLeave: Bool
    /// 鼠标移出超时时长（秒）
    public var mouseLeaveTimeoutSeconds: Double

    /// 前台窗口键鼠静置超时后自动切入全窗强防窥
    public var autoShieldOnIdle: Bool
    /// 键鼠静置超时时长（秒）
    public var idleTimeoutSeconds: Double

    /// 鼠标柔边聚光灯内圈完全清晰半径（pt）
    public var spotlightInnerRadius: Double
    /// 鼠标柔边聚光灯外圈羽化结束半径（pt）
    public var spotlightOuterRadius: Double

    /// 一键全局老板键
    public var bossKey: HotKeyCombo
    /// 按住临时透视物理修饰键
    public var peekModifier: PeekModifierKey

    public init(
        isGlobalEnabled: Bool = true,
        autoShieldOnUnfocus: Bool = true,
        hoverWakeEnabled: Bool = true,
        hoverWakeDelayMs: Int = 40,
        hoverLeaveDelayMs: Int = 60,
        autoShieldOnMouseLeave: Bool = true,
        mouseLeaveTimeoutSeconds: Double = 20,
        autoShieldOnIdle: Bool = true,
        idleTimeoutSeconds: Double = 50,
        spotlightInnerRadius: Double = 100,
        spotlightOuterRadius: Double = 180,
        bossKey: HotKeyCombo = .defaultBossKey,
        peekModifier: PeekModifierKey = .rightControl
    ) {
        self.isGlobalEnabled = isGlobalEnabled
        self.autoShieldOnUnfocus = autoShieldOnUnfocus
        self.hoverWakeEnabled = hoverWakeEnabled
        self.hoverWakeDelayMs = hoverWakeDelayMs
        self.hoverLeaveDelayMs = hoverLeaveDelayMs
        self.autoShieldOnMouseLeave = autoShieldOnMouseLeave
        self.mouseLeaveTimeoutSeconds = mouseLeaveTimeoutSeconds
        self.autoShieldOnIdle = autoShieldOnIdle
        self.idleTimeoutSeconds = idleTimeoutSeconds
        self.spotlightInnerRadius = spotlightInnerRadius
        self.spotlightOuterRadius = spotlightOuterRadius
        self.bossKey = bossKey
        self.peekModifier = peekModifier
    }

    private enum CodingKeys: String, CodingKey {
        case isGlobalEnabled
        case autoShieldOnUnfocus
        case hoverWakeEnabled
        case hoverWakeDelayMs
        case hoverLeaveDelayMs
        case autoShieldOnMouseLeave
        case mouseLeaveTimeoutSeconds
        case autoShieldOnIdle
        case idleTimeoutSeconds
        case spotlightInnerRadius
        case spotlightOuterRadius
        case bossKey
        case peekModifier
    }

    /// 稳健解码：兼容未来新增全局开关或旧配置缺省字段，确保升级不丢失用户规则与快捷键
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = GlobalSettings()
        self.isGlobalEnabled = try c.decodeIfPresent(Bool.self, forKey: .isGlobalEnabled) ?? defaults.isGlobalEnabled
        self.autoShieldOnUnfocus = try c.decodeIfPresent(Bool.self, forKey: .autoShieldOnUnfocus) ?? defaults.autoShieldOnUnfocus
        self.hoverWakeEnabled = try c.decodeIfPresent(Bool.self, forKey: .hoverWakeEnabled) ?? defaults.hoverWakeEnabled
        self.hoverWakeDelayMs = try c.decodeIfPresent(Int.self, forKey: .hoverWakeDelayMs) ?? defaults.hoverWakeDelayMs
        self.hoverLeaveDelayMs = try c.decodeIfPresent(Int.self, forKey: .hoverLeaveDelayMs) ?? defaults.hoverLeaveDelayMs
        self.autoShieldOnMouseLeave = try c.decodeIfPresent(Bool.self, forKey: .autoShieldOnMouseLeave) ?? defaults.autoShieldOnMouseLeave
        self.mouseLeaveTimeoutSeconds = try c.decodeIfPresent(Double.self, forKey: .mouseLeaveTimeoutSeconds) ?? defaults.mouseLeaveTimeoutSeconds
        self.autoShieldOnIdle = try c.decodeIfPresent(Bool.self, forKey: .autoShieldOnIdle) ?? defaults.autoShieldOnIdle
        self.idleTimeoutSeconds = try c.decodeIfPresent(Double.self, forKey: .idleTimeoutSeconds) ?? defaults.idleTimeoutSeconds
        self.spotlightInnerRadius = try c.decodeIfPresent(Double.self, forKey: .spotlightInnerRadius) ?? defaults.spotlightInnerRadius
        self.spotlightOuterRadius = try c.decodeIfPresent(Double.self, forKey: .spotlightOuterRadius) ?? defaults.spotlightOuterRadius
        self.bossKey = try c.decodeIfPresent(HotKeyCombo.self, forKey: .bossKey) ?? defaults.bossKey
        self.peekModifier = try c.decodeIfPresent(PeekModifierKey.self, forKey: .peekModifier) ?? defaults.peekModifier
    }

    /// 将所有全局参数收敛至合理安全边界
    public func clamped() -> GlobalSettings {
        var copy = self
        copy.hoverWakeDelayMs = min(max(0, hoverWakeDelayMs), 1000)
        copy.hoverLeaveDelayMs = min(max(0, hoverLeaveDelayMs), 2000)
        copy.mouseLeaveTimeoutSeconds = min(max(2, mouseLeaveTimeoutSeconds), 300)
        copy.idleTimeoutSeconds = min(max(3, idleTimeoutSeconds), 600)
        copy.spotlightInnerRadius = min(max(24, spotlightInnerRadius), 260)
        copy.spotlightOuterRadius = min(max(copy.spotlightInnerRadius + 24, spotlightOuterRadius), 420)
        return copy
    }
}
