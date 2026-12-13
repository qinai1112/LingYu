//
//  AiQuotaEngine.swift
//  BoringNotchXPCHelper
//
//  100% self-contained, unsandboxed AI quota collector for LingYu macOS.
//  Supports auto-detected local tools (Claude, Codex, Antigravity, Gemini CLI)
//  and API-key providers (DeepSeek, Zhipu GLM / Z.ai, Kimi / Moonshot, OpenRouter).
//  Zero external app dependencies; credentials are read in-memory only and never logged.
//

import Foundation

struct AiQuotaFetchRequestItem: Codable {
    let providerId: String
    let apiKey: String?
    let region: String? // "cn" or "global"
    let budgetReference: Double?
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
}

struct AiQuotaFetchResponse: Codable {
    let results: [AiQuotaProviderResult]
    let fetchedEpoch: Double
}

final class AiQuotaEngine {
    static let shared = AiQuotaEngine()

    private let queue = DispatchQueue(label: "com.lingyu.xpc.aiquota", attributes: .concurrent)
    private let session: URLSession

    private init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10
        cfg.timeoutIntervalForResource = 12
        cfg.waitsForConnectivity = false
        self.session = URLSession(configuration: cfg)
    }

    func fetchQuotas(requestJSON: String) -> String {
        let now = Date().timeIntervalSince1970
        guard let reqData = requestJSON.data(using: .utf8),
              let req = try? JSONDecoder().decode(AiQuotaFetchRequest.self, from: reqData) else {
            return encodeResponse(AiQuotaFetchResponse(results: [], fetchedEpoch: now))
        }

        let group = DispatchGroup()
        let lock = NSLock()
        var results: [AiQuotaProviderResult] = []

        for item in req.items {
            group.enter()
            queue.async { [weak self] in
                defer { group.leave() }
                guard let self else { return }
                let res = self.fetchSingle(item: item)
                lock.lock()
                results.append(res)
                lock.unlock()
            }
        }

        _ = group.wait(timeout: .now() + 14.0)
        // Preserve requested ordering
        let orderMap = Dictionary(uniqueKeysWithValues: req.items.enumerated().map { ($0.element.providerId, $0.offset) })
        results.sort { (orderMap[$0.providerId] ?? 999) < (orderMap[$1.providerId] ?? 999) }
        return encodeResponse(AiQuotaFetchResponse(results: results, fetchedEpoch: Date().timeIntervalSince1970))
    }

    private func encodeResponse(_ response: AiQuotaFetchResponse) -> String {
        guard let data = try? JSONEncoder().encode(response),
              let str = String(data: data, encoding: .utf8) else {
            return "{\"results\":[],\"fetchedEpoch\":0}"
        }
        return str
    }

    private func fetchSingle(item: AiQuotaFetchRequestItem) -> AiQuotaProviderResult {
        switch item.providerId {
        case "claude":
            return fetchClaude()
        case "codex":
            return fetchCodex()
        case "antigravity":
            return fetchAntigravity()
        case "gemini":
            return fetchGeminiCli()
        case "deepseek":
            return fetchDeepSeek(apiKey: item.apiKey, budgetRef: item.budgetReference ?? 100)
        case "glm":
            return fetchGlm(apiKey: item.apiKey, region: item.region ?? "cn")
        case "kimi":
            return fetchKimi(apiKey: item.apiKey, region: item.region ?? "cn", budgetRef: item.budgetReference ?? 100)
        case "openrouter":
            return fetchOpenRouter(apiKey: item.apiKey, budgetRef: item.budgetReference ?? 20)
        default:
            return unavailable(item.providerId, isBalance: false, message: "暂不支持的提供商")
        }
    }

    private func unavailable(_ id: String, isBalance: Bool, message: String) -> AiQuotaProviderResult {
        AiQuotaProviderResult(
            providerId: id,
            available: false,
            isBalanceBased: isBalance,
            primary: nil,
            secondary: nil,
            balanceAmount: nil,
            balanceCurrency: nil,
            balanceTotalReference: nil,
            planLabel: nil,
            statusMessage: message,
            updatedEpoch: Date().timeIntervalSince1970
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
            available: true,
            isBalanceBased: false,
            primary: five ?? seven,
            secondary: five != nil ? seven : nil,
            balanceAmount: nil,
            balanceCurrency: nil,
            balanceTotalReference: nil,
            planLabel: "Pro / Max",
            statusMessage: nil,
            updatedEpoch: Date().timeIntervalSince1970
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
            available: true,
            isBalanceBased: false,
            primary: fiveHour ?? weekly,
            secondary: fiveHour != nil ? weekly : nil,
            balanceAmount: nil,
            balanceCurrency: nil,
            balanceTotalReference: nil,
            planLabel: plan,
            statusMessage: nil,
            updatedEpoch: now
        )
    }

    // MARK: - 3. Antigravity (Local LanguageServer / Daemon 127.0.0.1)

    private struct AgCandidate {
        let pid: Int32
        let token: String
        let extPort: Int
        let isHub: Bool
        let isIde: Bool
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

    private func queryAntigravityEndpoint(port: Int, tls: Bool, token: String) -> [[String: Any]]? {
        let scheme = tls ? "https" : "http"
        let url = "\(scheme)://127.0.0.1:\(port)/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary"
        var args = ["-sS", "--max-time", "4"]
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
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let resp = root["response"] as? [String: Any],
              let groups = resp["groups"] as? [[String: Any]] else {
            return nil
        }
        var buckets: [[String: Any]] = []
        for g in groups {
            if let bs = g["buckets"] as? [[String: Any]] {
                buckets.append(contentsOf: bs)
            }
        }
        return buckets.isEmpty ? nil : buckets
    }

    private func fetchAntigravity() -> AiQuotaProviderResult {
        let candidates = discoverAntigravityCandidates()
        guard !candidates.isEmpty else {
            return unavailable("antigravity", isBalance: false, message: "需打开 Antigravity 应用")
        }

        var foundBuckets: [[String: Any]]?
        outer: for cand in candidates {
            var ports = listeningPorts(for: cand.pid)
            if cand.extPort > 0 {
                ports.removeAll { $0 == cand.extPort }
                ports.insert(cand.extPort, at: 0)
            }
            let tlsOrder = cand.isHub ? [false, true] : [true, false]
            for p in ports.prefix(5) {
                for tls in tlsOrder {
                    if let buckets = queryAntigravityEndpoint(port: p, tls: tls, token: cand.token) {
                        foundBuckets = buckets
                        break outer
                    }
                }
            }
        }

        guard let buckets = foundBuckets else {
            return unavailable("antigravity", isBalance: false, message: "本地服务未响应")
        }

        struct BucketParsed {
            let id: String
            let remainingPct: Double
            let resetEpoch: Double?
        }

        let parsed: [BucketParsed] = buckets.compactMap { b in
            let bid = (b["bucketId"] as? String) ?? (b["bucket_id"] as? String) ?? "pool"
            let resetStr = (b["resetTime"] as? String) ?? (b["reset_time"] as? String)
            let resetEpoch = parseIsoEpoch(resetStr)
            let frac: Double
            if let f = numberDouble(b["remainingFraction"]) ?? numberDouble(b["remaining_fraction"]) {
                frac = f
            } else {
                // proto3 omits 0.0: has resetTime => exhausted (0.0), otherwise full (1.0)
                frac = (resetEpoch != nil && (resetEpoch ?? 0) > 0) ? 0.0 : 1.0
            }
            return BucketParsed(id: bid, remainingPct: max(0, min(100, frac * 100.0)), resetEpoch: resetEpoch)
        }

        guard !parsed.isEmpty else {
            return unavailable("antigravity", isBalance: false, message: "暂无配额池数据")
        }

        // Surface the tightest bucket (lowest remaining) as primary, and a distinct secondary if available
        let sorted = parsed.sorted { $0.remainingPct < $1.remainingPct }
        let primaryBucket = sorted[0]
        let secondaryBucket = sorted.count > 1 ? sorted.last : nil

        let primaryWin = AiQuotaWindowResult(
            label: "当前池",
            remainingPercent: primaryBucket.remainingPct,
            resetEpoch: primaryBucket.resetEpoch,
            resetText: nil
        )
        let secondaryWin: AiQuotaWindowResult? = secondaryBucket.map {
            AiQuotaWindowResult(label: "备用池", remainingPercent: $0.remainingPct, resetEpoch: $0.resetEpoch, resetText: nil)
        }

        return AiQuotaProviderResult(
            providerId: "antigravity",
            available: true,
            isBalanceBased: false,
            primary: primaryWin,
            secondary: secondaryWin,
            balanceAmount: nil,
            balanceCurrency: nil,
            balanceTotalReference: nil,
            planLabel: "本地服务",
            statusMessage: nil,
            updatedEpoch: Date().timeIntervalSince1970
        )
    }

    // MARK: - 4. Gemini CLI (Local OAuth Credentials)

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
            available: true,
            isBalanceBased: false,
            primary: primary,
            secondary: secondary,
            balanceAmount: nil,
            balanceCurrency: nil,
            balanceTotalReference: nil,
            planLabel: "Gemini CLI",
            statusMessage: nil,
            updatedEpoch: Date().timeIntervalSince1970
        )
    }

    // MARK: - 5. DeepSeek (Official Balance API)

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
            updatedEpoch: Date().timeIntervalSince1970
        )
    }

    // MARK: - 6. Zhipu GLM / Z.ai (Coding Plan Quota Monitor)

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
            available: true,
            isBalanceBased: false,
            primary: tokenWin ?? secondaryWin,
            secondary: tokenWin != nil ? secondaryWin : nil,
            balanceAmount: nil,
            balanceCurrency: nil,
            balanceTotalReference: nil,
            planLabel: region == "global" ? "Z.ai" : "智谱 Coding",
            statusMessage: nil,
            updatedEpoch: Date().timeIntervalSince1970
        )
    }

    // MARK: - 7. Kimi / Moonshot (Official Balance API)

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
            updatedEpoch: Date().timeIntervalSince1970
        )
    }

    // MARK: - 8. OpenRouter (Official Credits / Key Info API)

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

        // Try /v1/credits first (Management / Full account credits)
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
                updatedEpoch: Date().timeIntervalSince1970
            )
        }

        // Fallback: /v1/auth/key (works for standard inference API keys)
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
            updatedEpoch: Date().timeIntervalSince1970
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
