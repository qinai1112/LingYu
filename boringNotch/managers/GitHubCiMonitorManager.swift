//
//  GitHubCiMonitorManager.swift
//  boringNotch
//
//  Zero-webhook GitHub Actions CI progress monitor:
//  - Reuses local `gh auth token` (via unsandboxed XPC Helper) OR optional Keychain-stored read-only PAT
//  - Groups concurrent Workflow Runs by (repo, head_sha) so macOS + Windows builds merge cleanly into 1 capsule
//  - Uses HTTP ETag / If-None-Match (304 = 0 GitHub API rate-limit cost)
//  - Idle 60s / Active build 8s / Instant wake via POST /v1/ci/wake / Pauses automatically on screen sleep
//

import AppKit
import Combine
import Defaults
import Foundation
import Security

@MainActor
final class GitHubCiMonitorManager: ObservableObject {
    static let shared = GitHubCiMonitorManager()

    private static let keychainService = "com.lingyu.github.ci"
    private static let keychainAccount = "pat"
    private static let idlePollIntervalSeconds: TimeInterval = 60
    private static let activePollIntervalSeconds: TimeInterval = 8

    @Published private(set) var isPolling: Bool = false
    @Published private(set) var hasActiveBuilds: Bool = false
    @Published private(set) var authSourceLabel: String = "未检测"
    @Published private(set) var hasCustomPat: Bool = false
    @Published private(set) var lastCheckedAt: Date? = nil
    @Published private(set) var lastStatusMessage: String = "未启用"
    @Published private(set) var activeBuildSummaries: [String] = []

    private var pollTask: Task<Void, Never>?
    private var isScreenAsleep: Bool = false
    private var etagByRepo: [String: String] = [:]
    private var cachedRunsByRepo: [String: [GHWorkflowRun]] = [:]
    private var trackedActiveCommitKeys: Set<String> = []
    private var cachedGhToken: String? = nil
    private var cachedGhTokenAt: Date = .distantPast
    private var defaultsCancellables: Set<AnyCancellable> = []
    private var sleepObservers: [NSObjectProtocol] = []

    private init() {
        hasCustomPat = (loadKeychainPat() != nil)

        LiveActivityHub.shared.registerCallbackHandler(prefix: "gh_download:") { [weak self] callbackId, _ in
            guard let self else { return }
            Task { @MainActor in
                await self.handleDownloadArtifactCallback(callbackId)
            }
        }

        Defaults.publisher(.githubCiMonitorEnabled)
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
            .store(in: &defaultsCancellables)

        Defaults.publisher(.githubCiRepos)
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                if Defaults[.githubCiMonitorEnabled] {
                    self.wakeNow(reason: "repos_changed")
                }
            }
            .store(in: &defaultsCancellables)

