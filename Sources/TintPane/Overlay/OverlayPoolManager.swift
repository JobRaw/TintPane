import CoreGraphics
import Foundation
import QuartzCore

/// 一窗一罩对象池：统一管理所有受保护窗口对应的夹层穿透遮罩生命周期与单窗清晰区编辑态
@MainActor
public final class OverlayPoolManager {
    private var controllers: [CGWindowID: OverlayWindowController] = [:]
    private var lastOrderedVisibleWindowIDs: [CGWindowID] = []

    /// 当前正处于清晰区可视化编辑态的目标窗口编号（全系统同时仅允许 1 个窗口处于编辑态）
    public private(set) var editingWindowID: CGWindowID?
    private var onEditingFinished: (() -> Void)?

    /// 当前是否有窗口正处于清晰区编辑态
    public var isEditingRegion: Bool { editingWindowID != nil }

    /// 当前池内维护的活跃遮罩数量
    public var activeOverlayCount: Int { controllers.count }

    /// 当前池内全部遮罩面板的系统窗口编号集合（供遮挡计算精准排除遮罩自身）
    public var activeOverlayWindowIDs: Set<CGWindowID> {
        Set(
            controllers.values.compactMap { controller in
                let num = controller.overlayWindowNumber
                return num > 0 ? CGWindowID(num) : nil
            }
        )
    }

    public init() {}

    /// 根据最新单帧渲染快照集合与系统实时 Z 轴叠放序号同步对象池（新增、更新、锚定物理夹层、销毁孤儿遮罩）
    public func sync(
        snapshots: [OverlayRenderSnapshot],
        systemZOrderByWindowID: [CGWindowID: Int] = [:],
        frontToBackWindowIDs: [CGWindowID] = []
    ) {
        let activeIDs = Set(snapshots.map(\.targetWindowID))
        var removedCount = 0
        var createdCount = 0
        var closedEditingWindow = false

        // 1. 立即回收已关闭、最小化、切出当前空间或浏览器切回工作标签页的孤儿遮罩
        let obsoleteIDs = controllers.keys.filter { !activeIDs.contains($0) }
        for obsoleteID in obsoleteIDs {
            if obsoleteID == editingWindowID {
                closedEditingWindow = true
            }
            if let controller = controllers.removeValue(forKey: obsoleteID) {
                controller.closeAndCleanup()
                removedCount += 1
            }
        }

        if closedEditingWindow {
            let finish = onEditingFinished
            editingWindowID = nil
            onEditingFinished = nil
            AppLogger.overlay.notice("编辑中的目标窗口已关闭或隐藏，自动安全结束编辑态")
            finish?()
        }

        let ownOverlayIDs = activeOverlayWindowIDs

        // 2. 为新命中窗口懒创建遮罩控制器并同步全部快照
        var anyElevatedBecameVisible = false
        for snapshot in snapshots {
            let controller: OverlayWindowController
            if let existing = controllers[snapshot.targetWindowID] {
                controller = existing
            } else {
                let created = OverlayWindowController(
                    targetWindowID: snapshot.targetWindowID,
                    initialFrame: snapshot.frame
                )
                controllers[snapshot.targetWindowID] = created
                controller = created
                createdCount += 1
            }

            // 物理夹层自检：核对当前遮罩在系统窗口表中的真实 Z 序是否紧贴目标窗正上方
            // 一旦发现掉到目标窗下方或中间夹进了其他非我方遮罩窗口，立刻重新锚紧
            let needsSandwichReorder: Bool
            if snapshot.usesPhysicalSandwich {
                let overlayNum = controller.overlayWindowNumber
                if overlayNum > 0,
                   let overlayZ = systemZOrderByWindowID[CGWindowID(overlayNum)],
                   let targetZ = systemZOrderByWindowID[snapshot.targetWindowID] {
                    if overlayZ > targetZ {
                        needsSandwichReorder = true
                    } else if targetZ - overlayZ > 1 && !frontToBackWindowIDs.isEmpty {
                        // 检查遮罩与目标窗之间是否混入了其他应用的实体窗口（排除我方其他遮罩窗口）
                        let upper = min(targetZ, frontToBackWindowIDs.count)
                        let lower = max(0, overlayZ + 1)
                        var hasForeignBetween = false
                        if lower < upper {
                            for idx in lower..<upper {
                                if !ownOverlayIDs.contains(frontToBackWindowIDs[idx]) {
                                    hasForeignBetween = true
                                    break
                                }
                            }
                        }
                        needsSandwichReorder = hasForeignBetween
                    } else {
                        needsSandwichReorder = false
                    }
                } else {
                    needsSandwichReorder = false
                }
            } else {
                needsSandwichReorder = false
            }

            let becameVisible = controller.apply(
                snapshot: snapshot,
                needsSandwichReorder: needsSandwichReorder
            )
            if becameVisible && !snapshot.usesPhysicalSandwich {
                anyElevatedBecameVisible = true
            }
        }

        // 3. 仅对处于前台抬升态（非物理夹层）的多块遮罩执行相对叠放重排；物理夹层遮罩各自紧贴目标窗无需互排
        let elevatedBackToFrontIDs = snapshots
            .filter { $0.phase != .hidden && $0.phase != .editingClearRegion && !$0.usesPhysicalSandwich }
            .sorted { $0.zOrderIndex > $1.zOrderIndex }
            .map(\.targetWindowID)

        if elevatedBackToFrontIDs.count > 1 &&
            (createdCount > 0 || anyElevatedBecameVisible || elevatedBackToFrontIDs != lastOrderedVisibleWindowIDs) {
            for idx in 1..<elevatedBackToFrontIDs.count {
                let behindID = elevatedBackToFrontIDs[idx - 1]
                let frontID = elevatedBackToFrontIDs[idx]
                if let behindController = controllers[behindID],
                   let frontController = controllers[frontID] {
                    frontController.orderAbove(otherOverlayWindowNumber: behindController.overlayWindowNumber)
                }
            }
            lastOrderedVisibleWindowIDs = elevatedBackToFrontIDs
        } else if elevatedBackToFrontIDs.count <= 1 {
            lastOrderedVisibleWindowIDs = elevatedBackToFrontIDs
        }

        if createdCount > 0 || removedCount > 0 {
            AppLogger.overlay.info(
                "遮罩对象池变更: 新增=\(createdCount, privacy: .public), 回收=\(removedCount, privacy: .public), 当前总数=\(self.controllers.count, privacy: .public)"
            )
        }
    }

