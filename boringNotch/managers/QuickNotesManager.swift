//
//  QuickNotesManager.swift
//  boringNotch
//
//  Phase 4: Lightweight Quick Notes + Single-Shot Due Reminder Capsules.
//  - Atomic persistence to ~/Library/Application Support/LingYu/quick_notes.json
//  - Zero-polling single-shot reminder scheduler + automatic sleep/wake catch-up
//  - Integrates directly into LiveActivityHub with "推迟 10m" and "已完成" inline actions
//

import AppKit
import Combine
import Foundation
import SwiftUI

enum ClipboardPanelSubTab: String, CaseIterable {
    case history = "剪贴板"
    case notes = "便签"
}

struct QuickNoteItem: Identifiable, Codable, Equatable {
    let id: UUID
    var text: String
    var isPinned: Bool
    var isCompleted: Bool
    let createdAt: Date
    var updatedAt: Date
    var reminderAt: Date?
    var reminderFired: Bool

    init(
        id: UUID = UUID(),
        text: String,
        isPinned: Bool = false,
        isCompleted: Bool = false,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        reminderAt: Date? = nil,
        reminderFired: Bool = false
    ) {
        self.id = id
        self.text = text
        self.isPinned = isPinned
        self.isCompleted = isCompleted
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.reminderAt = reminderAt
        self.reminderFired = reminderFired
    }
}

@MainActor
final class QuickNotesManager: ObservableObject {
    static let shared = QuickNotesManager()

    @Published private(set) var notes: [QuickNoteItem] = []
    @Published var activeClipboardSubTab: ClipboardPanelSubTab = .history
    @Published var wantsKeyboardFocus: Bool = false
    @Published var focusInputTrigger: Int = 0
    @Published var statusMessage: String = ""

    private var nextReminderTask: Task<Void, Never>?
    private var statusClearTask: Task<Void, Never>?
    private var wakeObserver: NSObjectProtocol?

