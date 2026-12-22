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

    func loadBillingCacheFromDisk() {
        guard let data = try? Data(contentsOf: billingCacheFileURL),
              let decoded = try? JSONDecoder().decode(AiBillingSummary.self, from: data) else {
            return
        }
        billingSummary = decoded
    }

    func saveBillingCacheToDisk(_ summary: AiBillingSummary) {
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


    // MARK: - Quota Alert Banner (Low Threshold + 100% Restored)

    func seedAlertBaselines(from items: [AiQuotaSnapshotItem]) {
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

    func evaluateLowQuotaAlerts(from items: [AiQuotaSnapshotItem]) {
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

    func enqueueQuotaBanner(_ alert: AiLowQuotaAlert) {
        if lowQuotaBanner == nil {
            showLowQuotaBanner(alert)
        } else if pendingAlertsQueue.count < 3 && !pendingAlertsQueue.contains(alert) && lowQuotaBanner != alert {
            pendingAlertsQueue.append(alert)
        }
    }

    func showLowQuotaBanner(_ alert: AiLowQuotaAlert) {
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

    func accountSortRank(for snap: AiQuotaSnapshotItem, in list: [AntigravityAccountRecord]) -> Int {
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

}
