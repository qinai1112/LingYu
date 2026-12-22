import CommonCrypto
import Darwin
import Foundation
import Security
import SQLite3

extension AiQuotaEngine {
    // MARK: - Phase 2 Total Billing Engine (Today / 30 Days / All-Time + Persistent Ledger)

    struct BillingDayStat: Codable {
        var tokens: Int
        var costUSD: Double
    }

    struct BillingFileCacheEntry: Codable {
        var mtime: Double
        var size: Int64
        var daily: [String: BillingDayStat] // date -> stat
    }

    struct BillingLedgerFile: Codable {
        var version: Int
        /// Permanent daily ledger: [providerId: [yyyy-MM-dd: BillingDayStat]]
        /// Never shrinks historical days if original session logs are later pruned.
        var ledger: [String: [String: BillingDayStat]]
        /// Incremental file scan cache keyed by absolute file path
        var fileCache: [String: BillingFileCacheEntry]
    }

    var billingLedgerURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("boringNotch/ai_billing_ledger.json")
    }

    func fetchBillingSummary(forceRescan: Bool = false) -> String {
        let now = Date()
        let cal = Calendar.current
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd"
        let todayKey = df.string(from: now)
        let start30Date = cal.date(byAdding: .day, value: -29, to: cal.startOfDay(for: now)) ?? now
        let start30Key = df.string(from: start30Date)

        var state = loadBillingLedger()
        var needsFullRebuild = forceRescan
        if state.version < 3 {
            // Version 3 fixes Antigravity per-step timestamp attribution via steps.metadata
            // and removes cross-day double-counting caused by file mtime fallback.
            state = BillingLedgerFile(version: 3, ledger: [:], fileCache: [:])
            needsFullRebuild = true
        }
        if needsFullRebuild {
            state.fileCache.removeAll()
        }

        let claudeDaily = scanClaudeBilling(fileCache: &state.fileCache)
        let codexDaily = scanCodexBilling(fileCache: &state.fileCache)
        let agyDaily = scanAntigravityBilling(fileCache: &state.fileCache)

        mergeProviderDaily(providerId: "claude", scanned: claudeDaily, overwriteScanned: needsFullRebuild, recentCutoffDay: start30Key, into: &state.ledger)
        mergeProviderDaily(providerId: "codex", scanned: codexDaily, overwriteScanned: needsFullRebuild, recentCutoffDay: start30Key, into: &state.ledger)
        mergeProviderDaily(providerId: "antigravity", scanned: agyDaily, overwriteScanned: needsFullRebuild, recentCutoffDay: start30Key, into: &state.ledger)

        saveBillingLedger(state)

        func aggregate(filter: (String) -> Bool) -> AiBillingPeriodTotals {
            var totalCost = 0.0
            var totalTokens = 0
            var byProv: [AiBillingProviderBreakdown] = []
            for pid in ["claude", "codex", "antigravity"] {
                guard let days = state.ledger[pid] else { continue }
                var pCost = 0.0
                var pTok = 0
                for (day, stat) in days where filter(day) {
                    pCost += stat.costUSD
                    pTok += stat.tokens
                }
                if pCost > 0.0001 || pTok > 0 {
                    byProv.append(AiBillingProviderBreakdown(providerId: pid, costUSD: pCost, tokens: pTok))
                    totalCost += pCost
                    totalTokens += pTok
                }
            }
            byProv.sort { $0.costUSD > $1.costUSD }
            return AiBillingPeriodTotals(costUSD: totalCost, tokens: totalTokens, byProvider: byProv)
        }

        let todayTotals = aggregate { $0 == todayKey }
        let last30Totals = aggregate { $0 >= start30Key && $0 <= todayKey }
        let allTimeTotals = aggregate { _ in true }

        // Build contiguous 30-day series (global + per-provider) for trend bar charts
        var daily30: [AiBillingDailyBucket] = []
        var daily30ByProvider: [String: [AiBillingDailyBucket]] = [:]
        let providerIds = Array(state.ledger.keys)
        for pid in providerIds {
            daily30ByProvider[pid] = []
        }

        for offset in stride(from: -29, through: 0, by: 1) {
            if let d = cal.date(byAdding: .day, value: offset, to: cal.startOfDay(for: now)) {
                let key = df.string(from: d)
                var cost = 0.0
                var toks = 0
                for pid in providerIds {
                    let s = state.ledger[pid]?[key]
                    let pCost = s?.costUSD ?? 0.0
                    let pToks = s?.tokens ?? 0
                    cost += pCost
                    toks += pToks
                    daily30ByProvider[pid, default: []].append(AiBillingDailyBucket(date: key, costUSD: pCost, tokens: pToks))
                }
                daily30.append(AiBillingDailyBucket(date: key, costUSD: cost, tokens: toks))
            }
        }

        let resp = AiBillingSummaryResponse(
            today: todayTotals,
            last30Days: last30Totals,
            allTime: allTimeTotals,
            daily30: daily30,
            daily30ByProvider: daily30ByProvider,
            scannedEpoch: now.timeIntervalSince1970
        )
        guard let data = try? JSONEncoder().encode(resp),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }

    func loadBillingLedger() -> BillingLedgerFile {
        guard let data = try? Data(contentsOf: billingLedgerURL),
              let decoded = try? JSONDecoder().decode(BillingLedgerFile.self, from: data) else {
            return BillingLedgerFile(version: 3, ledger: [:], fileCache: [:])
        }
        return decoded
    }

    func saveBillingLedger(_ state: BillingLedgerFile) {
        let dir = billingLedgerURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(state) {
            try? data.write(to: billingLedgerURL, options: .atomic)
        }
    }

    func mergeProviderDaily(
        providerId: String,
        scanned: [String: BillingDayStat],
        overwriteScanned: Bool,
        recentCutoffDay: String,
        into ledger: inout [String: [String: BillingDayStat]]
    ) {
        if overwriteScanned {
            ledger[providerId] = scanned
            return
        }
        var existing = ledger[providerId] ?? [:]
        // For recent days (within 30-day active window), trust the freshly scanned data
        // so corrected timestamps or moved files never leave phantom stale days behind.
        for day in Array(existing.keys) where day >= recentCutoffDay {
            if scanned[day] == nil {
                existing.removeValue(forKey: day)
            }
        }
        for (day, stat) in scanned {
            if day >= recentCutoffDay {
                existing[day] = stat
            } else if let prev = existing[day] {
                // Keep max for archived days older than 30 days in case old logs were pruned
                existing[day] = BillingDayStat(
                    tokens: max(prev.tokens, stat.tokens),
                    costUSD: max(prev.costUSD, stat.costUSD)
                )
            } else {
                existing[day] = stat
            }
        }
        ledger[providerId] = existing
    }

    func billingDayKey(fromEpoch epoch: Double) -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd"
        return df.string(from: Date(timeIntervalSince1970: epoch))
    }

    func billingDayKey(fromISO iso: String?) -> String? {
        guard let ep = parseIsoEpoch(iso) else { return nil }
        return billingDayKey(fromEpoch: ep)
    }

    func fileMeta(_ url: URL) -> (mtime: Double, size: Int64)? {
        guard let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let mdate = vals.contentModificationDate else {
            return nil
        }
        return (mdate.timeIntervalSince1970, Int64(vals.fileSize ?? 0))
    }

    func accumulateDaily(_ map: [String: BillingDayStat], into total: inout [String: BillingDayStat]) {
        for (day, s) in map {
            var cur = total[day] ?? BillingDayStat(tokens: 0, costUSD: 0)
            cur.tokens += s.tokens
            cur.costUSD += s.costUSD
            total[day] = cur
        }
    }

}
