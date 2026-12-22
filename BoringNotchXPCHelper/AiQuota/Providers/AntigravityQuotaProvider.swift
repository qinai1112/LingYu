import CommonCrypto
import Darwin
import Foundation
import Security
import SQLite3

extension AiQuotaEngine {
    // MARK: - 3. Antigravity (Gemini Models ONLY · Multi-Account OAuth + Local Daemon)

    struct AgCandidate {
        let pid: Int32
        let token: String
        let extPort: Int
        let isHub: Bool
        let isIde: Bool
    }

    func antigravityHubUserAgent() -> String {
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

    func compareSemver(_ lhs: String, _ rhs: String) -> Int {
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
    func parseAntigravityGeminiSummary(groups: [[String: Any]]) -> (primary: AiQuotaWindowResult, secondary: AiQuotaWindowResult?)? {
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

    func fetchAntigravityAll(accounts: [AntigravityAccountPayload]) -> [AiQuotaProviderResult] {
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

    func fetchAntigravityOAuthAccount(_ acct: AntigravityAccountPayload) -> AiQuotaProviderResult {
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

    func shortenGooglePlan(_ raw: String) -> String {
        let low = raw.lowercased()
        if low.contains("ultra") { return "Ultra" }
        if low.contains("pro") { return "Pro" }
        if low.contains("free") { return "Free" }
        return raw
    }

    func refreshGoogleOAuthToken(cred: [String: Any], refreshToken: String) -> (accessToken: String, expiryMs: Double?, idToken: String?)? {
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

    func discoverAntigravityCandidates() -> [AgCandidate] {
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

    func listeningPorts(for pid: Int32) -> [Int] {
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

    func callLocalAntigravityRPC(port: Int, tls: Bool, token: String, method: String) -> [String: Any]? {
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

    func fetchAntigravityLocal() -> AiQuotaProviderResult {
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

}
