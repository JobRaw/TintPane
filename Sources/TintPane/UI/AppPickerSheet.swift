import AppKit
import Foundation
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// 本机应用真实图标缓存解析器（供设置页规则列表、菜单栏下拉与应用选择器共用）
@MainActor
public enum AppIconResolver {
    private static var cache: [String: NSImage] = [:]

    public static func icon(for bundleIdentifier: String, appURL: URL? = nil) -> NSImage {
        if let cached = cache[bundleIdentifier] {
            return cached
        }

        let resolvedURL = appURL
            ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier)
            ?? ConfigStore.findChromeWebAppURL(for: bundleIdentifier)

        let image: NSImage
        if let resolvedURL {
            image = NSWorkspace.shared.icon(forFile: resolvedURL.path)
        } else {
            image = NSImage(systemSymbolName: "app.dashed", accessibilityDescription: nil)
                ?? NSWorkspace.shared.icon(for: .applicationBundle)
        }
        image.size = NSSize(width: 24, height: 24)
        cache[bundleIdentifier] = image
        return image
    }
}

/// 浏览器定向规则常见站点一键快选模板
public enum BrowserSiteQuickPreset: String, CaseIterable, Identifiable {
    case xTwitter
    case xiaohongshu
    case weibo
    case bilibili
    case zhihu
    case douyin
    case custom

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .xTwitter: return "X / Twitter"
        case .xiaohongshu: return "小红书"
        case .weibo: return "微博"
        case .bilibili: return "B 站"
        case .zhihu: return "知乎"
        case .douyin: return "抖音"
        case .custom: return "自定义站点"
        }
    }

    public var shortNameSuffix: String {
        switch self {
        case .xTwitter: return "X"
        case .xiaohongshu: return "小红书"
        case .weibo: return "微博"
        case .bilibili: return "B 站"
        case .zhihu: return "知乎"
        case .douyin: return "抖音"
        case .custom: return "自定义网页"
        }
    }

    public var defaultKeywords: [String] {
        switch self {
        case .xTwitter: return ["/ X", "/ Twitter", "x.com", "twitter.com"]
        case .xiaohongshu: return ["小红书", "xiaohongshu.com"]
        case .weibo: return ["微博", "weibo.com"]
        case .bilibili: return ["哔哩哔哩", "bilibili.com"]
        case .zhihu: return ["知乎", "zhihu.com"]
        case .douyin: return ["抖音", "douyin.com"]
        case .custom: return []
        }
    }
}

/// 来源过滤枚举
public enum AppPickerSourceFilter: String, CaseIterable, Identifiable {
    case all
    case running
    case chromeWebApp
    case applications

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .all: return "全部"
        case .running: return "正在运行"
        case .chromeWebApp: return "Chrome 网页应用"
        case .applications: return "已安装"
        }
    }
}

/// 应用选择器状态模型（基于 Observation，不依赖 SwiftUIMacros）
@MainActor
@Observable
public final class AppPickerViewModel {
    public var allApps: [InstalledAppDescriptor] = []
    public var searchText: String = ""
    public var sourceFilter: AppPickerSourceFilter = .all
    public var selectedApp: InstalledAppDescriptor?

    // 浏览器定向站点配置状态
    public var chosenTriggerMode: RuleTriggerMode = .wholeApp
    public var selectedSitePreset: BrowserSiteQuickPreset = .xTwitter
    public var customRuleName: String = ""
    public var keywordsInputText: String = ""

    /// 按需懒加载：初始化阶段不扫盘，待用户真正打开“添加应用”选择器时再扫描本机应用
    public init() {}

    public func reloadApps() {
        allApps = ConfigStore.discoverInstalledApps()
    }

    /// 每次弹出选择器前重置上次残留的过滤与选择状态，确保干净开局
    public func resetForPresentation() {
        reloadApps()
        searchText = ""
        sourceFilter = .all
        selectedApp = nil
        chosenTriggerMode = .wholeApp
        selectedSitePreset = .xTwitter
        customRuleName = ""
        keywordsInputText = ""
    }

