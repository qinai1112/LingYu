//
//  LiveActivityHub.swift
//  boringNotch
//
//  Unified closed-notch Live Activity priority arbiter, dual-slot allocator
//  (Main Pill + Right Side Bubble), manual swap/cycle controller, and zero-idle TTL manager.
//

import AppKit
import Combine
import Defaults
import Foundation
import SwiftUI

// MARK: - Data Models (Shared across Phase 1 Built-in, Phase 2 Local API/CI, Phase 3 AI Agent)

enum LiveActivitySource: String, Codable, Equatable {
    case builtin
    case localApi
    case githubCi
    case aiAgent
}

enum LiveActivityBuiltinKind: String, Codable, Equatable {
    case recording
    case kvm
    case recordingSaved
    case screenshot
    case converter
    case archive
    case transfer
    case timerCompleted
    case aiLowQuota
    case music
    case timer
}

enum LiveActivityStatus: String, Codable, Equatable {
    case running
    case waiting
    case quiet
    case unknown
    case success
    case error
}

enum LiveActivityActionType: String, Codable, Equatable {
    case openUrl = "open_url"
    case focusApp = "focus_app"
    case callback = "callback"
    case dismiss = "dismiss"
}

struct LiveActivityAction: Identifiable, Codable, Equatable {
    let id: String
    let label: String
    let type: LiveActivityActionType
    let url: String?
    let appIdentifier: String?
    let callbackId: String?
    let decision: String?
    let accentHex: String?

    init(
        id: String = UUID().uuidString,
        label: String,
        type: LiveActivityActionType,
        url: String? = nil,
        appIdentifier: String? = nil,
        callbackId: String? = nil,
        decision: String? = nil,
        accentHex: String? = nil
    ) {
        self.id = id
        self.label = label
        self.type = type
        self.url = url
        self.appIdentifier = appIdentifier
        self.callbackId = callbackId
        self.decision = decision
        self.accentHex = accentHex
    }
}

struct LiveActivityItem: Identifiable, Codable, Equatable {
    let id: String
    let source: LiveActivitySource
    let builtinKind: LiveActivityBuiltinKind?
    let priority: Int
    let status: LiveActivityStatus
    let progress: Double?
    let isIndeterminate: Bool
    let title: String
    let compactText: String
    let icon: String
    let accentHex: String
    let actions: [LiveActivityAction]
    let startedAt: Date?
    let lastProgressAt: Date?
    let turnKey: String?
    let updatedAt: Date
    let expiresAt: Date?
    let dismissible: Bool

    init(
        id: String,
        source: LiveActivitySource,
        builtinKind: LiveActivityBuiltinKind? = nil,
        priority: Int,
        status: LiveActivityStatus = .running,
        progress: Double? = nil,
        isIndeterminate: Bool = false,
        title: String,
        compactText: String = "",
        icon: String,
        accentHex: String = "#38BDF8",
        actions: [LiveActivityAction] = [],
        startedAt: Date? = nil,
        lastProgressAt: Date? = nil,
        turnKey: String? = nil,
        updatedAt: Date = Date(),
        expiresAt: Date? = nil,
        dismissible: Bool = false
    ) {
        self.id = id
        self.source = source
        self.builtinKind = builtinKind
        self.priority = priority
        self.status = status
        self.progress = progress.map { min(1.0, max(0.0, $0)) }
        self.isIndeterminate = isIndeterminate
        self.title = title
        self.compactText = compactText
        self.icon = icon
        self.accentHex = accentHex
        self.actions = Array(actions.prefix(2))
        self.startedAt = startedAt
        self.lastProgressAt = lastProgressAt
        self.turnKey = turnKey
        self.updatedAt = updatedAt
        self.expiresAt = expiresAt
        self.dismissible = dismissible
    }
}

func formatLiveElapsed(since start: Date, at now: Date = Date()) -> String {
    let total = max(0, Int(now.timeIntervalSince(start)))
    let hours = total / 3600
    let mins = (total % 3600) / 60
    let secs = total % 60
    if hours > 0 {
        return String(format: "%d:%02d:%02d", hours, mins, secs)
    }
    return String(format: "%02d:%02d", mins, secs)
}

