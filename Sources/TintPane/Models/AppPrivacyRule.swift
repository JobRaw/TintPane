import CoreGraphics
import Foundation

/// 防窥规则触发模式
public enum RuleTriggerMode: String, Codable, Sendable, Equatable, CaseIterable {
    /// 匹配目标应用的全部正常业务窗口
    case wholeApp
    /// 按浏览器各窗口当前标签页的标题或网址关键词定向匹配
    case browserKeywords

    public var displayName: String {
        switch self {
        case .wholeApp:
            return "整应用防窥"
        case .browserKeywords:
            return "浏览器定向网页"
        }
    }
}

/// 清晰区水平方向锚定策略
public enum HorizontalAnchorMode: String, Codable, Sendable, Equatable, CaseIterable {
    /// 固定左右边距，宽度随窗口缩放自适应（适合微信输入框、X 中间时间线）
    case pinnedLeftRight
    /// 固定左边距与自身宽度
    case pinnedLeftWidth
    /// 固定右边距与自身宽度
    case pinnedRightWidth

    public var displayName: String {
        switch self {
        case .pinnedLeftRight:
            return "左右边距自适应"
        case .pinnedLeftWidth:
            return "靠左固定宽度"
        case .pinnedRightWidth:
            return "靠右固定宽度"
        }
    }
}

/// 清晰区垂直方向锚定策略
public enum VerticalAnchorMode: String, Codable, Sendable, Equatable, CaseIterable {
    /// 固定底边距与自身高度（适合微信右下角打字区）
    case pinnedBottomHeight
    /// 固定顶边距与底边距，高度随窗口缩放自适应（适合纵贯阅读带）
    case pinnedTopBottom
    /// 固定顶边距与自身高度
    case pinnedTopHeight

    public var displayName: String {
        switch self {
        case .pinnedBottomHeight:
            return "靠底固定高度"
        case .pinnedTopBottom:
            return "上下边距自适应"
        case .pinnedTopHeight:
            return "靠顶固定高度"
        }
    }
}

/// 基于目标窗口四边的智能锚定清晰区配置
public struct ClearRegionAnchor: Codable, Sendable, Equatable {
    /// 清晰区在极端窄小窗口下保持有效的最小宽高（pt）
    public static let minimumEffectiveExtent: CGFloat = 36

    public var horizontalMode: HorizontalAnchorMode
    public var verticalMode: VerticalAnchorMode
    public var leadingInset: Double
    public var trailingInset: Double
    public var topInset: Double
    public var bottomInset: Double
    public var fixedWidth: Double
    public var fixedHeight: Double
    public var cornerRadius: Double

    public init(
        horizontalMode: HorizontalAnchorMode,
        verticalMode: VerticalAnchorMode,
        leadingInset: Double = 0,
        trailingInset: Double = 0,
        topInset: Double = 0,
        bottomInset: Double = 0,
        fixedWidth: Double = 240,
        fixedHeight: Double = 140,
        cornerRadius: Double = 8
    ) {
        self.horizontalMode = horizontalMode
        self.verticalMode = verticalMode
        self.leadingInset = leadingInset
        self.trailingInset = trailingInset
        self.topInset = topInset
        self.bottomInset = bottomInset
        self.fixedWidth = fixedWidth
        self.fixedHeight = fixedHeight
        self.cornerRadius = cornerRadius
    }

    private enum CodingKeys: String, CodingKey {
        case horizontalMode, verticalMode
        case leadingInset, trailingInset, topInset, bottomInset
        case fixedWidth, fixedHeight, cornerRadius
    }

