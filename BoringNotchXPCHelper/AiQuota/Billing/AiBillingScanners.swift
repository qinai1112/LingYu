import CommonCrypto
import Darwin
import Foundation
import Security
import SQLite3

extension AiQuotaEngine {
    // MARK: - Billing Scanner 1: Claude Code (~/.claude/projects/**/*.jsonl)

    func claudePricingPerToken(model: String) -> (input: Double, output: Double, cacheCreate: Double, cacheRead: Double) {
        let m = model.lowercased()
        if m.contains("synthetic") || m.isEmpty {
            return (0, 0, 0, 0)
        }
        if m.contains("fable") || m.contains("mythos") {
            return (10e-6, 50e-6, 12.5e-6, 1e-6)
        }
        if m.contains("opus-4-1") || m.contains("opus-4.1") || m.contains("opus-4-2025") || m.contains("opus-3") {
            return (15e-6, 75e-6, 18.75e-6, 1.5e-6)
        }
        if m.contains("opus") {
            // Claude Opus 4.5 / 4.6 / 5.x ($5 / $25 per MTok)
            return (5e-6, 25e-6, 6.25e-6, 5e-7)
        }
        if m.contains("haiku-4") || m.contains("haiku-5") {
            return (1e-6, 5e-6, 1.25e-6, 1e-7)
        }
        if m.contains("haiku") {
            return (8e-7, 4e-6, 1e-6, 8e-8)
        }
        // Sonnet 3.5 / 3.7 / 4 / 4.5 / 4.6
        return (3e-6, 15e-6, 3.75e-6, 3e-7)
    }

    func scanClaudeBilling(fileCache: inout [String: BillingFileCacheEntry]) -> [String: BillingDayStat] {
        var total: [String: BillingDayStat] = [:]
        let root = URL(fileURLWithPath: NSHomeDirectory() + "/.claude/projects", isDirectory: true)
        guard FileManager.default.fileExists(atPath: root.path),
              let enumerator = FileManager.default.enumerator(
                at: root,
                includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
              ) else {
            return total
        }

        for case let url as URL in enumerator {
            guard url.pathExtension.lowercased() == "jsonl",
                  let meta = fileMeta(url) else { continue }
            let path = url.path
            if let cached = fileCache[path],
               abs(cached.mtime - meta.mtime) < 0.5,
               cached.size == meta.size {
                accumulateDaily(cached.daily, into: &total)
                continue
            }

            let perFile = parseClaudeJsonlFile(url: url, fallbackMtime: meta.mtime)
            fileCache[path] = BillingFileCacheEntry(mtime: meta.mtime, size: meta.size, daily: perFile)
            accumulateDaily(perFile, into: &total)
        }
        return total
    }

    func parseClaudeJsonlFile(url: URL, fallbackMtime: Double) -> [String: BillingDayStat] {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        var daily: [String: BillingDayStat] = [:]
        var seenKeys = Set<String>()
        let fallbackDay = billingDayKey(fromEpoch: fallbackMtime)

        for line in raw.split(separator: "\n", omittingEmptySubsequences: true) {
            guard line.contains("\"input_tokens\""),
                  let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let msg = obj["message"] as? [String: Any],
                  let usage = msg["usage"] as? [String: Any] else { continue }

            let msgId = (msg["id"] as? String) ?? ""
            let reqId = (obj["requestId"] as? String) ?? ""
            if !msgId.isEmpty || !reqId.isEmpty {
                let dedup = "\(msgId)|\(reqId)"
                if !seenKeys.insert(dedup).inserted { continue }
            }

            let inputTok = Int(numberDouble(usage["input_tokens"]) ?? 0)
            let cacheCreateTok = Int(numberDouble(usage["cache_creation_input_tokens"]) ?? 0)
            let cacheReadTok = Int(numberDouble(usage["cache_read_input_tokens"]) ?? 0)
            let outputTok = Int(numberDouble(usage["output_tokens"]) ?? 0)
            let sumTok = inputTok + cacheCreateTok + cacheReadTok + outputTok
            guard sumTok > 0 else { continue }

            let model = (msg["model"] as? String) ?? "claude-sonnet-4"
            let rates = claudePricingPerToken(model: model)
            let cost = Double(inputTok) * rates.input
                + Double(cacheCreateTok) * rates.cacheCreate
                + Double(cacheReadTok) * rates.cacheRead
                + Double(outputTok) * rates.output

            let day = billingDayKey(fromISO: obj["timestamp"] as? String) ?? fallbackDay
            var cur = daily[day] ?? BillingDayStat(tokens: 0, costUSD: 0)
            cur.tokens += sumTok
            cur.costUSD += cost
            daily[day] = cur
        }
        return daily
    }

