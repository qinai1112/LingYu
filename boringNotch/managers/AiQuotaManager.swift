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
    @Published var billingSummary: AiBillingSummary? = nil
    @Published var isRefreshingBilling: Bool = false
    @Published var providerConfigs: [AiQuotaProviderConfig] = []
    @Published var antigravityAccounts: [AntigravityAccountRecord] = []
    @Published var providerAccounts: [String: [AntigravityAccountRecord]] = [:]
    @Published var snapshots: [AiQuotaSnapshotItem] = []
    @Published var isRefreshing: Bool = false
    @Published var isLoggingInAntigravity: Bool = false
    @Published var loggingInProviderId: String? = nil
    @Published var lastUpdated: Date? = nil
    @Published var lowQuotaBanner: AiLowQuotaAlert? = nil
    @Published var lastTestFeedback: [String: String] = [:]

    let keychainService = "com.lingyu.aiquota.apikeys"
    let codexBarAutoImportKey = "aiQuotaCodexBarAutoImportedV1"
    var pollTimer: Timer?
    var pollingSuspended = false
    var startupRefreshPending = false
    var bannerDismissTask: Task<Void, Never>?
    var lastAlertTimestamps: [String: Date] = [:]
    var lastObservedWindowRemaining: [String: Double] = [:]
    var pendingAlertsQueue: [AiLowQuotaAlert] = []
    var defaultsCancellables: Set<AnyCancellable> = []
    var secretsVaultCache: [String: String]? = nil

    var configFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("boringNotch/ai_quota_config.json")
    }

    var accountsFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("boringNotch/ai_quota_antigravity_accounts.json")
    }

    var providerAccountsFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("boringNotch/ai_quota_provider_accounts.json")
    }

    var cacheFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("boringNotch/ai_quota_cache.json")
    }

    var billingCacheFileURL: URL {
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


    // MARK: - Settings & Polling Lifecycle (True Zero Overhead When Disabled)

    func runStartupRefresh() async {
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

    func observeSettings() {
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

    func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    func schedulePolling() {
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


    // MARK: - Refresh & Single Provider Test

    func buildRequestItem(for cfg: AiQuotaProviderConfig) -> AiQuotaBridgeRequestItem {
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

    func persistRefreshedCredentialsIfNeeded(_ items: [AiQuotaSnapshotItem]) {
        for item in items {
            if let aid = item.accountId,
               let updated = item.updatedCredentialsJSON,
               !updated.isEmpty,
               accounts(for: item.providerId).contains(where: { $0.id == aid }) {
                setSecret(updated, accountKey: providerAccountKeychainKey(providerId: item.providerId, accountId: aid))
            }
        }
    }

    var requestTokens: [String: UUID] = [:]
    var retryTask: Task<Void, Never>?

    func retryIncompleteRefresh() {
        guard retryTask == nil else { return }
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(45))
            guard let self else { return }
            defer { self.retryTask = nil }
            guard !Task.isCancelled, !self.pollingSuspended, Defaults[.aiQuotaRefreshIntervalMinutes] > 0 else { return }
            await self.refreshNow(force: true)
        }
    }

    func mergeQuota(_ results: [AiQuotaSnapshotItem], providers: Set<String>) {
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

    func stripCredentials(_ item: AiQuotaSnapshotItem) -> AiQuotaSnapshotItem {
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


}

extension String {
    var nilIfEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
