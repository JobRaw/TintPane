import AppKit
import Foundation
import Observation
import SwiftUI

/// 极简菜单栏快调弹窗局部状态（基于 Observation，不依赖 SwiftUIMacros）
@MainActor
@Observable
public final class MenuBarPopoverViewModel {
    /// 用户在快调下拉菜单中手动选中的规则 ID（为 nil 时自动跟随当前最活跃命中规则）
    public var manualSelectedRuleID: UUID?
    /// 紧凑操作提示消息（自动定时消失）
    public var transientTipMessage: String?

    @ObservationIgnored
    private var tipDismissTask: Task<Void, Never>?

    public init() {}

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

/// 正式版极简聚焦菜单栏快调弹窗
/// 聚焦日常最高频动作：总开关、一键老板键、当前活跃规则暗度/清晰区/聚光灯快调，以及直达偏好设置窗口
public struct MenuBarPopoverView: View {
    @Bindable var configStore: ConfigStore
    var permissionMonitor: PermissionMonitor
    var windowTracker: WindowTracker
    var coordinator: PrivacyStateCoordinator
    var viewModel: MenuBarPopoverViewModel

    public let onEditClearRegion: (UUID) -> Void
    public let onOpenSettings: () -> Void
    public let onQuit: () -> Void

    public init(
        configStore: ConfigStore,
        permissionMonitor: PermissionMonitor,
        windowTracker: WindowTracker,
        coordinator: PrivacyStateCoordinator,
        viewModel: MenuBarPopoverViewModel,
        onEditClearRegion: @escaping (UUID) -> Void,
        onOpenSettings: @escaping () -> Void,
        onQuit: @escaping () -> Void
    ) {
        self.configStore = configStore
        self.permissionMonitor = permissionMonitor
        self.windowTracker = windowTracker
        self.coordinator = coordinator
        self.viewModel = viewModel
        self.onEditClearRegion = onEditClearRegion
        self.onOpenSettings = onOpenSettings
        self.onQuit = onQuit
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            headerSection

            if !permissionMonitor.isAccessibilityTrusted {
                permissionBanner
            }

            if let tip = viewModel.transientTipMessage {
                transientTipBanner(tip)
            }

            bossKeyButton

            Divider()

            focusedRuleSection

            Divider()

            footerSection
        }
        .padding(14)
        .frame(width: 356)
    }

    // MARK: - 顶部总控区