    /// 稳健解码：兼容未来字段扩充或旧配置缺省字段，避免升级触发整份配置重置
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.horizontalMode = try c.decodeIfPresent(HorizontalAnchorMode.self, forKey: .horizontalMode) ?? .pinnedLeftRight
        self.verticalMode = try c.decodeIfPresent(VerticalAnchorMode.self, forKey: .verticalMode) ?? .pinnedBottomHeight
        self.leadingInset = try c.decodeIfPresent(Double.self, forKey: .leadingInset) ?? 0
        self.trailingInset = try c.decodeIfPresent(Double.self, forKey: .trailingInset) ?? 0
        self.topInset = try c.decodeIfPresent(Double.self, forKey: .topInset) ?? 0
        self.bottomInset = try c.decodeIfPresent(Double.self, forKey: .bottomInset) ?? 0
        self.fixedWidth = try c.decodeIfPresent(Double.self, forKey: .fixedWidth) ?? 240
        self.fixedHeight = try c.decodeIfPresent(Double.self, forKey: .fixedHeight) ?? 140
        self.cornerRadius = try c.decodeIfPresent(Double.self, forKey: .cornerRadius) ?? 8
    }

    /// 规范化所有几何参数，防止负数或异常极大值
    public func clamped() -> ClearRegionAnchor {
        ClearRegionAnchor(
            horizontalMode: horizontalMode,
            verticalMode: verticalMode,
            leadingInset: max(0, leadingInset),
            trailingInset: max(0, trailingInset),
            topInset: max(0, topInset),
            bottomInset: max(0, bottomInset),
            fixedWidth: max(Double(Self.minimumEffectiveExtent), fixedWidth),
            fixedHeight: max(Double(Self.minimumEffectiveExtent), fixedHeight),
            cornerRadius: min(max(0, cornerRadius), 32)
        )
    }

    /// 将边缘锚定参数解析为 AppKit 局部窗口坐标系（左下角为原点）下的清晰区矩形
    /// 当窗口尺寸过小无法容纳有效清晰区时返回 nil，由调用方安全回退全窗防窥
    public func resolveRect(in windowSize: CGSize) -> CGRect? {
        guard windowSize.width >= Self.minimumEffectiveExtent,
              windowSize.height >= Self.minimumEffectiveExtent else {
            return nil
        }

        let safe = clamped()
        let x: CGFloat
        let width: CGFloat
        switch safe.horizontalMode {
        case .pinnedLeftRight:
            x = CGFloat(safe.leadingInset)
            width = windowSize.width - CGFloat(safe.leadingInset + safe.trailingInset)
        case .pinnedLeftWidth:
            x = CGFloat(safe.leadingInset)
            width = CGFloat(safe.fixedWidth)
        case .pinnedRightWidth:
            width = CGFloat(safe.fixedWidth)
            x = windowSize.width - CGFloat(safe.trailingInset) - width
        }

        let y: CGFloat
        let height: CGFloat
        switch safe.verticalMode {
        case .pinnedBottomHeight:
            y = CGFloat(safe.bottomInset)
            height = CGFloat(safe.fixedHeight)
        case .pinnedTopBottom:
            y = CGFloat(safe.bottomInset)
            height = windowSize.height - CGFloat(safe.topInset + safe.bottomInset)
        case .pinnedTopHeight:
            height = CGFloat(safe.fixedHeight)
            y = windowSize.height - CGFloat(safe.topInset) - height
        }

        guard width >= Self.minimumEffectiveExtent,
              height >= Self.minimumEffectiveExtent else {
            return nil
        }

        let rawRect = CGRect(x: x, y: y, width: width, height: height)
        let bounds = CGRect(origin: .zero, size: windowSize)
        let clipped = rawRect.intersection(bounds)

        guard !clipped.isNull,
              clipped.width >= Self.minimumEffectiveExtent,
              clipped.height >= Self.minimumEffectiveExtent else {
            return nil
        }
        return clipped.standardized
    }

    /// 根据用户在窗口局部坐标系（左下角为原点）下框选的矩形，自动推导最贴合的边缘锚定模式
    public static func makeSmartAnchor(
        from localRect: CGRect,
        in windowSize: CGSize,
        cornerRadius: Double = 8
    ) -> ClearRegionAnchor {
        let bounds = CGRect(origin: .zero, size: windowSize)
        let rect = localRect.standardized.intersection(bounds)

        let leading = Double(max(0, rect.minX))
        let trailing = Double(max(0, windowSize.width - rect.maxX))
        let bottom = Double(max(0, rect.minY))
        let top = Double(max(0, windowSize.height - rect.maxY))
        let width = Double(max(minimumEffectiveExtent, rect.width))
        let height = Double(max(minimumEffectiveExtent, rect.height))

        let widthRatio = windowSize.width > 0 ? rect.width / windowSize.width : 0
        let heightRatio = windowSize.height > 0 ? rect.height / windowSize.height : 0

        let horizontalMode: HorizontalAnchorMode
        if widthRatio >= 0.42 {
            horizontalMode = .pinnedLeftRight
        } else if leading <= trailing {
            horizontalMode = .pinnedLeftWidth
        } else {
            horizontalMode = .pinnedRightWidth
        }

        let verticalMode: VerticalAnchorMode
        if heightRatio >= 0.60 {
            verticalMode = .pinnedTopBottom
        } else if bottom <= top {
            verticalMode = .pinnedBottomHeight
        } else {
            verticalMode = .pinnedTopHeight
        }

        return ClearRegionAnchor(
            horizontalMode: horizontalMode,
            verticalMode: verticalMode,
            leadingInset: leading,
            trailingInset: trailing,
            topInset: top,
            bottomInset: bottom,
            fixedWidth: width,
            fixedHeight: height,
            cornerRadius: cornerRadius
        ).clamped()
    }

    /// 贴合微信 Mac 4.1.13 主窗口右下角一体化打字输入卡片的内置锚定预设
    public static let wechatTypingPreset = ClearRegionAnchor(
        horizontalMode: .pinnedLeftRight,
        verticalMode: .pinnedBottomHeight,
        leadingInset: 287,
        trailingInset: 13.5,
        topInset: 0,
        bottomInset: 14,
        fixedWidth: 567,
        fixedHeight: 166,
        cornerRadius: 8
    )
}

