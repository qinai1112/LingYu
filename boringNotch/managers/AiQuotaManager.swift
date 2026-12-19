//
//  AiQuotaManager.swift
//  boringNotch
//
//  Main-app state manager for LingYu's self-contained AI Quota Dashboard.
//  Zero external app dependency; calls BoringNotchXPCHelper for unsandboxed
//  local/API/browser-cookie/OAuth probes, stores user API keys & multi-account
//  OAuth credentials securely in macOS Keychain, and honors the master toggle
//  with true zero overhead when disabled.
//

import AppKit
import Combine
import CommonCrypto
import Darwin
import Defaults
import Foundation
import Security
import SwiftUI
import WidgetKit

enum MediaDeckSubMode: String, CaseIterable {
    case controls
    case aiQuota

    var title: String {
        switch self {
        case .controls: return "视听控制"
        case .aiQuota: return "AI 额度"
        }
    }
}

enum AiQuotaProviderId: String, CaseIterable, Codable, Identifiable {
    case claude
    case codex
    case antigravity
    case geminiWeb = "gemini_web"
    case gemini
    case copilot
    case cursor
    case deepseek
    case glm
    case kimi
    case minimax
    case qwen
    case siliconflow
    case doubao
    case openrouter
    case customRelay = "custom_relay"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .antigravity: return "Antigravity"
        case .geminiWeb: return "Gemini 应用"
        case .gemini: return "Gemini CLI"
        case .copilot: return "GitHub Copilot"
        case .cursor: return "Cursor"
        case .deepseek: return "DeepSeek"
        case .glm: return "智谱 GLM"
        case .kimi: return "Kimi"
        case .minimax: return "MiniMax"
        case .qwen: return "通义千问"
        case .siliconflow: return "硅基流动"
        case .doubao: return "豆包方舟"
        case .openrouter: return "OpenRouter"
        case .customRelay: return "自定义中转站"
        }
    }

    var cardDisplayName: String {
        switch self {
        case .geminiWeb: return "Gemini"
        case .copilot: return "Copilot"
        case .customRelay: return "中转站"
        default: return displayName
        }
    }

    var shortName: String {
        switch self {
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .antigravity: return "AGY"
        case .geminiWeb: return "Gemini"
        case .gemini: return "G-CLI"
        case .copilot: return "Copilot"
        case .cursor: return "Cursor"
        case .deepseek: return "DS"
        case .glm: return "GLM"
        case .kimi: return "Kimi"
        case .minimax: return "MiniMax"
        case .qwen: return "Qwen"
        case .siliconflow: return "硅基"
        case .doubao: return "豆包"
        case .openrouter: return "OR"
        case .customRelay: return "中转"
        }
    }

    var categoryLabel: String {
        switch self {
        case .claude, .codex, .antigravity, .gemini, .copilot, .cursor: return "本机自动探测"
        case .geminiWeb: return "桌面 / 网页端"
        case .deepseek, .glm, .kimi, .minimax, .qwen, .siliconflow, .doubao: return "国内主流模型"
        case .openrouter, .customRelay: return "聚合与中转"
        }
    }

    var requiresApiKey: Bool {
        switch self {
        case .claude, .codex, .antigravity, .geminiWeb, .gemini, .copilot, .cursor: return false
        case .deepseek, .glm, .kimi, .minimax, .qwen, .siliconflow, .doubao, .openrouter, .customRelay: return true
        }
    }

    var supportsOptionalCookie: Bool {
        self == .geminiWeb || self == .cursor
    }

    var supportsWebLogin: Bool {
        self == .geminiWeb
    }

    var supportsOptionalToken: Bool {
        self == .copilot
    }

    var requiresBaseUrl: Bool {
        self == .customRelay
    }

    var supportsMultiAccount: Bool {
        switch self {
        case .antigravity, .codex, .claude, .gemini, .copilot, .cursor:
            return true
        default:
            return false
        }
    }

    var supportsBrowserOAuthLogin: Bool {
        self == .antigravity || self == .codex || self == .gemini
    }

    var supportsCodePasteOAuthLogin: Bool {
        self == .claude
    }

    var supportsLocalAccountImport: Bool {
        self == .codex || self == .claude || self == .gemini || self == .copilot || self == .cursor
    }

    var supportsManualAccountAdd: Bool {
        self == .copilot || self == .cursor || self == .claude || self == .codex
    }

    var supportsRegion: Bool {
        self == .glm || self == .kimi || self == .minimax || self == .qwen || self == .siliconflow
    }

    var isBalanceBased: Bool {
        self == .deepseek || self == .kimi || self == .siliconflow || self == .openrouter || self == .customRelay
    }

    var defaultEnabledByDefault: Bool {
        switch self {
        case .claude, .codex, .antigravity, .geminiWeb, .gemini, .copilot, .cursor: return true
        default: return false
        }
    }

    var defaultBudgetReference: Double {
        switch self {
        case .deepseek, .kimi, .siliconflow, .doubao: return 100.0
        case .openrouter: return 20.0
        case .customRelay: return 50.0
        default: return 100.0
        }
    }

    var setupHint: String {
        switch self {
        case .claude: return "自动读取 Claude Code 登录凭据（5小时 + 7天双窗口），支持多账号登录与排序"
        case .codex: return "自动读取 ~/.codex/auth.json 或钥匙串，支持浏览器 OAuth 登录多个账号"
        case .antigravity: return "仅监测 Gemini 模型配额（外环 5 小时 / 内环 7 天），支持多账号登录"
        case .geminiWeb: return "与 Gemini Mac 桌面端 / 网页端共享同一 Google 账号配额，点击下方一键登录即可"
        case .gemini: return "自动读取 ~/.gemini/oauth_creds.json，支持多账号登录与额度监控"
        case .copilot: return "自动读取本机 Copilot / gh 登录令牌，支持添加多个 GitHub 账号"
        case .cursor: return "自动读取本机 Cursor 客户端登录状态，支持添加多个账号 Cookie"
        case .deepseek: return "填写 DeepSeek API Key，查询官方余额并按参考预算显示电量环"
        case .glm: return "填写智谱 Coding Plan / Z.ai API Key，查询 5 小时与工具额度"
        case .kimi: return "填写 Moonshot (Kimi) API Key，支持国内 .cn / 国际 .ai 节点"
        case .minimax: return "填写 MiniMax Coding Plan API Key，支持国内 minimaxi.com / 国际 minimax.io"
        case .qwen: return "填写阿里云百炼 API Key（留空则自动探测 Qwen CLI 登录态）"
        case .siliconflow: return "填写硅基流动 API Key，查询总余额 / 充值余额 / 赠金（.cn / .com）"
        case .doubao: return "填写火山方舟 ARK API Key，验证并监测方舟模型可用状态"
        case .openrouter: return "填写 OpenRouter Management Key 或普通 Key，查询剩余美元额度"
        case .customRelay: return "填写 One-API / New-API 等兼容中转站的 Base URL 与 API Key，查询余额"
        }
    }

    var brandColor: Color {
        switch self {
        case .claude: return Color(red: 0.98, green: 0.45, blue: 0.09)      // #F97316
        case .codex: return Color(red: 0.22, green: 0.74, blue: 0.97)       // #38BDF8
        case .antigravity: return Color(red: 0.38, green: 0.73, blue: 0.49) // #60BA7E
        case .geminiWeb: return Color(red: 0.26, green: 0.52, blue: 0.96)   // #4285F4
        case .gemini: return Color(red: 0.35, green: 0.62, blue: 0.98)      // #599EFA
        case .copilot: return Color(red: 0.06, green: 0.73, blue: 0.51)     // #10B981
        case .cursor: return Color(red: 0.39, green: 0.40, blue: 0.95)      // #6366F1
        case .deepseek: return Color(red: 0.30, green: 0.42, blue: 1.00)    // #4D6BFE
        case .glm: return Color(red: 0.15, green: 0.39, blue: 0.92)         // #2563EB
        case .kimi: return Color(red: 0.02, green: 0.71, blue: 0.83)        // #06B6D4
        case .minimax: return Color(red: 0.93, green: 0.28, blue: 0.60)     // #EC4899
        case .qwen: return Color(red: 0.96, green: 0.62, blue: 0.04)        // #F59E0B
        case .siliconflow: return Color(red: 0.55, green: 0.36, blue: 0.96) // #8B5CF6
        case .doubao: return Color(red: 0.08, green: 0.72, blue: 0.65)      // #14B8A6
        case .openrouter: return Color(red: 0.85, green: 0.27, blue: 0.94)  // #D946EF
        case .customRelay: return Color(red: 0.92, green: 0.70, blue: 0.03) // #EAB308
        }
    }

    var brandHex: String {
        switch self {
        case .claude: return "#F97316"
        case .codex: return "#38BDF8"
        case .antigravity: return "#60BA7E"
        case .geminiWeb: return "#4285F4"
        case .gemini: return "#599EFA"
        case .copilot: return "#10B981"
        case .cursor: return "#6366F1"
        case .deepseek: return "#4D6BFE"
        case .glm: return "#2563EB"
        case .kimi: return "#06B6D4"
        case .minimax: return "#EC4899"
        case .qwen: return "#F59E0B"
        case .siliconflow: return "#8B5CF6"
        case .doubao: return "#14B8A6"
        case .openrouter: return "#D946EF"
        case .customRelay: return "#EAB308"
        }
    }

    var iconAssetName: String {
        switch self {
        case .claude: return "AiProviderClaude"
        case .codex: return "AiProviderCodex"
        case .antigravity: return "AiProviderAntigravity"
        case .geminiWeb, .gemini: return "AiProviderGemini"
        case .copilot: return "AiProviderCopilot"
        case .cursor: return "AiProviderCursor"
        case .deepseek: return "AiProviderDeepSeek"
        case .glm: return "AiProviderGlm"
        case .kimi: return "AiProviderKimi"
        case .minimax: return "AiProviderMiniMax"
        case .qwen: return "AiProviderQwen"
        case .siliconflow: return "AiProviderSiliconFlow"
        case .doubao: return "AiProviderDoubao"
        case .openrouter: return "AiProviderOpenRouter"
        case .customRelay: return "AiProviderRelay"
        }
    }

    var symbolName: String {
        switch self {
        case .claude: return "sparkles"
        case .codex: return "chevron.left.forwardslash.chevron.right"
        case .antigravity: return "atom"
        case .geminiWeb, .gemini: return "wand.and.stars"
        case .copilot: return "airplane"
        case .cursor: return "cursorarrow.rays"
        case .deepseek: return "water.waves"
        case .glm: return "cpu"
        case .kimi: return "moon.stars.fill"
        case .minimax: return "waveform"
        case .qwen: return "hexagon"
        case .siliconflow: return "bolt.fill"
        case .doubao: return "bubble.left.and.bubble.right.fill"
        case .openrouter: return "point.3.connected.trianglepath.dotted"
        case .customRelay: return "network"
        }
    }
}

