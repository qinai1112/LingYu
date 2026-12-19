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

// MARK: - Safe Local File Undo Manager

struct UndoableFileEntry: Equatable {
    let sourceURL: URL
    let destinationURL: URL
    let inode: UInt64
    let deviceId: Int32
    let fileSize: Int64
    let modifiedAt: Date?
}

struct UndoableFileOperation: Identifiable {
    let id: String
    let label: String
    let entries: [UndoableFileEntry]
    let createdAt: Date
    let expiresAt: Date

    var remainingSeconds: Int {
        max(0, Int(ceil(expiresAt.timeIntervalSinceNow)))
    }

    var isExpired: Bool {
        Date() >= expiresAt
    }
}

struct SafeUndoResult {
    let restoredCount: Int
    let skippedCount: Int
    let conflictURLs: [URL]
    let reason: String
}

@MainActor
final class SafeFileUndoManager: ObservableObject {
    static let shared = SafeFileUndoManager()
    static let undoValiditySeconds: TimeInterval = 60.0

    @Published private(set) var operations: [UndoableFileOperation] = []

    private init() {}

    // Keep the original file name inside a unique, dated folder on the same volume.
    // The 60s shortcut expires independently of the seven-day recovery window.
    func stageDeletion(_ source: URL, in directory: URL, label: String) -> UndoableFileOperation? {
        stageDeletions([source], in: directory, label: label)
    }

    /// Moves auto-pruned overflow items into the 7-day recent-trash staging folder
    /// silently (recoverable from Media Library -> 最近删除, without firing user undo UI).
    func archiveSilently(_ sources: [URL], in directory: URL) -> Set<URL> {
        guard !sources.isEmpty else { return [] }
        let fm = FileManager.default
        let folder = directory.appendingPathComponent("recent-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString)", isDirectory: true)
        var moved = Set<URL>()
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            for source in sources {
                guard (try? source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                let target = folder.appendingPathComponent(source.lastPathComponent)
                if (try? fm.moveItem(at: source, to: target)) != nil {
                    moved.insert(source)
                }
            }
            if moved.isEmpty { try? fm.removeItem(at: folder) }
        } catch {
            return []
        }
        return moved
    }

    func stageDeletions(_ sources: [URL], in directory: URL, label: String) -> UndoableFileOperation? {
        stageGroupedDeletion(sources.map { ($0, directory) }, label: label)
    }

