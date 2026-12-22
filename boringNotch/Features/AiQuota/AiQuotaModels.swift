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

struct AntigravityAccountBridgePayload: Codable {
    let id: String
    let email: String?
    let label: String?
    let credentialsJSON: String
}

struct AiQuotaBridgeRequestItem: Codable {
    let providerId: String
    let apiKey: String?
    let region: String?
    let budgetReference: Double?
    let baseUrl: String?
    let antigravityAccounts: [AntigravityAccountBridgePayload]?
    let accounts: [AntigravityAccountBridgePayload]?
}

struct AiQuotaBridgeRequest: Codable {
    let items: [AiQuotaBridgeRequestItem]
}

struct AiQuotaBridgeResponse: Codable {
    let results: [AiQuotaSnapshotItem]
    let fetchedEpoch: Double
}

struct ImportedAntigravityDTO: Codable {
    let id: String
    let email: String
    let label: String
    let credentialsJSON: String
}

struct AntigravityOAuthReplyDTO: Codable {
    let ok: Bool
    let email: String?
    let credentialsJSON: String?
    let error: String?
}