struct AiQuotaProviderConfig: Codable, Equatable, Identifiable {
    var providerId: String
    var enabled: Bool
    var region: String // "cn" or "global"
    var budgetReference: Double
    var baseUrl: String? = nil

    var id: String { providerId }
}

enum AiQuotaDeckViewMode: String {
    case rings
    case billing
    case live
}

enum AiBillingPeriod: String, CaseIterable, Identifiable {
    case today
    case last30Days
    case allTime

    var id: String { rawValue }
    var title: String {
        switch self {
        case .today: return "今日"
        case .last30Days: return "近30天"
        case .allTime: return "全部"
        }
    }
}

struct AiBillingProviderItem: Codable, Equatable, Identifiable {
    let providerId: String
    let costUSD: Double
    let tokens: Int

    var id: String { providerId }
    var provider: AiQuotaProviderId? { AiQuotaProviderId(rawValue: providerId) }
}

struct AiBillingPeriodTotals: Codable, Equatable {
    let costUSD: Double
    let tokens: Int
    let byProvider: [AiBillingProviderItem]
}

struct AiBillingDailyBucket: Codable, Equatable, Identifiable {
    let date: String
    let costUSD: Double
    let tokens: Int

    var id: String { date }
}

struct AiBillingSummary: Codable, Equatable {
    let today: AiBillingPeriodTotals
    let last30Days: AiBillingPeriodTotals
    let allTime: AiBillingPeriodTotals
    let daily30: [AiBillingDailyBucket]
    let daily30ByProvider: [String: [AiBillingDailyBucket]]?
    let scannedEpoch: Double

    func totals(for period: AiBillingPeriod) -> AiBillingPeriodTotals {
        switch period {
        case .today: return today
        case .last30Days: return last30Days
        case .allTime: return allTime
        }
    }

    /// Returns this specific provider's own 30-day daily buckets (never conflated with other providers).
    func daily30(forProvider providerId: String) -> [AiBillingDailyBucket]? {
        let key = providerId.lowercased()
        if let buckets = daily30ByProvider?[key], buckets.contains(where: { $0.tokens > 0 || $0.costUSD > 0 }) {
            return buckets
        }
        return nil
    }

    func providerBreakdown(for providerId: String, period: AiBillingPeriod) -> AiBillingProviderItem? {
        let key = providerId.lowercased()
        return totals(for: period).byProvider.first(where: { $0.providerId.lowercased() == key })
    }
}

struct AntigravityAccountRecord: Codable, Equatable, Identifiable {
    let id: String
    var email: String
    var label: String

    var shortDisplayName: String {
        let base = email.isEmpty ? label : email
        if let at = base.firstIndex(of: "@") {
            let prefix = String(base[..<at])
            if !prefix.isEmpty { return prefix }
        }
        return base
    }
}

struct AiQuotaWindow: Codable, Equatable {
    let label: String
    let remainingPercent: Double
    let resetEpoch: Double?
    let resetText: String?

    var usedPercent: Double {
        max(0, min(100, 100.0 - remainingPercent))
    }

    func formattedResetCountdown(at now: Date = Date()) -> String {
        if let text = resetText, !text.isEmpty {
            return text
        }
        guard let epoch = resetEpoch, epoch > 0 else { return "" }
        let delta = epoch - now.timeIntervalSince1970
        if delta <= 30 { return "即将恢复" }
        let totalMins = Int(ceil(delta / 60.0))
        if totalMins < 60 {
            return "\(totalMins)m 后恢复"
        }
        let hours = totalMins / 60
        let mins = totalMins % 60
        if hours < 48 {
            return mins > 0 ? "\(hours)h \(mins)m" : "\(hours)h"
        }
        let days = hours / 24
        let remH = hours % 24
        return remH > 0 ? "\(days)天\(remH)h" : "\(days)天"
    }
}

struct AiQuotaSnapshotItem: Codable, Equatable, Identifiable {
    let providerId: String
    let accountId: String?
    var accountLabel: String?
    var available: Bool
    let isBalanceBased: Bool
    var primary: AiQuotaWindow?
    var secondary: AiQuotaWindow?
    let balanceAmount: Double?
    let balanceCurrency: String?
    let balanceTotalReference: Double?
    let planLabel: String?
    let statusMessage: String?
    let updatedEpoch: Double
    let updatedCredentialsJSON: String?
    var cachedSince: Double? = nil
    var previouslyAvailable: Bool? = nil
    var isActiveAccount: Bool? = nil

    var id: String {
        if let aid = accountId, !aid.isEmpty {
            return "\(providerId):\(aid)"
        }
        return providerId
    }

    var provider: AiQuotaProviderId? {
        AiQuotaProviderId(rawValue: providerId)
    }

    var shortAccountTag: String? {
        guard let lbl = accountLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !lbl.isEmpty else {
            return nil
        }
        if let at = lbl.firstIndex(of: "@") {
            let prefix = String(lbl[..<at])
            if !prefix.isEmpty { return prefix }
        }
        return lbl
    }

    var cardTitle: String {
        if accountId != nil, let tag = shortAccountTag {
            return tag
        }
        return provider?.cardDisplayName ?? providerId
    }

    var alertDisplayName: String {
        let base = provider?.cardDisplayName ?? providerId
        if accountId != nil, let tag = shortAccountTag {
            return "\(base) (\(tag))"
        }
        return base
    }

    var primaryRemainingPercent: Double {
        primary?.remainingPercent ?? 0
    }

    var lowestRemainingPercent: Double {
        let p = primary?.remainingPercent ?? 100
        let s = secondary?.remainingPercent ?? 100
        return min(p, s)
    }

    func formattedCenterText(showRemaining: Bool) -> String {
        guard available else { return "—" }
        if isBalanceBased, let bal = balanceAmount {
            let sym = (balanceCurrency == "USD") ? "$" : "¥"
            if bal >= 1000 {
                return "\(sym)\(Int(round(bal)))"
            } else if bal >= 100 {
                return String(format: "%@%.0f", sym, bal)
            } else {
                return String(format: "%@%.1f", sym, bal)
            }
        }
        let val = showRemaining ? primaryRemainingPercent : (100.0 - primaryRemainingPercent)
        return (cachedSince == nil ? "" : "≈") + "\(Int(round(val)))%"
    }
}

enum AiQuotaAlertKind: String, Equatable {
    case low
    case restored
}

struct AiLowQuotaAlert: Equatable {
    let providerId: String
    let providerName: String
    let remainingPercent: Int
    let resetHint: String
    let kind: AiQuotaAlertKind
    let windowLabel: String

    init(
        providerId: String,
        providerName: String,
        remainingPercent: Int,
        resetHint: String,
        kind: AiQuotaAlertKind = .low,
        windowLabel: String = ""
    ) {
        self.providerId = providerId
        self.providerName = providerName
        self.remainingPercent = remainingPercent
        self.resetHint = resetHint
        self.kind = kind
        self.windowLabel = windowLabel
    }
}

private struct AntigravityAccountBridgePayload: Codable {
    let id: String
    let email: String?
    let label: String?
    let credentialsJSON: String
}

private struct AiQuotaBridgeRequestItem: Codable {
    let providerId: String
    let apiKey: String?
    let region: String?
    let budgetReference: Double?
    let baseUrl: String?
    let antigravityAccounts: [AntigravityAccountBridgePayload]?
    let accounts: [AntigravityAccountBridgePayload]?
}

private struct AiQuotaBridgeRequest: Codable {
    let items: [AiQuotaBridgeRequestItem]
}

private struct AiQuotaBridgeResponse: Codable {
    let results: [AiQuotaSnapshotItem]
    let fetchedEpoch: Double
}

private struct ImportedAntigravityDTO: Codable {
    let id: String
    let email: String
    let label: String
    let credentialsJSON: String
}

private struct AntigravityOAuthReplyDTO: Codable {
    let ok: Bool
    let email: String?
    let credentialsJSON: String?
    let error: String?
}

