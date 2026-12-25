import AppKit
import Foundation
import Observation

/// 本机可被纳管应用的发现来源分组
public enum InstalledAppSource: String, Sendable, Equatable, CaseIterable {
    case running
    case chromeWebApp
    case applications

    public var displayName: String {
        switch self {
        case .running:
            return "正在运行"
        case .chromeWebApp:
            return "Chrome 网页应用"
        case .applications:
            return "已安装应用"
        }
    }
}

/// 扫描发现的本机应用描述（用于首启预设探测及设置页应用选择器）
public struct InstalledAppDescriptor: Identifiable, Sendable, Equatable {
    public let bundleIdentifier: String
    public let displayName: String
    public let appURL: URL?
    public let source: InstalledAppSource

    public var id: String { bundleIdentifier }

    public init(
        bundleIdentifier: String,
        displayName: String,
        appURL: URL?,
        source: InstalledAppSource
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.displayName = displayName
        self.appURL = appURL
        self.source = source
    }
}

/// 本地 JSON 配置文件完整持久化结构
public struct AppConfigDocument: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var globalSettings: GlobalSettings
    public var rules: [AppPrivacyRule]

    public init(
        schemaVersion: Int = Self.currentSchemaVersion,
        globalSettings: GlobalSettings,
        rules: [AppPrivacyRule]
    ) {
        self.schemaVersion = schemaVersion
        self.globalSettings = globalSettings
        self.rules = rules
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, globalSettings, rules
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? Self.currentSchemaVersion
        self.globalSettings = try c.decodeIfPresent(GlobalSettings.self, forKey: .globalSettings) ?? GlobalSettings()
        self.rules = try c.decodeIfPresent([AppPrivacyRule].self, forKey: .rules) ?? []
    }
}

/// 配置变更作用域分类（避免拖动暗度滑块或改名时误触发全量窗口观察者重建）
public enum ConfigChangeKind: Sendable, Equatable {
    /// 仅变更视觉外观、超时或快捷键等参数，无需重扫追踪目标与跨进程缓存
    case visualOrBehaviorOnly
    /// 变更了受保护规则的目标应用、启停状态、触发模式、关键词或匹配顺序，需要重对齐窗口追踪
    case trackingTargetsChanged
}

/// 全局配置持久化存储中心、规则管理与本机应用探测服务
@MainActor
@Observable
public final class ConfigStore {
    private struct TrackingTargetEntry: Equatable {
        let id: UUID
        let isEnabled: Bool
        let bundleIdentifier: String
        let triggerMode: RuleTriggerMode
        let urlOrTitleKeywords: [String]
    }

    private struct TrackingSignature: Equatable {
        let isGlobalEnabled: Bool
        let entries: [TrackingTargetEntry]
    }

    public var globalSettings: GlobalSettings {
        didSet {
            guard !isApplyingInternalUpdate else { return }
            let clamped = globalSettings.clamped()
            if clamped != globalSettings {
                isApplyingInternalUpdate = true
                globalSettings = clamped
                isApplyingInternalUpdate = false
            }
            scheduleSave()
            notifyConfigChanged()
        }
    }

    public var rules: [AppPrivacyRule] {
        didSet {
            guard !isApplyingInternalUpdate else { return }
            scheduleSave()
            notifyConfigChanged()
        }
    }

    /// 配置文件目录路径（~/Library/Application Support/TintPane）
    public let configDirectoryURL: URL
    /// 配置文件完整路径（~/Library/Application Support/TintPane/config.json）
    public let configFileURL: URL

    /// 配置变更回调（传入变更作用域，供协调中枢精准决定仅重算渲染还是重对齐追踪目标）
    @ObservationIgnored
    public var onConfigChanged: ((ConfigChangeKind) -> Void)?

    @ObservationIgnored
    private var saveTask: Task<Void, Never>?
    @ObservationIgnored
    private var isApplyingInternalUpdate = false
    @ObservationIgnored
    private var lastTrackingSignature: TrackingSignature?

