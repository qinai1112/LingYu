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

final class AiQuotaEngine {
    static let shared = AiQuotaEngine()

    static let antigravityConsumerClientID = "1071006060591-tmhssin2h21lcre235vtolojh4g403ep.apps.googleusercontent.com"

    let queue = DispatchQueue(label: "com.lingyu.xpc.aiquota", attributes: .concurrent)
    let session: URLSession
    let noRedirectDelegate = NoRedirectDelegate()
    let noRedirectSession: URLSession

    let cacheLock = NSLock()
    var browserPasswordCache: [String: String] = [:]
    var browserDeniedUntil: [String: Date] = [:]
    var cachedAntigravityClient: (clientId: String, clientSecret: String)?
    var cachedAntigravityHubVersion: String?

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

    func encodeResponse(_ response: AiQuotaFetchResponse) -> String {
        guard let data = try? JSONEncoder().encode(response),
              let str = String(data: data, encoding: .utf8) else {
            return "{\"results\":[],\"fetchedEpoch\":0}"
        }
        return str
    }

    func fetchSingle(item: AiQuotaFetchRequestItem) -> [AiQuotaProviderResult] {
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

    func unavailable(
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

}
