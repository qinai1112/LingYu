import CommonCrypto
import Darwin
import Foundation
import Security
import SQLite3

extension AiQuotaEngine {
    // MARK: - 4. Gemini Web App (gemini.google.com/usage via Browser Cookies or Manual Cookie)

    struct ChromiumBrowserDef {
        let name: String
        let baseDir: String
        let keychainService: String
        let keychainAccount: String
    }

    func fetchGeminiWeb(manualCookie: String?) -> AiQuotaProviderResult {
        // 1. Try manual Cookie header if user pasted one in Settings
        if let manual = manualCookie?.trimmingCharacters(in: .whitespacesAndNewlines), !manual.isEmpty {
            let cleaned = manual.hasPrefix("Cookie:") ? String(manual.dropFirst(7)).trimmingCharacters(in: .whitespaces) : manual
            let res = queryGeminiWeb(cookieHeader: cleaned, sourceLabel: "手动 Cookie")
            if res.available { return res }
            return res
        }

        // 2. Auto-detect signed-in Chromium browser cookies (Edge / Chrome / Arc / Brave / Vivaldi / Chromium)
        let sessions = readChromiumGoogleCookieHeaders()
        guard !sessions.isEmpty else {
            return unavailable("gemini_web", isBalance: false, message: "请在浏览器登录 gemini.google.com 或粘贴 Cookie")
        }

        var lastError = "未检测到有效 Gemini 登录"
        for sess in sessions {
            let res = queryGeminiWeb(cookieHeader: sess.cookieHeader, sourceLabel: sess.browserName)
            if res.available { return res }
            if let msg = res.statusMessage, !msg.isEmpty {
                lastError = msg
            }
        }
        return unavailable("gemini_web", isBalance: false, message: lastError)
    }