    /// 鼠标按下命中失焦受保护窗时 0ms 预抬升其遮罩，消灭激活首帧闪白
    public func preElevateWindowForClick(_ windowID: CGWindowID, targetLayer: Int) {
        guard windowID != editingWindowID,
              let controller = controllers[windowID] else {
            return
        }
        if controller.preElevateForIncomingFocus(targetLayer: targetLayer) {
            CATransaction.flush()
        }
    }

    /// 鼠标按下点击其他软件时 0ms 将原前台受保护窗遮罩预先沉入物理夹层，消灭切换首帧黑膜盖住工作窗
    public func preDemoteWindowsIntoSandwich(_ targets: [(windowID: CGWindowID, layer: Int)]) {
        var changedAny = false
        for target in targets {
            guard target.windowID != editingWindowID,
                  let controller = controllers[target.windowID] else {
                continue
            }
            if controller.preDemoteIntoPhysicalSandwich(targetLayer: target.layer) {
                changedAny = true
            }
        }
        if changedAny {
            CATransaction.flush()
        }
    }

    /// 纯平移拖拽直通快道：仅更新遮罩原点并当帧立即冲刷提交给窗口合成器，绕过完整渲染快照重算
    public func applyFastOrigins(_ framesByWindowID: [CGWindowID: CGRect]) {
        guard !framesByWindowID.isEmpty else { return }
        var movedAny = false
        for (windowID, frame) in framesByWindowID {
            guard windowID != editingWindowID,
                  let controller = controllers[windowID] else {
                continue
            }
            if controller.applyFastOrigin(frame.origin) {
                movedAny = true
            }
        }
        if movedAny {
            CATransaction.flush()
        }
    }

    // MARK: - 清晰区可视化编辑态调度