struct LiveActivitySlotState: Equatable {
    let primary: LiveActivityItem?
    let secondary: LiveActivityItem?
    let queuedSecondary: [LiveActivityItem]

    var overflowCount: Int {
        max(0, queuedSecondary.count - 1)
    }

    static let empty = LiveActivitySlotState(primary: nil, secondary: nil, queuedSecondary: [])
}

// MARK: - Unified Priority Constants

enum LiveActivityPriority {
    static let urgentApproval: Int = 100
    static let timerCompleted: Int = 100
    static let recording: Int = 92
    static let kvm: Int = 90
    static let recordingSaved: Int = 82
    static let screenshot: Int = 80
    static let aiLowQuota: Int = 78
    static let converter: Int = 72
    static let archive: Int = 70
    static let transfer: Int = 68
    static let githubCi: Int = 62
    static let codingAgent: Int = 60
    static let localApiDefault: Int = 55
    static let timer: Int = 50
    static let music: Int = 40
}

// MARK: - LiveActivityHub

@MainActor
final class LiveActivityHub: ObservableObject {
    static let shared = LiveActivityHub()

    // Claude hooks describe individual tools. The clock outlives the visible pill.
    private var claudeStarts: [String: Date] = [:]
    static let maxExternalActivities = 10
    static let defaultExternalTtlSeconds: TimeInterval = 300
    static let maxExternalTtlSeconds: TimeInterval = 3600
    static let urgentPreemptThreshold: Int = 95

    @Published private(set) var externalActivities: [LiveActivityItem] = []
    @Published var pinnedPrimaryId: String? = nil
    @Published var secondaryCycleIndex: Int = 0

    /// Prefix-routed callback handlers (e.g., Phase 2 "gh_download:", Phase 3 "approval:")
    private var callbackHandlers: [String: (_ callbackId: String, _ decision: String) -> Void] = [:]

    func registerCallbackHandler(prefix: String, handler: @escaping (_ callbackId: String, _ decision: String) -> Void) {
        callbackHandlers[prefix] = handler
    }

    /// Optional observer invoked on every external activity upsert (used by AgentCompletionInbox).
    var onExternalUpsert: ((LiveActivityItem) -> Void)? = nil

    private var expiryTask: Task<Void, Never>?

    private init() {}

    // MARK: - Slot Resolution (Pure, Zero-Side-Effect for SwiftUI Body)

    func resolveSlots(
        builtinItems: [LiveActivityItem],
        hideAiAgents: Bool = false,
        preserveMusicTimerCoexistence: Bool = true
    ) -> LiveActivitySlotState {
        let now = Date()
        let activeExternal = externalActivities.filter { item in
            if hideAiAgents && item.source == .aiAgent { return false }
            guard let exp = item.expiresAt else { return true }
            return exp > now
        }

        // Merge & deduplicate by id (external can never shadow builtin ids)
        var seen = Set<String>()
        var all: [LiveActivityItem] = []
        all.reserveCapacity(builtinItems.count + activeExternal.count)
        for item in builtinItems where seen.insert(item.id).inserted {
            all.append(item)
        }
        for item in activeExternal where seen.insert(item.id).inserted {
            all.append(item)
        }

        guard !all.isEmpty else { return .empty }

        // Deterministic sort: priority desc -> updatedAt desc -> id asc
        all.sort { a, b in
            if a.priority != b.priority { return a.priority > b.priority }
            if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
            return a.id < b.id
        }

        // Determine primary slot (respect manual pin unless an urgent priority>=95 item preempts)
        let primaryIndex: Int = {
            if let top = all.first, top.priority >= Self.urgentPreemptThreshold, top.id != pinnedPrimaryId {
                return 0
            }
            if let pinned = pinnedPrimaryId, let idx = all.firstIndex(where: { $0.id == pinned }) {
                return idx
            }
            return 0
        }()

        let primary = all[primaryIndex]
        var remaining = all
        remaining.remove(at: primaryIndex)

        // User preference: keep existing Music + Timer embedded coexistence when Music is in Main Pill
        if preserveMusicTimerCoexistence, primary.builtinKind == .music {
            remaining.removeAll { $0.builtinKind == .timer }
        }

        guard !remaining.isEmpty else {
            return LiveActivitySlotState(primary: primary, secondary: nil, queuedSecondary: [])
        }

        let safeIdx = ((secondaryCycleIndex % remaining.count) + remaining.count) % remaining.count
        let secondary = remaining[safeIdx]
        return LiveActivitySlotState(primary: primary, secondary: secondary, queuedSecondary: remaining)
    }

