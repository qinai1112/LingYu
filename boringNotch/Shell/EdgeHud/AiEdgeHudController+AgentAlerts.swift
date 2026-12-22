import AppKit
import Combine
import Defaults
import QuartzCore
import SwiftUI

@MainActor
extension AiEdgeHudController {
    // MARK: - L3 Live Agent Auto-Pop (Approval & New Reply)

    func handleExternalActivitiesChanged(_ activities: [LiveActivityItem]) {
        guard shouldBeActive, Defaults[.aiEdgeHudShowAgents] else { return }
        // In fullscreen or locked screen, completions are already silently recorded in AgentCompletionInbox
        guard !isTargetScreenFullscreen(), !SystemDisplayVisibilityMonitor.shared.shouldPauseVisibleAnimations else { return }

        // Only surface AI Agent activities (skip generic download center pill which lives in Dynamic Island)
        let agentActs = activities.filter { $0.source == .aiAgent }

        switch state.popoverMode {
        case .agentCard(let id, _), .agentReplyPill(let id, _):
            if !agentActs.contains(where: { $0.id == id && ($0.status == .waiting || $0.status == .success || $0.status == .error) }) {
                dismissPopover(collapseRail: !state.isRailHovered)
            }
        default: break
        }
        let alerts = agentActs.filter { $0.status == .success || $0.status == .waiting || $0.status == .error }
        func alertKey(_ item: LiveActivityItem) -> String {
            let token = item.turnKey ?? (item.status == .waiting ? item.actions.first?.callbackId : nil) ?? item.title
            return item.status.rawValue + ":" + item.id + ":" + token
        }
        alertedAgentIds = alertedAgentIds.intersection(alerts.map(alertKey))

        // First pending approval request takes priority, without replacing an approval the user is actively inspecting
        if let waiting = agentActs.first(where: { $0.status == .waiting }) {
            if case .agentCard(let currentId, _) = state.popoverMode, currentId != waiting.id,
               agentActs.contains(where: { $0.id == currentId && $0.status == .waiting }) {
                return
            }
            if alertedAgentIds.insert(alertKey(waiting)).inserted {
                autoAgentDismissTask?.cancel()
                autoAgentDismissTask = nil
                let idx = AiQuotaHealthHelper.matchingItemIndex(for: waiting, in: currentItems) ?? 0
                state.selectedItemId = nil
                state.popoverMode = .agentCard(activityId: waiting.id, anchorIndex: idx)
                relayoutRailPanel(animated: false)
                relayoutPopoverPanel()
                installPointerMonitors()
                installOutsideClickMonitors()
            }
            return
        }

        // Terminal completions/failures enter AgentCompletionInbox first (in LiveActivityHub.upsertExternal),
        // then optionally surface as a 6s toast if the user isn't currently inside a pinned card.
        guard let finished = agentActs.filter({ $0.status == .success || $0.status == .error })
            .max(by: { $0.updatedAt < $1.updatedAt }),
            alertedAgentIds.insert(alertKey(finished)).inserted else { return }
        if state.popoverMode.isPinnedClickMode { return }
        let idx = AiQuotaHealthHelper.matchingItemIndex(for: finished, in: currentItems) ?? 0
        state.selectedItemId = nil
        installPointerMonitors()
        installOutsideClickMonitors()
        state.popoverMode = .agentReplyPill(activityId: finished.id, anchorIndex: idx)
        relayoutRailPanel(animated: false)
        relayoutPopoverPanel()
        scheduleReplyPillAutoDismiss(activityId: finished.id, seconds: 6.0)
    }

    // MARK: - Lightweight Event Monitors (Active ONLY While Interacting)

    func installPointerMonitors() {
        if pointerMoveMonitor == nil {
            pointerMoveMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handlePointerMoved(screenPoint: NSEvent.mouseLocation)
                }
            }
        }
        if localPointerMonitor == nil {
            localPointerMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
                self?.handlePointerMoved(screenPoint: NSEvent.mouseLocation)
                return event
            }
        }
    }

    func installOutsideClickMonitors() {
        if outsideClickMonitor == nil {
            outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let pt = NSEvent.mouseLocation
                    let inRail = self.railPanel?.frame.contains(pt) ?? false
                    let inPop = self.popoverPanel?.frame.contains(pt) ?? false
                    if !inRail && !inPop {
                        self.dismissPopover(collapseRail: true)
                    }
                }
            }
        }
        if escKeyMonitor == nil {
            escKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                if event.keyCode == 53 {
                    Task { @MainActor [weak self] in
                        self?.dismissPopover(collapseRail: true)
                    }
                    return nil
                }
                return event
            }
        }
    }

    func removeOutsideClickMonitors() {
        if let m = outsideClickMonitor {
            NSEvent.removeMonitor(m)
            outsideClickMonitor = nil
        }
        if let k = escKeyMonitor {
            NSEvent.removeMonitor(k)
            escKeyMonitor = nil
        }
    }

    func removeAllMonitors() {
        removeOutsideClickMonitors()
        if let m = pointerMoveMonitor {
            NSEvent.removeMonitor(m)
            pointerMoveMonitor = nil
        }
        if let l = localPointerMonitor {
            NSEvent.removeMonitor(l)
            localPointerMonitor = nil
        }
    }
}
