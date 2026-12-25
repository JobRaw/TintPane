import AppKit
import Foundation
import Observation
import SwiftUI

/// 独立偏好设置窗口顶部页签
public enum SettingsTab: String, CaseIterable, Identifiable {
    case rules
    case automation
    case shortcuts

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .rules: return "受保护规则"
        case .automation: return "自动保护与双屏"
        case .shortcuts: return "快捷键与权限"
        }
    }

    public var symbolName: String {
        switch self {
        case .rules: return "macwindow.badge.plus"
        case .automation: return "display.2"
        case .shortcuts: return "command"
        }
    }
}

/// 独立偏好设置窗口状态模型（基于 Observation，零 SwiftUIMacros 依赖）
@MainActor
@Observable
public final class SettingsViewModel {
    public var selectedTab: SettingsTab = .rules
    public var selectedRuleID: UUID?
    public var newKeywordText: String = ""
    public var isPresentingAppPicker: Bool = false
    public var isConfirmingResetDefaults: Bool = false
    public var transientTipMessage: String?

    public let appPickerViewModel = AppPickerViewModel()

    @ObservationIgnored
    private var tipDismissTask: Task<Void, Never>?

    public init() {}

    public func ensureValidSelection(in rules: [AppPrivacyRule]) {
        if let current = selectedRuleID, rules.contains(where: { $0.id == current }) {
            return
        }
        selectedRuleID = rules.first?.id
    }

    public func showTransientTip(_ message: String) {
        transientTipMessage = message
        tipDismissTask?.cancel()
        tipDismissTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(3.5))
            } catch {
                return
            }
            self?.transientTipMessage = nil
        }
    }
}

/// 独立三标签偏好设置窗口视图
public struct SettingsWindowView: View {
    @Bindable var configStore: ConfigStore
    var permissionMonitor: PermissionMonitor
    var hotKeyService: HotKeyAndPeekService
    var coordinator: PrivacyStateCoordinator
    @Bindable var viewModel: SettingsViewModel

    public let onEditClearRegion: (UUID) -> Void
    public let onOpenConfigDirectory: () -> Void

    public init(
        configStore: ConfigStore,
        permissionMonitor: PermissionMonitor,
        hotKeyService: HotKeyAndPeekService,
        coordinator: PrivacyStateCoordinator,
        viewModel: SettingsViewModel,
        onEditClearRegion: @escaping (UUID) -> Void,
        onOpenConfigDirectory: @escaping () -> Void
    ) {
        self.configStore = configStore
        self.permissionMonitor = permissionMonitor
        self.hotKeyService = hotKeyService
        self.coordinator = coordinator
        self.viewModel = viewModel
        self.onEditClearRegion = onEditClearRegion
        self.onOpenConfigDirectory = onOpenConfigDirectory
    }

