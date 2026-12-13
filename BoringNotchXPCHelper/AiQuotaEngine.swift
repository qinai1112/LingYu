//
//  AiQuotaEngine.swift
//  BoringNotchXPCHelper
//
//  100% self-contained, unsandboxed AI quota collector for LingYu macOS.
//  Supports:
//    - Auto-detected local tools: Claude Code, Codex, Antigravity (Gemini Models only,
//      local daemon + multi-account Google OAuth), Gemini Web App (gemini.google.com/usage
//      via Chromium browser cookies or manual Cookie header), Gemini CLI
//    - API-key providers: DeepSeek, Zhipu GLM / Z.ai, Kimi / Moonshot, OpenRouter
//  Zero external app dependencies; credentials are read in-memory only and never logged.
//

import CommonCrypto
import Darwin
import Foundation
import Security
import SQLite3

struct AntigravityAccountPayload: Codable {
    let id: String
    let label: String?
    let credentialsJSON: String
}

struct AiQuotaFetchRequestItem: Codable {
    let providerId: String
    let apiKey: String?
    let region: String? // "cn" or "global"
    let budgetReference: Double?
    let antigravityAccounts: [AntigravityAccountPayload]?
}

struct AiQuotaFetchRequest: Codable {
    let items: [AiQuotaFetchRequestItem]
}

struct AiQuotaWindowResult: Codable {
    let label: String
    let remainingPercent: Double // 0...100
    let resetEpoch: Double?
    let resetText: String?
}

struct AiQuotaProviderResult: Codable {
    let providerId: String
    let accountId: String?
    let accountLabel: String?
    let available: Bool
    let isBalanceBased: Bool
    let primary: AiQuotaWindowResult?
    let secondary: AiQuotaWindowResult?
    let balanceAmount: Double?
    let balanceCurrency: String?
    let balanceTotalReference: Double?
    let planLabel: String?
    let statusMessage: String?
    let updatedEpoch: Double
    let updatedCredentialsJSON: String?
}

struct AiQuotaFetchResponse: Codable {
    let results: [AiQuotaProviderResult]
    let fetchedEpoch: Double
}

struct ImportedAntigravityAccount: Codable {
    let id: String
    let email: String
    let label: String
    let credentialsJSON: String
}

struct AntigravityOAuthLoginReply: Codable {
    let ok: Bool
    let email: String?
    let credentialsJSON: String?
    let error: String?
}

private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

final class AiQuotaEngine {
    static let shared = AiQuotaEngine()

    private static let antigravityConsumerClientID = "1071006060591-tmhssin2h21lcre235vtolojh4g403ep.apps.googleusercontent.com"

    private let queue = DispatchQueue(label: "com.lingyu.xpc.aiquota", attributes: .concurrent)
    private let session: URLSession
    private let noRedirectDelegate = NoRedirectDelegate()
    private let noRedirectSession: URLSession

    private let cacheLock = NSLock()
    private var browserPasswordCache: [String: String] = [:]
    private var browserDeniedUntil: [String: Date] = [:]
    private var cachedAntigravityClient: (clientId: String, clientSecret: String)?
    private var cachedAntigravityHubVersion: String?

    private init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10
        cfg.timeoutIntervalForResource = 12
        cfg.waitsForConnectivity = false
        self.session = URLSession(configuration: cfg)

