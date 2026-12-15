//
//  LiveActivityHub.swift
//  boringNotch
//
//  Unified closed-notch Live Activity priority arbiter, dual-slot allocator
//  (Main Pill + Right Side Bubble), manual swap/cycle controller, and zero-idle TTL manager.
//

import AppKit
import Combine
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

    private var expiryTask: Task<Void, Never>?

    private init() {}

    // MARK: - Slot Resolution (Pure, Zero-Side-Effect for SwiftUI Body)

    func resolveSlots(
        builtinItems: [LiveActivityItem],
        preserveMusicTimerCoexistence: Bool = true
    ) -> LiveActivitySlotState {
        let now = Date()
        let activeExternal = externalActivities.filter { item in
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
                if item.status == .waiting { return claudeStarts[item.id] }
                let start = item.startedAt ?? claudeStarts[item.id] ?? now
                if claudeStarts.count >= 128, claudeStarts[item.id] == nil,
                   let oldest = claudeStarts.min(by: { $0.value < $1.value })?.key {
                    claudeStarts.removeValue(forKey: oldest)
                }
                claudeStarts[item.id] = start
                return start
            }
            if item.status != .running { return nil }
            if let explicit = item.startedAt { return explicit }
            if let prev = existing, prev.status == .running, let prevStart = prev.startedAt {
                return prevStart
            }
            if item.source == .aiAgent {
                return now
            }
            return nil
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
            if let app = NSRunningApplication.runningApplications(withBundleIdentifier: ident).first {
                app.activate(options: [.activateAllWindows])
                return
            }
            let lower = ident.lowercased()
            if let app = NSWorkspace.shared.runningApplications.first(where: {
                ($0.localizedName?.lowercased() == lower) || ($0.bundleIdentifier?.lowercased() == lower)
            }) {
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
