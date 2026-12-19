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
    let email: String?
    let label: String?
    let credentialsJSON: String
}

struct AiQuotaFetchRequestItem: Codable {
    let providerId: String
    let apiKey: String?
    let region: String? // "cn" or "global"
    let budgetReference: Double?
    let baseUrl: String?
    let antigravityAccounts: [AntigravityAccountPayload]?
    let accounts: [AntigravityAccountPayload]?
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
    var isActiveAccount: Bool? = nil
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

// MARK: - Total Billing DTOs (Today / 30 Days / All-Time)

struct AiBillingProviderBreakdown: Codable {
    let providerId: String
    let costUSD: Double
    let tokens: Int
}

struct AiBillingPeriodTotals: Codable {
    let costUSD: Double
    let tokens: Int
    let byProvider: [AiBillingProviderBreakdown]
}

struct AiBillingDailyBucket: Codable {
    let date: String // yyyy-MM-dd
    let costUSD: Double
    let tokens: Int
}

struct AiBillingSummaryResponse: Codable {
    let today: AiBillingPeriodTotals
    let last30Days: AiBillingPeriodTotals
    let allTime: AiBillingPeriodTotals
    let daily30: [AiBillingDailyBucket]
    let daily30ByProvider: [String: [AiBillingDailyBucket]]?
    let scannedEpoch: Double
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
        // Workers may still finish after timeout. Snapshot under their write lock.
        lock.lock()
        let completed = orderedBuckets
        lock.unlock()
        let flattened = completed.sorted { $0.order < $1.order }.flatMap { $0.items }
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
            return fetchClaudeAll(accounts: item.accounts ?? [])
        case "codex":
            return fetchCodexAll(accounts: item.accounts ?? [])
        case "antigravity":
            return fetchAntigravityAll(accounts: item.antigravityAccounts ?? item.accounts ?? [])
        case "gemini_web":
            return [fetchGeminiWeb(manualCookie: item.apiKey)]
        case "gemini":
            return fetchGeminiCliAll(accounts: item.accounts ?? [])
        case "deepseek":
            return [fetchDeepSeek(apiKey: item.apiKey, budgetRef: item.budgetReference ?? 100)]
        case "glm":
            return [fetchGlm(apiKey: item.apiKey, region: item.region ?? "cn")]
        case "kimi":
            return [fetchKimi(apiKey: item.apiKey, region: item.region ?? "cn", budgetRef: item.budgetReference ?? 100)]
        case "minimax":
            return [fetchMiniMax(apiKey: item.apiKey, region: item.region ?? "cn")]
        case "qwen":
            return [fetchQwen(apiKey: item.apiKey, region: item.region ?? "cn")]
        case "siliconflow":
            return [fetchSiliconFlow(apiKey: item.apiKey, region: item.region ?? "cn", budgetRef: item.budgetReference ?? 100)]
        case "doubao":
            return [fetchDoubao(apiKey: item.apiKey, budgetRef: item.budgetReference ?? 100)]
        case "copilot":
            return fetchCopilotAll(accounts: item.accounts ?? [], manualKey: item.apiKey)
        case "cursor":
            return fetchCursorAll(accounts: item.accounts ?? [], manualCookie: item.apiKey)
        case "openrouter":
            return [fetchOpenRouter(apiKey: item.apiKey, budgetRef: item.budgetReference ?? 20)]
        case "custom_relay":
            return [fetchCustomRelay(apiKey: item.apiKey, baseUrl: item.baseUrl, budgetRef: item.budgetReference ?? 50)]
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

    // MARK: - 1. Claude (Anthropic OAuth Usage · Multi-Account + Auto-Refresh)

    private static let claudeOAuthClientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
    private static let claudeOAuthRedirectURI = "https://console.anthropic.com/oauth/code/callback"
    private static let codexOAuthClientID = "app_EMoamEEZ73f0CkXaXp7hrann"

    private func readClaudeRawCredentials() -> String? {
        if let raw = runCommand("/usr/bin/security", args: ["find-generic-password", "-s", "Claude Code-credentials", "-w"]),
           !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return raw.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let path = NSHomeDirectory() + "/.claude/.credentials.json"
        if let raw = try? String(contentsOfFile: path, encoding: .utf8),
           !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return raw.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }

    private func readClaudeToken() -> String? {
        guard let raw = readClaudeRawCredentials() else { return nil }
        return extractClaudeCredentials(from: raw)?.accessToken
    }

    private func extractClaudeCredentials(from rawStr: String) -> (accessToken: String, refreshToken: String?, email: String?, root: [String: Any])? {
        let trimmed = rawStr.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let data = trimmed.data(using: .utf8),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let oauth = root["claudeAiOauth"] as? [String: Any],
               let tok = (oauth["accessToken"] as? String) ?? (oauth["access_token"] as? String), !tok.isEmpty {
                let ref = (oauth["refreshToken"] as? String) ?? (oauth["refresh_token"] as? String)
                let email = (oauth["email"] as? String) ?? (root["email"] as? String)
                return (tok, ref, email, root)
            }
            if let tok = (root["accessToken"] as? String) ?? (root["access_token"] as? String), !tok.isEmpty {
                let ref = (root["refreshToken"] as? String) ?? (root["refresh_token"] as? String)
                let email = root["email"] as? String
                return (tok, ref, email, root)
            }
        }
        // Fallback: user pasted a raw bearer/OAuth token string directly
        if !trimmed.contains("{") && trimmed.count >= 20 {
            return (trimmed, nil, nil, ["accessToken": trimmed])
        }
        return nil
    }

