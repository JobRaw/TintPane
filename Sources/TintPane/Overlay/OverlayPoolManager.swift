import CoreGraphics
import Foundation
import QuartzCore

/// 一窗一罩对象池：统一管理所有受保护窗口对应的夹层穿透遮罩生命周期与单窗清晰区编辑态
@MainActor
public final class OverlayPoolManager {
    private static let maxWarmStandbyCount = 6
    private static let warmStandbyTTLSeconds: CFTimeInterval = 60
    private static let warmStandbyBufferReleaseDelaySeconds: CFTimeInterval = 8

    private struct WarmStandbyEntry {
        let controller: OverlayWindowController
        let lastTargetWindowID: CGWindowID
        let ownerPID: pid_t
        let parkedAt: CFTimeInterval
        var didReleaseIdleBuffers: Bool
    }

    private var controllers: [CGWindowID: OverlayWindowController] = [:]
    private var ownerPIDByWindowID: [CGWindowID: pid_t] = [:]
    private var lastOrderedVisibleWindowIDs: [CGWindowID] = []
    private var warmStandbyPool: [WarmStandbyEntry] = []
    private var warmStandbyMaintenanceTask: Task<Void, Never>?

    /// 当前正处于清晰区可视化编辑态的目标窗口编号（全系统同时仅允许 1 个窗口处于编辑态）
    public private(set) var editingWindowID: CGWindowID?
    private var onEditingFinished: (() -> Void)?

    /// 当前是否有窗口正处于清晰区编辑态
    public var isEditingRegion: Bool { editingWindowID != nil }

    /// 当前池内维护的活跃遮罩数量
    public var activeOverlayCount: Int { controllers.count }

    /// 当前停泊在热备复用池中的待命遮罩数量
    public var warmStandbyCount: Int { warmStandbyPool.count }

    /// 当前池内全部遮罩面板的系统窗口编号集合（供遮挡计算精准排除遮罩自身）
    public var activeOverlayWindowIDs: Set<CGWindowID> {
        Set(
            controllers.values.compactMap { controller in
                let num = controller.overlayWindowNumber
                return num > 0 ? CGWindowID(num) : nil
            }
        )
    }

    /// 查询指定目标窗口当前活跃遮罩的物理夹层状态与面板窗口号（供追踪快轨校对夹层漂移）
    public func sandwichState(for targetWindowID: CGWindowID) -> (isInPhysicalSandwich: Bool, overlayWindowNumber: Int)? {
        guard let controller = controllers[targetWindowID] else { return nil }
        return (controller.isInPhysicalSandwichState, controller.overlayWindowNumber)
    }

    public init() {}

