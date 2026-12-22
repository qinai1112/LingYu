import AppKit
import Combine
import Foundation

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
