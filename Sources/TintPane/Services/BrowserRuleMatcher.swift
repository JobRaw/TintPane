import ApplicationServices
import CoreGraphics
import Foundation

/// 单窗口规则匹配结果
public struct RuleMatchResult: Sendable, Equatable {
    public let ruleID: UUID
    public let ruleName: String
    public let matchedKeyword: String?
    public let resolvedURL: String?

    public init(
        ruleID: UUID,
        ruleName: String,
        matchedKeyword: String? = nil,
        resolvedURL: String? = nil
    ) {
        self.ruleID = ruleID
        self.ruleName = ruleName
        self.matchedKeyword = matchedKeyword
        self.resolvedURL = resolvedURL
    }
}

/// 双轨规则匹配器：处理整应用规则与浏览器窗口定向页面匹配（轻量无侵入，不唤醒 Chrome 整页无障碍树）
@MainActor
public final class BrowserRuleMatcher {
    private struct CachedURLRecord {
        let titleSnapshot: String
        let resolvedURL: String?
    }

    /// 按窗口编号缓存轻量查址结果，窗口标题变化或窗口关闭时自动失效
    private var urlCache: [CGWindowID: CachedURLRecord] = [:]

    public init() {}

    /// 按规则列表顺序为指定窗口执行匹配
    public func match(
        bundleIdentifier: String,
        windowID: CGWindowID,
        windowTitle: String,
        axWindow: AXUIElement?,
        rules: [AppPrivacyRule]
    ) -> RuleMatchResult? {
        let candidates = rules.filter { $0.isEnabled && $0.bundleIdentifier == bundleIdentifier }
        guard !candidates.isEmpty else { return nil }

        let normalizedTitle = windowTitle.lowercased()
        var cachedURLFetched = false
        var resolvedURL: String?

        for rule in candidates {
            switch rule.triggerMode {
            case .wholeApp:
                return RuleMatchResult(
                    ruleID: rule.id,
                    ruleName: rule.displayName,
                    matchedKeyword: nil,
                    resolvedURL: nil
                )

            case .browserKeywords:
                guard !rule.urlOrTitleKeywords.isEmpty else { continue }

                // 第一优先级（零开销）：直接匹配窗口标题（实时对应浏览器当前激活标签页标题）
                if !normalizedTitle.isEmpty {
                    for keyword in rule.urlOrTitleKeywords {
                        let lowerKeyword = keyword.lowercased()
                        if normalizedTitle.contains(lowerKeyword) {
                            return RuleMatchResult(
                                ruleID: rule.id,
                                ruleName: rule.displayName,
                                matchedKeyword: keyword,
                                resolvedURL: nil
                            )
                        }
                    }
                }

                // 第二优先级（轻量无侵入查址）：仅在配置含域名关键词且标题未命中时，1 跳读取窗口级公开地址并缓存
                let domainKeywords = rule.urlOrTitleKeywords.filter { $0.contains(".") }
                guard !domainKeywords.isEmpty else { continue }

                if !cachedURLFetched {
                    cachedURLFetched = true
                    resolvedURL = readShallowWindowURL(
                        windowID: windowID,
                        windowTitle: windowTitle,
                        axWindow: axWindow
                    )
                }

                if let urlString = resolvedURL?.lowercased(), !urlString.isEmpty {
                    for keyword in domainKeywords {
                        if urlString.contains(keyword.lowercased()) {
                            return RuleMatchResult(
                                ruleID: rule.id,
                                ruleName: rule.displayName,
                                matchedKeyword: keyword,
                                resolvedURL: resolvedURL
                            )
                        }
                    }
                }
            }
        }

        return nil
    }

    /// 清理已关闭窗口的地址缓存
    public func invalidateWindow(_ windowID: CGWindowID) {
        urlCache.removeValue(forKey: windowID)
    }

    /// 清理失效窗口缓存（保留仍在屏的窗口编号）
    public func pruneCache(keeping activeWindowIDs: Set<CGWindowID>) {
        urlCache = urlCache.filter { activeWindowIDs.contains($0.key) }
    }

    /// 清空全部缓存
    public func invalidateAll() {
        urlCache.removeAll()
    }

    // MARK: - 轻量无侵入窗口级地址读取

    private func readShallowWindowURL(
        windowID: CGWindowID,
        windowTitle: String,
        axWindow: AXUIElement?
    ) -> String? {
        if let record = urlCache[windowID], record.titleSnapshot == windowTitle {
            return record.resolvedURL
        }

        guard let axWindow else { return nil }

        // 仅检查顶层窗口与当前焦点节点直接暴露的公开地址属性，绝不深度遍历网页 DOM 或修改 Chrome 内部开关
        let url = extractURLString(from: axWindow)
            ?? extractFocusedElementURL(in: axWindow)

        urlCache[windowID] = CachedURLRecord(titleSnapshot: windowTitle, resolvedURL: url)
        return url
    }

    private func extractURLString(from element: AXUIElement) -> String? {
        for attribute in [kAXURLAttribute as CFString, kAXDocumentAttribute as CFString] {
            var value: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(element, attribute, &value)
            guard err == .success, let value else { continue }

            if let url = value as? URL {
                return url.absoluteString
            }
            if let str = value as? String, !str.isEmpty {
                return str
            }
        }
        return nil
    }

    private func extractFocusedElementURL(in axWindow: AXUIElement) -> String? {
        var focusedValue: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(
            axWindow,
            kAXFocusedUIElementAttribute as CFString,
            &focusedValue
        )
        guard err == .success, let rawElement = focusedValue else {
            return nil
        }
        guard CFGetTypeID(rawElement) == AXUIElementGetTypeID() else {
            return nil
        }
        let focusedElement = unsafeDowncast(rawElement, to: AXUIElement.self)
        return extractURLString(from: focusedElement)
    }
}