    /// 根据最新单帧渲染快照集合与系统实时 Z 轴叠放序号同步对象池（新增、热备复用、更新、锚定物理夹层、转入热备）
    public func sync(
        snapshots: [OverlayRenderSnapshot],
        systemZOrderByWindowID: [CGWindowID: Int] = [:],
        frontToBackWindowIDs: [CGWindowID] = []
    ) {
        let activeIDs = Set(snapshots.map(\.targetWindowID))
        var parkedCount = 0
        var createdCount = 0
        var reusedCount = 0
        var anyMutated = false
        var pendingEditingFinish: (() -> Void)?

        // 1. 将已关闭、最小化、切出当前空间或浏览器切回工作标签页的遮罩转入热备复用池
        let obsoleteIDs = controllers.keys.filter { !activeIDs.contains($0) }
        for obsoleteID in obsoleteIDs {
            if obsoleteID == editingWindowID {
                pendingEditingFinish = onEditingFinished
                editingWindowID = nil
                onEditingFinished = nil
            }
            let ownerPID = ownerPIDByWindowID.removeValue(forKey: obsoleteID) ?? 0
            if let controller = controllers.removeValue(forKey: obsoleteID) {
                parkIntoWarmStandby(controller: controller, targetWindowID: obsoleteID, ownerPID: ownerPID)
                parkedCount += 1
            }
        }

        // 2. 先为全部新命中窗口从热备池签出或新建控制器，再统一采集我方遮罩窗口编号集合避免漏排
        for snapshot in snapshots {
            if controllers[snapshot.targetWindowID] == nil {
                let checkedOut = checkoutController(
                    for: snapshot.targetWindowID,
                    initialFrame: snapshot.frame
                )
                controllers[snapshot.targetWindowID] = checkedOut.controller
                if checkedOut.reused {
                    reusedCount += 1
                } else {
                    createdCount += 1
                }
            }
            if snapshot.ownerPID > 0 {
                ownerPIDByWindowID[snapshot.targetWindowID] = snapshot.ownerPID
            }
        }

        let ownOverlayIDs = activeOverlayWindowIDs

        // 3. 逐窗应用快照并校对物理夹层锚定
        var anyElevatedBecameVisible = false
        for snapshot in snapshots {
            guard let controller = controllers[snapshot.targetWindowID] else { continue }

            let needsSandwichReorder: Bool
            if snapshot.usesPhysicalSandwich {
                needsSandwichReorder = OcclusionCalculator.needsPhysicalSandwichReorder(
                    targetWindowID: snapshot.targetWindowID,
                    overlayWindowNumber: controller.overlayWindowNumber,
                    systemZOrderByWindowID: systemZOrderByWindowID,
                    frontToBackWindowIDs: frontToBackWindowIDs,
                    ownOverlayWindowIDs: ownOverlayIDs
                )
            } else {
                needsSandwichReorder = false
            }

            let result = controller.apply(
                snapshot: snapshot,
                needsSandwichReorder: needsSandwichReorder
            )
            if result.becameVisible && !snapshot.usesPhysicalSandwich {
                anyElevatedBecameVisible = true
            }
            if result.didMutate {
                anyMutated = true
            }
        }

        // 4. 仅对处于前台抬升态（非物理夹层）的多块遮罩执行相对叠放重排；物理夹层遮罩各自紧贴目标窗无需互排
        let elevatedBackToFrontIDs = snapshots
            .filter { $0.phase != .hidden && $0.phase != .editingClearRegion && !$0.usesPhysicalSandwich }
            .sorted { $0.zOrderIndex > $1.zOrderIndex }
            .map(\.targetWindowID)

        var anyReordered = false
        if elevatedBackToFrontIDs.count > 1 &&
            (createdCount > 0 || reusedCount > 0 || anyElevatedBecameVisible || elevatedBackToFrontIDs != lastOrderedVisibleWindowIDs) {
            for idx in 1..<elevatedBackToFrontIDs.count {
                let behindID = elevatedBackToFrontIDs[idx - 1]
                let frontID = elevatedBackToFrontIDs[idx]
                if let behindController = controllers[behindID],
                   let frontController = controllers[frontID] {
                    frontController.orderAbove(otherOverlayWindowNumber: behindController.overlayWindowNumber)
                    anyReordered = true
                }
            }
            lastOrderedVisibleWindowIDs = elevatedBackToFrontIDs
        } else if elevatedBackToFrontIDs.count <= 1 {
            lastOrderedVisibleWindowIDs = elevatedBackToFrontIDs
        }

        // 本帧只要存在显隐、坐标、层级或内容变更，立即冲刷 CoreAnimation 事务直送窗口合成器，消除单帧延迟
        if anyMutated || parkedCount > 0 || anyReordered {
            CATransaction.flush()
        }

        // 同步最新活跃可见遮罩路由表至底层 SkyLight 直推通道，供 806 推送亚毫秒搬运我方遮罩
        refreshSkyLightBindings()

        if createdCount > 0 || reusedCount > 0 || parkedCount > 0 {
            AppLogger.overlay.info(
                "遮罩对象池变更: 新建=\(createdCount, privacy: .public), 热备复用=\(reusedCount, privacy: .public), 转入热备=\(parkedCount, privacy: .public), 活跃数=\(self.controllers.count, privacy: .public), 热备数=\(self.warmStandbyPool.count, privacy: .public)"
            )
        }

        if let finish = pendingEditingFinish {
            AppLogger.overlay.notice("编辑中的目标窗口已关闭或隐藏，自动安全结束编辑态")
            finish()
        }
    }