        let ws = NSWorkspace.shared.notificationCenter
        sleepObservers.append(ws.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isScreenAsleep = true
                self?.pollTask?.cancel()
                self?.pollTask = nil
                self?.isPolling = false
            }
        })
        sleepObservers.append(ws.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isScreenAsleep = false
                if Defaults[.githubCiMonitorEnabled] {
                    self?.wakeNow(reason: "screen_wake")
                }
            }
        })
    }

    // MARK: - Lifecycle

    func startIfEnabled() {
        guard Defaults[.githubCiMonitorEnabled] else {
            stop()
            return
        }
        guard !parsedRepos.isEmpty else {
            stop(clearMessage: "请先添加至少一个 GitHub 仓库（如 owner/repo）")
            return
        }
        guard !isScreenAsleep else { return }
        if pollTask == nil {
            schedulePollLoop(immediate: true)
        }
    }

    func stop(clearMessage: String = "未启用") {
        pollTask?.cancel()
        pollTask = nil
        isPolling = false
        hasActiveBuilds = false
        activeBuildSummaries = []
        trackedActiveCommitKeys.removeAll()
        lastStatusMessage = clearMessage
        LiveActivityHub.shared.removeAllExternal(for: .githubCi)
    }

    func wakeNow(reason: String = "manual") {
        guard Defaults[.githubCiMonitorEnabled] else { return }
        guard !parsedRepos.isEmpty else {
            lastStatusMessage = "请先添加要监控的仓库"
            return
        }
        guard !isScreenAsleep else { return }
        pollTask?.cancel()
        pollTask = nil
        schedulePollLoop(immediate: true)
    }

    // MARK: - Repo List & Keychain PAT Management

    var parsedRepos: [String] {
        let raw = Defaults[.githubCiRepos]
        let separators = CharacterSet(charactersIn: "\n,; ")
        var seen = Set<String>()
        var result: [String] = []
        for token in raw.components(separatedBy: separators) {
            let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isValidOwnerRepo(trimmed) else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                result.append(trimmed)
            }
        }
        return result
    }

    func addRepo(_ candidate: String) -> Bool {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidOwnerRepo(trimmed) else { return false }
        var current = parsedRepos
        if !current.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            current.append(trimmed)
            Defaults[.githubCiRepos] = current.joined(separator: "\n")
        }
        return true
    }

    func removeRepo(_ repo: String) {
        let updated = parsedRepos.filter { $0.caseInsensitiveCompare(repo) != .orderedSame }
        Defaults[.githubCiRepos] = updated.joined(separator: "\n")
        etagByRepo.removeValue(forKey: repo)
        cachedRunsByRepo.removeValue(forKey: repo)
    }

    func saveCustomPat(_ pat: String) {
        let trimmed = pat.trimmingCharacters(in: .whitespacesAndNewlines)
        deleteKeychainPat()
        if !trimmed.isEmpty {
            let data = Data(trimmed.utf8)
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: Self.keychainService,
                kSecAttrAccount as String: Self.keychainAccount,
                kSecValueData as String: data
            ]
            SecItemAdd(query as CFDictionary, nil)
            hasCustomPat = true
            authSourceLabel = "使用自定义只读 PAT（Keychain）"
        } else {
            hasCustomPat = false
            authSourceLabel = "未检测"
        }
        etagByRepo.removeAll()
        if Defaults[.githubCiMonitorEnabled] {
            wakeNow(reason: "pat_updated")
        }
    }

    func clearCustomPat() {
        deleteKeychainPat()
        hasCustomPat = false
        authSourceLabel = "未检测"
        etagByRepo.removeAll()
    }

    func testConnection() async -> String {
        guard let token = await resolveToken(forceRefreshGh: true) else {
            lastStatusMessage = "未检测到 gh 登录态或只读 PAT"
            return lastStatusMessage
        }
        var req = URLRequest(url: URL(string: "https://api.github.com/user")!)
        applyGitHubHeaders(&req, token: token, etag: nil)
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse else { return "网络响应异常" }
            if http.statusCode == 200,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let login = obj["login"] as? String {
                lastStatusMessage = "已连接 GitHub：@\(login)"
                return lastStatusMessage
            } else if http.statusCode == 401 {
                cachedGhToken = nil
                lastStatusMessage = "Token 无效或已过期 (HTTP 401)"
                return lastStatusMessage
            } else {
                lastStatusMessage = "GitHub 返回 HTTP \(http.statusCode)"
                return lastStatusMessage
            }
        } catch {
            lastStatusMessage = "连接失败：\(error.localizedDescription)"
            return lastStatusMessage
        }
    }

    // MARK: - Polling Loop

    private func schedulePollLoop(immediate: Bool) {
        pollTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.isPolling = true
            defer { self.isPolling = false }

            if !immediate {
                let waitSec = self.hasActiveBuilds ? Self.activePollIntervalSeconds : Self.idlePollIntervalSeconds
                try? await Task.sleep(for: .seconds(waitSec))
            }

            while !Task.isCancelled && Defaults[.githubCiMonitorEnabled] && !self.isScreenAsleep {
                await self.pollOnce()
                let waitSec = self.hasActiveBuilds ? Self.activePollIntervalSeconds : Self.idlePollIntervalSeconds
                try? await Task.sleep(for: .seconds(waitSec))
            }
        }
    }

    private func pollOnce() async {
        let repos = parsedRepos
        guard !repos.isEmpty else {
            hasActiveBuilds = false
            activeBuildSummaries = []
            return
        }

        guard let token = await resolveToken(forceRefreshGh: false) else {
            lastStatusMessage = "未检测到 gh 登录态或 PAT，请在终端运行 gh auth login 或填入只读 PAT"
            hasActiveBuilds = false
            return
        }

        var anyActive = false
        var summaries: [String] = []
        let now = Date()

        for repo in repos {
            guard !Task.isCancelled else { return }
            let runs = await fetchLatestRuns(for: repo, token: token)
            guard !runs.isEmpty else { continue }

            // Group runs by commit SHA (so simultaneous macOS + Windows workflows merge into 1 live activity)
            var groupsBySha: [String: [GHWorkflowRun]] = [:]
            for run in runs {
                groupsBySha[run.headSha, default: []].append(run)
            }

            // Pick the newest commit SHA that is either active OR was previously tracked as active
            let sortedCommitGroups = groupsBySha
                .map { (sha: $0.key, runs: $0.value, newestId: $0.value.map(\.id).max() ?? 0) }
                .sorted { $0.newestId > $1.newestId }

            for group in sortedCommitGroups.prefix(2) {
                let commitKey = "\(repo)#\(group.sha)"
                let hasInFlight = group.runs.contains { $0.isInFlight }
                let wasTracked = trackedActiveCommitKeys.contains(commitKey)
                let shortRepo = repo.split(separator: "/").last.map(String.init) ?? repo
                let shortSha = String(group.sha.prefix(7))
                let activityId = "github.ci.\(repo.lowercased()).\(shortSha)"

                if hasInFlight {
                    anyActive = true
                    trackedActiveCommitKeys.insert(commitKey)

                    var totalCompletedSteps = 0
                    var totalSteps = 0
                    var workflowParts: [String] = []
                    var currentActiveStepName: String? = nil

                    for run in group.runs.sorted(by: { $0.name < $1.name }) {
                        let jobs = await fetchJobs(for: repo, runId: run.id, token: token)
                        let (done, total, activeStep) = summarizeSteps(from: jobs, runStatus: run.status, conclusion: run.conclusion)
                        totalCompletedSteps += done
                        totalSteps += total
                        if currentActiveStepName == nil, let activeStep {
                            currentActiveStepName = activeStep
                        }
                        let shortWf = shortenWorkflowName(run.name)
                        if run.isInFlight {
                            workflowParts.append("\(shortWf) \(done)/\(max(1, total))")
                        } else if run.conclusion == "success" {
                            workflowParts.append("\(shortWf) ✓")
                        } else {
                            workflowParts.append("\(shortWf) ✕")
                        }
                    }

                    let progress = totalSteps > 0 ? Double(totalCompletedSteps) / Double(totalSteps) : 0.08
                    let joined = workflowParts.prefix(2).joined(separator: " | ")
                    let title = joined.isEmpty
                        ? "\(shortRepo) CI · \(currentActiveStepName ?? "编译中")"
                        : "\(shortRepo) CI · \(joined)"
                    let compact = totalSteps > 0 ? "\(totalCompletedSteps)/\(totalSteps)" : "运行中"
                    summaries.append(title)

                    let primaryUrl = group.runs.first?.htmlUrl ?? "https://github.com/\(repo)/actions"
                    LiveActivityHub.shared.upsertExternal(LiveActivityItem(
                        id: activityId,
                        source: .githubCi,
                        priority: LiveActivityPriority.githubCi,
                        status: .running,
                        progress: progress,
                        isIndeterminate: totalSteps == 0,
                        title: title,
                        compactText: compact,
                        icon: "github",
                        accentHex: "#38BDF8",
                        actions: [
                            LiveActivityAction(label: "日志", type: .openUrl, url: primaryUrl, accentHex: "#38BDF8")
                        ],
                        updatedAt: now,
                        expiresAt: now.addingTimeInterval(180),
                        dismissible: true
                    ))
                } else if wasTracked {
                    // Transitioned from active -> completed!
                    trackedActiveCommitKeys.remove(commitKey)
                    let failedRuns = group.runs.filter { ($0.conclusion ?? "") != "success" && ($0.conclusion ?? "") != "skipped" }

                    if failedRuns.isEmpty {
                        let primaryRun = group.runs.first
                        let primaryUrl = primaryRun?.htmlUrl ?? "https://github.com/\(repo)/actions"
                        var actions = [
                            LiveActivityAction(label: "查看", type: .openUrl, url: primaryUrl, accentHex: "#22C55E")
                        ]
                        if let runId = primaryRun?.id {
                            actions.append(LiveActivityAction(
                                label: "拉包",
                                type: .callback,
                                callbackId: "gh_download:\(repo):\(runId)",
                                decision: "download",
                                accentHex: "#38BDF8"
                            ))
                        }

                        LiveActivityHub.shared.upsertExternal(LiveActivityItem(
                            id: activityId,
                            source: .githubCi,
                            priority: 76,
                            status: .success,
                            progress: 1.0,
                            title: "\(shortRepo) 编译通过",
                            compactText: "✓",
                            icon: "check",
                            accentHex: "#22C55E",
                            actions: actions,
                            updatedAt: now,
                            expiresAt: now.addingTimeInterval(18),
                            dismissible: true
                        ))
                    } else if let failedRun = failedRuns.first {
                        let jobs = await fetchJobs(for: repo, runId: failedRun.id, token: token)
                        let failedStep = findFirstFailedStep(in: jobs) ?? shortenWorkflowName(failedRun.name)
                        let failUrl = jobs.first(where: { $0.conclusion == "failure" })?.htmlUrl ?? failedRun.htmlUrl

                        LiveActivityHub.shared.upsertExternal(LiveActivityItem(
                            id: activityId,
                            source: .githubCi,
                            priority: 88,
                            status: .error,
                            progress: 1.0,
                            title: "\(shortRepo) 失败 · \(failedStep)",
                            compactText: "失败",
                            icon: "error",
                            accentHex: "#EF4444",
                            actions: [
                                LiveActivityAction(label: "报错日志", type: .openUrl, url: failUrl, accentHex: "#EF4444")
                            ],
                            updatedAt: now,
                            expiresAt: now.addingTimeInterval(35),
                            dismissible: true
                        ))
                    }
                }
            }
        }

        hasActiveBuilds = anyActive
        activeBuildSummaries = summaries
        lastCheckedAt = now
        if anyActive {
            lastStatusMessage = "检测到 \(summaries.count) 组活跃编译（8s 轮询）"
        } else {
            lastStatusMessage = "已监控 \(repos.count) 个仓库 · 当前空闲（ETag 60s）"
        }
    }

    // MARK: - GitHub REST API Calls

    private func fetchLatestRuns(for repo: String, token: String) async -> [GHWorkflowRun] {
        guard let url = URL(string: "https://api.github.com/repos/\(repo)/actions/runs?per_page=10") else { return [] }
        var req = URLRequest(url: url)
        applyGitHubHeaders(&req, token: token, etag: etagByRepo[repo])

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse else { return cachedRunsByRepo[repo] ?? [] }
            if http.statusCode == 304 {
                return cachedRunsByRepo[repo] ?? []
            }
            if http.statusCode == 401 {
                cachedGhToken = nil
                lastStatusMessage = "GitHub Token 失效 (HTTP 401)"
                return []
            }
            guard http.statusCode == 200 else {
                lastStatusMessage = "\(repo) 查询失败 (HTTP \(http.statusCode))"
                return cachedRunsByRepo[repo] ?? []
            }
            if let etag = http.value(forHTTPHeaderField: "ETag") {
                etagByRepo[repo] = etag
            }
            let decoded = try JSONDecoder().decode(GHWorkflowRunsResponse.self, from: data)
            cachedRunsByRepo[repo] = decoded.workflowRuns
            return decoded.workflowRuns
        } catch {
            return cachedRunsByRepo[repo] ?? []
        }
    }

    private func fetchJobs(for repo: String, runId: Int64, token: String) async -> [GHJob] {
        guard let url = URL(string: "https://api.github.com/repos/\(repo)/actions/runs/\(runId)/jobs?per_page=30") else { return [] }
        var req = URLRequest(url: url)
        applyGitHubHeaders(&req, token: token, etag: nil)
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return [] }
            let decoded = try JSONDecoder().decode(GHJobsResponse.self, from: data)
            return decoded.jobs
        } catch {
            return []
        }
    }

    private func handleDownloadArtifactCallback(_ callbackId: String) async {
        // Format: gh_download:<owner/repo>:<runId>
        let parts = callbackId.split(separator: ":")
        guard parts.count == 3, let runId = Int64(parts[2]) else { return }
        let repo = String(parts[1])
        guard let token = await resolveToken(forceRefreshGh: false),
              let url = URL(string: "https://api.github.com/repos/\(repo)/actions/runs/\(runId)/artifacts")
        else { return }

        var req = URLRequest(url: url)
        applyGitHubHeaders(&req, token: token, etag: nil)
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return }
            let decoded = try JSONDecoder().decode(GHArtifactsResponse.self, from: data)
            let valid = decoded.artifacts.filter { !$0.expired }
            guard !valid.isEmpty else { return }

            let downloadsDir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
            let shortRepo = repo.split(separator: "/").last.map(String.init) ?? "CI"
            let targetDir = downloadsDir.appendingPathComponent("LingYu-CI/\(shortRepo)-\(runId)", isDirectory: true)
            try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)

            var savedFiles: [URL] = []
            for art in valid {
                guard let dlUrl = URL(string: art.archiveDownloadUrl) else { continue }
                var dlReq = URLRequest(url: dlUrl)
                applyGitHubHeaders(&dlReq, token: token, etag: nil)
                let (tmpUrl, dlResp) = try await URLSession.shared.download(for: dlReq)
                if let dlHttp = dlResp as? HTTPURLResponse, (200...299).contains(dlHttp.statusCode) {
                    let safeName = art.name.replacingOccurrences(of: "/", with: "_") + ".zip"
                    let dest = targetDir.appendingPathComponent(safeName)
                    try? FileManager.default.removeItem(at: dest)
                    try FileManager.default.moveItem(at: tmpUrl, to: dest)
                    savedFiles.append(dest)
                }
            }

            if !savedFiles.isEmpty {
                NSWorkspace.shared.activateFileViewerSelecting(savedFiles)
            }
        } catch {
            // Best-effort download
        }
    }

    // MARK: - Helpers

    private func resolveToken(forceRefreshGh: Bool) async -> String? {
        if let pat = loadKeychainPat(), !pat.isEmpty {
            hasCustomPat = true
            authSourceLabel = "使用自定义只读 PAT（Keychain）"
            return pat
        }
        hasCustomPat = false

        if !forceRefreshGh, let cached = cachedGhToken, Date().timeIntervalSince(cachedGhTokenAt) < 600 {
            authSourceLabel = "复用本机 gh CLI 登录态"
            return cached
        }

        if let ghToken = await XPCHelperClient.shared.readGitHubCliToken(), !ghToken.isEmpty {
            cachedGhToken = ghToken
            cachedGhTokenAt = Date()
            authSourceLabel = "复用本机 gh CLI 登录态"
            return ghToken
        }

        authSourceLabel = "未检测到登录态"
        return nil
    }

    private func applyGitHubHeaders(_ req: inout URLRequest, token: String, etag: String?) {
        req.timeoutInterval = 12
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        req.setValue("LingYu-Desktop", forHTTPHeaderField: "User-Agent")
        if let etag {
            req.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }
    }

    private func summarizeSteps(from jobs: [GHJob], runStatus: String, conclusion: String?) -> (Int, Int, String?) {
        var done = 0
        var total = 0
        var activeName: String? = nil

        for job in jobs {
            if let steps = job.steps, !steps.isEmpty {
                for step in steps {
                    total += 1
                    if step.status == "completed" {
                        done += 1
                    } else if step.status == "in_progress" && activeName == nil {
                        activeName = step.name
                    }
                }
            } else {
                total += 1
                if job.status == "completed" { done += 1 }
                else if activeName == nil { activeName = job.name }
            }
        }
        if total == 0 && runStatus == "completed" {
            return (1, 1, nil)
        }
        return (done, total, activeName)
    }

    private func findFirstFailedStep(in jobs: [GHJob]) -> String? {
        for job in jobs where job.conclusion == "failure" || job.conclusion == "cancelled" || job.conclusion == "timed_out" {
            if let badStep = job.steps?.first(where: { $0.conclusion == "failure" || $0.conclusion == "timed_out" }) {
                return badStep.name
            }
            return job.name
        }
        return nil
    }

    private func shortenWorkflowName(_ name: String) -> String {
        let lower = name.lowercased()
        if lower.contains("macos") || lower.contains("arm64") { return "macOS" }
        if lower.contains("windows") || lower.contains("win") { return "Win" }
        if lower.contains("linux") { return "Linux" }
        if lower.contains("release") { return "Release" }
        if lower.contains("test") { return "Test" }
        return String(name.prefix(12))
    }

    private func isValidOwnerRepo(_ text: String) -> Bool {
        let parts = text.split(separator: "/")
        guard parts.count == 2 else { return false }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        return parts.allSatisfy { !$0.isEmpty && $0.unicodeScalars.allSatisfy { allowed.contains($0) } }
    }

    private func loadKeychainPat() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: Self.keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func deleteKeychainPat() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: Self.keychainAccount
        ]
        SecItemDelete(query as CFDictionary)
    }
}

