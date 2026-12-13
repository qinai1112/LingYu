//
//  AiQuotaManager.swift
//  boringNotch
//
//  Main-app state manager for LingYu's self-contained AI Quota Dashboard.
//  Zero external app dependency; calls BoringNotchXPCHelper for unsandboxed
//  local/API probes, stores user API keys securely in macOS Keychain, and
//  honors the master toggle with true zero overhead when disabled.
//

import AppKit
import Combine
import Defaults
import Foundation
import Security
import SwiftUI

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
    case gemini
    case deepseek
    case glm
    case kimi
    case openrouter

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .antigravity: return "Antigravity"
        case .gemini: return "Gemini CLI"
        case .deepseek: return "DeepSeek"
        case .glm: return "智谱 GLM"
        case .kimi: return "Kimi"
        case .openrouter: return "OpenRouter"
        }
    }

    var shortName: String {
        switch self {
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .antigravity: return "AGY"
        case .gemini: return "Gemini"
        case .deepseek: return "DS"
        case .glm: return "GLM"
        case .kimi: return "Kimi"
        case .openrouter: return "OR"
        }
    }

    var categoryLabel: String {
        switch self {
        case .claude, .codex, .antigravity, .gemini: return "本机自动探测"
        case .deepseek, .glm, .kimi: return "国内主流模型"
        case .openrouter: return "聚合网关"
        }
    }

    var requiresApiKey: Bool {
        switch self {
        case .claude, .codex, .antigravity, .gemini: return false
        case .deepseek, .glm, .kimi, .openrouter: return true
        }
    }

    var supportsRegion: Bool {
        self == .glm || self == .kimi
    }

    var isBalanceBased: Bool {
        self == .deepseek || self == .kimi || self == .openrouter
    }

    var defaultBudgetReference: Double {
        switch self {
        case .deepseek, .kimi: return 100.0
        case .openrouter: return 20.0
        default: return 100.0
        }
    }

    var setupHint: String {
        switch self {
        case .claude: return "无需配置 · 自动读取 Claude Code 登录凭据（5小时 + 7天双窗口）"
        case .codex: return "无需配置 · 自动读取 ~/.codex/auth.json 或钥匙串"
        case .antigravity: return "无需配置 · 自动探测本机运行中的 Antigravity 本地服务"
        case .gemini: return "无需配置 · 自动读取 ~/.gemini/oauth_creds.json"
        case .deepseek: return "填写 DeepSeek API Key，查询官方余额并按参考预算显示电量环"
        case .glm: return "填写智谱 Coding Plan / Z.ai API Key，查询 5 小时与工具额度"
        case .kimi: return "填写 Moonshot (Kimi) API Key，支持国内 .cn / 国际 .ai 节点"
        case .openrouter: return "填写 OpenRouter Management Key 或普通 Key，查询剩余美元额度"
        }
    }

    var brandColor: Color {
        switch self {
        case .claude: return Color(red: 0.98, green: 0.45, blue: 0.09)      // #F97316
        case .codex: return Color(red: 0.22, green: 0.74, blue: 0.97)       // #38BDF8
        case .antigravity: return Color(red: 0.66, green: 0.33, blue: 0.97) // #A855F7
        case .gemini: return Color(red: 0.23, green: 0.51, blue: 0.96)      // #3B82F6
        case .deepseek: return Color(red: 0.30, green: 0.42, blue: 1.00)    // #4D6BFE
        case .glm: return Color(red: 0.15, green: 0.39, blue: 0.92)         // #2563EB
        case .kimi: return Color(red: 0.02, green: 0.71, blue: 0.83)        // #06B6D4
        case .openrouter: return Color(red: 0.85, green: 0.27, blue: 0.94)  // #D946EF
        }
    }

    var symbolName: String {
        switch self {
        case .claude: return "sparkles"
        case .codex: return "chevron.left.forwardslash.chevron.right"
        case .antigravity: return "atom"
        case .gemini: return "wand.and.stars"
        case .deepseek: return "water.waves"
        case .glm: return "cpu"
        case .kimi: return "moon.stars.fill"
        case .openrouter: return "point.3.connected.trianglepath.dotted"
        }
    }
}