    public init(configDirectoryURL: URL? = nil) {
        let resolvedDir: URL
        if let customDir = configDirectoryURL {
            resolvedDir = customDir
        } else {
            let appSupport = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
            resolvedDir = appSupport.appendingPathComponent("TintPane", isDirectory: true)
        }

        self.configDirectoryURL = resolvedDir
        self.configFileURL = resolvedDir.appendingPathComponent("config.json", isDirectory: false)
        self.globalSettings = GlobalSettings()
        self.rules = []

        loadOrInitialize()
        lastTrackingSignature = computeTrackingSignature()
    }

    private func computeTrackingSignature() -> TrackingSignature {
        TrackingSignature(
            isGlobalEnabled: globalSettings.isGlobalEnabled,
            entries: rules.map {
                TrackingTargetEntry(
                    id: $0.id,
                    isEnabled: $0.isEnabled,
                    bundleIdentifier: $0.bundleIdentifier,
                    triggerMode: $0.triggerMode,
                    urlOrTitleKeywords: $0.urlOrTitleKeywords
                )
            }
        )
    }

    private func notifyConfigChanged(forceTrackingReload: Bool = false) {
        let current = computeTrackingSignature()
        let kind: ConfigChangeKind = (forceTrackingReload || current != lastTrackingSignature)
            ? .trackingTargetsChanged
            : .visualOrBehaviorOnly
        lastTrackingSignature = current
        onConfigChanged?(kind)
    }

    // MARK: - 规则读写与查询

    /// 按规则列表顺序返回指定应用当前已启用的全部规则
    public func enabledRules(for bundleIdentifier: String) -> [AppPrivacyRule] {
        rules.filter { $0.isEnabled && $0.bundleIdentifier == bundleIdentifier }
    }

    /// 返回当前已启用规则涉及的全部不重复应用标识集合
    public var activeTargetBundleIdentifiers: Set<String> {
        Set(rules.filter(\.isEnabled).map(\.bundleIdentifier))
    }

    /// 切换全局防窥总开关并立即落盘
    public func setGlobalEnabled(_ enabled: Bool) {
        guard globalSettings.isGlobalEnabled != enabled else { return }
        globalSettings.isGlobalEnabled = enabled
        AppLogger.config.notice("防窥总开关切换: enabled=\(enabled, privacy: .public)")
        saveImmediately()
    }

    /// 新增规则：整应用模式保持同 bundleIdentifier 唯一（已存在则更新）；浏览器定向模式允许同浏览器并存多条
    /// 返回最终生效的规则唯一标识（失败时返回 nil）
    @discardableResult
    public func addRule(_ rawRule: AppPrivacyRule) -> UUID? {
        let rule = rawRule.clamped()
        guard !rule.bundleIdentifier.isEmpty else { return nil }

        if rule.triggerMode == .wholeApp,
           let existingIndex = rules.firstIndex(where: {
               $0.triggerMode == .wholeApp && $0.bundleIdentifier == rule.bundleIdentifier
           }) {
            var updated = rule
            updated.id = rules[existingIndex].id
            rules[existingIndex] = updated
            AppLogger.config.info("更新已有整应用规则: \(updated.bundleIdentifier, privacy: .public)")
            saveImmediately()
            return updated.id
        }

        rules.append(rule)
        AppLogger.config.info("新增防窥规则: name=\(rule.displayName, privacy: .public), mode=\(rule.triggerMode.rawValue, privacy: .public)")
        saveImmediately()
        return rule.id
    }

    /// 检查同应用是否已存在另一条整应用规则（防止编辑切换模式时产生冲突规则）
    public func hasAnotherWholeAppRule(for bundleIdentifier: String, excluding ruleID: UUID) -> Bool {
        rules.contains {
            $0.id != ruleID && $0.triggerMode == .wholeApp && $0.bundleIdentifier == bundleIdentifier
        }
    }

