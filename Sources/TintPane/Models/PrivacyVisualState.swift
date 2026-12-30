import CoreGraphics
import Foundation

/// 单个受保护窗口所处的防窥视觉状态
/// 状态仲裁优先级：bossLocked > editingClearRegion > peeking > activeProtected / unfocusedShielded > hoverAwake
public enum WindowPrivacyPhase: String, Sendable, Equatable {
    /// 不显示遮罩（总开关关闭、未命中规则、已最小化或退出）
    case hidden
    /// 前台常规防窥（按规则应用主区暗度/毛玻璃、清晰区与聚光灯）
    case activeProtected
    /// 双屏鼠标悬停免点击唤醒（保持失焦但临时切回可阅读防窥态）
    case hoverAwake
    /// 失焦或超时触发的全窗强防窥（收起清晰区，切入深色强暗/毛玻璃）
    case unfocusedShielded
    /// 按住临时透视键（全窗透明直视底层内容）
    case peeking
    /// 一键老板键强锁（最高强度遮罩，强制禁用清晰区与悬停唤醒）
    case bossLocked
    /// 清晰区可视化框选编辑态（临时接管鼠标与键盘事件）
    case editingClearRegion

    public var displayName: String {
        switch self {
        case .hidden:
            return "未激活"
        case .activeProtected:
            return "前台防窥"
        case .hoverAwake:
            return "悬停唤醒"
        case .unfocusedShielded:
            return "失焦全遮"
        case .peeking:
            return "临时透视"
        case .bossLocked:
            return "老板键锁定"
        case .editingClearRegion:
            return "编辑清晰区"
        }
    }
}

/// 单个遮罩窗口某一帧所需的完整不可变渲染快照
public struct OverlayRenderSnapshot: Sendable, Equatable, Identifiable {
    public let targetWindowID: CGWindowID
    /// 所属进程 PID（用于目标应用退出时精准回收热备池中的关联遮罩）
    public let ownerPID: pid_t
    public let ruleID: UUID
    public let phase: WindowPrivacyPhase

    /// 目标窗口在 AppKit 坐标系下的全局位置与尺寸
    public let frame: CGRect
    /// 与目标窗口对齐的系统窗口层级
    public let windowLevel: Int

    /// 当前主防窥区压暗浓度（0.0~1.0）
    public let dimOpacity: Double
    /// 是否启用底层系统原生深色毛玻璃
    public let blurEnabled: Bool
    /// 毛玻璃强度（0.0~1.0）
    public let blurIntensity: Double
    /// 遮罩外框圆角半径（适配 macOS 26 窗口圆角）
    public let cornerRadius: Double

    /// 换算后的清晰区局部矩形（AppKit 左下角局部坐标）；nil 表示当前不挖清晰区
    public let clearRegionRect: CGRect?
    /// 清晰区自身圆角半径
    public let clearRegionCornerRadius: Double
    /// 清晰区内部独立暗度（0.0 为完全原亮）
    public let clearRegionDimOpacity: Double

    /// 当前是否激活鼠标柔边聚光灯
    public let spotlightActive: Bool
    /// 鼠标在遮罩局部坐标系下的中心点（nil 表示光标不在当前窗口内）
    public let spotlightCenter: CGPoint?
    public let spotlightInnerRadius: Double
    public let spotlightOuterRadius: Double

    /// 被其他上层窗口压盖的局部区域列表（支持区分物理高层直盖与圆角蒙版扣空）
    public let occlusions: [OcclusionRegion]
    /// 对应目标窗口在系统屏幕叠放列表中的前后序号（越小越靠前）
    public let zOrderIndex: Int
    /// 是否处于与目标窗口同层的“物理真夹层”态（true 时由系统合成器物理裁切上层工作窗，彻底免手工挖洞）
    public let usesPhysicalSandwich: Bool

    /// 本次视觉状态切换的动画时长（秒）；0 表示即时更新
    public let transitionDuration: TimeInterval
    /// 拖拽防漏四周临时扩边像素量（pt，0 表示紧贴原窗口，低/中/高速拖拽分别四周扩展 10/15/20）
    public let edgeExpansion: CGFloat
    /// 当前是否仍处于拖拽扩边缓冲保活期（用于在按住停手缩回 0 期间触发全量刷新时不提前拆毁 20pt 透明外框）
    public let keepDragBuffer: Bool

    public var id: CGWindowID { targetWindowID }

    public init(
        targetWindowID: CGWindowID,
        ownerPID: pid_t = 0,
        ruleID: UUID,
        phase: WindowPrivacyPhase,
        frame: CGRect,
        windowLevel: Int,
        dimOpacity: Double,
        blurEnabled: Bool,
        blurIntensity: Double,
        cornerRadius: Double,
        clearRegionRect: CGRect? = nil,
        clearRegionCornerRadius: Double = 8,
        clearRegionDimOpacity: Double = 0,
        spotlightActive: Bool = false,
        spotlightCenter: CGPoint? = nil,
        spotlightInnerRadius: Double = 100,
        spotlightOuterRadius: Double = 180,
        occlusions: [OcclusionRegion] = [],
        zOrderIndex: Int = 0,
        usesPhysicalSandwich: Bool = false,
        transitionDuration: TimeInterval = 0,
        edgeExpansion: CGFloat = 0,
        keepDragBuffer: Bool = false
    ) {
        self.targetWindowID = targetWindowID
        self.ownerPID = ownerPID
        self.ruleID = ruleID
        self.phase = phase
        self.frame = frame
        self.windowLevel = windowLevel
        self.dimOpacity = dimOpacity
        self.blurEnabled = blurEnabled
        self.blurIntensity = blurIntensity
        self.cornerRadius = cornerRadius
        self.clearRegionRect = clearRegionRect
        self.clearRegionCornerRadius = clearRegionCornerRadius
        self.clearRegionDimOpacity = clearRegionDimOpacity
        self.spotlightActive = spotlightActive
        self.spotlightCenter = spotlightCenter
        self.spotlightInnerRadius = spotlightInnerRadius
        self.spotlightOuterRadius = spotlightOuterRadius
        self.occlusions = occlusions
        self.zOrderIndex = zOrderIndex
        self.usesPhysicalSandwich = usesPhysicalSandwich
        self.transitionDuration = transitionDuration
        self.edgeExpansion = edgeExpansion
        self.keepDragBuffer = keepDragBuffer
    }
}