    // MARK: - Billing Scanner 2: Codex (~/.codex/sessions/**/*.jsonl)

    func codexPricingPerToken(model: String) -> (input: Double, output: Double, cacheRead: Double) {
        let m = model.lowercased()
        if m.contains("nano") { return (5e-8, 4e-7, 5e-9) }
        if m.contains("mini") { return (2.5e-7, 2e-6, 2.5e-8) }
        if m.contains("5.2-pro") || m.contains("5.4-pro") { return (2.1e-5, 1.68e-4, 2.1e-6) }
        if m.contains("5-pro") { return (1.5e-5, 1.2e-4, 1.5e-6) }
        if m.contains("5.2") || m.contains("5.3") || m.contains("5.4") { return (1.75e-6, 1.4e-5, 1.75e-7) }
        if m.contains("gpt-5") || m.contains("codex") { return (1.25e-6, 1e-5, 1.25e-7) }
        if m.contains("o3") || m.contains("o4") { return (2e-6, 8e-6, 5e-7) }
        return (1.75e-6, 1.4e-5, 1.75e-7)
    }

    func scanCodexBilling(fileCache: inout [String: BillingFileCacheEntry]) -> [String: BillingDayStat] {
        var total: [String: BillingDayStat] = [:]
        var scannedRolloutPaths = Set<String>()
        let home = NSHomeDirectory()

        for sub in ["/.codex/sessions", "/.codex/archived_sessions"] {
            let root = URL(fileURLWithPath: home + sub, isDirectory: true)
            guard FileManager.default.fileExists(atPath: root.path),
                  let enumerator = FileManager.default.enumerator(
                    at: root,
                    includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
                    options: [.skipsHiddenFiles]
                  ) else {
                continue
            }

            for case let url as URL in enumerator {
                guard url.pathExtension.lowercased() == "jsonl",
                      let meta = fileMeta(url) else { continue }
                let path = url.path
                scannedRolloutPaths.insert(path)
                if let cached = fileCache[path],
                   abs(cached.mtime - meta.mtime) < 0.5,
                   cached.size == meta.size {
                    accumulateDaily(cached.daily, into: &total)
                    continue
                }

                let perFile = parseCodexJsonlFile(url: url, fallbackMtime: meta.mtime)
                fileCache[path] = BillingFileCacheEntry(mtime: meta.mtime, size: meta.size, daily: perFile)
                accumulateDaily(perFile, into: &total)
            }
        }

        // Also scan ~/.codex/state_*.sqlite threads whose JSONL rollouts were already pruned/compacted
        let stateDaily = scanCodexStateSqlite(excludingPaths: scannedRolloutPaths)
        accumulateDaily(stateDaily, into: &total)

        return total
    }

    func scanCodexStateSqlite(excludingPaths: Set<String>) -> [String: BillingDayStat] {
        let codexDir = NSHomeDirectory() + "/.codex"
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: codexDir) else { return [:] }
        let stateFiles = entries
            .filter { $0.hasPrefix("state_") && $0.hasSuffix(".sqlite") }
            .sorted()
        guard let latest = stateFiles.last else { return [:] }

