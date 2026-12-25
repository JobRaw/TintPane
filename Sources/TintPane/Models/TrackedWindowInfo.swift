import CoreGraphics
import Foundation

/// 压盖在目标窗口上方的实体窗口局部区域（保留上层窗口完整坐标与圆角，避免直角挖空在圆角外侧露亮角）
public struct OcclusionRegion: Sendable, Equatable {
    /// 上层窗口在目标窗口局部坐标系（左下角为原点）下的完整矩形（超出目标窗部分由渲染外框自动裁切）
    public let localFrame: CGRect
    /// 是否需要在遮罩蒙版中扣空（上层窗口物理层级高于遮罩层时已自然覆盖在遮罩之上，无需挖洞）
    public let needsMaskCutout: Bool
    /// 上层窗口估算圆角半径（pt）
    public let cornerRadius: Double

    public init(localFrame: CGRect, needsMaskCutout: Bool, cornerRadius: Double = 15.0) {
        self.localFrame = localFrame
        self.needsMaskCutout = needsMaskCutout
        self.cornerRadius = cornerRadius
    }
}

/// 受追踪的单个目标应用可见窗口快照（不可变值类型，跨线程安全传递）
public struct TrackedWindowInfo: Sendable, Equatable, Identifiable {
    /// 系统窗口编号，与 AppKit windowNumber 同空间
    public let windowID: CGWindowID
    public let ownerPID: pid_t
    public let bundleIdentifier: String
    public let appName: String
    /// 系统窗口层级（普通业务窗口通常为 0）
    public let layer: Int
    /// CoreGraphics 全局坐标（主基准屏左上角为原点，Y 轴向下）
    public let cgFrame: CGRect
    /// AppKit 全局坐标（主基准屏左下角为原点，Y 轴向上）
    public let appKitFrame: CGRect
    /// 是否判定为所属应用的主窗口（仅主窗口启用边缘锚定清晰区）
    public let isMainWindow: Bool
    /// 是否为当前应用内聚焦窗口
    public let isFocusedWindow: Bool
    /// 所属应用当前是否为系统前台激活应用
    public let isAppActive: Bool
    /// 通过辅助功能读取的当前窗口标题（浏览器场景下实时对应激活标签页标题）
    public let windowTitle: String
    /// 浏览器按需浅层查询并缓存的当前页面网址
    public let cachedURL: String?
    /// 命中的防窥规则唯一标识（浏览器未命中任何站点关键词时为 nil）
    public let matchedRuleID: UUID?
    /// 命中的防窥规则名称（便于验收展示与日志定位）
    public let matchedRuleName: String?
    /// 窗口中心点所在的屏幕名称（例如“主屏”“副屏”）
    public let screenLabel: String
    /// 被其他上层实体窗口压盖的局部区域列表（AppKit 窗口左下角坐标系）
    public let occlusions: [OcclusionRegion]
    /// 系统从前到后窗口叠放序号（越小越靠前，用于多受保护窗口叠压排序与悬停命中优先级）
    public let zOrderIndex: Int

    public var id: CGWindowID { windowID }

    public init(
        windowID: CGWindowID,
        ownerPID: pid_t,
        bundleIdentifier: String,
        appName: String,
        layer: Int,
        cgFrame: CGRect,
        appKitFrame: CGRect,
        isMainWindow: Bool,
        isFocusedWindow: Bool,
        isAppActive: Bool,
        windowTitle: String = "",
        cachedURL: String? = nil,
        matchedRuleID: UUID? = nil,
        matchedRuleName: String? = nil,
        screenLabel: String = "主屏",
        occlusions: [OcclusionRegion] = [],
        zOrderIndex: Int = 0
    ) {
        self.windowID = windowID
        self.ownerPID = ownerPID
        self.bundleIdentifier = bundleIdentifier
        self.appName = appName
        self.layer = layer
        self.cgFrame = cgFrame
        self.appKitFrame = appKitFrame
        self.isMainWindow = isMainWindow
        self.isFocusedWindow = isFocusedWindow
        self.isAppActive = isAppActive
        self.windowTitle = windowTitle
        self.cachedURL = cachedURL
        self.matchedRuleID = matchedRuleID
        self.matchedRuleName = matchedRuleName
        self.screenLabel = screenLabel
        self.occlusions = occlusions
        self.zOrderIndex = zOrderIndex
    }

    /// 将 AppKit 全局坐标点转换为当前窗口左下角局部坐标
    public func localPoint(from globalAppKitPoint: CGPoint) -> CGPoint {
        CGPoint(
            x: globalAppKitPoint.x - appKitFrame.minX,
            y: globalAppKitPoint.y - appKitFrame.minY
        )
    }

    /// 判断给定的 AppKit 全局坐标点是否落在当前窗口未被上层窗口遮挡的可见区域内
    public func containsVisiblePoint(_ globalAppKitPoint: CGPoint) -> Bool {
        guard appKitFrame.contains(globalAppKitPoint) else { return false }
        let local = localPoint(from: globalAppKitPoint)
        return !occlusions.contains { $0.localFrame.contains(local) }
    }
}