        let noRedirCfg = URLSessionConfiguration.ephemeral
        noRedirCfg.timeoutIntervalForRequest = 10
        noRedirCfg.timeoutIntervalForResource = 12
        noRedirCfg.waitsForConnectivity = false
        noRedirCfg.httpShouldSetCookies = false
        noRedirCfg.httpCookieAcceptPolicy = .never
        self.noRedirectSession = URLSession(configuration: noRedirCfg, delegate: noRedirectDelegate, delegateQueue: nil)
    }

    // MARK: - Main Entrypoint

    func fetchQuotas(requestJSON: String) -> String {
        let now = Date().timeIntervalSince1970
        guard let reqData = requestJSON.data(using: .utf8),
              let req = try? JSONDecoder().decode(AiQuotaFetchRequest.self, from: reqData) else {
            return encodeResponse(AiQuotaFetchResponse(results: [], fetchedEpoch: now))
        }

        let group = DispatchGroup()
        let lock = NSLock()
        var orderedBuckets: [(order: Int, items: [AiQuotaProviderResult])] = []

        for (idx, item) in req.items.enumerated() {
            group.enter()
            queue.async { [weak self] in
                defer { group.leave() }
                guard let self else { return }
                let list = self.fetchSingle(item: item)
                lock.lock()
                orderedBuckets.append((idx, list))
                lock.unlock()
            }
        }

        _ = group.wait(timeout: .now() + 18.0)
        orderedBuckets.sort { $0.order < $1.order }
        let flattened = orderedBuckets.flatMap { $0.items }
        return encodeResponse(AiQuotaFetchResponse(results: flattened, fetchedEpoch: Date().timeIntervalSince1970))
    }

    private func encodeResponse(_ response: AiQuotaFetchResponse) -> String {
        guard let data = try? JSONEncoder().encode(response),
              let str = String(data: data, encoding: .utf8) else {
            return "{\"results\":[],\"fetchedEpoch\":0}"
        }
        return str
    }

    private func fetchSingle(item: AiQuotaFetchRequestItem) -> [AiQuotaProviderResult] {
        switch item.providerId {
        case "claude":
            return [fetchClaude()]
        case "codex":
            return [fetchCodex()]
        case "antigravity":
            return fetchAntigravityAll(accounts: item.antigravityAccounts ?? [])
        case "gemini_web":
            return [fetchGeminiWeb(manualCookie: item.apiKey)]
        case "gemini":
            return [fetchGeminiCli()]
        case "deepseek":
            return [fetchDeepSeek(apiKey: item.apiKey, budgetRef: item.budgetReference ?? 100)]
        case "glm":
            return [fetchGlm(apiKey: item.apiKey, region: item.region ?? "cn")]
        case "kimi":
            return [fetchKimi(apiKey: item.apiKey, region: item.region ?? "cn", budgetRef: item.budgetReference ?? 100)]
        case "openrouter":
            return [fetchOpenRouter(apiKey: item.apiKey, budgetRef: item.budgetReference ?? 20)]
        default:
            return [unavailable(item.providerId, isBalance: false, message: "暂不支持的提供商")]
        }
    }

    private func unavailable(
        _ id: String,
        isBalance: Bool,
        message: String,
        accountId: String? = nil,
        accountLabel: String? = nil
    ) -> AiQuotaProviderResult {
        AiQuotaProviderResult(
            providerId: id,
            accountId: accountId,
            accountLabel: accountLabel,
            available: false,
            isBalanceBased: isBalance,
            primary: nil,
            secondary: nil,
            balanceAmount: nil,
            balanceCurrency: nil,
            balanceTotalReference: nil,
            planLabel: nil,
            statusMessage: message,
            updatedEpoch: Date().timeIntervalSince1970,
            updatedCredentialsJSON: nil
        )
    }

    // MARK: - 1. Claude (Anthropic OAuth Usage)

    private func readClaudeToken() -> String? {
        if let raw = runCommand("/usr/bin/security", args: ["find-generic-password", "-s", "Claude Code-credentials", "-w"]),
           let token = extractClaudeAccessToken(from: raw) {
            return token
        }
        let path = NSHomeDirectory() + "/.claude/.credentials.json"
        if let raw = try? String(contentsOfFile: path, encoding: .utf8),
           let token = extractClaudeAccessToken(from: raw) {
            return token
        }
        return nil
    }

    private func extractClaudeAccessToken(from jsonStr: String) -> String? {
        guard let data = jsonStr.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let oauth = root["claudeAiOauth"] as? [String: Any],
           let tok = oauth["accessToken"] as? String, !tok.isEmpty {
            return tok
        }
        if let tok = root["accessToken"] as? String, !tok.isEmpty {
            return tok
        }
        return nil
    }

    private func fetchClaude() -> AiQuotaProviderResult {
        guard let token = readClaudeToken() else {
            return unavailable("claude", isBalance: false, message: "未检测到 Claude Code 登录")
        }
        let headers = [
            "Authorization": "Bearer \(token)",
            "anthropic-beta": "oauth-2025-04-20",
            "User-Agent": "LingYu-Quota/1.0",
            "Accept": "application/json"
        ]
        guard let (status, data) = httpRequest(url: "https://api.anthropic.com/api/oauth/usage", method: "GET", headers: headers) else {
            return unavailable("claude", isBalance: false, message: "网络不可达")
        }
        if status == 401 || status == 403 {
            return unavailable("claude", isBalance: false, message: "令牌已过期，打开一次 claude 续期")
        }
        guard status == 200,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return unavailable("claude", isBalance: false, message: "HTTP \(status)")
        }

        func parseWindow(_ key: String, label: String) -> AiQuotaWindowResult? {
            guard let dict = root[key] as? [String: Any],
                  let util = numberDouble(dict["utilization"]) else {
                return nil
            }
            let rem = max(0, min(100, 100.0 - util))
            let epoch = parseIsoEpoch(dict["resets_at"] as? String)
            return AiQuotaWindowResult(label: label, remainingPercent: rem, resetEpoch: epoch, resetText: nil)
        }

        let five = parseWindow("five_hour", label: "5小时")
        let seven = parseWindow("seven_day", label: "7天")
        guard five != nil || seven != nil else {
            return unavailable("claude", isBalance: false, message: "暂无窗口额度数据")
        }
        return AiQuotaProviderResult(
            providerId: "claude",
            accountId: nil,
            accountLabel: nil,
            available: true,
            isBalanceBased: false,
            primary: five ?? seven,
            secondary: five != nil ? seven : nil,
            balanceAmount: nil,
            balanceCurrency: nil,
            balanceTotalReference: nil,
            planLabel: "Pro / Max",
            statusMessage: nil,
            updatedEpoch: Date().timeIntervalSince1970,
            updatedCredentialsJSON: nil
        )
    }

    // MARK: - 2. Codex (ChatGPT WHAM Usage)

    private func readCodexAuth() -> (token: String, accountId: String?)? {
        let codexHome = ProcessInfo.processInfo.environment["CODEX_HOME"] ?? (NSHomeDirectory() + "/.codex")
        let authPath = (codexHome as NSString).appendingPathComponent("auth.json")
        if let raw = try? String(contentsOfFile: authPath, encoding: .utf8),
           let parsed = extractCodexAuth(from: raw) {
            return parsed
        }
        if let raw = runCommand("/usr/bin/security", args: ["find-generic-password", "-s", "Codex Auth", "-w"]),
           let parsed = extractCodexAuth(from: raw) {
            return parsed
        }
        return nil
    }

    private func extractCodexAuth(from jsonStr: String) -> (token: String, accountId: String?)? {
        guard let data = jsonStr.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tokens = root["tokens"] as? [String: Any] else {
            return nil
        }
        let tok = (tokens["access_token"] as? String) ?? (tokens["accessToken"] as? String)
        guard let access = tok, !access.isEmpty else { return nil }
        let acc = (tokens["account_id"] as? String) ?? (tokens["accountId"] as? String)
        return (access, acc)
    }

    private func fetchCodex() -> AiQuotaProviderResult {
        guard let auth = readCodexAuth() else {
            return unavailable("codex", isBalance: false, message: "未检测到 Codex 登录")
        }
        var headers = [
            "Authorization": "Bearer \(auth.token)",
            "User-Agent": "codex-cli",
            "Accept": "application/json"
        ]
        if let acc = auth.accountId, !acc.isEmpty {
            headers["ChatGPT-Account-Id"] = acc
        }
        guard let (status, data) = httpRequest(url: "https://chatgpt.com/backend-api/wham/usage", method: "GET", headers: headers) else {
            return unavailable("codex", isBalance: false, message: "网络不可达")
        }
        if status == 401 || status == 403 {
            return unavailable("codex", isBalance: false, message: "登录已过期，打开 Codex 续期")
        }
        guard status == 200,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rl = root["rate_limit"] as? [String: Any] else {
            return unavailable("codex", isBalance: false, message: "HTTP \(status)")
        }

        let now = Date().timeIntervalSince1970
        var fiveHour: AiQuotaWindowResult?
        var weekly: AiQuotaWindowResult?

        for key in ["primary_window", "secondary_window"] {
            guard let w = rl[key] as? [String: Any],
                  let used = numberDouble(w["used_percent"]) else { continue }
            let rem = max(0, min(100, 100.0 - used))
            let winSecs = numberDouble(w["limit_window_seconds"]) ?? 0
            var resetEpoch = numberDouble(w["reset_at"])
            if resetEpoch == nil, let after = numberDouble(w["reset_after_seconds"]) {
                resetEpoch = now + after
            }
            if let r = resetEpoch, r > 1e12 {
                resetEpoch = r / 1000.0
            }
            if winSecs > 0 && winSecs <= 86400 {
                fiveHour = AiQuotaWindowResult(label: "5小时", remainingPercent: rem, resetEpoch: resetEpoch, resetText: nil)
            } else {
                weekly = AiQuotaWindowResult(label: "7天", remainingPercent: rem, resetEpoch: resetEpoch, resetText: nil)
            }
        }

        guard fiveHour != nil || weekly != nil else {
            return unavailable("codex", isBalance: false, message: "暂无窗口额度数据")
        }
        let plan = (root["plan_type"] as? String)?.capitalized
        return AiQuotaProviderResult(
            providerId: "codex",
            accountId: nil,
            accountLabel: nil,
            available: true,
            isBalanceBased: false,
            primary: fiveHour ?? weekly,
            secondary: fiveHour != nil ? weekly : nil,
            balanceAmount: nil,
            balanceCurrency: nil,
            balanceTotalReference: nil,
            planLabel: plan,
            statusMessage: nil,
            updatedEpoch: now,
            updatedCredentialsJSON: nil
        )
    }

    // MARK: - 3. Antigravity (Gemini Models ONLY · Multi-Account OAuth + Local Daemon)

    private struct AgCandidate {
        let pid: Int32
        let token: String
        let extPort: Int
        let isHub: Bool
        let isIde: Bool
    }

    private func antigravityHubUserAgent() -> String {
        cacheLock.lock()
        let cached = cachedAntigravityHubVersion
        cacheLock.unlock()

        let version: String
        if let cached {
            version = cached
        } else {
            var detected = "2.40.0"
            if let pgrepOut = runCommand("/usr/bin/pgrep", args: ["-fl", "language_server"]),
               let v = regexFirstCapture(pgrepOut, pattern: "--override_ide_version[=\\s]+([0-9]+\\.[0-9]+\\.[0-9]+)"),
               compareSemver(v, "2.40.0") >= 0 {
                detected = v
            } else if let info = NSDictionary(contentsOfFile: "/Applications/Antigravity.app/Contents/Info.plist"),
                      let v = info["CFBundleShortVersionString"] as? String,
                      compareSemver(v, "2.40.0") >= 0 {
                detected = v
            }
            cacheLock.lock()
            cachedAntigravityHubVersion = detected
            cacheLock.unlock()
            version = detected
        }

        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "amd64"
        #endif
        return "antigravity/hub/\(version) darwin/\(arch)"
    }

    private func compareSemver(_ lhs: String, _ rhs: String) -> Int {
        let a = lhs.split(separator: ".").compactMap { Int($0) }
        let b = rhs.split(separator: ".").compactMap { Int($0) }
        let count = max(a.count, b.count)
        for i in 0..<count {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x < y ? -1 : 1 }
        }
        return 0
    }

    /// Parses ONLY Gemini Models buckets from RetrieveUserQuotaSummary groups.
    /// Explicitly excludes Claude / GPT ("3p-*") buckets per user preference.
    private func parseAntigravityGeminiSummary(groups: [[String: Any]]) -> (primary: AiQuotaWindowResult, secondary: AiQuotaWindowResult?)? {
        var geminiBuckets: [[String: Any]] = []
        for g in groups {
            let name = ((g["displayName"] as? String) ?? (g["name"] as? String) ?? "").lowercased()
            if name.contains("claude") || name.contains("gpt") || name.contains("3p") {
                continue
            }
            guard let bs = g["buckets"] as? [[String: Any]] else { continue }
            let isGeminiGroup = name.contains("gemini")
            for b in bs {
                let bid = ((b["bucketId"] as? String) ?? (b["bucket_id"] as? String) ?? (b["id"] as? String) ?? "").lowercased()
                if bid.hasPrefix("3p") || bid.contains("claude") || bid.contains("gpt") {
                    continue
                }
                if isGeminiGroup || bid.hasPrefix("gemini") {
                    geminiBuckets.append(b)
                }
            }
        }
        guard !geminiBuckets.isEmpty else { return nil }

        var fiveHour: AiQuotaWindowResult?
        var weekly: AiQuotaWindowResult?

        for b in geminiBuckets {
            let bid = ((b["bucketId"] as? String) ?? (b["bucket_id"] as? String) ?? (b["id"] as? String) ?? "").lowercased()
            let winStr = ((b["window"] as? String) ?? "").lowercased()
            let resetStr = (b["resetTime"] as? String) ?? (b["reset_time"] as? String)
            let resetEpoch = parseIsoEpoch(resetStr)
            let frac: Double
            if let f = numberDouble(b["remainingFraction"]) ?? numberDouble(b["remaining_fraction"]) {
                frac = f
            } else {
                frac = (resetEpoch != nil && (resetEpoch ?? 0) > 0) ? 0.0 : 1.0
            }
            let pct = max(0, min(100, frac * 100.0))

            if winStr == "5h" || bid.contains("5h") || bid.contains("session") {
                fiveHour = AiQuotaWindowResult(label: "5小时", remainingPercent: pct, resetEpoch: resetEpoch, resetText: nil)
            } else if winStr == "weekly" || bid.contains("week") {
                weekly = AiQuotaWindowResult(label: "7天", remainingPercent: pct, resetEpoch: resetEpoch, resetText: nil)
            } else if fiveHour == nil {
                fiveHour = AiQuotaWindowResult(label: "Gemini", remainingPercent: pct, resetEpoch: resetEpoch, resetText: nil)
            } else if weekly == nil {
                weekly = AiQuotaWindowResult(label: "备用", remainingPercent: pct, resetEpoch: resetEpoch, resetText: nil)
            }
        }

        guard let f = fiveHour ?? weekly else { return nil }
        if let fh = fiveHour, let wk = weekly {
            // Surface the tighter window on the main battery ring (matches CodexBar):
            // e.g. if 7d weekly is 4.5% while 5h is 100%, show 7d (5%) as primary red ring and 5h (100%) as secondary.
            if wk.remainingPercent < fh.remainingPercent {
                return (wk, fh)
            }
            return (fh, wk)
        }
        return (f, nil)
    }

    private func fetchAntigravityAll(accounts: [AntigravityAccountPayload]) -> [AiQuotaProviderResult] {
        guard !accounts.isEmpty else {
            return [fetchAntigravityLocal()]
        }

        let group = DispatchGroup()
        let lock = NSLock()
        var resultsByIndex: [(idx: Int, res: AiQuotaProviderResult)] = []

        for (idx, acct) in accounts.enumerated() {
            group.enter()
            queue.async { [weak self] in
                defer { group.leave() }
                guard let self else { return }
                let res = self.fetchAntigravityOAuthAccount(acct)
                lock.lock()
                resultsByIndex.append((idx, res))
                lock.unlock()
            }
        }

        _ = group.wait(timeout: .now() + 14.0)
        resultsByIndex.sort { $0.idx < $1.idx }
        var finalList = resultsByIndex.map(\.res)

        // Check local daemon if any OAuth account failed (matching email) OR if local daemon has an extra unlisted account
        let anyFailed = finalList.contains { !$0.available }
        let localSnap = fetchAntigravityLocal()
        if localSnap.available {
            let localEmail = (localSnap.accountLabel ?? "").lowercased()
            if !localEmail.isEmpty {
                if let failedIdx = finalList.firstIndex(where: {
                    !$0.available && ($0.accountLabel ?? "").lowercased() == localEmail
                }) {
                    finalList[failedIdx] = AiQuotaProviderResult(
                        providerId: "antigravity",
                        accountId: finalList[failedIdx].accountId,
                        accountLabel: finalList[failedIdx].accountLabel ?? localSnap.accountLabel,
                        available: true,
                        isBalanceBased: false,
                        primary: localSnap.primary,
                        secondary: localSnap.secondary,
                        balanceAmount: nil,
                        balanceCurrency: nil,
                        balanceTotalReference: nil,
                        planLabel: localSnap.planLabel,
                        statusMessage: nil,
                        updatedEpoch: localSnap.updatedEpoch,
                        updatedCredentialsJSON: nil
                    )
                } else if !finalList.contains(where: { ($0.accountLabel ?? "").lowercased() == localEmail }) {
                    finalList.append(localSnap)
                }
            } else if anyFailed && finalList.allSatisfy({ !$0.available }) {
                return [localSnap]
            }
        }

        return finalList
    }

    private func fetchAntigravityOAuthAccount(_ acct: AntigravityAccountPayload) -> AiQuotaProviderResult {
        guard let credData = acct.credentialsJSON.data(using: .utf8),
              var cred = try? JSONSerialization.jsonObject(with: credData) as? [String: Any] else {
            return unavailable("antigravity", isBalance: false, message: "账号凭据损坏", accountId: acct.id, accountLabel: acct.label)
        }

        let email = (cred["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? extractEmailFromJWT(cred["id_token"] as? String)
            ?? acct.label
        let displayLabel = email ?? acct.label ?? "Antigravity"

        var accessToken = (cred["access_token"] as? String) ?? (cred["accessToken"] as? String) ?? ""
        let refreshToken = (cred["refresh_token"] as? String) ?? (cred["refreshToken"] as? String) ?? ""
        let expiryMs = numberDouble(cred["expiry_date"]) ?? numberDouble(cred["expiresAt"]) ?? 0
        var credMutated = false

        let nowMs = Date().timeIntervalSince1970 * 1000.0
        if accessToken.isEmpty || (expiryMs > 0 && expiryMs - nowMs <= 120_000) {
            if let refreshed = refreshGoogleOAuthToken(cred: cred, refreshToken: refreshToken) {
                accessToken = refreshed.accessToken
                cred["access_token"] = refreshed.accessToken
                if let expMs = refreshed.expiryMs { cred["expiry_date"] = expMs }
                if let idTok = refreshed.idToken { cred["id_token"] = idTok }
                credMutated = true
            } else if accessToken.isEmpty {
                return unavailable("antigravity", isBalance: false, message: "登录已过期，请重新添加账号", accountId: acct.id, accountLabel: displayLabel)
            }
        }

        let ua = antigravityHubUserAgent()
        var projectId = (cred["project_id"] as? String) ?? (cred["projectId"] as? String)
        var planLabel: String? = nil

        func makeHeaders(_ tok: String) -> [String: String] {
            [
                "Authorization": "Bearer \(tok)",
                "Content-Type": "application/json",
                "Accept": "application/json",
                "User-Agent": ua
            ]
        }

        // Resolve project_id + plan via loadCodeAssist if needed (also refresh token once on 401)
        if projectId == nil || projectId?.isEmpty == true {
            let metaBody = try? JSONSerialization.data(withJSONObject: [
                "metadata": [
                    "ideType": "ANTIGRAVITY",
                    "platform": "PLATFORM_UNSPECIFIED",
                    "pluginType": "GEMINI"
                ]
            ])
            var lcResp = httpRequest(
                url: "https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist",
                method: "POST",
                headers: makeHeaders(accessToken),
                body: metaBody
            )
            if lcResp?.0 == 401, let refreshed = refreshGoogleOAuthToken(cred: cred, refreshToken: refreshToken) {
                accessToken = refreshed.accessToken
                cred["access_token"] = refreshed.accessToken
                if let expMs = refreshed.expiryMs { cred["expiry_date"] = expMs }
                credMutated = true
                lcResp = httpRequest(
                    url: "https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist",
                    method: "POST",
                    headers: makeHeaders(accessToken),
                    body: metaBody
                )
            }
            if let (st, d) = lcResp, st == 200,
               let json = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                if let pStr = json["cloudaicompanionProject"] as? String, !pStr.isEmpty {
                    projectId = pStr
                } else if let pObj = json["cloudaicompanionProject"] as? [String: Any],
                          let pStr = (pObj["id"] as? String) ?? (pObj["projectId"] as? String), !pStr.isEmpty {
                    projectId = pStr
                }
                if let p = projectId, !p.isEmpty {
                    cred["project_id"] = p
                    credMutated = true
                }
                if let paid = json["paidTier"] as? [String: Any], let name = paid["name"] as? String {
                    planLabel = shortenGooglePlan(name)
                } else if let cur = json["currentTier"] as? [String: Any], let name = cur["name"] as? String {
                    planLabel = shortenGooglePlan(name)
                }
            }
        }

        let summaryBodyObj: [String: Any] = (projectId?.isEmpty == false) ? ["project": projectId!] : [:]
        let summaryBody = try? JSONSerialization.data(withJSONObject: summaryBodyObj)

        var sumResp = httpRequest(
            url: "https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary",
            method: "POST",
            headers: makeHeaders(accessToken),
            body: summaryBody
        )
        if sumResp?.0 == 401, let refreshed = refreshGoogleOAuthToken(cred: cred, refreshToken: refreshToken) {
            accessToken = refreshed.accessToken
            cred["access_token"] = refreshed.accessToken
            if let expMs = refreshed.expiryMs { cred["expiry_date"] = expMs }
            credMutated = true
            sumResp = httpRequest(
                url: "https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary",
                method: "POST",
                headers: makeHeaders(accessToken),
                body: summaryBody
            )
        }

        let updatedJSON: String? = credMutated
            ? (try? JSONSerialization.data(withJSONObject: cred)).flatMap { String(data: $0, encoding: .utf8) }
            : nil

        if let (status, data) = sumResp {
            if status == 401 || status == 403 {
                return unavailable("antigravity", isBalance: false, message: "授权失效，请重新登录", accountId: acct.id, accountLabel: displayLabel)
            }
            if status == 200,
               let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let groups = (root["groups"] as? [[String: Any]])
                    ?? ((root["response"] as? [String: Any])?["groups"] as? [[String: Any]])
                    ?? []
                if let parsed = parseAntigravityGeminiSummary(groups: groups) {
                    return AiQuotaProviderResult(
                        providerId: "antigravity",
                        accountId: acct.id,
                        accountLabel: displayLabel,
                        available: true,
                        isBalanceBased: false,
                        primary: parsed.primary,
                        secondary: parsed.secondary,
                        balanceAmount: nil,
                        balanceCurrency: nil,
                        balanceTotalReference: nil,
                        planLabel: planLabel ?? "Gemini",
                        statusMessage: nil,
                        updatedEpoch: Date().timeIntervalSince1970,
                        updatedCredentialsJSON: updatedJSON
                    )
                }
            }
        }

        // Fallback: fetchAvailableModels filtered strictly to Gemini models (never Claude/GPT)
        if let (st, data) = httpRequest(
            url: "https://cloudcode-pa.googleapis.com/v1internal:fetchAvailableModels",
            method: "POST",
            headers: makeHeaders(accessToken),
            body: summaryBody
        ), st == 200,
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let models = root["models"] as? [String: Any] {
            var minPct = 100.0
            var minReset: Double? = nil
            var foundAny = false
            for (modelKey, rawVal) in models {
                let low = modelKey.lowercased()
                guard low.contains("gemini"), !low.contains("claude"), !low.contains("gpt"), !low.hasPrefix("tab_") else { continue }
                guard let m = rawVal as? [String: Any],
                      let qi = m["quotaInfo"] as? [String: Any],
                      let frac = numberDouble(qi["remainingFraction"]) else { continue }
                let pct = max(0, min(100, frac * 100.0))
                if !foundAny || pct < minPct {
                    foundAny = true
                    minPct = pct
                    minReset = parseIsoEpoch(qi["resetTime"] as? String)
                }
            }
            if foundAny {
                return AiQuotaProviderResult(
                    providerId: "antigravity",
                    accountId: acct.id,
                    accountLabel: displayLabel,
                    available: true,
                    isBalanceBased: false,
                    primary: AiQuotaWindowResult(label: "Gemini", remainingPercent: minPct, resetEpoch: minReset, resetText: nil),
                    secondary: nil,
                    balanceAmount: nil,
                    balanceCurrency: nil,
                    balanceTotalReference: nil,
                    planLabel: planLabel ?? "Gemini",
                    statusMessage: nil,
                    updatedEpoch: Date().timeIntervalSince1970,
                    updatedCredentialsJSON: updatedJSON
                )
            }
        }

        return unavailable("antigravity", isBalance: false, message: "未能获取 Gemini 配额", accountId: acct.id, accountLabel: displayLabel)
    }

    private func shortenGooglePlan(_ raw: String) -> String {
        let low = raw.lowercased()
        if low.contains("ultra") { return "Ultra" }
        if low.contains("pro") { return "Pro" }
        if low.contains("free") { return "Free" }
        return raw
    }

    private func refreshGoogleOAuthToken(cred: [String: Any], refreshToken: String) -> (accessToken: String, expiryMs: Double?, idToken: String?)? {
        guard !refreshToken.isEmpty else { return nil }
        var clientId = (cred["client_id"] as? String) ?? (cred["clientId"] as? String)
        var clientSecret = (cred["client_secret"] as? String) ?? (cred["clientSecret"] as? String)
        if clientId?.isEmpty != false || clientSecret?.isEmpty != false {
            if let discovered = discoverAntigravityOAuthClient() {
                clientId = discovered.clientId
                clientSecret = discovered.clientSecret
            }
        }
        guard let cid = clientId, !cid.isEmpty, let csec = clientSecret, !csec.isEmpty else { return nil }

        let form = formURLEncoded([
            ("client_id", cid),
            ("client_secret", csec),
            ("refresh_token", refreshToken),
            ("grant_type", "refresh_token")
        ])
        guard let (status, data) = httpRequest(
            url: "https://oauth2.googleapis.com/token",
            method: "POST",
            headers: ["Content-Type": "application/x-www-form-urlencoded"],
            body: form.data(using: .utf8)
        ), status == 200,
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let tok = json["access_token"] as? String, !tok.isEmpty else {
            return nil
        }
        let expMs = numberDouble(json["expires_in"]).map { (Date().timeIntervalSince1970 + $0) * 1000.0 }
        let idTok = json["id_token"] as? String
        return (tok, expMs, idTok)
    }

    private func discoverAntigravityCandidates() -> [AgCandidate] {
        var list: [AgCandidate] = []
        let fm = FileManager.default
        let daemonDir = NSHomeDirectory() + "/.gemini/antigravity/daemon"
        if let files = try? fm.contentsOfDirectory(atPath: daemonDir) {
            let hubFiles = files.filter { $0.hasPrefix("hub_") && $0.hasSuffix(".json") }
            for name in hubFiles {
                let full = (daemonDir as NSString).appendingPathComponent(name)
                let portStr = name.replacingOccurrences(of: "hub_", with: "").replacingOccurrences(of: ".json", with: "")
                guard let port = Int(portStr),
                      let data = try? Data(contentsOf: URL(fileURLWithPath: full)),
                      let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let token = dict["csrfToken"] as? String, !token.isEmpty else { continue }
                let pid = Int32((dict["pid"] as? Int) ?? 0)
                if pid > 0 && kill(pid, 0) != 0 && errno != EPERM { continue }
                list.append(AgCandidate(pid: pid, token: token, extPort: port, isHub: true, isIde: true))
            }
        }

        if let pgrepOut = runCommand("/usr/bin/pgrep", args: ["-fl", "(agy|language_server)"]) {
            for line in pgrepOut.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty,
                      let spaceIdx = trimmed.firstIndex(where: { $0.isWhitespace }) else { continue }
                let pidPart = String(trimmed[..<spaceIdx])
                let cmd = String(trimmed[spaceIdx...]).trimmingCharacters(in: .whitespaces)
                guard let pid = Int32(pidPart) else { continue }
                let low = cmd.lowercased()
                guard cmd.contains("--extension_server_port") || cmd.contains("--hub-port") || cmd.contains("--csrf_token") else { continue }
                guard low.contains("antigravity") || (low.contains("agy") && low.contains("--hub")) else { continue }

                var token = regexFirstCapture(cmd, pattern: "--csrf_token[=\\s]+([A-Za-z0-9-]+)")
                let hubPortStr = regexFirstCapture(cmd, pattern: "--hub-port[=\\s]+(\\d+)")
                if token == nil, let hp = hubPortStr {
                    let hubPath = daemonDir + "/hub_\(hp).json"
                    if let data = try? Data(contentsOf: URL(fileURLWithPath: hubPath)),
                       let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       (dict["pid"] as? Int).map({ Int32($0) }) == pid {
                        token = dict["csrfToken"] as? String
                    }
                }
                guard let csrf = token, !csrf.isEmpty else { continue }
                let extPort = Int(regexFirstCapture(cmd, pattern: "--(?:extension_server_port|hub-port)[=\\s]+(\\d+)") ?? "") ?? 0
                let isHub = cmd.contains(" --hub")
                let isIde = low.contains("antigravity.app") || low.contains("--app_data_dir")
                list.append(AgCandidate(pid: pid, token: csrf, extPort: extPort, isHub: isHub, isIde: isIde))
            }
        }

        return list.sorted { $0.isIde && !$1.isIde }
    }

    private func listeningPorts(for pid: Int32) -> [Int] {
        guard pid > 0,
              let out = runCommand("/usr/sbin/lsof", args: ["-nP", "-a", "-iTCP", "-sTCP:LISTEN", "-p", "\(pid)"]) else {
            return []
        }
        var ports = Set<Int>()
        for line in out.components(separatedBy: .newlines) {
            if let portStr = regexFirstCapture(line, pattern: ":(\\d+) \\(LISTEN\\)"),
               let p = Int(portStr) {
                ports.insert(p)
            }
        }
        return Array(ports).sorted()
    }

    private func callLocalAntigravityRPC(port: Int, tls: Bool, token: String, method: String) -> [String: Any]? {
        let scheme = tls ? "https" : "http"
        let url = "\(scheme)://127.0.0.1:\(port)/exa.language_server_pb.LanguageServerService/\(method)"
        var args = ["-sS", "--max-time", "3"]
        if tls {
            args.append("-k")
        } else {
            args.append("--http2-prior-knowledge")
        }
        let body = "{\"metadata\":{\"ideName\":\"antigravity\",\"extensionName\":\"antigravity\",\"locale\":\"en\",\"ideVersion\":\"unknown\"}}"
        args += ["-X", "POST", "-H", "@-", "--data-binary", body, "-w", "\n%{http_code}", url]

        let headerInput = "Content-Type: application/json\nConnect-Protocol-Version: 1\nX-Codeium-Csrf-Token: \(token)\n"
        guard let output = runCommand("/usr/bin/curl", args: args, stdinText: headerInput) else {
            return nil
        }
        guard let nl = output.lastIndex(of: "\n") else { return nil }
        let jsonPart = String(output[..<nl])
        let codePart = String(output[output.index(after: nl)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard codePart == "200",
              let data = jsonPart.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return root
    }

    private func fetchAntigravityLocal() -> AiQuotaProviderResult {
        let candidates = discoverAntigravityCandidates()
        guard !candidates.isEmpty else {
            return unavailable("antigravity", isBalance: false, message: "需打开 Antigravity 或登录账号")
        }

        for cand in candidates {
            var ports = listeningPorts(for: cand.pid)
            if cand.extPort > 0 {
                ports.removeAll { $0 == cand.extPort }
                ports.insert(cand.extPort, at: 0)
            }
            let tlsOrder = cand.isHub ? [false, true] : [true, false]
            for p in ports.prefix(5) {
                for tls in tlsOrder {
                    guard let root = callLocalAntigravityRPC(port: p, tls: tls, token: cand.token, method: "RetrieveUserQuotaSummary"),
                          let resp = root["response"] as? [String: Any],
                          let groups = resp["groups"] as? [[String: Any]],
                          let parsed = parseAntigravityGeminiSummary(groups: groups) else {
                        continue
                    }

                    // Best-effort GetUserStatus to grab logged-in email + plan for multi-account deduplication
                    var email: String? = nil
                    var plan: String? = "本地服务"
                    if let statusRoot = callLocalAntigravityRPC(port: p, tls: tls, token: cand.token, method: "GetUserStatus"),
                       let userStatus = statusRoot["userStatus"] as? [String: Any] {
                        email = (userStatus["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                        if let ps = userStatus["planStatus"] as? [String: Any],
                           let pi = ps["planInfo"] as? [String: Any],
                           let pn = pi["planName"] as? String, !pn.isEmpty {
                            plan = shortenGooglePlan(pn)
                        }
                    }

                    return AiQuotaProviderResult(
                        providerId: "antigravity",
                        accountId: email.map { "local:\($0.lowercased())" } ?? "local",
                        accountLabel: email,
                        available: true,
                        isBalanceBased: false,
                        primary: parsed.primary,
                        secondary: parsed.secondary,
                        balanceAmount: nil,
                        balanceCurrency: nil,
                        balanceTotalReference: nil,
                        planLabel: plan,
                        statusMessage: nil,
                        updatedEpoch: Date().timeIntervalSince1970,
                        updatedCredentialsJSON: nil
                    )
                }
            }
        }

        return unavailable("antigravity", isBalance: false, message: "本地服务未响应")
    }

    // MARK: - 3b. Antigravity Multi-Account OAuth Login & CodexBar One-Click Import

    func importCodexBarAntigravityAccounts() -> String {
        var found: [ImportedAntigravityAccount] = []
        var seenEmails = Set<String>()

        func appendAccount(rawToken: String, fallbackLabel: String?) {
            var jsonData = rawToken.data(using: .utf8)
            var obj: [String: Any]? = jsonData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            if obj == nil, let b64 = Data(base64Encoded: rawToken) {
                obj = try? JSONSerialization.jsonObject(with: b64) as? [String: Any]
                jsonData = b64
            }
            guard let dict = obj,
                  let refresh = (dict["refresh_token"] as? String) ?? (dict["refreshToken"] as? String),
                  !refresh.isEmpty,
                  let cleanData = jsonData,
                  let cleanJSON = String(data: cleanData, encoding: .utf8) else {
                return
            }
            let email = ((dict["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                ?? extractEmailFromJWT((dict["id_token"] as? String) ?? (dict["idToken"] as? String))
                ?? fallbackLabel
                ?? "Antigravity"
            let key = email.lowercased()
            guard !seenEmails.contains(key) else { return }
            seenEmails.insert(key)
            found.append(ImportedAntigravityAccount(
                id: UUID().uuidString,
                email: email,
                label: email,
                credentialsJSON: cleanJSON
            ))
        }

        let cfgPath = NSHomeDirectory() + "/.config/codexbar/config.json"
        if let data = try? Data(contentsOf: URL(fileURLWithPath: cfgPath)),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let providers = root["providers"] as? [[String: Any]],
           let ag = providers.first(where: { ($0["id"] as? String) == "antigravity" }),
           let tokenAccounts = ag["tokenAccounts"] as? [String: Any],
           let accounts = tokenAccounts["accounts"] as? [[String: Any]] {
            for acc in accounts {
                if let tok = acc["token"] as? String {
                    let lbl = (acc["externalIdentifier"] as? String) ?? (acc["label"] as? String)
                    appendAccount(rawToken: tok, fallbackLabel: lbl)
                }
            }
        }

        let singlePath = NSHomeDirectory() + "/.codexbar/antigravity/oauth_creds.json"
        if let raw = try? String(contentsOfFile: singlePath, encoding: .utf8) {
            appendAccount(rawToken: raw, fallbackLabel: nil)
        }

        guard let out = try? JSONEncoder().encode(found),
              let str = String(data: out, encoding: .utf8) else {
            return "[]"
        }
        return str
    }

    func startAntigravityOAuthLogin() -> String {
        func replyErr(_ msg: String) -> String {
            let r = AntigravityOAuthLoginReply(ok: false, email: nil, credentialsJSON: nil, error: msg)
            return (try? JSONEncoder().encode(r)).flatMap { String(data: $0, encoding: .utf8) } ?? "{\"ok\":false}"
        }

        guard let client = discoverAntigravityOAuthClient() else {
            return replyErr("未检测到 Antigravity 客户端，请先安装 Antigravity.app")
        }

        // Bind ephemeral local loopback server on 127.0.0.1:0
        let serverFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard serverFD >= 0 else { return replyErr("无法创建本地回调端口") }
        defer { Darwin.close(serverFD) }

        var yes: Int32 = 1
        Darwin.setsockopt(serverFD, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(serverFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else { return replyErr("本地回调绑定失败") }

        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(serverFD, $0, &addrLen)
            }
        }
        let port = Int(UInt16(bigEndian: boundAddr.sin_port))
        guard port > 0, Darwin.listen(serverFD, 4) == 0 else {
            return replyErr("无法监听本地回调端口")
        }

        let state = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let redirectURI = "http://127.0.0.1:\(port)/oauth-callback"
        let query = formURLEncoded([
            ("client_id", client.clientId),
            ("redirect_uri", redirectURI),
            ("response_type", "code"),
            ("scope", "openid https://www.googleapis.com/auth/userinfo.email https://www.googleapis.com/auth/cloud-platform"),
            ("access_type", "offline"),
            ("prompt", "consent select_account"),
            ("state", state)
        ])
        let authURL = "https://accounts.google.com/o/oauth2/v2/auth?\(query)"

        _ = runCommand("/usr/bin/open", args: [authURL])

        // Wait up to 120 seconds for browser callback
        let deadline = Date().addingTimeInterval(120)
        var authCode: String? = nil

        while Date() < deadline {
            var pfd = pollfd(fd: serverFD, events: Int16(POLLIN), revents: 0)
            let pr = Darwin.poll(&pfd, 1, 1000)
            if pr <= 0 { continue }

            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let cfd = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(serverFD, $0, &clientLen)
                }
            }
            if cfd < 0 { continue }

            var buf = [UInt8](repeating: 0, count: 8192)
            let n = Darwin.read(cfd, &buf, buf.count - 1)
            let reqText = n > 0 ? (String(bytes: buf[0..<n], encoding: .utf8) ?? "") : ""
            let firstLine = reqText.components(separatedBy: "\r\n").first ?? ""
            let parts = firstLine.split(separator: " ")
            let pathPart = parts.count >= 2 ? String(parts[1]) : "/"

            if pathPart.hasPrefix("/oauth-callback"),
               let comps = URLComponents(string: "http://127.0.0.1\(pathPart)") {
                let items = comps.queryItems ?? []
                let retState = items.first(where: { $0.name == "state" })?.value
                let code = items.first(where: { $0.name == "code" })?.value
                let errParam = items.first(where: { $0.name == "error" })?.value

                if let code, !code.isEmpty, retState == state {
                    authCode = code
                    let html = "<!doctype html><html><meta charset='utf-8'><body style='background:#111;color:#fff;font-family:-apple-system,sans-serif;display:flex;align-items:center;justify-content:center;height:100vh;margin:0'><div style='text-align:center'><h2>✅ 灵屿授权成功</h2><p style='opacity:.7'>Antigravity 账号已连接，可以关闭此标签页返回灵屿。</p></div></body></html>"
                    let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nConnection: close\r\n\r\n\(html)"
                    _ = resp.withCString { Darwin.write(cfd, $0, strlen($0)) }
                    Darwin.close(cfd)
                    break
                } else if let errParam {
                    let html = "<!doctype html><html><meta charset='utf-8'><body style='background:#111;color:#fff;font-family:-apple-system,sans-serif;display:flex;align-items:center;justify-content:center;height:100vh;margin:0'><div><h2>授权已取消 (\(errParam))</h2></div></body></html>"
                    let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nConnection: close\r\n\r\n\(html)"
                    _ = resp.withCString { Darwin.write(cfd, $0, strlen($0)) }
                    Darwin.close(cfd)
                    return replyErr("授权未完成：\(errParam)")
                }
            }

            let resp404 = "HTTP/1.1 404 Not Found\r\nConnection: close\r\n\r\n"
            _ = resp404.withCString { Darwin.write(cfd, $0, strlen($0)) }
            Darwin.close(cfd)
        }

        guard let code = authCode else {
            return replyErr("等待登录超时（120 秒）")
        }

        // Exchange authorization code for tokens
        let form = formURLEncoded([
            ("client_id", client.clientId),
            ("client_secret", client.clientSecret),
            ("code", code),
            ("redirect_uri", redirectURI),
            ("grant_type", "authorization_code")
        ])
        guard let (status, data) = httpRequest(
            url: "https://oauth2.googleapis.com/token",
            method: "POST",
            headers: ["Content-Type": "application/x-www-form-urlencoded"],
            body: form.data(using: .utf8)
        ), status == 200,
           let tokenJSON = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let accessToken = tokenJSON["access_token"] as? String, !accessToken.isEmpty else {
            return replyErr("交换 Google 令牌失败")
        }

        let refreshToken = (tokenJSON["refresh_token"] as? String) ?? ""
        let idToken = tokenJSON["id_token"] as? String
        let expiresIn = numberDouble(tokenJSON["expires_in"]) ?? 3600
        let expiryMs = (Date().timeIntervalSince1970 + expiresIn) * 1000.0

        var email = extractEmailFromJWT(idToken)
        if email == nil,
           let (ust, udata) = httpRequest(
               url: "https://www.googleapis.com/oauth2/v2/userinfo",
               method: "GET",
               headers: ["Authorization": "Bearer \(accessToken)"]
           ), ust == 200,
           let ujson = try? JSONSerialization.jsonObject(with: udata) as? [String: Any],
           let e = ujson["email"] as? String, !e.isEmpty {
            email = e
        }

        var credDict: [String: Any] = [
            "access_token": accessToken,
            "refresh_token": refreshToken,
            "expiry_date": expiryMs,
            "client_id": client.clientId,
            "client_secret": client.clientSecret
        ]
        if let idToken { credDict["id_token"] = idToken }
        if let email { credDict["email"] = email }

        guard let credData = try? JSONSerialization.data(withJSONObject: credDict),
              let credStr = String(data: credData, encoding: .utf8) else {
            return replyErr("序列化凭据失败")
        }

        let okReply = AntigravityOAuthLoginReply(ok: true, email: email ?? "Google 账号", credentialsJSON: credStr, error: nil)
        return (try? JSONEncoder().encode(okReply)).flatMap { String(data: $0, encoding: .utf8) } ?? "{\"ok\":false}"
    }

    private func discoverAntigravityOAuthClient() -> (clientId: String, clientSecret: String)? {
        cacheLock.lock()
        if let cached = cachedAntigravityClient {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        // 1. Try installed Antigravity.app binaries (works completely independently of CodexBar)
        let appRoots = ["/Applications/Antigravity.app", NSHomeDirectory() + "/Applications/Antigravity.app"]
        let relPaths = [
            "Contents/Resources/bin/language_server",
            "Contents/Resources/bin/language_server_macos",
            "Contents/Resources/app/extensions/antigravity/bin/language_server_macos_arm",
            "Contents/Resources/app/extensions/antigravity/bin/language_server_macos_x64",
            "Contents/Resources/app/out/main.js"
        ]
        for root in appRoots {
            for rel in relPaths {
                let path = (root as NSString).appendingPathComponent(rel)
                guard FileManager.default.fileExists(atPath: path),
                      let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: [.mappedIfSafe]) else { continue }
                if let pair = extractConsumerOAuthClient(from: data) {
                    cacheLock.lock()
                    cachedAntigravityClient = pair
                    cacheLock.unlock()
                    return pair
                }
            }
        }

        // 2. Fallback: existing local Antigravity OAuth file if present
        let fallbackPath = NSHomeDirectory() + "/.codexbar/antigravity/oauth_creds.json"
        if let data = try? Data(contentsOf: URL(fileURLWithPath: fallbackPath)),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let cid = dict["client_id"] as? String, !cid.isEmpty,
           let csec = dict["client_secret"] as? String, !csec.isEmpty {
            let pair = (cid, csec)
            cacheLock.lock()
            cachedAntigravityClient = pair
            cacheLock.unlock()
            return pair
        }

        return nil
    }

    /// Reads the paired consumer ClientID/ClientSecret from the installed Antigravity Mach-O binary.
    private func extractConsumerOAuthClient(from data: Data) -> (clientId: String, clientSecret: String)? {
        func word(_ offset: Int) -> UInt32 {
            data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self).littleEndian }
        }
        guard data.count >= 32, word(0) == 0xFEED_FACF,
              [0x0100_000C, 0x0100_0007].contains(word(4)),
              Int(word(20)) <= data.count - 32 else { return nil }

        let commandsEnd = 32 + Int(word(20))
        var command = 32
        var firstClient: (String, String)? = nil

        for _ in 0..<min(word(16), 4096) {
            guard command <= commandsEnd - 8 else { break }
            let size = Int(word(command + 4))
            guard size >= 8, size <= commandsEnd - command else { break }
            defer { command += size }

            guard word(command) == 0x19, size >= 72,
                  data[command + 8..<command + 24].starts(with: Data("__TEXT\0".utf8)),
                  word(command + 24) & 4095 == 0,
                  word(command + 40) == 0, word(command + 44) == 0, word(command + 52) == 0,
                  Int(word(command + 48)) <= data.count else { continue }

            let textEnd = Int(word(command + 48))
            let sections = Int(word(command + 64))
            guard sections <= (size - 72) / 80 else { continue }

            for sIdx in 0..<sections {
                let sec = command + 72 + sIdx * 80
                guard data[sec..<sec + 16].starts(with: Data("__text\0".utf8)),
                      word(sec + 44) == 0 else { continue }
                let start = Int(word(sec + 48))
                let length = Int(word(sec + 40))
                guard start >= commandsEnd, start <= textEnd, length <= textEnd - start else { continue }

                func checkPair(idAddr: Int, idLen: Int, secAddr: Int, secLen: Int) -> (String, String)? {
                    guard (30...256).contains(idLen), secLen == 35,
                          idAddr >= commandsEnd, idAddr <= textEnd - idLen,
                          secAddr >= commandsEnd, secAddr <= textEnd - secLen,
                          let cid = String(data: data[idAddr..<idAddr + idLen], encoding: .ascii),
                          let csec = String(data: data[secAddr..<secAddr + secLen], encoding: .ascii),
                          cid.hasSuffix(".apps.googleusercontent.com"),
                          csec.hasPrefix("GOCSPX-") else { return nil }
                    if cid == Self.antigravityConsumerClientID { return (cid, csec) }
                    if firstClient == nil { firstClient = (cid, csec) }
                    return nil
                }

                let isIntel = word(4) == 0x0100_0007
                if isIntel {
                    let marker = Data([0x48, 0xC7, 0x40, 0x08])
                    var search = start..<(start + length)
                    while let match = data.range(of: marker, in: search) {
                        search = match.upperBound..<search.upperBound
                        let rec = match.lowerBound
                        guard rec >= start, rec <= start + length - 37 else { continue }
                        func intelRef(_ off: Int) -> Int? {
                            guard word(off) & 0x00FF_FFFF == 0x000D_8D48 else { return nil }
                            return off + 7 + Int(Int32(bitPattern: word(off + 3)))
                        }
                        guard let idA = intelRef(rec + 8),
                              let secA = intelRef(rec + 26),
                              data[rec + 15..<rec + 22] == Data([0x48, 0x89, 0x08, 0x48, 0xC7, 0x40, 0x18]),
                              word(rec + 33) == 0x1048_8948 else { continue }
                        if let m = checkPair(idAddr: idA, idLen: Int(word(rec + 4)), secAddr: secA, secLen: Int(word(rec + 22))) {
                            return m
                        }
                    }
                } else {
                    func decodeARM64(_ off: Int) -> (addr: Int, len: Int, rn: UInt32, imm7: Int)? {
                        let page = word(off), add = word(off + 4), count = word(off + 8), store = word(off + 12)
                        guard (page & 0x9F00_0000) == 0x9000_0000 else { return nil }
                        let rt1 = page & 0x1F
                        guard (add & 0xFFC0_0000) == 0x9100_0000, (add & 0x1F) == rt1, ((add >> 5) & 0x1F) == rt1 else { return nil }
                        guard (count & 0xFFE0_0000) == 0xD280_0000 else { return nil }
                        let rt2 = count & 0x1F
                        guard (store & 0xFFC0_0000) == 0xA900_0000, (store & 0x1F) == rt1, ((store >> 10) & 0x1F) == rt2 else { return nil }
                        let rn = (store >> 5) & 0x1F
                        let rawImm7 = Int((store >> 15) & 0x7F)
                        let imm7 = (rawImm7 & 0x40) != 0 ? (rawImm7 - 0x80) : rawImm7
                        let immediate = ((page >> 5) & 0x7FFFF) << 2 | ((page >> 29) & 3)
                        let pages = Int(Int32(bitPattern: immediate << 11) >> 11)
                        let addr = (off & ~4095) + pages * 4096 + Int((add >> 10) & 4095)
                        let len = Int((count >> 5) & 0xFFFF)
                        return (addr, len, rn, imm7)
                    }
                    let aligned = (start + 3) & ~3
                    let scanEnd = start + length - 8
                    var off = aligned + 24
                    while off < scanEnd {
                        if (word(off) & 0xFFFF_FFE0) == 0xD280_0460 {
                            let rec = off - 24
                            if let idS = decodeARM64(rec), let secS = decodeARM64(rec + 16),
                               idS.rn == secS.rn, secS.imm7 == idS.imm7 + 2,
                               let m = checkPair(idAddr: idS.addr, idLen: idS.len, secAddr: secS.addr, secLen: secS.len) {
                                return m
                            }
                        }
                        off += 4
                    }
                }
            }
        }
        return firstClient
    }

    // MARK: - 4. Gemini Web App (gemini.google.com/usage via Browser Cookies or Manual Cookie)

    private struct ChromiumBrowserDef {
        let name: String
        let baseDir: String
        let keychainService: String
        let keychainAccount: String
    }

    private func fetchGeminiWeb(manualCookie: String?) -> AiQuotaProviderResult {
        // 1. Try manual Cookie header if user pasted one in Settings
        if let manual = manualCookie?.trimmingCharacters(in: .whitespacesAndNewlines), !manual.isEmpty {
            let cleaned = manual.hasPrefix("Cookie:") ? String(manual.dropFirst(7)).trimmingCharacters(in: .whitespaces) : manual
            let res = queryGeminiWeb(cookieHeader: cleaned, sourceLabel: "手动 Cookie")
            if res.available { return res }
            return res
        }

        // 2. Auto-detect signed-in Chromium browser cookies (Edge / Chrome / Arc / Brave / Vivaldi / Chromium)
        let sessions = readChromiumGoogleCookieHeaders()
        guard !sessions.isEmpty else {
            return unavailable("gemini_web", isBalance: false, message: "请在浏览器登录 gemini.google.com 或粘贴 Cookie")
        }

        var lastError = "未检测到有效 Gemini 登录"
        for sess in sessions {
            let res = queryGeminiWeb(cookieHeader: sess.cookieHeader, sourceLabel: sess.browserName)
            if res.available { return res }
            if let msg = res.statusMessage, !msg.isEmpty {
                lastError = msg
            }
        }
        return unavailable("gemini_web", isBalance: false, message: lastError)
    }

    private func queryGeminiWeb(cookieHeader: String, sourceLabel: String) -> AiQuotaProviderResult {
        let signature = "2/5lDNmBrHIZkSoin7wYb4bP/STTnKMgWgTsrorauoKeg="
        let variables = "{\"g1Request\":{\"entrypoints\":[\"GEMINI_USAGE_SETTINGS_UPGRADE_BANNER\"]},\"workspaceRequest\":{\"recommendationsForSurfaceRequests\":[]},\"includeUsageLimits\":true}"
        guard let sigEnc = urlQueryEncode(signature),
              let varEnc = urlQueryEncode(variables) else {
            return unavailable("gemini_web", isBalance: false, message: "请求编码失败")
        }

        for prefix in ["", "/u/1", "/u/2", "/u/3"] {
            let url = "https://gemini.google.com\(prefix)/_/BardChatUi/graphql/schemas/GEMINI_WEB_GRAPHQL/executeQuery?query_signature=\(sigEnc)&variables=\(varEnc)"
            let headers = [
                "Cookie": cookieHeader,
                "Referer": "https://gemini.google.com/usage",
                "Origin": "https://gemini.google.com",
                "Accept": "*/*",
                "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36"
            ]
            guard let (status, respHeaders, data) = httpRequestNoRedirect(url: url, method: "GET", headers: headers) else {
                return unavailable("gemini_web", isBalance: false, message: "网络不可达")
            }

            if (300...399).contains(status) {
                let loc = (respHeaders["location"] ?? "").lowercased()
                if loc.contains("google.com/sorry") {
                    return unavailable("gemini_web", isBalance: false, message: "需在浏览器打开 gemini.google.com/usage 验证")
                }
                if loc.contains("accounts.google.com") {
                    break
                }
            }
            if status == 401 || status == 403 { break }
            if status == 429 { return unavailable("gemini_web", isBalance: false, message: "请求频繁，稍后重试") }
            guard status == 200, var text = String(data: data, encoding: .utf8) else { continue }

            let trimmedStart = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedStart.hasPrefix("<") { break } // HTML login page

            // Strip Google XSSI prefix ")]}'"
            if trimmedStart.hasPrefix(")]}'") {
                text = String(trimmedStart.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                text = trimmedStart
            }

            guard let jsonData = text.data(using: .utf8),
                  let results = try? JSONSerialization.jsonObject(with: jsonData) as? [[String: Any]] else {
                continue
            }

            var usageObj: [String: Any]? = nil
            var sawDenied = false
            var sawNullViewer = false

            for entry in results {
                guard let dataField = entry["data"] as? [String: Any] else { continue }
                if dataField["viewer"] is NSNull {
                    sawNullViewer = true
                    continue
                }
                guard let viewer = dataField["viewer"] as? [String: Any] else { continue }
                if let limits = viewer["if_can_see_usage_limits"] as? [String: Any],
                   let rpcs = limits["rpcs"] as? [String: Any],
                   let info = rpcs["getUsageInfo"] as? [String: Any] {
                    usageObj = info
                    break
                }
                if let rpcs = viewer["rpcs"] as? [String: Any],
                   let info = rpcs["getUsageInfo"] as? [String: Any] {
                    usageObj = info
                    break
                }
                if viewer["if_can_see_usage_limits"] is NSNull {
                    sawDenied = true
                }
            }

            if let usage = usageObj, let pools = usage["pools"] as? [[String: Any]] {
                var fiveHour: AiQuotaWindowResult?
                var weekly: AiQuotaWindowResult?

                for pool in pools {
                    let poolType = (pool["poolType"] as? String) ?? ""
                    guard let usedFrac = numberDouble(pool["percentageUsed"]), usedFrac >= 0 else { continue }
                    let remPct = max(0, min(100, (1.0 - usedFrac) * 100.0))
                    let gxu = pool["gxu"] as? [String: Any]
                    let resetEpoch = parseIsoEpoch(gxu?["windowRefreshesAt"] as? String)

                    if poolType == "GXU_FIVE_HOURLY" {
                        fiveHour = AiQuotaWindowResult(label: "5小时", remainingPercent: remPct, resetEpoch: resetEpoch, resetText: nil)
                    } else if poolType == "GXU_WEEKLY" {
                        weekly = AiQuotaWindowResult(label: "7天", remainingPercent: remPct, resetEpoch: resetEpoch, resetText: nil)
                    }
                }

                if let primary = fiveHour ?? weekly {
                    let tier = (usage["subscriptionTier"] as? String) ?? ""
                    let plan: String
                    if tier == "TIER1" { plan = "Pro" }
                    else if tier == "TIER2" { plan = "Ultra" }
                    else { plan = "网页端" }

                    return AiQuotaProviderResult(
                        providerId: "gemini_web",
                        accountId: nil,
                        accountLabel: nil,
                        available: true,
                        isBalanceBased: false,
                        primary: primary,
                        secondary: fiveHour != nil ? weekly : nil,
                        balanceAmount: nil,
                        balanceCurrency: nil,
                        balanceTotalReference: nil,
                        planLabel: plan,
                        statusMessage: nil,
                        updatedEpoch: Date().timeIntervalSince1970,
                        updatedCredentialsJSON: nil
                    )
                }
            }

            if sawNullViewer { break }
            if sawDenied { continue }
        }

        return unavailable("gemini_web", isBalance: false, message: "\(sourceLabel) 未检测到 Gemini 额度页权限")
    }

    private func readChromiumGoogleCookieHeaders() -> [(browserName: String, cookieHeader: String)] {
        let appSupport = NSHomeDirectory() + "/Library/Application Support"
        let browsers: [ChromiumBrowserDef] = [
            ChromiumBrowserDef(name: "Edge", baseDir: appSupport + "/Microsoft Edge", keychainService: "Microsoft Edge Safe Storage", keychainAccount: "Microsoft Edge"),
            ChromiumBrowserDef(name: "Chrome", baseDir: appSupport + "/Google/Chrome", keychainService: "Chrome Safe Storage", keychainAccount: "Chrome"),
            ChromiumBrowserDef(name: "Arc", baseDir: appSupport + "/Arc/User Data", keychainService: "Arc Safe Storage", keychainAccount: "Arc"),
            ChromiumBrowserDef(name: "Brave", baseDir: appSupport + "/BraveSoftware/Brave-Browser", keychainService: "Brave Safe Storage", keychainAccount: "Brave"),
            ChromiumBrowserDef(name: "Vivaldi", baseDir: appSupport + "/Vivaldi", keychainService: "Vivaldi Safe Storage", keychainAccount: "Vivaldi"),
            ChromiumBrowserDef(name: "Chromium", baseDir: appSupport + "/Chromium", keychainService: "Chromium Safe Storage", keychainAccount: "Chromium")
        ]

        struct CandidateProfile {
            let browser: ChromiumBrowserDef
            let cookiesPath: String
            let mtime: Date
        }

        let fm = FileManager.default
        var candidates: [CandidateProfile] = []
        for b in browsers {
            guard let entries = try? fm.contentsOfDirectory(atPath: b.baseDir) else { continue }
            for entry in entries where entry == "Default" || entry.hasPrefix("Profile ") {
                for rel in ["\(entry)/Network/Cookies", "\(entry)/Cookies"] {
                    let cPath = (b.baseDir as NSString).appendingPathComponent(rel)
                    guard let attrs = try? fm.attributesOfItem(atPath: cPath),
                          let mtime = attrs[.modificationDate] as? Date else { continue }
                    candidates.append(CandidateProfile(browser: b, cookiesPath: cPath, mtime: mtime))
                }
            }
        }
        candidates.sort { $0.mtime > $1.mtime }

        var results: [(String, String)] = []
        for cand in candidates.prefix(5) {
            if let header = extractGoogleCookiesFromSQLite(cookiesPath: cand.cookiesPath, browser: cand.browser) {
                results.append((cand.browser.name, header))
            }
        }
        return results
    }

    private func extractGoogleCookiesFromSQLite(cookiesPath: String, browser: ChromiumBrowserDef) -> String? {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("lingyu_ck_\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        } catch {
            return nil
        }
        defer { try? fm.removeItem(at: tempDir) }

        let dstDB = tempDir.appendingPathComponent("Cookies")
        do {
            try fm.copyItem(atPath: cookiesPath, toPath: dstDB.path)
            for suffix in ["-wal", "-shm"] {
                let srcExtra = cookiesPath + suffix
                if fm.fileExists(atPath: srcExtra) {
                    try? fm.copyItem(atPath: srcExtra, toPath: dstDB.path + suffix)
                }
            }
        } catch {
            return nil
        }

        var db: OpaquePointer?
        // Open disposable copy read-write so SQLite can cleanly replay WAL sidecars (-wal/-shm)
        guard sqlite3_open_v2(dstDB.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }

        // Read DB version (Chromium >= 24 prepends 32-byte SHA-256 host_key digest to decrypted value)
        var dbVersion = 0
        var verStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT value FROM meta WHERE key = 'version' LIMIT 1", -1, &verStmt, nil) == SQLITE_OK {
            if sqlite3_step(verStmt) == SQLITE_ROW, let cStr = sqlite3_column_text(verStmt, 0) {
                dbVersion = Int(String(cString: cStr)) ?? 0
            }
        }
        sqlite3_finalize(verStmt)

        struct RawCookie {
            let host: String
            let name: String
            let plainValue: String
            let encrypted: Data
        }

        var rawCookies: [RawCookie] = []
        let sql = "SELECT host_key, name, value, encrypted_value FROM cookies WHERE host_key IN ('.google.com', 'google.com', 'gemini.google.com', '.gemini.google.com')"
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                let host = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
                let name = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
                let plain = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
                let blobLen = Int(sqlite3_column_bytes(stmt, 3))
                let encData: Data
                if blobLen > 0, let ptr = sqlite3_column_blob(stmt, 3) {
                    encData = Data(bytes: ptr, count: blobLen)
                } else {
                    encData = Data()
                }
                if !name.isEmpty {
                    rawCookies.append(RawCookie(host: host, name: name, plainValue: plain, encrypted: encData))
                }
            }
        }
        sqlite3_finalize(stmt)

        // Only access Keychain if this browser profile actually has Google auth cookies!
        let hasAuthCookie = rawCookies.contains { $0.name == "__Secure-1PSID" || $0.name == "SID" }
        guard hasAuthCookie else { return nil }

        guard let aesKey = deriveChromiumAESKey(for: browser) else { return nil }

        // Prefer gemini.google.com cookies over .google.com on name collisions
        let sorted = rawCookies.sorted { lhs, rhs in
            let lSpec = lhs.host.contains("gemini") ? 1 : 0
            let rSpec = rhs.host.contains("gemini") ? 1 : 0
            return lSpec < rSpec
        }

        var cookieMap: [String: String] = [:]
        for rc in sorted {
            let val: String?
            if !rc.plainValue.isEmpty {
                val = rc.plainValue
            } else if rc.encrypted.count > 3 {
                val = decryptChromiumCookieV10(rc.encrypted, key: aesKey, stripDomainHash: dbVersion >= 24)
            } else {
                val = nil
            }
            if let v = val, !v.isEmpty, !v.contains("\n"), !v.contains("\r") {
                cookieMap[rc.name] = v
            }
        }

        guard cookieMap["__Secure-1PSID"] != nil || cookieMap["SID"] != nil else { return nil }
        return cookieMap.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
    }

    private func deriveChromiumAESKey(for browser: ChromiumBrowserDef) -> Data? {
        cacheLock.lock()
        if let deniedUntil = browserDeniedUntil[browser.keychainService], Date() < deniedUntil {
            cacheLock.unlock()
            return nil
        }
        var password = browserPasswordCache[browser.keychainService]
        cacheLock.unlock()

        if password == nil {
            // Prefer /usr/bin/security (Apple-signed binary so user's "Always Allow" survives LingYu updates,
            // and works reliably even when invoked from a background XPC service).
            if let out = runCommand("/usr/bin/security", args: [
                "find-generic-password",
                "-s", browser.keychainService,
                "-a", browser.keychainAccount,
                "-w"
            ]) {
                let pw = out.trimmingCharacters(in: .whitespacesAndNewlines)
                if !pw.isEmpty {
                    password = pw
                    cacheLock.lock()
                    browserPasswordCache[browser.keychainService] = pw
                    cacheLock.unlock()
                }
            }
            if password == nil {
                let query: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: browser.keychainService,
                    kSecAttrAccount as String: browser.keychainAccount,
                    kSecReturnData as String: true,
                    kSecMatchLimit as String: kSecMatchLimitOne
                ]
                var item: CFTypeRef?
                let status = SecItemCopyMatching(query as CFDictionary, &item)
                if status == errSecSuccess, let data = item as? Data, let pw = String(data: data, encoding: .utf8), !pw.isEmpty {
                    password = pw
                    cacheLock.lock()
                    browserPasswordCache[browser.keychainService] = pw
                    cacheLock.unlock()
                } else {
                    cacheLock.lock()
                    browserDeniedUntil[browser.keychainService] = Date().addingTimeInterval(600)
                    cacheLock.unlock()
                    return nil
                }
            }
        }

        guard let pw = password, let pwData = pw.data(using: .utf8) else { return nil }
        let salt = Array("saltysalt".utf8)
        var derived = [UInt8](repeating: 0, count: 16)
        let rc = pwData.withUnsafeBytes { pwPtr -> Int32 in
            guard let base = pwPtr.baseAddress?.assumingMemoryBound(to: Int8.self) else { return -1 }
            return CCKeyDerivationPBKDF(
                CCPBKDFAlgorithm(kCCPBKDF2),
                base,
                pwData.count,
                salt,
                salt.count,
                CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1),
                1003,
                &derived,
                derived.count
            )
        }
        guard rc == kCCSuccess else { return nil }
        return Data(derived)
    }

    private func decryptChromiumCookieV10(_ blob: Data, key: Data, stripDomainHash: Bool) -> String? {
        guard blob.count > 3,
              blob[0] == UInt8(ascii: "v"),
              blob[1] == UInt8(ascii: "1"),
              (blob[2] == UInt8(ascii: "0") || blob[2] == UInt8(ascii: "1")) else {
            return nil
        }
        let ciphertext = blob.subdata(in: 3..<blob.count)
        guard !ciphertext.isEmpty else { return nil }

        let iv = [UInt8](repeating: 0x20, count: kCCBlockSizeAES128)
        var outBuf = [UInt8](repeating: 0, count: ciphertext.count + kCCBlockSizeAES128)
        var outLen: Int = 0

        let status = key.withUnsafeBytes { keyPtr in
            ciphertext.withUnsafeBytes { ctPtr in
                CCCrypt(
                    CCOperation(kCCDecrypt),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCOptions(kCCOptionPKCS7Padding),
                    keyPtr.baseAddress,
                    key.count,
                    iv,
                    ctPtr.baseAddress,
                    ciphertext.count,
                    &outBuf,
                    outBuf.count,
                    &outLen
                )
            }
        }
        guard status == kCCSuccess, outLen > 0 else { return nil }
        let plainData = Data(outBuf[0..<outLen])

        if stripDomainHash && plainData.count > 32 {
            let sliced = plainData.subdata(in: 32..<plainData.count)
            if let str = String(data: sliced, encoding: .utf8) {
                return str
            }
        }
        return String(data: plainData, encoding: .utf8)
    }

    // MARK: - 5. Gemini CLI (Local OAuth Credentials)

    private func fetchGeminiCli() -> AiQuotaProviderResult {
        let credsPath = NSHomeDirectory() + "/.gemini/oauth_creds.json"
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: credsPath)),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = root["access_token"] as? String, !token.isEmpty else {
            return unavailable("gemini", isBalance: false, message: "未检测到 Gemini CLI 登录")
        }

        let headers = [
            "Authorization": "Bearer \(token)",
            "Content-Type": "application/json",
            "Accept": "application/json"
        ]
        guard let (status, respData) = httpRequest(
            url: "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuota",
            method: "POST",
            headers: headers,
            body: Data("{}".utf8)
        ) else {
            return unavailable("gemini", isBalance: false, message: "网络不可达")
        }
        if status == 401 || status == 403 {
            return unavailable("gemini", isBalance: false, message: "令牌已过期，运行 gemini 续期")
        }
        guard status == 200,
              let json = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
              let buckets = json["buckets"] as? [[String: Any]], !buckets.isEmpty else {
            return unavailable("gemini", isBalance: false, message: "HTTP \(status)")
        }

        var minPct = 100.0
        var minReset: Double?
        var maxPct = 0.0
        var maxReset: Double?

        for b in buckets {
            let frac = numberDouble(b["remainingFraction"]) ?? 1.0
            let pct = max(0, min(100, frac * 100.0))
            let reset = parseIsoEpoch(b["resetTime"] as? String)
            if pct <= minPct {
                minPct = pct
                minReset = reset
            }
            if pct >= maxPct {
                maxPct = pct
                maxReset = reset
            }
        }

        let primary = AiQuotaWindowResult(label: "主力模型", remainingPercent: minPct, resetEpoch: minReset, resetText: nil)
        let secondary = buckets.count > 1
            ? AiQuotaWindowResult(label: "轻量模型", remainingPercent: maxPct, resetEpoch: maxReset, resetText: nil)
            : nil

        return AiQuotaProviderResult(
            providerId: "gemini",
            accountId: nil,
            accountLabel: nil,
            available: true,
            isBalanceBased: false,
            primary: primary,
            secondary: secondary,
            balanceAmount: nil,
            balanceCurrency: nil,
            balanceTotalReference: nil,
            planLabel: "Gemini CLI",
            statusMessage: nil,
            updatedEpoch: Date().timeIntervalSince1970,
            updatedCredentialsJSON: nil
        )
    }

    // MARK: - 6. DeepSeek (Official Balance API)

    private func fetchDeepSeek(apiKey: String?, budgetRef: Double) -> AiQuotaProviderResult {
        let key = (apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? ProcessInfo.processInfo.environment["DEEPSEEK_API_KEY"]
        guard let token = key, !token.isEmpty else {
            return unavailable("deepseek", isBalance: true, message: "请在设置填写 API Key")
        }

        let headers = [
            "Authorization": "Bearer \(token)",
            "Accept": "application/json"
        ]
        guard let (status, data) = httpRequest(url: "https://api.deepseek.com/user/balance", method: "GET", headers: headers) else {
            return unavailable("deepseek", isBalance: true, message: "网络不可达")
        }
        if status == 401 || status == 403 {
            return unavailable("deepseek", isBalance: true, message: "API Key 无效")
        }
        guard status == 200,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let infos = root["balance_infos"] as? [[String: Any]], !infos.isEmpty else {
            return unavailable("deepseek", isBalance: true, message: "HTTP \(status)")
        }

        let chosen = infos.first(where: { ($0["currency"] as? String) == "CNY" }) ?? infos[0]
        let currency = (chosen["currency"] as? String) ?? "CNY"
        let totalBal = numberDouble(chosen["total_balance"]) ?? 0
        let ref = max(1.0, budgetRef)
        let pct = max(0, min(100, (totalBal / ref) * 100.0))
        let isAvail = (root["is_available"] as? Bool) ?? (totalBal > 0)

        return AiQuotaProviderResult(
            providerId: "deepseek",
            accountId: nil,
            accountLabel: nil,
            available: true,
            isBalanceBased: true,
            primary: AiQuotaWindowResult(
                label: "账户余额",
                remainingPercent: pct,
                resetEpoch: nil,
                resetText: isAvail ? "余额可用" : "余额不足"
            ),
            secondary: nil,
            balanceAmount: totalBal,
            balanceCurrency: currency,
            balanceTotalReference: ref,
            planLabel: currency,
            statusMessage: nil,
            updatedEpoch: Date().timeIntervalSince1970,
            updatedCredentialsJSON: nil
        )
    }

    // MARK: - 7. Zhipu GLM / Z.ai (Coding Plan Quota Monitor)

    private func fetchGlm(apiKey: String?, region: String) -> AiQuotaProviderResult {
        let key = (apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? ProcessInfo.processInfo.environment["ZHIPU_API_KEY"]
            ?? ProcessInfo.processInfo.environment["ZAI_API_KEY"]
        guard let token = key, !token.isEmpty else {
            return unavailable("glm", isBalance: false, message: "请在设置填写智谱 API Key")
        }

        let url = (region == "global")
            ? "https://api.z.ai/api/monitor/usage/quota/limit"
            : "https://open.bigmodel.cn/api/monitor/usage/quota/limit"
        let headers = [
            "Authorization": token,
            "Accept": "application/json"
        ]
        guard let (status, data) = httpRequest(url: url, method: "GET", headers: headers) else {
            return unavailable("glm", isBalance: false, message: "网络不可达")
        }
        if status == 401 || status == 403 {
            return unavailable("glm", isBalance: false, message: "API Key 无效或未开通 Coding Plan")
        }
        guard status == 200,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = root["data"] as? [String: Any],
              let limits = payload["limits"] as? [[String: Any]], !limits.isEmpty else {
            return unavailable("glm", isBalance: false, message: "HTTP \(status)")
        }

        var tokenWin: AiQuotaWindowResult?
        var secondaryWin: AiQuotaWindowResult?

        for lim in limits {
            let typeStr = (lim["type"] as? String) ?? ""
            let usedPct = numberDouble(lim["percentage"]) ?? 0
            let remPct = max(0, min(100, 100.0 - usedPct))
            var resetEpoch = numberDouble(lim["nextResetTime"])
            if let r = resetEpoch, r > 1e12 { resetEpoch = r / 1000.0 }
            if typeStr == "TOKENS_LIMIT" {
                tokenWin = AiQuotaWindowResult(label: "5小时", remainingPercent: remPct, resetEpoch: resetEpoch, resetText: nil)
            } else {
                secondaryWin = AiQuotaWindowResult(label: "MCP/工具", remainingPercent: remPct, resetEpoch: resetEpoch, resetText: nil)
            }
        }

        guard tokenWin != nil || secondaryWin != nil else {
            return unavailable("glm", isBalance: false, message: "暂无套餐额度数据")
        }

        return AiQuotaProviderResult(
            providerId: "glm",
            accountId: nil,
            accountLabel: nil,
            available: true,
            isBalanceBased: false,
            primary: tokenWin ?? secondaryWin,
            secondary: tokenWin != nil ? secondaryWin : nil,
            balanceAmount: nil,
            balanceCurrency: nil,
            balanceTotalReference: nil,
            planLabel: region == "global" ? "Z.ai" : "智谱 Coding",
            statusMessage: nil,
            updatedEpoch: Date().timeIntervalSince1970,
            updatedCredentialsJSON: nil
        )
    }

    // MARK: - 8. Kimi / Moonshot (Official Balance API)

    private func fetchKimi(apiKey: String?, region: String, budgetRef: Double) -> AiQuotaProviderResult {
        let key = (apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? ProcessInfo.processInfo.environment["MOONSHOT_API_KEY"]
            ?? ProcessInfo.processInfo.environment["KIMI_API_KEY"]
        guard let token = key, !token.isEmpty else {
            return unavailable("kimi", isBalance: true, message: "请在设置填写 Moonshot API Key")
        }

        let host = (region == "global") ? "https://api.moonshot.ai" : "https://api.moonshot.cn"
        let headers = [
            "Authorization": "Bearer \(token)",
            "Accept": "application/json"
        ]
        guard let (status, data) = httpRequest(url: "\(host)/v1/users/me/balance", method: "GET", headers: headers) else {
            return unavailable("kimi", isBalance: true, message: "网络不可达")
        }
        if status == 401 || status == 403 {
            return unavailable("kimi", isBalance: true, message: "API Key 无效")
        }
        guard status == 200,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = root["data"] as? [String: Any],
              let avail = numberDouble(payload["available_balance"]) else {
            return unavailable("kimi", isBalance: true, message: "HTTP \(status)")
        }

        let currency = (region == "global") ? "USD" : "CNY"
        let ref = max(1.0, budgetRef)
        let pct = max(0, min(100, (avail / ref) * 100.0))

        return AiQuotaProviderResult(
            providerId: "kimi",
            accountId: nil,
            accountLabel: nil,
            available: true,
            isBalanceBased: true,
            primary: AiQuotaWindowResult(
                label: "可用余额",
                remainingPercent: pct,
                resetEpoch: nil,
                resetText: avail > 0 ? "余额可用" : "余额耗尽"
            ),
            secondary: nil,
            balanceAmount: avail,
            balanceCurrency: currency,
            balanceTotalReference: ref,
            planLabel: region == "global" ? "Moonshot AI" : "月之暗面",
            statusMessage: nil,
            updatedEpoch: Date().timeIntervalSince1970,
            updatedCredentialsJSON: nil
        )
    }

    // MARK: - 9. OpenRouter (Official Credits / Key Info API)

    private func fetchOpenRouter(apiKey: String?, budgetRef: Double) -> AiQuotaProviderResult {
        let key = (apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? ProcessInfo.processInfo.environment["OPENROUTER_API_KEY"]
        guard let token = key, !token.isEmpty else {
            return unavailable("openrouter", isBalance: true, message: "请在设置填写 API Key")
        }

        let headers = [
            "Authorization": "Bearer \(token)",
            "Accept": "application/json"
        ]

        if let (status, data) = httpRequest(url: "https://openrouter.ai/api/v1/credits", method: "GET", headers: headers),
           status == 200,
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let payload = root["data"] as? [String: Any],
           let totalCredits = numberDouble(payload["total_credits"]) {
            let totalUsage = numberDouble(payload["total_usage"]) ?? 0
            let remaining = max(0, totalCredits - totalUsage)
            let ref = totalCredits > 0 ? totalCredits : max(1.0, budgetRef)
            let pct = max(0, min(100, (remaining / ref) * 100.0))
            return AiQuotaProviderResult(
                providerId: "openrouter",
                accountId: nil,
                accountLabel: nil,
                available: true,
                isBalanceBased: true,
                primary: AiQuotaWindowResult(
                    label: "剩余额度",
                    remainingPercent: pct,
                    resetEpoch: nil,
                    resetText: String(format: "已用 $%.2f", totalUsage)
                ),
                secondary: nil,
                balanceAmount: remaining,
                balanceCurrency: "USD",
                balanceTotalReference: ref,
                planLabel: "Credits",
                statusMessage: nil,
                updatedEpoch: Date().timeIntervalSince1970,
                updatedCredentialsJSON: nil
            )
        }

        guard let (status, data) = httpRequest(url: "https://openrouter.ai/api/v1/auth/key", method: "GET", headers: headers) else {
            return unavailable("openrouter", isBalance: true, message: "网络不可达")
        }
        if status == 401 || status == 403 {
            return unavailable("openrouter", isBalance: true, message: "API Key 无效")
        }
        guard status == 200,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = root["data"] as? [String: Any] else {
            return unavailable("openrouter", isBalance: true, message: "HTTP \(status)")
        }

        let usage = numberDouble(payload["usage"]) ?? 0
        let limit = numberDouble(payload["limit"])
        let remaining = limit.map { max(0, $0 - usage) } ?? max(0, budgetRef - usage)
        let ref = max(1.0, limit ?? budgetRef)
        let pct = max(0, min(100, (remaining / ref) * 100.0))

        return AiQuotaProviderResult(
            providerId: "openrouter",
            accountId: nil,
            accountLabel: nil,
            available: true,
            isBalanceBased: true,
            primary: AiQuotaWindowResult(
                label: limit != nil ? "密钥限额" : "估算余量",
                remainingPercent: pct,
                resetEpoch: nil,
                resetText: String(format: "已用 $%.2f", usage)
            ),
            secondary: nil,
            balanceAmount: remaining,
            balanceCurrency: "USD",
            balanceTotalReference: ref,
            planLabel: "API Key",
            statusMessage: nil,
            updatedEpoch: Date().timeIntervalSince1970,
            updatedCredentialsJSON: nil
        )
    }

    // MARK: - Low-Level Helpers

    private func httpRequest(url: String, method: String, headers: [String: String], body: Data? = nil) -> (Int, Data)? {
        guard let endpoint = URL(string: url) else { return nil }
        var req = URLRequest(url: endpoint)
        req.httpMethod = method
        req.timeoutInterval = 9
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }
        req.httpBody = body

        let sem = DispatchSemaphore(value: 0)
        var result: (Int, Data)?
        let task = session.dataTask(with: req) { data, resp, _ in
            if let http = resp as? HTTPURLResponse {
                result = (http.statusCode, data ?? Data())
            }
            sem.signal()
        }
        task.resume()
        _ = sem.wait(timeout: .now() + 10.5)
        return result
    }

    private func httpRequestNoRedirect(url: String, method: String, headers: [String: String], body: Data? = nil) -> (Int, [String: String], Data)? {
        guard let endpoint = URL(string: url) else { return nil }
        var req = URLRequest(url: endpoint)
        req.httpMethod = method
        req.timeoutInterval = 9
        req.httpShouldHandleCookies = false
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }
        req.httpBody = body

        let sem = DispatchSemaphore(value: 0)
        var result: (Int, [String: String], Data)?
        let task = noRedirectSession.dataTask(with: req) { data, resp, _ in
            if let http = resp as? HTTPURLResponse {
                var hdrs: [String: String] = [:]
                for (k, v) in http.allHeaderFields {
                    hdrs[String(describing: k).lowercased()] = String(describing: v)
                }
                result = (http.statusCode, hdrs, data ?? Data())
            }
            sem.signal()
        }
        task.resume()
        _ = sem.wait(timeout: .now() + 10.5)
        return result
    }

    private func runCommand(_ executable: String, args: [String], stdinText: String? = nil) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        if let inputStr = stdinText {
            let inPipe = Pipe()
            proc.standardInput = inPipe
            do {
                try proc.run()
            } catch {
                return nil
            }
            if let d = inputStr.data(using: .utf8) {
                inPipe.fileHandleForWriting.write(d)
            }
            try? inPipe.fileHandleForWriting.close()
        } else {
            do {
                try proc.run()
            } catch {
                return nil
            }
        }

        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func extractEmailFromJWT(_ jwt: String?) -> String? {
        guard let jwt else { return nil }
        let parts = jwt.components(separatedBy: ".")
        guard parts.count >= 2 else { return nil }
        var payload = parts[1]
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = payload.count % 4
        if rem > 0 { payload += String(repeating: "=", count: 4 - rem) }
        guard let data = Data(base64Encoded: payload, options: .ignoreUnknownCharacters),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let email = json["email"] as? String, !email.isEmpty else {
            return nil
        }
        return email
    }

    private func urlQueryEncode(_ s: String) -> String? {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed)
    }

    private func formURLEncoded(_ pairs: [(String, String)]) -> String {
        pairs.compactMap { k, v in
            guard let ek = urlQueryEncode(k), let ev = urlQueryEncode(v) else { return nil }
            return "\(ek)=\(ev)"
        }.joined(separator: "&")
    }

    private func regexFirstCapture(_ text: String, pattern: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = text as NSString
        guard let match = re.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges >= 2 else {
            return nil
        }
        return ns.substring(with: match.range(at: 1))
    }

    private func numberDouble(_ raw: Any?) -> Double? {
        if let d = raw as? Double { return d }
        if let i = raw as? Int { return Double(i) }
        if let n = raw as? NSNumber { return n.doubleValue }
        if let s = raw as? String, let d = Double(s.trimmingCharacters(in: .whitespaces)) { return d }
        return nil
    }

    private func parseIsoEpoch(_ raw: String?) -> Double? {
        guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: s) { return d.timeIntervalSince1970 }
        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime]
        if let d = f2.date(from: s) { return d.timeIntervalSince1970 }
        return nil
    }
}