        let dbPath = (codexDir as NSString).appendingPathComponent(latest)
        let fm = FileManager.default
        let hasWal = fm.fileExists(atPath: dbPath + "-wal")
        var openPath = dbPath
        var tempDir: URL? = nil
        if hasWal {
            let td = fm.temporaryDirectory.appendingPathComponent("lingyu_codex_state_\(UUID().uuidString)", isDirectory: true)
            if (try? fm.createDirectory(at: td, withIntermediateDirectories: true)) != nil {
                let dst = td.appendingPathComponent("state.sqlite").path
                if (try? fm.copyItem(atPath: dbPath, toPath: dst)) != nil {
                    try? fm.copyItem(atPath: dbPath + "-wal", toPath: dst + "-wal")
                    try? fm.copyItem(atPath: dbPath + "-shm", toPath: dst + "-shm")
                    openPath = dst
                    tempDir = td
                }
            }
        }
        defer { if let td = tempDir { try? fm.removeItem(at: td) } }

        var db: OpaquePointer?
        let openOK = (hasWal && tempDir != nil)
            ? (sqlite3_open_v2(openPath, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
            : (sqlite3_open_v2("file:\(openPath)?mode=ro&immutable=1", &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK)
        guard openOK, let db else {
            if let db { sqlite3_close(db) }
            return [:]
        }
        defer { sqlite3_close(db) }

        var stmt: OpaquePointer?
        let sql = "SELECT rollout_path, updated_at, tokens_used FROM threads WHERE tokens_used > 0"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [:] }
        defer { sqlite3_finalize(stmt) }

        var daily: [String: BillingDayStat] = [:]
        // Blended GPT-5 Codex effective rate (~80% cached input, ~15% uncached input, ~5% output ≈ $0.56 / 1M tokens)
        let blendedPerToken = 0.56e-6

        while sqlite3_step(stmt) == SQLITE_ROW {
            let rPath = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            if !rPath.isEmpty && excludingPaths.contains(rPath) { continue }
            let updatedSec = Double(sqlite3_column_int64(stmt, 1))
            let toks = Int(sqlite3_column_int64(stmt, 2))
            guard toks > 0, updatedSec > 1_500_000_000 else { continue }
            let day = billingDayKey(fromEpoch: updatedSec)
            var cur = daily[day] ?? BillingDayStat(tokens: 0, costUSD: 0)
            cur.tokens += toks
            cur.costUSD += Double(toks) * blendedPerToken
            daily[day] = cur
        }
        return daily
    }

    func parseCodexJsonlFile(url: URL, fallbackMtime: Double) -> [String: BillingDayStat] {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        var daily: [String: BillingDayStat] = [:]
        let fallbackDay = billingDayKey(fromEpoch: fallbackMtime)
        var currentModel = "gpt-5.2-codex"
        var prevTotalInput = 0
        var prevTotalCached = 0
        var prevTotalOutput = 0

        for line in raw.split(separator: "\n", omittingEmptySubsequences: true) {
            let isTurnCtx = line.contains("\"turn_context\"")
            let isTokenCount = line.contains("\"token_count\"")
            guard isTurnCtx || isTokenCount,
                  let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let payload = obj["payload"] as? [String: Any] else { continue }

            if isTurnCtx {
                if let m = payload["model"] as? String, !m.isEmpty {
                    currentModel = m
                }
                continue
            }

            guard let info = payload["info"] as? [String: Any] else { continue }

            var dIn = 0
            var dCached = 0
            var dOut = 0

            if let tot = info["total_token_usage"] as? [String: Any] {
                let ti = Int(numberDouble(tot["input_tokens"]) ?? 0)
                let tc = Int(numberDouble(tot["cached_input_tokens"]) ?? 0)
                let to = Int(numberDouble(tot["output_tokens"]) ?? 0)
                if ti >= prevTotalInput && to >= prevTotalOutput {
                    dIn = ti - prevTotalInput
                    dCached = max(0, tc - prevTotalCached)
                    dOut = to - prevTotalOutput
                    prevTotalInput = ti
                    prevTotalCached = tc
                    prevTotalOutput = to
                } else if let last = info["last_token_usage"] as? [String: Any] {
                    dIn = Int(numberDouble(last["input_tokens"]) ?? 0)
                    dCached = Int(numberDouble(last["cached_input_tokens"]) ?? 0)
                    dOut = Int(numberDouble(last["output_tokens"]) ?? 0)
                    prevTotalInput = ti
                    prevTotalCached = tc
                    prevTotalOutput = to
                }
            } else if let last = info["last_token_usage"] as? [String: Any] {
                dIn = Int(numberDouble(last["input_tokens"]) ?? 0)
                dCached = Int(numberDouble(last["cached_input_tokens"]) ?? 0)
                dOut = Int(numberDouble(last["output_tokens"]) ?? 0)
            }

            let sumTok = dIn + dOut
            guard sumTok > 0 else { continue }
            let uncachedIn = max(0, dIn - dCached)
            let rates = codexPricingPerToken(model: currentModel)
            let cost = Double(uncachedIn) * rates.input
                + Double(dCached) * rates.cacheRead
                + Double(dOut) * rates.output

            let day = billingDayKey(fromISO: obj["timestamp"] as? String) ?? fallbackDay
            var cur = daily[day] ?? BillingDayStat(tokens: 0, costUSD: 0)
            cur.tokens += sumTok
            cur.costUSD += cost
            daily[day] = cur
        }
        return daily
    }

    // MARK: - Billing Scanner 3: Antigravity (~/.gemini/antigravity*/conversations/*.db)

    func antigravityPricingPerToken(model: String) -> (input: Double, cacheRead: Double, output: Double) {
        let n = model.lowercased()
        if n.contains("opus") { return (15e-6, 1.5e-6, 75e-6) }
        if n.contains("sonnet") { return (3e-6, 3e-7, 15e-6) }
        if n.contains("haiku") { return (8e-7, 8e-8, 4e-6) }
        if n.contains("neon") || n.contains("ultra") { return (2.5e-6, 2.5e-7, 15e-6) }
        if n.contains("carbon") || n.contains("pro") { return (2e-6, 2e-7, 12e-6) }
        if n.contains("hydrogen") || n.contains("argon") { return (1.25e-6, 1.25e-7, 10e-6) }
        if n.contains("flash") || n.contains("lite") || n.contains("mini") { return (3e-7, 3e-8, 2.5e-6) }
        if n.contains("gpt") || n.contains("codex") || n.contains("o3") || n.contains("o4") { return (2.5e-6, 2.5e-7, 10e-6) }
        return (2e-6, 2e-7, 12e-6)
    }

    func scanAntigravityBilling(fileCache: inout [String: BillingFileCacheEntry]) -> [String: BillingDayStat] {
        var total: [String: BillingDayStat] = [:]
        let home = NSHomeDirectory()
        let dirs = [
            home + "/.gemini/antigravity/conversations",
            home + "/.gemini/antigravity-ide/conversations",
            home + "/.gemini/antigravity-cli/conversations"
        ]
        let fm = FileManager.default
        for dir in dirs {
            guard let files = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for name in files where name.hasSuffix(".db") {
                let full = (dir as NSString).appendingPathComponent(name)
                let url = URL(fileURLWithPath: full)
                guard let meta = fileMeta(url) else { continue }
                // Also incorporate -wal mtime/size if present so live conversations refresh immediately
                let walURL = URL(fileURLWithPath: full + "-wal")
                let walMeta = fileMeta(walURL)
                let effMtime = max(meta.mtime, walMeta?.mtime ?? 0)
                let effSize = meta.size + (walMeta?.size ?? 0)

                if let cached = fileCache[full],
                   abs(cached.mtime - effMtime) < 0.5,
                   cached.size == effSize {
                    accumulateDaily(cached.daily, into: &total)
                    continue
                }

                let perFile = parseAntigravityConversationDB(dbPath: full, fallbackMtime: effMtime)
                fileCache[full] = BillingFileCacheEntry(mtime: effMtime, size: effSize, daily: perFile)
                accumulateDaily(perFile, into: &total)
            }
        }
        return total
    }

    func parseAntigravityConversationDB(dbPath: String, fallbackMtime: Double) -> [String: BillingDayStat] {
        let fm = FileManager.default
        let hasWal = fm.fileExists(atPath: dbPath + "-wal")
        var openPath = dbPath
        var tempDir: URL? = nil

        if hasWal {
            let td = fm.temporaryDirectory.appendingPathComponent("lingyu_agy_\(UUID().uuidString)", isDirectory: true)
            if (try? fm.createDirectory(at: td, withIntermediateDirectories: true)) != nil {
                let dst = td.appendingPathComponent("conv.db").path
                if (try? fm.copyItem(atPath: dbPath, toPath: dst)) != nil {
                    try? fm.copyItem(atPath: dbPath + "-wal", toPath: dst + "-wal")
                    try? fm.copyItem(atPath: dbPath + "-shm", toPath: dst + "-shm")
                    openPath = dst
                    tempDir = td
                }
            }
        }
        defer {
            if let td = tempDir { try? fm.removeItem(at: td) }
        }

        var db: OpaquePointer?
        let openOK: Bool
        if hasWal && tempDir != nil {
            openOK = sqlite3_open_v2(openPath, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK
        } else {
            let uri = "file:\(openPath)?mode=ro&immutable=1"
            openOK = sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK
        }
        guard openOK, let db else {
            if let db { sqlite3_close(db) }
            return [:]
        }
        defer { sqlite3_close(db) }

        // First read step timestamps from `steps` table so every gen_metadata row is attributed
        // to the exact calendar day it occurred (matches agy-beautify telemetry.mjs).
        var stepTimeByIdx: [Int: Double] = [:]
        var lastStepSec: Double = 0
        var stepStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT idx, metadata FROM steps", -1, &stepStmt, nil) == SQLITE_OK, let stepStmt {
            defer { sqlite3_finalize(stepStmt) }
            while sqlite3_step(stepStmt) == SQLITE_ROW {
                let idx = Int(sqlite3_column_int64(stepStmt, 0))
                guard let ptr = sqlite3_column_blob(stepStmt, 1) else { continue }
                let len = Int(sqlite3_column_bytes(stepStmt, 1))
                guard len > 0, len <= 2 * 1024 * 1024 else { continue }
                let bytes = Array(UnsafeBufferPointer(start: ptr.assumingMemoryBound(to: UInt8.self), count: len))
                if let tsSec = decodeAntigravityStepTimestamp(bytes), tsSec > 1_500_000_000 {
                    stepTimeByIdx[idx] = tsSec
                    if tsSec > lastStepSec { lastStepSec = tsSec }
                }
            }
        }

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT data FROM gen_metadata", -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return [:]
        }
        defer { sqlite3_finalize(stmt) }

        var daily: [String: BillingDayStat] = [:]
        var seenResponseIDs = Set<String>()
        let fallbackDay = billingDayKey(fromEpoch: lastStepSec > 1_500_000_000 ? lastStepSec : fallbackMtime)

        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let ptr = sqlite3_column_blob(stmt, 0) else { continue }
            let len = Int(sqlite3_column_bytes(stmt, 0))
            guard len > 0, len <= 4 * 1024 * 1024 else { continue }
            let bytes = Array(UnsafeBufferPointer(start: ptr.assumingMemoryBound(to: UInt8.self), count: len))
            guard let turn = decodeAntigravityGenMetadata(bytes) else { continue }
            if let rid = turn.responseId, !rid.isEmpty {
                if !seenResponseIDs.insert(rid).inserted { continue }
            }
            let effectiveOut = turn.totalOut > 0 ? turn.totalOut : (turn.output + turn.reasoning)
            let sumTok = turn.newInput + turn.cacheRead + effectiveOut
            guard sumTok > 0 else { continue }

            let modelKey = turn.label.isEmpty ? turn.model : turn.label
            let rates = antigravityPricingPerToken(model: modelKey)
            let cost = Double(turn.newInput) * rates.input
                + Double(turn.cacheRead) * rates.cacheRead
                + Double(effectiveOut) * rates.output

            var resolvedEpoch: Double? = nil
            for si in turn.stepIndices {
                if let ts = stepTimeByIdx[si], ts > (resolvedEpoch ?? 0) {
                    resolvedEpoch = ts
                }
            }
            if resolvedEpoch == nil, let sec = turn.timestampSec {
                resolvedEpoch = Double(sec)
            }
            let day = resolvedEpoch.map { billingDayKey(fromEpoch: $0) } ?? fallbackDay
            var cur = daily[day] ?? BillingDayStat(tokens: 0, costUSD: 0)
            cur.tokens += sumTok
            cur.costUSD += cost
            daily[day] = cur
        }
        return daily
    }

    struct AgyProtoTurn {
        var stepIndices: [Int] = []
        var newInput = 0
        var cacheRead = 0
        var totalOut = 0
        var output = 0
        var reasoning = 0
        var responseId: String? = nil
        var model = ""
        var label = ""
        var timestampSec: Int64? = nil
    }

    func decodeAntigravityStepTimestamp(_ bytes: [UInt8]) -> Double? {
        func readVarint(_ slice: ArraySlice<UInt8>, idx: inout Int) -> UInt64? {
            var res: UInt64 = 0
            for shift in 0..<10 {
                guard idx < slice.endIndex else { return nil }
                let b = slice[idx]
                idx += 1
                res |= UInt64(b & 0x7F) << (shift * 7)
                if b & 0x80 == 0 { return res }
            }
            return nil
        }

        func readTimestampMsg(_ slice: ArraySlice<UInt8>) -> Double? {
            var idx = slice.startIndex
            var sec: UInt64 = 0
            var nano: UInt64 = 0
            while idx < slice.endIndex {
                guard let tag = readVarint(slice, idx: &idx) else { break }
                let num = Int(tag >> 3)
                let wire = Int(tag & 7)
                if wire == 0 {
                    guard let v = readVarint(slice, idx: &idx) else { break }
                    if num == 1 { sec = v }
                    else if num == 2 { nano = v }
                } else if wire == 1 {
                    guard idx + 8 <= slice.endIndex else { break }
                    idx += 8
                } else if wire == 2 {
                    guard let len64 = readVarint(slice, idx: &idx),
                          let len = Int(exactly: len64),
                          len >= 0, idx + len <= slice.endIndex else { break }
                    idx += len
                } else if wire == 5 {
                    guard idx + 4 <= slice.endIndex else { break }
                    idx += 4
                } else {
                    break
                }
            }
            guard sec > 1_500_000_000, sec < 2_500_000_000 else { return nil }
            return Double(sec) + Double(nano) / 1e9
        }

        var idx = bytes.startIndex
        var best: Double = 0
        let slice = bytes[...]
        while idx < slice.endIndex {
            guard let tag = readVarint(slice, idx: &idx) else { break }
            let num = Int(tag >> 3)
            let wire = Int(tag & 7)
            if wire == 0 {
                guard readVarint(slice, idx: &idx) != nil else { break }
            } else if wire == 1 {
                guard idx + 8 <= slice.endIndex else { break }
                idx += 8
            } else if wire == 2 {
                guard let len64 = readVarint(slice, idx: &idx),
                      let len = Int(exactly: len64),
                      len >= 0, idx + len <= slice.endIndex else { break }
                let sub = slice[idx..<(idx + len)]
                idx += len
                if num == 1 || num == 7 || num == 8, let ts = readTimestampMsg(sub) {
                    if ts > best { best = ts }
                }
            } else if wire == 5 {
                guard idx + 4 <= slice.endIndex else { break }
                idx += 4
            } else {
                break
            }
        }
        return best > 0 ? best : nil
    }

    func decodeAntigravityGenMetadata(_ bytes: [UInt8]) -> AgyProtoTurn? {
        func readVarint(_ slice: ArraySlice<UInt8>, idx: inout Int) -> UInt64? {
            var res: UInt64 = 0
            for shift in 0..<10 {
                guard idx < slice.endIndex else { return nil }
                let b = slice[idx]
                idx += 1
                res |= UInt64(b & 0x7F) << (shift * 7)
                if b & 0x80 == 0 { return res }
            }
            return nil
        }

        func walkFields(_ slice: ArraySlice<UInt8>, visit: (Int, Int, UInt64?, ArraySlice<UInt8>?) -> Void) {
            var idx = slice.startIndex
            while idx < slice.endIndex {
                guard let tag = readVarint(slice, idx: &idx) else { return }
                let num = Int(tag >> 3)
                let wire = Int(tag & 7)
                if wire == 0 {
                    guard let v = readVarint(slice, idx: &idx) else { return }
                    visit(num, wire, v, nil)
                } else if wire == 1 {
                    guard idx + 8 <= slice.endIndex else { return }
                    idx += 8
                } else if wire == 2 {
                    guard let len64 = readVarint(slice, idx: &idx),
                          let len = Int(exactly: len64),
                          len >= 0, idx + len <= slice.endIndex else { return }
                    let sub = slice[idx..<(idx + len)]
                    idx += len
                    visit(num, wire, nil, sub)
                } else if wire == 5 {
                    guard idx + 4 <= slice.endIndex else { return }
                    idx += 4
                } else {
                    return
                }
            }
        }

        var turn = AgyProtoTurn()
        var foundChat = false

        walkFields(bytes[...]) { num, wire, val, sub in
            if num == 2 {
                if wire == 0, let v = val, let iv = Int(exactly: v) {
                    turn.stepIndices.append(iv)
                } else if wire == 2, let packed = sub {
                    var pIdx = packed.startIndex
                    while pIdx < packed.endIndex {
                        guard let v = readVarint(packed, idx: &pIdx), let iv = Int(exactly: v) else { break }
                        turn.stepIndices.append(iv)
                    }
                }
                return
            }
            guard num == 1, wire == 2, let chatSlice = sub else { return }
            foundChat = true
            walkFields(chatSlice) { cNum, cWire, _, cSub in
                guard cWire == 2, let data = cSub else { return }
                switch cNum {
                case 4: // Usage
                    walkFields(data) { uNum, uWire, uVal, uSub in
                        if uWire == 0, let v = uVal, let iv = Int(exactly: v) {
                            switch uNum {
                            case 2: turn.newInput = iv
                            case 3: turn.totalOut = iv
                            case 5: turn.cacheRead = iv
                            case 9: turn.reasoning = iv
                            case 10: turn.output = iv
                            default: break
                            }
                        } else if uWire == 2, uNum == 11, let rs = uSub,
                                  let s = String(bytes: rs, encoding: .utf8) {
                            turn.responseId = s
                        }
                    }
                case 9: // Generation -> optional Timestamp
                    walkFields(data) { gNum, gWire, _, gSub in
                        guard gNum == 4, gWire == 2, let tSub = gSub else { return }
                        walkFields(tSub) { tNum, tWire, tVal, _ in
                            if tNum == 1, tWire == 0, let sec = tVal, sec > 1_500_000_000, sec < 2_500_000_000 {
                                turn.timestampSec = Int64(sec)
                            }
                        }
                    }
                case 19:
                    if let s = String(bytes: data, encoding: .utf8) { turn.model = s }
                case 21:
                    if let s = String(bytes: data, encoding: .utf8) { turn.label = s }
                default:
                    break
                }
            }
        }

        return foundChat ? turn : nil
    }
}