    /// 注入用户从访达手动挑选的任意目录 .app，自动定位并选中
    public func registerAndSelectCustomApp(_ descriptor: InstalledAppDescriptor) {
        if !allApps.contains(where: { $0.bundleIdentifier == descriptor.bundleIdentifier }) {
            allApps.insert(descriptor, at: 0)
        }
        sourceFilter = .all
        searchText = ""
        selectApp(descriptor)
    }

    public var filteredApps: [InstalledAppDescriptor] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return allApps.filter { app in
            switch sourceFilter {
            case .all:
                break
            case .running:
                if app.source != .running { return false }
            case .chromeWebApp:
                if app.source != .chromeWebApp { return false }
            case .applications:
                if app.source != .applications { return false }
            }

            guard !query.isEmpty else { return true }
            return app.displayName.lowercased().contains(query)
                || app.bundleIdentifier.lowercased().contains(query)
        }
    }

    public var isSelectedAppBrowser: Bool {
        guard let selected = selectedApp else { return false }
        return AppPrivacyRule.knownBrowserBundleIdentifiers.contains(selected.bundleIdentifier)
    }

    public func selectApp(_ app: InstalledAppDescriptor) {
        selectedApp = app
        if AppPrivacyRule.knownBrowserBundleIdentifiers.contains(app.bundleIdentifier) {
            chosenTriggerMode = .browserKeywords
            applySitePreset(.xTwitter, for: app)
        } else {
            chosenTriggerMode = .wholeApp
            customRuleName = app.displayName
            keywordsInputText = ""
        }
    }

    public func applySitePreset(_ preset: BrowserSiteQuickPreset, for app: InstalledAppDescriptor? = nil) {
        selectedSitePreset = preset
        let targetApp = app ?? selectedApp
        let baseName = shortBrowserName(targetApp?.displayName ?? "浏览器")
        customRuleName = "\(baseName) · \(preset.shortNameSuffix)"
        keywordsInputText = preset.defaultKeywords.joined(separator: ", ")
    }

    /// 将当前选择组装为一条可直接写入 ConfigStore 的新规则
    public func buildRule() -> AppPrivacyRule? {
        guard let app = selectedApp else { return nil }

        if chosenTriggerMode == .browserKeywords {
            let keywords = AppPrivacyRule.parseKeywords(from: keywordsInputText)
            let name = customRuleName.trimmingCharacters(in: .whitespacesAndNewlines)
            return AppPrivacyRule(
                displayName: name.isEmpty ? "\(shortBrowserName(app.displayName)) · 定向网页" : name,
                bundleIdentifier: app.bundleIdentifier,
                isEnabled: true,
                triggerMode: .browserKeywords,
                urlOrTitleKeywords: keywords,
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
            ).clamped()
        }

        // 整应用模式：微信自动带 4.x 打字清晰区预设，其余应用按类型贴合默认圆角并统一关闭前台毛玻璃与聚光灯
        if app.bundleIdentifier == "com.tencent.xinWeChat" {
            return .wechatPreset()
        }

        let isWebApp = (app.source == .chromeWebApp)
        let isBrowser = AppPrivacyRule.knownBrowserBundleIdentifiers.contains(app.bundleIdentifier)
        let defaultCornerRadius: Double = isWebApp ? 20.0 : (isBrowser ? 19.0 : 12.0)
        return AppPrivacyRule(
            displayName: isWebApp ? "\(app.displayName)（网页应用）" : app.displayName,
            bundleIdentifier: app.bundleIdentifier,
            isEnabled: true,
            triggerMode: .wholeApp,
            urlOrTitleKeywords: [],
            dimOpacity: 0.65,
            blurEnabled: false,
            blurIntensity: 0.78,
            cornerRadius: defaultCornerRadius,
            spotlightEnabled: false,
            clearRegionEnabled: false,
            clearRegionAnchor: nil,
            clearRegionDimOpacity: 0.30,
            unfocusedDimOpacity: 0.80,
            unfocusedBlurEnabled: true
        ).clamped()
    }

    public func canConfirm(existingWholeAppBundleIDs: Set<String>) -> Bool {
        guard let app = selectedApp else { return false }
        if chosenTriggerMode == .wholeApp {
            return !existingWholeAppBundleIDs.contains(app.bundleIdentifier)
        }
        return !AppPrivacyRule.parseKeywords(from: keywordsInputText).isEmpty
    }

    private func shortBrowserName(_ fullName: String) -> String {
        if fullName.contains("Chrome") { return "Chrome" }
        if fullName.contains("Edge") { return "Edge" }
        if fullName.contains("Safari") { return "Safari" }
        if fullName.contains("Arc") { return "Arc" }
        if fullName.contains("Brave") { return "Brave" }
        return fullName
    }
}