    // MARK: - User Interactions (Swap / Cycle / Dismiss)

    func swapPrimaryWithSecondary(slots: LiveActivitySlotState) {
        guard let secondary = slots.secondary else { return }
        if pinnedPrimaryId == secondary.id {
            pinnedPrimaryId = nil
        } else {
            pinnedPrimaryId = secondary.id
        }
        secondaryCycleIndex = 0
    }

    func cycleSecondary(step: Int = 1, queueCount: Int) {
        guard queueCount > 1 else {
            secondaryCycleIndex = 0
            return
        }
        let next = (secondaryCycleIndex + step) % queueCount
        secondaryCycleIndex = next < 0 ? next + queueCount : next
    }

    func clearPinIfStale(activeIds: Set<String>) {
        if let pinned = pinnedPrimaryId, !activeIds.contains(pinned) {
            pinnedPrimaryId = nil
        }
    }

    // MARK: - External Activity CRUD (Phase 2 Local HTTP API / GitHub CI / Phase 3 AI Agent)

    func upsertExternal(_ item: LiveActivityItem) {
        guard item.source != .builtin else { return }

        let now = Date()
        let clampedExpiry: Date
        if let exp = item.expiresAt {
            let maxExp = now.addingTimeInterval(Self.maxExternalTtlSeconds)
            clampedExpiry = min(exp, maxExp)
        } else {
            clampedExpiry = now.addingTimeInterval(Self.defaultExternalTtlSeconds)
        }

        let existing = externalActivities.first(where: { $0.id == item.id })
        let resolvedStartedAt: Date? = {
            if item.source == .aiAgent && item.id.hasPrefix("agent.claude.") {
                claudeStarts = claudeStarts.filter { now.timeIntervalSince($0.value) < 86_400 }
                if item.status == .success || item.status == .error {
                    claudeStarts.removeValue(forKey: item.id)
                    return nil
                }
                if item.status == .waiting || item.status == .quiet || item.status == .unknown {
                    return claudeStarts[item.id]
                }
                let start = item.startedAt ?? claudeStarts[item.id] ?? now
                if claudeStarts.count >= 128, claudeStarts[item.id] == nil,
                   let oldest = claudeStarts.min(by: { $0.value < $1.value })?.key {
                    claudeStarts.removeValue(forKey: oldest)
                }
                claudeStarts[item.id] = start
                return start
            }
            if item.status != .running && item.status != .quiet && item.status != .unknown { return nil }
            if let explicit = item.startedAt { return explicit }
            if let prev = existing,
               (prev.status == .running || prev.status == .quiet || prev.status == .unknown),
               let prevStart = prev.startedAt {
                return prevStart
            }
            if item.source == .aiAgent {
                return now
            }
            return nil
        }()

        // Heartbeats or identical re-reads must NOT advance lastProgressAt.
        let resolvedProgressAt: Date? = {
            if let explicit = item.lastProgressAt { return explicit }
            if let prev = existing {
                let changed = (prev.status != item.status || prev.title != item.title || prev.compactText != item.compactText)
                return changed ? now : (prev.lastProgressAt ?? prev.updatedAt)
            }
            return now
        }()

        let sanitized = LiveActivityItem(
            id: item.id,
            source: item.source,
            builtinKind: nil,
            priority: min(100, max(1, item.priority)),
            status: item.status,
            progress: item.progress,
            isIndeterminate: item.isIndeterminate,
            title: String(item.title.prefix(120)),
            compactText: String(item.compactText.prefix(28)),
            icon: item.icon,
            accentHex: item.accentHex,
            actions: item.actions,
            startedAt: resolvedStartedAt,
            lastProgressAt: resolvedProgressAt,
            turnKey: item.turnKey ?? existing?.turnKey,
            updatedAt: now,
            expiresAt: clampedExpiry,
            dismissible: item.dismissible
        )

        if let idx = externalActivities.firstIndex(where: { $0.id == sanitized.id }) {
            externalActivities[idx] = sanitized
        } else {
            if externalActivities.count >= Self.maxExternalActivities {
                // Evict oldest lowest-priority external activity
                if let evictIdx = externalActivities.enumerated().min(by: { a, b in
                    if a.element.priority != b.element.priority {
                        return a.element.priority < b.element.priority
                    }
                    return a.element.updatedAt < b.element.updatedAt
                })?.offset {
                    let evictedId = externalActivities[evictIdx].id
                    externalActivities.remove(at: evictIdx)
                    if pinnedPrimaryId == evictedId { pinnedPrimaryId = nil }
                }
            }
            externalActivities.append(sanitized)
        }

        onExternalUpsert?(sanitized)

        rescheduleExpirySweep()
    }