    /// 为指定受保护主窗口启动 8 控点清晰区编辑态
    public func beginRegionEditing(
        for window: TrackedWindowInfo,
        rule: AppPrivacyRule,
        onSave: @escaping (ClearRegionAnchor) -> Void,
        onClear: @escaping () -> Void,
        onFinish: @escaping () -> Void
    ) {
        if isEditingRegion {
            cancelRegionEditing()
        }

        let controller: OverlayWindowController
        if let existing = controllers[window.windowID] {
            controller = existing
        } else {
            let created = OverlayWindowController(
                targetWindowID: window.windowID,
                initialFrame: window.appKitFrame
            )
            controllers[window.windowID] = created
            controller = created
        }

        controller.syncFrameImmediately(window.appKitFrame)

        let windowSize = window.appKitFrame.size
        let isWeChat = (rule.bundleIdentifier == "com.tencent.xinWeChat")

        // 确定进入编辑态时的初始清晰选框：已有清晰区 > 微信预设 > 居中适中默认框
        let initialAnchor: ClearRegionAnchor?
        let initialRect: CGRect
        if let existingAnchor = rule.clearRegionAnchor,
           let resolved = existingAnchor.resolveRect(in: windowSize) {
            initialAnchor = existingAnchor
            initialRect = resolved
        } else if isWeChat,
                  let presetRect = ClearRegionAnchor.wechatTypingPreset.resolveRect(in: windowSize) {
            initialAnchor = .wechatTypingPreset
            initialRect = presetRect
        } else {
            initialAnchor = nil
            let defaultW = max(ClearRegionAnchor.minimumEffectiveExtent, windowSize.width * 0.52)
            let defaultH = max(ClearRegionAnchor.minimumEffectiveExtent, windowSize.height * 0.46)
            initialRect = CGRect(
                x: (windowSize.width - defaultW) / 2,
                y: (windowSize.height - defaultH) / 2,
                width: defaultW,
                height: defaultH
            )
        }

        editingWindowID = window.windowID
        onEditingFinished = onFinish

        let editorView = RegionEditorOverlayView(
            frame: CGRect(origin: .zero, size: windowSize),
            initialRect: initialRect,
            initialAnchor: initialAnchor,
            windowCornerRadius: CGFloat(rule.cornerRadius),
            hasBuiltInPreset: isWeChat,
            onSave: { [weak self] anchor in
                self?.finishEditingInternal(after: { onSave(anchor) })
            },
            onClear: { [weak self] in
                self?.finishEditingInternal(after: onClear)
            },
            onCancel: { [weak self] in
                self?.cancelRegionEditing()
            },
            onResetPreset: isWeChat ? { currentSize in
                let preset = ClearRegionAnchor.wechatTypingPreset
                guard let rect = preset.resolveRect(in: currentSize) else { return nil }
                return (rect, preset)
            } : nil
        )

        AppLogger.overlay.notice("进入清晰区可视化编辑态: rule=\(rule.displayName, privacy: .public), windowID=\(window.windowID, privacy: .public)")
        controller.attachEditorView(editorView) { [weak self] in
            self?.cancelRegionEditing()
        }
    }

    /// 安全取消并退出当前清晰区编辑态
    public func cancelRegionEditing() {
        guard let wid = editingWindowID else { return }
        let finish = onEditingFinished
        editingWindowID = nil
        onEditingFinished = nil
        controllers[wid]?.detachEditorView()
        AppLogger.overlay.info("已退出清晰区编辑态: windowID=\(wid, privacy: .public)")
        finish?()
    }

    private func finishEditingInternal(after action: () -> Void) {
        guard let wid = editingWindowID else { return }
        let finish = onEditingFinished
        editingWindowID = nil
        onEditingFinished = nil
        controllers[wid]?.detachEditorView()
        action()
        finish?()
    }

    /// 临时隐藏池内全部遮罩（不销毁对象，适合快速切换总开关）
    public func hideAll() {
        cancelRegionEditing()
        for controller in controllers.values {
            controller.hideIfNeeded()
        }
    }

    /// 彻底销毁并清空池内全部遮罩（用于失权、停止保护或应用退出）
    public func destroyAll() {
        cancelRegionEditing()
        guard !controllers.isEmpty else { return }
        let count = controllers.count
        for controller in controllers.values {
            controller.closeAndCleanup()
        }
        controllers.removeAll()
        lastOrderedVisibleWindowIDs.removeAll()
        AppLogger.overlay.info("已清空全部遮罩窗口，回收数量=\(count, privacy: .public)")
    }
}
