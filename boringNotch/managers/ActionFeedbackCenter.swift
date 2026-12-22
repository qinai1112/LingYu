//
//  ActionFeedbackCenter.swift
//  boringNotch
//
//  LingYu 5.2.0: Unified operation feedback layer (shared between closed-notch pill
//  and open-notch inline status bar, zero extra floating windows, zero height jump)
//  + strict SafeFileUndoManager (60s TTL, inode/mtime/size/conflict verification).
//

import AppKit
import Combine
import Foundation
import SwiftUI

// MARK: - Unified Operation Feedback Center

enum ActionFeedbackKind: Int, Equatable {
    case progress = 1
    case success = 2
    case undoable = 3
    case error = 4

    var defaultDisplaySeconds: TimeInterval? {
        switch self {
        case .progress: return nil
        case .success: return 3.0
        case .undoable: return 10.0
        case .error: return 6.0
        }
    }
}

struct ActionFeedbackAction: Identifiable {
    let id: String
    let label: String
    let accessibilityLabel: String
    let isPrimary: Bool
    let handler: @MainActor () async -> Void

    init(
        id: String = UUID().uuidString,
        label: String,
        accessibilityLabel: String? = nil,
        isPrimary: Bool = true,
        handler: @escaping @MainActor () async -> Void
    ) {
        self.id = id
        self.label = label
        self.accessibilityLabel = accessibilityLabel ?? label
        self.isPrimary = isPrimary
        self.handler = handler
    }
}

struct ActionFeedbackItem: Identifiable {
    let id: String
    var kind: ActionFeedbackKind
    var title: String
    var detail: String?
    var progress: Double?
    var primaryAction: ActionFeedbackAction?
    var secondaryAction: ActionFeedbackAction?
    var undoOperationId: String?
    let createdAt: Date
    var updatedAt: Date
    var expiresAt: Date?
    let revision = UUID()
    var isExecutingAction: Bool = false
}

@MainActor
final class ActionFeedbackCenter: ObservableObject {
    static let shared = ActionFeedbackCenter()

    static let maxHistoryItems = 20

    @Published private(set) var activeBanner: ActionFeedbackItem? = nil
    @Published private(set) var recentHistory: [ActionFeedbackItem] = []

    private var activeTasks: [String: ActionFeedbackItem] = [:]
    private var lastProgressEmitAt: [String: TimeInterval] = [:]
    private var userDismissedProgressIds: Set<String> = []
    private var dismissTask: Task<Void, Never>?
    private var hoveredID: String?

    func clearHistory() {
        recentHistory.removeAll { entry in
            guard let uid = entry.undoOperationId else { return true }
            return SafeFileUndoManager.shared.operation(id: uid) == nil
        }
    }

    private init() {
        LiveActivityHub.shared.registerCallbackHandler(prefix: "feedback:") { [weak self] callbackId, decision in
            Task { @MainActor [weak self] in
                self?.handleLiveActivityCallback(callbackId: callbackId, decision: decision)
            }
        }
    }

    // MARK: - Public Reporting API (Single Source of Truth)

    func reportProgress(
        id: String,
        title: String,
        progress: Double? = nil,
        detail: String? = nil,
        mirrorToClosedNotch: Bool = false
    ) {
        if userDismissedProgressIds.contains(id) {
            return
        }
        let nowUptime = ProcessInfo.processInfo.systemUptime
        // Cap progress refreshes to <= 4 Hz per task ID
        if let last = lastProgressEmitAt[id], nowUptime - last < 0.25 {
            return
        }
        lastProgressEmitAt[id] = nowUptime

        let now = Date()
        let item = ActionFeedbackItem(
            id: id,
            kind: .progress,
            title: title,
            detail: detail,
            progress: progress.map { min(1.0, max(0.0, $0)) },
            primaryAction: nil,
            secondaryAction: nil,
            undoOperationId: nil,
            createdAt: activeTasks[id]?.createdAt ?? now,
            updatedAt: now,
            expiresAt: nil
        )
        activeTasks[id] = item
        recomputeActiveBanner()

        if mirrorToClosedNotch {
            mirrorToLiveActivity(item)
        }
    }