struct AiQuotaProviderConfig: Codable, Equatable, Identifiable {
    var providerId: String
    var enabled: Bool
    var region: String // "cn" or "global"
    var budgetReference: Double

    var id: String { providerId }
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
    let available: Bool
    let isBalanceBased: Bool
    let primary: AiQuotaWindow?
    let secondary: AiQuotaWindow?
    let balanceAmount: Double?
    let balanceCurrency: String?
    let balanceTotalReference: Double?
    let planLabel: String?
    let statusMessage: String?
    let updatedEpoch: Double

    var id: String { providerId }

    var provider: AiQuotaProviderId? {
        AiQuotaProviderId(rawValue: providerId)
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
        return "\(Int(round(val)))%"
    }
}

struct AiLowQuotaAlert: Equatable {
    let providerId: String
    let providerName: String
    let remainingPercent: Int
    let resetHint: String
}

private struct AiQuotaBridgeRequestItem: Codable {
    let providerId: String
    let apiKey: String?
    let region: String?
    let budgetReference: Double?
}

private struct AiQuotaBridgeRequest: Codable {
    let items: [AiQuotaBridgeRequestItem]
}

private struct AiQuotaBridgeResponse: Codable {
    let results: [AiQuotaSnapshotItem]
    let fetchedEpoch: Double
}

@MainActor
final class AiQuotaManager: ObservableObject {
    static let shared = AiQuotaManager()

    @Published var activeDeckSubMode: MediaDeckSubMode = .controls
    @Published private(set) var providerConfigs: [AiQuotaProviderConfig] = []
    @Published private(set) var snapshots: [AiQuotaSnapshotItem] = []
    @Published private(set) var isRefreshing: Bool = false
    @Published private(set) var lastUpdated: Date? = nil
    @Published private(set) var lowQuotaBanner: AiLowQuotaAlert? = nil
    @Published private(set) var lastTestFeedback: [String: String] = [:]

    private let keychainService = "com.lingyu.aiquota.apikeys"
    private var pollTimer: Timer?
    private var bannerDismissTask: Task<Void, Never>?
    private var lastAlertTimestamps: [String: Date] = [:]
    private var defaultsCancellables: Set<AnyCancellable> = []