    func renewExternal(id: String, ttlSeconds: TimeInterval) -> Bool {
        guard let idx = externalActivities.firstIndex(where: { $0.id == id }) else { return false }
        let now = Date()
        let clampedTtl = min(Self.maxExternalTtlSeconds, max(1.0, ttlSeconds))
        let prev = externalActivities[idx]
        externalActivities[idx] = LiveActivityItem(
            id: prev.id,
            source: prev.source,
            builtinKind: prev.builtinKind,
            priority: prev.priority,
            status: prev.status,
            progress: prev.progress,
            isIndeterminate: prev.isIndeterminate,
            title: prev.title,
            compactText: prev.compactText,
            icon: prev.icon,
            accentHex: prev.accentHex,
            actions: prev.actions,
            startedAt: prev.startedAt,
            lastProgressAt: prev.lastProgressAt,
            turnKey: prev.turnKey,
            updatedAt: now,
            expiresAt: now.addingTimeInterval(clampedTtl),
            dismissible: prev.dismissible
        )
        rescheduleExpirySweep()
        return true
    }

    func removeExternal(id: String) {
        if pinnedPrimaryId == id { pinnedPrimaryId = nil }
        guard let index = externalActivities.firstIndex(where: { $0.id == id }) else { return }
        externalActivities.remove(at: index)
        rescheduleExpirySweep()
    }

    func removeAllExternal(for source: LiveActivitySource) {
        let removedIds = Set(externalActivities.filter { $0.source == source }.map(\.id))
        guard !removedIds.isEmpty else { return }
        externalActivities.removeAll { removedIds.contains($0.id) }
        if let pinned = pinnedPrimaryId, removedIds.contains(pinned) {
            pinnedPrimaryId = nil
        }
        rescheduleExpirySweep()
    }

    func dismissActivity(_ item: LiveActivityItem) {
        guard item.dismissible else { return }
        if item.id == "local.downloads" { DownloadCenter.shared.mute() }
        if item.source != .builtin {
            removeExternal(id: item.id)
        }
    }

    // MARK: - Whitelisted Safe Action Execution (No Arbitrary Shell Execution)

    func performAction(_ action: LiveActivityAction, activityId: String) {
        switch action.type {
        case .openUrl:
            guard let raw = action.url?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let url = URL(string: raw),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "https" || scheme == "http"
            else { return }
            NSWorkspace.shared.open(url)

        case .focusApp:
            guard let ident = action.appIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !ident.isEmpty
            else { return }
            let workspace = NSWorkspace.shared
            let app = NSRunningApplication.runningApplications(withBundleIdentifier: ident).first
                ?? workspace.runningApplications.first {
                    $0.localizedName?.caseInsensitiveCompare(ident) == .orderedSame ||
                    $0.bundleIdentifier?.caseInsensitiveCompare(ident) == .orderedSame
                }
            guard let app else { NSSound.beep(); return }
            // Nonactivating panels cannot reliably transfer focus via activate() alone.
            app.unhide()
            if let url = app.bundleURL {
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                config.createsNewApplicationInstance = false
                workspace.openApplication(at: url, configuration: config) { _, error in
                    if error != nil {
                        DispatchQueue.main.async { app.activate(options: [.activateAllWindows]) }
                    }
                }
            } else {
                app.activate(options: [.activateAllWindows])
            }

        case .callback:
            if let cbId = action.callbackId, let decision = action.decision {
                for (prefix, handler) in callbackHandlers where cbId.hasPrefix(prefix) {
                    handler(cbId, decision)
                    return
                }
            }

        case .dismiss:
            removeExternal(id: activityId)
        }
    }

