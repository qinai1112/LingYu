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
extension AiQuotaManager {
    // MARK: - macOS Desktop WidgetKit Snapshot Publisher (App Group)

    struct WidgetExportQuotaItem: Codable {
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

    struct WidgetExportBillingProvider: Codable {
        let providerId: String
        let name: String
        let iconAssetName: String
        let brandHex: String
        let costUSD: Double
        let tokens: Int
    }

    struct WidgetExportDailyPoint: Codable {
        let date: String
        let costUSD: Double
        let tokens: Int
    }

    struct WidgetExportBillingPayload: Codable {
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

    struct WidgetExportPayload: Codable {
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

    static let widgetSnapshotQueue = DispatchQueue(label: "com.lingyu.aiquota.widget.snapshot", qos: .utility)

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

    static let vaultAccountKey = "__lingyu_vault_v1__"
    static let vaultMigratedDefaultsKey = "aiQuotaSecretsVaultMigrated_v2"

    func loadSecretsVault() -> [String: String]? {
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

    func saveSecretsVault(_ vault: [String: String]) -> Bool {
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

    func readLegacyKeychainItem(accountKey: String) throws -> String? {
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

    func deleteLegacyKeychainItem(accountKey: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: accountKey
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    func getSecret(accountKey: String) -> String {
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
    func setSecret(_ value: String, accountKey: String) -> Bool {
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

    func defaultConfigs() -> [AiQuotaProviderConfig] {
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

    func loadConfigsFromDisk() {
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

    func saveConfigsToDisk() {
        do {
            try FileManager.default.createDirectory(at: configFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(providerConfigs)
            try data.write(to: configFileURL, options: .atomic)
        } catch {
            NSLog("AiQuotaManager saveConfigs error: %@", error.localizedDescription)
        }
    }

    func loadAntigravityAccountsFromDisk() {
        guard let data = try? Data(contentsOf: accountsFileURL),
              let decoded = try? JSONDecoder().decode([AntigravityAccountRecord].self, from: data) else {
            antigravityAccounts = []
            return
        }
        antigravityAccounts = decoded
    }

    func saveAntigravityAccountsToDisk() {
        do {
            try FileManager.default.createDirectory(at: accountsFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(antigravityAccounts)
            try data.write(to: accountsFileURL, options: .atomic)
        } catch {
            NSLog("AiQuotaManager saveAntigravityAccounts error: %@", error.localizedDescription)
        }
    }

    func loadProviderAccountsFromDisk() {
        guard let data = try? Data(contentsOf: providerAccountsFileURL),
              let decoded = try? JSONDecoder().decode([String: [AntigravityAccountRecord]].self, from: data) else {
            providerAccounts = [:]
            return
        }
        providerAccounts = decoded
    }

    func saveProviderAccountsToDisk() {
        do {
            try FileManager.default.createDirectory(at: providerAccountsFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(providerAccounts)
            try data.write(to: providerAccountsFileURL, options: .atomic)
        } catch {
            NSLog("AiQuotaManager saveProviderAccounts error: %@", error.localizedDescription)
        }
    }

    func loadCacheFromDisk() {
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

    func saveCacheToDisk() {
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