/// 统一应用与浏览器站点选择器 Sheet 视图
public struct AppPickerSheet: View {
    @Bindable var viewModel: AppPickerViewModel
    public let existingWholeAppBundleIDs: Set<String>
    public let onConfirm: (AppPrivacyRule) -> Void
    public let onCancel: () -> Void

    public init(
        viewModel: AppPickerViewModel,
        existingWholeAppBundleIDs: Set<String>,
        onConfirm: @escaping (AppPrivacyRule) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.viewModel = viewModel
        self.existingWholeAppBundleIDs = existingWholeAppBundleIDs
        self.onConfirm = onConfirm
        self.onCancel = onCancel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerBar
            filterBar
            appListSection

            if viewModel.selectedApp != nil && viewModel.isSelectedAppBrowser {
                browserConfigCard
            }

            Divider()
            actionFooter
        }
        .padding(18)
        .frame(width: 600, height: 560)
    }

    private var headerBar: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("添加受保护应用或定向网页")
                    .font(.headline)
                Text("自动识别正在运行应用、常规应用及 Chrome 桌面网页应用")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                viewModel.reloadApps()
            } label: {
                Label("重新扫描", systemImage: "arrow.clockwise")
                    .font(.caption)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    private var filterBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("搜索应用名称或标识（如 微信、小红书、Chrome、企业微信）", text: $viewModel.searchText)
                    .textFieldStyle(.plain)
                if !viewModel.searchText.isEmpty {
                    Button {
                        viewModel.searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color(nsColor: .textBackgroundColor))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
                    )
            )

            Picker("", selection: $viewModel.sourceFilter) {
                ForEach(AppPickerSourceFilter.allCases) { source in
                    Text(source.displayName).tag(source)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
    }

    private var appListSection: some View {
        ScrollView {
            LazyVStack(spacing: 4) {
                if viewModel.filteredApps.isEmpty {
                    Text("未找到匹配的应用")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 36)
                } else {
                    ForEach(viewModel.filteredApps) { app in
                        appRow(app)
                    }
                }
            }
            .padding(4)
        }
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.5))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 1)
                )
        )
    }

    private func appRow(_ app: InstalledAppDescriptor) -> some View {
        let isSelected = viewModel.selectedApp?.bundleIdentifier == app.bundleIdentifier
        let isBrowser = AppPrivacyRule.knownBrowserBundleIdentifiers.contains(app.bundleIdentifier)
        let alreadyAddedWholeApp = !isBrowser && existingWholeAppBundleIDs.contains(app.bundleIdentifier)

        return Button {
            guard !alreadyAddedWholeApp else { return }
            viewModel.selectApp(app)
        } label: {
            HStack(spacing: 10) {
                Image(nsImage: AppIconResolver.icon(for: app.bundleIdentifier, appURL: app.appURL))
                    .resizable()
                    .frame(width: 24, height: 24)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(app.displayName)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(alreadyAddedWholeApp ? .secondary : .primary)
                            .lineLimit(1)

                        sourceBadge(app.source)

                        if isBrowser {
                            Text("支持多站点定向")
                                .font(.system(size: 10, weight: .medium))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                                .foregroundStyle(Color.accentColor)
                        }
                    }

                    Text(app.bundleIdentifier)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }

                Spacer()

                if alreadyAddedWholeApp {
                    Text("已添加")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.14) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(alreadyAddedWholeApp)
        .simultaneousGesture(
            TapGesture(count: 2).onEnded {
                guard !alreadyAddedWholeApp, !isBrowser else { return }
                viewModel.selectApp(app)
                if viewModel.canConfirm(existingWholeAppBundleIDs: existingWholeAppBundleIDs),
                   let rule = viewModel.buildRule() {
                    onConfirm(rule)
                }
            }
        )
    }

    private func sourceBadge(_ source: InstalledAppSource) -> some View {
        let color: Color = {
            switch source {
            case .running: return .green
            case .chromeWebApp: return .purple
            case .applications: return .secondary
            }
        }()
        return Text(source.displayName)
            .font(.system(size: 10, weight: .medium))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(color.opacity(0.14)))
            .foregroundStyle(color)
    }

    private var browserConfigCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("浏览器触发方式")
                    .font(.caption.weight(.semibold))
                Spacer()
                Picker("", selection: $viewModel.chosenTriggerMode) {
                    Text("定向网页（推荐）").tag(RuleTriggerMode.browserKeywords)
                    Text("整个浏览器").tag(RuleTriggerMode.wholeApp)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 220)
            }

            if viewModel.chosenTriggerMode == .browserKeywords {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(BrowserSiteQuickPreset.allCases) { preset in
                            let active = viewModel.selectedSitePreset == preset
                            Button(preset.label) {
                                viewModel.applySitePreset(preset)
                            }
                            .buttonStyle(.bordered)
                            .tint(active ? .accentColor : .secondary)
                            .controlSize(.small)
                        }
                    }
                }

                HStack(spacing: 8) {
                    TextField("规则名称", text: $viewModel.customRuleName)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 150)

                    TextField("标题或域名关键词（英文逗号分隔，如 / X, x.com）", text: $viewModel.keywordsInputText)
                        .textFieldStyle(.roundedBorder)
                }
                .controlSize(.small)
            } else if let bid = viewModel.selectedApp?.bundleIdentifier,
                      existingWholeAppBundleIDs.contains(bid) {
                Text("该浏览器已存在整应用规则，建议改用“定向网页”模式添加站点规则")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.accentColor.opacity(0.07))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(Color.accentColor.opacity(0.22), lineWidth: 1)
                )
        )
    }

    private var actionFooter: some View {
        HStack {
            Button("浏览其他应用…") {
                browseExternalAppBundle()
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .help("手动从访达任意目录选择 .app 应用包")

            if let selected = viewModel.selectedApp {
                Text("已选：\(selected.displayName)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else {
                Text("双击应用可快速添加")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }

            Spacer()

            Button("取消") {
                onCancel()
            }
            .keyboardShortcut(.cancelAction)

            Button("确认添加") {
                if let rule = viewModel.buildRule() {
                    onConfirm(rule)
                }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(!viewModel.canConfirm(existingWholeAppBundleIDs: existingWholeAppBundleIDs))
        }
    }

    private func browseExternalAppBundle() {
        let panel = NSOpenPanel()
        panel.title = "选择要添加保护的应用程序"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)

        if panel.runModal() == .OK,
           let selectedURL = panel.url,
           let descriptor = ConfigStore.inspectAppBundle(at: selectedURL) {
            viewModel.registerAndSelectCustomApp(descriptor)
        }
    }
}