    private let storageURL: URL = {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = appSupport.appendingPathComponent("LingYu", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("quick_notes.json")
    }()

    var sortedNotes: [QuickNoteItem] {
        notes.sorted { a, b in
            if a.isCompleted != b.isCompleted { return !a.isCompleted }
            if a.isPinned != b.isPinned { return a.isPinned }
            return a.updatedAt > b.updatedAt
        }
    }

    var activeCount: Int {
        notes.filter { !$0.isCompleted }.count
    }

    var completedCount: Int {
        notes.filter(\.isCompleted).count
    }

    private init() {
        loadFromDisk()
        registerLiveActivityCallbacks()
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.checkDueRemindersAndReschedule()
            }
        }
        checkDueRemindersAndReschedule()
    }

    func start() {
        checkDueRemindersAndReschedule()
    }

    func requestQuickEntry() {
        activeClipboardSubTab = .notes
        BoringViewCoordinator.shared.currentView = .clipboard
        acquireKeyboardFocus()
        focusInputTrigger &+= 1
    }

    func acquireKeyboardFocus() {
        wantsKeyboardFocus = true
        NSApp.activate(ignoringOtherApps: true)
        for window in NSApp.windows where window is BoringNotchSkyLightWindow || window is BoringNotchWindow {
            if window.isVisible {
                window.makeKey()
            }
        }
    }

    func releaseKeyboardFocus(reactivateFrontmostApp: Bool = false) {
        var notchWasKey = false
        for window in NSApp.windows where window is BoringNotchSkyLightWindow || window is BoringNotchWindow {
            if window.isKeyWindow {
                notchWasKey = true
            }
            if window.firstResponder is NSTextView || window.firstResponder is NSTextField {
                window.makeFirstResponder(nil)
            }
        }
        if wantsKeyboardFocus {
            wantsKeyboardFocus = false
        }
        if reactivateFrontmostApp && notchWasKey {
            if let frontApp = NSWorkspace.shared.frontmostApplication,
               frontApp.bundleIdentifier != Bundle.main.bundleIdentifier {
                frontApp.activate()
            }
        }
    }

    func addNote(text rawText: String, reminderAt: Date? = nil) {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let note = QuickNoteItem(
            text: String(trimmed.prefix(500)),
            reminderAt: reminderAt,
            reminderFired: false
        )
        notes.insert(note, at: 0)
        if notes.count > 120 {
            notes = Array(notes.prefix(120))
        }
        saveToDisk()
        checkDueRemindersAndReschedule()
        flashStatus(reminderAt != nil ? "已记录并设置提醒" : "已保存便签")
    }

    func addFromClipboard(_ rawText: String) {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        addNote(text: trimmed, reminderAt: nil)
    }

    func togglePin(id: UUID) {
        guard let idx = notes.firstIndex(where: { $0.id == id }) else { return }
        notes[idx].isPinned.toggle()
        notes[idx].updatedAt = Date()
        saveToDisk()
    }

    func toggleCompleted(id: UUID) {
        guard let idx = notes.firstIndex(where: { $0.id == id }) else { return }
        notes[idx].isCompleted.toggle()
        notes[idx].updatedAt = Date()
        if notes[idx].isCompleted {
            LiveActivityHub.shared.removeExternal(id: reminderActivityId(for: id))
        }
        saveToDisk()
        checkDueRemindersAndReschedule()
    }

    func markCompleted(id: UUID) {
        guard let idx = notes.firstIndex(where: { $0.id == id }) else { return }
        notes[idx].isCompleted = true
        notes[idx].reminderFired = true
        notes[idx].updatedAt = Date()
        LiveActivityHub.shared.removeExternal(id: reminderActivityId(for: id))
        saveToDisk()
        checkDueRemindersAndReschedule()
    }

    func deleteNote(id: UUID) {
        notes.removeAll { $0.id == id }
        LiveActivityHub.shared.removeExternal(id: reminderActivityId(for: id))
        saveToDisk()
        checkDueRemindersAndReschedule()
    }

    func clearCompleted() {
        let completedIds = notes.filter(\.isCompleted).map(\.id)
        notes.removeAll { $0.isCompleted }
        for id in completedIds {
            LiveActivityHub.shared.removeExternal(id: reminderActivityId(for: id))
        }
        saveToDisk()
        checkDueRemindersAndReschedule()
        flashStatus("已清理已完成便签")
    }

    func copyNote(id: UUID) {
        guard let note = notes.first(where: { $0.id == id }) else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(note.text, forType: .string)
        flashStatus("已复制便签内容")
    }

    func setReminder(id: UUID, at date: Date?) {
        guard let idx = notes.firstIndex(where: { $0.id == id }) else { return }
        notes[idx].reminderAt = date
        notes[idx].reminderFired = false
        notes[idx].isCompleted = false
        notes[idx].updatedAt = Date()
        LiveActivityHub.shared.removeExternal(id: reminderActivityId(for: id))
        saveToDisk()
        checkDueRemindersAndReschedule()
        flashStatus(date != nil ? "已更新提醒时间" : "已取消提醒")
    }

    func snoozeReminder(id: UUID, minutes: Int = 10) {
        guard let idx = notes.firstIndex(where: { $0.id == id }) else { return }
        notes[idx].reminderAt = Date().addingTimeInterval(TimeInterval(minutes * 60))
        notes[idx].reminderFired = false
        notes[idx].isCompleted = false
        notes[idx].updatedAt = Date()
        LiveActivityHub.shared.removeExternal(id: reminderActivityId(for: id))
        saveToDisk()
        checkDueRemindersAndReschedule()
        flashStatus("已推迟 \(minutes) 分钟")
    }

    // MARK: - Single-Shot Zero-Polling Reminder Scheduler

    func checkDueRemindersAndReschedule() {
        nextReminderTask?.cancel()
        nextReminderTask = nil

        let now = Date()
        var changed = false
        var earliestFuture: Date? = nil

        for idx in notes.indices {
            guard !notes[idx].isCompleted, let due = notes[idx].reminderAt else { continue }
            if !notes[idx].reminderFired {
                if due <= now.addingTimeInterval(1.0) {
                    notes[idx].reminderFired = true
                    changed = true
                    fireReminderCapsule(for: notes[idx], now: now)
                } else if earliestFuture == nil || due < earliestFuture! {
                    earliestFuture = due
                }
            }
        }

        if changed {
            saveToDisk()
        }

        if let nextDue = earliestFuture {
            let delay = max(1.0, nextDue.timeIntervalSince(now))
            nextReminderTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { return }
                self?.checkDueRemindersAndReschedule()
            }
        }
    }

    private func fireReminderCapsule(for note: QuickNoteItem, now: Date) {
        NSSound(named: NSSound.Name("Glass"))?.play()

        let overdueMin = note.reminderAt.map { max(0, Int(now.timeIntervalSince($0) / 60)) } ?? 0
        let compact = overdueMin >= 1 ? "超时\(overdueMin)m" : "到点"
        let snippet = note.text.replacingOccurrences(of: "\n", with: " ")
        let idStr = note.id.uuidString

        LiveActivityHub.shared.upsertExternal(LiveActivityItem(
            id: reminderActivityId(for: note.id),
            source: .localApi,
            priority: 98,
            status: .waiting,
            isIndeterminate: true,
            title: "提醒 · \(String(snippet.prefix(34)))",
            compactText: compact,
            icon: "bell",
            accentHex: "#F59E0B",
            actions: [
                LiveActivityAction(
                    label: "推迟 10m",
                    type: .callback,
                    callbackId: "note_snooze:\(idStr)",
                    decision: "snooze",
                    accentHex: "#64748B"
                ),
                LiveActivityAction(
                    label: "已完成",
                    type: .callback,
                    callbackId: "note_done:\(idStr)",
                    decision: "done",
                    accentHex: "#22C55E"
                )
            ],
            updatedAt: now,
            expiresAt: now.addingTimeInterval(1800),
            dismissible: true
        ))
    }

    private func registerLiveActivityCallbacks() {
        LiveActivityHub.shared.registerCallbackHandler(prefix: "note_snooze:") { [weak self] cbId, _ in
            let raw = String(cbId.dropFirst("note_snooze:".count))
            guard let uuid = UUID(uuidString: raw) else { return }
            Task { @MainActor [weak self] in
                self?.snoozeReminder(id: uuid, minutes: 10)
            }
        }
        LiveActivityHub.shared.registerCallbackHandler(prefix: "note_done:") { [weak self] cbId, _ in
            let raw = String(cbId.dropFirst("note_done:".count))
            guard let uuid = UUID(uuidString: raw) else { return }
            Task { @MainActor [weak self] in
                self?.markCompleted(id: uuid)
            }
        }
    }

    private func reminderActivityId(for id: UUID) -> String {
        "note.reminder.\(id.uuidString)"
    }

    private func flashStatus(_ text: String) {
        statusClearTask?.cancel()
        statusMessage = text
        statusClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.2))
            guard !Task.isCancelled else { return }
            self?.statusMessage = ""
        }
    }

    // MARK: - Atomic Persistence

    private func loadFromDisk() {
        guard let data = try? Data(contentsOf: storageURL),
              let decoded = try? JSONDecoder().decode([QuickNoteItem].self, from: data)
        else { return }
        notes = decoded
    }

    private func saveToDisk() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted]
        guard let data = try? encoder.encode(notes) else { return }
        try? data.write(to: storageURL, options: [.atomic])
    }
}