    func stageGroupedDeletion(_ groups: [(URL,URL)], label: String) -> UndoableFileOperation? {
        guard !groups.isEmpty else { return nil }
        let fm = FileManager.default
        let token = "recent-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString)"
        var moved: [(from: URL, to: URL)] = []
        do {
            for (source, directory) in groups {
                let folder = directory.appendingPathComponent(token, isDirectory: true)
                do { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
                catch { continue }
                guard (try? source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                let target = folder.appendingPathComponent(source.lastPathComponent)
                do {
                    try fm.moveItem(at: source, to: target)
                    moved.append((source, target))
                } catch { continue }
            }
            guard let op = recordLocalMoveOrRename(label: label, moves: moved) else {
                for pair in moved { try? fm.moveItem(at: pair.to, to: pair.from) }
                throw CocoaError(.fileWriteUnknown)
            }
            return op
        } catch {
            ActionFeedbackCenter.shared.reportError(id: UUID().uuidString,
                title: "\(label)失败，请检查原目录和最近删除", detail: error.localizedDescription)
            return nil
        }
    }

    // After relaunch, use deletion time encoded in the staging name, never the
    // original capture's modification date. Only process our own staging files.
    func retireOrphans(in directory: URL) {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files {
            if file.lastPathComponent.hasPrefix("recent-") {
                let parts = file.lastPathComponent.split(separator: "-", maxSplits: 2)
                guard parts.count == 3, UUID(uuidString: String(parts[2])) != nil,
                      let stamp = Double(parts[1]), stamp.isFinite else { continue }
                if Date().timeIntervalSince1970 - stamp > 604800 {
                    try? fm.trashItem(at: file, resultingItemURL: nil)
                }
                continue
            }
            let parts = file.deletingPathExtension().lastPathComponent.split(separator: "-", maxSplits: 2)
            guard parts.count == 3, parts[0] == "del", UUID(uuidString: String(parts[2])) != nil,
                  let epoch = TimeInterval(parts[1]), epoch.isFinite else { continue }
            let delay = min(65, max(0, epoch + 65 - Date().timeIntervalSince1970))
            Task.detached(priority: .utility) {
                try? await Task.sleep(for: .seconds(delay))
                try? FileManager.default.trashItem(at: file, resultingItemURL: nil)
            }
        }
    }

    /// Records a completed local move or rename ONLY if destination exists on the same volume
    /// as the original source parent directory. Never offers fake undo across volumes or remote targets.
    @discardableResult
    func recordLocalMoveOrRename(label: String, moves: [(from: URL, to: URL)]) -> UndoableFileOperation? {
        pruneExpired()
        var entries: [UndoableFileEntry] = []
        let fm = FileManager.default

        for (src, dst) in moves {
            guard src.isFileURL, dst.isFileURL, src.standardizedFileURL != dst.standardizedFileURL else { continue }
            guard fm.fileExists(atPath: dst.path) else { continue }

            var dstStat = stat()
            guard lstat(dst.path, &dstStat) == 0 else { continue }
            // Verify source parent directory resides on the exact same volume (no cross-volume auto-undo)
            let srcParent = src.deletingLastPathComponent()
            var srcParentStat = stat()
            guard lstat(srcParent.path, &srcParentStat) == 0,
                  srcParentStat.st_dev == dstStat.st_dev else {
                continue
            }

            let mdate = (try? dst.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            entries.append(
                UndoableFileEntry(
                    sourceURL: src,
                    destinationURL: dst,
                    inode: dstStat.st_ino,
                    deviceId: dstStat.st_dev,
                    fileSize: dstStat.st_size,
                    modifiedAt: mdate
                )
            )
        }

        guard !entries.isEmpty else { return nil }
        let now = Date()
        let op = UndoableFileOperation(
            id: "undo.\(UUID().uuidString.prefix(8))",
            label: label,
            entries: entries,
            createdAt: now,
            expiresAt: now.addingTimeInterval(Self.undoValiditySeconds)
        )
        operations.insert(op, at: 0)
        
        return op
    }

    func operation(id: String) -> UndoableFileOperation? {
        return operations.first(where: { $0.id == id && !$0.isExpired })
    }

    func performUndo(operationId: String) -> SafeUndoResult {
        pruneExpired()
        guard let idx = operations.firstIndex(where: { $0.id == operationId }) else {
            return SafeUndoResult(restoredCount: 0, skippedCount: 0, conflictURLs: [], reason: "撤销已过期（超过 60 秒）")
        }
        let op = operations[idx]
        if op.isExpired {
            operations.remove(at: idx)
            return SafeUndoResult(restoredCount: 0, skippedCount: op.entries.count, conflictURLs: [], reason: "撤销已过期（超过 60 秒）")
        }

        let fm = FileManager.default
        var restoredAsCopy = false
        var restored = 0
        var skipped = 0
        var conflicts: [URL] = []
        var lastReason = ""

        // Reverse order ensures batch renames/moves unwind safely without clobbering intermediate names
        for entry in op.entries.reversed() {
            guard fm.fileExists(atPath: entry.destinationURL.path) else {
                skipped += 1
                lastReason = "目标文件已被移动或删除"
                continue
            }

            var st = stat()
            guard lstat(entry.destinationURL.path, &st) == 0,
                  st.st_ino == entry.inode,
                  st.st_dev == entry.deviceId else {
                skipped += 1
                conflicts.append(entry.destinationURL)
                lastReason = "文件身份已变化，已跳过以防误覆盖"
                continue
            }

            if st.st_size != entry.fileSize {
                skipped += 1
                conflicts.append(entry.destinationURL)
                lastReason = "文件已被修改，已跳过撤销"
                continue
            }

            if let origMod = entry.modifiedAt,
               let curMod = (try? entry.destinationURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
               abs(curMod.timeIntervalSince(origMod)) > 1.5 {
                skipped += 1
                conflicts.append(entry.destinationURL)
                lastReason = "文件已被修改，已跳过撤销"
                continue
            }

            var target = entry.sourceURL
            if fm.fileExists(atPath: target.path) {
                let ext = target.pathExtension
                let stem = String(target.deletingPathExtension().lastPathComponent.prefix(42))
                let name = stem + "_已恢复_" + UUID().uuidString.prefix(8)
                target = target.deletingLastPathComponent().appendingPathComponent(String(name))
                if !ext.isEmpty { target.appendPathExtension(ext) }
            }

            let srcDir = entry.sourceURL.deletingLastPathComponent()
            guard fm.isWritableFile(atPath: srcDir.path) else {
                skipped += 1
                conflicts.append(entry.destinationURL)
                lastReason = "原目录无写入权限"
                continue
            }

            do {
                try fm.moveItem(at: entry.destinationURL, to: target)
                if target != entry.sourceURL { restoredAsCopy = true }
                restored += 1
            } catch {
                skipped += 1
                conflicts.append(entry.destinationURL)
                lastReason = "撤销失败：\(error.localizedDescription)"
            }
        }

        operations.remove(at: idx)

        let summary: String
        if restored > 0 && skipped == 0 {
            summary = restoredAsCopy ? "原位置有同名文件，已恢复为副本" : restored == 1 ? "已安全撤销" : "已安全撤销 \(restored) 个文件"
        } else if restored > 0 && skipped > 0 {
            summary = "已撤销 \(restored) 项，跳过 \(skipped) 项（\(lastReason)）"
        } else {
            summary = lastReason.isEmpty ? "无法安全撤销" : lastReason
        }
        return SafeUndoResult(restoredCount: restored, skippedCount: skipped, conflictURLs: conflicts, reason: summary)
    }

    func forgetRestored(_ url: URL) {
        operations = operations.compactMap { op in
            let left = op.entries.filter { $0.destinationURL != url }
            if left.isEmpty { return nil }
            return UndoableFileOperation(id:op.id,label:op.label,entries:left,createdAt:op.createdAt,expiresAt:op.expiresAt)
        }
    }

    func pruneExpired() {
        let now = Date()
        operations.removeAll { $0.expiresAt <= now }
    }
}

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

// MARK: - Compact Inline Feedback Pill (Zero Notch Height Change)

private struct FeedbackHitRegion: NSViewRepresentable {
    func makeNSView(context: Context) -> NotchCardExclusionView { NotchCardExclusionView() }
    func updateNSView(_ view: NotchCardExclusionView, context: Context) {}
}

struct ActionFeedbackInlineBanner: View {
    @ObservedObject var center = ActionFeedbackCenter.shared

    var body: some View {
        if let item = center.activeBanner {
            let tint: Color = {
                switch item.kind {
                case .error: return Color(red: 0.94, green: 0.27, blue: 0.27)
                case .undoable: return Color(red: 0.96, green: 0.65, blue: 0.14)
                case .success: return Color(red: 0.18, green: 0.80, blue: 0.44)
                case .progress: return Color.cyan
                }
            }()
            let symbol: String = {
                switch item.kind {
                case .error: return "exclamationmark.triangle.fill"
                case .undoable: return "arrow.uturn.backward.circle.fill"
                case .success: return "checkmark.circle.fill"
                case .progress: return "arrow.up.right.circle.fill"
                }
            }()

            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(tint)

                Text(item.title)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.92))
                    .lineLimit(1)
                    .truncationMode(.middle)

                if let prog = item.progress, item.kind == .progress {
                    Text("\(Int(round(prog * 100)))%")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(tint)
                        .fixedSize()
                }

                Spacer(minLength: 4)

                if let primary = item.primaryAction {
                    Button {
                        center.invokeAction(primary, for: item.id)
                    } label: {
                        if let uid = item.undoOperationId {
                            TimelineView(.periodic(from: .now, by: 1.0)) { _ in
                                let rem = SafeFileUndoManager.shared.operation(id: uid)?.remainingSeconds ?? 0
                                Text(rem > 0 ? "\(primary.label) \(rem)s" : "已过期")
                                    .font(.system(size: 10, weight: .semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(.black)
                                    .padding(.horizontal, 8)
                                    .frame(height: 18)
                                    .background(Capsule().fill(tint))
                            }
                        } else {
                            Text(primary.label)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 8)
                                .frame(height: 18)
                                .background(Capsule().fill(tint))
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(item.isExecutingAction)
                    .accessibilityLabel(primary.accessibilityLabel)
                }

                if let secondary = item.secondaryAction {
                    Button {
                        center.invokeAction(secondary, for: item.id)
                    } label: {
                        Text(secondary.label)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.white.opacity(0.82))
                            .padding(.horizontal, 7)
                            .frame(height: 18)
                            .background(Capsule().fill(Color.white.opacity(0.12)))
                    }
                    .buttonStyle(.plain)
                    .disabled(item.isExecutingAction)
                    .accessibilityLabel(secondary.accessibilityLabel)
                }

                if center.recentHistory.count > 1 {
                    ActionFeedbackHistoryButton(compact: true)
                }

                Button {
                    center.userDismiss(id: item.id)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.white.opacity(0.45))
                        .frame(width: 16, height: 16)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭提示")
            }
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(
                Capsule()
                    .fill(Color(red: 0.08, green: 0.08, blue: 0.10).opacity(0.96))
                    .overlay(
                        Capsule()
                            .strokeBorder(tint.opacity(0.38), lineWidth: 0.8)
                    )
            )
            .background(FeedbackHitRegion())
            .contentShape(Rectangle())
            .onHover { hovering in
                center.setBannerHovered(hovering, id: item.id)
            }
            .onDisappear { center.setBannerHovered(false, id: item.id) }
            .id(item.id)
            .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
    }
}

// MARK: - Recent Action History Trigger & Popover

struct ActionFeedbackHistoryButton: View {
    @ObservedObject var center = ActionFeedbackCenter.shared
    var compact: Bool = false
    @State private var isPresented: Bool = false

    private var hasActiveUndo: Bool {
        center.recentHistory.contains { entry in
            guard let uid = entry.undoOperationId else { return false }
            return SafeFileUndoManager.shared.operation(id: uid) != nil
        }
    }

    var body: some View {
        if !center.recentHistory.isEmpty {
            Button {
                isPresented.toggle()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: hasActiveUndo ? "arrow.uturn.backward.circle.fill" : "clock.arrow.circlepath")
                        .font(.system(size: compact ? 9.5 : 10, weight: .semibold))
                        .foregroundStyle(hasActiveUndo ? Color(red: 0.96, green: 0.65, blue: 0.14) : .white.opacity(0.75))
                    if !compact {
                        Text(hasActiveUndo ? "可撤销" : "记录")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(hasActiveUndo ? Color(red: 0.96, green: 0.65, blue: 0.14) : .white.opacity(0.8))
                    }
                }
                .padding(.horizontal, compact ? 4 : 7)
                .padding(.vertical, compact ? 2 : 3)
                .background(
                    Capsule()
                        .fill(hasActiveUndo ? Color.orange.opacity(0.16) : Color.white.opacity(compact ? 0.08 : 0.10))
                )
            }
            .buttonStyle(.plain)
            .help("查看近期操作记录与可撤销项（最近 20 条）")
            .accessibilityLabel("查看近期操作记录")
            .popover(isPresented: $isPresented, arrowEdge: .bottom) {
                ActionFeedbackHistoryPopoverView()
                    .onAppear {
                        NotchInteractionCoordinator.shared.setLock(.popover, active: true)
                    }
                    .onDisappear {
                        NotchInteractionCoordinator.shared.setLock(.popover, active: false)
                    }
            }
        }
    }
}

private struct ActionFeedbackHistoryPopoverView: View {
    @ObservedObject var center = ActionFeedbackCenter.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("近期操作记录")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                Text("\(center.recentHistory.count)")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.primary.opacity(0.08)))
                Spacer()
                if !center.recentHistory.isEmpty {
                    Button("清理已过期") {
                        center.clearHistory()
                    }
                    .font(.system(size: 10.5))
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
            }

