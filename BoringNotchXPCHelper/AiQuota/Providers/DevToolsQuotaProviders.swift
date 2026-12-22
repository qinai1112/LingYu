import CommonCrypto
import Darwin
import Foundation
import Security
import SQLite3

extension AiQuotaEngine {
    // MARK: - 9. OpenRouter (Official Credits / Key Info API)

    func fetchOpenRouter(apiKey: String?, budgetRef: Double) -> AiQuotaProviderResult {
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


    // MARK: 13. GitHub Copilot (/copilot_internal/user)

    func resolveCopilotToken(manualKey: String?) -> String? {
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

    func fetchCopilotAll(accounts: [AntigravityAccountPayload], manualKey: String?) -> [AiQuotaProviderResult] {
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

    func fetchCopilot(apiKey: String?, accountId: String? = nil, accountLabel: String? = nil, isActive: Bool? = nil) -> AiQuotaProviderResult {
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

    func resolveCursorCookie(manualCookie: String?) -> (cookie: String, email: String?)? {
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

    func fetchCursorAll(accounts: [AntigravityAccountPayload], manualCookie: String?) -> [AiQuotaProviderResult] {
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

    func fetchCursor(manualCookie: String?, accountId: String? = nil, accountLabel: String? = nil, isActive: Bool? = nil) -> AiQuotaProviderResult {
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

    func fetchCustomRelay(apiKey: String?, baseUrl: String?, budgetRef: Double) -> AiQuotaProviderResult {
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

}