    public var body: some View {
        VStack(spacing: 0) {
            tabBarHeader
            Divider()

            if coordinator.isBossLocked {
                HStack(spacing: 8) {
                    Image(systemName: "lock.fill")
                        .foregroundStyle(.red)
                    Text("当前处于一键老板键锁定状态，解除锁定后可实时预览防窥调参效果")
                        .font(.caption)
                    Spacer()
                    Button("解除锁定") {
                        coordinator.setBossLocked(false)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 7)
                .background(Color.red.opacity(0.10))
                Divider()
            }

            if let tip = viewModel.transientTipMessage {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(Color.accentColor)
                    Text(tip)
                        .font(.caption)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.accentColor.opacity(0.10))
                Divider()
            }

            Group {
                switch viewModel.selectedTab {
                case .rules:
                    rulesTabContent
                case .automation:
                    automationTabContent
                case .shortcuts:
                    shortcutsTabContent
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            viewModel.ensureValidSelection(in: configStore.rules)
            syncPreviewRuleToCoordinator()
        }
        .onChange(of: viewModel.isPresentingAppPicker) { _, _ in
            coordinator.requestWindowRefresh(withSettledFollowUp: true)
        }
        .sheet(isPresented: $viewModel.isPresentingAppPicker) {
            let existingWholeAppIDs = Set(
                configStore.rules
                    .filter { $0.triggerMode == .wholeApp }
                    .map(\.bundleIdentifier)
            )
            AppPickerSheet(
                viewModel: viewModel.appPickerViewModel,
                existingWholeAppBundleIDs: existingWholeAppIDs,
                onConfirm: { newRule in
                    let effectiveID = configStore.addRule(newRule)
                    viewModel.selectedRuleID = effectiveID ?? newRule.id
                    syncPreviewRuleToCoordinator()
                    viewModel.isPresentingAppPicker = false
                },
                onCancel: {
                    viewModel.isPresentingAppPicker = false
                }
            )
        }
        .alert("恢复出厂默认预设？", isPresented: $viewModel.isConfirmingResetDefaults) {
            Button("取消", role: .cancel) {}
            Button("恢复默认", role: .destructive) {
                configStore.resetToDefaultPresets()
                viewModel.selectedRuleID = configStore.rules.first?.id
                syncPreviewRuleToCoordinator()
                viewModel.showTransientTip("已恢复默认预设规则与快捷键")
            }
        } message: {
            Text("这会重置全部应用规则、自定义清晰区与全局参数为首次启动状态。")
        }
    }

    private func syncPreviewRuleToCoordinator() {
        coordinator.previewingRuleIDInSettings = (viewModel.selectedTab == .rules)
            ? viewModel.selectedRuleID
            : nil
    }

    // MARK: - 顶部三页签切换栏（居中分段式，避免与系统原生窗口标题重复）

    private var tabBarHeader: some View {
        HStack {
            Spacer()

            HStack(spacing: 6) {
                ForEach(SettingsTab.allCases) { tab in
                    let isSelected = viewModel.selectedTab == tab
                    Button {
                        if viewModel.selectedTab == .shortcuts && tab != .shortcuts {
                            hotKeyService.setBossKeySuspendedForRecording(false)
                        }
                        viewModel.selectedTab = tab
                        if tab != .rules && coordinator.isPreviewingUnfocusedShield {
                            coordinator.isPreviewingUnfocusedShield = false
                        }
                        syncPreviewRuleToCoordinator()
                    } label: {
                        Label(tab.title, systemImage: tab.symbolName)
                            .font(.subheadline.weight(isSelected ? .semibold : .medium))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(isSelected ? Color.accentColor.opacity(0.16) : Color.clear)
                            )
                            .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                            .contentShape(Capsule(style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(3)
            .background(
                Capsule(style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor).opacity(0.6))
            )

            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - 页签 1：受保护规则（左右分栏）

    private var rulesTabContent: some View {
        HStack(spacing: 0) {
            rulesSidebar
                .frame(width: 260)
                .frame(maxHeight: .infinity)
            Divider()
            ruleDetailPane
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var rulesSidebar: some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(configStore.rules) { rule in
                        sidebarRuleRow(rule)
                    }
                }
                .padding(10)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            HStack(spacing: 6) {
                Button {
                    viewModel.appPickerViewModel.resetForPresentation()
                    viewModel.isPresentingAppPicker = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 13, weight: .medium))
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("添加受保护应用或浏览器定向规则")

                Button {
                    removeSelectedRule()
                } label: {
                    Image(systemName: "minus")
                        .font(.system(size: 13, weight: .medium))
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(selectedRuleIndex == nil)
                .help("删除选中规则")

                Divider()
                    .frame(height: 16)

                Button {
                    moveSelectedRule(direction: -1)
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 12, weight: .medium))
                        .frame(width: 24, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled((selectedRuleIndex ?? 0) <= 0)
                .help("上移匹配优先级")

                Button {
                    moveSelectedRule(direction: 1)
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 12, weight: .medium))
                        .frame(width: 24, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(selectedRuleIndex == nil || (selectedRuleIndex ?? 0) >= configStore.rules.count - 1)
                .help("下移匹配优先级")

                Spacer()

                Button("重置预设") {
                    viewModel.isConfirmingResetDefaults = true
                }
                .buttonStyle(.borderless)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .frame(height: 40)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.65))
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func sidebarRuleRow(_ rule: AppPrivacyRule) -> some View {
        let isSelected = viewModel.selectedRuleID == rule.id
        return HStack(spacing: 8) {
            Button {
                viewModel.selectedRuleID = rule.id
                viewModel.newKeywordText = ""
                syncPreviewRuleToCoordinator()
            } label: {
                HStack(spacing: 8) {
                    Image(nsImage: AppIconResolver.icon(for: rule.bundleIdentifier))
                        .resizable()
                        .frame(width: 22, height: 22)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(rule.displayName)
                            .font(.subheadline.weight(isSelected ? .semibold : .regular))
                            .lineLimit(1)
                        Text(rule.triggerMode == .wholeApp ? "整应用" : "定向网页 · \(rule.urlOrTitleKeywords.count) 词")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 2)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Toggle(
                "",
                isOn: Binding(
                    get: { rule.isEnabled },
                    set: { _ in configStore.toggleRuleEnabled(id: rule.id) }
                )
            )
            .labelsHidden()
            .controlSize(.mini)
            .toggleStyle(.switch)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isSelected ? Color.accentColor.opacity(0.15) : Color.clear)
        )
    }

    private var selectedRuleIndex: Int? {
        guard let id = viewModel.selectedRuleID else { return nil }
        return configStore.rules.firstIndex(where: { $0.id == id })
    }

    private func removeSelectedRule() {
        guard let idx = selectedRuleIndex else { return }
        let id = configStore.rules[idx].id
        configStore.removeRule(id: id)
        if configStore.rules.isEmpty {
            viewModel.selectedRuleID = nil
        } else {
            let nextIdx = min(idx, configStore.rules.count - 1)
            viewModel.selectedRuleID = configStore.rules[nextIdx].id
        }
        syncPreviewRuleToCoordinator()
    }

    private func moveSelectedRule(direction: Int) {
        guard let idx = selectedRuleIndex else { return }
        let target = idx + direction
        guard target >= 0 && target < configStore.rules.count else { return }
        let destination = direction > 0 ? (target + 1) : target
        configStore.moveRules(fromOffsets: IndexSet(integer: idx), toOffset: destination)
    }

    @ViewBuilder
    private var ruleDetailPane: some View {
        if let idx = selectedRuleIndex {
            let rule = configStore.rules[idx]
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ruleHeaderSection(rule)

                    if rule.triggerMode == .browserKeywords {
                        browserKeywordsCard(rule)
                    }

                    foregroundAppearanceCard(rule)
                    clearRegionCard(rule)
                    unfocusedShieldCard(rule)
                }
                .padding(18)
            }
        } else {
            VStack(spacing: 10) {
                Image(systemName: "macwindow")
                    .font(.largeTitle)
                    .foregroundStyle(.tertiary)
                Text("在左侧选择一条规则，或点击左下角“+”添加应用")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func ruleHeaderSection(_ rule: AppPrivacyRule) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(nsImage: AppIconResolver.icon(for: rule.bundleIdentifier))
                .resizable()
                .frame(width: 38, height: 38)

            VStack(alignment: .leading, spacing: 4) {
                TextField(
                    "规则显示名称",
                    text: Binding(
                        get: { rule.displayName },
                        set: { newName in
                            var updated = rule
                            updated.displayName = newName
                            configStore.updateRule(updated, preserveEditingWhitespace: true)
                        }
                    )
                )
                .textFieldStyle(.roundedBorder)
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: 250)

                Text(rule.bundleIdentifier)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 4) {
                Text("触发模式")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                Picker(
                    "",
                    selection: Binding(
                        get: { rule.triggerMode },
                        set: { newMode in
                            if newMode == .wholeApp && configStore.hasAnotherWholeAppRule(
                                for: rule.bundleIdentifier,
                                excluding: rule.id
                            ) {
                                viewModel.showTransientTip("该应用已存在一条整应用规则，无需重复设置为整应用模式")
                                return
                            }
                            var updated = rule
                            updated.triggerMode = newMode
                            configStore.updateRule(updated)
                            configStore.saveImmediately()
                        }
                    )
                ) {
                    ForEach(RuleTriggerMode.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(width: 164)
            }
        }
    }

    private func browserKeywordsCard(_ rule: AppPrivacyRule) -> some View {
        settingsCard(title: "页面标题 / 域名匹配关键词", subtitle: "浏览器窗口激活标签页命中任意关键词即触发防窥，切回工作标签页瞬间撤罩") {
            VStack(alignment: .leading, spacing: 10) {
                if rule.urlOrTitleKeywords.isEmpty {
                    Text("当前无关键词，该规则暂不会匹配任何浏览器标签页")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else {
                    KeywordFlowTagsView(keywords: rule.urlOrTitleKeywords) { keywordToRemove in
                        var updated = rule
                        updated.urlOrTitleKeywords.removeAll { $0 == keywordToRemove }
                        configStore.updateRule(updated)
                        configStore.saveImmediately()
                    }
                }

                HStack(spacing: 8) {
                    TextField("输入新关键词（支持逗号批量添加，如 / X, x.com）", text: $viewModel.newKeywordText)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit {
                            appendKeywords(to: rule)
                        }

                    Button("添加") {
                        appendKeywords(to: rule)
                    }
                    .buttonStyle(.bordered)
                    .disabled(viewModel.newKeywordText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func appendKeywords(to rule: AppPrivacyRule) {
        let items = AppPrivacyRule.parseKeywords(from: viewModel.newKeywordText)
        guard !items.isEmpty else { return }

        var updated = rule
        updated.urlOrTitleKeywords.append(contentsOf: items)
        configStore.updateRule(updated)
        configStore.saveImmediately()
        viewModel.newKeywordText = ""
    }

    private func foregroundAppearanceCard(_ rule: AppPrivacyRule) -> some View {
        settingsCard(title: "前台防窥外观", subtitle: "窗口处于前台或双屏悬停唤醒状态下的视觉效果（拖动滑块实时预览）") {
            VStack(alignment: .leading, spacing: 10) {
                labeledSliderRow(
                    title: "主防窥区暗度",
                    valueText: "\(Int((rule.dimOpacity * 100).rounded()))%",
                    value: Binding(
                        get: { rule.dimOpacity },
                        set: { val in
                            var updated = rule
                            updated.dimOpacity = val
                            configStore.updateRule(updated)
                        }
                    ),
                    range: 0.0...0.95
                )

                HStack {
                    Toggle(
                        "前台叠加原生毛玻璃",
                        isOn: Binding(
                            get: { rule.blurEnabled },
                            set: { val in
                                var updated = rule
                                updated.blurEnabled = val
                                configStore.updateRule(updated)
                            }
                        )
                    )
                    Spacer()
                    Toggle(
                        "叠加鼠标柔边聚光灯",
                        isOn: Binding(
                            get: { rule.spotlightEnabled },
                            set: { val in
                                var updated = rule
                                updated.spotlightEnabled = val
                                configStore.updateRule(updated)
                            }
                        )
                    )
                }
                .font(.subheadline)

                labeledSliderRow(
                    title: "毛玻璃强度",
                    valueText: "\(Int((rule.blurIntensity * 100).rounded()))%",
                    value: Binding(
                        get: { rule.blurIntensity },
                        set: { val in
                            var updated = rule
                            updated.blurIntensity = val
                            configStore.updateRule(updated)
                        }
                    ),
                    range: 0.1...1.0
                )

                labeledSliderRow(
                    title: "窗口圆角贴合",
                    valueText: "\(Int(rule.cornerRadius.rounded())) pt",
                    value: Binding(
                        get: { rule.cornerRadius.rounded() },
                        set: { val in
                            var updated = rule
                            updated.cornerRadius = val.rounded()
                            configStore.updateRule(updated)
                        }
                    ),
                    range: 0.0...32.0
                )
            }
        }
    }

    private func clearRegionCard(_ rule: AppPrivacyRule) -> some View {
        settingsCard(title: "主窗口清晰豁免区", subtitle: "如微信右下角打字区或 X 中间时间线阅读带；副窗与图片预览窗自动全窗防窥不挖洞") {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Toggle(
                        "启用边缘锚定清晰区",
                        isOn: Binding(
                            get: { rule.clearRegionEnabled },
                            set: { val in
                                var updated = rule
                                updated.clearRegionEnabled = val
                                configStore.updateRule(updated)
                                configStore.saveImmediately()
                            }
                        )
                    )
                    .font(.subheadline)

                    Spacer()

                    Button {
                        onEditClearRegion(rule.id)
                    } label: {
                        Label(
                            rule.clearRegionAnchor != nil ? "调整清晰区范围" : "前往窗口框选清晰区",
                            systemImage: "viewfinder"
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                }

                if rule.clearRegionEnabled {
                    HStack(spacing: 10) {
                        Text("清晰区显现时机")
                            .font(.subheadline)
                            .frame(width: 112, alignment: .leading)
                        Picker(
                            "",
                            selection: Binding(
                                get: { rule.clearRegionVisibilityMode },
                                set: { mode in
                                    var updated = rule
                                    updated.clearRegionVisibilityMode = mode
                                    configStore.updateRule(updated)
                                    configStore.saveImmediately()
                                }
                            )
                        ) {
                            ForEach(ClearRegionVisibilityMode.allCases, id: \.self) { mode in
                                Text(mode.displayName).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(maxWidth: 230)
                        Spacer()
                    }

                    if rule.clearRegionVisibilityMode == .typingOnly {
                        Text("敲键盘打字时自动亮出，停手 4 秒自动合拢（切通讯录、刷朋友圈自动全窗隐藏）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    labeledSliderRow(
                        title: "清晰区独立暗度",
                        valueText: rule.clearRegionDimOpacity < 0.005
                            ? "原亮"
                            : "\(Int((rule.clearRegionDimOpacity * 100).rounded()))%",
                        value: Binding(
                            get: { rule.clearRegionDimOpacity },
                            set: { val in
                                var updated = rule
                                updated.clearRegionDimOpacity = val
                                configStore.updateRule(updated)
                            }
                        ),
                        range: 0.0...0.70
                    )

                    if let anchor = rule.clearRegionAnchor {
                        Text("当前锚定：水平 \(anchor.horizontalMode.displayName) · 垂直 \(anchor.verticalMode.displayName)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.circle.fill")
                                .foregroundStyle(.orange)
                            Text("尚未划定清晰区范围，请点击右侧“前往窗口框选清晰区”后再调整暗度")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                }
            }
        }
    }

    private func unfocusedShieldCard(_ rule: AppPrivacyRule) -> some View {
        settingsCard(title: "失焦 / 超时强防窥外观", subtitle: "切到其他工作窗口时自动合拢清晰区与聚光灯，进入强隐私隐藏态") {
            VStack(alignment: .leading, spacing: 10) {
                labeledSliderRow(
                    title: "强防窥压暗浓度",
                    valueText: "\(Int((rule.unfocusedDimOpacity * 100).rounded()))%",
                    value: Binding(
                        get: { rule.unfocusedDimOpacity },
                        set: { val in
                            var updated = rule
                            updated.unfocusedDimOpacity = val
                            configStore.updateRule(updated)
                        }
                    ),
                    range: 0.2...0.98
                )

                HStack {
                    Toggle(
                        "失焦时同步开启原生深色毛玻璃模糊",
                        isOn: Binding(
                            get: { rule.unfocusedBlurEnabled },
                            set: { val in
                                var updated = rule
                                updated.unfocusedBlurEnabled = val
                                configStore.updateRule(updated)
                            }
                        )
                    )
                    .font(.subheadline)

                    Spacer()

                    Toggle(
                        "实时预览失焦效果",
                        isOn: Binding(
                            get: { coordinator.isPreviewingUnfocusedShield },
                            set: { coordinator.isPreviewingUnfocusedShield = $0 }
                        )
                    )
                    .toggleStyle(.button)
                    .controlSize(.regular)
                    .tint(.indigo)
                }
            }
        }
    }

    // MARK: - 页签 2：自动保护与双屏

    private var automationTabContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                settingsCard(title: "失焦保护与双屏免点击悬停", subtitle: "主屏专心写代码时副屏摸鱼窗全程糊严实，鼠标移入副屏即可免点击滚轮浏览") {
                    VStack(alignment: .leading, spacing: 12) {
                        Toggle(
                            "切换其他应用失焦时立刻合拢清晰区并全窗强防窥",
                            isOn: Binding(
                                get: { configStore.globalSettings.autoShieldOnUnfocus },
                                set: { configStore.globalSettings.autoShieldOnUnfocus = $0 }
                            )
                        )
                        .font(.subheadline)

                        Divider()

                        Toggle(
                            "开启双屏鼠标悬停免点击唤醒",
                            isOn: Binding(
                                get: { configStore.globalSettings.hoverWakeEnabled },
                                set: { configStore.globalSettings.hoverWakeEnabled = $0 }
                            )
                        )
                        .font(.subheadline)
                        .disabled(!configStore.globalSettings.autoShieldOnUnfocus)

                        if configStore.globalSettings.autoShieldOnUnfocus && configStore.globalSettings.hoverWakeEnabled {
                            labeledSliderRow(
                                title: "防横穿误触延迟",
                                valueText: "\(configStore.globalSettings.hoverWakeDelayMs) ms",
                                value: Binding(
                                    get: { Double(configStore.globalSettings.hoverWakeDelayMs) },
                                    set: { configStore.globalSettings.hoverWakeDelayMs = Int($0.rounded()) }
                                ),
                                range: 0...500
                            )

                            labeledSliderRow(
                                title: "移出自动复糊防抖",
                                valueText: "\(configStore.globalSettings.hoverLeaveDelayMs) ms",
                                value: Binding(
                                    get: { Double(configStore.globalSettings.hoverLeaveDelayMs) },
                                    set: { configStore.globalSettings.hoverLeaveDelayMs = Int($0.rounded()) }
                                ),
                                range: 0...1000
                            )
                        }
                    }
                }

                settingsCard(title: "前台超时自动全遮", subtitle: "适合窗口停在前台但人临时离座倒水的场景；微信持续敲字时自动暂缓移出计时防误杀") {
                    VStack(alignment: .leading, spacing: 12) {
                        Toggle(
                            "鼠标离开前台受保护窗口超时自动全遮",
                            isOn: Binding(
                                get: { configStore.globalSettings.autoShieldOnMouseLeave },
                                set: { configStore.globalSettings.autoShieldOnMouseLeave = $0 }
                            )
                        )
                        .font(.subheadline)

                        if configStore.globalSettings.autoShieldOnMouseLeave {
                            labeledSliderRow(
                                title: "鼠标移出超时时长",
                                valueText: "\(Int(configStore.globalSettings.mouseLeaveTimeoutSeconds.rounded())) 秒",
                                value: Binding(
                                    get: { configStore.globalSettings.mouseLeaveTimeoutSeconds.rounded() },
                                    set: { configStore.globalSettings.mouseLeaveTimeoutSeconds = $0.rounded() }
                                ),
                                range: 2...120
                            )
                        }

                        Divider()

                        Toggle(
                            "全局键鼠静置超时自动全遮",
                            isOn: Binding(
                                get: { configStore.globalSettings.autoShieldOnIdle },
                                set: { configStore.globalSettings.autoShieldOnIdle = $0 }
                            )
                        )
                        .font(.subheadline)

                        if configStore.globalSettings.autoShieldOnIdle {
                            labeledSliderRow(
                                title: "键鼠静置超时时长",
                                valueText: "\(Int(configStore.globalSettings.idleTimeoutSeconds.rounded())) 秒",
                                value: Binding(
                                    get: { configStore.globalSettings.idleTimeoutSeconds.rounded() },
                                    set: { configStore.globalSettings.idleTimeoutSeconds = $0.rounded() }
                                ),
                                range: 3...300
                            )
                        }
                    }
                }

                settingsCard(title: "鼠标柔边聚光灯尺寸", subtitle: "控制聚光灯内圈完全清晰区域与外圈光学柔边羽化范围") {
                    VStack(alignment: .leading, spacing: 10) {
                        labeledSliderRow(
                            title: "内圈清晰半径",
                            valueText: "\(Int(configStore.globalSettings.spotlightInnerRadius.rounded())) pt",
                            value: Binding(
                                get: { configStore.globalSettings.spotlightInnerRadius.rounded() },
                                set: { val in
                                    let rounded = val.rounded()
                                    var updated = configStore.globalSettings
                                    updated.spotlightInnerRadius = rounded
                                    if updated.spotlightOuterRadius < rounded + 24 {
                                        updated.spotlightOuterRadius = rounded + 24
                                    }
                                    configStore.globalSettings = updated
                                }
                            ),
                            range: 24...200
                        )

                        labeledSliderRow(
                            title: "外圈羽化半径",
                            valueText: "\(Int(configStore.globalSettings.spotlightOuterRadius.rounded())) pt",
                            value: Binding(
                                get: { configStore.globalSettings.spotlightOuterRadius.rounded() },
                                set: { configStore.globalSettings.spotlightOuterRadius = $0.rounded() }
                            ),
                            range: (configStore.globalSettings.spotlightInnerRadius.rounded() + 24)...420
                        )
                    }
                }
            }
            .padding(18)
        }
    }

    // MARK: - 页签 3：快捷键与权限

    private var shortcutsTabContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                settingsCard(title: "全局防窥快捷键", subtitle: "老板键采用原生热键接口零额外权限，严格锁死双屏窗口并同步禁用悬停与透视") {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("一键全局老板键")
                                    .font(.subheadline.weight(.medium))
                                Text("点击右侧按钮后直接按下新组合键")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()

                            ShortcutRecorderView(
                                combo: configStore.globalSettings.bossKey,
                                onRecordingChanged: { recording in
                                    hotKeyService.setBossKeySuspendedForRecording(recording)
                                },
                                onRecorded: { newCombo in
                                    configStore.globalSettings.bossKey = newCombo
                                    configStore.saveImmediately()
                                }
                            )
                            .frame(width: 210, height: 28)

                            Button("恢复默认") {
                                configStore.globalSettings.bossKey = .defaultBossKey
                                configStore.saveImmediately()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.regular)
                        }

                        if hotKeyService.bossKeyRegistrationFailed {
                            HStack(spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                Text("当前老板键已被系统或其他软件占用，请点击录制框更换其他组合键")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            }
                        }

                        Divider()

                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("按住临时透视键")
                                    .font(.subheadline.weight(.medium))
                                Text("按住瞬间透明看清内容、松手即恢复；精准区分左右键不误触")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Picker(
                                "",
                                selection: Binding(
                                    get: { configStore.globalSettings.peekModifier },
                                    set: { newMod in
                                        configStore.globalSettings.peekModifier = newMod
                                        configStore.saveImmediately()
                                    }
                                )
                            ) {
                                ForEach(PeekModifierKey.allCases, id: \.self) { mod in
                                    Text(mod.displayName).tag(mod)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 180)
                        }
                    }
                }

                settingsCard(title: "系统权限与配置文件", subtitle: "私幕仅依赖一次“辅助功能”授权，绝不申请“屏幕录制”与“输入监控”权限") {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Image(
                                systemName: permissionMonitor.isAccessibilityTrusted
                                    ? "checkmark.shield.fill"
                                    : "exclamationmark.shield.fill"
                            )
                            .font(.title3)
                            .foregroundStyle(permissionMonitor.isAccessibilityTrusted ? .green : .orange)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(permissionMonitor.isAccessibilityTrusted ? "“辅助功能”权限已授权" : "尚未授予“辅助功能”权限")
                                    .font(.subheadline.weight(.medium))
                                Text("用于无感感知微信、小红书与浏览器标签页窗口边界，不会触发紫色录屏圆点")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }

                            Spacer()

                            Button(permissionMonitor.isAccessibilityTrusted ? "重新检查" : "前往授权") {
                                if permissionMonitor.isAccessibilityTrusted {
                                    permissionMonitor.refreshStatus()
                                } else {
                                    permissionMonitor.requestPermissionAndOpenSettings()
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(permissionMonitor.isAccessibilityTrusted ? .secondary : .accentColor)
                            .controlSize(.regular)
                        }

                        Divider()

                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("本地配置文件")
                                    .font(.subheadline.weight(.medium))
                                Text(configStore.configFileURL.path)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer()
                            Button("在访达中显示") {
                                onOpenConfigDirectory()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.regular)
                        }
                    }
                }
            }
            .padding(18)
        }
    }

    // MARK: - 通用卡片与滑块组件

    private func settingsCard<Content: View>(
        title: String,
        subtitle: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.65))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(Color(nsColor: .separatorColor).opacity(0.45), lineWidth: 1)
                )
        )
    }

    private func labeledSliderRow(
        title: String,
        valueText: String,
        value: Binding<Double>,
        range: ClosedRange<Double>
    ) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.subheadline)
                .frame(width: 112, alignment: .leading)
            Slider(value: value, in: range)
                .controlSize(.small)
            Text(valueText)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 56, alignment: .trailing)
        }
    }
}

/// 简洁自适应折行的关键词胶囊标签列表（纯原生 SwiftUI Layout，支持任意数量关键词删除）
private struct KeywordFlowTagsView: View {
    let keywords: [String]
    let onRemove: (String) -> Void

    var body: some View {
        KeywordFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
            ForEach(keywords, id: \.self) { keyword in
                HStack(spacing: 4) {
                    Text(keyword)
                        .font(.caption.monospaced())
                    Button {
                        onRemove(keyword)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("删除关键词")
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    Capsule()
                        .fill(Color.accentColor.opacity(0.13))
                )
            }
        }
    }
}

/// 轻量自适应换行布局容器（macOS 14+ 原生 Layout 协议）
private struct KeywordFlowLayout: Layout {
    let horizontalSpacing: CGFloat
    let verticalSpacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? 420
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            rowHeight = max(rowHeight, size.height)
            x += size.width + horizontalSpacing
        }
        return CGSize(width: maxWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            rowHeight = max(rowHeight, size.height)
            x += size.width + horizontalSpacing
        }
    }
}