    /// 更新指定规则内容（实时输入名称时可保留尾随空格，落盘时自动规范化）
    public func updateRule(_ rawRule: AppPrivacyRule, preserveEditingWhitespace: Bool = false) {
        let rule = rawRule.clamped(trimDisplayName: !preserveEditingWhitespace)
        guard let index = rules.firstIndex(where: { $0.id == rule.id }) else { return }
        if rule.triggerMode == .wholeApp && hasAnotherWholeAppRule(for: rule.bundleIdentifier, excluding: rule.id) {
            AppLogger.config.notice("阻止重复整应用规则冲突: bundle=\(rule.bundleIdentifier, privacy: .public)")
            return
        }
        rules[index] = rule
    }

    /// 删除指定规则并立即落盘
    public func removeRule(id: UUID) {
        guard let index = rules.firstIndex(where: { $0.id == id }) else { return }
        let removed = rules.remove(at: index)
        AppLogger.config.info("删除防窥规则: name=\(removed.displayName, privacy: .public)")
        saveImmediately()
    }

    /// 切换单条规则启用状态并立即落盘
    public func toggleRuleEnabled(id: UUID) {
        guard let index = rules.firstIndex(where: { $0.id == id }) else { return }
        rules[index].isEnabled.toggle()
        AppLogger.config.info("切换规则状态: name=\(self.rules[index].displayName, privacy: .public), enabled=\(self.rules[index].isEnabled, privacy: .public)")
        saveImmediately()
    }

    /// 调整规则匹配顺序（决定同浏览器多条定向规则的命中优先级）
    public func moveRules(fromOffsets source: IndexSet, toOffset destination: Int) {
        var reordered = rules
        let moving = source.sorted().map { reordered[$0] }
        for index in source.sorted(by: >) {
            reordered.remove(at: index)
        }
        let adjustedDestination = destination - source.filter { $0 < destination }.count
        let clampedDestination = min(max(0, adjustedDestination), reordered.count)
        reordered.insert(contentsOf: moving, at: clampedDestination)
        rules = reordered
        saveImmediately()
    }

    /// 恢复出厂默认预设并立即落盘
    public func resetToDefaultPresets() {
        isApplyingInternalUpdate = true
        globalSettings = GlobalSettings()
        rules = Self.buildDefaultPresetRules()
        isApplyingInternalUpdate = false
        AppLogger.config.notice("已恢复默认防窥预设，规则数量=\(self.rules.count, privacy: .public)")
        saveImmediately()
        notifyConfigChanged(forceTrackingReload: true)
    }

    // MARK: - 持久化加载与原子写入

    private func loadOrInitialize() {
        ensureConfigDirectoryExists()

        guard FileManager.default.fileExists(atPath: configFileURL.path) else {
            isApplyingInternalUpdate = true
            globalSettings = GlobalSettings()
            rules = Self.buildDefaultPresetRules()
            isApplyingInternalUpdate = false
            AppLogger.config.notice("首次启动未找到配置文件，已生成默认预置规则，数量=\(self.rules.count, privacy: .public)")
            saveImmediately()
            return
        }

        do {
            let data = try Data(contentsOf: configFileURL)
            let decoded = try JSONDecoder().decode(AppConfigDocument.self, from: data)
            isApplyingInternalUpdate = true
            globalSettings = decoded.globalSettings.clamped()
            rules = decoded.rules.map { $0.clamped() }
            isApplyingInternalUpdate = false
            AppLogger.config.notice("已加载配置文件: schema=\(decoded.schemaVersion, privacy: .public), 规则数量=\(self.rules.count, privacy: .public)")
        } catch {
            AppLogger.config.error("解析配置文件失败，将备份损坏文件并回退默认预设: \(error.localizedDescription, privacy: .public)")
            backupCorruptedConfigFile()
            isApplyingInternalUpdate = true
            globalSettings = GlobalSettings()
            rules = Self.buildDefaultPresetRules()
            isApplyingInternalUpdate = false
            saveImmediately()
        }
    }