    private var configFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("boringNotch/ai_quota_config.json")
    }

    private var cacheFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("boringNotch/ai_quota_cache.json")
    }

    private init() {
        loadConfigsFromDisk()
        loadCacheFromDisk()
        observeSettings()
        if Defaults[.aiQuotaEnabled] {
            schedulePolling()
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(2.0))
                await self?.refreshNow(force: false)
            }
        }
    }

    // MARK: - Computed Properties for UI

    var isEnabled: Bool {
        Defaults[.aiQuotaEnabled]
    }

    /// Snapshots visible in the MediaDeck AI Quota strip (available or configured with an API key).
    var visibleSnapshots: [AiQuotaSnapshotItem] {
        guard isEnabled else { return [] }
        let enabledIds = Set(providerConfigs.filter { $0.enabled }.map { $0.providerId })
        let ordered = providerConfigs.filter { enabledIds.contains($0.providerId) }.compactMap { cfg -> AiQuotaSnapshotItem? in
            if let snap = snapshots.first(where: { $0.providerId == cfg.providerId }) {
                if snap.available { return snap }
                // Show API-key providers that have a key entered so user sees auth errors clearly
                if let p = AiQuotaProviderId(rawValue: cfg.providerId), p.requiresApiKey, !getApiKey(for: cfg.providerId).isEmpty {
                    return snap
                }
                return nil
            }
            return nil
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

    private func observeSettings() {
        Defaults.publisher(.aiQuotaEnabled)
            .sink { [weak self] change in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if change.newValue {
                        self.schedulePolling()
                        await self.refreshNow(force: true)
                    } else {
                        self.stopPolling()
                        self.activeDeckSubMode = .controls
                        self.lowQuotaBanner = nil
                        self.bannerDismissTask?.cancel()
                    }
                    self.objectWillChange.send()
                }
            }
            .store(in: &defaultsCancellables)

        Defaults.publisher(.aiQuotaRefreshIntervalMinutes)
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
        guard Defaults[.aiQuotaEnabled] else { return }
        let mins = Defaults[.aiQuotaRefreshIntervalMinutes]
        guard mins > 0 else { return } // 0 = manual only
        let interval = TimeInterval(max(2, mins) * 60)
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.refreshNow(force: false)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    // MARK: - Refresh & Single Provider Test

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

        let requestItems = enabledConfigs.map { cfg in
            AiQuotaBridgeRequestItem(
                providerId: cfg.providerId,
                apiKey: getApiKey(for: cfg.providerId).nilIfEmpty,
                region: cfg.region,
                budgetReference: cfg.budgetReference
            )
        }

        guard let reqData = try? JSONEncoder().encode(AiQuotaBridgeRequest(items: requestItems)),
              let reqStr = String(data: reqData, encoding: .utf8),
              let respStr = await XPCHelperClient.shared.fetchAiQuotas(requestJSON: reqStr),
              let respData = respStr.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(AiQuotaBridgeResponse.self, from: respData) else {
            return
        }

        // Preserve previous valid snapshot if a transient network glitch happened on a single provider
        var merged: [AiQuotaSnapshotItem] = []
        for fresh in decoded.results {
            if fresh.available {
                merged.append(fresh)
            } else if let prev = snapshots.first(where: { $0.providerId == fresh.providerId && $0.available }),
                      Date().timeIntervalSince1970 - prev.updatedEpoch < 3600,
                      fresh.statusMessage == "网络不可达" {
                merged.append(prev)
            } else {
                merged.append(fresh)
            }
        }

        snapshots = merged
        lastUpdated = Date()
        saveCacheToDisk()
        evaluateLowQuotaAlerts(from: merged)
    }

    func testSingleProvider(_ providerId: String) async {
        guard let cfg = providerConfigs.first(where: { $0.providerId == providerId }) else { return }
        lastTestFeedback[providerId] = "正在测试…"
        let req = AiQuotaBridgeRequest(items: [
            AiQuotaBridgeRequestItem(
                providerId: cfg.providerId,
                apiKey: getApiKey(for: cfg.providerId).nilIfEmpty,
                region: cfg.region,
                budgetReference: cfg.budgetReference
            )
        ])
        guard let reqData = try? JSONEncoder().encode(req),
              let reqStr = String(data: reqData, encoding: .utf8),
              let respStr = await XPCHelperClient.shared.fetchAiQuotas(requestJSON: reqStr),
              let respData = respStr.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(AiQuotaBridgeResponse.self, from: respData),
              let item = decoded.results.first else {
            lastTestFeedback[providerId] = "XPC 通信失败"
            return
        }

        // Merge into live snapshots
        if let idx = snapshots.firstIndex(where: { $0.providerId == providerId }) {
            snapshots[idx] = item
        } else {
            snapshots.append(item)
        }
        saveCacheToDisk()

        if item.available {
            let center = item.formattedCenterText(showRemaining: true)
            lastTestFeedback[providerId] = "连接成功 · 剩余 \(center)"
        } else {
            lastTestFeedback[providerId] = item.statusMessage ?? "暂无数据"
        }
    }

    // MARK: - Low-Quota Alert Banner

    private func evaluateLowQuotaAlerts(from items: [AiQuotaSnapshotItem]) {
        guard Defaults[.aiQuotaEnabled] && Defaults[.aiQuotaAlertEnabled] else { return }
        let threshold = Double(max(5, min(50, Defaults[.aiQuotaAlertThreshold])))
        let now = Date()

        for item in items where item.available {
            let rem = item.lowestRemainingPercent
            if rem <= threshold {
                if let lastAlert = lastAlertTimestamps[item.providerId], now.timeIntervalSince(lastAlert) < 1800 {
                    continue
                }
                lastAlertTimestamps[item.providerId] = now
                let name = item.provider?.displayName ?? item.providerId
                let resetHint = item.primary?.formattedResetCountdown(at: now) ?? ""
                showLowQuotaBanner(AiLowQuotaAlert(
                    providerId: item.providerId,
                    providerName: name,
                    remainingPercent: Int(round(rem)),
                    resetHint: resetHint
                ))
                break
            } else if rem > threshold + 10 {
                // Recharged/reset -> allow alerting again next time it drops
                lastAlertTimestamps.removeValue(forKey: item.providerId)
            }
        }
    }

    private func showLowQuotaBanner(_ alert: AiLowQuotaAlert) {
        bannerDismissTask?.cancel()
        withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) {
            lowQuotaBanner = alert
        }
        bannerDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(4.2))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.25)) {
                self?.lowQuotaBanner = nil
            }
        }
    }

    func dismissLowQuotaBanner() {
        bannerDismissTask?.cancel()
        lowQuotaBanner = nil
    }

    // MARK: - Provider Config Mutations

    func setProviderEnabled(_ providerId: String, enabled: Bool) {
        guard let idx = providerConfigs.firstIndex(where: { $0.providerId == providerId }) else { return }
        providerConfigs[idx].enabled = enabled
        saveConfigsToDisk()
    }

    func setProviderRegion(_ providerId: String, region: String) {
        guard let idx = providerConfigs.firstIndex(where: { $0.providerId == providerId }) else { return }
        providerConfigs[idx].region = region
        saveConfigsToDisk()
    }

    func setProviderBudget(_ providerId: String, budget: Double) {
        guard let idx = providerConfigs.firstIndex(where: { $0.providerId == providerId }) else { return }
        providerConfigs[idx].budgetReference = max(1, min(100000, budget))
        saveConfigsToDisk()
    }

    func moveProvider(_ providerId: String, delta: Int) {
        guard let idx = providerConfigs.firstIndex(where: { $0.providerId == providerId }) else { return }
        let target = idx + delta
        guard target >= 0 && target < providerConfigs.count else { return }
        let item = providerConfigs.remove(at: idx)
        providerConfigs.insert(item, at: target)
        saveConfigsToDisk()
    }

    // MARK: - Keychain API Key Storage (Zero Plaintext on Disk)

    func getApiKey(for providerId: String) -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: providerId,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess,
              let data = item as? Data,
              let str = String(data: data, encoding: .utf8) else {
            return ""
        }
        return str
    }

    func setApiKey(_ key: String, for providerId: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: providerId
        ]
        if trimmed.isEmpty {
            SecItemDelete(baseQuery as CFDictionary)
            objectWillChange.send()
            return
        }
        guard let data = trimmed.data(using: .utf8) else { return }
        let updateAttrs: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(baseQuery as CFDictionary, updateAttrs as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = baseQuery
            addQuery[kSecValueData as String] = data
            SecItemAdd(addQuery as CFDictionary, nil)
        }
        // Automatically enable provider when user saves an API key
        if let idx = providerConfigs.firstIndex(where: { $0.providerId == providerId }), !providerConfigs[idx].enabled {
            providerConfigs[idx].enabled = true
            saveConfigsToDisk()
        }
        objectWillChange.send()
    }

    // MARK: - Disk Persistence

    private func defaultConfigs() -> [AiQuotaProviderConfig] {
        AiQuotaProviderId.allCases.map { p in
            AiQuotaProviderConfig(
                providerId: p.rawValue,
                enabled: !p.requiresApiKey, // Auto-local providers enabled by default; API-key providers enabled when user adds key or toggles
                region: "cn",
                budgetReference: p.defaultBudgetReference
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
            merged.append(def)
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

    private func loadCacheFromDisk() {
        guard let data = try? Data(contentsOf: cacheFileURL),
              let decoded = try? JSONDecoder().decode(AiQuotaBridgeResponse.self, from: data) else {
            return
        }
        snapshots = decoded.results
        if decoded.fetchedEpoch > 0 {
            lastUpdated = Date(timeIntervalSince1970: decoded.fetchedEpoch)
        }
    }

    private func saveCacheToDisk() {
        let payload = AiQuotaBridgeResponse(
            results: snapshots,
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