    private func refreshClaudeOAuthToken(refreshToken: String) -> (accessToken: String, refreshToken: String?, expiresAtMs: Double?)? {
        let payload: [String: Any] = [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": Self.claudeOAuthClientID
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload),
              let (status, data) = httpRequest(
                url: "https://console.anthropic.com/v1/oauth/token",
                method: "POST",
                headers: ["Content-Type": "application/json", "Accept": "application/json"],
                body: body
              ),
              status == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let newAccess = json["access_token"] as? String, !newAccess.isEmpty else {
            return nil
        }
        let newRefresh = (json["refresh_token"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let expiresIn = numberDouble(json["expires_in"])
        let expiresAtMs = expiresIn.map { (Date().timeIntervalSince1970 + $0) * 1000.0 }
        return (newAccess, newRefresh, expiresAtMs)
    }

    private func fetchClaudeAll(accounts: [AntigravityAccountPayload]) -> [AiQuotaProviderResult] {
        guard !accounts.isEmpty else {
            return [fetchClaude()]
        }
        let localAccess = readClaudeToken()
        let group = DispatchGroup()
        let lock = NSLock()
        var ordered: [(Int, AiQuotaProviderResult)] = []

        for (idx, acct) in accounts.enumerated() {
            group.enter()
            queue.async { [weak self] in
                defer { group.leave() }
                guard let self else { return }
                let res = self.fetchClaudeAccount(acct, activeLocalToken: localAccess)
                lock.lock()
                ordered.append((idx, res))
                lock.unlock()
            }
        }
        _ = group.wait(timeout: .now() + 14.0)
        lock.lock()
        let completed = ordered
        lock.unlock()
        return completed.sorted { $0.0 < $1.0 }.map { $0.1 }
    }

    private func fetchClaudeAccount(_ acct: AntigravityAccountPayload, activeLocalToken: String?) -> AiQuotaProviderResult {
        let fallbackLabel = acct.label ?? "Claude"
        guard let parsed = extractClaudeCredentials(from: acct.credentialsJSON) else {
            return unavailable("claude", isBalance: false, message: "凭据格式无效", accountId: acct.id, accountLabel: fallbackLabel)
        }
        let isActive = (activeLocalToken != nil && activeLocalToken == parsed.accessToken)
        var res = fetchClaudeWithToken(
            token: parsed.accessToken,
            accountId: acct.id,
            accountLabel: acct.label ?? parsed.email,
            isActive: isActive,
            updatedCredsJSON: nil
        )
        if !res.available,
           let ref = parsed.refreshToken, !ref.isEmpty,
           let refreshed = refreshClaudeOAuthToken(refreshToken: ref) {
            var updatedRoot = parsed.root
            var oauth = (updatedRoot["claudeAiOauth"] as? [String: Any]) ?? [:]
            oauth["accessToken"] = refreshed.accessToken
            oauth["refreshToken"] = refreshed.refreshToken ?? ref
            if let exp = refreshed.expiresAtMs { oauth["expiresAt"] = exp }
            if let email = acct.label ?? parsed.email { oauth["email"] = email }
            updatedRoot["claudeAiOauth"] = oauth
            let updatedJSON = (try? JSONSerialization.data(withJSONObject: updatedRoot)).flatMap { String(data: $0, encoding: .utf8) }
            res = fetchClaudeWithToken(
                token: refreshed.accessToken,
                accountId: acct.id,
                accountLabel: acct.label ?? parsed.email,
                isActive: isActive,
                updatedCredsJSON: updatedJSON
            )
        }
        return res
    }

    private func fetchClaude() -> AiQuotaProviderResult {
        guard let token = readClaudeToken() else {
            return unavailable("claude", isBalance: false, message: "未检测到 Claude Code 登录")
        }
        return fetchClaudeWithToken(token: token, accountId: nil, accountLabel: nil, isActive: nil, updatedCredsJSON: nil)
    }

    private func fetchClaudeWithToken(
        token: String,
        accountId: String?,
        accountLabel: String?,
        isActive: Bool?,
        updatedCredsJSON: String?
    ) -> AiQuotaProviderResult {
        let headers = [
            "Authorization": "Bearer \(token)",
            "anthropic-beta": "oauth-2025-04-20",
            "User-Agent": "LingYu-Quota/1.0",
            "Accept": "application/json"
        ]
        guard let (status, data) = httpRequest(url: "https://api.anthropic.com/api/oauth/usage", method: "GET", headers: headers) else {
            return unavailable("claude", isBalance: false, message: "网络不可达", accountId: accountId, accountLabel: accountLabel)
        }
        if status == 401 || status == 403 {
            return unavailable("claude", isBalance: false, message: "令牌已过期，重新授权或打开 claude 续期", accountId: accountId, accountLabel: accountLabel)
        }
        if status == 429 {
            return unavailable("claude", isBalance: false, message: "请求限流 (HTTP 429)，稍后重试", accountId: accountId, accountLabel: accountLabel)
        }
        guard status == 200,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return unavailable("claude", isBalance: false, message: "HTTP \(status)", accountId: accountId, accountLabel: accountLabel)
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
            return unavailable("claude", isBalance: false, message: "暂无窗口额度数据", accountId: accountId, accountLabel: accountLabel)
        }
        return AiQuotaProviderResult(
            providerId: "claude",
            accountId: accountId,
            accountLabel: accountLabel,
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
            updatedCredentialsJSON: updatedCredsJSON,
            isActiveAccount: isActive
        )
    }

    // MARK: - 2. Codex (ChatGPT WHAM Usage · Multi-Account + Auto-Refresh)

    private struct ParsedCodexAuth {
        let accessToken: String
        let refreshToken: String?
        let idToken: String?
        let accountId: String?
        let email: String?
        let root: [String: Any]
    }

    private func readCodexRawAuth() -> String? {
        let codexHome = ProcessInfo.processInfo.environment["CODEX_HOME"] ?? (NSHomeDirectory() + "/.codex")
        let authPath = (codexHome as NSString).appendingPathComponent("auth.json")
        if let raw = try? String(contentsOfFile: authPath, encoding: .utf8),
           !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return raw
        }
        if let raw = runCommand("/usr/bin/security", args: ["find-generic-password", "-s", "Codex Auth", "-w"]),
           !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return raw
        }
        return nil
    }

    private func extractCodexAuthFull(from jsonStr: String) -> ParsedCodexAuth? {
        guard let data = jsonStr.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let tokens = (root["tokens"] as? [String: Any]) ?? root
        let tok = (tokens["access_token"] as? String) ?? (tokens["accessToken"] as? String)
        guard let access = tok, !access.isEmpty else { return nil }
        let ref = (tokens["refresh_token"] as? String) ?? (tokens["refreshToken"] as? String)
        let idTok = (tokens["id_token"] as? String) ?? (tokens["idToken"] as? String)
        let acc = (tokens["account_id"] as? String) ?? (tokens["accountId"] as? String)
            ?? extractCodexAccountIdFromJWT(idTok)
            ?? extractCodexAccountIdFromJWT(access)
        let email = (root["email"] as? String)
            ?? (tokens["email"] as? String)
            ?? extractEmailFromJWT(idTok)
            ?? extractEmailFromJWT(access)
        return ParsedCodexAuth(accessToken: access, refreshToken: ref, idToken: idTok, accountId: acc, email: email, root: root)
    }

    private func refreshCodexOAuthToken(refreshToken: String) -> (accessToken: String, refreshToken: String?, idToken: String?)? {
        let form = formURLEncoded([
            ("grant_type", "refresh_token"),
            ("client_id", Self.codexOAuthClientID),
            ("refresh_token", refreshToken)
        ])
        guard let (status, data) = httpRequest(
            url: "https://auth.openai.com/oauth/token",
            method: "POST",
            headers: ["Content-Type": "application/x-www-form-urlencoded", "Accept": "application/json"],
            body: form.data(using: .utf8)
        ), status == 200,
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let newAccess = json["access_token"] as? String, !newAccess.isEmpty else {
            return nil
        }
        let newRefresh = (json["refresh_token"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let newId = (json["id_token"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return (newAccess, newRefresh, newId)
    }

    private func fetchCodexAll(accounts: [AntigravityAccountPayload]) -> [AiQuotaProviderResult] {
        guard !accounts.isEmpty else {
            return [fetchCodex()]
        }
        let localAuth = readCodexRawAuth().flatMap { extractCodexAuthFull(from: $0) }
        let group = DispatchGroup()
        let lock = NSLock()
        var ordered: [(Int, AiQuotaProviderResult)] = []

        for (idx, acct) in accounts.enumerated() {
            group.enter()
            queue.async { [weak self] in
                defer { group.leave() }
                guard let self else { return }
                let res = self.fetchCodexAccount(acct, localAuth: localAuth)
                lock.lock()
                ordered.append((idx, res))
                lock.unlock()
            }
        }
        _ = group.wait(timeout: .now() + 14.0)
        lock.lock()
        let completed = ordered
        lock.unlock()
        return completed.sorted { $0.0 < $1.0 }.map { $0.1 }
    }

    private func fetchCodexAccount(_ acct: AntigravityAccountPayload, localAuth: ParsedCodexAuth?) -> AiQuotaProviderResult {
        let fallbackLabel = acct.label ?? "Codex"
        guard let parsed = extractCodexAuthFull(from: acct.credentialsJSON) else {
            return unavailable("codex", isBalance: false, message: "凭据格式无效", accountId: acct.id, accountLabel: fallbackLabel)
        }
        let label = acct.label ?? parsed.email
        let isActive: Bool = {
            guard let local = localAuth else { return false }
            if let a1 = local.accountId, let a2 = parsed.accountId, !a1.isEmpty, a1 == a2 { return true }
            if let e1 = local.email?.lowercased(), let e2 = (parsed.email ?? acct.label)?.lowercased(), !e1.isEmpty, e1 == e2 { return true }
            return false
        }()

        var res = fetchCodexWithToken(
            accessToken: parsed.accessToken,
            chatgptAccountId: parsed.accountId,
            accountId: acct.id,
            accountLabel: label,
            isActive: isActive,
            updatedCredsJSON: nil
        )
        if !res.available,
           let ref = parsed.refreshToken, !ref.isEmpty,
           let refreshed = refreshCodexOAuthToken(refreshToken: ref) {
            var updatedRoot = parsed.root
            var tokens = (updatedRoot["tokens"] as? [String: Any]) ?? [:]
            tokens["access_token"] = refreshed.accessToken
            tokens["refresh_token"] = refreshed.refreshToken ?? ref
            if let idTok = refreshed.idToken ?? parsed.idToken { tokens["id_token"] = idTok }
            let newAccId = parsed.accountId ?? extractCodexAccountIdFromJWT(refreshed.idToken) ?? extractCodexAccountIdFromJWT(refreshed.accessToken)
            if let newAccId { tokens["account_id"] = newAccId }
            updatedRoot["tokens"] = tokens
            if let email = label ?? extractEmailFromJWT(refreshed.idToken) { updatedRoot["email"] = email }
            let updatedJSON = (try? JSONSerialization.data(withJSONObject: updatedRoot)).flatMap { String(data: $0, encoding: .utf8) }
            res = fetchCodexWithToken(
                accessToken: refreshed.accessToken,
                chatgptAccountId: newAccId,
                accountId: acct.id,
                accountLabel: label,
                isActive: isActive,
                updatedCredsJSON: updatedJSON
            )
        }
        return res
    }

    private func fetchCodex() -> AiQuotaProviderResult {
        guard let raw = readCodexRawAuth(),
              let auth = extractCodexAuthFull(from: raw) else {
            return unavailable("codex", isBalance: false, message: "未检测到 Codex 登录")
        }
        return fetchCodexWithToken(
            accessToken: auth.accessToken,
            chatgptAccountId: auth.accountId,
            accountId: nil,
            accountLabel: auth.email,
            isActive: nil,
            updatedCredsJSON: nil
        )
    }

    private func fetchCodexWithToken(
        accessToken: String,
        chatgptAccountId: String?,
        accountId: String?,
        accountLabel: String?,
        isActive: Bool?,
        updatedCredsJSON: String?
    ) -> AiQuotaProviderResult {
        var headers = [
            "Authorization": "Bearer \(accessToken)",
            "User-Agent": "codex-cli",
            "Accept": "application/json"
        ]
        if let acc = chatgptAccountId, !acc.isEmpty {
            headers["ChatGPT-Account-Id"] = acc
        }
        guard let (status, data) = httpRequest(url: "https://chatgpt.com/backend-api/wham/usage", method: "GET", headers: headers) else {
            return unavailable("codex", isBalance: false, message: "网络不可达", accountId: accountId, accountLabel: accountLabel)
        }
        if status == 401 || status == 403 {
            return unavailable("codex", isBalance: false, message: "登录已过期，请重新授权", accountId: accountId, accountLabel: accountLabel)
        }
        if status == 429 {
            return unavailable("codex", isBalance: false, message: "请求限流 (HTTP 429)，稍后重试", accountId: accountId, accountLabel: accountLabel)
        }
        guard status == 200,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rl = root["rate_limit"] as? [String: Any] else {
            return unavailable("codex", isBalance: false, message: "HTTP \(status)", accountId: accountId, accountLabel: accountLabel)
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
            return unavailable("codex", isBalance: false, message: "暂无窗口额度数据", accountId: accountId, accountLabel: accountLabel)
        }
        let plan = (root["plan_type"] as? String)?.capitalized
        return AiQuotaProviderResult(
            providerId: "codex",
            accountId: accountId,
            accountLabel: accountLabel,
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
            updatedCredentialsJSON: updatedCredsJSON,
            isActiveAccount: isActive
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

        // Always keep 5-hour session window as primary (outer ring) and 7-day weekly window as secondary (inner ring).
        if let fh = fiveHour {
            return (fh, weekly)
        }
        if let wk = weekly {
            return (wk, nil)
        }
        return nil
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
        lock.lock()
        let completed = resultsByIndex
        lock.unlock()
        var finalList = completed.sorted { $0.idx < $1.idx }.map(\.res)

        // Build normalized email map from configured accounts so renames or >14s timeouts
        // never spawn duplicate "local:<email>" or "local" ghost entries.
        var configuredEmailById: [String: String] = [:]
        var accountByEmail: [String: AntigravityAccountPayload] = [:]
        for acct in accounts {
            let explicitEmail = acct.email?.trimmingCharacters(in: .whitespacesAndNewlines)
            let credEmail: String? = {
                guard let data = acct.credentialsJSON.data(using: .utf8),
                      let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
                return ((dict["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                    ?? extractEmailFromJWT(dict["id_token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            }()
            let resolved = (explicitEmail.flatMap { $0.isEmpty ? nil : $0 }) ?? credEmail ?? ""
            let norm = resolved.lowercased()
            if !norm.isEmpty {
                configuredEmailById[acct.id] = norm
                if accountByEmail[norm] == nil {
                    accountByEmail[norm] = acct
                }
            }
        }

        // Check local daemon to identify the currently logged-in account (and repair failed/timed-out configured OAuth accounts)
        let localSnap = fetchAntigravityLocal()
        let localEmail = (localSnap.accountLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        func matchesLocalEmail(_ res: AiQuotaProviderResult) -> Bool {
            guard !localEmail.isEmpty else { return false }
            if let aid = res.accountId, configuredEmailById[aid] == localEmail { return true }
            let labelNorm = (res.accountLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return labelNorm == localEmail
        }

        if localSnap.available && !localEmail.isEmpty {
            if let failedIdx = finalList.firstIndex(where: { !$0.available && matchesLocalEmail($0) }) {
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
                    updatedCredentialsJSON: nil,
                    isActiveAccount: true
                )
            } else if !finalList.contains(where: matchesLocalEmail),
                      let configuredAcct = accountByEmail[localEmail] {
                // Matched a configured account that timed out past the wait window: repair under its UUID, never "local:<email>".
                finalList.append(AiQuotaProviderResult(
                    providerId: "antigravity",
                    accountId: configuredAcct.id,
                    accountLabel: configuredAcct.label ?? localSnap.accountLabel,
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
                    updatedCredentialsJSON: nil,
                    isActiveAccount: true
                ))
            }
        }

        // Tag currently logged-in Antigravity account so HUD / Agent ring binds to live IDE login,
        // while strictly preserving the user's configured account ordering.
        if !localEmail.isEmpty,
           let activeIdx = finalList.firstIndex(where: matchesLocalEmail) {
            for i in finalList.indices {
                finalList[i].isActiveAccount = (i == activeIdx)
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
            ?? acct.email?.trimmingCharacters(in: .whitespacesAndNewlines)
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

        let summaryEndpoints = [
            "https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary",
            "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary"
        ]
        var sumResp: (Int, Data)? = nil
        for (idx, ep) in summaryEndpoints.enumerated() {
            var r = httpRequest(url: ep, method: "POST", headers: makeHeaders(accessToken), body: summaryBody)
            if r?.0 == 401, let refreshed = refreshGoogleOAuthToken(cred: cred, refreshToken: refreshToken) {
                accessToken = refreshed.accessToken
                cred["access_token"] = refreshed.accessToken
                if let expMs = refreshed.expiryMs { cred["expiry_date"] = expMs }
                credMutated = true
                r = httpRequest(url: ep, method: "POST", headers: makeHeaders(accessToken), body: summaryBody)
            }
            if let (st, d) = r, st == 200,
               let root = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                let groups = (root["groups"] as? [[String: Any]])
                    ?? ((root["response"] as? [String: Any])?["groups"] as? [[String: Any]])
                    ?? []
                if parseAntigravityGeminiSummary(groups: groups) != nil {
                    sumResp = (st, d)
                    break
                }
            }
            if idx == 0 && (r == nil || (r?.0 ?? 0) >= 500 || r?.0 == 429) {
                usleep(350_000)
                let retry = httpRequest(url: ep, method: "POST", headers: makeHeaders(accessToken), body: summaryBody)
                if let (st, d) = retry, st == 200 {
                    sumResp = (st, d)
                    break
                }
            }
            if sumResp == nil { sumResp = r }
        }

        let updatedJSON: String? = credMutated
            ? (try? JSONSerialization.data(withJSONObject: cred)).flatMap { String(data: $0, encoding: .utf8) }
            : nil

        if let (status, data) = sumResp {
            if status == 401 || status == 403 {
                return unavailable("antigravity", isBalance: false, message: "授权失效，请重新登录", accountId: acct.id, accountLabel: displayLabel)
            }
            if status == 429 {
                return unavailable("antigravity", isBalance: false, message: "请求限流 (HTTP 429)，稍后重试", accountId: acct.id, accountLabel: displayLabel)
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
                        updatedCredentialsJSON: nil,
                        isActiveAccount: true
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

    // MARK: - 3c. Universal Multi-Account OAuth Login & Local Account Import (Codex / Claude / Gemini / Copilot / Cursor)

    private func encodeOAuthReply(_ reply: AntigravityOAuthLoginReply) -> String {
        (try? JSONEncoder().encode(reply)).flatMap { String(data: $0, encoding: .utf8) } ?? "{\"ok\":false}"
    }

    private func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func sha256Base64URL(_ text: String) -> String {
        let input = Data(text.utf8)
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        input.withUnsafeBytes { rawBuf in
            _ = CC_SHA256(rawBuf.baseAddress, CC_LONG(input.count), &digest)
        }
        return base64URLEncode(Data(digest))
    }

    private func randomPKCEVerifier() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return base64URLEncode(Data(bytes))
    }

    func startProviderOAuthLogin(providerId: String) -> String {
        switch providerId {
        case "antigravity", "gemini":
            return startAntigravityOAuthLogin()
        case "codex":
            return startCodexOAuthLogin()
        default:
            return encodeOAuthReply(AntigravityOAuthLoginReply(ok: false, email: nil, credentialsJSON: nil, error: "该平台不支持本地回调 OAuth，请使用本机导入或手动添加"))
        }
    }

    private func startCodexOAuthLogin() -> String {
        func replyErr(_ msg: String) -> String {
            encodeOAuthReply(AntigravityOAuthLoginReply(ok: false, email: nil, credentialsJSON: nil, error: msg))
        }

        // OpenAI Codex CLI registered redirect URI uses localhost:1455/auth/callback
        let serverFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard serverFD >= 0 else { return replyErr("无法创建本地回调端口") }
        defer { Darwin.close(serverFD) }

        var yes: Int32 = 1
        Darwin.setsockopt(serverFD, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(1455).bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(serverFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            return replyErr("回调端口 1455 被占用（请先关闭正在登录中的 Codex CLI 后重试）")
        }
        guard Darwin.listen(serverFD, 4) == 0 else {
            return replyErr("无法监听本地回调端口 1455")
        }

        let verifier = randomPKCEVerifier()
        let challenge = sha256Base64URL(verifier)
        let state = randomPKCEVerifier()
        let redirectURI = "http://localhost:1455/auth/callback"
        let query = formURLEncoded([
            ("response_type", "code"),
            ("client_id", Self.codexOAuthClientID),
            ("redirect_uri", redirectURI),
            ("scope", "openid profile email offline_access"),
            ("code_challenge", challenge),
            ("code_challenge_method", "S256"),
            ("id_token_add_organizations", "true"),
            ("codex_cli_simplified_flow", "true"),
            ("state", state)
        ])
        let authURL = "https://auth.openai.com/oauth/authorize?\(query)"
        _ = runCommand("/usr/bin/open", args: [authURL])

        let deadline = Date().addingTimeInterval(150)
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

            if pathPart.hasPrefix("/auth/callback"),
               let comps = URLComponents(string: "http://localhost:1455\(pathPart)") {
                let items = comps.queryItems ?? []
                let retState = items.first(where: { $0.name == "state" })?.value
                let code = items.first(where: { $0.name == "code" })?.value
                let errParam = items.first(where: { $0.name == "error" })?.value

                if let code, !code.isEmpty, retState == state {
                    authCode = code
                    let html = "<!doctype html><html><meta charset='utf-8'><body style='background:#111;color:#fff;font-family:-apple-system,sans-serif;display:flex;align-items:center;justify-content:center;height:100vh;margin:0'><div style='text-align:center'><h2>✅ 灵屿授权成功</h2><p style='opacity:.7'>Codex 账号已添加到灵屿，可关闭此标签页。</p></div></body></html>"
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
            return replyErr("等待 Codex 登录超时（150 秒）")
        }

        let form = formURLEncoded([
            ("grant_type", "authorization_code"),
            ("code", code),
            ("redirect_uri", redirectURI),
            ("client_id", Self.codexOAuthClientID),
            ("code_verifier", verifier)
        ])
        guard let (status, data) = httpRequest(
            url: "https://auth.openai.com/oauth/token",
            method: "POST",
            headers: ["Content-Type": "application/x-www-form-urlencoded", "Accept": "application/json"],
            body: form.data(using: .utf8)
        ), status == 200,
           let tokenJSON = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let accessToken = tokenJSON["access_token"] as? String, !accessToken.isEmpty else {
            return replyErr("交换 OpenAI 令牌失败")
        }

        let refreshToken = (tokenJSON["refresh_token"] as? String) ?? ""
        let idToken = tokenJSON["id_token"] as? String
        let email = extractEmailFromJWT(idToken) ?? extractEmailFromJWT(accessToken) ?? "Codex 账号"
        let accountId = extractCodexAccountIdFromJWT(idToken) ?? extractCodexAccountIdFromJWT(accessToken)

        var tokensDict: [String: Any] = [
            "access_token": accessToken,
            "refresh_token": refreshToken
        ]
        if let idToken { tokensDict["id_token"] = idToken }
        if let accountId { tokensDict["account_id"] = accountId }
        let credDict: [String: Any] = [
            "auth_mode": "chatgpt",
            "email": email,
            "tokens": tokensDict
        ]
        guard let credData = try? JSONSerialization.data(withJSONObject: credDict),
              let credStr = String(data: credData, encoding: .utf8) else {
            return replyErr("序列化 Codex 凭据失败")
        }
        return encodeOAuthReply(AntigravityOAuthLoginReply(ok: true, email: email, credentialsJSON: credStr, error: nil))
    }

    func exchangeProviderOAuthCode(providerId: String, code: String, verifier: String, state: String) -> String {
        func replyErr(_ msg: String) -> String {
            encodeOAuthReply(AntigravityOAuthLoginReply(ok: false, email: nil, credentialsJSON: nil, error: msg))
        }
        guard providerId == "claude" else {
            return replyErr("不支持的授权码交换平台")
        }

        let cleaned = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return replyErr("授权码不能为空") }
        let parts = cleaned.split(separator: "#", maxSplits: 1).map(String.init)
        let rawCode = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
        let rawState = (parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : state)

        let payload: [String: Any] = [
            "grant_type": "authorization_code",
            "code": rawCode,
            "state": rawState,
            "client_id": Self.claudeOAuthClientID,
            "redirect_uri": Self.claudeOAuthRedirectURI,
            "code_verifier": verifier
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload),
              let (status, data) = httpRequest(
                url: "https://console.anthropic.com/v1/oauth/token",
                method: "POST",
                headers: ["Content-Type": "application/json", "Accept": "application/json"],
                body: body
              ) else {
            return replyErr("网络请求 Anthropic OAuth 失败")
        }
        guard status == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accessToken = json["access_token"] as? String, !accessToken.isEmpty else {
            return replyErr("交换 Claude 令牌失败（HTTP \(status)），请确认粘贴了完整授权码")
        }

        let refreshToken = (json["refresh_token"] as? String) ?? ""
        let expiresIn = numberDouble(json["expires_in"]) ?? 28800
        let expiresAtMs = (Date().timeIntervalSince1970 + expiresIn) * 1000.0
        let accountObj = json["account"] as? [String: Any]
        let email = (accountObj?["email_address"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? (json["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? "Claude 账号"

        var oauthDict: [String: Any] = [
            "accessToken": accessToken,
            "refreshToken": refreshToken,
            "expiresAt": expiresAtMs,
            "email": email
        ]
        if let scope = json["scope"] as? String { oauthDict["scopes"] = scope.split(separator: " ").map(String.init) }
        let credDict: [String: Any] = [
            "email": email,
            "claudeAiOauth": oauthDict
        ]
        guard let credData = try? JSONSerialization.data(withJSONObject: credDict),
              let credStr = String(data: credData, encoding: .utf8) else {
            return replyErr("序列化 Claude 凭据失败")
        }
        return encodeOAuthReply(AntigravityOAuthLoginReply(ok: true, email: email, credentialsJSON: credStr, error: nil))
    }

    func importLocalProviderAccount(providerId: String) -> String {
        func replyErr(_ msg: String) -> String {
            encodeOAuthReply(AntigravityOAuthLoginReply(ok: false, email: nil, credentialsJSON: nil, error: msg))
        }

        switch providerId {
        case "codex":
            guard let raw = readCodexRawAuth(),
                  let parsed = extractCodexAuthFull(from: raw) else {
                return replyErr("未检测到本机 Codex 登录（~/.codex/auth.json）")
            }
            let email = parsed.email ?? parsed.accountId ?? "Codex 本机账号"
            return encodeOAuthReply(AntigravityOAuthLoginReply(ok: true, email: email, credentialsJSON: raw, error: nil))

        case "claude":
            guard let raw = readClaudeRawCredentials(),
                  let parsed = extractClaudeCredentials(from: raw) else {
                return replyErr("未检测到本机 Claude Code 登录凭据")
            }
            let label = parsed.email ?? "Claude 本机账号"
            return encodeOAuthReply(AntigravityOAuthLoginReply(ok: true, email: label, credentialsJSON: raw, error: nil))

        case "gemini":
            let credsPath = NSHomeDirectory() + "/.gemini/oauth_creds.json"
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: credsPath)),
                  var dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let access = dict["access_token"] as? String, !access.isEmpty else {
                return replyErr("未检测到本机 Gemini CLI 登录（~/.gemini/oauth_creds.json）")
            }
            var email = (dict["email"] as? String) ?? extractEmailFromJWT(dict["id_token"] as? String)
            if email == nil,
               let (st, udata) = httpRequest(url: "https://www.googleapis.com/oauth2/v2/userinfo", method: "GET", headers: ["Authorization": "Bearer \(access)"]),
               st == 200,
               let ujson = try? JSONSerialization.jsonObject(with: udata) as? [String: Any],
               let e = ujson["email"] as? String, !e.isEmpty {
                email = e
            }
            if let email { dict["email"] = email }
            let outJSON = (try? JSONSerialization.data(withJSONObject: dict)).flatMap { String(data: $0, encoding: .utf8) } ?? String(data: data, encoding: .utf8)
            return encodeOAuthReply(AntigravityOAuthLoginReply(ok: true, email: email ?? "Gemini CLI 账号", credentialsJSON: outJSON, error: nil))

        case "copilot":
            guard let tok = resolveCopilotToken(manualKey: nil) else {
                return replyErr("未检测到本机 GitHub Copilot / gh 登录令牌")
            }
            var login = "GitHub Copilot"
            if let (st, udata) = httpRequest(
                url: "https://api.github.com/user",
                method: "GET",
                headers: ["Authorization": "token \(tok)", "Accept": "application/json", "User-Agent": "LingYu-Quota/1.0"]
            ), st == 200,
               let ujson = try? JSONSerialization.jsonObject(with: udata) as? [String: Any],
               let l = ujson["login"] as? String, !l.isEmpty {
                login = l
            }
            let obj: [String: Any] = ["token": tok, "email": login]
            let jsonStr = (try? JSONSerialization.data(withJSONObject: obj)).flatMap { String(data: $0, encoding: .utf8) } ?? tok
            return encodeOAuthReply(AntigravityOAuthLoginReply(ok: true, email: login, credentialsJSON: jsonStr, error: nil))

        case "cursor":
            guard let resolved = resolveCursorCookie(manualCookie: nil) else {
                return replyErr("未检测到本机 Cursor 客户端登录状态")
            }
            let label = resolved.email ?? "Cursor 本机账号"
            let obj: [String: Any] = ["cookie": resolved.cookie, "email": label]
            let jsonStr = (try? JSONSerialization.data(withJSONObject: obj)).flatMap { String(data: $0, encoding: .utf8) } ?? resolved.cookie
            return encodeOAuthReply(AntigravityOAuthLoginReply(ok: true, email: label, credentialsJSON: jsonStr, error: nil))

        default:
            return replyErr("该平台不支持本机导入")
        }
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
                        updatedCredentialsJSON: nil,
                        isActiveAccount: true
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

    // MARK: - 5. Gemini CLI (Local OAuth Credentials · Multi-Account + Auto-Refresh)

    private func fetchGeminiCliAll(accounts: [AntigravityAccountPayload]) -> [AiQuotaProviderResult] {
        guard !accounts.isEmpty else {
            return [fetchGeminiCli()]
        }
        let localCreds: [String: Any]? = {
            let p = NSHomeDirectory() + "/.gemini/oauth_creds.json"
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: p)),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return obj
        }()
        let localEmail = (localCreds?["email"] as? String) ?? extractEmailFromJWT(localCreds?["id_token"] as? String)
        let localAccess = localCreds?["access_token"] as? String

        let group = DispatchGroup()
        let lock = NSLock()
        var ordered: [(Int, AiQuotaProviderResult)] = []

        for (idx, acct) in accounts.enumerated() {
            group.enter()
            queue.async { [weak self] in
                defer { group.leave() }
                guard let self else { return }
                let res = self.fetchGeminiCliAccount(acct, localEmail: localEmail, localAccess: localAccess)
                lock.lock()
                ordered.append((idx, res))
                lock.unlock()
            }
        }
        _ = group.wait(timeout: .now() + 14.0)
        lock.lock()
        let completed = ordered
        lock.unlock()
        return completed.sorted { $0.0 < $1.0 }.map { $0.1 }
    }

    private func fetchGeminiCliAccount(_ acct: AntigravityAccountPayload, localEmail: String?, localAccess: String?) -> AiQuotaProviderResult {
        let fallbackLabel = acct.label ?? "Gemini CLI"
        guard let data = acct.credentialsJSON.data(using: .utf8),
              var cred = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return unavailable("gemini", isBalance: false, message: "凭据格式无效", accountId: acct.id, accountLabel: fallbackLabel)
        }
        var accessToken = (cred["access_token"] as? String) ?? (cred["accessToken"] as? String) ?? ""
        let refreshToken = (cred["refresh_token"] as? String) ?? (cred["refreshToken"] as? String)
        let expiryMs = numberDouble(cred["expiry_date"]) ?? numberDouble(cred["expiryDate"]) ?? 0
        var updatedJSON: String? = nil

        let nowMs = Date().timeIntervalSince1970 * 1000.0
        if (accessToken.isEmpty || (expiryMs > 0 && expiryMs < nowMs + 120_000)),
           let ref = refreshToken, !ref.isEmpty,
           let refreshed = refreshGoogleOAuthToken(cred: cred, refreshToken: ref) {
            accessToken = refreshed.accessToken
            cred["access_token"] = refreshed.accessToken
            if let exp = refreshed.expiryMs { cred["expiry_date"] = exp }
            if let idTok = refreshed.idToken { cred["id_token"] = idTok }
            updatedJSON = (try? JSONSerialization.data(withJSONObject: cred)).flatMap { String(data: $0, encoding: .utf8) }
        }
        guard !accessToken.isEmpty else {
            return unavailable("gemini", isBalance: false, message: "令牌已失效，请重新登录", accountId: acct.id, accountLabel: fallbackLabel)
        }
        let email = (cred["email"] as? String) ?? extractEmailFromJWT(cred["id_token"] as? String) ?? acct.label
        let isActive: Bool = {
            if let le = localEmail?.lowercased(), let e = email?.lowercased(), !le.isEmpty, le == e { return true }
            if let la = localAccess, !la.isEmpty, la == accessToken { return true }
            return false
        }()

        var res = fetchGeminiCliWithToken(accessToken, accountId: acct.id, accountLabel: email ?? fallbackLabel, isActive: isActive, updatedCredsJSON: updatedJSON)
        if !res.available,
           let ref = refreshToken, !ref.isEmpty, updatedJSON == nil,
           let refreshed = refreshGoogleOAuthToken(cred: cred, refreshToken: ref) {
            cred["access_token"] = refreshed.accessToken
            if let exp = refreshed.expiryMs { cred["expiry_date"] = exp }
            if let idTok = refreshed.idToken { cred["id_token"] = idTok }
            updatedJSON = (try? JSONSerialization.data(withJSONObject: cred)).flatMap { String(data: $0, encoding: .utf8) }
            res = fetchGeminiCliWithToken(refreshed.accessToken, accountId: acct.id, accountLabel: email ?? fallbackLabel, isActive: isActive, updatedCredsJSON: updatedJSON)
        }
        return res
    }

    private func fetchGeminiCli() -> AiQuotaProviderResult {
        let credsPath = NSHomeDirectory() + "/.gemini/oauth_creds.json"
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: credsPath)),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = root["access_token"] as? String, !token.isEmpty else {
            return unavailable("gemini", isBalance: false, message: "未检测到 Gemini CLI 登录")
        }
        let email = (root["email"] as? String) ?? extractEmailFromJWT(root["id_token"] as? String)
        return fetchGeminiCliWithToken(token, accountId: nil, accountLabel: email, isActive: nil, updatedCredsJSON: nil)
    }

    private func fetchGeminiCliWithToken(
        _ token: String,
        accountId: String?,
        accountLabel: String?,
        isActive: Bool?,
        updatedCredsJSON: String?
    ) -> AiQuotaProviderResult {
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
            return unavailable("gemini", isBalance: false, message: "网络不可达", accountId: accountId, accountLabel: accountLabel)
        }
        if status == 401 || status == 403 {
            return unavailable("gemini", isBalance: false, message: "令牌已过期，请重新登录或运行 gemini 续期", accountId: accountId, accountLabel: accountLabel)
        }
        if status == 429 {
            return unavailable("gemini", isBalance: false, message: "请求限流 (HTTP 429)，稍后重试", accountId: accountId, accountLabel: accountLabel)
        }
        guard status == 200,
              let json = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
              let buckets = json["buckets"] as? [[String: Any]], !buckets.isEmpty else {
            return unavailable("gemini", isBalance: false, message: "HTTP \(status)", accountId: accountId, accountLabel: accountLabel)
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
            accountId: accountId,
            accountLabel: accountLabel,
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
            updatedCredentialsJSON: updatedCredsJSON,
            isActiveAccount: isActive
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
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let email = json["email"] as? String, !email.isEmpty {
            return email
        }
        if let profile = json["https://api.openai.com/profile"] as? [String: Any],
           let email = profile["email"] as? String, !email.isEmpty {
            return email
        }
        return nil
    }

    private func extractCodexAccountIdFromJWT(_ jwt: String?) -> String? {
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
              let auth = json["https://api.openai.com/auth"] as? [String: Any],
              let acc = auth["chatgpt_account_id"] as? String, !acc.isEmpty else {
            return nil
        }
        return acc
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

    // MARK: - Phase 2 Providers (7 New Providers)

    // MARK: 9. MiniMax (Coding Plan CN / Global)

    private func fetchMiniMax(apiKey: String?, region: String) -> AiQuotaProviderResult {
        let key = (apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? ProcessInfo.processInfo.environment["MINIMAX_API_KEY"]
        guard let key, !key.isEmpty else {
            return unavailable("minimax", isBalance: false, message: "请填写 MiniMax API Key")
        }

        let isGlobal = (region == "global")
        let base = isGlobal ? "https://api.minimax.io" : "https://api.minimaxi.com"
        let endpoints = [
            "\(base)/v1/api/openplatform/coding_plan/remains",
            "\(base)/v1/token_plan/remains"
        ]
        let headers = [
            "Authorization": "Bearer \(key)",
            "Accept": "application/json",
            "Content-Type": "application/json"
        ]

        var lastStatus = 0
        for ep in endpoints {
            guard let (status, data) = httpRequest(url: ep, method: "GET", headers: headers, body: nil) else { continue }
            lastStatus = status
            guard status == 200,
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }

            let payload = (root["data"] as? [String: Any]) ?? root
            if let remains = payload["model_remains"] as? [[String: Any]], !remains.isEmpty {
                // Pick the coding / text model row with lowest remaining or first valid row
                var fiveHourWin: AiQuotaWindowResult?
                var weeklyWin: AiQuotaWindowResult?
                for row in remains {
                    let total = numberDouble(row["current_interval_total_count"]) ?? 0
                    let rem = numberDouble(row["current_interval_usage_count"]) ?? -1
                    // MiniMax Coding Plan reports remaining count in current_interval_usage_count
                    if total > 0 && rem >= 0 {
                        let pct = max(0, min(100, (rem / total) * 100.0))
                        let remMs = numberDouble(row["remains_time"]) ?? 0
                        let resetEpoch = remMs > 0 ? (Date().timeIntervalSince1970 + remMs / 1000.0) : nil
                        let cand = AiQuotaWindowResult(label: "5小时", remainingPercent: pct, resetEpoch: resetEpoch, resetText: nil)
                        if fiveHourWin == nil || cand.remainingPercent < (fiveHourWin?.remainingPercent ?? 101) {
                            fiveHourWin = cand
                        }
                    }
                    let wkTotal = numberDouble(row["current_weekly_total_count"]) ?? 0
                    let wkRem = numberDouble(row["current_weekly_usage_count"]) ?? -1
                    if wkTotal > 0 && wkRem >= 0 {
                        let pct = max(0, min(100, (wkRem / wkTotal) * 100.0))
                        let remMs = numberDouble(row["weekly_remains_time"]) ?? 0
                        let resetEpoch = remMs > 0 ? (Date().timeIntervalSince1970 + remMs / 1000.0) : nil
                        let cand = AiQuotaWindowResult(label: "7天", remainingPercent: pct, resetEpoch: resetEpoch, resetText: nil)
                        if weeklyWin == nil || cand.remainingPercent < (weeklyWin?.remainingPercent ?? 101) {
                            weeklyWin = cand
                        }
                    }
                }
                if let p = fiveHourWin ?? weeklyWin {
                    return AiQuotaProviderResult(
                        providerId: "minimax",
                        accountId: nil,
                        accountLabel: nil,
                        available: true,
                        isBalanceBased: false,
                        primary: p,
                        secondary: fiveHourWin != nil ? weeklyWin : nil,
                        balanceAmount: nil,
                        balanceCurrency: nil,
                        balanceTotalReference: nil,
                        planLabel: isGlobal ? "MiniMax Global" : "MiniMax 国内",
                        statusMessage: nil,
                        updatedEpoch: Date().timeIntervalSince1970,
                        updatedCredentialsJSON: nil,
                        isActiveAccount: true
                    )
                }
            }
        }

        if lastStatus == 401 || lastStatus == 403 {
            return unavailable("minimax", isBalance: false, message: "API Key 无效或无 Coding Plan 权限")
        }
        return unavailable("minimax", isBalance: false, message: lastStatus > 0 ? "HTTP \(lastStatus)" : "网络请求失败")
    }

    // MARK: 10. 通义千问 / 阿里云百炼 (Qwen / DashScope)

    private func fetchQwen(apiKey: String?, region: String) -> AiQuotaProviderResult {
        var key = (apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? ProcessInfo.processInfo.environment["DASHSCOPE_API_KEY"]
        var isCliOAuth = false

        if key == nil {
            let cliPath = NSHomeDirectory() + "/.qwen/oauth_creds.json"
            if let d = try? Data(contentsOf: URL(fileURLWithPath: cliPath)),
               let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
               let tok = (obj["access_token"] as? String) ?? (obj["accessToken"] as? String), !tok.isEmpty {
                key = tok
                isCliOAuth = true
            }
        }

        guard let key, !key.isEmpty else {
            return unavailable("qwen", isBalance: false, message: "请填写阿里云百炼 API Key 或登录 Qwen CLI")
        }

        let isGlobal = (region == "global")
        let host = isGlobal ? "https://dashscope-intl.aliyuncs.com" : "https://dashscope.aliyuncs.com"
        let headers = [
            "Authorization": "Bearer \(key)",
            "Accept": "application/json"
        ]

        // Verify key & inspect any rate-limit headers returned by compatible-mode models endpoint
        guard let (status, data) = httpRequest(url: "\(host)/compatible-mode/v1/models", method: "GET", headers: headers, body: nil) else {
            return unavailable("qwen", isBalance: false, message: "网络请求失败")
        }
        if status == 401 || status == 403 {
            return unavailable("qwen", isBalance: false, message: "API Key 无效或已过期")
        }
        guard status == 200 else {
            return unavailable("qwen", isBalance: false, message: "HTTP \(status)")
        }

        var modelCount = 0
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let list = json["data"] as? [[String: Any]] {
            modelCount = list.count
        }
        let subtitle = isCliOAuth ? "Qwen CLI 已授权" : (modelCount > 0 ? "百炼可用 (\(modelCount)模型)" : "百炼 Key 有效")
        return AiQuotaProviderResult(
            providerId: "qwen",
            accountId: nil,
            accountLabel: nil,
            available: true,
            isBalanceBased: false,
            primary: AiQuotaWindowResult(label: "可用", remainingPercent: 100, resetEpoch: nil, resetText: subtitle),
            secondary: nil,
            balanceAmount: nil,
            balanceCurrency: nil,
            balanceTotalReference: nil,
            planLabel: isGlobal ? "百炼国际" : "阿里云百炼",
            statusMessage: nil,
            updatedEpoch: Date().timeIntervalSince1970,
            updatedCredentialsJSON: nil
        )
    }

    // MARK: 11. 硅基流动 (SiliconFlow /v1/user/info)

    private func fetchSiliconFlow(apiKey: String?, region: String, budgetRef: Double) -> AiQuotaProviderResult {
        let key = (apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? ProcessInfo.processInfo.environment["SILICONFLOW_API_KEY"]
        guard let key, !key.isEmpty else {
            return unavailable("siliconflow", isBalance: true, message: "请填写硅基流动 API Key")
        }

        let isGlobal = (region == "global")
        let host = isGlobal ? "https://api.siliconflow.com" : "https://api.siliconflow.cn"
        guard let (status, data) = httpRequest(
            url: "\(host)/v1/user/info",
            method: "GET",
            headers: ["Authorization": "Bearer \(key)", "Accept": "application/json"],
            body: nil
        ) else {
            return unavailable("siliconflow", isBalance: true, message: "网络请求失败")
        }
        if status == 401 || status == 403 {
            return unavailable("siliconflow", isBalance: true, message: "API Key 无效")
        }
        guard status == 200,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let d = root["data"] as? [String: Any] else {
            return unavailable("siliconflow", isBalance: true, message: "HTTP \(status)")
        }

        let total = numberDouble(d["totalBalance"])
            ?? ((numberDouble(d["chargeBalance"]) ?? 0) + (numberDouble(d["balance"]) ?? 0))
        let charge = numberDouble(d["chargeBalance"]) ?? 0
        let gift = numberDouble(d["balance"]) ?? 0
        let ref = max(1.0, budgetRef)
        let pct = max(0, min(100, (total / ref) * 100.0))
        let currency = isGlobal ? "USD" : "CNY"
        let sym = isGlobal ? "$" : "¥"
        let detail = gift > 0.005 ? "充值 \(sym)\(String(format: "%.1f", charge)) · 赠 \(sym)\(String(format: "%.1f", gift))" : "余额可用"

        return AiQuotaProviderResult(
            providerId: "siliconflow",
            accountId: nil,
            accountLabel: (d["email"] as? String) ?? (d["name"] as? String),
            available: true,
            isBalanceBased: true,
            primary: AiQuotaWindowResult(label: "余额", remainingPercent: pct, resetEpoch: nil, resetText: detail),
            secondary: nil,
            balanceAmount: total,
            balanceCurrency: currency,
            balanceTotalReference: ref,
            planLabel: isGlobal ? "SiliconFlow Global" : "硅基流动",
            statusMessage: nil,
            updatedEpoch: Date().timeIntervalSince1970,
            updatedCredentialsJSON: nil
        )
    }

    // MARK: 12. 豆包 / 火山方舟 (Doubao / Volcengine Ark)

    private func fetchDoubao(apiKey: String?, budgetRef: Double) -> AiQuotaProviderResult {
        let key = (apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? ProcessInfo.processInfo.environment["ARK_API_KEY"]
        guard let key, !key.isEmpty else {
            return unavailable("doubao", isBalance: false, message: "请填写火山方舟 ARK API Key")
        }

        guard let (status, data) = httpRequest(
            url: "https://ark.cn-beijing.volces.com/api/v3/models",
            method: "GET",
            headers: ["Authorization": "Bearer \(key)", "Accept": "application/json"],
            body: nil
        ) else {
            return unavailable("doubao", isBalance: false, message: "网络请求失败")
        }
        if status == 401 || status == 403 {
            return unavailable("doubao", isBalance: false, message: "ARK API Key 无效")
        }
        guard status == 200 else {
            return unavailable("doubao", isBalance: false, message: "HTTP \(status)")
        }

        var count = 0
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let arr = json["data"] as? [[String: Any]] {
            count = arr.count
        }
        let hint = count > 0 ? "方舟可用 (\(count)模型)" : "方舟 Key 有效"
        return AiQuotaProviderResult(
            providerId: "doubao",
            accountId: nil,
            accountLabel: nil,
            available: true,
            isBalanceBased: false,
            primary: AiQuotaWindowResult(label: "可用", remainingPercent: 100, resetEpoch: nil, resetText: hint),
            secondary: nil,
            balanceAmount: nil,
            balanceCurrency: nil,
            balanceTotalReference: max(1, budgetRef),
            planLabel: "火山方舟",
            statusMessage: nil,
            updatedEpoch: Date().timeIntervalSince1970,
            updatedCredentialsJSON: nil
        )
    }

    // MARK: 13. GitHub Copilot (/copilot_internal/user)

    private func resolveCopilotToken(manualKey: String?) -> String? {
        if let k = manualKey?.trimmingCharacters(in: .whitespacesAndNewlines), !k.isEmpty {
            return k
        }
        if let env = ProcessInfo.processInfo.environment["COPILOT_API_TOKEN"], !env.isEmpty {
            return env
        }
        let home = NSHomeDirectory()
        for rel in ["/.config/github-copilot/apps.json", "/.config/github-copilot/hosts.json"] {
            if let data = try? Data(contentsOf: URL(fileURLWithPath: home + rel)),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                for (_, val) in obj {
                    if let dict = val as? [String: Any],
                       let tok = dict["oauth_token"] as? String, !tok.isEmpty {
                        return tok
                    }
                }
            }
        }
        // Fallback: gh CLI auth token
        for ghBin in ["/opt/homebrew/bin/gh", "/usr/local/bin/gh", "/usr/bin/gh"] {
            if FileManager.default.isExecutableFile(atPath: ghBin),
               let out = runCommand(ghBin, args: ["auth", "token"])?.trimmingCharacters(in: .whitespacesAndNewlines),
               !out.isEmpty {
                return out
            }
        }
        return nil
    }

    private func fetchCopilotAll(accounts: [AntigravityAccountPayload], manualKey: String?) -> [AiQuotaProviderResult] {
        guard !accounts.isEmpty else {
            return [fetchCopilot(apiKey: manualKey)]
        }
        let localTok = resolveCopilotToken(manualKey: nil)
        let group = DispatchGroup()
        let lock = NSLock()
        var ordered: [(Int, AiQuotaProviderResult)] = []

        for (idx, acct) in accounts.enumerated() {
            group.enter()
            queue.async { [weak self] in
                defer { group.leave() }
                guard let self else { return }
                let raw = acct.credentialsJSON.trimmingCharacters(in: .whitespacesAndNewlines)
                let tok: String = {
                    if let d = raw.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                       let t = (obj["token"] as? String) ?? (obj["oauth_token"] as? String) ?? (obj["access_token"] as? String),
                       !t.isEmpty {
                        return t
                    }
                    return raw
                }()
                let isActive = (localTok != nil && localTok == tok)
                let res = self.fetchCopilot(apiKey: tok, accountId: acct.id, accountLabel: acct.label, isActive: isActive)
                lock.lock()
                ordered.append((idx, res))
                lock.unlock()
            }
        }
        _ = group.wait(timeout: .now() + 14.0)
        lock.lock()
        let completed = ordered
        lock.unlock()
        return completed.sorted { $0.0 < $1.0 }.map { $0.1 }
    }

    private func fetchCopilot(apiKey: String?, accountId: String? = nil, accountLabel: String? = nil, isActive: Bool? = nil) -> AiQuotaProviderResult {
        guard let token = resolveCopilotToken(manualKey: apiKey) else {
            return unavailable("copilot", isBalance: false, message: "未检测到本机 Copilot / gh 凭据", accountId: accountId, accountLabel: accountLabel)
        }

        let headers = [
            "Authorization": "token \(token)",
            "Accept": "application/json",
            "Editor-Version": "vscode/1.96.2",
            "Editor-Plugin-Version": "copilot-chat/0.26.7",
            "User-Agent": "GitHubCopilotChat/0.26.7",
            "X-Github-Api-Version": "2025-04-01"
        ]
        guard let (status, data) = httpRequest(url: "https://api.github.com/copilot_internal/user", method: "GET", headers: headers, body: nil) else {
            return unavailable("copilot", isBalance: false, message: "网络请求失败", accountId: accountId, accountLabel: accountLabel)
        }
        if status == 401 || status == 403 {
            return unavailable("copilot", isBalance: false, message: "Copilot 令牌无效或无订阅", accountId: accountId, accountLabel: accountLabel)
        }
        guard status == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return unavailable("copilot", isBalance: false, message: "HTTP \(status)", accountId: accountId, accountLabel: accountLabel)
        }

        let plan = (json["copilot_plan"] as? String) ?? "Copilot"
        let resetEpoch = parseIsoEpoch(json["quota_reset_date_utc"] as? String)
            ?? parseIsoEpoch(json["quota_reset_date"] as? String)
        let snapshots = json["quota_snapshots"] as? [String: Any]
        let premium = snapshots?["premium_interactions"] as? [String: Any]
        let chat = snapshots?["chat"] as? [String: Any]

        var primaryWin: AiQuotaWindowResult?
        var secondaryWin: AiQuotaWindowResult?

        if let prem = premium {
            if let unlimited = prem["unlimited"] as? Bool, unlimited {
                primaryWin = AiQuotaWindowResult(label: "高级", remainingPercent: 100, resetEpoch: resetEpoch, resetText: "无限制")
            } else if let remPct = numberDouble(prem["percent_remaining"]) {
                primaryWin = AiQuotaWindowResult(label: "高级", remainingPercent: max(0, min(100, remPct)), resetEpoch: resetEpoch, resetText: nil)
            }
        }
        if let ch = chat {
            if let unlimited = ch["unlimited"] as? Bool, unlimited {
                if primaryWin == nil {
                    primaryWin = AiQuotaWindowResult(label: "Chat", remainingPercent: 100, resetEpoch: resetEpoch, resetText: "无限制")
                }
            } else if let remPct = numberDouble(ch["percent_remaining"]) {
                let win = AiQuotaWindowResult(label: "Chat", remainingPercent: max(0, min(100, remPct)), resetEpoch: resetEpoch, resetText: nil)
                if primaryWin == nil { primaryWin = win } else { secondaryWin = win }
            }
        }

        guard let p = primaryWin else {
            return unavailable("copilot", isBalance: false, message: "未返回配额信息", accountId: accountId, accountLabel: accountLabel)
        }

        return AiQuotaProviderResult(
            providerId: "copilot",
            accountId: accountId,
            accountLabel: accountLabel ?? (json["login"] as? String),
            available: true,
            isBalanceBased: false,
            primary: p,
            secondary: secondaryWin,
            balanceAmount: nil,
            balanceCurrency: nil,
            balanceTotalReference: nil,
            planLabel: plan.capitalized,
            statusMessage: nil,
            updatedEpoch: Date().timeIntervalSince1970,
            updatedCredentialsJSON: nil,
            isActiveAccount: isActive
        )
    }

    // MARK: 14. Cursor (Local state.vscdb + Manual Cookie)

    private func resolveCursorCookie(manualCookie: String?) -> (cookie: String, email: String?)? {
        if let raw = manualCookie?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            let cleaned = raw.lowercased().hasPrefix("cookie:")
                ? String(raw.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
                : raw
            if cleaned.contains("=") {
                return (cleaned, nil)
            }
            return ("WorkosCursorSessionToken=\(cleaned)", nil)
        }

        // Read local Cursor SQLite state.vscdb (no Keychain prompt needed!)
        let dbPath = NSHomeDirectory() + "/Library/Application Support/Cursor/User/globalStorage/state.vscdb"
        guard FileManager.default.fileExists(atPath: dbPath) else { return nil }
        var db: OpaquePointer?
        let uri = "file:\(dbPath)?mode=ro&immutable=1"
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }

        var accessToken: String?
        var email: String?
        var stmt: OpaquePointer?
        let sql = "SELECT key, value FROM ItemTable WHERE key IN ('cursorAuth/accessToken', 'cursorAuth/cachedEmail')"
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let kPtr = sqlite3_column_text(stmt, 0),
                      let vPtr = sqlite3_column_text(stmt, 1) else { continue }
                let k = String(cString: kPtr)
                let v = String(cString: vPtr).trimmingCharacters(in: .whitespacesAndNewlines)
                if k == "cursorAuth/accessToken" { accessToken = v }
                if k == "cursorAuth/cachedEmail" { email = v }
            }
        }

        guard let tok = accessToken, !tok.isEmpty else { return nil }
        // Build WorkosCursorSessionToken from JWT sub + accessToken
        let parts = tok.components(separatedBy: ".")
        guard parts.count >= 2 else { return nil }
        var payload = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let rem = payload.count % 4
        if rem > 0 { payload += String(repeating: "=", count: 4 - rem) }
        guard let pData = Data(base64Encoded: payload, options: .ignoreUnknownCharacters),
              let pJson = try? JSONSerialization.jsonObject(with: pData) as? [String: Any],
              let sub = pJson["sub"] as? String, !sub.isEmpty else {
            return nil
        }
        let userId = sub.components(separatedBy: "|").last ?? sub
        return ("WorkosCursorSessionToken=\(userId)%3A%3A\(tok)", email)
    }

    private func fetchCursorAll(accounts: [AntigravityAccountPayload], manualCookie: String?) -> [AiQuotaProviderResult] {
        guard !accounts.isEmpty else {
            return [fetchCursor(manualCookie: manualCookie)]
        }
        let localResolved = resolveCursorCookie(manualCookie: nil)
        let group = DispatchGroup()
        let lock = NSLock()
        var ordered: [(Int, AiQuotaProviderResult)] = []

        for (idx, acct) in accounts.enumerated() {
            group.enter()
            queue.async { [weak self] in
                defer { group.leave() }
                guard let self else { return }
                let raw = acct.credentialsJSON.trimmingCharacters(in: .whitespacesAndNewlines)
                let cookieStr: String = {
                    if let d = raw.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                       let c = obj["cookie"] as? String, !c.isEmpty {
                        return c
                    }
                    return raw
                }()
                let isActive = (localResolved?.email != nil && acct.label?.lowercased() == localResolved?.email?.lowercased())
                    || (localResolved?.cookie == cookieStr)
                let res = self.fetchCursor(manualCookie: cookieStr, accountId: acct.id, accountLabel: acct.label, isActive: isActive)
                lock.lock()
                ordered.append((idx, res))
                lock.unlock()
            }
        }
        _ = group.wait(timeout: .now() + 14.0)
        lock.lock()
        let completed = ordered
        lock.unlock()
        return completed.sorted { $0.0 < $1.0 }.map { $0.1 }
    }

    private func fetchCursor(manualCookie: String?, accountId: String? = nil, accountLabel: String? = nil, isActive: Bool? = nil) -> AiQuotaProviderResult {
        guard let resolved = resolveCursorCookie(manualCookie: manualCookie) else {
            return unavailable("cursor", isBalance: false, message: "未检测到 Cursor 登录状态", accountId: accountId, accountLabel: accountLabel)
        }

        let headers = [
            "Cookie": resolved.cookie,
            "Accept": "application/json",
            "Referer": "https://cursor.com/dashboard?tab=usage",
            "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36"
        ]
        guard let (status, data) = httpRequest(url: "https://cursor.com/api/usage-summary", method: "GET", headers: headers, body: nil) else {
            return unavailable("cursor", isBalance: false, message: "网络请求失败", accountId: accountId, accountLabel: accountLabel)
        }
        if status == 401 || status == 403 {
            return unavailable("cursor", isBalance: false, message: "Cursor 会话已过期", accountId: accountId, accountLabel: accountLabel)
        }
        guard status == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return unavailable("cursor", isBalance: false, message: "HTTP \(status)", accountId: accountId, accountLabel: accountLabel)
        }

        let plan = (json["membershipType"] as? String)?.capitalized ?? "Cursor"
        let resetEpoch = parseIsoEpoch(json["billingCycleEnd"] as? String)
        var usedPct: Double? = nil

        if let ind = json["individualUsage"] as? [String: Any],
           let planObj = ind["plan"] as? [String: Any] {
            if let tp = numberDouble(planObj["totalPercentUsed"]) {
                usedPct = tp
            } else if let used = numberDouble(planObj["used"]),
                      let limit = numberDouble(planObj["limit"]), limit > 0 {
                usedPct = (used / limit) * 100.0
            }
        }

        guard let used = usedPct else {
            return unavailable("cursor", isBalance: false, message: "未解析到 Cursor 套餐配额", accountId: accountId, accountLabel: accountLabel)
        }
        let remPct = max(0, min(100, 100.0 - used))
        return AiQuotaProviderResult(
            providerId: "cursor",
            accountId: accountId,
            accountLabel: accountLabel ?? resolved.email,
            available: true,
            isBalanceBased: false,
            primary: AiQuotaWindowResult(label: "月度", remainingPercent: remPct, resetEpoch: resetEpoch, resetText: nil),
            secondary: nil,
            balanceAmount: nil,
            balanceCurrency: nil,
            balanceTotalReference: nil,
            planLabel: plan,
            statusMessage: nil,
            updatedEpoch: Date().timeIntervalSince1970,
            updatedCredentialsJSON: nil,
            isActiveAccount: isActive
        )
    }

    // MARK: 15. 自定义中转站 (One-API / New-API)

    private func fetchCustomRelay(apiKey: String?, baseUrl: String?, budgetRef: Double) -> AiQuotaProviderResult {
        let key = (apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)) ?? ""
        let rawBase = (baseUrl?.trimmingCharacters(in: .whitespacesAndNewlines)) ?? ""
        guard !rawBase.isEmpty else {
            return unavailable("custom_relay", isBalance: true, message: "请填写中转站 Base URL")
        }
        guard !key.isEmpty else {
            return unavailable("custom_relay", isBalance: true, message: "请填写中转站 API Key")
        }

        var cleanBase = rawBase
        while cleanBase.hasSuffix("/") { cleanBase.removeLast() }
        if cleanBase.hasSuffix("/v1") { cleanBase = String(cleanBase.dropLast(3)) }
        if !cleanBase.lowercased().hasPrefix("http://") && !cleanBase.lowercased().hasPrefix("https://") {
            cleanBase = "https://" + cleanBase
        }

        let headers = [
            "Authorization": "Bearer \(key)",
            "Accept": "application/json"
        ]

        // Standard One-API / New-API / OpenAI-compatible billing endpoints
        if let (st, d) = httpRequest(url: "\(cleanBase)/v1/dashboard/billing/subscription", method: "GET", headers: headers, body: nil),
           st == 200,
           let sub = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
           let hardLimit = numberDouble(sub["hard_limit_usd"]) ?? numberDouble(sub["system_hard_limit_usd"]) {
            let df = DateFormatter()
            df.dateFormat = "yyyy-MM-dd"
            let now = Date()
            let start = Calendar.current.date(byAdding: .day, value: -99, to: now) ?? now
            let end = Calendar.current.date(byAdding: .day, value: 1, to: now) ?? now
            var usedUSD = 0.0
            if let (ust, ud) = httpRequest(
                url: "\(cleanBase)/v1/dashboard/billing/usage?start_date=\(df.string(from: start))&end_date=\(df.string(from: end))",
                method: "GET",
                headers: headers,
                body: nil
            ), ust == 200,
               let uJson = try? JSONSerialization.jsonObject(with: ud) as? [String: Any],
               let totalUsageCents = numberDouble(uJson["total_usage"]) {
                usedUSD = totalUsageCents / 100.0
            }

            let unlimited = hardLimit >= 99_999_999
            let remaining = unlimited ? max(1, budgetRef) : max(0, hardLimit - usedUSD)
            let ref = unlimited ? max(1, budgetRef) : max(0.01, hardLimit)
            let pct = unlimited ? 100.0 : max(0, min(100, (remaining / ref) * 100.0))
            let host = URL(string: cleanBase)?.host ?? "中转站"
            return AiQuotaProviderResult(
                providerId: "custom_relay",
                accountId: nil,
                accountLabel: host,
                available: true,
                isBalanceBased: true,
                primary: AiQuotaWindowResult(label: "余额", remainingPercent: pct, resetEpoch: nil, resetText: unlimited ? "无限额" : String(format: "已用 $%.2f", usedUSD)),
                secondary: nil,
                balanceAmount: remaining,
                balanceCurrency: "USD",
                balanceTotalReference: ref,
                planLabel: host,
                statusMessage: nil,
                updatedEpoch: Date().timeIntervalSince1970,
                updatedCredentialsJSON: nil
            )
        }

        // Fallback: New-API / One-API token check via /api/user/self
        if let (st, d) = httpRequest(url: "\(cleanBase)/api/user/self", method: "GET", headers: headers, body: nil),
           st == 200,
           let root = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
           let u = root["data"] as? [String: Any],
           let quotaRaw = numberDouble(u["quota"]) {
            // One-API quota unit: 500,000 = $1
            let remaining = quotaRaw / 500_000.0
            let usedUSD = (numberDouble(u["used_quota"]) ?? 0) / 500_000.0
            let ref = max(1.0, budgetRef)
            let pct = max(0, min(100, (remaining / ref) * 100.0))
            let host = URL(string: cleanBase)?.host ?? "中转站"
            return AiQuotaProviderResult(
                providerId: "custom_relay",
                accountId: nil,
                accountLabel: (u["username"] as? String) ?? host,
                available: true,
                isBalanceBased: true,
                primary: AiQuotaWindowResult(label: "余额", remainingPercent: pct, resetEpoch: nil, resetText: String(format: "已用 $%.2f", usedUSD)),
                secondary: nil,
                balanceAmount: remaining,
                balanceCurrency: "USD",
                balanceTotalReference: ref,
                planLabel: host,
                statusMessage: nil,
                updatedEpoch: Date().timeIntervalSince1970,
                updatedCredentialsJSON: nil
            )
        }

        return unavailable("custom_relay", isBalance: true, message: "查询失败，请检查 Base URL 与 Key")
    }

    // MARK: - Phase 2 Total Billing Engine (Today / 30 Days / All-Time + Persistent Ledger)

    private struct BillingDayStat: Codable {
        var tokens: Int
        var costUSD: Double
    }

    private struct BillingFileCacheEntry: Codable {
        var mtime: Double
        var size: Int64
        var daily: [String: BillingDayStat] // date -> stat
    }

    private struct BillingLedgerFile: Codable {
        var version: Int
        /// Permanent daily ledger: [providerId: [yyyy-MM-dd: BillingDayStat]]
        /// Never shrinks historical days if original session logs are later pruned.
        var ledger: [String: [String: BillingDayStat]]
        /// Incremental file scan cache keyed by absolute file path
        var fileCache: [String: BillingFileCacheEntry]
    }

    private var billingLedgerURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("boringNotch/ai_billing_ledger.json")
    }

    func fetchBillingSummary(forceRescan: Bool = false) -> String {
        let now = Date()
        let cal = Calendar.current
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd"
        let todayKey = df.string(from: now)
        let start30Date = cal.date(byAdding: .day, value: -29, to: cal.startOfDay(for: now)) ?? now
        let start30Key = df.string(from: start30Date)

        var state = loadBillingLedger()
        var needsFullRebuild = forceRescan
        if state.version < 3 {
            // Version 3 fixes Antigravity per-step timestamp attribution via steps.metadata
            // and removes cross-day double-counting caused by file mtime fallback.
            state = BillingLedgerFile(version: 3, ledger: [:], fileCache: [:])
            needsFullRebuild = true
        }
        if needsFullRebuild {
            state.fileCache.removeAll()
        }

        let claudeDaily = scanClaudeBilling(fileCache: &state.fileCache)
        let codexDaily = scanCodexBilling(fileCache: &state.fileCache)
        let agyDaily = scanAntigravityBilling(fileCache: &state.fileCache)

        mergeProviderDaily(providerId: "claude", scanned: claudeDaily, overwriteScanned: needsFullRebuild, recentCutoffDay: start30Key, into: &state.ledger)
        mergeProviderDaily(providerId: "codex", scanned: codexDaily, overwriteScanned: needsFullRebuild, recentCutoffDay: start30Key, into: &state.ledger)
        mergeProviderDaily(providerId: "antigravity", scanned: agyDaily, overwriteScanned: needsFullRebuild, recentCutoffDay: start30Key, into: &state.ledger)

        saveBillingLedger(state)

        func aggregate(filter: (String) -> Bool) -> AiBillingPeriodTotals {
            var totalCost = 0.0
            var totalTokens = 0
            var byProv: [AiBillingProviderBreakdown] = []
            for pid in ["claude", "codex", "antigravity"] {
                guard let days = state.ledger[pid] else { continue }
                var pCost = 0.0
                var pTok = 0
                for (day, stat) in days where filter(day) {
                    pCost += stat.costUSD
                    pTok += stat.tokens
                }
                if pCost > 0.0001 || pTok > 0 {
                    byProv.append(AiBillingProviderBreakdown(providerId: pid, costUSD: pCost, tokens: pTok))
                    totalCost += pCost
                    totalTokens += pTok
                }
            }
            byProv.sort { $0.costUSD > $1.costUSD }
            return AiBillingPeriodTotals(costUSD: totalCost, tokens: totalTokens, byProvider: byProv)
        }

        let todayTotals = aggregate { $0 == todayKey }
        let last30Totals = aggregate { $0 >= start30Key && $0 <= todayKey }
        let allTimeTotals = aggregate { _ in true }

        // Build contiguous 30-day series (global + per-provider) for trend bar charts
        var daily30: [AiBillingDailyBucket] = []
        var daily30ByProvider: [String: [AiBillingDailyBucket]] = [:]
        let providerIds = Array(state.ledger.keys)
        for pid in providerIds {
            daily30ByProvider[pid] = []
        }

        for offset in stride(from: -29, through: 0, by: 1) {
            if let d = cal.date(byAdding: .day, value: offset, to: cal.startOfDay(for: now)) {
                let key = df.string(from: d)
                var cost = 0.0
                var toks = 0
                for pid in providerIds {
                    let s = state.ledger[pid]?[key]
                    let pCost = s?.costUSD ?? 0.0
                    let pToks = s?.tokens ?? 0
                    cost += pCost
                    toks += pToks
                    daily30ByProvider[pid, default: []].append(AiBillingDailyBucket(date: key, costUSD: pCost, tokens: pToks))
                }
                daily30.append(AiBillingDailyBucket(date: key, costUSD: cost, tokens: toks))
            }
        }

        let resp = AiBillingSummaryResponse(
            today: todayTotals,
            last30Days: last30Totals,
            allTime: allTimeTotals,
            daily30: daily30,
            daily30ByProvider: daily30ByProvider,
            scannedEpoch: now.timeIntervalSince1970
        )
        guard let data = try? JSONEncoder().encode(resp),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }

    private func loadBillingLedger() -> BillingLedgerFile {
        guard let data = try? Data(contentsOf: billingLedgerURL),
              let decoded = try? JSONDecoder().decode(BillingLedgerFile.self, from: data) else {
            return BillingLedgerFile(version: 3, ledger: [:], fileCache: [:])
        }
        return decoded
    }

    private func saveBillingLedger(_ state: BillingLedgerFile) {
        let dir = billingLedgerURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(state) {
            try? data.write(to: billingLedgerURL, options: .atomic)
        }
    }

    private func mergeProviderDaily(
        providerId: String,
        scanned: [String: BillingDayStat],
        overwriteScanned: Bool,
        recentCutoffDay: String,
        into ledger: inout [String: [String: BillingDayStat]]
    ) {
        if overwriteScanned {
            ledger[providerId] = scanned
            return
        }
        var existing = ledger[providerId] ?? [:]
        // For recent days (within 30-day active window), trust the freshly scanned data
        // so corrected timestamps or moved files never leave phantom stale days behind.
        for day in Array(existing.keys) where day >= recentCutoffDay {
            if scanned[day] == nil {
                existing.removeValue(forKey: day)
            }
        }
        for (day, stat) in scanned {
            if day >= recentCutoffDay {
                existing[day] = stat
            } else if let prev = existing[day] {
                // Keep max for archived days older than 30 days in case old logs were pruned
                existing[day] = BillingDayStat(
                    tokens: max(prev.tokens, stat.tokens),
                    costUSD: max(prev.costUSD, stat.costUSD)
                )
            } else {
                existing[day] = stat
            }
        }
        ledger[providerId] = existing
    }

    private func billingDayKey(fromEpoch epoch: Double) -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd"
        return df.string(from: Date(timeIntervalSince1970: epoch))
    }

    private func billingDayKey(fromISO iso: String?) -> String? {
        guard let ep = parseIsoEpoch(iso) else { return nil }
        return billingDayKey(fromEpoch: ep)
    }

    private func fileMeta(_ url: URL) -> (mtime: Double, size: Int64)? {
        guard let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let mdate = vals.contentModificationDate else {
            return nil
        }
        return (mdate.timeIntervalSince1970, Int64(vals.fileSize ?? 0))
    }

    private func accumulateDaily(_ map: [String: BillingDayStat], into total: inout [String: BillingDayStat]) {
        for (day, s) in map {
            var cur = total[day] ?? BillingDayStat(tokens: 0, costUSD: 0)
            cur.tokens += s.tokens
            cur.costUSD += s.costUSD
            total[day] = cur
        }
    }

    // MARK: - Billing Scanner 1: Claude Code (~/.claude/projects/**/*.jsonl)

    private func claudePricingPerToken(model: String) -> (input: Double, output: Double, cacheCreate: Double, cacheRead: Double) {
        let m = model.lowercased()
        if m.contains("synthetic") || m.isEmpty {
            return (0, 0, 0, 0)
        }
        if m.contains("fable") || m.contains("mythos") {
            return (10e-6, 50e-6, 12.5e-6, 1e-6)
        }
        if m.contains("opus-4-1") || m.contains("opus-4.1") || m.contains("opus-4-2025") || m.contains("opus-3") {
            return (15e-6, 75e-6, 18.75e-6, 1.5e-6)
        }
        if m.contains("opus") {
            // Claude Opus 4.5 / 4.6 / 5.x ($5 / $25 per MTok)
            return (5e-6, 25e-6, 6.25e-6, 5e-7)
        }
        if m.contains("haiku-4") || m.contains("haiku-5") {
            return (1e-6, 5e-6, 1.25e-6, 1e-7)
        }
        if m.contains("haiku") {
            return (8e-7, 4e-6, 1e-6, 8e-8)
        }
        // Sonnet 3.5 / 3.7 / 4 / 4.5 / 4.6
        return (3e-6, 15e-6, 3.75e-6, 3e-7)
    }

    private func scanClaudeBilling(fileCache: inout [String: BillingFileCacheEntry]) -> [String: BillingDayStat] {
        var total: [String: BillingDayStat] = [:]
        let root = URL(fileURLWithPath: NSHomeDirectory() + "/.claude/projects", isDirectory: true)
        guard FileManager.default.fileExists(atPath: root.path),
              let enumerator = FileManager.default.enumerator(
                at: root,
                includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
              ) else {
            return total
        }

        for case let url as URL in enumerator {
            guard url.pathExtension.lowercased() == "jsonl",
                  let meta = fileMeta(url) else { continue }
            let path = url.path
            if let cached = fileCache[path],
               abs(cached.mtime - meta.mtime) < 0.5,
               cached.size == meta.size {
                accumulateDaily(cached.daily, into: &total)
                continue
            }

            let perFile = parseClaudeJsonlFile(url: url, fallbackMtime: meta.mtime)
            fileCache[path] = BillingFileCacheEntry(mtime: meta.mtime, size: meta.size, daily: perFile)
            accumulateDaily(perFile, into: &total)
        }
        return total
    }

    private func parseClaudeJsonlFile(url: URL, fallbackMtime: Double) -> [String: BillingDayStat] {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        var daily: [String: BillingDayStat] = [:]
        var seenKeys = Set<String>()
        let fallbackDay = billingDayKey(fromEpoch: fallbackMtime)

        for line in raw.split(separator: "\n", omittingEmptySubsequences: true) {
            guard line.contains("\"input_tokens\""),
                  let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let msg = obj["message"] as? [String: Any],
                  let usage = msg["usage"] as? [String: Any] else { continue }

            let msgId = (msg["id"] as? String) ?? ""
            let reqId = (obj["requestId"] as? String) ?? ""
            if !msgId.isEmpty || !reqId.isEmpty {
                let dedup = "\(msgId)|\(reqId)"
                if !seenKeys.insert(dedup).inserted { continue }
            }

            let inputTok = Int(numberDouble(usage["input_tokens"]) ?? 0)
            let cacheCreateTok = Int(numberDouble(usage["cache_creation_input_tokens"]) ?? 0)
            let cacheReadTok = Int(numberDouble(usage["cache_read_input_tokens"]) ?? 0)
            let outputTok = Int(numberDouble(usage["output_tokens"]) ?? 0)
            let sumTok = inputTok + cacheCreateTok + cacheReadTok + outputTok
            guard sumTok > 0 else { continue }

            let model = (msg["model"] as? String) ?? "claude-sonnet-4"
            let rates = claudePricingPerToken(model: model)
            let cost = Double(inputTok) * rates.input
                + Double(cacheCreateTok) * rates.cacheCreate
                + Double(cacheReadTok) * rates.cacheRead
                + Double(outputTok) * rates.output

            let day = billingDayKey(fromISO: obj["timestamp"] as? String) ?? fallbackDay
            var cur = daily[day] ?? BillingDayStat(tokens: 0, costUSD: 0)
            cur.tokens += sumTok
            cur.costUSD += cost
            daily[day] = cur
        }
        return daily
    }

    // MARK: - Billing Scanner 2: Codex (~/.codex/sessions/**/*.jsonl)

    private func codexPricingPerToken(model: String) -> (input: Double, output: Double, cacheRead: Double) {
        let m = model.lowercased()
        if m.contains("nano") { return (5e-8, 4e-7, 5e-9) }
        if m.contains("mini") { return (2.5e-7, 2e-6, 2.5e-8) }
        if m.contains("5.2-pro") || m.contains("5.4-pro") { return (2.1e-5, 1.68e-4, 2.1e-6) }
        if m.contains("5-pro") { return (1.5e-5, 1.2e-4, 1.5e-6) }
        if m.contains("5.2") || m.contains("5.3") || m.contains("5.4") { return (1.75e-6, 1.4e-5, 1.75e-7) }
        if m.contains("gpt-5") || m.contains("codex") { return (1.25e-6, 1e-5, 1.25e-7) }
        if m.contains("o3") || m.contains("o4") { return (2e-6, 8e-6, 5e-7) }
        return (1.75e-6, 1.4e-5, 1.75e-7)
    }

    private func scanCodexBilling(fileCache: inout [String: BillingFileCacheEntry]) -> [String: BillingDayStat] {
        var total: [String: BillingDayStat] = [:]
        var scannedRolloutPaths = Set<String>()
        let home = NSHomeDirectory()

        for sub in ["/.codex/sessions", "/.codex/archived_sessions"] {
            let root = URL(fileURLWithPath: home + sub, isDirectory: true)
            guard FileManager.default.fileExists(atPath: root.path),
                  let enumerator = FileManager.default.enumerator(
                    at: root,
                    includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
                    options: [.skipsHiddenFiles]
                  ) else {
                continue
            }

            for case let url as URL in enumerator {
                guard url.pathExtension.lowercased() == "jsonl",
                      let meta = fileMeta(url) else { continue }
                let path = url.path
                scannedRolloutPaths.insert(path)
                if let cached = fileCache[path],
                   abs(cached.mtime - meta.mtime) < 0.5,
                   cached.size == meta.size {
                    accumulateDaily(cached.daily, into: &total)
                    continue
                }

                let perFile = parseCodexJsonlFile(url: url, fallbackMtime: meta.mtime)
                fileCache[path] = BillingFileCacheEntry(mtime: meta.mtime, size: meta.size, daily: perFile)
                accumulateDaily(perFile, into: &total)
            }
        }

        // Also scan ~/.codex/state_*.sqlite threads whose JSONL rollouts were already pruned/compacted
        let stateDaily = scanCodexStateSqlite(excludingPaths: scannedRolloutPaths)
        accumulateDaily(stateDaily, into: &total)

        return total
    }

    private func scanCodexStateSqlite(excludingPaths: Set<String>) -> [String: BillingDayStat] {
        let codexDir = NSHomeDirectory() + "/.codex"
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: codexDir) else { return [:] }
        let stateFiles = entries
            .filter { $0.hasPrefix("state_") && $0.hasSuffix(".sqlite") }
            .sorted()
        guard let latest = stateFiles.last else { return [:] }

        let dbPath = (codexDir as NSString).appendingPathComponent(latest)
        let fm = FileManager.default
        let hasWal = fm.fileExists(atPath: dbPath + "-wal")
        var openPath = dbPath
        var tempDir: URL? = nil
        if hasWal {
            let td = fm.temporaryDirectory.appendingPathComponent("lingyu_codex_state_\(UUID().uuidString)", isDirectory: true)
            if (try? fm.createDirectory(at: td, withIntermediateDirectories: true)) != nil {
                let dst = td.appendingPathComponent("state.sqlite").path
                if (try? fm.copyItem(atPath: dbPath, toPath: dst)) != nil {
                    try? fm.copyItem(atPath: dbPath + "-wal", toPath: dst + "-wal")
                    try? fm.copyItem(atPath: dbPath + "-shm", toPath: dst + "-shm")
                    openPath = dst
                    tempDir = td
                }
            }
        }
        defer { if let td = tempDir { try? fm.removeItem(at: td) } }

        var db: OpaquePointer?
        let openOK = (hasWal && tempDir != nil)
            ? (sqlite3_open_v2(openPath, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
            : (sqlite3_open_v2("file:\(openPath)?mode=ro&immutable=1", &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK)
        guard openOK, let db else {
            if let db { sqlite3_close(db) }
            return [:]
        }
        defer { sqlite3_close(db) }

        var stmt: OpaquePointer?
        let sql = "SELECT rollout_path, updated_at, tokens_used FROM threads WHERE tokens_used > 0"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [:] }
        defer { sqlite3_finalize(stmt) }

        var daily: [String: BillingDayStat] = [:]
        // Blended GPT-5 Codex effective rate (~80% cached input, ~15% uncached input, ~5% output ≈ $0.56 / 1M tokens)
        let blendedPerToken = 0.56e-6

        while sqlite3_step(stmt) == SQLITE_ROW {
            let rPath = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            if !rPath.isEmpty && excludingPaths.contains(rPath) { continue }
            let updatedSec = Double(sqlite3_column_int64(stmt, 1))
            let toks = Int(sqlite3_column_int64(stmt, 2))
            guard toks > 0, updatedSec > 1_500_000_000 else { continue }
            let day = billingDayKey(fromEpoch: updatedSec)
            var cur = daily[day] ?? BillingDayStat(tokens: 0, costUSD: 0)
            cur.tokens += toks
            cur.costUSD += Double(toks) * blendedPerToken
            daily[day] = cur
        }
        return daily
    }

    private func parseCodexJsonlFile(url: URL, fallbackMtime: Double) -> [String: BillingDayStat] {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        var daily: [String: BillingDayStat] = [:]
        let fallbackDay = billingDayKey(fromEpoch: fallbackMtime)
        var currentModel = "gpt-5.2-codex"
        var prevTotalInput = 0
        var prevTotalCached = 0
        var prevTotalOutput = 0

        for line in raw.split(separator: "\n", omittingEmptySubsequences: true) {
            let isTurnCtx = line.contains("\"turn_context\"")
            let isTokenCount = line.contains("\"token_count\"")
            guard isTurnCtx || isTokenCount,
                  let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let payload = obj["payload"] as? [String: Any] else { continue }

            if isTurnCtx {
                if let m = payload["model"] as? String, !m.isEmpty {
                    currentModel = m
                }
                continue
            }

            guard let info = payload["info"] as? [String: Any] else { continue }

            var dIn = 0
            var dCached = 0
            var dOut = 0

            if let tot = info["total_token_usage"] as? [String: Any] {
                let ti = Int(numberDouble(tot["input_tokens"]) ?? 0)
                let tc = Int(numberDouble(tot["cached_input_tokens"]) ?? 0)
                let to = Int(numberDouble(tot["output_tokens"]) ?? 0)
                if ti >= prevTotalInput && to >= prevTotalOutput {
                    dIn = ti - prevTotalInput
                    dCached = max(0, tc - prevTotalCached)
                    dOut = to - prevTotalOutput
                    prevTotalInput = ti
                    prevTotalCached = tc
                    prevTotalOutput = to
                } else if let last = info["last_token_usage"] as? [String: Any] {
                    dIn = Int(numberDouble(last["input_tokens"]) ?? 0)
                    dCached = Int(numberDouble(last["cached_input_tokens"]) ?? 0)
                    dOut = Int(numberDouble(last["output_tokens"]) ?? 0)
                    prevTotalInput = ti
                    prevTotalCached = tc
                    prevTotalOutput = to
                }
            } else if let last = info["last_token_usage"] as? [String: Any] {
                dIn = Int(numberDouble(last["input_tokens"]) ?? 0)
                dCached = Int(numberDouble(last["cached_input_tokens"]) ?? 0)
                dOut = Int(numberDouble(last["output_tokens"]) ?? 0)
            }

            let sumTok = dIn + dOut
            guard sumTok > 0 else { continue }
            let uncachedIn = max(0, dIn - dCached)
            let rates = codexPricingPerToken(model: currentModel)
            let cost = Double(uncachedIn) * rates.input
                + Double(dCached) * rates.cacheRead
                + Double(dOut) * rates.output

            let day = billingDayKey(fromISO: obj["timestamp"] as? String) ?? fallbackDay
            var cur = daily[day] ?? BillingDayStat(tokens: 0, costUSD: 0)
            cur.tokens += sumTok
            cur.costUSD += cost
            daily[day] = cur
        }
        return daily
    }

    // MARK: - Billing Scanner 3: Antigravity (~/.gemini/antigravity*/conversations/*.db)

    private func antigravityPricingPerToken(model: String) -> (input: Double, cacheRead: Double, output: Double) {
        let n = model.lowercased()
        if n.contains("opus") { return (15e-6, 1.5e-6, 75e-6) }
        if n.contains("sonnet") { return (3e-6, 3e-7, 15e-6) }
        if n.contains("haiku") { return (8e-7, 8e-8, 4e-6) }
        if n.contains("neon") || n.contains("ultra") { return (2.5e-6, 2.5e-7, 15e-6) }
        if n.contains("carbon") || n.contains("pro") { return (2e-6, 2e-7, 12e-6) }
        if n.contains("hydrogen") || n.contains("argon") { return (1.25e-6, 1.25e-7, 10e-6) }
        if n.contains("flash") || n.contains("lite") || n.contains("mini") { return (3e-7, 3e-8, 2.5e-6) }
        if n.contains("gpt") || n.contains("codex") || n.contains("o3") || n.contains("o4") { return (2.5e-6, 2.5e-7, 10e-6) }
        return (2e-6, 2e-7, 12e-6)
    }

    private func scanAntigravityBilling(fileCache: inout [String: BillingFileCacheEntry]) -> [String: BillingDayStat] {
        var total: [String: BillingDayStat] = [:]
        let home = NSHomeDirectory()
        let dirs = [
            home + "/.gemini/antigravity/conversations",
            home + "/.gemini/antigravity-ide/conversations",
            home + "/.gemini/antigravity-cli/conversations"
        ]
        let fm = FileManager.default
        for dir in dirs {
            guard let files = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for name in files where name.hasSuffix(".db") {
                let full = (dir as NSString).appendingPathComponent(name)
                let url = URL(fileURLWithPath: full)
                guard let meta = fileMeta(url) else { continue }
                // Also incorporate -wal mtime/size if present so live conversations refresh immediately
                let walURL = URL(fileURLWithPath: full + "-wal")
                let walMeta = fileMeta(walURL)
                let effMtime = max(meta.mtime, walMeta?.mtime ?? 0)
                let effSize = meta.size + (walMeta?.size ?? 0)

                if let cached = fileCache[full],
                   abs(cached.mtime - effMtime) < 0.5,
                   cached.size == effSize {
                    accumulateDaily(cached.daily, into: &total)
                    continue
                }

                let perFile = parseAntigravityConversationDB(dbPath: full, fallbackMtime: effMtime)
                fileCache[full] = BillingFileCacheEntry(mtime: effMtime, size: effSize, daily: perFile)
                accumulateDaily(perFile, into: &total)
            }
        }
        return total
    }

    private func parseAntigravityConversationDB(dbPath: String, fallbackMtime: Double) -> [String: BillingDayStat] {
        let fm = FileManager.default
        let hasWal = fm.fileExists(atPath: dbPath + "-wal")
        var openPath = dbPath
        var tempDir: URL? = nil

        if hasWal {
            let td = fm.temporaryDirectory.appendingPathComponent("lingyu_agy_\(UUID().uuidString)", isDirectory: true)
            if (try? fm.createDirectory(at: td, withIntermediateDirectories: true)) != nil {
                let dst = td.appendingPathComponent("conv.db").path
                if (try? fm.copyItem(atPath: dbPath, toPath: dst)) != nil {
                    try? fm.copyItem(atPath: dbPath + "-wal", toPath: dst + "-wal")
                    try? fm.copyItem(atPath: dbPath + "-shm", toPath: dst + "-shm")
                    openPath = dst
                    tempDir = td
                }
            }
        }
        defer {
            if let td = tempDir { try? fm.removeItem(at: td) }
        }

        var db: OpaquePointer?
        let openOK: Bool
        if hasWal && tempDir != nil {
            openOK = sqlite3_open_v2(openPath, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK
        } else {
            let uri = "file:\(openPath)?mode=ro&immutable=1"
            openOK = sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK
        }
        guard openOK, let db else {
            if let db { sqlite3_close(db) }
            return [:]
        }
        defer { sqlite3_close(db) }

        // First read step timestamps from `steps` table so every gen_metadata row is attributed
        // to the exact calendar day it occurred (matches agy-beautify telemetry.mjs).
        var stepTimeByIdx: [Int: Double] = [:]
        var lastStepSec: Double = 0
        var stepStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT idx, metadata FROM steps", -1, &stepStmt, nil) == SQLITE_OK, let stepStmt {
            defer { sqlite3_finalize(stepStmt) }
            while sqlite3_step(stepStmt) == SQLITE_ROW {
                let idx = Int(sqlite3_column_int64(stepStmt, 0))
                guard let ptr = sqlite3_column_blob(stepStmt, 1) else { continue }
                let len = Int(sqlite3_column_bytes(stepStmt, 1))
                guard len > 0, len <= 2 * 1024 * 1024 else { continue }
                let bytes = Array(UnsafeBufferPointer(start: ptr.assumingMemoryBound(to: UInt8.self), count: len))
                if let tsSec = decodeAntigravityStepTimestamp(bytes), tsSec > 1_500_000_000 {
                    stepTimeByIdx[idx] = tsSec
                    if tsSec > lastStepSec { lastStepSec = tsSec }
                }
            }
        }

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT data FROM gen_metadata", -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return [:]
        }
        defer { sqlite3_finalize(stmt) }

        var daily: [String: BillingDayStat] = [:]
        var seenResponseIDs = Set<String>()
        let fallbackDay = billingDayKey(fromEpoch: lastStepSec > 1_500_000_000 ? lastStepSec : fallbackMtime)

        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let ptr = sqlite3_column_blob(stmt, 0) else { continue }
            let len = Int(sqlite3_column_bytes(stmt, 0))
            guard len > 0, len <= 4 * 1024 * 1024 else { continue }
            let bytes = Array(UnsafeBufferPointer(start: ptr.assumingMemoryBound(to: UInt8.self), count: len))
            guard let turn = decodeAntigravityGenMetadata(bytes) else { continue }
            if let rid = turn.responseId, !rid.isEmpty {
                if !seenResponseIDs.insert(rid).inserted { continue }
            }
            let effectiveOut = turn.totalOut > 0 ? turn.totalOut : (turn.output + turn.reasoning)
            let sumTok = turn.newInput + turn.cacheRead + effectiveOut
            guard sumTok > 0 else { continue }

            let modelKey = turn.label.isEmpty ? turn.model : turn.label
            let rates = antigravityPricingPerToken(model: modelKey)
            let cost = Double(turn.newInput) * rates.input
                + Double(turn.cacheRead) * rates.cacheRead
                + Double(effectiveOut) * rates.output

            var resolvedEpoch: Double? = nil
            for si in turn.stepIndices {
                if let ts = stepTimeByIdx[si], ts > (resolvedEpoch ?? 0) {
                    resolvedEpoch = ts
                }
            }
            if resolvedEpoch == nil, let sec = turn.timestampSec {
                resolvedEpoch = Double(sec)
            }
            let day = resolvedEpoch.map { billingDayKey(fromEpoch: $0) } ?? fallbackDay
            var cur = daily[day] ?? BillingDayStat(tokens: 0, costUSD: 0)
            cur.tokens += sumTok
            cur.costUSD += cost
            daily[day] = cur
        }
        return daily
    }

    private struct AgyProtoTurn {
        var stepIndices: [Int] = []
        var newInput = 0
        var cacheRead = 0
        var totalOut = 0
        var output = 0
        var reasoning = 0
        var responseId: String? = nil
        var model = ""
        var label = ""
        var timestampSec: Int64? = nil
    }

    private func decodeAntigravityStepTimestamp(_ bytes: [UInt8]) -> Double? {
        func readVarint(_ slice: ArraySlice<UInt8>, idx: inout Int) -> UInt64? {
            var res: UInt64 = 0
            for shift in 0..<10 {
                guard idx < slice.endIndex else { return nil }
                let b = slice[idx]
                idx += 1
                res |= UInt64(b & 0x7F) << (shift * 7)
                if b & 0x80 == 0 { return res }
            }
            return nil
        }

        func readTimestampMsg(_ slice: ArraySlice<UInt8>) -> Double? {
            var idx = slice.startIndex
            var sec: UInt64 = 0
            var nano: UInt64 = 0
            while idx < slice.endIndex {
                guard let tag = readVarint(slice, idx: &idx) else { break }
                let num = Int(tag >> 3)
                let wire = Int(tag & 7)
                if wire == 0 {
                    guard let v = readVarint(slice, idx: &idx) else { break }
                    if num == 1 { sec = v }
                    else if num == 2 { nano = v }
                } else if wire == 1 {
                    guard idx + 8 <= slice.endIndex else { break }
                    idx += 8
                } else if wire == 2 {
                    guard let len64 = readVarint(slice, idx: &idx),
                          let len = Int(exactly: len64),
                          len >= 0, idx + len <= slice.endIndex else { break }
                    idx += len
                } else if wire == 5 {
                    guard idx + 4 <= slice.endIndex else { break }
                    idx += 4
                } else {
                    break
                }
            }
            guard sec > 1_500_000_000, sec < 2_500_000_000 else { return nil }
            return Double(sec) + Double(nano) / 1e9
        }

        var idx = bytes.startIndex
        var best: Double = 0
        let slice = bytes[...]
        while idx < slice.endIndex {
            guard let tag = readVarint(slice, idx: &idx) else { break }
            let num = Int(tag >> 3)
            let wire = Int(tag & 7)
            if wire == 0 {
                guard readVarint(slice, idx: &idx) != nil else { break }
            } else if wire == 1 {
                guard idx + 8 <= slice.endIndex else { break }
                idx += 8
            } else if wire == 2 {
                guard let len64 = readVarint(slice, idx: &idx),
                      let len = Int(exactly: len64),
                      len >= 0, idx + len <= slice.endIndex else { break }
                let sub = slice[idx..<(idx + len)]
                idx += len
                if num == 1 || num == 7 || num == 8, let ts = readTimestampMsg(sub) {
                    if ts > best { best = ts }
                }
            } else if wire == 5 {
                guard idx + 4 <= slice.endIndex else { break }
                idx += 4
            } else {
                break
            }
        }
        return best > 0 ? best : nil
    }

    private func decodeAntigravityGenMetadata(_ bytes: [UInt8]) -> AgyProtoTurn? {
        func readVarint(_ slice: ArraySlice<UInt8>, idx: inout Int) -> UInt64? {
            var res: UInt64 = 0
            for shift in 0..<10 {
                guard idx < slice.endIndex else { return nil }
                let b = slice[idx]
                idx += 1
                res |= UInt64(b & 0x7F) << (shift * 7)
                if b & 0x80 == 0 { return res }
            }
            return nil
        }

        func walkFields(_ slice: ArraySlice<UInt8>, visit: (Int, Int, UInt64?, ArraySlice<UInt8>?) -> Void) {
            var idx = slice.startIndex
            while idx < slice.endIndex {
                guard let tag = readVarint(slice, idx: &idx) else { return }
                let num = Int(tag >> 3)
                let wire = Int(tag & 7)
                if wire == 0 {
                    guard let v = readVarint(slice, idx: &idx) else { return }
                    visit(num, wire, v, nil)
                } else if wire == 1 {
                    guard idx + 8 <= slice.endIndex else { return }
                    idx += 8
                } else if wire == 2 {
                    guard let len64 = readVarint(slice, idx: &idx),
                          let len = Int(exactly: len64),
                          len >= 0, idx + len <= slice.endIndex else { return }
                    let sub = slice[idx..<(idx + len)]
                    idx += len
                    visit(num, wire, nil, sub)
                } else if wire == 5 {
                    guard idx + 4 <= slice.endIndex else { return }
                    idx += 4
                } else {
                    return
                }
            }
        }

        var turn = AgyProtoTurn()
        var foundChat = false

        walkFields(bytes[...]) { num, wire, val, sub in
            if num == 2 {
                if wire == 0, let v = val, let iv = Int(exactly: v) {
                    turn.stepIndices.append(iv)
                } else if wire == 2, let packed = sub {
                    var pIdx = packed.startIndex
                    while pIdx < packed.endIndex {
                        guard let v = readVarint(packed, idx: &pIdx), let iv = Int(exactly: v) else { break }
                        turn.stepIndices.append(iv)
                    }
                }
                return
            }
            guard num == 1, wire == 2, let chatSlice = sub else { return }
            foundChat = true
            walkFields(chatSlice) { cNum, cWire, _, cSub in
                guard cWire == 2, let data = cSub else { return }
                switch cNum {
                case 4: // Usage
                    walkFields(data) { uNum, uWire, uVal, uSub in
                        if uWire == 0, let v = uVal, let iv = Int(exactly: v) {
                            switch uNum {
                            case 2: turn.newInput = iv
                            case 3: turn.totalOut = iv
                            case 5: turn.cacheRead = iv
                            case 9: turn.reasoning = iv
                            case 10: turn.output = iv
                            default: break
                            }
                        } else if uWire == 2, uNum == 11, let rs = uSub,
                                  let s = String(bytes: rs, encoding: .utf8) {
                            turn.responseId = s
                        }
                    }
                case 9: // Generation -> optional Timestamp
                    walkFields(data) { gNum, gWire, _, gSub in
                        guard gNum == 4, gWire == 2, let tSub = gSub else { return }
                        walkFields(tSub) { tNum, tWire, tVal, _ in
                            if tNum == 1, tWire == 0, let sec = tVal, sec > 1_500_000_000, sec < 2_500_000_000 {
                                turn.timestampSec = Int64(sec)
                            }
                        }
                    }
                case 19:
                    if let s = String(bytes: data, encoding: .utf8) { turn.model = s }
                case 21:
                    if let s = String(bytes: data, encoding: .utf8) { turn.label = s }
                default:
                    break
                }
            }
        }

        return foundChat ? turn : nil
    }
}