    func reportSuccess(
        id: String,
        title: String,
        detail: String? = nil,
        primaryAction: ActionFeedbackAction? = nil,
        secondaryAction: ActionFeedbackAction? = nil,
        mirrorToClosedNotch: Bool = true
    ) {
        lastProgressEmitAt.removeValue(forKey: id)
        userDismissedProgressIds.remove(id)
        let now = Date()
        let ttl = ActionFeedbackKind.success.defaultDisplaySeconds ?? 3.0
        let item = ActionFeedbackItem(
            id: id,
            kind: .success,
            title: title,
            detail: detail,
            progress: 1.0,
            primaryAction: primaryAction,
            secondaryAction: secondaryAction,
            undoOperationId: nil,
            createdAt: activeTasks[id]?.createdAt ?? now,
            updatedAt: now,
            expiresAt: now.addingTimeInterval(ttl)
        )
        activeTasks[id] = item
        appendToRecentHistory(item)
        recomputeActiveBanner()
        if mirrorToClosedNotch {
            mirrorToLiveActivity(item)
        }
    }

    func reportUndoable(
        id: String,
        title: String,
        operation: UndoableFileOperation,
        secondaryAction: ActionFeedbackAction? = nil,
        mirrorToClosedNotch: Bool = true,
        onAfterUndo: (@MainActor () -> Void)? = nil
    ) {
        lastProgressEmitAt.removeValue(forKey: id)
        userDismissedProgressIds.remove(id)
        let now = Date()
        let opId = operation.id
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(max(0, operation.expiresAt.timeIntervalSinceNow)))
            guard !Task.isCancelled, let self else { return }
            SafeFileUndoManager.shared.pruneExpired()
            if self.activeTasks[id]?.undoOperationId == opId { self.dismiss(id: id) }
            if let i = self.recentHistory.firstIndex(where: { $0.undoOperationId == opId }) {
                self.recentHistory[i].primaryAction = nil
                self.recentHistory[i].detail = "撤销已过期"
            }
        }
        let undoAction = ActionFeedbackAction(
            id: "undo-\(opId)",
            label: "撤销",
            accessibilityLabel: "安全撤销：\(title)",
            isPrimary: true
        ) { [weak self] in
            self?.triggerUndo(feedbackId: id, operationId: opId, afterUndo: onAfterUndo)
        }
        let item = ActionFeedbackItem(
            id: id,
            kind: .undoable,
            title: title,
            detail: nil,
            progress: 1.0,
            primaryAction: undoAction,
            secondaryAction: secondaryAction,
            undoOperationId: opId,
            createdAt: activeTasks[id]?.createdAt ?? now,
            updatedAt: now,
            expiresAt: now.addingTimeInterval(ActionFeedbackKind.undoable.defaultDisplaySeconds ?? 10.0)
        )
        activeTasks[id] = item
        appendToRecentHistory(item)
        recomputeActiveBanner()
        if mirrorToClosedNotch {
            mirrorToLiveActivity(item)
        }
    }

    func reportError(
        id: String,
        title: String,
        detail: String? = nil,
        retryAction: ActionFeedbackAction? = nil,
        secondaryAction: ActionFeedbackAction? = nil,
        mirrorToClosedNotch: Bool = true
    ) {
        lastProgressEmitAt.removeValue(forKey: id)
        userDismissedProgressIds.remove(id)
        let now = Date()
        let item = ActionFeedbackItem(
            id: id,
            kind: .error,
            title: title,
            detail: detail,
            progress: nil,
            primaryAction: retryAction,
            secondaryAction: secondaryAction,
            undoOperationId: nil,
            createdAt: activeTasks[id]?.createdAt ?? now,
            updatedAt: now,
            expiresAt: now.addingTimeInterval(ActionFeedbackKind.error.defaultDisplaySeconds ?? 6.0)
        )
        activeTasks[id] = item
        appendToRecentHistory(item)
        recomputeActiveBanner()
        if mirrorToClosedNotch {
            mirrorToLiveActivity(item)
        }
    }

    func dismiss(id: String) {
        lastProgressEmitAt.removeValue(forKey: id)
        activeTasks.removeValue(forKey: id)
        LiveActivityHub.shared.removeExternal(id: "feedback.\(id)")
        recomputeActiveBanner()
    }

    /// Invoked when the user explicitly clicks the banner close button (×).
    /// Suppresses subsequent progress updates for the same ongoing task (and sibling
    /// transfer progress bars) so the bar stays dismissed until the task completes.
    func userDismiss(id: String) {
        if activeTasks[id]?.kind == .progress {
            userDismissedProgressIds.insert(id)
            if id.hasPrefix("transfer.") {
                let siblingTransferIds = activeTasks.values
                    .filter { $0.kind == .progress && $0.id.hasPrefix("transfer.") && $0.id != id }
                    .map(\.id)
                for siblingId in siblingTransferIds {
                    userDismissedProgressIds.insert(siblingId)
                    lastProgressEmitAt.removeValue(forKey: siblingId)
                    activeTasks.removeValue(forKey: siblingId)
                    LiveActivityHub.shared.removeExternal(id: "feedback.\(siblingId)")
                }
            }
        }
        dismiss(id: id)
    }

    func didRestoreFile(_ url: URL) {
        SafeFileUndoManager.shared.forgetRestored(url)
        for item in recentHistory {
            guard let uid = item.undoOperationId, SafeFileUndoManager.shared.operation(id:uid) == nil else { continue }
            dismiss(id:item.id)
            recentHistory.removeAll { $0.id == item.id }
        }
    }

    func dismissProgress(id: String) {
        userDismissedProgressIds.remove(id)
        if activeTasks[id]?.kind == .progress { dismiss(id: id) }
    }

    func setBannerHovered(_ hovered: Bool, id: String) {
        if hovered {
            guard activeBanner?.id == id, hoveredID != id else { return }
            hoveredID = id
            rescheduleBannerDismiss()
        } else if hoveredID == id {
            hoveredID = nil
            recomputeActiveBanner()
        }
    }

    @discardableResult
    func undoLatest() -> Bool {
        for item in recentHistory {
            guard let uid = item.undoOperationId, let action = item.primaryAction,
                  !item.isExecutingAction, SafeFileUndoManager.shared.operation(id: uid) != nil else { continue }
            invokeAction(action, for: item.id)
            return true
        }
        return false
    }

    func invokeAction(_ action: ActionFeedbackAction, for feedbackId: String) {
        let revision = activeTasks[feedbackId]?.revision
        if var existing = activeTasks[feedbackId] {
            guard !existing.isExecutingAction else { return }
            existing.isExecutingAction = true
            activeTasks[feedbackId] = existing
            recomputeActiveBanner()
        }
        Task { @MainActor [weak self] in
            await action.handler()
            guard let self else { return }
            guard let revision, self.activeTasks[feedbackId]?.revision == revision else { return }
            if var cur = self.activeTasks[feedbackId] {
                cur.isExecutingAction = false
                self.activeTasks[feedbackId] = cur
            }
            if action.label != "撤销" {
                self.dismiss(id: feedbackId)
            }
        }
    }

    // MARK: - Private Helpers

    private func triggerUndo(feedbackId: String, operationId: String, afterUndo: (@MainActor () -> Void)?) {
        let result = SafeFileUndoManager.shared.performUndo(operationId: operationId)
        if result.restoredCount > 0 {
            afterUndo?()
        }
        // Clear primary undo action from history entry so it cannot be triggered twice
        if let idx = recentHistory.firstIndex(where: { $0.undoOperationId == operationId }) {
            let old = recentHistory[idx]
            recentHistory[idx] = ActionFeedbackItem(
                id: old.id,
                kind: result.skippedCount == 0 && result.restoredCount > 0 ? .success : old.kind,
                title: result.restoredCount > 0 ? "\(old.title)（已撤销）" : old.title,
                detail: result.reason,
                progress: old.progress,
                primaryAction: nil,
                secondaryAction: old.secondaryAction,
                undoOperationId: nil,
                createdAt: old.createdAt,
                updatedAt: Date(),
                expiresAt: nil
            )
        }
        let revealAction: ActionFeedbackAction? = result.conflictURLs.first.map { conflictURL in
            ActionFeedbackAction(label: "定位", accessibilityLabel: "在访达中定位冲突文件") {
                NSWorkspace.shared.activateFileViewerSelecting([conflictURL])
            }
        }
        if result.skippedCount == 0 && result.restoredCount > 0 {
            reportSuccess(id: "\(feedbackId).undone", title: result.reason, mirrorToClosedNotch: true)
            dismiss(id: feedbackId)
        } else {
            reportError(id: "\(feedbackId).undone", title: result.reason, retryAction: revealAction, mirrorToClosedNotch: true)
            dismiss(id: feedbackId)
        }
    }

    private func handleLiveActivityCallback(callbackId: String, decision: String) {
        let rawId = callbackId.replacingOccurrences(of: "feedback:", with: "")
        guard let item = activeTasks[rawId] ?? recentHistory.first(where: { $0.id == rawId }) else { return }
        if decision == "primary", let action = item.primaryAction {
            invokeAction(action, for: rawId)
        } else if decision == "secondary", let action = item.secondaryAction {
            invokeAction(action, for: rawId)
        }
    }

    private func appendToRecentHistory(_ item: ActionFeedbackItem) {
        recentHistory.removeAll { $0.id == item.id }
        recentHistory.insert(item, at: 0)
        // Trim to 20 items while NEVER evicting an item whose undo token is still unexpired
        if recentHistory.count > Self.maxHistoryItems {
            while recentHistory.count > Self.maxHistoryItems {
                if let removeIdx = recentHistory.lastIndex(where: { entry in
                    guard let uid = entry.undoOperationId else { return true }
                    return SafeFileUndoManager.shared.operation(id: uid) == nil
                }) {
                    recentHistory.remove(at: removeIdx)
                } else {
                    break
                }
            }
        }
    }

    private func recomputeActiveBanner() {
        let now = Date()
        activeTasks = activeTasks.filter { _, val in
            guard let exp = val.expiresAt else { return true }
            return exp > now || val.id == hoveredID
        }
        let sorted = activeTasks.values.filter { $0.kind == .error || $0.kind == .progress }.sorted { lhs, rhs in
            if lhs.kind.rawValue != rhs.kind.rawValue {
                return lhs.kind.rawValue > rhs.kind.rawValue
            }
            return lhs.updatedAt > rhs.updatedAt
        }
        if hoveredID != sorted.first?.id { hoveredID = nil }
        activeBanner = sorted.first
        rescheduleBannerDismiss()
    }

    private func rescheduleBannerDismiss() {
        dismissTask?.cancel()
        dismissTask = nil
        let now = Date()
        guard let earliest = activeTasks.values.filter({ $0.id != hoveredID }).compactMap(\.expiresAt).min() else { return }
        let delay = max(0.2, earliest.timeIntervalSince(now) + 0.05)
        dismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.recomputeActiveBanner()
        }
    }

    private func mirrorToLiveActivity(_ item: ActionFeedbackItem) {
        guard item.kind == .error || item.kind == .progress else {
            LiveActivityHub.shared.removeExternal(id: "feedback.\(item.id)")
            return
        }
        let status: LiveActivityStatus = {
            switch item.kind {
            case .progress: return .running
            case .success, .undoable: return .success
            case .error: return .error
            }
        }()
        let accentHex: String = {
            switch item.kind {
            case .progress: return "#38BDF8"
            case .success: return "#22C55E"
            case .undoable: return "#F59E0B"
            case .error: return "#EF4444"
            }
        }()
        let icon: String = {
            switch item.kind {
            case .progress: return "arrow.up.circle.fill"
            case .success, .undoable: return "checkmark.circle.fill"
            case .error: return "exclamationmark.triangle.fill"
            }
        }()
        // Priority stays below recording(92) / KVM(90) / urgentApproval(100) so high-priority controls are never occluded
        let priority: Int = (item.kind == .error || item.kind == .undoable) ? 74 : 66
        var actions: [LiveActivityAction] = []
        if let primary = item.primaryAction {
            actions.append(
                LiveActivityAction(
                    label: primary.label,
                    type: .callback,
                    callbackId: "feedback:\(item.id)",
                    decision: "primary",
                    accentHex: accentHex
                )
            )
        }
        if let secondary = item.secondaryAction {
            actions.append(
                LiveActivityAction(
                    label: secondary.label,
                    type: .callback,
                    callbackId: "feedback:\(item.id)",
                    decision: "secondary",
                    accentHex: "#94A3B8"
                )
            )
        }
        let compact: String = {
            if let p = item.progress, item.kind == .progress {
                return "\(Int(round(p * 100)))%"
            }
            return item.kind == .error ? "!" : "✓"
        }()

        LiveActivityHub.shared.upsertExternal(
            LiveActivityItem(
                id: "feedback.\(item.id)",
                source: .localApi,
                priority: priority,
                status: status,
                progress: item.progress,
                isIndeterminate: item.kind == .progress && item.progress == nil,
                title: item.title,
                compactText: compact,
                icon: icon,
                accentHex: accentHex,
                actions: actions,
                updatedAt: item.updatedAt,
                expiresAt: item.expiresAt ?? Date().addingTimeInterval(20),
                dismissible: true
            )
        )
    }
}