    func queryGeminiWeb(cookieHeader: String, sourceLabel: String) -> AiQuotaProviderResult {
        let signature = "2/5lDNmBrHIZkSoin7wYb4bP/STTnKMgWgTsrorauoKeg="
        let variables = "{\"g1Request\":{\"entrypoints\":[\"GEMINI_USAGE_SETTINGS_UPGRADE_BANNER\"]},\"workspaceRequest\":{\"recommendationsForSurfaceRequests\":[]},\"includeUsageLimits\":true}"
        guard let sigEnc = urlQueryEncode(signature),
              let varEnc = urlQueryEncode(variables) else {
            return unavailable("gemini_web", isBalance: false, message: "请求编码失败")
        }

        for prefix in ["", "/u/1", "/u/2", "/u/3"] {
            let url = "https://gemini.google.com\(prefix)/_/BardChatUi/graphql/schemas/GEMINI_WEB_GRAPHQL/executeQuery?query_signature=\(sigEnc)&variables=\(varEnc)"
            let headers = [
                "Cookie": cookieHeader,
                "Referer": "https://gemini.google.com/usage",
                "Origin": "https://gemini.google.com",
                "Accept": "*/*",
                "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36"
            ]
            guard let (status, respHeaders, data) = httpRequestNoRedirect(url: url, method: "GET", headers: headers) else {
                return unavailable("gemini_web", isBalance: false, message: "网络不可达")
            }

            if (300...399).contains(status) {
                let loc = (respHeaders["location"] ?? "").lowercased()
                if loc.contains("google.com/sorry") {
                    return unavailable("gemini_web", isBalance: false, message: "需在浏览器打开 gemini.google.com/usage 验证")
                }
                if loc.contains("accounts.google.com") {
                    break
                }
            }
            if status == 401 || status == 403 { break }
            if status == 429 { return unavailable("gemini_web", isBalance: false, message: "请求频繁，稍后重试") }
            guard status == 200, var text = String(data: data, encoding: .utf8) else { continue }

            let trimmedStart = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedStart.hasPrefix("<") { break } // HTML login page

            // Strip Google XSSI prefix ")]}'"
            if trimmedStart.hasPrefix(")]}'") {
                text = String(trimmedStart.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                text = trimmedStart
            }

            guard let jsonData = text.data(using: .utf8),
                  let results = try? JSONSerialization.jsonObject(with: jsonData) as? [[String: Any]] else {
                continue
            }

            var usageObj: [String: Any]? = nil
            var sawDenied = false
            var sawNullViewer = false

            for entry in results {
                guard let dataField = entry["data"] as? [String: Any] else { continue }
                if dataField["viewer"] is NSNull {
                    sawNullViewer = true
                    continue
                }
                guard let viewer = dataField["viewer"] as? [String: Any] else { continue }
                if let limits = viewer["if_can_see_usage_limits"] as? [String: Any],
                   let rpcs = limits["rpcs"] as? [String: Any],
                   let info = rpcs["getUsageInfo"] as? [String: Any] {
                    usageObj = info
                    break
                }
                if let rpcs = viewer["rpcs"] as? [String: Any],
                   let info = rpcs["getUsageInfo"] as? [String: Any] {
                    usageObj = info
                    break
                }
                if viewer["if_can_see_usage_limits"] is NSNull {
                    sawDenied = true
                }
            }

            if let usage = usageObj, let pools = usage["pools"] as? [[String: Any]] {
                var fiveHour: AiQuotaWindowResult?
                var weekly: AiQuotaWindowResult?

                for pool in pools {
                    let poolType = (pool["poolType"] as? String) ?? ""
                    guard let usedFrac = numberDouble(pool["percentageUsed"]), usedFrac >= 0 else { continue }
                    let remPct = max(0, min(100, (1.0 - usedFrac) * 100.0))
                    let gxu = pool["gxu"] as? [String: Any]
                    let resetEpoch = parseIsoEpoch(gxu?["windowRefreshesAt"] as? String)

                    if poolType == "GXU_FIVE_HOURLY" {
                        fiveHour = AiQuotaWindowResult(label: "5小时", remainingPercent: remPct, resetEpoch: resetEpoch, resetText: nil)
                    } else if poolType == "GXU_WEEKLY" {
                        weekly = AiQuotaWindowResult(label: "7天", remainingPercent: remPct, resetEpoch: resetEpoch, resetText: nil)
                    }
                }

                if let primary = fiveHour ?? weekly {
                    let tier = (usage["subscriptionTier"] as? String) ?? ""
                    let plan: String
                    if tier == "TIER1" { plan = "Pro" }
                    else if tier == "TIER2" { plan = "Ultra" }
                    else { plan = "网页端" }

                    return AiQuotaProviderResult(
                        providerId: "gemini_web",
                        accountId: nil,
                        accountLabel: nil,
                        available: true,
                        isBalanceBased: false,
                        primary: primary,
                        secondary: fiveHour != nil ? weekly : nil,
                        balanceAmount: nil,
                        balanceCurrency: nil,
                        balanceTotalReference: nil,
                        planLabel: plan,
                        statusMessage: nil,
                        updatedEpoch: Date().timeIntervalSince1970,
                        updatedCredentialsJSON: nil,
                        isActiveAccount: true
                    )
                }
            }

            if sawNullViewer { break }
            if sawDenied { continue }
        }

        return unavailable("gemini_web", isBalance: false, message: "\(sourceLabel) 未检测到 Gemini 额度页权限")
    }

    func readChromiumGoogleCookieHeaders() -> [(browserName: String, cookieHeader: String)] {
        let appSupport = NSHomeDirectory() + "/Library/Application Support"
        let browsers: [ChromiumBrowserDef] = [
            ChromiumBrowserDef(name: "Edge", baseDir: appSupport + "/Microsoft Edge", keychainService: "Microsoft Edge Safe Storage", keychainAccount: "Microsoft Edge"),
            ChromiumBrowserDef(name: "Chrome", baseDir: appSupport + "/Google/Chrome", keychainService: "Chrome Safe Storage", keychainAccount: "Chrome"),
            ChromiumBrowserDef(name: "Arc", baseDir: appSupport + "/Arc/User Data", keychainService: "Arc Safe Storage", keychainAccount: "Arc"),
            ChromiumBrowserDef(name: "Brave", baseDir: appSupport + "/BraveSoftware/Brave-Browser", keychainService: "Brave Safe Storage", keychainAccount: "Brave"),
            ChromiumBrowserDef(name: "Vivaldi", baseDir: appSupport + "/Vivaldi", keychainService: "Vivaldi Safe Storage", keychainAccount: "Vivaldi"),
            ChromiumBrowserDef(name: "Chromium", baseDir: appSupport + "/Chromium", keychainService: "Chromium Safe Storage", keychainAccount: "Chromium")
        ]

        struct CandidateProfile {
            let browser: ChromiumBrowserDef
            let cookiesPath: String
            let mtime: Date
        }

        let fm = FileManager.default
        var candidates: [CandidateProfile] = []
        for b in browsers {
            guard let entries = try? fm.contentsOfDirectory(atPath: b.baseDir) else { continue }
            for entry in entries where entry == "Default" || entry.hasPrefix("Profile ") {
                for rel in ["\(entry)/Network/Cookies", "\(entry)/Cookies"] {
                    let cPath = (b.baseDir as NSString).appendingPathComponent(rel)
                    guard let attrs = try? fm.attributesOfItem(atPath: cPath),
                          let mtime = attrs[.modificationDate] as? Date else { continue }
                    candidates.append(CandidateProfile(browser: b, cookiesPath: cPath, mtime: mtime))
                }
            }
        }
        candidates.sort { $0.mtime > $1.mtime }

        var results: [(String, String)] = []
        for cand in candidates.prefix(5) {
            if let header = extractGoogleCookiesFromSQLite(cookiesPath: cand.cookiesPath, browser: cand.browser) {
                results.append((cand.browser.name, header))
            }
        }
        return results
    }

    func extractGoogleCookiesFromSQLite(cookiesPath: String, browser: ChromiumBrowserDef) -> String? {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("lingyu_ck_\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        } catch {
            return nil
        }
        defer { try? fm.removeItem(at: tempDir) }

        let dstDB = tempDir.appendingPathComponent("Cookies")
        do {
            try fm.copyItem(atPath: cookiesPath, toPath: dstDB.path)
            for suffix in ["-wal", "-shm"] {
                let srcExtra = cookiesPath + suffix
                if fm.fileExists(atPath: srcExtra) {
                    try? fm.copyItem(atPath: srcExtra, toPath: dstDB.path + suffix)
                }
            }
        } catch {
            return nil
        }

        var db: OpaquePointer?
        // Open disposable copy read-write so SQLite can cleanly replay WAL sidecars (-wal/-shm)
        guard sqlite3_open_v2(dstDB.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }

        // Read DB version (Chromium >= 24 prepends 32-byte SHA-256 host_key digest to decrypted value)
        var dbVersion = 0
        var verStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT value FROM meta WHERE key = 'version' LIMIT 1", -1, &verStmt, nil) == SQLITE_OK {
            if sqlite3_step(verStmt) == SQLITE_ROW, let cStr = sqlite3_column_text(verStmt, 0) {
                dbVersion = Int(String(cString: cStr)) ?? 0
            }
        }
        sqlite3_finalize(verStmt)

        struct RawCookie {
            let host: String
            let name: String
            let plainValue: String
            let encrypted: Data
        }

        var rawCookies: [RawCookie] = []
        let sql = "SELECT host_key, name, value, encrypted_value FROM cookies WHERE host_key IN ('.google.com', 'google.com', 'gemini.google.com', '.gemini.google.com')"
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                let host = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
                let name = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
                let plain = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
                let blobLen = Int(sqlite3_column_bytes(stmt, 3))
                let encData: Data
                if blobLen > 0, let ptr = sqlite3_column_blob(stmt, 3) {
                    encData = Data(bytes: ptr, count: blobLen)
                } else {
                    encData = Data()
                }
                if !name.isEmpty {
                    rawCookies.append(RawCookie(host: host, name: name, plainValue: plain, encrypted: encData))
                }
            }
        }
        sqlite3_finalize(stmt)

        // Only access Keychain if this browser profile actually has Google auth cookies!
        let hasAuthCookie = rawCookies.contains { $0.name == "__Secure-1PSID" || $0.name == "SID" }
        guard hasAuthCookie else { return nil }

        guard let aesKey = deriveChromiumAESKey(for: browser) else { return nil }

        // Prefer gemini.google.com cookies over .google.com on name collisions
        let sorted = rawCookies.sorted { lhs, rhs in
            let lSpec = lhs.host.contains("gemini") ? 1 : 0
            let rSpec = rhs.host.contains("gemini") ? 1 : 0
            return lSpec < rSpec
        }

        var cookieMap: [String: String] = [:]
        for rc in sorted {
            let val: String?
            if !rc.plainValue.isEmpty {
                val = rc.plainValue
            } else if rc.encrypted.count > 3 {
                val = decryptChromiumCookieV10(rc.encrypted, key: aesKey, stripDomainHash: dbVersion >= 24)
            } else {
                val = nil
            }
            if let v = val, !v.isEmpty, !v.contains("\n"), !v.contains("\r") {
                cookieMap[rc.name] = v
            }
        }

        guard cookieMap["__Secure-1PSID"] != nil || cookieMap["SID"] != nil else { return nil }
        return cookieMap.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
    }

    func deriveChromiumAESKey(for browser: ChromiumBrowserDef) -> Data? {
        cacheLock.lock()
        if let deniedUntil = browserDeniedUntil[browser.keychainService], Date() < deniedUntil {
            cacheLock.unlock()
            return nil
        }
        var password = browserPasswordCache[browser.keychainService]
        cacheLock.unlock()

        if password == nil {
            // Prefer /usr/bin/security (Apple-signed binary so user's "Always Allow" survives LingYu updates,
            // and works reliably even when invoked from a background XPC service).
            if let out = runCommand("/usr/bin/security", args: [
                "find-generic-password",
                "-s", browser.keychainService,
                "-a", browser.keychainAccount,
                "-w"
            ]) {
                let pw = out.trimmingCharacters(in: .whitespacesAndNewlines)
                if !pw.isEmpty {
                    password = pw
                    cacheLock.lock()
                    browserPasswordCache[browser.keychainService] = pw
                    cacheLock.unlock()
                }
            }
            if password == nil {
                let query: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: browser.keychainService,
                    kSecAttrAccount as String: browser.keychainAccount,
                    kSecReturnData as String: true,
                    kSecMatchLimit as String: kSecMatchLimitOne
                ]
                var item: CFTypeRef?
                let status = SecItemCopyMatching(query as CFDictionary, &item)
                if status == errSecSuccess, let data = item as? Data, let pw = String(data: data, encoding: .utf8), !pw.isEmpty {
                    password = pw
                    cacheLock.lock()
                    browserPasswordCache[browser.keychainService] = pw
                    cacheLock.unlock()
                } else {
                    cacheLock.lock()
                    browserDeniedUntil[browser.keychainService] = Date().addingTimeInterval(600)
                    cacheLock.unlock()
                    return nil
                }
            }
        }

        guard let pw = password, let pwData = pw.data(using: .utf8) else { return nil }
        let salt = Array("saltysalt".utf8)
        var derived = [UInt8](repeating: 0, count: 16)
        let rc = pwData.withUnsafeBytes { pwPtr -> Int32 in
            guard let base = pwPtr.baseAddress?.assumingMemoryBound(to: Int8.self) else { return -1 }
            return CCKeyDerivationPBKDF(
                CCPBKDFAlgorithm(kCCPBKDF2),
                base,
                pwData.count,
                salt,
                salt.count,
                CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1),
                1003,
                &derived,
                derived.count
            )
        }
        guard rc == kCCSuccess else { return nil }
        return Data(derived)
    }

    func decryptChromiumCookieV10(_ blob: Data, key: Data, stripDomainHash: Bool) -> String? {
        guard blob.count > 3,
              blob[0] == UInt8(ascii: "v"),
              blob[1] == UInt8(ascii: "1"),
              (blob[2] == UInt8(ascii: "0") || blob[2] == UInt8(ascii: "1")) else {
            return nil
        }
        let ciphertext = blob.subdata(in: 3..<blob.count)
        guard !ciphertext.isEmpty else { return nil }

        let iv = [UInt8](repeating: 0x20, count: kCCBlockSizeAES128)
        var outBuf = [UInt8](repeating: 0, count: ciphertext.count + kCCBlockSizeAES128)
        var outLen: Int = 0

        let status = key.withUnsafeBytes { keyPtr in
            ciphertext.withUnsafeBytes { ctPtr in
                CCCrypt(
                    CCOperation(kCCDecrypt),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCOptions(kCCOptionPKCS7Padding),
                    keyPtr.baseAddress,
                    key.count,
                    iv,
                    ctPtr.baseAddress,
                    ciphertext.count,
                    &outBuf,
                    outBuf.count,
                    &outLen
                )
            }
        }
        guard status == kCCSuccess, outLen > 0 else { return nil }
        let plainData = Data(outBuf[0..<outLen])

        if stripDomainHash && plainData.count > 32 {
            let sliced = plainData.subdata(in: 32..<plainData.count)
            if let str = String(data: sliced, encoding: .utf8) {
                return str
            }
        }
        return String(data: plainData, encoding: .utf8)
    }

    // MARK: - 5. Gemini CLI (Local OAuth Credentials · Multi-Account + Auto-Refresh)

    func fetchGeminiCliAll(accounts: [AntigravityAccountPayload]) -> [AiQuotaProviderResult] {
        guard !accounts.isEmpty else {
            return [fetchGeminiCli()]
        }
        let localCreds: [String: Any]? = {
            let p = NSHomeDirectory() + "/.gemini/oauth_creds.json"
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: p)),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return obj
        }()
        let localEmail = (localCreds?["email"] as? String) ?? extractEmailFromJWT(localCreds?["id_token"] as? String)
        let localAccess = localCreds?["access_token"] as? String

        let group = DispatchGroup()
        let lock = NSLock()
        var ordered: [(Int, AiQuotaProviderResult)] = []

        for (idx, acct) in accounts.enumerated() {
            group.enter()
            queue.async { [weak self] in
                defer { group.leave() }
                guard let self else { return }
                let res = self.fetchGeminiCliAccount(acct, localEmail: localEmail, localAccess: localAccess)
                lock.lock()
                ordered.append((idx, res))
                lock.unlock()
            }
        }
        _ = group.wait(timeout: .now() + 14.0)
        lock.lock()
        let completed = ordered
        lock.unlock()
        return completed.sorted { $0.0 < $1.0 }.map { $0.1 }
    }

    func fetchGeminiCliAccount(_ acct: AntigravityAccountPayload, localEmail: String?, localAccess: String?) -> AiQuotaProviderResult {
        let fallbackLabel = acct.label ?? "Gemini CLI"
        guard let data = acct.credentialsJSON.data(using: .utf8),
              var cred = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return unavailable("gemini", isBalance: false, message: "凭据格式无效", accountId: acct.id, accountLabel: fallbackLabel)
        }
        var accessToken = (cred["access_token"] as? String) ?? (cred["accessToken"] as? String) ?? ""
        let refreshToken = (cred["refresh_token"] as? String) ?? (cred["refreshToken"] as? String)
        let expiryMs = numberDouble(cred["expiry_date"]) ?? numberDouble(cred["expiryDate"]) ?? 0
        var updatedJSON: String? = nil

        let nowMs = Date().timeIntervalSince1970 * 1000.0
        if (accessToken.isEmpty || (expiryMs > 0 && expiryMs < nowMs + 120_000)),
           let ref = refreshToken, !ref.isEmpty,
           let refreshed = refreshGoogleOAuthToken(cred: cred, refreshToken: ref) {
            accessToken = refreshed.accessToken
            cred["access_token"] = refreshed.accessToken
            if let exp = refreshed.expiryMs { cred["expiry_date"] = exp }
            if let idTok = refreshed.idToken { cred["id_token"] = idTok }
            updatedJSON = (try? JSONSerialization.data(withJSONObject: cred)).flatMap { String(data: $0, encoding: .utf8) }
        }
        guard !accessToken.isEmpty else {
            return unavailable("gemini", isBalance: false, message: "令牌已失效，请重新登录", accountId: acct.id, accountLabel: fallbackLabel)
        }
        let email = (cred["email"] as? String) ?? extractEmailFromJWT(cred["id_token"] as? String) ?? acct.label
        let isActive: Bool = {
            if let le = localEmail?.lowercased(), let e = email?.lowercased(), !le.isEmpty, le == e { return true }
            if let la = localAccess, !la.isEmpty, la == accessToken { return true }
            return false
        }()

        var res = fetchGeminiCliWithToken(accessToken, accountId: acct.id, accountLabel: email ?? fallbackLabel, isActive: isActive, updatedCredsJSON: updatedJSON)
        if !res.available,
           let ref = refreshToken, !ref.isEmpty, updatedJSON == nil,
           let refreshed = refreshGoogleOAuthToken(cred: cred, refreshToken: ref) {
            cred["access_token"] = refreshed.accessToken
            if let exp = refreshed.expiryMs { cred["expiry_date"] = exp }
            if let idTok = refreshed.idToken { cred["id_token"] = idTok }
            updatedJSON = (try? JSONSerialization.data(withJSONObject: cred)).flatMap { String(data: $0, encoding: .utf8) }
            res = fetchGeminiCliWithToken(refreshed.accessToken, accountId: acct.id, accountLabel: email ?? fallbackLabel, isActive: isActive, updatedCredsJSON: updatedJSON)
        }
        return res
    }

    func fetchGeminiCli() -> AiQuotaProviderResult {
        let credsPath = NSHomeDirectory() + "/.gemini/oauth_creds.json"
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: credsPath)),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = root["access_token"] as? String, !token.isEmpty else {
            return unavailable("gemini", isBalance: false, message: "未检测到 Gemini CLI 登录")
        }
        let email = (root["email"] as? String) ?? extractEmailFromJWT(root["id_token"] as? String)
        return fetchGeminiCliWithToken(token, accountId: nil, accountLabel: email, isActive: nil, updatedCredsJSON: nil)
    }

    func fetchGeminiCliWithToken(
        _ token: String,
        accountId: String?,
        accountLabel: String?,
        isActive: Bool?,
        updatedCredsJSON: String?
    ) -> AiQuotaProviderResult {
        let headers = [
            "Authorization": "Bearer \(token)",
            "Content-Type": "application/json",
            "Accept": "application/json"
        ]
        guard let (status, respData) = httpRequest(
            url: "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuota",
            method: "POST",
            headers: headers,
            body: Data("{}".utf8)
        ) else {
            return unavailable("gemini", isBalance: false, message: "网络不可达", accountId: accountId, accountLabel: accountLabel)
        }
        if status == 401 || status == 403 {
            return unavailable("gemini", isBalance: false, message: "令牌已过期，请重新登录或运行 gemini 续期", accountId: accountId, accountLabel: accountLabel)
        }
        if status == 429 {
            return unavailable("gemini", isBalance: false, message: "请求限流 (HTTP 429)，稍后重试", accountId: accountId, accountLabel: accountLabel)
        }
        guard status == 200,
              let json = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
              let buckets = json["buckets"] as? [[String: Any]], !buckets.isEmpty else {
            return unavailable("gemini", isBalance: false, message: "HTTP \(status)", accountId: accountId, accountLabel: accountLabel)
        }

        var minPct = 100.0
        var minReset: Double?
        var maxPct = 0.0
        var maxReset: Double?

        for b in buckets {
            let frac = numberDouble(b["remainingFraction"]) ?? 1.0
            let pct = max(0, min(100, frac * 100.0))
            let reset = parseIsoEpoch(b["resetTime"] as? String)
            if pct <= minPct {
                minPct = pct
                minReset = reset
            }
            if pct >= maxPct {
                maxPct = pct
                maxReset = reset
            }
        }

        let primary = AiQuotaWindowResult(label: "主力模型", remainingPercent: minPct, resetEpoch: minReset, resetText: nil)
        let secondary = buckets.count > 1
            ? AiQuotaWindowResult(label: "轻量模型", remainingPercent: maxPct, resetEpoch: maxReset, resetText: nil)
            : nil

        return AiQuotaProviderResult(
            providerId: "gemini",
            accountId: accountId,
            accountLabel: accountLabel,
            available: true,
            isBalanceBased: false,
            primary: primary,
            secondary: secondary,
            balanceAmount: nil,
            balanceCurrency: nil,
            balanceTotalReference: nil,
            planLabel: "Gemini CLI",
            statusMessage: nil,
            updatedEpoch: Date().timeIntervalSince1970,
            updatedCredentialsJSON: updatedCredsJSON,
            isActiveAccount: isActive
        )
    }

}
