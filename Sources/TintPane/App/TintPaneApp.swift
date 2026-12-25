import AppKit
import SwiftUI

/// 应用主入口：显式托管 AppKit 应用生命周期，保证纯菜单栏常驻且启动即初始化后台服务
@main
enum TintPaneLauncher {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

/// 菜单栏宿主代理：统筹状态栏图标、极简快调弹窗、右键快捷菜单、独立设置窗口与核心协调中枢
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate {
    let configStore: ConfigStore
    let permissionMonitor: PermissionMonitor
    let windowTracker: WindowTracker
    let overlayPool: OverlayPoolManager
    let hotKeyService: HotKeyAndPeekService
    let coordinator: PrivacyStateCoordinator

    private var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private let popoverViewModel = MenuBarPopoverViewModel()

    private var settingsWindow: NSWindow?
    private let settingsViewModel = SettingsViewModel()

    private var isDuplicateInstance = false
    private var reopenObserver: NSObjectProtocol?

    private static let reopenNotificationName = Notification.Name("com.tintpane.app.reopenRequested")

    override init() {
        let store = ConfigStore()
        let permission = PermissionMonitor()
        let tracker = WindowTracker(configStore: store)
        let pool = OverlayPoolManager()
        let hotKey = HotKeyAndPeekService()

        self.configStore = store
        self.permissionMonitor = permission
        self.windowTracker = tracker
        self.overlayPool = pool
        self.hotKeyService = hotKey
        self.coordinator = PrivacyStateCoordinator(
            configStore: store,
            permissionMonitor: permission,
            windowTracker: tracker,
            overlayPool: pool,
            hotKeyService: hotKey
        )
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 严格单实例守护：防止重复双击启动多个进程造成双重遮罩与热键冲突
        let bundleID = Bundle.main.bundleIdentifier ?? "com.tintpane.app"
        let currentPID = getpid()
        let existingInstances = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != currentPID && !$0.isTerminated }
        if !existingInstances.isEmpty {
            isDuplicateInstance = true
            AppLogger.lifecycle.notice("检测到已有运行中的 TintPane 实例，通知主实例弹出菜单栏并自动退出")
            DistributedNotificationCenter.default().post(
                name: Self.reopenNotificationName,
                object: nil
            )
            NSApp.terminate(nil)
            return
        }

        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
        AppLogger.lifecycle.notice(
            "TintPane 启动完成: version=\(version, privacy: .public), 规则数=\(self.configStore.rules.count, privacy: .public)"
        )

        setupStatusItem()
        setupPopover()
        subscribeReopenNotification()

        coordinator.onStatusAppearanceChanged = { [weak self] in
            self?.updateStatusItemAppearance()
        }

        coordinator.start()
        updateStatusItemAppearance()
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard !isDuplicateInstance else { return }
        if let observer = reopenObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
            reopenObserver = nil
        }
        coordinator.stop()
        configStore.saveImmediately()
        AppLogger.lifecycle.notice("TintPane 已清理遮罩与热键、保存配置并安全退出")
    }

    // MARK: - 弹窗与独立设置窗口焦点联动（精准单规则预览，绝不意外点亮后台副屏摸鱼窗）

    func popoverDidShow(_ notification: Notification) {
        coordinator.setMenuBarPopoverOpen(true)
    }

    func popoverDidClose(_ notification: Notification) {
        coordinator.setMenuBarPopoverOpen(false)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if let win = notification.object as? NSWindow, win === settingsWindow {
            // 聚焦设置窗口期间使其略高于普通遮罩层（2 > 1），彻底避免遮罩混入干扰；切走立刻降回普通层
            win.level = NSWindow.Level(rawValue: 2)
            coordinator.previewingRuleIDInSettings = (settingsViewModel.selectedTab == .rules)
                ? settingsViewModel.selectedRuleID
                : nil
            coordinator.setSettingsWindowFocused(true)
            coordinator.requestWindowRefresh(withSettledFollowUp: true)
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        if let win = notification.object as? NSWindow, win === settingsWindow {
            win.level = .normal
            hotKeyService.setBossKeySuspendedForRecording(false)
            coordinator.setSettingsWindowFocused(false)
            coordinator.requestWindowRefresh(withSettledFollowUp: true)
        }
    }

    func windowDidMove(_ notification: Notification) {
        if let win = notification.object as? NSWindow, win === settingsWindow {
            coordinator.requestFastGeometryRefresh()
        }
    }

    func windowDidResize(_ notification: Notification) {
        if let win = notification.object as? NSWindow, win === settingsWindow {
            coordinator.requestFastGeometryRefresh()
        }
    }

    func windowWillClose(_ notification: Notification) {
        if let win = notification.object as? NSWindow, win === settingsWindow {
            win.level = .normal
            hotKeyService.setBossKeySuspendedForRecording(false)
            coordinator.previewingRuleIDInSettings = nil
            coordinator.setSettingsWindowFocused(false)
            coordinator.requestWindowRefresh(withSettledFollowUp: true)
        }
    }

    private func subscribeReopenNotification() {
        reopenObserver = DistributedNotificationCenter.default().addObserver(
            forName: Self.reopenNotificationName,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.presentPopoverIfNeeded()
            }
        }
    }

    private func presentPopoverIfNeeded() {
        if !popover.isShown {
            togglePopover()
        } else {
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    // MARK: - 状态栏、极简快调弹窗与独立设置窗口

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.target = self
            button.action = #selector(handleStatusItemClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "私幕 (TintPane)"
        }
        statusItem = item
    }

    private func setupPopover() {
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        let hostingController = NSHostingController(
            rootView: MenuBarPopoverView(
                configStore: configStore,
                permissionMonitor: permissionMonitor,
                windowTracker: windowTracker,
                coordinator: coordinator,
                viewModel: popoverViewModel,
                onEditClearRegion: { [weak self] ruleID in
                    self?.triggerRegionEditing(for: ruleID, fromSettingsWindow: false)
                },
                onOpenSettings: { [weak self] in
                    self?.openSettingsWindow()
                },
                onQuit: { [weak self] in
                    self?.quitApplication()
                }
            )
        )
        hostingController.sizingOptions = .preferredContentSize
        popover.contentViewController = hostingController
    }

    private func openSettingsWindow() {
        popover.performClose(nil)
        permissionMonitor.refreshStatus()
        settingsViewModel.ensureValidSelection(in: configStore.rules)

        if settingsWindow == nil {
            let initialContentSize = NSSize(width: 860, height: 660)
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: initialContentSize),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.title = "私幕 · 偏好设置"
            window.contentMinSize = NSSize(width: 780, height: 580)
            window.isReleasedWhenClosed = false
            window.delegate = self

            let hostingController = NSHostingController(
                rootView: SettingsWindowView(
                    configStore: configStore,
                    permissionMonitor: permissionMonitor,
                    hotKeyService: hotKeyService,
                    coordinator: coordinator,
                    viewModel: settingsViewModel,
                    onEditClearRegion: { [weak self] ruleID in
                        self?.triggerRegionEditing(for: ruleID, fromSettingsWindow: true)
                    },
                    onOpenConfigDirectory: { [weak self] in
                        self?.openConfigDirectory()
                    }
                )
            )
            // 由 NSWindow 全权控制窗口尺寸，防止 macOS 26 下 SwiftUI 理想高度把底部工具条顶出可视区造成裁切
            hostingController.sizingOptions = []
            window.contentViewController = hostingController
            window.setContentSize(initialContentSize)
            window.center()
            settingsWindow = window
        }

        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
        coordinator.requestWindowRefresh(withSettledFollowUp: true)
    }

    private func triggerRegionEditing(for ruleID: UUID, fromSettingsWindow: Bool) {
        if let tip = coordinator.beginRegionEditing(for: ruleID, beforePresent: { [weak self] in
            self?.popover.performClose(nil)
            if fromSettingsWindow {
                self?.settingsWindow?.orderOut(nil)
            }
        }) {
            if fromSettingsWindow {
                settingsViewModel.showTransientTip(tip)
            } else {
                popoverViewModel.showTransientTip(tip)
            }
        }
    }

    private func updateStatusItemAppearance() {
        guard let button = statusItem?.button else { return }
        let enabled = configStore.globalSettings.isGlobalEnabled
        let symbolName: String
        if !enabled {
            symbolName = "eye"
        } else if coordinator.isBossLocked {
            symbolName = "lock.fill"
        } else if coordinator.isEffectivePeeking {
            symbolName = "eye"
        } else {
            symbolName = "eye.slash.fill"
        }
        let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "私幕")
        image?.isTemplate = true
        button.image = image
        button.appearsDisabled = !enabled
    }

    @objc
    private func handleStatusItemClick(_ sender: AnyObject?) {
        guard let event = NSApp.currentEvent else {
            togglePopover()
            return
        }

        if event.type == .rightMouseUp || (event.type == .leftMouseUp && event.modifierFlags.contains(.control)) {
            popover.performClose(nil)
            showContextMenu()
        } else {
            togglePopover()
        }
    }

    private func togglePopover() {
        guard let button = statusItem?.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            if overlayPool.isEditingRegion {
                overlayPool.cancelRegionEditing()
            }
            // 每次打开弹窗自动恢复跟随当前活跃窗口，并在抢焦点前快照原本的前台应用
            popoverViewModel.manualSelectedRuleID = nil
            coordinator.prepareForMenuBarPopoverOpen()
            coordinator.refreshNow()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    private func showContextMenu() {
        guard let item = statusItem, let button = item.button else { return }
        let menu = NSMenu()

        let bossTitle = coordinator.isBossLocked
            ? "解除老板键锁定 (\(configStore.globalSettings.bossKey.displayText))"
            : "一键老板键锁定 (\(configStore.globalSettings.bossKey.displayText))"
        let bossItem = NSMenuItem(title: bossTitle, action: #selector(toggleBossLockFromMenu), keyEquivalent: "")
        bossItem.target = self
        menu.addItem(bossItem)

        let toggleTitle = configStore.globalSettings.isGlobalEnabled ? "暂停防窥保护" : "开启防窥保护"
        let toggleItem = NSMenuItem(title: toggleTitle, action: #selector(toggleGlobalProtectionFromMenu), keyEquivalent: "")
        toggleItem.target = self
        menu.addItem(toggleItem)

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(title: "偏好设置…", action: #selector(openSettingsFromMenu), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let openConfigItem = NSMenuItem(title: "在访达中显示配置文件", action: #selector(openConfigDirectoryFromMenu), keyEquivalent: "")
        openConfigItem.target = self
        menu.addItem(openConfigItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出私幕", action: #selector(quitFromMenu), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        item.menu = menu
        button.performClick(nil)
        item.menu = nil
    }

    @objc private func toggleBossLockFromMenu() {
        coordinator.toggleBossLock()
    }

    @objc private func toggleGlobalProtectionFromMenu() {
        configStore.setGlobalEnabled(!configStore.globalSettings.isGlobalEnabled)
    }

    @objc private func openSettingsFromMenu() {
        openSettingsWindow()
    }

    @objc private func openConfigDirectoryFromMenu() {
        openConfigDirectory()
    }

    @objc private func quitFromMenu() {
        quitApplication()
    }

    private func openConfigDirectory() {
        popover.performClose(nil)
        if !FileManager.default.fileExists(atPath: configStore.configFileURL.path) {
            configStore.saveImmediately()
        }
        NSWorkspace.shared.activateFileViewerSelecting([configStore.configFileURL])
    }

    private func quitApplication() {
        popover.performClose(nil)
        NSApp.terminate(nil)
    }
}
