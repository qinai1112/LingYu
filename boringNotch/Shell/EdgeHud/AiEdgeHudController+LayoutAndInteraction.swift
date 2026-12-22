import AppKit
import Combine
import Defaults
import QuartzCore
import SwiftUI

@MainActor
extension AiEdgeHudController {
    // MARK: - Panel 1 (Rail) Geometry

    func desiredRailSize() -> CGSize {
        let count = max(1, currentItems.count)
        let side = currentDockSide
        let showPercent = Defaults[.aiEdgeHudShowPercent]
        let s = hudScale

        if !state.isExpandedRail {
            // Ultra-thin glowing edge strip (Default B)
            let stripThickness = round(16.0 * s)
            let stripLength = round(max(76.0 * s, CGFloat(count) * (18.0 * s) + 24.0 * s))
            if side == .bottom {
                return CGSize(width: stripLength, height: stripThickness)
            } else {
                return CGSize(width: stripThickness, height: stripLength)
            }
        }

        // Floating rounded capsule (scaled cleanly with aiEdgeHudSize)
        let margin = Self.capsuleInset * 2.0
        let pad = effectiveCapsulePadding * 2.0
        if side == .bottom {
            let pitch = showPercent ? effectiveBottomPercentPitch : effectiveSlotPitch
            let w = CGFloat(count) * pitch + pad + margin
            let h = effectiveRingOnlyWidth + margin
            return CGSize(width: w, height: h)
        } else {
            let w = (showPercent ? effectivePercentRowWidth : effectiveRingOnlyWidth) + margin
            let h = CGFloat(count) * effectiveSlotPitch + pad + margin
            return CGSize(width: w, height: h)
        }
    }

    func relayoutRailPanel(animated: Bool) {
        guard let railPanel, let screen = targetScreen() else { return }
        let vf = screen.visibleFrame
        let size = desiredRailSize()
        let side = currentDockSide
        let ratio = min(0.86, max(0.14, Defaults[.aiEdgeHudVerticalRatio]))

        let x: CGFloat
        let y: CGFloat
        switch side {
        case .left:
            x = vf.minX
            let centerY = vf.minY + vf.height * (1.0 - ratio)
            y = max(vf.minY + 12, min(vf.maxY - size.height - 12, centerY - size.height / 2.0))
        case .right:
            x = vf.maxX - size.width
            let centerY = vf.minY + vf.height * (1.0 - ratio)
            y = max(vf.minY + 12, min(vf.maxY - size.height - 12, centerY - size.height / 2.0))
        case .bottom:
            let centerX = vf.minX + vf.width * ratio
            x = max(vf.minX + 16, min(vf.maxX - size.width - 16, centerX - size.width / 2.0))
            y = vf.minY
        }

        let target = NSRect(x: round(x), y: round(y), width: round(size.width), height: round(size.height))
        if railPanel.frame != target {
            railPanel.setFrame(target, display: true)
        }
    }

    // MARK: - Panel 2 (Popover) Geometry — Pixel-Aligned to Exact Icon Row/Column!

    func desiredPopoverContentSize(for mode: EdgeHudPopoverMode) -> CGSize {
        let s = hudScale
        switch mode {
        case .none:
            return .zero
        case .hoverPill:
            return CGSize(width: ceil(300 * s), height: ceil(36 * s))
        case .detailCard(let itemId, _):
            let items = currentItems
            let item = items.first(where: { $0.id == itemId })
            let hasLiveAgent = item.flatMap { matchingLiveAgent(for: $0) } != nil
            let hasProviderTokens: Bool = {
                guard let item, let sum = AiQuotaManager.shared.billingSummary else { return false }
                return sum.daily30(forProvider: item.providerId) != nil
            }()
            let baseH: CGFloat = hasProviderTokens ? 304 : 206
            return CGSize(width: ceil(296 * s), height: ceil((baseH + (hasLiveAgent ? 46 : 0)) * s))
        case .agentReplyPill:
            return CGSize(width: ceil(288 * s), height: ceil(88 * s))
        case .agentCard:
            return CGSize(width: ceil(292 * s), height: ceil(184 * s))
        case .agentInbox:
            let count = min(5, max(1, AgentCompletionInbox.shared.records.count))
            return CGSize(width: ceil(296 * s), height: ceil(CGFloat(84 + count * 48) * s))
        }
    }

