import CommonCrypto
import Darwin
import Foundation
import Security
import SQLite3

extension AiQuotaEngine {
    // MARK: - 1. Claude (Anthropic OAuth Usage · Multi-Account + Auto-Refresh)

    static let claudeOAuthClientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
    static let claudeOAuthRedirectURI = "https://console.anthropic.com/oauth/code/callback"
    static let codexOAuthClientID = "app_EMoamEEZ73f0CkXaXp7hrann"

    func readClaudeRawCredentials() -> String? {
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

    func readClaudeToken() -> String? {
        guard let raw = readClaudeRawCredentials() else { return nil }
        return extractClaudeCredentials(from: raw)?.accessToken
    }

    func extractClaudeCredentials(from rawStr: String) -> (accessToken: String, refreshToken: String?, email: String?, root: [String: Any])? {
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

    func refreshClaudeOAuthToken(refreshToken: String) -> (accessToken: String, refreshToken: String?, expiresAtMs: Double?)? {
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

    func fetchClaudeAll(accounts: [AntigravityAccountPayload]) -> [AiQuotaProviderResult] {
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

    func fetchClaudeAccount(_ acct: AntigravityAccountPayload, activeLocalToken: String?) -> AiQuotaProviderResult {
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

    func fetchClaude() -> AiQuotaProviderResult {
        guard let token = readClaudeToken() else {
            return unavailable("claude", isBalance: false, message: "未检测到 Claude Code 登录")
        }
        return fetchClaudeWithToken(token: token, accountId: nil, accountLabel: nil, isActive: nil, updatedCredsJSON: nil)
    }

    func fetchClaudeWithToken(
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

}
