import CommonCrypto
import Darwin
import Foundation
import Security
import SQLite3

extension AiQuotaEngine {
    // MARK: - 2. Codex (ChatGPT WHAM Usage · Multi-Account + Auto-Refresh)

    struct ParsedCodexAuth {
        let accessToken: String
        let refreshToken: String?
        let idToken: String?
        let accountId: String?
        let email: String?
        let root: [String: Any]
    }

    func readCodexRawAuth() -> String? {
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

    func extractCodexAuthFull(from jsonStr: String) -> ParsedCodexAuth? {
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

    func refreshCodexOAuthToken(refreshToken: String) -> (accessToken: String, refreshToken: String?, idToken: String?)? {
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

    func fetchCodexAll(accounts: [AntigravityAccountPayload]) -> [AiQuotaProviderResult] {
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

    func fetchCodexAccount(_ acct: AntigravityAccountPayload, localAuth: ParsedCodexAuth?) -> AiQuotaProviderResult {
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

    func fetchCodex() -> AiQuotaProviderResult {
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

    func fetchCodexWithToken(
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

}
