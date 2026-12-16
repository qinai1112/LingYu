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
        var lastProgressAt: Date
        var lastProbeUpdatedAt: Double
        var lastAction: String
        var lastStatus: String
    }

    private var pollTask: Task<Void, Never>?
    private var isScreenAsleep: Bool = false
    private var activeTurnsById: [String: TrackedAgentTurn] = [:]
    private var managedAgentIds: Set<String> = []
    private var consecutiveProbeFailures: Int = 0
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

    private var probeDelay = 3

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
                try? await Task.sleep(for: .seconds(self.probeDelay))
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
        let totalStart = ProcessInfo.processInfo.systemUptime
        RuntimeDiagnostics.shared.recordTimerCallback()
        let raw = await XPCHelperClient.shared.probeCodingAgentSessions()
        let localStart = ProcessInfo.processInfo.systemUptime
        guard !Task.isCancelled else { return }

        // Separate XPC failure from a valid empty session list so transient XPC hiccups never wipe active tasks
        guard let raw, let data = raw.data(using: .utf8),
              let sessions = try? JSONDecoder().decode([ProbedAgentSession].self, from: data) else {
            probeDelay = 6
            consecutiveProbeFailures += 1
            let end = ProcessInfo.processInfo.systemUptime
            RuntimeDiagnostics.shared.recordModuleExecution(
                id: "agent.probe",
                displayName: "Agent 状态探测",
                localMs: (end - localStart) * 1000.0,
                totalMs: (end - totalStart) * 1000.0,
                includesExternalWait: true
            )
            return
        }
        consecutiveProbeFailures = 0
        // Keep idle interval below the index timeout and the shortest completion window.
        probeDelay = sessions.isEmpty ? 8 : sessions.contains { $0.status == "running" || $0.status == "waiting" } ? 3 : 6

        let now = Date()
        var currentIds = Set<String>()
        var summaries: [String] = []

        // A large tool result can push USER_INPUT out of the log tail.
        activeTurnsById = activeTurnsById.filter { now.timeIntervalSince($0.value.lastSeenAt) < 86_400 }
        for s in sessions {
            currentIds.insert(s.id)
            let mappedStatus: LiveActivityStatus = {
                switch s.status {
                case "waiting": return .waiting
                case "success": return .success
                case "error": return .error
                case "quiet": return .quiet
                case "unknown": return .unknown
                default: return .running
                }
            }()
            let isTerminal = (mappedStatus == .success || mappedStatus == .error)
            let sessionKey = s.sessionKey ?? s.id
            let key = s.id + ":" + sessionKey

            // Anchor overall task start time from transcript turn start (never reset on sub-commands or quiet pauses!)
            let prevTurn = activeTurnsById[key]
            let anchoredStart: Date = {
                if let ts = s.taskStartedAt, ts > 1_000_000_000 {
                    let parsed = Date(timeIntervalSince1970: ts)
                    if parsed <= now && now.timeIntervalSince(parsed) < 86_400 {
                        return parsed
                    }
                }
                if let prev = prevTurn {
                    return prev.startedAt
                }
                return now
            }()

            // Track genuine progress time without letting identical probe reads reset it
            let probeProgressDate = s.updatedAt > 1_000_000_000 ? Date(timeIntervalSince1970: s.updatedAt) : now
            let resolvedProgressAt: Date = {
                if let prev = prevTurn {
                    if abs(s.updatedAt - prev.lastProbeUpdatedAt) > 0.5 || s.action != prev.lastAction || s.status != prev.lastStatus {
                        return max(prev.lastProgressAt, min(now, probeProgressDate))
                    }
                    return prev.lastProgressAt
                }
                return min(now, probeProgressDate)
            }()

            if !isTerminal || s.agent == "antigravity" {
                activeTurnsById[key] = TrackedAgentTurn(
                    sessionKey: sessionKey,
                    startedAt: anchoredStart,
                    lastSeenAt: now,
                    lastProgressAt: resolvedProgressAt,
                    lastProbeUpdatedAt: s.updatedAt,
                    lastAction: s.action,
                    lastStatus: s.status
                )
            }

            let title: String
            switch mappedStatus {
            case .success:
                title = s.summary.isEmpty ? "\(s.label) 完成" : "\(s.label) 完成 · \(s.summary)"
            case .error:
                title = s.summary.isEmpty ? "\(s.label) 失败" : "\(s.label) 失败 · \(s.summary)"
            case .quiet:
                title = "\(s.label) · 暂无新输出"
            case .unknown:
                title = "\(s.label) · 状态未知"
            default:
                title = "\(s.label) · \(s.action)"
            }
            summaries.append(title)

            // The visible elapsed timer ticks independently. Renew before expiry or on a real status/title change.
            if !isTerminal, let current = LiveActivityHub.shared.externalActivities.first(where: { $0.id == s.id }),
               current.source == .aiAgent, current.status == mappedStatus, current.title == title,
               current.startedAt == anchoredStart, (current.expiresAt?.timeIntervalSince(now) ?? 0) > 15 {
                continue
            }
            let elapsedStr = formatLiveElapsed(since: anchoredStart, at: now)

            let accentHex: String = {
                switch mappedStatus {
                case .success: return "#22C55E"
                case .error: return "#EF4444"
                case .waiting: return "#F59E0B"
                case .quiet: return "#94A3B8"
                case .unknown: return "#A78BFA"
                case .running: return s.agent == "antigravity" ? "#38BDF8" : "#A855F7"
                }
            }()

            let target: String
            if s.agent == "codex", !NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex").isEmpty {
                target = "com.openai.codex"
            } else if s.agent == "antigravity" {
                target = ["com.google.antigravity", "com.google.antigravity-ide"].first {
                    !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty
                } ?? s.appIdentifier
            } else {
                target = s.appIdentifier
            }
            let actions: [LiveActivityAction] = target.isEmpty ? [] : [
                LiveActivityAction(label: "切回", type: .focusApp, appIdentifier: target, accentHex: accentHex)
            ]

            let anchor = (s.taskStartedAt ?? 0) > 1_000_000_000 ? anchoredStart : (isTerminal ? probeProgressDate : anchoredStart)
            let turnKey = "\(sessionKey):\(Int64(anchor.timeIntervalSince1970 * 1000))"
            let compact: String = {
                switch mappedStatus {
                case .success: return "✓"
                case .error: return "!"
                case .quiet: return "静默"
                case .unknown: return "?"
                case .waiting: return "待确认"
                case .running: return elapsedStr
                }
            }()

            LiveActivityHub.shared.upsertExternal(LiveActivityItem(
                id: s.id,
                source: .aiAgent,
                priority: mappedStatus == .waiting ? LiveActivityPriority.urgentApproval : (isTerminal ? 64 : LiveActivityPriority.codingAgent),
                status: mappedStatus,
                progress: mappedStatus == .success ? 1.0 : nil,
                isIndeterminate: mappedStatus == .running,
                title: title,
                compactText: compact,
                icon: s.agent,
                accentHex: accentHex,
                actions: actions,
                startedAt: isTerminal ? nil : anchoredStart,
                lastProgressAt: resolvedProgressAt,
                turnKey: turnKey,
                updatedAt: now,
                expiresAt: now.addingTimeInterval(isTerminal ? 10 : 40),
                dismissible: true
            ))

            if isTerminal && s.agent != "antigravity" {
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

        let end = ProcessInfo.processInfo.systemUptime
        RuntimeDiagnostics.shared.recordModuleExecution(
            id: "agent.probe",
            displayName: "Agent 状态探测",
            localMs: (end - localStart) * 1000.0,
            totalMs: (end - totalStart) * 1000.0,
            includesExternalWait: true
        )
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