            if center.recentHistory.isEmpty {
                Text("本次运行尚无操作记录")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 16)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(center.recentHistory) { item in
                            historyRow(item)
                        }
                    }
                }
                .frame(maxHeight: 260)
            }
        }
        .padding(12)
        .frame(width: 310)
    }

    @ViewBuilder
    private func historyRow(_ item: ActionFeedbackItem) -> some View {
        let tint: Color = {
            switch item.kind {
            case .error: return Color(red: 0.94, green: 0.27, blue: 0.27)
            case .undoable: return Color(red: 0.96, green: 0.65, blue: 0.14)
            case .success: return Color(red: 0.18, green: 0.80, blue: 0.44)
            case .progress: return Color.cyan
            }
        }()
        let activeUndoOp = item.undoOperationId.flatMap { SafeFileUndoManager.shared.operation(id: $0) }
        HStack(spacing: 8) {
            Circle().fill(tint).frame(width: 6, height: 6)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.title)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let detail = item.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            Spacer(minLength: 4)
            if let uid = item.undoOperationId, activeUndoOp != nil, let primary = item.primaryAction {
                Button {
                    center.invokeAction(primary, for: item.id)
                } label: {
                    TimelineView(.periodic(from: .now, by: 1.0)) { _ in
                        let rem = SafeFileUndoManager.shared.operation(id: uid)?.remainingSeconds ?? 0
                        Text(rem > 0 ? "撤销 \(rem)s" : "已过期")
                            .font(.system(size: 10, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(rem > 0 ? .black : .secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(rem > 0 ? tint : Color.primary.opacity(0.08)))
                    }
                }
                .buttonStyle(.plain)
            } else if let primary = item.primaryAction, item.undoOperationId == nil {
                Button {
                    center.invokeAction(primary, for: item.id)
                } label: {
                    Text(primary.label)
                        .font(.system(size: 10, weight: .medium))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.primary.opacity(0.10)))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.05)))
    }
}