    // MARK: - Zero-Idle TTL Cleanup

    private func rescheduleExpirySweep() {
        expiryTask?.cancel()
        expiryTask = nil

        let now = Date()
        let expiredIds = Set(externalActivities.compactMap { item -> String? in
            guard let exp = item.expiresAt, exp <= now else { return nil }
            return item.id
        })
        if !expiredIds.isEmpty {
            externalActivities.removeAll { expiredIds.contains($0.id) }
            if let pinned = pinnedPrimaryId, expiredIds.contains(pinned) {
                pinnedPrimaryId = nil
            }
        }

        // Only arm a single one-shot sleep to the earliest upcoming expiry (0% CPU when empty)
        guard let nextExpiry = externalActivities.compactMap(\.expiresAt).min() else { return }
        let delay = max(0.25, nextExpiry.timeIntervalSince(now) + 0.05)

        expiryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.rescheduleExpirySweep()
        }
    }
}

// MARK: - Agent Completion Inbox (Bounded 30 items / 24h, Short Summary Only)

struct AgentCompletionRecord: Identifiable, Codable, Equatable {
    let id: String
    let dedupeKey: String
    let activityId: String
    let agentLabel: String
    let icon: String
    let isError: Bool
    let summary: String
    let appIdentifier: String?
    let completedAt: Date
    var isUnread: Bool
}

@MainActor
final class AgentCompletionInbox: ObservableObject {
    static let shared = AgentCompletionInbox()

    static let maxItems = 30
    static let maxAgeSeconds: TimeInterval = 24 * 3600

    private struct StorageEnvelope: Codable {
        let version: Int
        let records: [AgentCompletionRecord]
    }

    @Published private(set) var records: [AgentCompletionRecord] = []

    var unreadCount: Int {
        records.reduce(0) { $0 + ($1.isUnread ? 1 : 0) }
    }

