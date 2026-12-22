import CommonCrypto
import Darwin
import Foundation
import Security
import SQLite3

extension AiQuotaEngine {
    // MARK: - 6. DeepSeek (Official Balance API)

    func fetchDeepSeek(apiKey: String?, budgetRef: Double) -> AiQuotaProviderResult {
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

    func fetchGlm(apiKey: String?, region: String) -> AiQuotaProviderResult {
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

    func fetchKimi(apiKey: String?, region: String, budgetRef: Double) -> AiQuotaProviderResult {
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


    // MARK: - Phase 2 Providers (7 New Providers)

    // MARK: 9. MiniMax (Coding Plan CN / Global)

    func fetchMiniMax(apiKey: String?, region: String) -> AiQuotaProviderResult {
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

    func fetchQwen(apiKey: String?, region: String) -> AiQuotaProviderResult {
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

    func fetchSiliconFlow(apiKey: String?, region: String, budgetRef: Double) -> AiQuotaProviderResult {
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

    func fetchDoubao(apiKey: String?, budgetRef: Double) -> AiQuotaProviderResult {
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

}
