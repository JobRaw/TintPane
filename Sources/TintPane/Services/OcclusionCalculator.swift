import AppKit
import CoreGraphics
import Foundation

/// 系统当前在屏窗口的轻量几何快照（仅读取公开结构元数据，不触碰标题、不触发屏幕录制权限）
public struct SystemWindowEntry: Sendable, Equatable {
    public let windowID: CGWindowID
    public let ownerPID: pid_t
    public let layer: Int
    /// CoreGraphics 全局坐标（主基准屏左上角为原点，Y 轴向下）
    public let cgBounds: CGRect
    public let alpha: Double

    public init(
        windowID: CGWindowID,
        ownerPID: pid_t,
        layer: Int,
        cgBounds: CGRect,
        alpha: Double
    ) {
        self.windowID = windowID
        self.ownerPID = ownerPID
        self.layer = layer
        self.cgBounds = cgBounds
        self.alpha = alpha
    }
}

/// 多显示器统一坐标换算与上层窗口遮挡交集计算服务
@MainActor
public enum OcclusionCalculator {
    /// 常规遮挡窗口最大层级阈值（严格低于程序坞 dockWindow = 20，杜绝程序坞全屏神奇效果透明动画层、菜单栏与控制中心误撤底层遮罩）
    private static let maxOccluderLayer = Int(CGWindowLevelForKey(.dockWindow))

    /// 绝不参与实体窗口压盖扣空的系统桌面外壳与窗口管理守护进程标识
    private static let ignoredSystemBundleIDs: Set<String> = [
        "com.apple.dock",
        "com.apple.Wallpaper",
        "com.apple.controlcenter",
        "com.apple.notificationcenterui",
        "com.apple.WindowManager",
        "com.apple.systemuiserver"
    ]

    /// 缓存进程 PID 是否属于应跳过的系统桌面外壳/合成器伪进程，避免每帧重复查询
    private static var ignoredSystemPIDCache: [pid_t: Bool] = [:]

    /// 进程退出时清理对应的系统进程过滤缓存，防 PID 复用陈旧命中
    public static func invalidatePIDCache(for pid: pid_t) {
        ignoredSystemPIDCache.removeValue(forKey: pid)
    }

    /// 判定指定 PID 是否属于程序坞、壁纸、台前调度或 WindowServer 等非实体业务遮挡进程
    private static func isIgnoredSystemProcess(pid: pid_t) -> Bool {
        if let cached = ignoredSystemPIDCache[pid] {
            return cached
        }
        if ignoredSystemPIDCache.count > 256 {
            ignoredSystemPIDCache.removeAll(keepingCapacity: true)
        }
        guard let app = NSRunningApplication(processIdentifier: pid) else {
            // 无对应 NSRunningApplication 的进程（如 Window Server 内部合成层）不计为遮挡；不写入缓存以防刚冷启动进程尚未完成注册
            return true
        }
        let ignored: Bool
        if let bid = app.bundleIdentifier, ignoredSystemBundleIDs.contains(bid) {
            ignored = true
        } else {
            ignored = false
        }
        ignoredSystemPIDCache[pid] = ignored
        return ignored
    }

    /// 获取系统 0 号主基准屏（带菜单栏、原点为 (0, 0)）的高度
    /// 严禁使用会随焦点切换而跳变的 NSScreen.main，防止双屏坐标错位
    public static func primaryScreenHeight() -> CGFloat {
        if let zeroOriginScreen = NSScreen.screens.first(where: { $0.frame.origin == .zero }) {
            return zeroOriginScreen.frame.height
        }
        return NSScreen.screens.first?.frame.height ?? 0
    }

    /// 将 CoreGraphics / Accessibility 左上角坐标系矩形转换为 AppKit 左下角全局坐标矩形
    public static func cgRectToAppKit(_ cgRect: CGRect, primaryHeight: CGFloat? = nil) -> CGRect {
        let baseHeight = primaryHeight ?? primaryScreenHeight()
        guard baseHeight > 0 else { return cgRect }
        let appKitY = baseHeight - cgRect.origin.y - cgRect.height
        return CGRect(
            x: cgRect.origin.x,
            y: appKitY,
            width: cgRect.width,
            height: cgRect.height
        )
    }

    /// 判定给定 AppKit 全局窗口矩形主要位于哪一块屏幕（返回“主屏”或“副屏”）
    public static func screenLabel(for appKitRect: CGRect) -> String {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return "主屏" }

        let primaryScreen = screens.first(where: { $0.frame.origin == .zero }) ?? screens[0]
        let center = CGPoint(x: appKitRect.midX, y: appKitRect.midY)

