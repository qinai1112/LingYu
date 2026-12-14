//
//  CodingAgentMonitorManager.swift
//  boringNotch
//
//  Phase 3 AI Coding Agent live capsule controller:
//  - Lightweight tail-based session monitoring for Antigravity & Codex CLI (via unsandboxed XPC Helper)
//  - One-click Claude Code Hooks install/uninstall (~/.claude/settings.json + ~/.lingyu/claude-hook.sh)
//  - Automatically pauses on screen sleep and stops completely when disabled (0% CPU)
//

import AppKit
import Combine
import Defaults
import Foundation

@MainActor
final class CodingAgentMonitorManager: ObservableObject {
    static let shared = CodingAgentMonitorManager()

    @Published private(set) var claudeHooksInstalled: Bool = false
    @Published private(set) var lastHookMessage: String = ""
    @Published private(set) var activeAgentSummaries: [String] = []

    private struct TrackedAgentTurn {
        var sessionKey: String
        var startedAt: Date
        var lastSeenAt: Date
    }

    private var pollTask: Task<Void, Never>?
    private var isScreenAsleep: Bool = false
    private var activeTurnsById: [String: TrackedAgentTurn] = [:]
    private var managedAgentIds: Set<String> = []
    private var cancellables: Set<AnyCancellable> = []
    private var sleepObservers: [NSObjectProtocol] = []

    private init() {
        Defaults.publisher(.codingAgentMonitorEnabled)
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] change in
                guard let self else { return }
                if change.newValue {
                    self.startIfEnabled()
                } else {
                    self.stop()
                }
            }
            .store(in: &cancellables)

        let ws = NSWorkspace.shared.notificationCenter
        sleepObservers.append(ws.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isScreenAsleep = true
                self?.pollTask?.cancel()
                self?.pollTask = nil
            }
        })
        sleepObservers.append(ws.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isScreenAsleep = false
                if Defaults[.codingAgentMonitorEnabled] {
                    self?.startIfEnabled()
                }
            }
        })
    }

    func startIfEnabled() {
        Task { await refreshClaudeHooksStatus() }
        guard Defaults[.codingAgentMonitorEnabled] else {
            stop()
            return
        }
        guard !isScreenAsleep, pollTask == nil else { return }
        pollTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled && Defaults[.codingAgentMonitorEnabled] && !self.isScreenAsleep {
                await self.pollOnce()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    func stop() {
        pollTask?.cancel()
        pollTask = nil
        activeAgentSummaries = []
        activeTurnsById.removeAll()
        for id in managedAgentIds {
            LiveActivityHub.shared.removeExternal(id: id)
        }
        managedAgentIds.removeAll()
    }

    func refreshClaudeHooksStatus() async {
        claudeHooksInstalled = await XPCHelperClient.shared.getClaudeCodeHooksStatus()
    }

    func installClaudeHooks() async {
        let includeApproval = Defaults[.claudeInlineApprovalEnabled]
        if let err = await XPCHelperClient.shared.installClaudeCodeHooks(includePermissionHook: includeApproval) {
            lastHookMessage = err
        } else {
            lastHookMessage = includeApproval
                ? "已安装 Claude Code Hooks（含胶囊内允许/拒绝审批）"
                : "已安装 Claude Code Hooks（实时状态提示）"
        }
        await refreshClaudeHooksStatus()
    }

    func uninstallClaudeHooks() async {
        let ok = await XPCHelperClient.shared.uninstallClaudeCodeHooks()
        lastHookMessage = ok ? "已卸载灵屿 Claude Code Hooks" : "卸载失败"
        await refreshClaudeHooksStatus()
    }

    private func pollOnce() async {
        guard let raw = await XPCHelperClient.shared.probeCodingAgentSessions(), !Task.isCancelled,
              let data = raw.data(using: .utf8),
              let sessions = try? JSONDecoder().decode([ProbedAgentSession].self, from: data)
        else { return }

        let now = Date()
        var currentIds = Set<String>()
        var summaries: [String] = []

        // A large tool result can push USER_INPUT out of the log tail.
        activeTurnsById = activeTurnsById.filter { now.timeIntervalSince($0.value.lastSeenAt) < 86_400 }
        for s in sessions {
            currentIds.insert(s.id)
            let isSuccess = s.status == "success"
            let sessionKey = s.sessionKey ?? s.id
            let key = s.id + ":" + sessionKey

            // Anchor overall task start time from transcript turn start (never reset on sub-commands!)
            let anchoredStart: Date = {
                if let ts = s.taskStartedAt, ts > 1_000_000_000 {
                    let parsed = Date(timeIntervalSince1970: ts)
                    // Sanity bound: ignore stale timestamps > 24h in the past or in the future
                    if parsed <= now && now.timeIntervalSince(parsed) < 86_400 {
                        return parsed
                    }
                }
                if let prev = activeTurnsById[key] {
                    return prev.startedAt
                }
                return now
            }()

            if !isSuccess || s.agent == "antigravity" {
                activeTurnsById[key] = TrackedAgentTurn(
                    sessionKey: sessionKey,
                    startedAt: anchoredStart,
                    lastSeenAt: now
                )
            }

            let title: String
            if isSuccess && !s.summary.isEmpty {
                title = "\(s.label) 完成 · \(s.summary)"
            } else {
                title = "\(s.label) · \(s.action)"
            }
            summaries.append(title)

            // The visible elapsed timer ticks independently. Renew before expiry or on a change.
            if !isSuccess, let current = LiveActivityHub.shared.externalActivities.first(where: { $0.id == s.id }),
               current.source == .aiAgent, current.status == .running, current.title == title,
               current.startedAt == anchoredStart, (current.expiresAt?.timeIntervalSince(now) ?? 0) > 12 {
                continue
            }
            let elapsedStr = formatLiveElapsed(since: anchoredStart, at: now)

            let accentHex: String = {
                if isSuccess { return "#22C55E" }
                return s.agent == "antigravity" ? "#38BDF8" : "#A855F7"
            }()

            let actions: [LiveActivityAction] = s.appIdentifier.isEmpty ? [] : [
                LiveActivityAction(label: "切回", type: .focusApp, appIdentifier: s.appIdentifier, accentHex: accentHex)
            ]

            LiveActivityHub.shared.upsertExternal(LiveActivityItem(
                id: s.id,
                source: .aiAgent,
                priority: isSuccess ? 64 : LiveActivityPriority.codingAgent,
                status: isSuccess ? .success : .running,
                progress: isSuccess ? 1.0 : nil,
                isIndeterminate: !isSuccess,
                title: title,
                compactText: isSuccess ? "✓" : elapsedStr,
                icon: s.agent,
                accentHex: accentHex,
                actions: actions,
                startedAt: isSuccess ? nil : anchoredStart,
                updatedAt: now,
                expiresAt: now.addingTimeInterval(isSuccess ? 8 : 34),
                dismissible: true
            ))

            if isSuccess && s.agent != "antigravity" {
                activeTurnsById.removeValue(forKey: key)
            }
        }

        // Clean up any previously tracked local-probe sessions that are no longer active
        let stale = managedAgentIds.subtracting(currentIds)
        for id in stale {
            LiveActivityHub.shared.removeExternal(id: id)
        }
        managedAgentIds = currentIds
        if activeAgentSummaries != summaries { activeAgentSummaries = summaries }
    }
}

private struct ProbedAgentSession: Decodable {
    let id: String
    let agent: String
    let label: String
    let status: String
    let action: String
    let summary: String
    let sessionKey: String?
    let taskStartedAt: Double?
    let updatedAt: Double
    let appIdentifier: String
}