    /// 防抖保存（250ms），避免拖拽滑块时高频写盘
    public func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(250))
            } catch {
                return
            }
            self?.saveImmediately()
        }
    }

    /// 立即执行原子写入落盘（在关键变更与应用退出前调用）
    public func saveImmediately() {
        saveTask?.cancel()
        saveTask = nil
        ensureConfigDirectoryExists()

        let sanitizedRules = rules.map { raw -> AppPrivacyRule in
            var normalized = raw.clamped(trimDisplayName: true)
            if normalized.displayName.isEmpty {
                normalized.displayName = normalized.bundleIdentifier
            }
            return normalized
        }

        let document = AppConfigDocument(
            schemaVersion: AppConfigDocument.currentSchemaVersion,
            globalSettings: globalSettings.clamped(),
            rules: sanitizedRules
        )

        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(document)
            try data.write(to: configFileURL, options: .atomic)
        } catch {
            AppLogger.config.error("写入配置文件失败: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func ensureConfigDirectoryExists() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: configDirectoryURL.path) {
            do {
                try fm.createDirectory(at: configDirectoryURL, withIntermediateDirectories: true)
            } catch {
                AppLogger.config.error("创建配置目录失败: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func backupCorruptedConfigFile() {
        let timestamp = Int(Date().timeIntervalSince1970)
        let backupURL = configDirectoryURL.appendingPathComponent("config.corrupted.\(timestamp).json")
        do {
            try FileManager.default.moveItem(at: configFileURL, to: backupURL)
            AppLogger.config.notice("损坏配置已备份至: \(backupURL.lastPathComponent, privacy: .public)")
        } catch {
            AppLogger.config.error("备份损坏配置失败: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - 默认预置与本机应用扫描

    /// 生成首次启动预置规则：微信 4.1.13 + 自动探测本机小红书 Chrome 网页应用 + Chrome · X 定向站点
    public static func buildDefaultPresetRules() -> [AppPrivacyRule] {
        var presets: [AppPrivacyRule] = [
            .wechatPreset()
        ]

        if let xiaohongshuBundleID = detectLocalXiaohongshuWebAppBundleID() {
            presets.append(.xiaohongshuWebAppPreset(bundleIdentifier: xiaohongshuBundleID))
            AppLogger.config.info("自动探测到本机小红书 Chrome 网页应用: \(xiaohongshuBundleID, privacy: .public)")
        }

        presets.append(.chromeXPreset())
        return presets
    }

    /// 探测本机 Chrome 桌面网页应用目录中的小红书应用标识
    public static func detectLocalXiaohongshuWebAppBundleID() -> String? {
        let chromeApps = scanAppBundles(in: chromeWebAppsDirectoryURL(), source: .chromeWebApp)
        for app in chromeApps {
            let lowerName = app.displayName.lowercased()
            if app.displayName.contains("小红书") || lowerName.contains("xiaohongshu") {
                return app.bundleIdentifier
            }
            if let appURL = app.appURL,
               let plist = readInfoPlist(for: appURL),
               let shortcutURL = plist["CrAppModeShortcutURL"] as? String,
               shortcutURL.lowercased().contains("xiaohongshu.com") {
                return app.bundleIdentifier
            }
        }
        return nil
    }

    /// 扫描当前运行中应用、Chrome 桌面网页应用及常规应用程序目录，自动去重并排序
    public static func discoverInstalledApps() -> [InstalledAppDescriptor] {
        let selfBundleID = Bundle.main.bundleIdentifier ?? "com.tintpane.app"
        var byBundleID: [String: InstalledAppDescriptor] = [:]

        // 1. 先扫描 Chrome 桌面网页应用，确保其保留专属分类标记
        for item in scanAppBundles(in: chromeWebAppsDirectoryURL(), source: .chromeWebApp) {
            guard item.bundleIdentifier != selfBundleID else { continue }
            byBundleID[item.bundleIdentifier] = item
        }

        // 2. 扫描当前正在运行的普通 GUI 应用
        for running in NSWorkspace.shared.runningApplications where running.activationPolicy == .regular {
            guard let bundleID = running.bundleIdentifier,
                  bundleID != selfBundleID else { continue }
            if byBundleID[bundleID] == nil {
                let name = running.localizedName ?? bundleID
                byBundleID[bundleID] = InstalledAppDescriptor(
                    bundleIdentifier: bundleID,
                    displayName: name,
                    appURL: running.bundleURL,
                    source: .running
                )
            }
        }

        // 3. 扫描常见应用安装目录
        let homeApps = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Applications", isDirectory: true)
        let standardDirs = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications", isDirectory: true),
            homeApps
        ]
        for dir in standardDirs {
            for item in scanAppBundles(in: dir, source: .applications) {
                guard item.bundleIdentifier != selfBundleID else { continue }
                if byBundleID[item.bundleIdentifier] == nil {
                    byBundleID[item.bundleIdentifier] = item
                }
            }
        }

        return byBundleID.values.sorted { lhs, rhs in
            if lhs.source != rhs.source {
                return sourcePriority(lhs.source) < sourcePriority(rhs.source)
            }
            return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
        }
    }

    private static func sourcePriority(_ source: InstalledAppSource) -> Int {
        switch source {
        case .running: return 0
        case .chromeWebApp: return 1
        case .applications: return 2
        }
    }

    private static func chromeWebAppsDirectoryURL() -> URL {
        URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Applications", isDirectory: true)
            .appendingPathComponent("Chrome Apps.localized", isDirectory: true)
    }

    /// 根据应用标识在 Chrome 桌面网页应用目录中查找对应的 `.app` 路径（供图标解析复用）
    public static func findChromeWebAppURL(for bundleIdentifier: String) -> URL? {
        scanAppBundles(in: chromeWebAppsDirectoryURL(), source: .chromeWebApp)
            .first(where: { $0.bundleIdentifier == bundleIdentifier })?
            .appURL
    }

    /// 从单个 `.app` 包路径读取应用描述（供选择器“浏览其他应用”手动添加使用）
    public static func inspectAppBundle(at url: URL) -> InstalledAppDescriptor? {
        guard url.pathExtension.lowercased() == "app",
              let plist = readInfoPlist(for: url),
              let bundleID = plist["CFBundleIdentifier"] as? String,
              !bundleID.isEmpty else {
            return nil
        }
        let selfBundleID = Bundle.main.bundleIdentifier ?? "com.tintpane.app"
        guard bundleID != selfBundleID else { return nil }

        let displayName = (plist["CrAppModeShortcutName"] as? String)
            ?? (plist["CFBundleDisplayName"] as? String)
            ?? (plist["CFBundleName"] as? String)
            ?? url.deletingPathExtension().lastPathComponent
        let isChromeApp = plist["CrAppModeShortcutURL"] != nil
        return InstalledAppDescriptor(
            bundleIdentifier: bundleID,
            displayName: displayName,
            appURL: url,
            source: isChromeApp ? .chromeWebApp : .applications
        )
    }

    private static func scanAppBundles(in directory: URL, source: InstalledAppSource) -> [InstalledAppDescriptor] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var results: [InstalledAppDescriptor] = []
        for url in entries where url.pathExtension.lowercased() == "app" {
            guard let plist = readInfoPlist(for: url),
                  let bundleID = plist["CFBundleIdentifier"] as? String,
                  !bundleID.isEmpty else {
                continue
            }
            let displayName = (plist["CrAppModeShortcutName"] as? String)
                ?? (plist["CFBundleDisplayName"] as? String)
                ?? (plist["CFBundleName"] as? String)
                ?? url.deletingPathExtension().lastPathComponent
            results.append(
                InstalledAppDescriptor(
                    bundleIdentifier: bundleID,
                    displayName: displayName,
                    appURL: url,
                    source: source
                )
            )
        }
        return results
    }

    private static func readInfoPlist(for appURL: URL) -> [String: Any]? {
        let plistURL = appURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Info.plist", isDirectory: false)
        guard let data = try? Data(contentsOf: plistURL),
              let raw = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let dict = raw as? [String: Any] else {
            return nil
        }
        return dict
    }
}
