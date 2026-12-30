import AppKit
import ApplicationServices
import Foundation
import Observation

/// 系统“辅助功能”权限实时监测服务
/// 仅在未授权期间以低频轮询等待授权生效，授权完成后自动停止轮询，零后台空转
@MainActor
@Observable
public final class PermissionMonitor {
    public private(set) var isAccessibilityTrusted: Bool = false

    /// 授权状态发生实际切换时触发（供窗口追踪引擎自动启停）
    @ObservationIgnored
    public var onTrustStateChanged: ((Bool) -> Void)?

    @ObservationIgnored
    private var hasCheckedOnce: Bool = false
    @ObservationIgnored
    private var pollingTask: Task<Void, Never>?

    public init() {}

    /// 启动初始权限检测；若尚未授权则开启 1.5 秒轻轮询直到用户完成授权
    public func startMonitoring() {
        refreshStatus(forceNotify: false)
        if !isAccessibilityTrusted {
            startPollingIfNeeded()
        }
    }

    /// 停止权限轮询（应用退出时调用）
    public func stopMonitoring() {
        pollingTask?.cancel()
        pollingTask = nil
    }

    /// 主动刷新一次系统辅助功能授权状态
    @discardableResult
    public func refreshStatus(forceNotify: Bool = false) -> Bool {
        let trusted = AXIsProcessTrusted()
        let changed = !hasCheckedOnce || (trusted != isAccessibilityTrusted)
        isAccessibilityTrusted = trusted
        hasCheckedOnce = true

        if changed {
            AppLogger.permission.notice("辅助功能授权状态变更: trusted=\(trusted, privacy: .public)")
            if trusted {
                pollingTask?.cancel()
                pollingTask = nil
            } else {
                startPollingIfNeeded()
            }
            onTrustStateChanged?(trusted)
        } else if forceNotify {
            onTrustStateChanged?(trusted)
        }
        return trusted
    }

    /// 弹出系统辅助功能授权提示，并直接跳转到“系统设置 → 隐私与安全性 → 辅助功能”
    public func requestPermissionAndOpenSettings() {
        AppLogger.permission.notice("用户触发辅助功能授权引导")
        // 使用公开稳定键名字符串，规避 Swift 6 严格并发下引用全局 C 变量的并发警告
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(options)

        if trusted {
            refreshStatus()
            return
        }

        if let settingsURL = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        ) {
            let opened = NSWorkspace.shared.open(settingsURL)
            if !opened {
                AppLogger.permission.error("打开系统辅助功能设置页失败")
            }
        }
        startPollingIfNeeded()
    }

    private func startPollingIfNeeded() {
        guard pollingTask == nil else { return }
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(1500))
                } catch {
                    break
                }
                guard let self else { break }
                if self.refreshStatus() {
                    break
                }
            }
        }
    }
}