// MARK: - GitHub REST API Wire Models

private struct GHWorkflowRunsResponse: Decodable {
    let workflowRuns: [GHWorkflowRun]

    enum CodingKeys: String, CodingKey {
        case workflowRuns = "workflow_runs"
    }
}

private struct GHWorkflowRun: Decodable {
    let id: Int64
    let name: String
    let headSha: String
    let status: String
    let conclusion: String?
    let htmlUrl: String

    var isInFlight: Bool {
        status == "queued" || status == "in_progress" || status == "waiting" || status == "requested"
    }

    enum CodingKeys: String, CodingKey {
        case id, name, status, conclusion
        case headSha = "head_sha"
        case htmlUrl = "html_url"
    }
}

private struct GHJobsResponse: Decodable {
    let jobs: [GHJob]
}

private struct GHJob: Decodable {
    let id: Int64
    let name: String
    let status: String
    let conclusion: String?
    let htmlUrl: String
    let steps: [GHStep]?

    enum CodingKeys: String, CodingKey {
        case id, name, status, conclusion, steps
        case htmlUrl = "html_url"
    }
}

private struct GHStep: Decodable {
    let name: String
    let status: String
    let conclusion: String?
}

private struct GHArtifactsResponse: Decodable {
    let artifacts: [GHArtifact]
}

private struct GHArtifact: Decodable {
    let id: Int64
    let name: String
    let expired: Bool
    let archiveDownloadUrl: String

    enum CodingKeys: String, CodingKey {
        case id, name, expired
        case archiveDownloadUrl = "archive_download_url"
    }
}