@MainActor
final class AiQuotaManager: ObservableObject {
    static let shared = AiQuotaManager()

    @Published var activeDeckSubMode = MediaDeckSubMode(rawValue: UserDefaults.standard.string(forKey: "island.deck") ?? "") ?? .controls {
        didSet { UserDefaults.standard.set(activeDeckSubMode.rawValue, forKey: "island.deck") }
    }
    @Published var deckViewMode = AiQuotaDeckViewMode(rawValue: UserDefaults.standard.string(forKey: "island.quota") ?? "") ?? .rings {
        didSet { UserDefaults.standard.set(deckViewMode.rawValue, forKey: "island.quota") }
    }
    @Published var billingPeriod: AiBillingPeriod = .today
    @Published var billingCurrencyCNY: Bool = false {
        didSet { publishWidgetSnapshot() }
    }
    @Published private(set) var billingSummary: AiBillingSummary? = nil
    @Published private(set) var isRefreshingBilling: Bool = false
    @Published private(set) var providerConfigs: [AiQuotaProviderConfig] = []
    @Published private(set) var antigravityAccounts: [AntigravityAccountRecord] = []
    @Published private(set) var providerAccounts: [String: [AntigravityAccountRecord]] = [:]
    @Published private(set) var snapshots: [AiQuotaSnapshotItem] = []
    @Published private(set) var isRefreshing: Bool = false
    @Published private(set) var isLoggingInAntigravity: Bool = false
    @Published private(set) var loggingInProviderId: String? = nil
    @Published private(set) var lastUpdated: Date? = nil
    @Published private(set) var lowQuotaBanner: AiLowQuotaAlert? = nil
    @Published private(set) var lastTestFeedback: [String: String] = [:]

    private let keychainService = "com.lingyu.aiquota.apikeys"
    private let codexBarAutoImportKey = "aiQuotaCodexBarAutoImportedV1"
    private var pollTimer: Timer?
    private var pollingSuspended = false
    private var startupRefreshPending = false
    private var bannerDismissTask: Task<Void, Never>?
    private var lastAlertTimestamps: [String: Date] = [:]
    private var lastObservedWindowRemaining: [String: Double] = [:]
    private var pendingAlertsQueue: [AiLowQuotaAlert] = []
    private var defaultsCancellables: Set<AnyCancellable> = []