        if primaryScreen.frame.contains(center) {
            return "主屏"
        }

        let secondaryScreens = screens.filter { $0 != primaryScreen }
        for (index, screen) in secondaryScreens.enumerated() {
            if screen.frame.contains(center) {
                return secondaryScreens.count == 1 ? "副屏" : "副屏 \(index + 1)"
            }
        }

        // 若窗口中心点刚好落于屏幕间隙外，按最大交集面积归属屏幕
        var bestScreen = primaryScreen
        var bestArea: CGFloat = 0
        for screen in screens {
            let overlap = screen.frame.intersection(appKitRect)
            if !overlap.isNull {
                let area = overlap.width * overlap.height
                if area > bestArea {
                    bestArea = area
                    bestScreen = screen
                }
            }
        }

        if bestScreen == primaryScreen {
            return "主屏"
        }
        if let idx = secondaryScreens.firstIndex(of: bestScreen) {
            return secondaryScreens.count == 1 ? "副屏" : "副屏 \(idx + 1)"
        }
        return "副屏"
    }

    /// 采集当前屏幕全部可见窗口（按系统从前到后叠放顺序返回，零屏幕录制权限）
    public static func captureOnScreenWindows() -> [SystemWindowEntry] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let rawList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        var entries: [SystemWindowEntry] = []
        entries.reserveCapacity(rawList.count)

        for dict in rawList {
            guard let windowNumber = dict[kCGWindowNumber as String] as? UInt32,
                  let ownerPID = dict[kCGWindowOwnerPID as String] as? Int32,
                  let layer = dict[kCGWindowLayer as String] as? Int,
                  let boundsDict = dict[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict) else {
                continue
            }

            let alpha = (dict[kCGWindowAlpha as String] as? Double) ?? 1.0
            entries.append(
                SystemWindowEntry(
                    windowID: CGWindowID(windowNumber),
                    ownerPID: pid_t(ownerPID),
                    layer: layer,
                    cgBounds: bounds,
                    alpha: alpha
                )
            )
        }
        return entries
    }

    /// 计算排在目标窗口之前的其他实体窗口对目标窗口造成的压盖区域
    /// 保留上层窗口完整局部坐标与估算圆角，使圆角外侧不露亮三角；
    /// 对物理层级已高于遮罩层（layer > targetLayer + 1）的窗口仅保留命中屏蔽而不挖洞，彻底杜绝原生圆角外侧漏角
    public static func computeOcclusions(
        for targetWindowID: CGWindowID,
        targetFrameAppKit: CGRect,
        targetLayer: Int,
        excludedWindowIDs: Set<CGWindowID>,
        frontToBackWindows: [SystemWindowEntry],
        primaryHeight: CGFloat? = nil,
        knownTargetIndex: Int? = nil
    ) -> [OcclusionRegion] {
        guard targetFrameAppKit.width > 0, targetFrameAppKit.height > 0 else {
            return []
        }

        let targetIndex: Int
        if let known = knownTargetIndex,
           known >= 0,
           known < frontToBackWindows.count,
           frontToBackWindows[known].windowID == targetWindowID {
            targetIndex = known
        } else if let found = frontToBackWindows.firstIndex(where: { $0.windowID == targetWindowID }) {
            targetIndex = found
        } else {
            return []
        }

        guard targetIndex > 0 else {
            return []
        }

        let baseHeight = primaryHeight ?? primaryScreenHeight()
        var regions: [OcclusionRegion] = []

        for idx in 0..<targetIndex {
            let entry = frontToBackWindows[idx]
            // 排除本应用遮罩面板、系统空进程、隐形窗、程序坞/合成器透明层以及 >= dockWindow 的系统高层
            guard !excludedWindowIDs.contains(entry.windowID),
                  entry.ownerPID > 0,
                  entry.alpha > 0.01,
                  entry.layer >= targetLayer,
                  entry.layer < maxOccluderLayer,
                  entry.cgBounds.width >= 30,
                  entry.cgBounds.height >= 30,
                  !isIgnoredSystemProcess(pid: entry.ownerPID) else {
                continue
            }

            let occluderAppKit = cgRectToAppKit(entry.cgBounds, primaryHeight: baseHeight)
            let overlap = occluderAppKit.intersection(targetFrameAppKit)
            guard !overlap.isNull, overlap.width >= 2, overlap.height >= 2 else {
                continue
            }

            // 保留上层窗口在目标窗口局部坐标系下的完整外框，保证圆角仅落在上层窗口真正的四个角
            let localFullFrame = CGRect(
                x: occluderAppKit.minX - targetFrameAppKit.minX,
                y: occluderAppKit.minY - targetFrameAppKit.minY,
                width: occluderAppKit.width,
                height: occluderAppKit.height
            ).standardized
            let needsMaskCutout = (entry.layer <= targetLayer + 1)
            regions.append(
                OcclusionRegion(
                    localFrame: localFullFrame,
                    needsMaskCutout: needsMaskCutout,
                    cornerRadius: 15.0
                )
            )
        }

        return pruneContainedRegions(regions)
    }

    /// 剔除同类别中已被更大压盖窗口完全覆盖的冗余子项，减少渲染蒙版绘制开销
    private static func pruneContainedRegions(_ regions: [OcclusionRegion]) -> [OcclusionRegion] {
        guard regions.count > 1 else { return regions }
        let sorted = regions.sorted {
            ($0.localFrame.width * $0.localFrame.height) > ($1.localFrame.width * $1.localFrame.height)
        }
        var kept: [OcclusionRegion] = []
        kept.reserveCapacity(sorted.count)

        for candidate in sorted {
            let isCovered = kept.contains { existing in
                existing.needsMaskCutout == candidate.needsMaskCutout &&
                existing.localFrame.insetBy(dx: -0.5, dy: -0.5).contains(candidate.localFrame)
            }
            if !isCovered {
                kept.append(candidate)
            }
        }
        return kept
    }

    /// 判断目标窗口在物理显示器内的实际可见部分是否已被前方实体窗口 100% 覆盖
    /// 先裁剪掉超出屏幕边界的不可见部分（如窗口底边拖出显示器外），避免被全屏工作窗盖死后仍残留空透明遮罩
    public static func isFullyOccluded(
        frameAppKit: CGRect,
        occlusions: [OcclusionRegion]
    ) -> Bool {
        guard !occlusions.isEmpty else { return false }
        let fullBounds = CGRect(origin: .zero, size: frameAppKit.size)
        let visibleLocalBounds = computeVisibleBoundsOnScreens(for: frameAppKit) ?? fullBounds
        guard visibleLocalBounds.width >= 1, visibleLocalBounds.height >= 1 else {
            return true
        }
        return occlusions.contains { region in
            region.localFrame.insetBy(dx: -1.0, dy: -1.0).contains(visibleLocalBounds)
        }
    }

    /// 计算目标窗口在所有物理显示器区域内的可见局部边界（AppKit 窗口局部坐标）
    public static func computeVisibleBoundsOnScreens(for appKitFrame: CGRect) -> CGRect? {
        var visibleGlobal = CGRect.null
        for screen in NSScreen.screens {
            let overlap = screen.frame.intersection(appKitFrame)
            if !overlap.isNull && overlap.width >= 1 && overlap.height >= 1 {
                visibleGlobal = visibleGlobal.isNull ? overlap : visibleGlobal.union(overlap)
            }
        }
        guard !visibleGlobal.isNull else { return nil }
        return CGRect(
            x: visibleGlobal.minX - appKitFrame.minX,
            y: visibleGlobal.minY - appKitFrame.minY,
            width: visibleGlobal.width,
            height: visibleGlobal.height
        ).standardized
    }

    /// 物理夹层自检：核对当前遮罩在系统窗口表中的真实 Z 序是否紧贴目标窗正上方
    /// 一旦发现掉到目标窗下方或中间夹进了其他非我方遮罩窗口，返回 true 触发立刻重新锚紧
    public static func needsPhysicalSandwichReorder(
        targetWindowID: CGWindowID,
        overlayWindowNumber: Int,
        systemZOrderByWindowID: [CGWindowID: Int],
        frontToBackWindowIDs: [CGWindowID],
        ownOverlayWindowIDs: Set<CGWindowID>
    ) -> Bool {
        guard overlayWindowNumber > 0,
              let overlayZ = systemZOrderByWindowID[CGWindowID(overlayWindowNumber)],
              let targetZ = systemZOrderByWindowID[targetWindowID] else {
            return false
        }
        if overlayZ > targetZ {
            return true
        }
        guard targetZ - overlayZ > 1, !frontToBackWindowIDs.isEmpty else {
            return false
        }
        let upper = min(targetZ, frontToBackWindowIDs.count)
        let lower = max(0, overlayZ + 1)
        guard lower < upper else { return false }
        for idx in lower..<upper {
            if !ownOverlayWindowIDs.contains(frontToBackWindowIDs[idx]) {
                return true
            }
        }
        return false
    }
}