    private var headerSection: some View {
        HStack(spacing: 10) {
            Image(systemName: headerSymbolName)
                .font(.title3)
                .foregroundStyle(headerSymbolColor)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 2) {
                Text("私幕 · TintPane")
                    .font(.headline)
                Text(compactStatusSubtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            Toggle(
                "",
                isOn: Binding(
                    get: { configStore.globalSettings.isGlobalEnabled },
                    set: { configStore.setGlobalEnabled($0) }
                )
            )
            .labelsHidden()
            .toggleStyle(.switch)
        }
    }

    private var headerSymbolName: String {
        if !configStore.globalSettings.isGlobalEnabled { return "eye" }
        if coordinator.isBossLocked { return "lock.fill" }
        if coordinator.isEffectivePeeking { return "eye" }
        return "eye.slash.fill"
    }

    private var headerSymbolColor: Color {
        if !configStore.globalSettings.isGlobalEnabled { return .secondary }
        if coordinator.isBossLocked { return .red }
        return Color.accentColor
    }

    private var compactStatusSubtitle: String {
        if !configStore.globalSettings.isGlobalEnabled {
            return "防窥保护已暂停"
        }
        if !permissionMonitor.isAccessibilityTrusted {
            return "需要“辅助功能”权限"
        }
        if coordinator.isBossLocked {
            return "老板键锁定中 · 悬停与透视已禁用"
        }
        let total = windowTracker.trackedWindows.count
        guard total > 0 else {
            return "保护就绪 · 当前无命中窗口"
        }
        let awakeCount = coordinator.windowPhases.values.filter { $0 == .hoverAwake }.count
        if awakeCount > 0 {
            return "已保护 \(total) 窗 · \(awakeCount) 窗悬停唤醒中"
        }
        return "正在双屏保护 \(total) 个窗口"
    }

    // MARK: - 权限与提示横幅

    private var permissionBanner: some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "hand.raised.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("尚未授予“辅助功能”权限")
                    .font(.caption.weight(.semibold))
                Text("仅用于定位窗口；若列表已开请点「−」移除重加")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("去授权") {
                permissionMonitor.requestPermissionAndOpenSettings()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(9)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.orange.opacity(0.12))
        )
    }

    private func transientTipBanner(_ text: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "info.circle.fill")
                .foregroundStyle(Color.accentColor)
                .font(.caption)
            Text(text)
                .font(.caption2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.accentColor.opacity(0.12))
        )
    }

    // MARK: - 一键老板键按钮

    private var bossKeyButton: some View {
        Button {
            coordinator.toggleBossLock()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: coordinator.isBossLocked ? "lock.open.fill" : "lock.fill")
                Text(coordinator.isBossLocked ? "解除老板键锁定" : "一键老板键锁定")
                    .font(.subheadline.weight(.medium))
                Spacer()
                Text(configStore.globalSettings.bossKey.displayText)
                    .font(.caption.monospaced())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.white.opacity(0.18)))
            }
            .padding(.horizontal, 2)
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .tint(coordinator.isBossLocked ? .red : .accentColor)
        .controlSize(.regular)
        .disabled(!configStore.globalSettings.isGlobalEnabled)
    }

    // MARK: - 自动聚焦当前规则快调卡片

    private var focusedRule: AppPrivacyRule? {
        if let manualID = viewModel.manualSelectedRuleID,
           let matched = configStore.rules.first(where: { $0.id == manualID }) {
            return matched
        }

        // 优先自动对准打开菜单栏前刚处于前台的应用规则，其次悬停唤醒或首个命中窗口，最后首条启用规则
        if let preferredID = coordinator.preferredRuleIDForPopover,
           let rule = configStore.rules.first(where: { $0.id == preferredID }) {
            return rule
        }

        return configStore.rules.first(where: \.isEnabled) ?? configStore.rules.first
    }

    @ViewBuilder
    private var focusedRuleSection: some View {
        if let rule = focusedRule {
            let liveCount = windowTracker.trackedWindows.filter { $0.matchedRuleID == rule.id }.count
            let activeRuleIDs = Set(windowTracker.trackedWindows.compactMap(\.matchedRuleID))
            let isGlobalPaused = !configStore.globalSettings.isGlobalEnabled
            VStack(alignment: .leading, spacing: 10) {
                if coordinator.isBossLocked {
                    HStack(spacing: 6) {
                        Image(systemName: "lock.fill")
                            .font(.caption2)
                        Text("老板键锁定中，解除后实时预览调参效果")
                            .font(.caption2)
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(.red)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.red.opacity(0.10))
                    )
                } else if isGlobalPaused {
                    HStack(spacing: 6) {
                        Image(systemName: "pause.circle.fill")
                            .font(.caption2)
                        Text("防窥总开关已暂停，以下调整将在开启后生效")
                            .font(.caption2)
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.secondary.opacity(0.10))
                    )
                }

                // 标题与快速切换下拉菜单
                HStack(spacing: 8) {
                    Menu {
                        ForEach(configStore.rules) { item in
                            Button {
                                viewModel.manualSelectedRuleID = item.id
                                coordinator.markPopoverActivelyAdjustingRule(item.id)
                            } label: {
                                HStack {
                                    Text(activeRuleIDs.contains(item.id) ? "\(item.displayName) · 保护中" : item.displayName)
                                    if item.id == rule.id {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(nsImage: AppIconResolver.icon(for: rule.bundleIdentifier))
                                .resizable()
                                .frame(width: 18, height: 18)
                            Text(rule.displayName)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()

                    if liveCount > 0 {
                        Text("保护中")
                            .font(.system(size: 10, weight: .medium))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.green.opacity(0.15)))
                            .foregroundStyle(.green)
                    }

                    Spacer()

                    Toggle(
                        "",
                        isOn: Binding(
                            get: { rule.isEnabled },
                            set: { _ in
                                coordinator.markPopoverActivelyAdjustingRule(rule.id)
                                configStore.toggleRuleEnabled(id: rule.id)
                            }
                        )
                    )
                    .labelsHidden()
                    .controlSize(.small)
                    .toggleStyle(.switch)
                }

                // 主区暗度快调滑块（区间与设置页严格统一）
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Text("主区暗度")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 60, alignment: .leading)
                        Slider(
                            value: Binding(
                                get: { rule.dimOpacity },
                                set: { newValue in
                                    coordinator.markPopoverActivelyAdjustingRule(rule.id)
                                    var updated = rule
                                    updated.dimOpacity = newValue
                                    configStore.updateRule(updated)
                                }
                            ),
                            in: 0.0...0.95
                        )
                        .controlSize(.small)
                        Text("\(Int((rule.dimOpacity * 100).rounded()))%")
                            .font(.caption.monospacedDigit())
                            .frame(width: 32, alignment: .trailing)
                    }

                    if rule.clearRegionEnabled && rule.clearRegionAnchor != nil {
                        HStack(spacing: 8) {
                            Text("清晰区暗度")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(width: 60, alignment: .leading)
                            Slider(
                                value: Binding(
                                    get: { rule.clearRegionDimOpacity },
                                    set: { newValue in
                                        coordinator.markPopoverActivelyAdjustingRule(rule.id)
                                        var updated = rule
                                        updated.clearRegionDimOpacity = newValue
                                        configStore.updateRule(updated)
                                    }
                                ),
                                in: 0.0...0.70
                            )
                            .controlSize(.small)
                            Text("\(Int((rule.clearRegionDimOpacity * 100).rounded()))%")
                                .font(.caption.monospacedDigit())
                                .frame(width: 32, alignment: .trailing)
                        }
                    }

                    HStack(spacing: 10) {
                        Toggle(
                            "毛玻璃",
                            isOn: Binding(
                                get: { rule.blurEnabled },
                                set: { newValue in
                                    coordinator.markPopoverActivelyAdjustingRule(rule.id)
                                    var updated = rule
                                    updated.blurEnabled = newValue
                                    configStore.updateRule(updated)
                                }
                            )
                        )
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                        .font(.caption)

                        Toggle(
                            "聚光灯",
                            isOn: Binding(
                                get: { rule.spotlightEnabled },
                                set: { newValue in
                                    coordinator.markPopoverActivelyAdjustingRule(rule.id)
                                    var updated = rule
                                    updated.spotlightEnabled = newValue
                                    configStore.updateRule(updated)
                                }
                            )
                        )
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                        .font(.caption)

                        Spacer()

                        Button {
                            onEditClearRegion(rule.id)
                        } label: {
                            Label(
                                (rule.clearRegionEnabled && rule.clearRegionAnchor != nil) ? "调整清晰区" : "框选清晰区",
                                systemImage: "viewfinder"
                            )
                            .font(.caption.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                    }
                }
                .disabled(!rule.isEnabled)
                .opacity((rule.isEnabled && !isGlobalPaused) ? 1.0 : 0.55)
            }
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor).opacity(0.72))
            )
        } else {
            HStack {
                Text("尚未添加任何防窥规则")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("去添加") {
                    onOpenSettings()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor).opacity(0.72))
            )
        }
    }

    // MARK: - 底部精简栏

    private var footerSection: some View {
        HStack(spacing: 8) {
            Text("按住 \(configStore.globalSettings.peekModifier.displayName) 透视")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)

            Spacer()

            Button {
                onOpenSettings()
            } label: {
                Label("偏好设置…", systemImage: "gearshape")
                    .font(.caption)
            }
            .buttonStyle(.borderless)

            Text("·")
                .font(.caption)
                .foregroundStyle(.quaternary)

            Button("退出") {
                onQuit()
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .font(.caption)
        }
    }
}