/// 主窗清晰区显示策略
public enum ClearRegionVisibilityMode: String, Codable, Sendable, Equatable, CaseIterable {
    /// 仅在敲键盘打字期间自动显现，停手数秒后自动合拢（推荐微信使用，避免切去通讯录/朋友圈露出亮块）
    case typingOnly
    /// 窗口前台或悬停唤醒期间始终显示清晰区
    case always

    public var displayName: String {
        switch self {
        case .typingOnly:
            return "仅打字时显现"
        case .always:
            return "常亮显示"
        }
    }
}

/// 单条防窥保护规则（整应用模式每应用一条；浏览器定向模式允许同浏览器并存多条站点规则）
public struct AppPrivacyRule: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var displayName: String
    public var bundleIdentifier: String
    public var isEnabled: Bool
    public var triggerMode: RuleTriggerMode
    public var urlOrTitleKeywords: [String]

    // 前台常规防窥样式
    public var dimOpacity: Double
    public var blurEnabled: Bool
    public var blurIntensity: Double
    public var cornerRadius: Double
    public var spotlightEnabled: Bool

    // 主窗清晰区样式
    public var clearRegionEnabled: Bool
    public var clearRegionAnchor: ClearRegionAnchor?
    public var clearRegionDimOpacity: Double
    public var clearRegionVisibilityMode: ClearRegionVisibilityMode

    // 失焦/超时强防窥样式
    public var unfocusedDimOpacity: Double
    public var unfocusedBlurEnabled: Bool

    public init(
        id: UUID = UUID(),
        displayName: String,
        bundleIdentifier: String,
        isEnabled: Bool = true,
        triggerMode: RuleTriggerMode = .wholeApp,
        urlOrTitleKeywords: [String] = [],
        dimOpacity: Double = 0.65,
        blurEnabled: Bool = false,
        blurIntensity: Double = 0.75,
        cornerRadius: Double = 12.0,
        spotlightEnabled: Bool = false,
        clearRegionEnabled: Bool = false,
        clearRegionAnchor: ClearRegionAnchor? = nil,
        clearRegionDimOpacity: Double = 0.30,
        clearRegionVisibilityMode: ClearRegionVisibilityMode = .always,
        unfocusedDimOpacity: Double = 0.78,
        unfocusedBlurEnabled: Bool = true
    ) {
        self.id = id
        self.displayName = displayName
        self.bundleIdentifier = bundleIdentifier
        self.isEnabled = isEnabled
        self.triggerMode = triggerMode
        self.urlOrTitleKeywords = urlOrTitleKeywords
        self.dimOpacity = dimOpacity
        self.blurEnabled = blurEnabled
        self.blurIntensity = blurIntensity
        self.cornerRadius = cornerRadius
        self.spotlightEnabled = spotlightEnabled
        self.clearRegionEnabled = clearRegionEnabled
        self.clearRegionAnchor = clearRegionAnchor
        self.clearRegionDimOpacity = clearRegionDimOpacity
        self.clearRegionVisibilityMode = clearRegionVisibilityMode
        self.unfocusedDimOpacity = unfocusedDimOpacity
        self.unfocusedBlurEnabled = unfocusedBlurEnabled
    }

    private enum CodingKeys: String, CodingKey {
        case id, displayName, bundleIdentifier, isEnabled, triggerMode, urlOrTitleKeywords
        case dimOpacity, blurEnabled, blurIntensity, cornerRadius, spotlightEnabled
        case clearRegionEnabled, clearRegionAnchor, clearRegionDimOpacity, clearRegionVisibilityMode
        case unfocusedDimOpacity, unfocusedBlurEnabled
    }

    /// 兼容旧版 config.json 平滑升级：缺失 clearRegionVisibilityMode 时微信自动升级为“仅打字时显现”，其余保持“常亮显示”
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let bundleID = try c.decode(String.self, forKey: .bundleIdentifier)
        self.id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.displayName = try c.decode(String.self, forKey: .displayName)
        self.bundleIdentifier = bundleID
        self.isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        self.triggerMode = try c.decodeIfPresent(RuleTriggerMode.self, forKey: .triggerMode) ?? .wholeApp
        self.urlOrTitleKeywords = try c.decodeIfPresent([String].self, forKey: .urlOrTitleKeywords) ?? []
        self.dimOpacity = try c.decodeIfPresent(Double.self, forKey: .dimOpacity) ?? 0.65
        self.blurEnabled = try c.decodeIfPresent(Bool.self, forKey: .blurEnabled) ?? false
        self.blurIntensity = try c.decodeIfPresent(Double.self, forKey: .blurIntensity) ?? 0.75
        self.cornerRadius = try c.decodeIfPresent(Double.self, forKey: .cornerRadius) ?? 12.0
        self.spotlightEnabled = try c.decodeIfPresent(Bool.self, forKey: .spotlightEnabled) ?? false
        self.clearRegionEnabled = try c.decodeIfPresent(Bool.self, forKey: .clearRegionEnabled) ?? false
        self.clearRegionAnchor = try c.decodeIfPresent(ClearRegionAnchor.self, forKey: .clearRegionAnchor)
        self.clearRegionDimOpacity = try c.decodeIfPresent(Double.self, forKey: .clearRegionDimOpacity) ?? 0.30
        let defaultVisibility: ClearRegionVisibilityMode = (bundleID == "com.tencent.xinWeChat") ? .typingOnly : .always
        self.clearRegionVisibilityMode = try c.decodeIfPresent(ClearRegionVisibilityMode.self, forKey: .clearRegionVisibilityMode)
            ?? defaultVisibility
        self.unfocusedDimOpacity = try c.decodeIfPresent(Double.self, forKey: .unfocusedDimOpacity) ?? 0.78
        self.unfocusedBlurEnabled = try c.decodeIfPresent(Bool.self, forKey: .unfocusedBlurEnabled) ?? true
    }

    /// 规范化所有配置值与关键词列表，防止外部手工编辑配置引入非法范围
    /// 实时编辑规则名期间可传 trimDisplayName = false 避免吞掉输入中的空格
    public func clamped(trimDisplayName: Bool = true) -> AppPrivacyRule {
        var copy = self
        if trimDisplayName {
            copy.displayName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        copy.bundleIdentifier = bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)

        // 去重并清理空白关键词，保留原始顺序
        copy.urlOrTitleKeywords = Self.normalizeKeywords(urlOrTitleKeywords)

        copy.dimOpacity = min(max(0.0, dimOpacity), 0.95)
        copy.blurIntensity = min(max(0.0, blurIntensity), 1.0)
        copy.cornerRadius = min(max(0.0, cornerRadius), 32.0)
        copy.clearRegionDimOpacity = min(max(0.0, clearRegionDimOpacity), 0.70)
        copy.unfocusedDimOpacity = min(max(0.0, unfocusedDimOpacity), 0.98)
        copy.clearRegionAnchor = clearRegionAnchor?.clamped()
        return copy
    }

    /// 将用户以英文逗号、中文逗号或换行分隔输入的关键词拆分为去重后的规范数组
    public static func parseKeywords(from raw: String) -> [String] {
        let separators = CharacterSet(charactersIn: ",，\n")
        return normalizeKeywords(raw.components(separatedBy: separators))
    }

    /// 清理空白并按大小写不敏感去重，保留原始展示顺序
    public static func normalizeKeywords(_ rawItems: [String]) -> [String] {
        var seen = Set<String>()
        return rawItems.compactMap { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let lower = trimmed.lowercased()
            guard seen.insert(lower).inserted else { return nil }
            return trimmed
        }
    }

    /// 是否支持浏览器定向网页模式（常见主流浏览器集合）
    public static let knownBrowserBundleIdentifiers: Set<String> = [
        "com.google.Chrome",
        "com.google.Chrome.canary",
        "com.apple.Safari",
        "com.microsoft.edgemac",
        "company.thebrowser.Browser", // Arc
        "com.brave.Browser",
        "org.mozilla.firefox",
        "com.vivaldi.Vivaldi"
    ]

    /// 微信 Mac 4.1.13 默认预置规则（整应用 + 右下角打字清晰区）
    public static func wechatPreset() -> AppPrivacyRule {
        AppPrivacyRule(
            displayName: "微信",
            bundleIdentifier: "com.tencent.xinWeChat",
            isEnabled: true,
            triggerMode: .wholeApp,
            urlOrTitleKeywords: [],
            dimOpacity: 0.65,
            blurEnabled: false,
            blurIntensity: 0.75,
            cornerRadius: 12.0,
            spotlightEnabled: false,
            clearRegionEnabled: true,
            clearRegionAnchor: .wechatTypingPreset,
            clearRegionDimOpacity: 0.30,
            clearRegionVisibilityMode: .typingOnly,
            unfocusedDimOpacity: 0.78,
            unfocusedBlurEnabled: true
        )
    }

    /// 本机 Chrome 桌面网页应用（小红书）默认预置规则
    public static func xiaohongshuWebAppPreset(bundleIdentifier: String) -> AppPrivacyRule {
        AppPrivacyRule(
            displayName: "小红书（网页应用）",
            bundleIdentifier: bundleIdentifier,
            isEnabled: true,
            triggerMode: .wholeApp,
            urlOrTitleKeywords: [],
            dimOpacity: 0.65,
            blurEnabled: false,
            blurIntensity: 0.80,
            cornerRadius: 20.0,
            spotlightEnabled: false,
            clearRegionEnabled: false,
            clearRegionAnchor: nil,
            clearRegionDimOpacity: 0.30,
            unfocusedDimOpacity: 0.80,
            unfocusedBlurEnabled: true
        )
    }

    /// Google Chrome 定向站点预设：X / Twitter
    public static func chromeXPreset() -> AppPrivacyRule {
        AppPrivacyRule(
            displayName: "Chrome · X",
            bundleIdentifier: "com.google.Chrome",
            isEnabled: true,
            triggerMode: .browserKeywords,
            urlOrTitleKeywords: ["/ X", "/ Twitter", "x.com", "twitter.com"],
            dimOpacity: 0.65,
            blurEnabled: false,
            blurIntensity: 0.80,
            cornerRadius: 19.0,
            spotlightEnabled: false,
            clearRegionEnabled: false,
            clearRegionAnchor: nil,
            clearRegionDimOpacity: 0.30,
            unfocusedDimOpacity: 0.80,
            unfocusedBlurEnabled: true
        )
    }
}