    static func statusSortRank(_ status: LiveActivityStatus) -> Int {
        switch status {
        case .waiting: return 0
        case .running: return 1
        case .error: return 2
        case .quiet: return 3
        case .unknown: return 4
        case .success: return 5
        }
    }

    func matchingLiveAgents(for item: AiQuotaSnapshotItem) -> [LiveActivityItem] {
        guard Defaults[.aiEdgeHudShowAgents] else { return [] }
        let items = currentItems
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return [] }
        return LiveActivityHub.shared.externalActivities
            .filter { $0.source == .aiAgent && AiQuotaHealthHelper.matchingItemIndex(for: $0, in: items) == idx }
            .sorted { a, b in
                let ra = Self.statusSortRank(a.status)
                let rb = Self.statusSortRank(b.status)
                if ra != rb { return ra < rb }
                return a.updatedAt > b.updatedAt
            }
    }

    func matchingLiveAgent(for item: AiQuotaSnapshotItem) -> LiveActivityItem? {
        matchingLiveAgents(for: item).first
    }

    func relayoutPopoverPanel(animated: Bool = false) {
        guard let popoverPanel, let railPanel, let screen = targetScreen() else { return }
        let mode = state.popoverMode
        guard mode != .none, !state.isDraggingEdge else {
            popoverPanel.orderOut(nil)
            refreshWindowVisualActivity()
            return
        }

        let contentSize = desiredPopoverContentSize(for: mode)
        let pad = Self.popoverMargin
        let panelW = contentSize.width + pad * 2
        let panelH = contentSize.height + pad * 2

        let vf = screen.visibleFrame
        let rf = railPanel.frame
        let side = currentDockSide
        let count = max(1, currentItems.count)
        let idx = min(count - 1, max(0, mode.anchorIndex))
        let showPercent = Defaults[.aiEdgeHudShowPercent]

        let x: CGFloat
        let y: CGFloat

        switch side {
        case .left:
            x = rf.maxX + 4 - pad
            let topOfIcons = rf.maxY - Self.capsuleInset - effectiveCapsulePadding
            let iconCenterY = topOfIcons - (CGFloat(idx) + 0.5) * effectiveSlotPitch
            let rawY = iconCenterY - panelH / 2.0
            y = max(vf.minY + 8, min(vf.maxY - panelH - 8, rawY))
        case .right:
            x = rf.minX - 4 - contentSize.width - pad
            let topOfIcons = rf.maxY - Self.capsuleInset - effectiveCapsulePadding
            let iconCenterY = topOfIcons - (CGFloat(idx) + 0.5) * effectiveSlotPitch
            let rawY = iconCenterY - panelH / 2.0
            y = max(vf.minY + 8, min(vf.maxY - panelH - 8, rawY))
        case .bottom:
            let pitch = showPercent ? effectiveBottomPercentPitch : effectiveSlotPitch
            let leftOfIcons = rf.minX + Self.capsuleInset + effectiveCapsulePadding
            let iconCenterX = leftOfIcons + (CGFloat(idx) + 0.5) * pitch
            let rawX = iconCenterX - panelW / 2.0
            x = max(vf.minX + 8, min(vf.maxX - panelW - 8, rawX))
            y = rf.maxY + 4 - pad
        }

        let rect = NSRect(x: round(x), y: round(y), width: round(panelW), height: round(panelH))
        if popoverPanel.frame != rect {
            popoverPanel.setFrame(rect, display: true)
        }
        if !popoverPanel.isVisible { popoverPanel.orderFrontRegardless() }
        refreshWindowVisualActivity()
    }

    // MARK: - Unified Exact Pointer Hit-Testing (Zero Drift, Zero Stuck Hover)

    func iconIndex(atScreenPoint pt: NSPoint) -> Int? {
        guard let railPanel, railPanel.isVisible, state.isExpandedRail else { return nil }
        let items = currentItems
        guard !items.isEmpty else { return nil }
        let rf = railPanel.frame
        guard rf.contains(pt) else { return nil }

        let side = currentDockSide
        let showPercent = Defaults[.aiEdgeHudShowPercent]

        if side == .bottom {
            let pitch = showPercent ? effectiveBottomPercentPitch : effectiveSlotPitch
            let localX = pt.x - (rf.minX + Self.capsuleInset + effectiveCapsulePadding)
            let idx = Int(floor(localX / pitch))
            guard idx >= 0 && idx < items.count else { return nil }
            return idx
        } else {
            let topOfIcons = rf.maxY - Self.capsuleInset - effectiveCapsulePadding
            let localYFromTop = topOfIcons - pt.y
            let idx = Int(floor(localYFromTop / effectiveSlotPitch))
            guard idx >= 0 && idx < items.count else { return nil }
            return idx
        }
    }

    func handleRailMouseEntered() {
        collapseGraceTask?.cancel()
        collapseGraceTask = nil
        let wasExpanded = state.isExpandedRail
        if !state.isRailHovered {
            state.isRailHovered = true
        }
        if !wasExpanded {
            railExpandedAt = Date()
            relayoutRailPanel(animated: true)
        }
        installPointerMonitors()
        handlePointerMoved(screenPoint: NSEvent.mouseLocation)
    }

    func handlePointerMoved(screenPoint pt: NSPoint) {
        guard !state.isDraggingEdge else { return }
        guard let railPanel, railPanel.isVisible else { return }

        let inRail = railPanel.frame.insetBy(dx: -3, dy: -3).contains(pt)
        let inPopover: Bool = {
            guard let pp = popoverPanel, pp.isVisible, state.popoverMode != .none else { return false }
            return pp.frame.contains(pt)
        }()
        let inBridge: Bool = {
            guard let pp = popoverPanel, pp.isVisible, state.popoverMode != .none else { return false }
            let unionRect = railPanel.frame.union(pp.frame)
            return unionRect.contains(pt)
        }()

        if inRail {
            collapseGraceTask?.cancel()
            collapseGraceTask = nil
            if !state.isRailHovered {
                let wasExpanded = state.isExpandedRail
                state.isRailHovered = true
                if !wasExpanded {
                    railExpandedAt = Date()
                    relayoutRailPanel(animated: false)
                }
            }

            // Don't hijack click-pinned detail card or active approval card on simple hover
            if state.popoverMode.isPinnedClickMode {
                if let idx = iconIndex(atScreenPoint: pt), idx < currentItems.count {
                    let id = currentItems[idx].id
                    if state.hoveredItemId != id { state.hoveredItemId = id }
                }
                return
            }

            // Allow the expanding rail to settle before showing a hover pill
            let sinceExpand = Date().timeIntervalSince(railExpandedAt)
            if sinceExpand < 0.24 {
                hoverIntentTask?.cancel()
                hoverIntentTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(0.25 - sinceExpand))
                    guard !Task.isCancelled, let self else { return }
                    self.handlePointerMoved(screenPoint: NSEvent.mouseLocation)
                }
                return
            }

            if let idx = iconIndex(atScreenPoint: pt), idx < currentItems.count {
                let item = currentItems[idx]
                if state.hoveredItemId != item.id {
                    state.hoveredItemId = item.id
                }
                let nextMode: EdgeHudPopoverMode = .hoverPill(itemId: item.id, anchorIndex: idx)
                if state.popoverMode != nextMode {
                    let wasHover = {
                        if case .hoverPill = state.popoverMode { return true }
                        return false
                    }()
                    withAnimation(.spring(response: 0.24, dampingFraction: 0.84)) {
                        state.popoverMode = nextMode
                    }
                    relayoutPopoverPanel(animated: wasHover)
                }
            } else {
                if state.hoveredItemId != nil { state.hoveredItemId = nil }
                if case .hoverPill = state.popoverMode {
                    state.popoverMode = .none
                    relayoutPopoverPanel()
                }
            }
            return
        }

        if inPopover || inBridge {
            collapseGraceTask?.cancel()
            collapseGraceTask = nil
            // Pause 6s completion toast countdown while the user is hovering/reading it
            if inPopover, case .agentReplyPill = state.popoverMode {
                autoAgentDismissTask?.cancel()
                autoAgentDismissTask = nil
            }
            return
        }

        // If cursor moved away from an auto-showing completion toast, resume a brief 3s dismiss countdown
        if case .agentReplyPill(let aid, _) = state.popoverMode {
            if state.hoveredItemId != nil { state.hoveredItemId = nil }
            if autoAgentDismissTask == nil {
                scheduleReplyPillAutoDismiss(activityId: aid, seconds: 3.0)
            }
            return
        }

        // Cursor is outside both rail and popover
        if state.popoverMode.isPinnedClickMode {
            if state.hoveredItemId != nil { state.hoveredItemId = nil }
            return
        }

        if collapseGraceTask == nil {
            // Section 05: 250ms fault-tolerance window when moving between rail and popover
            collapseGraceTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self else { return }
                self.collapseGraceTask = nil
                guard !self.state.isDraggingEdge, !self.state.popoverMode.isPinnedClickMode else { return }
                self.state.hoveredItemId = nil
                if case .hoverPill = self.state.popoverMode {
                    self.state.popoverMode = .none
                    self.relayoutPopoverPanel()
                }
                if self.state.isRailHovered {
                    self.state.isRailHovered = false
                    self.relayoutRailPanel(animated: false)
                }
                if self.state.popoverMode == .none && !self.state.isRailHovered {
                    self.removeAllMonitors()
                }
            }
        }
    }

    // MARK: - Click / Popover Actions

    func handleIconClick(atScreenPoint pt: NSPoint) {
        let items = currentItems
        guard !items.isEmpty else {
            Task { await AiQuotaManager.shared.refreshNow(force: true) }
            return
        }
        guard let idx = iconIndex(atScreenPoint: pt), idx < items.count else { return }
        let item = items[idx]

        // If this provider has an active waiting/reply Agent activity, clicking toggles its card first if currently showing a reply pill
        if case .agentReplyPill(let actId, let aIdx) = state.popoverMode, aIdx == idx {
            openAgentReply(activityId: actId, anchorIndex: idx)
            return
        }

        if state.selectedItemId == item.id {
            dismissPopover(collapseRail: false)
        } else {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                state.selectedItemId = item.id
                state.hoveredChartBucketId = nil
                state.popoverMode = .detailCard(itemId: item.id, anchorIndex: idx)
            }
            if AiQuotaManager.shared.billingSummary?.daily30ByProvider == nil {
                Task { await AiQuotaManager.shared.refreshBilling(forceRescan: false) }
            }
            installPointerMonitors()
            installOutsideClickMonitors()
            relayoutPopoverPanel(animated: true)
        }
    }

    func openAgentReply(activityId: String, anchorIndex: Int) {
        let hub = LiveActivityHub.shared
        guard let activity = hub.externalActivities.first(where: {
            $0.id == activityId && $0.source == .aiAgent && $0.status == .success
        }) else {
            dismissPopover(collapseRail: true)
            return
        }
        // Only focus on a reply click. Approval actions require their own explicit buttons.
        if let focus = activity.actions.first(where: { $0.type == .focusApp }) {
            dismissPopover(collapseRail: true)
            hub.performAction(focus, activityId: activityId)
            return
        }
        autoAgentDismissTask?.cancel()
        autoAgentDismissTask = nil
        state.selectedItemId = nil
        state.popoverMode = .agentCard(activityId: activityId, anchorIndex: anchorIndex)
        installOutsideClickMonitors()
        relayoutPopoverPanel()
    }

    func dismissPopover(collapseRail: Bool) {
        collapseGraceTask?.cancel()
        collapseGraceTask = nil
        autoAgentDismissTask?.cancel()
        autoAgentDismissTask = nil
        state.selectedItemId = nil
        state.hoveredItemId = nil
        state.hoveredChartBucketId = nil
        state.popoverMode = .none
        if collapseRail {
            state.isRailHovered = false
        }
        relayoutPopoverPanel()
        relayoutRailPanel(animated: false)
        if !state.isRailHovered {
            removeAllMonitors()
        } else {
            removeOutsideClickMonitors()
        }
    }

    // MARK: - Drag Anywhere on Capsule to Left / Right / Bottom Edge

    func handleDragChanged(screenPoint: NSPoint, startPoint: NSPoint? = nil) {
        guard let screen = targetScreen() else { return }
        let vf = screen.visibleFrame
        if !state.isDraggingEdge {
            state.isDraggingEdge = true
            state.selectedItemId = nil
            state.hoveredItemId = nil
            state.popoverMode = .none
            relayoutPopoverPanel()
            if let rf = railPanel?.frame {
                let anchor = startPoint ?? screenPoint
                dragGrabOffset = NSPoint(x: anchor.x - rf.midX, y: anchor.y - rf.midY)
                dragGrabSide = currentDockSide
            } else {
                dragGrabOffset = .zero
                dragGrabSide = currentDockSide
            }
        }

        // Determine nearest allowed edge: Left, Right, or Bottom (never Top so we stay clear of Dynamic Island)
        let distLeft = abs(screenPoint.x - vf.minX)
        let distRight = abs(vf.maxX - screenPoint.x)
        let distBottom = abs(screenPoint.y - vf.minY)

        let newSide: AiEdgeHudDockSide
        if distBottom < 95 && distBottom < min(distLeft, distRight) {
            newSide = .bottom
        } else {
            newSide = distLeft <= distRight ? .left : .right
        }

        // Preserve exact pointer grab offset along the same axis; reset only if rotating between vertical and horizontal dock
        let wasBottom = (dragGrabSide == .bottom)
        let nowBottom = (newSide == .bottom)
        let effectiveOffset = (wasBottom == nowBottom) ? dragGrabOffset : .zero

        if Defaults[.aiEdgeHudSide] != newSide.rawValue {
            Defaults[.aiEdgeHudSide] = newSide.rawValue
        }

        let targetCenterX = screenPoint.x - effectiveOffset.x
        let targetCenterY = screenPoint.y - effectiveOffset.y
        if newSide == .bottom {
            let normX = (targetCenterX - vf.minX) / max(1, vf.width)
            Defaults[.aiEdgeHudVerticalRatio] = min(0.86, max(0.14, Double(normX)))
        } else {
            let normFromTop = 1.0 - ((targetCenterY - vf.minY) / max(1, vf.height))
            Defaults[.aiEdgeHudVerticalRatio] = min(0.86, max(0.14, Double(normFromTop)))
        }
        relayoutRailPanel(animated: false)
    }

    func handleDragEnded() {
        state.isDraggingEdge = false
        dragGrabOffset = .zero
        dragGrabSide = nil
        relayoutRailPanel(animated: false)
        handlePointerMoved(screenPoint: NSEvent.mouseLocation)
    }

    // MARK: - Right-Click Context Menu on Capsule

    func makeContextMenu() -> NSMenu {
        let menu = NSMenu()
        let showPct = Defaults[.aiEdgeHudShowPercent]
        let pctItem = NSMenuItem(
            title: showPct ? "切换为纯圆环胶囊" : "展开显示百分比 / 余额",
            action: #selector(menuTogglePercent),
            keyEquivalent: ""
        )
        pctItem.target = self
        menu.addItem(pctItem)

        let isGlow = (AiEdgeHudDisplayStyle(rawValue: Defaults[.aiEdgeHudStyle]) ?? .glowBar) == .glowBar
        let styleItem = NSMenuItem(
            title: isGlow ? "改为常驻悬浮胶囊" : "改为碰边光晕细条",
            action: #selector(menuToggleStyle),
            keyEquivalent: ""
        )
        styleItem.target = self
        menu.addItem(styleItem)

        let sizeMenu = NSMenu()
        let currentSize = Defaults[.aiEdgeHudSize]
        for preset in AiEdgeHudSizePreset.allCases {
            let item = NSMenuItem(title: preset.displayName, action: #selector(menuSelectHudSize(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = preset.rawValue
            item.state = (preset == currentSize) ? .on : .off
            sizeMenu.addItem(item)
        }
        let sizeParent = NSMenuItem(title: "HUD 尺寸（当前：\(currentSize.displayName)）", action: nil, keyEquivalent: "")
        sizeParent.submenu = sizeMenu
        menu.addItem(sizeParent)

        menu.addItem(.separator())

        let refreshItem = NSMenuItem(title: "立即刷新所有平台额度", action: #selector(menuRefresh), keyEquivalent: "")
        refreshItem.target = self
        menu.addItem(refreshItem)

        let inboxUnread = AgentCompletionInbox.shared.unreadCount
        let inboxTitle = inboxUnread > 0 ? "近期完成任务（\(inboxUnread) 未读）" : "近期完成任务"
        let inboxItem = NSMenuItem(title: inboxTitle, action: #selector(menuOpenAgentInbox), keyEquivalent: "")
        inboxItem.target = self
        menu.addItem(inboxItem)

        let statsItem = NSMenuItem(title: "打开 AI 用量与账单统计大窗", action: #selector(menuOpenStats), keyEquivalent: "")
        statsItem.target = self
        menu.addItem(statsItem)

        let settingsItem = NSMenuItem(title: "AI 额度与贴边 HUD 设置…", action: #selector(menuOpenSettings), keyEquivalent: "")
        settingsItem.target = self
        menu.addItem(settingsItem)

        return menu
    }

    @objc func menuTogglePercent() {
        Defaults[.aiEdgeHudShowPercent].toggle()
    }

    @objc func menuToggleStyle() {
        let isGlow = (AiEdgeHudDisplayStyle(rawValue: Defaults[.aiEdgeHudStyle]) ?? .glowBar) == .glowBar
        Defaults[.aiEdgeHudStyle] = isGlow ? AiEdgeHudDisplayStyle.iconRail.rawValue : AiEdgeHudDisplayStyle.glowBar.rawValue
    }

    @objc func menuSelectHudSize(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String,
           let preset = AiEdgeHudSizePreset(rawValue: raw) {
            Defaults[.aiEdgeHudSize] = preset
        }
    }

    @objc func menuRefresh() {
        Task { await AiQuotaManager.shared.refreshNow(force: true) }
    }

    @objc func menuOpenAgentInbox() {
        openAgentInbox(anchorIndex: 0)
    }

    func openAgentInbox(anchorIndex: Int = 0) {
        autoAgentDismissTask?.cancel()
        autoAgentDismissTask = nil
        state.selectedItemId = nil
        state.popoverMode = .agentInbox(anchorIndex: anchorIndex)
        relayoutRailPanel(animated: false)
        relayoutPopoverPanel(animated: true)
        installPointerMonitors()
        installOutsideClickMonitors()
    }

    @objc func menuOpenStats() {
        dismissPopover(collapseRail: true)
        AiUsageStatisticsWindowController.shared.showWindow()
    }

    @objc func menuOpenSettings() {
        dismissPopover(collapseRail: true)
        SettingsWindowController.shared.showWindow(tab: "AiQuota")
    }

    func scheduleReplyPillAutoDismiss(activityId: String, seconds: Double) {
        autoAgentDismissTask?.cancel()
        autoAgentDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self else { return }
            self.autoAgentDismissTask = nil
            // Keep visible if user moved cursor over the toast before timeout fired
            if let pp = self.popoverPanel, pp.isVisible, pp.frame.contains(NSEvent.mouseLocation) {
                return
            }
            if case .agentReplyPill(let aid, _) = self.state.popoverMode, aid == activityId {
                self.dismissPopover(collapseRail: !self.state.isRailHovered)
            }
        }
    }

}
