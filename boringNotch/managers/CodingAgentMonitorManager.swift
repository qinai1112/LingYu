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

    private var pollTask: Task<Void, Never>?
    private var isScreenAsleep: Bool = false
    private var sessionStartById: [String: Date] = [:]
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
        sessionStartById.removeAll()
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
        guard let raw = await XPCHelperClient.shared.probeCodingAgentSessions(),
              let data = raw.data(using: .utf8),
              let sessions = try? JSONDecoder().decode([ProbedAgentSession].self, from: data)
        else { return }

        let now = Date()
        var currentIds = Set<String>()
        var summaries: [String] = []

        for s in sessions {
            currentIds.insert(s.id)
            if sessionStartById[s.id] == nil {
                sessionStartById[s.id] = now
            }
            let elapsed = max(0, Int(now.timeIntervalSince(sessionStartById[s.id] ?? now)))
            let mm = elapsed / 60
            let ss = elapsed % 60
            let elapsedStr = String(format: "%02d:%02d", mm, ss)

            let isSuccess = s.status == "success"
            let title: String
            if isSuccess && !s.summary.isEmpty {
                title = "\(s.label) 完成 · \(s.summary)"
            } else {
                title = "\(s.label) · \(s.action)"
            }
            summaries.append(title)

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
                updatedAt: now,
                expiresAt: now.addingTimeInterval(isSuccess ? 8 : 30),
                dismissible: true
            ))

            if isSuccess {
                sessionStartById.removeValue(forKey: s.id)
            }
        }

        // Clean up any previously tracked local-probe sessions that are no longer active
        let stale = managedAgentIds.subtracting(currentIds)
        for id in stale {
            LiveActivityHub.shared.removeExternal(id: id)
            sessionStartById.removeValue(forKey: id)
        }
        managedAgentIds = currentIds
        activeAgentSummaries = summaries
    }
}

private struct ProbedAgentSession: Decodable {
    let id: String
    let agent: String
    let label: String
    let status: String
    let action: String
    let summary: String
    let updatedAt: Double
    let appIdentifier: String
}