    private var storageURL: URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return base.appendingPathComponent("boringNotch/agent_inbox.json")
    }

    private init() {
        loadFromDisk()
        pruneExpired(saveIfChanged: true)
    }

    func record(from item: LiveActivityItem) {
        // Do not collect extra history when Edge AI HUD is disabled
        guard Defaults[.aiQuotaEnabled] && Defaults[.aiEdgeHudEnabled] else { return }
        guard item.source == .aiAgent, item.status == .success || item.status == .error else { return }

        let now = Date()
        let beforePruneCount = records.count
        pruneExpired(saveIfChanged: false)
        let didPrune = records.count != beforePruneCount

        let focusTarget = item.actions.first(where: { $0.type == .focusApp })?.appIdentifier
        let rawTitle = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let label: String
        let shortSummary: String
        if let sepRange = rawTitle.range(of: " · ") {
            let prefix = String(rawTitle[..<sepRange.lowerBound])
                .replacingOccurrences(of: " 完成", with: "")
                .replacingOccurrences(of: " 失败", with: "")
                .trimmingCharacters(in: .whitespaces)
            label = prefix.isEmpty ? item.icon.capitalized : prefix
            shortSummary = String(rawTitle[sepRange.upperBound...].prefix(48))
        } else {
            label = item.icon.isEmpty ? "Agent" : item.icon.capitalized
            shortSummary = String(rawTitle.prefix(48))
        }

        let cleanSummary = shortSummary.isEmpty
            ? (item.status == .error ? "任务执行失败" : "已完成本轮任务")
            : shortSummary

        let normalizedTurnKey = item.turnKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hasTurnKey = !normalizedTurnKey.isEmpty
        let dedupeKey: String = {
            if hasTurnKey {
                return "turn:\(item.id):\(normalizedTurnKey):\(item.status.rawValue)"
            }
            return "summary:\(item.id):\(item.status.rawValue):\(Int(now.timeIntervalSince1970)):\(cleanSummary)"
        }()

        // Deduplication rules:
        // 1. With turnKey: strictly match by turnKey so distinct turns NEVER collide even with identical summaries.
        // 2. Without turnKey: fall back to identical activityId + status + summary within a short 30s window only.
        let existingIdx: Int? = {
            if hasTurnKey {
                return records.firstIndex(where: { $0.dedupeKey == dedupeKey })
            }
            return records.firstIndex(where: { existing in
                existing.activityId == item.id
                    && existing.isError == (item.status == .error)
                    && existing.summary == cleanSummary
                    && abs(now.timeIntervalSince(existing.completedAt)) < 30
            })
        }()

        if let existingIdx {
            let existing = records[existingIdx]
            let resolvedAppId = focusTarget ?? existing.appIdentifier
            let changed = existing.agentLabel != label
                || existing.icon != item.icon
                || existing.isError != (item.status == .error)
                || existing.summary != cleanSummary
                || existing.appIdentifier != resolvedAppId
            if changed {
                records[existingIdx] = AgentCompletionRecord(
                    id: existing.id,
                    dedupeKey: existing.dedupeKey,
                    activityId: item.id,
                    agentLabel: label,
                    icon: item.icon,
                    isError: item.status == .error,
                    summary: cleanSummary,
                    appIdentifier: resolvedAppId,
                    completedAt: existing.completedAt,
                    isUnread: existing.isUnread
                )
                saveToDisk()
            } else if didPrune {
                saveToDisk()
            }
            return
        }

        let newRec = AgentCompletionRecord(
            id: UUID().uuidString,
            dedupeKey: dedupeKey,
            activityId: item.id,
            agentLabel: label,
            icon: item.icon,
            isError: item.status == .error,
            summary: cleanSummary,
            appIdentifier: focusTarget,
            completedAt: now,
            isUnread: true
        )
        records.insert(newRec, at: 0)
        if records.count > Self.maxItems {
            records = Array(records.prefix(Self.maxItems))
        }
        saveToDisk()
    }

    func markRead(_ id: String) {
        guard let idx = records.firstIndex(where: { $0.id == id }), records[idx].isUnread else { return }
        records[idx].isUnread = false
        saveToDisk()
    }

    func markAllRead() {
        var changed = false
        for idx in records.indices where records[idx].isUnread {
            records[idx].isUnread = false
            changed = true
        }
        if changed { saveToDisk() }
    }

    func remove(_ id: String) {
        let before = records.count
        records.removeAll { $0.id == id }
        if records.count != before { saveToDisk() }
    }

    func clearAll() {
        guard !records.isEmpty else { return }
        records.removeAll()
        saveToDisk()
    }

    func pruneExpired(saveIfChanged: Bool = true) {
        let cutoff = Date().addingTimeInterval(-Self.maxAgeSeconds)
        let before = records.count
        records.removeAll { $0.completedAt < cutoff }
        if records.count > Self.maxItems {
            records = Array(records.prefix(Self.maxItems))
        }
        if saveIfChanged && records.count != before {
            saveToDisk()
        }
    }

    func focusApp(for record: AgentCompletionRecord) {
        markRead(record.id)
        guard let ident = record.appIdentifier, !ident.isEmpty else { return }
        let action = LiveActivityAction(label: "切回", type: .focusApp, appIdentifier: ident)
        LiveActivityHub.shared.performAction(action, activityId: record.activityId)
    }

    private func loadFromDisk() {
        guard let url = storageURL,
              let data = try? Data(contentsOf: url),
              let envelope = try? JSONDecoder().decode(StorageEnvelope.self, from: data),
              envelope.version == 1
        else { return }
        records = Array(envelope.records.prefix(Self.maxItems))
    }

    private func saveToDisk() {
        guard let url = storageURL else { return }
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let envelope = StorageEnvelope(version: 1, records: records)
        guard let data = try? JSONEncoder().encode(envelope) else { return }
        do {
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            // Keep in-memory list for the current session on write failure
        }
    }
}

// MARK: - Color Hex Helper (Scoped to LiveActivity)

func liveActivityColor(hex: String, fallback: Color = Color(red: 0.22, green: 0.74, blue: 0.97)) -> Color {
    var cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
    if cleaned.hasPrefix("#") { cleaned.removeFirst() }
    guard cleaned.count == 6, let rgb = UInt64(cleaned, radix: 16) else { return fallback }
    let r = Double((rgb >> 16) & 0xFF) / 255.0
    let g = Double((rgb >> 8) & 0xFF) / 255.0
    let b = Double(rgb & 0xFF) / 255.0
    return Color(red: r, green: g, blue: b)
}