    private var configFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("boringNotch/ai_quota_config.json")
    }

    private var accountsFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("boringNotch/ai_quota_antigravity_accounts.json")
    }

    private var providerAccountsFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("boringNotch/ai_quota_provider_accounts.json")
    }

    private var cacheFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("boringNotch/ai_quota_cache.json")
    }

    private var billingCacheFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("boringNotch/ai_billing_cache.json")
    }

    private init() {
        loadConfigsFromDisk()
        loadAntigravityAccountsFromDisk()
        loadProviderAccountsFromDisk()
        loadCacheFromDisk()
        seedAlertBaselines(from: snapshots)
        loadBillingCacheFromDisk()
        observeSettings()
        publishWidgetSnapshot()
        if Defaults[.aiQuotaEnabled] {
            schedulePolling()
            startupRefreshPending = true
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(1.8))
                await self?.runStartupRefresh()
            }
        }
    }

    // MARK: - Total Billing Formatting & Refresh

    var billingPillLabel: String {
        guard let summary = billingSummary else { return "总账单" }
        let usd = summary.today.costUSD > 0.005 ? summary.today.costUSD : summary.allTime.costUSD
        let prefix = summary.today.costUSD > 0.005 ? "今日 " : "累计 "
        return prefix + formatBillingCost(usd, compact: true)
    }

    func formatBillingCost(_ usd: Double, compact: Bool = false) -> String {
        let rate = billingCurrencyCNY ? CalculatorManager.shared.usdToCnyRate : 1.0
        let sym = billingCurrencyCNY ? "¥" : "$"
        let val = usd * rate
        if compact && val >= 1000 {
            return String(format: "%@%.1fk", sym, val / 1000.0)
        }
        if val >= 100 {
            return String(format: "%@%.1f", sym, val)
        }
        return String(format: "%@%.2f", sym, val)
    }

    func formatTokenCount(_ count: Int) -> String {
        let d = Double(count)
        if d >= 1_000_000_000 { return String(format: "%.2fB", d / 1_000_000_000.0) }
        if d >= 1_000_000 { return String(format: "%.1fM", d / 1_000_000.0) }
        if d >= 1_000 { return String(format: "%.1fK", d / 1_000.0) }
        return "\(count)"
    }

    func refreshBilling(forceRescan: Bool = false) async {
        guard Defaults[.aiQuotaEnabled] else { return }
        if isRefreshingBilling { return }
        isRefreshingBilling = true
        defer { isRefreshingBilling = false }

        guard let raw = await XPCHelperClient.shared.fetchAiBillingSummary(forceRescan: forceRescan),
              let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(AiBillingSummary.self, from: data) else {
            return
        }
        billingSummary = decoded
        saveBillingCacheToDisk(decoded)
        publishWidgetSnapshot()
    }

    private func loadBillingCacheFromDisk() {
        guard let data = try? Data(contentsOf: billingCacheFileURL),
              let decoded = try? JSONDecoder().decode(AiBillingSummary.self, from: data) else {
            return
        }
        billingSummary = decoded
    }

    private func saveBillingCacheToDisk(_ summary: AiBillingSummary) {
        do {
            try FileManager.default.createDirectory(at: billingCacheFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(summary)
            try data.write(to: billingCacheFileURL, options: .atomic)
        } catch {
            NSLog("AiQuotaManager saveBillingCache error: %@", error.localizedDescription)
        }
    }

    // MARK: - Computed Properties for UI

    var isEnabled: Bool {
        Defaults[.aiQuotaEnabled]
    }

    /// Snapshots visible in the MediaDeck AI Quota strip (supports multiple cards for any multi-account Agent).
    var visibleSnapshots: [AiQuotaSnapshotItem] {
        guard isEnabled else { return [] }
        var ordered: [AiQuotaSnapshotItem] = []
        for cfg in providerConfigs where cfg.enabled {
            let acctList = accounts(for: cfg.providerId)
            let allowedIds = Set(acctList.map(\.id))
            var seenIds = Set<String>()
            var matching = snapshots
                .filter { snap in
                    guard snap.providerId == cfg.providerId else { return false }
                    if !allowedIds.isEmpty {
                        guard let aid = snap.accountId, allowedIds.contains(aid) else { return false }
                    }
                    return true
                }
                .sorted { $0.updatedEpoch > $1.updatedEpoch }
                .filter { seenIds.insert($0.id).inserted }
            for account in acctList where !matching.contains(where: { $0.accountId == account.id }) {
                matching.append(AiQuotaSnapshotItem(providerId: cfg.providerId, accountId: account.id,
                    accountLabel: account.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? account.email : account.label,
                    available: false, isBalanceBased: false, primary: nil,
                    secondary: nil, balanceAmount: nil, balanceCurrency: nil, balanceTotalReference: nil,
                    planLabel: nil, statusMessage: isRefreshing ? "正在刷新" : "等待更新", updatedEpoch: 0, updatedCredentialsJSON: nil))
            }
            if !acctList.isEmpty {
                matching.sort { a, b in
                    accountSortRank(for: a, in: acctList) < accountSortRank(for: b, in: acctList)
                }
            }
            for snap in matching {
                if snap.available || snap.previouslyAvailable == true || acctList.contains(where: { $0.id == snap.accountId }) {
                    ordered.append(snap)
                } else if let p = AiQuotaProviderId(rawValue: cfg.providerId),
                          p.requiresApiKey,
                          !getApiKey(for: cfg.providerId).isEmpty {
                    ordered.append(snap)
                }
            }
        }
        return ordered
    }

    /// Up to 4 live available snapshots for optional idle closed-notch mini rings.
    var idleMiniRingSnapshots: [AiQuotaSnapshotItem] {
        guard isEnabled && Defaults[.aiQuotaShowIdleMiniRings] else { return [] }
        return Array(visibleSnapshots.filter { $0.available }.prefix(4))
    }

    var hasAnyLowQuotaWarning: Bool {
        guard isEnabled else { return false }
        let threshold = Double(max(5, min(50, Defaults[.aiQuotaAlertThreshold])))
        return visibleSnapshots.contains { $0.available && $0.lowestRemainingPercent <= threshold }
    }

    // MARK: - Settings & Polling Lifecycle (True Zero Overhead When Disabled)

    private func runStartupRefresh() async {
        guard startupRefreshPending, !pollingSuspended, Defaults[.aiQuotaEnabled] else { return }
        startupRefreshPending = false
        await autoImportCodexBarAccountsIfNeeded()
        guard !pollingSuspended, Defaults[.aiQuotaEnabled] else { return }
        await refreshNow(force: true)
        guard !pollingSuspended, Defaults[.aiQuotaEnabled] else { return }
        await refreshBilling(forceRescan: false)
    }

    func setPollingSuspended(_ suspended: Bool) {
        guard pollingSuspended != suspended else { return }
        pollingSuspended = suspended
        schedulePolling()
        if !suspended && startupRefreshPending {
            Task { await runStartupRefresh() }
        } else if !suspended && Defaults[.aiQuotaRefreshIntervalMinutes] > 0 {
            Task { await refreshNow(force: false) }
        }
    }

    private func observeSettings() {
        Defaults.publisher(.aiQuotaEnabled).dropFirst()
            .sink { [weak self] change in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if change.newValue {
                        self.schedulePolling()
                        self.startupRefreshPending = true
                        await self.runStartupRefresh()
                    } else {
                        self.retryTask?.cancel()
                        self.requestTokens.removeAll()
                        self.startupRefreshPending = false
                        self.stopPolling()
                        self.activeDeckSubMode = .controls
                        self.lowQuotaBanner = nil
                        self.bannerDismissTask?.cancel()
                    }
                    self.objectWillChange.send()
                }
            }
            .store(in: &defaultsCancellables)

        Defaults.publisher(.aiQuotaRefreshIntervalMinutes).dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.schedulePolling()
                }
            }
            .store(in: &defaultsCancellables)
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func schedulePolling() {
        stopPolling()
        guard Defaults[.aiQuotaEnabled], !pollingSuspended else { return }
        let mins = Defaults[.aiQuotaRefreshIntervalMinutes]
        guard mins > 0 else { return }
        let interval = TimeInterval(max(2, mins) * 60)
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.pollingSuspended else { return }
                await self.refreshNow(force: false)
            }
        }
        if let lastUpdated, !startupRefreshPending {
            timer.fireDate = max(Date(), lastUpdated.addingTimeInterval(interval))
        }
        timer.tolerance = min(15, interval * 0.05)
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    // MARK: - Antigravity Multi-Account OAuth & One-Click Import

    private func autoImportCodexBarAccountsIfNeeded() async {
        guard !UserDefaults.standard.bool(forKey: codexBarAutoImportKey) else { return }
        UserDefaults.standard.set(true, forKey: codexBarAutoImportKey)
        guard antigravityAccounts.isEmpty else { return }
        _ = await importAntigravityFromCodexBar(silent: true)
    }

    @discardableResult
    func importAntigravityFromCodexBar(silent: Bool = false) async -> Int {
        if !silent {
            lastTestFeedback["antigravity"] = "正在从 CodexBar 导入…"
        }
        guard let raw = await XPCHelperClient.shared.importCodexBarAntigravityAccounts(),
              let data = raw.data(using: .utf8),
              let imported = try? JSONDecoder().decode([ImportedAntigravityDTO].self, from: data) else {
            if !silent {
                lastTestFeedback["antigravity"] = "未检测到 CodexBar 中的 Antigravity 账号"
            }
            return 0
        }

        var added = 0
        var failed = 0
        for item in imported {
            if let existingIdx = antigravityAccounts.firstIndex(where: { $0.email.lowercased() == item.email.lowercased() }) {
                let existingId = antigravityAccounts[existingIdx].id
                if !setSecret(item.credentialsJSON, accountKey: antigravityKeychainKey(existingId)) { failed += 1 }
            } else {
                let rec = AntigravityAccountRecord(id: item.id, email: item.email, label: item.label)
                guard !antigravityAccounts.contains(where: { $0.id == rec.id }),
                      setSecret(item.credentialsJSON, accountKey: antigravityKeychainKey(rec.id)) else { failed += 1; continue }
                antigravityAccounts.append(rec)
                added += 1
            }
        }
        saveAntigravityAccountsToDisk()

        if !silent {
            if failed > 0 { lastTestFeedback["antigravity"] = "部分账号未保存，请检查钥匙串或账号冲突" }
            else if imported.isEmpty {
                lastTestFeedback["antigravity"] = "未在 CodexBar 中找到已登录账号"
            } else {
                lastTestFeedback["antigravity"] = "导入成功 · 共 \(antigravityAccounts.count) 个账号（卸载 CodexBar 后仍可用）"
                await testSingleProvider("antigravity")
            }
        }
        return added
    }

    func addAntigravityAccountViaOAuth() async {
        guard !isLoggingInAntigravity else { return }
        isLoggingInAntigravity = true
        lastTestFeedback["antigravity"] = "请在打开的浏览器页面完成 Google 授权…"
        defer { isLoggingInAntigravity = false }

        guard let raw = await XPCHelperClient.shared.startAntigravityOAuthLogin(),
              let data = raw.data(using: .utf8),
              let reply = try? JSONDecoder().decode(AntigravityOAuthReplyDTO.self, from: data) else {
            lastTestFeedback["antigravity"] = "OAuth 通信失败"
            return
        }

        guard reply.ok, let credJSON = reply.credentialsJSON, !credJSON.isEmpty else {
            lastTestFeedback["antigravity"] = reply.error ?? "授权未完成"
            return
        }

        let email = (reply.email?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "Google 账号"
        guard upsertAccount(providerId: "antigravity", email: email, credentialsJSON: credJSON) else { return }
        lastTestFeedback["antigravity"] = "已添加 \(email)，正在拉取额度…"
        await testSingleProvider("antigravity")
    }

    func removeAntigravityAccount(_ accountId: String) {
        removeAccount(providerId: "antigravity", accountId: accountId)
    }

    private func antigravityKeychainKey(_ accountId: String) -> String {
        "antigravity_acct_\(accountId)"
    }

    private func providerAccountKeychainKey(providerId: String, accountId: String) -> String {
        if providerId == "antigravity" {
            return antigravityKeychainKey(accountId)
        }
        return "acct_\(providerId)_\(accountId)"
    }

    func accounts(for providerId: String) -> [AntigravityAccountRecord] {
        if providerId == "antigravity" {
            return antigravityAccounts
        }
        return providerAccounts[providerId] ?? []
    }

    private func setAccounts(_ list: [AntigravityAccountRecord], for providerId: String) {
        if providerId == "antigravity" {
            antigravityAccounts = list
            saveAntigravityAccountsToDisk()
        } else {
            providerAccounts[providerId] = list
            saveProviderAccountsToDisk()
        }
    }

    private func upsertAccount(providerId: String, email: String, credentialsJSON: String, manual: Bool = false) -> Bool {
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayEmail = trimmedEmail.isEmpty ? "\(AiQuotaProviderId(rawValue: providerId)?.displayName ?? providerId) 账号" : trimmedEmail
        var list = accounts(for: providerId)
        let existing = list.first { $0.email.caseInsensitiveCompare(displayEmail) == .orderedSame }
        if existing != nil && (manual || !trimmedEmail.contains("@")) {
            lastTestFeedback[providerId] = "已有同名账号，请使用不同名称或明确移除旧账号后再添加"
            return false
        }
        let id = existing?.id ?? UUID().uuidString
        guard setSecret(credentialsJSON, accountKey: providerAccountKeychainKey(providerId: providerId, accountId: id)) else {
            lastTestFeedback[providerId] = "钥匙串写入失败，请解锁后重试"
            return false
        }
        if existing == nil { list.append(AntigravityAccountRecord(id: id, email: displayEmail, label: displayEmail)) }
        requestTokens[providerId] = nil
        setAccounts(list, for: providerId)
        if let idx = providerConfigs.firstIndex(where: { $0.providerId == providerId }), !providerConfigs[idx].enabled {
            providerConfigs[idx].enabled = true
            saveConfigsToDisk()
        }
        publishWidgetSnapshot()
        return true
    }

    func moveAccount(providerId: String, accountId: String, delta: Int) {
        var list = accounts(for: providerId)
        guard let idx = list.firstIndex(where: { $0.id == accountId }) else { return }
        let target = idx + delta
        guard target >= 0 && target < list.count else { return }
        let item = list.remove(at: idx)
        list.insert(item, at: target)
        setAccounts(list, for: providerId)
        publishWidgetSnapshot()
    }

    func renameAccount(providerId: String, accountId: String, newLabel: String) {
        let trimmed = newLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        var list = accounts(for: providerId)
        guard let idx = list.firstIndex(where: { $0.id == accountId }) else { return }
        let resolved = trimmed.isEmpty ? list[idx].email : trimmed
        list[idx].label = resolved
        setAccounts(list, for: providerId)
        var updated = snapshots
        for i in updated.indices where updated[i].providerId == providerId && updated[i].accountId == accountId {
            updated[i].accountLabel = resolved
        }
        snapshots = updated
        saveCacheToDisk()
        publishWidgetSnapshot()
    }

    func removeAccount(providerId: String, accountId: String) {
        var list = accounts(for: providerId)
        list.removeAll { $0.id == accountId }
        guard setSecret("", accountKey: providerAccountKeychainKey(providerId: providerId, accountId: accountId)) else {
            lastTestFeedback[providerId] = "钥匙串删除失败"
            return
        }
        requestTokens[providerId] = nil
        snapshots.removeAll { $0.providerId == providerId && $0.accountId == accountId }
        setAccounts(list, for: providerId)
        saveCacheToDisk()
        publishWidgetSnapshot()
        objectWillChange.send()
    }

    func addAccountViaOAuth(providerId: String) async {
        if providerId == "antigravity" {
            await addAntigravityAccountViaOAuth()
            return
        }
        guard loggingInProviderId == nil else { return }
        loggingInProviderId = providerId
        let name = AiQuotaProviderId(rawValue: providerId)?.displayName ?? providerId
        lastTestFeedback[providerId] = "请在打开的浏览器页面完成 \(name) 授权…"
        defer { loggingInProviderId = nil }

        guard let raw = await XPCHelperClient.shared.startProviderOAuthLogin(providerId: providerId),
              let data = raw.data(using: .utf8),
              let reply = try? JSONDecoder().decode(AntigravityOAuthReplyDTO.self, from: data) else {
            lastTestFeedback[providerId] = "OAuth 通信失败"
            return
        }

        guard reply.ok, let credJSON = reply.credentialsJSON, !credJSON.isEmpty else {
            lastTestFeedback[providerId] = reply.error ?? "授权未完成"
            return
        }

        let email = (reply.email?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "\(name) 账号"
        guard upsertAccount(providerId: providerId, email: email, credentialsJSON: credJSON) else { return }
        lastTestFeedback[providerId] = "已添加 \(email)，正在拉取额度…"
        await testSingleProvider(providerId)
    }

    func beginClaudeOAuthPKCE() -> (verifier: String, state: String)? {
        var verifierBytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, verifierBytes.count, &verifierBytes) == errSecSuccess else { return nil }
        var stateBytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, stateBytes.count, &stateBytes)

        func b64url(_ data: Data) -> String {
            data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }

        let verifier = b64url(Data(verifierBytes))
        let state = b64url(Data(stateBytes))
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        let vData = Data(verifier.utf8)
        vData.withUnsafeBytes { rawBuf in
            _ = CC_SHA256(rawBuf.baseAddress, CC_LONG(vData.count), &digest)
        }
        let challenge = b64url(Data(digest))

        var comps = URLComponents(string: "https://claude.ai/oauth/authorize")
        comps?.queryItems = [
            URLQueryItem(name: "code", value: "true"),
            URLQueryItem(name: "client_id", value: "9d1c250a-e61b-44d9-88ed-5944d1962f5e"),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: "https://console.anthropic.com/oauth/code/callback"),
            URLQueryItem(name: "scope", value: "org:create_api_key user:profile user:inference"),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state)
        ]
        guard let url = comps?.url else { return nil }
        NSWorkspace.shared.open(url)
        lastTestFeedback["claude"] = "已打开浏览器，授权后请粘贴页面显示的授权码"
        return (verifier, state)
    }

    @discardableResult
    func completeClaudeOAuthPKCE(code: String, verifier: String, state: String, customLabel: String = "") async -> Bool {
        guard loggingInProviderId == nil else { return false }
        loggingInProviderId = "claude"
        lastTestFeedback["claude"] = "正在交换 Claude 授权令牌…"
        defer { loggingInProviderId = nil }

        guard let raw = await XPCHelperClient.shared.exchangeProviderOAuthCode(
            providerId: "claude",
            code: code,
            verifier: verifier,
            state: state
        ),
              let data = raw.data(using: .utf8),
              let reply = try? JSONDecoder().decode(AntigravityOAuthReplyDTO.self, from: data) else {
            lastTestFeedback["claude"] = "OAuth 通信失败"
            return false
        }
        guard reply.ok, let credJSON = reply.credentialsJSON, !credJSON.isEmpty else {
            lastTestFeedback["claude"] = reply.error ?? "授权码验证失败"
            return false
        }
        let cleanCustom = customLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let email = !cleanCustom.isEmpty ? cleanCustom : ((reply.email?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "Claude 账号")
        guard upsertAccount(providerId: "claude", email: email, credentialsJSON: credJSON) else { return false }
        lastTestFeedback["claude"] = "已添加 \(email)，正在拉取额度…"
        await testSingleProvider("claude")
        return true
    }

    func importLocalAccount(providerId: String) async {
        guard loggingInProviderId == nil else { return }
        loggingInProviderId = providerId
        lastTestFeedback[providerId] = "正在读取本机当前登录账号…"
        defer { loggingInProviderId = nil }

        guard let raw = await XPCHelperClient.shared.importLocalProviderAccount(providerId: providerId),
              let data = raw.data(using: .utf8),
              let reply = try? JSONDecoder().decode(AntigravityOAuthReplyDTO.self, from: data) else {
            lastTestFeedback[providerId] = "读取本机账号失败"
            return
        }
        guard reply.ok, let credJSON = reply.credentialsJSON, !credJSON.isEmpty else {
            lastTestFeedback[providerId] = reply.error ?? "未检测到本机账号"
            return
        }
        let email = (reply.email?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? "\(AiQuotaProviderId(rawValue: providerId)?.displayName ?? providerId) 账号"
        guard upsertAccount(providerId: providerId, email: email, credentialsJSON: credJSON) else { return }
        lastTestFeedback[providerId] = "已导入 \(email)，正在拉取额度…"
        await testSingleProvider(providerId)
    }

    func addManualAccount(providerId: String, label: String, credential: String) async {
        let trimmedCred = credential.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCred.isEmpty else { return }
        let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackName = "\(AiQuotaProviderId(rawValue: providerId)?.displayName ?? providerId) #\(accounts(for: providerId).count + 1)"
        let finalLabel = trimmedLabel.isEmpty ? fallbackName : trimmedLabel

        let storedJSON: String
        if trimmedCred.hasPrefix("{") {
            storedJSON = trimmedCred
        } else if providerId == "copilot" {
            let obj: [String: Any] = ["token": trimmedCred, "email": finalLabel]
            storedJSON = (try? JSONSerialization.data(withJSONObject: obj)).flatMap { String(data: $0, encoding: .utf8) } ?? trimmedCred
        } else if providerId == "cursor" {
            let obj: [String: Any] = ["cookie": trimmedCred, "email": finalLabel]
            storedJSON = (try? JSONSerialization.data(withJSONObject: obj)).flatMap { String(data: $0, encoding: .utf8) } ?? trimmedCred
        } else if providerId == "claude" {
            let obj: [String: Any] = ["email": finalLabel, "claudeAiOauth": ["accessToken": trimmedCred, "email": finalLabel]]
            storedJSON = (try? JSONSerialization.data(withJSONObject: obj)).flatMap { String(data: $0, encoding: .utf8) } ?? trimmedCred
        } else {
            storedJSON = trimmedCred
        }

        guard upsertAccount(providerId: providerId, email: finalLabel, credentialsJSON: storedJSON, manual: true) else { return }
        lastTestFeedback[providerId] = "已添加 \(finalLabel)，正在拉取额度…"
        await testSingleProvider(providerId)
    }

    private func buildAntigravityPayloads() -> [AntigravityAccountBridgePayload] {
        buildAccountPayloads(for: "antigravity")
    }

    private func buildAccountPayloads(for providerId: String) -> [AntigravityAccountBridgePayload] {
        accounts(for: providerId).compactMap { rec in
            let json = getSecret(accountKey: providerAccountKeychainKey(providerId: providerId, accountId: rec.id))
            guard !json.isEmpty else { return nil }
            let customLabel = rec.label.trimmingCharacters(in: .whitespacesAndNewlines)
            return AntigravityAccountBridgePayload(id: rec.id, email: rec.email, label: customLabel.isEmpty ? rec.email : customLabel, credentialsJSON: json)
        }
    }

    // MARK: - Refresh & Single Provider Test

    private func buildRequestItem(for cfg: AiQuotaProviderConfig) -> AiQuotaBridgeRequestItem {
        finalizeVaultMigrationIfNeeded()
        let acctPayloads = buildAccountPayloads(for: cfg.providerId)
        let agPayloads = (cfg.providerId == "antigravity") ? acctPayloads : nil
        return AiQuotaBridgeRequestItem(
            providerId: cfg.providerId,
            apiKey: getApiKey(for: cfg.providerId).nilIfEmpty,
            region: cfg.region,
            budgetReference: cfg.budgetReference,
            baseUrl: cfg.baseUrl?.nilIfEmpty,
            antigravityAccounts: agPayloads,
            accounts: acctPayloads.isEmpty ? nil : acctPayloads
        )
    }

    private func persistRefreshedCredentialsIfNeeded(_ items: [AiQuotaSnapshotItem]) {
        for item in items {
            if let aid = item.accountId,
               let updated = item.updatedCredentialsJSON,
               !updated.isEmpty,
               accounts(for: item.providerId).contains(where: { $0.id == aid }) {
                setSecret(updated, accountKey: providerAccountKeychainKey(providerId: item.providerId, accountId: aid))
            }
        }
    }

    private var requestTokens: [String: UUID] = [:]
    private var retryTask: Task<Void, Never>?

    private func retryIncompleteRefresh() {
        guard retryTask == nil else { return }
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(45))
            guard let self else { return }
            defer { self.retryTask = nil }
            guard !Task.isCancelled, !self.pollingSuspended, Defaults[.aiQuotaRefreshIntervalMinutes] > 0 else { return }
            await self.refreshNow(force: true)
        }
    }

    private func mergeQuota(_ results: [AiQuotaSnapshotItem], providers: Set<String>) {
        let fresh = results.filter { providers.contains($0.providerId) }
        persistRefreshedCredentialsIfNeeded(fresh)
        let now = Date().timeIntervalSince1970
        var allowedIdsByProvider: [String: Set<String>] = [:]
        for pid in providers {
            let ids = Set(accounts(for: pid).map(\.id))
            if !ids.isEmpty { allowedIdsByProvider[pid] = ids }
        }
        var seenSnapshotIds = Set<String>()
        var merged = snapshots
            .filter { snap in
                if let allowed = allowedIdsByProvider[snap.providerId] {
                    guard let aid = snap.accountId, allowed.contains(aid) else { return false }
                }
                return seenSnapshotIds.insert(snap.id).inserted
            }
        for i in merged.indices where providers.contains(merged[i].providerId) {
            if merged[i].available {
                merged[i].previouslyAvailable = true
                if merged[i].cachedSince == nil { merged[i].cachedSince = merged[i].updatedEpoch }
                if now - merged[i].updatedEpoch > 3600 { merged[i].available = false }
            }
        }
        for result in fresh {
            var next = stripCredentials(result)
            if let allowed = allowedIdsByProvider[next.providerId] {
                guard let aid = next.accountId, allowed.contains(aid) else { continue }
            }
            if let aid = next.accountId,
               let rec = accounts(for: next.providerId).first(where: { $0.id == aid }) {
                let customLabel = rec.label.trimmingCharacters(in: .whitespacesAndNewlines)
                if !customLabel.isEmpty { next.accountLabel = customLabel }
            }
            if let index = merged.firstIndex(where: { $0.id == next.id }) {
                let old = merged[index]
                next.previouslyAvailable = old.available || old.previouslyAvailable == true
                let stamp = old.cachedSince ?? old.updatedEpoch
                if old.available && now - stamp < 3600 {
                    if !next.available { continue }
                    if next.providerId == "antigravity" {
                        let current = [next.primary, next.secondary].compactMap { $0 }
                        let previous = [old.primary, old.secondary].compactMap { $0 }.filter { ($0.resetEpoch ?? .infinity) > now }
                        let windows = current + previous
                        if let five = windows.first(where: { $0.label == "5小时" }),
                           let week = windows.first(where: { $0.label == "7天" }) {
                            next.primary = five
                            next.secondary = week
                            if current.count < 2 { next.cachedSince = stamp }
                        }
                    }
                }
                merged[index] = next
            } else { merged.append(next) }
        }
        snapshots = merged
        if !providers.isSubset(of: Set(fresh.filter(\.available).map(\.providerId))) ||
            visibleSnapshots.contains(where: { providers.contains($0.providerId) && (!$0.available || $0.cachedSince != nil) }) {
            retryIncompleteRefresh()
        }
    }

    func refreshNow(force: Bool = true) async {
        guard Defaults[.aiQuotaEnabled] else { return }
        if isRefreshing { return }
        if !force, let last = lastUpdated, Date().timeIntervalSince(last) < 60 {
            return
        }

        let enabledConfigs = providerConfigs.filter { $0.enabled }
        guard !enabledConfigs.isEmpty else {
            snapshots = []
            return
        }

        isRefreshing = true
        defer { isRefreshing = false }

        let totalStart = ProcessInfo.processInfo.systemUptime
        let token = UUID()
        for cfg in enabledConfigs { requestTokens[cfg.providerId] = token }
        let requestItems = enabledConfigs.map { buildRequestItem(for: $0) }

        guard let reqData = try? JSONEncoder().encode(AiQuotaBridgeRequest(items: requestItems)),
              let reqStr = String(data: reqData, encoding: .utf8),
              let respStr = await XPCHelperClient.shared.fetchAiQuotas(requestJSON: reqStr),
              let respData = respStr.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(AiQuotaBridgeResponse.self, from: respData) else {
            let valid = Set(enabledConfigs.map(\.providerId).filter { requestTokens[$0] == token })
            if isEnabled && !valid.isEmpty { mergeQuota([], providers: valid) }
            let totalMs = (ProcessInfo.processInfo.systemUptime - totalStart) * 1000.0
            RuntimeDiagnostics.shared.recordModuleExecution(
                id: "ai.quota",
                displayName: "AI 额度刷新",
                localMs: nil, // Only end-to-end latency is measured here.
                totalMs: totalMs,
                includesExternalWait: true
            )
            RuntimeDiagnostics.shared.recordQuotaRefresh(succeeded: false, availableCount: 0, totalCount: enabledConfigs.count)
            return
        }

        let localStart = ProcessInfo.processInfo.systemUptime
        let valid = Set(enabledConfigs.map(\.providerId).filter { requestTokens[$0] == token })
        guard !valid.isEmpty, isEnabled else { return }
        mergeQuota(decoded.results, providers: valid)
        let merged = snapshots.filter { valid.contains($0.providerId) && $0.cachedSince == nil }
        lastUpdated = Date()
        saveCacheToDisk()
        publishWidgetSnapshot()
        evaluateLowQuotaAlerts(from: merged)

        let end = ProcessInfo.processInfo.systemUptime
        let availCount = merged.filter(\.available).count
        RuntimeDiagnostics.shared.recordModuleExecution(
            id: "ai.quota",
            displayName: "AI 额度刷新",
            localMs: (end - localStart) * 1000.0,
            totalMs: (end - totalStart) * 1000.0,
            includesExternalWait: true
        )
        RuntimeDiagnostics.shared.recordQuotaRefresh(
            succeeded: availCount > 0,
            availableCount: availCount,
            totalCount: merged.count
        )
    }

    func testSingleProvider(_ providerId: String) async {
        guard let cfg = providerConfigs.first(where: { $0.providerId == providerId }) else { return }
        let token = UUID()
        requestTokens[providerId] = token
        lastTestFeedback[providerId] = "正在测试…"
        let req = AiQuotaBridgeRequest(items: [buildRequestItem(for: cfg)])
        guard let reqData = try? JSONEncoder().encode(req),
              let reqStr = String(data: reqData, encoding: .utf8),
              let respStr = await XPCHelperClient.shared.fetchAiQuotas(requestJSON: reqStr),
              let respData = respStr.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(AiQuotaBridgeResponse.self, from: respData),
              !decoded.results.isEmpty else {
            lastTestFeedback[providerId] = "XPC 通信失败"
            return
        }

        guard requestTokens[providerId] == token else { return }
        mergeQuota(decoded.results, providers: [providerId])
        let cleaned = decoded.results.map { stripCredentials($0) }


        lastUpdated = Date()
        saveCacheToDisk()
        publishWidgetSnapshot()

        let okItems = cleaned.filter { $0.available }
        if !okItems.isEmpty {
            if okItems.count > 1 {
                let summary = okItems.map { "\($0.cardTitle) \($0.formattedCenterText(showRemaining: true))" }.joined(separator: " / ")
                lastTestFeedback[providerId] = "连接成功 · \(summary)"
            } else {
                let center = okItems[0].formattedCenterText(showRemaining: true)
                lastTestFeedback[providerId] = "连接成功 · 剩余 \(center)"
            }
        } else {
            lastTestFeedback[providerId] = cleaned.first?.statusMessage ?? "暂无数据"
        }
    }

    private func stripCredentials(_ item: AiQuotaSnapshotItem) -> AiQuotaSnapshotItem {
        AiQuotaSnapshotItem(
            providerId: item.providerId,
            accountId: item.accountId,
            accountLabel: item.accountLabel,
            available: item.available,
            isBalanceBased: item.isBalanceBased,
            primary: item.primary,
            secondary: item.secondary,
            balanceAmount: item.balanceAmount,
            balanceCurrency: item.balanceCurrency,
            balanceTotalReference: item.balanceTotalReference,
            planLabel: item.planLabel,
            statusMessage: item.statusMessage,
            updatedEpoch: item.updatedEpoch,
            updatedCredentialsJSON: nil,
            isActiveAccount: item.isActiveAccount
        )
    }

    // MARK: - Quota Alert Banner (Low Threshold + 100% Restored)

    private func seedAlertBaselines(from items: [AiQuotaSnapshotItem]) {
        for item in items where item.available {
            if let p = item.primary {
                lastObservedWindowRemaining["\(item.id)|primary"] = p.remainingPercent
            }
            if let s = item.secondary {
                lastObservedWindowRemaining["\(item.id)|secondary"] = s.remainingPercent
            }
            lastObservedWindowRemaining["\(item.id)|lowest"] = item.lowestRemainingPercent
        }
    }

    private func evaluateLowQuotaAlerts(from items: [AiQuotaSnapshotItem]) {
        guard Defaults[.aiQuotaEnabled] else { return }
        let lowEnabled = Defaults[.aiQuotaAlertEnabled]
        let restoredEnabled = Defaults[.aiQuotaRestoredAlertEnabled]
        guard lowEnabled || restoredEnabled else { return }

        let threshold = Double(max(5, min(50, Defaults[.aiQuotaAlertThreshold])))
        let now = Date()
        var newlyTriggered: [AiLowQuotaAlert] = []

        for item in items where item.available {
            // 1. Per-window 100% restored detection (skip pure balance-only providers without reset windows)
            let windows: [(slot: String, info: AiQuotaWindow)] = [
                item.primary.map { ("primary", $0) },
                item.secondary.map { ("secondary", $0) }
            ].compactMap { $0 }

            for (slot, win) in windows {
                let winKey = "\(item.id)|\(slot)"
                let curr = win.remainingPercent
                let prev = lastObservedWindowRemaining[winKey]
                lastObservedWindowRemaining[winKey] = curr

                if restoredEnabled,
                   item.balanceAmount == nil,
                   let prev,
                   prev <= 90.0,
                   curr >= 99.0 {
                    let coolKey = "restored:\(winKey)"
                    if let lastAlert = lastAlertTimestamps[coolKey], now.timeIntervalSince(lastAlert) < 600 {
                        continue
                    }
                    lastAlertTimestamps[coolKey] = now
                    lastAlertTimestamps.removeValue(forKey: "low:\(item.id)")
                    newlyTriggered.append(AiLowQuotaAlert(
                        providerId: item.providerId,
                        providerName: item.alertDisplayName,
                        remainingPercent: 100,
                        resetHint: "",
                        kind: .restored,
                        windowLabel: win.label
                    ))
                }
            }

            // 2. Low-quota edge-triggered detection (default <= 10%)
            let lowestKey = "\(item.id)|lowest"
            let rem = item.lowestRemainingPercent
            let prevLowest = lastObservedWindowRemaining[lowestKey]
            lastObservedWindowRemaining[lowestKey] = rem

            let lowCoolKey = "low:\(item.id)"
            if lowEnabled && rem <= threshold {
                // Fire when crossing down across threshold (prevLowest > threshold), avoiding cold-start spam
                if let prevLowest, prevLowest > threshold {
                    if let lastAlert = lastAlertTimestamps[lowCoolKey], now.timeIntervalSince(lastAlert) < 1800 {
                        continue
                    }
                    lastAlertTimestamps[lowCoolKey] = now
                    let tighterWin = (item.secondary != nil && (item.secondary!.remainingPercent < item.primaryRemainingPercent))
                        ? item.secondary
                        : item.primary
                    let resetHint = tighterWin?.formattedResetCountdown(at: now) ?? ""
                    newlyTriggered.append(AiLowQuotaAlert(
                        providerId: item.providerId,
                        providerName: item.alertDisplayName,
                        remainingPercent: Int(round(rem)),
                        resetHint: resetHint,
                        kind: .low,
                        windowLabel: tighterWin?.label ?? ""
                    ))
                }
            } else if rem > threshold + 5 {
                lastAlertTimestamps.removeValue(forKey: lowCoolKey)
            }
        }

        for alert in newlyTriggered.prefix(3) {
            enqueueQuotaBanner(alert)
        }
    }

    private func enqueueQuotaBanner(_ alert: AiLowQuotaAlert) {
        if lowQuotaBanner == nil {
            showLowQuotaBanner(alert)
        } else if pendingAlertsQueue.count < 3 && !pendingAlertsQueue.contains(alert) && lowQuotaBanner != alert {
            pendingAlertsQueue.append(alert)
        }
    }

    private func showLowQuotaBanner(_ alert: AiLowQuotaAlert) {
        bannerDismissTask?.cancel()
        withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) {
            lowQuotaBanner = alert
        }
        bannerDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(4.2))
            guard !Task.isCancelled, let self else { return }
            if !self.pendingAlertsQueue.isEmpty {
                let next = self.pendingAlertsQueue.removeFirst()
                self.showLowQuotaBanner(next)
            } else {
                withAnimation(.easeOut(duration: 0.25)) {
                    self.lowQuotaBanner = nil
                }
            }
        }
    }

    func dismissLowQuotaBanner() {
        bannerDismissTask?.cancel()
        pendingAlertsQueue.removeAll()
        lowQuotaBanner = nil
    }

    // MARK: - Provider Config Mutations

    func setProviderEnabled(_ providerId: String, enabled: Bool) {
        guard let idx = providerConfigs.firstIndex(where: { $0.providerId == providerId }) else { return }
        providerConfigs[idx].enabled = enabled
        saveConfigsToDisk()
        publishWidgetSnapshot()
    }

    func setProviderRegion(_ providerId: String, region: String) {
        guard let idx = providerConfigs.firstIndex(where: { $0.providerId == providerId }) else { return }
        providerConfigs[idx].region = region
        saveConfigsToDisk()
        publishWidgetSnapshot()
    }

    func setProviderBudget(_ providerId: String, budget: Double) {
        guard let idx = providerConfigs.firstIndex(where: { $0.providerId == providerId }) else { return }
        providerConfigs[idx].budgetReference = max(1, min(100000, budget))
        saveConfigsToDisk()
        publishWidgetSnapshot()
    }

    func setProviderBaseUrl(_ providerId: String, baseUrl: String) {
        guard let idx = providerConfigs.firstIndex(where: { $0.providerId == providerId }) else { return }
        let trimmed = baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        providerConfigs[idx].baseUrl = trimmed.isEmpty ? nil : trimmed
        saveConfigsToDisk()
        publishWidgetSnapshot()
    }

    func moveProvider(_ providerId: String, delta: Int) {
        guard let idx = providerConfigs.firstIndex(where: { $0.providerId == providerId }) else { return }
        let target = idx + delta
        guard target >= 0 && target < providerConfigs.count else { return }
        let item = providerConfigs.remove(at: idx)
        providerConfigs.insert(item, at: target)
        saveConfigsToDisk()
        publishWidgetSnapshot()
    }

    func moveAntigravityAccount(_ accountId: String, delta: Int) {
        moveAccount(providerId: "antigravity", accountId: accountId, delta: delta)
    }

    private func accountSortRank(for snap: AiQuotaSnapshotItem, in list: [AntigravityAccountRecord]) -> Int {
        if let aid = snap.accountId,
           let idx = list.firstIndex(where: { $0.id == aid }) {
            return idx
        }
        if let email = snap.accountLabel?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !email.isEmpty,
           let idx = list.firstIndex(where: { $0.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == email }) {
            return idx
        }
        return Int.max
    }

    // MARK: - macOS Desktop WidgetKit Snapshot Publisher (App Group)

    private struct WidgetExportQuotaItem: Codable {
        let id: String
        let providerId: String
        let title: String
        let accountLabel: String?
        let iconAssetName: String
        let brandHex: String
        let available: Bool
        let isBalanceBased: Bool
        let primaryPercent: Double
        let secondaryPercent: Double?
        let centerText: String
        let resetText: String
    }

    private struct WidgetExportBillingProvider: Codable {
        let providerId: String
        let name: String
        let iconAssetName: String
        let brandHex: String
        let costUSD: Double
        let tokens: Int
    }

    private struct WidgetExportDailyPoint: Codable {
        let date: String
        let costUSD: Double
        let tokens: Int
    }

    private struct WidgetExportBillingPayload: Codable {
        let todayCostUSD: Double
        let todayTokens: Int
        let last30CostUSD: Double
        let last30Tokens: Int
        let allTimeCostUSD: Double
        let allTimeTokens: Int
        let currencyCNY: Bool
        let usdToCnyRate: Double
        let topProvidersAllTime: [WidgetExportBillingProvider]
        let daily30: [WidgetExportDailyPoint]
    }

    private struct WidgetExportPayload: Codable {
        let generatedEpoch: Double
        let showRemaining: Bool
        let alertThreshold: Double
        let items: [WidgetExportQuotaItem]
        let billing: WidgetExportBillingPayload?
    }

    func publishWidgetSnapshot() {
        let showRem = Defaults[.aiQuotaShowRemaining]
        let threshold = Double(max(5, min(50, Defaults[.aiQuotaAlertThreshold])))

        let exportedItems: [WidgetExportQuotaItem] = visibleSnapshots.map { snap in
            let p = snap.provider
            let resetStr: String = {
                if !snap.available { return snap.statusMessage ?? "暂无数据" }
                if let sec = snap.secondary, snap.primaryRemainingPercent >= 99.5, sec.remainingPercent < 99.5 {
                    let st = sec.formattedResetCountdown()
                    if !st.isEmpty { return "周 · \(st)" }
                }
                if let pt = snap.primary?.formattedResetCountdown(), !pt.isEmpty { return pt }
                return snap.planLabel ?? "实时"
            }()

            return WidgetExportQuotaItem(
                id: snap.id,
                providerId: snap.providerId,
                title: snap.cardTitle,
                accountLabel: snap.accountLabel,
                iconAssetName: p?.iconAssetName ?? "AiProviderClaude",
                brandHex: p?.brandHex ?? "#38BDF8",
                available: snap.available,
                isBalanceBased: snap.isBalanceBased,
                primaryPercent: snap.primaryRemainingPercent,
                secondaryPercent: snap.secondary?.remainingPercent,
                centerText: snap.formattedCenterText(showRemaining: showRem),
                resetText: resetStr
            )
        }

        let exportedBilling: WidgetExportBillingPayload? = billingSummary.map { b in
            let topProvs = b.allTime.byProvider.map { item -> WidgetExportBillingProvider in
                let p = item.provider
                return WidgetExportBillingProvider(
                    providerId: item.providerId,
                    name: p?.cardDisplayName ?? item.providerId,
                    iconAssetName: p?.iconAssetName ?? "AiProviderClaude",
                    brandHex: p?.brandHex ?? "#38BDF8",
                    costUSD: item.costUSD,
                    tokens: item.tokens
                )
            }
            let daily = b.daily30.map { WidgetExportDailyPoint(date: $0.date, costUSD: $0.costUSD, tokens: $0.tokens) }
            return WidgetExportBillingPayload(
                todayCostUSD: b.today.costUSD,
                todayTokens: b.today.tokens,
                last30CostUSD: b.last30Days.costUSD,
                last30Tokens: b.last30Days.tokens,
                allTimeCostUSD: b.allTime.costUSD,
                allTimeTokens: b.allTime.tokens,
                currencyCNY: billingCurrencyCNY,
                usdToCnyRate: CalculatorManager.shared.usdToCnyRate,
                topProvidersAllTime: topProvs,
                daily30: daily
            )
        }

        let payload = WidgetExportPayload(
            generatedEpoch: lastUpdated?.timeIntervalSince1970 ?? Date().timeIntervalSince1970,
            showRemaining: showRem,
            alertThreshold: threshold,
            items: exportedItems,
            billing: exportedBilling
        )

        guard let data = try? JSONEncoder().encode(payload) else { return }

        // Dispatch disk I/O off the main thread so startup never blocks on macOS 26 TCC/container prompts.
        Self.widgetSnapshotQueue.async {
            // 1. Primary zero-TCC shared path outside Containers/Group Containers
            //    (works identically under Ad-hoc signing on macOS 14/15/26 without TCC prompts).
            if let pw = getpwuid(getuid()), let homePtr = pw.pointee.pw_dir {
                let realHome = String(cString: homePtr)
                let dirURL = URL(fileURLWithPath: realHome, isDirectory: true)
                    .appendingPathComponent("Library/Application Support/LingYuWidget", isDirectory: true)
                try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
                let fileURL = dirURL.appendingPathComponent("ai_widget_snapshot.json")
                try? data.write(to: fileURL, options: .atomic)
            }

            // Local signatures cannot access a protected App Group without a prompt.
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    private static let widgetSnapshotQueue = DispatchQueue(label: "com.lingyu.aiquota.widget.snapshot", qos: .utility)

    // MARK: - Keychain Secret Storage (Zero Plaintext on Disk)

    func getApiKey(for providerId: String) -> String {
        getSecret(accountKey: providerId)
    }

    func setApiKey(_ key: String, for providerId: String) {
        guard setSecret(key, accountKey: providerId) else {
            lastTestFeedback[providerId] = "钥匙串保存失败"
            return
        }
        requestTokens[providerId] = nil
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty,
           let idx = providerConfigs.firstIndex(where: { $0.providerId == providerId }),
           !providerConfigs[idx].enabled {
            providerConfigs[idx].enabled = true
            saveConfigsToDisk()
        }
        objectWillChange.send()
    }

    private static let vaultAccountKey = "__lingyu_vault_v1__"
    private static let vaultMigratedDefaultsKey = "aiQuotaSecretsVaultMigrated_v2"
    private var secretsVaultCache: [String: String]? = nil

    private func loadSecretsVault() -> [String: String]? {
        if let cached = secretsVaultCache {
            return cached
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: Self.vaultAccountKey,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess,
           let data = item as? Data,
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            secretsVaultCache = decoded
            return decoded
        }
        return status == errSecItemNotFound ? [:] : nil
    }

    private func saveSecretsVault(_ vault: [String: String]) -> Bool {
        guard let data = try? JSONEncoder().encode(vault) else { return false }
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: Self.vaultAccountKey
        ]
        let updateAttrs: [String: Any] = [kSecValueData as String: data]
        var status = SecItemUpdate(baseQuery as CFDictionary, updateAttrs as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = baseQuery
            addQuery[kSecValueData as String] = data
            status = SecItemAdd(addQuery as CFDictionary, nil)
        }
        secretsVaultCache = nil
        return status == errSecSuccess && loadSecretsVault() == vault
    }

    private func readLegacyKeychainItem(accountKey: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: accountKey,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data,
              let str = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadUnknown) }
        return str
    }

    private func deleteLegacyKeychainItem(accountKey: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: accountKey
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    private func getSecret(accountKey: String) -> String {
        guard var vault = loadSecretsVault() else { return "" }
        if let val = vault[accountKey] { return val }
        if !UserDefaults.standard.bool(forKey: Self.vaultMigratedDefaultsKey),
           let legacy = try? readLegacyKeychainItem(accountKey: accountKey) {
            vault[accountKey] = legacy
            if saveSecretsVault(vault) { _ = deleteLegacyKeychainItem(accountKey: accountKey) }
            return legacy
        }
        return ""
    }

    @discardableResult
    private func setSecret(_ value: String, accountKey: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var vault = loadSecretsVault() else { return false }
        vault[accountKey] = trimmed.isEmpty ? nil : trimmed
        guard saveSecretsVault(vault) else { return false }
        return deleteLegacyKeychainItem(accountKey: accountKey)
    }

    func finalizeVaultMigrationIfNeeded() {
        guard !UserDefaults.standard.bool(forKey: Self.vaultMigratedDefaultsKey),
              var vault = loadSecretsVault() else { return }
        var keys = Set(providerConfigs.map(\.providerId))
        for account in antigravityAccounts { keys.insert(antigravityKeychainKey(account.id)) }
        var migrated: [String] = []
        var conflicting = false
        do {
            for key in keys {
                guard let old = try readLegacyKeychainItem(accountKey: key) else { continue }
                if let existing = vault[key], existing != old { conflicting = true; continue }
                vault[key] = old
                migrated.append(key)
            }
        } catch { return }
        if !migrated.isEmpty {
            guard saveSecretsVault(vault) else { return }
            for key in migrated where !deleteLegacyKeychainItem(accountKey: key) { return }
        }
        if !conflicting { UserDefaults.standard.set(true, forKey: Self.vaultMigratedDefaultsKey) }
    }

    // Translation is independent of the quota dashboard's enabled providers.
    func translationKey() -> String? {
        guard let vault = loadSecretsVault() else { return nil }
        let legacy = Defaults[.translationAIAPIKey]
        if let key = vault["__translation__"] {
            if key == legacy { Defaults.reset(.translationAIAPIKey) }
            return key
        }
        guard !legacy.isEmpty else { return "" }
        return saveTranslationKey(legacy) ? legacy : nil
    }

    func saveTranslationKey(_ value: String) -> Bool {
        guard var vault = loadSecretsVault() else { return false }
        let key = value.trimmingCharacters(in: .whitespacesAndNewlines)
        vault["__translation__"] = key.isEmpty ? nil : key
        guard saveSecretsVault(vault) else { return false }
        Defaults.reset(.translationAIAPIKey)
        return true
    }

    // MARK: - Disk Persistence

    private func defaultConfigs() -> [AiQuotaProviderConfig] {
        AiQuotaProviderId.allCases.map { p in
            AiQuotaProviderConfig(
                providerId: p.rawValue,
                enabled: p.defaultEnabledByDefault,
                region: "cn",
                budgetReference: p.defaultBudgetReference,
                baseUrl: nil
            )
        }
    }

    private func loadConfigsFromDisk() {
        var loaded: [AiQuotaProviderConfig] = []
        if let data = try? Data(contentsOf: configFileURL),
           let decoded = try? JSONDecoder().decode([AiQuotaProviderConfig].self, from: data) {
            loaded = decoded
        }
        let defaults = defaultConfigs()
        var merged = loaded.filter { AiQuotaProviderId(rawValue: $0.providerId) != nil }
        for def in defaults where !merged.contains(where: { $0.providerId == def.providerId }) {
            // Place newly introduced gemini_web right after antigravity for natural grouping
            if def.providerId == AiQuotaProviderId.geminiWeb.rawValue,
               let agIdx = merged.firstIndex(where: { $0.providerId == AiQuotaProviderId.antigravity.rawValue }) {
                merged.insert(def, at: agIdx + 1)
            } else {
                merged.append(def)
            }
        }
        providerConfigs = merged
    }

    private func saveConfigsToDisk() {
        do {
            try FileManager.default.createDirectory(at: configFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(providerConfigs)
            try data.write(to: configFileURL, options: .atomic)
        } catch {
            NSLog("AiQuotaManager saveConfigs error: %@", error.localizedDescription)
        }
    }

    private func loadAntigravityAccountsFromDisk() {
        guard let data = try? Data(contentsOf: accountsFileURL),
              let decoded = try? JSONDecoder().decode([AntigravityAccountRecord].self, from: data) else {
            antigravityAccounts = []
            return
        }
        antigravityAccounts = decoded
    }

    private func saveAntigravityAccountsToDisk() {
        do {
            try FileManager.default.createDirectory(at: accountsFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(antigravityAccounts)
            try data.write(to: accountsFileURL, options: .atomic)
        } catch {
            NSLog("AiQuotaManager saveAntigravityAccounts error: %@", error.localizedDescription)
        }
    }

    private func loadProviderAccountsFromDisk() {
        guard let data = try? Data(contentsOf: providerAccountsFileURL),
              let decoded = try? JSONDecoder().decode([String: [AntigravityAccountRecord]].self, from: data) else {
            providerAccounts = [:]
            return
        }
        providerAccounts = decoded
    }

    private func saveProviderAccountsToDisk() {
        do {
            try FileManager.default.createDirectory(at: providerAccountsFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(providerAccounts)
            try data.write(to: providerAccountsFileURL, options: .atomic)
        } catch {
            NSLog("AiQuotaManager saveProviderAccounts error: %@", error.localizedDescription)
        }
    }

    private func loadCacheFromDisk() {
        guard let data = try? Data(contentsOf: cacheFileURL),
              let decoded = try? JSONDecoder().decode(AiQuotaBridgeResponse.self, from: data) else {
            return
        }
        var seenIds = Set<String>()
        snapshots = decoded.results
            .sorted { $0.updatedEpoch > $1.updatedEpoch }
            .filter { snap in
                let allowed = Set(accounts(for: snap.providerId).map(\.id))
                if !allowed.isEmpty {
                    guard let aid = snap.accountId, allowed.contains(aid) else { return false }
                }
                return seenIds.insert(snap.id).inserted
            }
        if decoded.fetchedEpoch > 0 {
            lastUpdated = Date(timeIntervalSince1970: decoded.fetchedEpoch)
        }
    }

    private func saveCacheToDisk() {
        let payload = AiQuotaBridgeResponse(
            results: snapshots.map { stripCredentials($0) },
            fetchedEpoch: lastUpdated?.timeIntervalSince1970 ?? Date().timeIntervalSince1970
        )
        do {
            try FileManager.default.createDirectory(at: cacheFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(payload)
            try data.write(to: cacheFileURL, options: .atomic)
        } catch {
            NSLog("AiQuotaManager saveCache error: %@", error.localizedDescription)
        }
    }
}

private extension String {
    var nilIfEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