    /// 目标应用进程退出时彻底销毁关联的活跃遮罩与热备遮罩，杜绝已退出进程的面板残留
    public func evictWarmStandbyOverlays(forOwnerPID pid: pid_t) {
        guard pid > 0 else { return }

        var destroyedActiveCount = 0
        var destroyedStandbyCount = 0
        var pendingEditingFinish: (() -> Void)?

        let matchingActiveIDs = ownerPIDByWindowID.compactMap { key, value in
            value == pid ? key : nil
        }
        let matchingActiveSet = Set(matchingActiveIDs)
        for wid in matchingActiveIDs {
            ownerPIDByWindowID.removeValue(forKey: wid)
            if wid == editingWindowID {
                pendingEditingFinish = onEditingFinished
                editingWindowID = nil
                onEditingFinished = nil
            }
            if let controller = controllers.removeValue(forKey: wid) {
                controller.closeAndCleanup()
                destroyedActiveCount += 1
            }
        }
        if !matchingActiveSet.isEmpty {
            lastOrderedVisibleWindowIDs.removeAll { matchingActiveSet.contains($0) }
        }

        if !warmStandbyPool.isEmpty {
            var remaining: [WarmStandbyEntry] = []
            remaining.reserveCapacity(warmStandbyPool.count)
            for entry in warmStandbyPool {
                if entry.ownerPID == pid {
                    entry.controller.closeAndCleanup()
                    destroyedStandbyCount += 1
                } else {
                    remaining.append(entry)
                }
            }
            warmStandbyPool = remaining
            if warmStandbyPool.isEmpty {
                cancelWarmStandbyMaintenanceTask()
            }
        }

        if destroyedActiveCount > 0 || destroyedStandbyCount > 0 {
            CATransaction.flush()
            AppLogger.overlay.info(
                "目标进程退出，彻底释放遮罩: pid=\(pid, privacy: .public), 销毁活跃数=\(destroyedActiveCount, privacy: .public), 销毁热备数=\(destroyedStandbyCount, privacy: .public), 剩余热备=\(self.warmStandbyPool.count, privacy: .public)"
            )
        }
        refreshSkyLightBindings()

        if let finish = pendingEditingFinish {
            AppLogger.overlay.notice("编辑中的目标窗口已关闭或隐藏，自动安全结束编辑态")
            finish()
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

    /// 纯平移拖拽直通快道：更新面板位置与低/中/高速四周扩边并当帧立即冲刷提交给窗口合成器，绕过完整渲染快照重算
    public func applyFastDragGeometries(_ geometriesByWindowID: [CGWindowID: WindowTracker.FastDragGeometry]) {
        guard !geometriesByWindowID.isEmpty else { return }
        var movedAny = false
        for (windowID, geometry) in geometriesByWindowID {
            guard windowID != editingWindowID,
                  let controller = controllers[windowID] else {
                continue
            }
            if controller.applyFastDragGeometry(
                baseFrame: geometry.frame,
                edgeExpansion: geometry.edgeExpansion,
                keepBufferAllocated: geometry.keepBufferAllocated,
                skipOriginMoveIfAlreadySynced: geometry.skipOriginMoveIfAlreadySynced,
                forceSyncAppKitOrigin: geometry.forceSyncAppKitOrigin
            ) {
                movedAny = true
            }
        }
        if movedAny {
            CATransaction.flush()
        }
    }

    /// 同步当前活跃可见且非编辑态的遮罩绑定至底层窗口服务直推通道
    public func refreshSkyLightBindings() {
        guard SkyLightWindowBridge.shared.isAvailable else { return }
        var bindings: [SkyLightWindowBridge.OverlayBinding] = []
        bindings.reserveCapacity(controllers.count)
        let margin = OverlayWindowController.maxDragEdgeExpansion
        for (targetWID, controller) in controllers {
            guard targetWID != editingWindowID,
                  controller.isCurrentlyVisibleState,
                  !controller.isInteractiveEditingState,
                  controller.overlayWindowNumber > 0 else {
                continue
            }
            let size = controller.targetBaseSizeState
            guard size.width >= 1, size.height >= 1 else { continue }
            bindings.append(
                SkyLightWindowBridge.OverlayBinding(
                    targetWindowID: targetWID,
                    overlayWindowID: UInt32(controller.overlayWindowNumber),
                    panelMargin: margin,
                    targetSize: size
                )
            )
        }
        SkyLightWindowBridge.shared.updateBindings(bindings)
    }

    // MARK: - 热备复用池管理（零重建复现最小化/切空间/切换标签遮罩）

    private func checkoutController(
        for targetWindowID: CGWindowID,
        initialFrame: CGRect
    ) -> (controller: OverlayWindowController, reused: Bool) {
        // 优先命中相同目标窗口编号的热备实例，保留其毛玻璃蒙版零光栅化复现
        if let sameWindowIdx = warmStandbyPool.lastIndex(where: { $0.lastTargetWindowID == targetWindowID }) {
            let entry = warmStandbyPool.remove(at: sameWindowIdx)
            entry.controller.prepareForReuse(targetWindowID: targetWindowID, initialFrame: initialFrame)
            if warmStandbyPool.isEmpty {
                cancelWarmStandbyMaintenanceTask()
            } else {
                scheduleWarmStandbyMaintenanceIfNeeded()
            }
            return (entry.controller, true)
        }

        // 次优复用最近停泊的任意热备实例，跳过昂贵的 NSPanel 与 NSVisualEffectView 初始化开销
        if let entry = warmStandbyPool.popLast() {
            entry.controller.prepareForReuse(targetWindowID: targetWindowID, initialFrame: initialFrame)
            if warmStandbyPool.isEmpty {
                cancelWarmStandbyMaintenanceTask()
            } else {
                scheduleWarmStandbyMaintenanceIfNeeded()
            }
            return (entry.controller, true)
        }

        let created = OverlayWindowController(
            targetWindowID: targetWindowID,
            initialFrame: initialFrame
        )
        return (created, false)
    }

    private func parkIntoWarmStandby(
        controller: OverlayWindowController,
        targetWindowID: CGWindowID,
        ownerPID: pid_t
    ) {
        controller.parkForWarmStandby()

        while warmStandbyPool.count >= Self.maxWarmStandbyCount {
            let oldest = warmStandbyPool.removeFirst()
            oldest.controller.closeAndCleanup()
        }

        warmStandbyPool.append(
            WarmStandbyEntry(
                controller: controller,
                lastTargetWindowID: targetWindowID,
                ownerPID: ownerPID,
                parkedAt: CACurrentMediaTime(),
                didReleaseIdleBuffers: false
            )
        )
        scheduleWarmStandbyMaintenanceIfNeeded()
    }

    private func scheduleWarmStandbyMaintenanceIfNeeded() {
        cancelWarmStandbyMaintenanceTask()
        guard !warmStandbyPool.isEmpty else { return }

        let now = CACurrentMediaTime()
        var nextDue = CFTimeInterval.greatestFiniteMagnitude
        for entry in warmStandbyPool {
            let candidate = entry.didReleaseIdleBuffers
                ? (entry.parkedAt + Self.warmStandbyTTLSeconds)
                : (entry.parkedAt + Self.warmStandbyBufferReleaseDelaySeconds)
            if candidate < nextDue {
                nextDue = candidate
            }
        }

        let delayMs = max(50, Int(((nextDue - now) * 1000).rounded(.up)))
        warmStandbyMaintenanceTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(delayMs))
            } catch {
                return
            }
            self?.runWarmStandbyMaintenance()
        }
    }

    private func runWarmStandbyMaintenance() {
        warmStandbyMaintenanceTask = nil
        guard !warmStandbyPool.isEmpty else { return }

        let now = CACurrentMediaTime()
        var evictedCount = 0
        var releasedBufferCount = 0
        var kept: [WarmStandbyEntry] = []
        kept.reserveCapacity(warmStandbyPool.count)

        for var entry in warmStandbyPool {
            let idleAge = now - entry.parkedAt
            if idleAge >= Self.warmStandbyTTLSeconds {
                entry.controller.closeAndCleanup()
                evictedCount += 1
                continue
            }
            if !entry.didReleaseIdleBuffers && idleAge >= Self.warmStandbyBufferReleaseDelaySeconds {
                entry.controller.releaseIdleBuffersIfNeeded()
                entry.didReleaseIdleBuffers = true
                releasedBufferCount += 1
            }
            kept.append(entry)
        }

        warmStandbyPool = kept
        if evictedCount > 0 || releasedBufferCount > 0 {
            AppLogger.overlay.info(
                "热备池定期维护: 超时销毁=\(evictedCount, privacy: .public), 释放大缓冲=\(releasedBufferCount, privacy: .public), 剩余热备=\(self.warmStandbyPool.count, privacy: .public)"
            )
        }
        if !warmStandbyPool.isEmpty {
            scheduleWarmStandbyMaintenanceIfNeeded()
        }
    }

    private func cancelWarmStandbyMaintenanceTask() {
        warmStandbyMaintenanceTask?.cancel()
        warmStandbyMaintenanceTask = nil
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
            let checkedOut = checkoutController(
                for: window.windowID,
                initialFrame: window.appKitFrame
            )
            controllers[window.windowID] = checkedOut.controller
            controller = checkedOut.controller
        }
        if window.ownerPID > 0 {
            ownerPIDByWindowID[window.windowID] = window.ownerPID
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
        refreshSkyLightBindings()
    }

    /// 安全取消并退出当前清晰区编辑态
    public func cancelRegionEditing() {
        guard let wid = editingWindowID else { return }
        let finish = onEditingFinished
        editingWindowID = nil
        onEditingFinished = nil
        controllers[wid]?.detachEditorView()
        refreshSkyLightBindings()
        AppLogger.overlay.info("已退出清晰区编辑态: windowID=\(wid, privacy: .public)")
        finish?()
    }

    private func finishEditingInternal(after action: () -> Void) {
        guard let wid = editingWindowID else { return }
        let finish = onEditingFinished
        editingWindowID = nil
        onEditingFinished = nil
        controllers[wid]?.detachEditorView()
        refreshSkyLightBindings()
        action()
        finish?()
    }

    /// 临时隐藏池内全部遮罩（不销毁对象，适合快速切换总开关）
    public func hideAll() {
        cancelRegionEditing()
        var hidAny = false
        for controller in controllers.values {
            if controller.hideIfNeeded() {
                hidAny = true
            }
        }
        if hidAny {
            CATransaction.flush()
        }
        refreshSkyLightBindings()
    }

    /// 彻底销毁并清空池内全部活跃与热备遮罩（用于失权、停止保护或应用退出）
    public func destroyAll() {
        let destroyedEditingWindowID = editingWindowID
        let pendingEditingFinish = onEditingFinished
        editingWindowID = nil
        onEditingFinished = nil

        cancelWarmStandbyMaintenanceTask()

        let activeCount = controllers.count
        let standbyCount = warmStandbyPool.count

        for controller in controllers.values {
            controller.closeAndCleanup()
        }
        controllers.removeAll()
        ownerPIDByWindowID.removeAll()
        lastOrderedVisibleWindowIDs.removeAll()
        refreshSkyLightBindings()

        for entry in warmStandbyPool {
            entry.controller.closeAndCleanup()
        }
        warmStandbyPool.removeAll()

        if activeCount > 0 || standbyCount > 0 {
            CATransaction.flush()
            AppLogger.overlay.info(
                "已彻底清空全部遮罩窗口，销毁活跃数=\(activeCount, privacy: .public), 销毁热备数=\(standbyCount, privacy: .public)"
            )
        }

        if let wid = destroyedEditingWindowID {
            AppLogger.overlay.info("销毁全部遮罩时已退出清晰区编辑态: windowID=\(wid, privacy: .public)")
            pendingEditingFinish?()
        }
    }
}
