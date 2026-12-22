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
    // MARK: - Antigravity Multi-Account OAuth & One-Click Import

    func autoImportCodexBarAccountsIfNeeded() async {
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

    func antigravityKeychainKey(_ accountId: String) -> String {
        "antigravity_acct_\(accountId)"
    }

    func providerAccountKeychainKey(providerId: String, accountId: String) -> String {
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

    func setAccounts(_ list: [AntigravityAccountRecord], for providerId: String) {
        if providerId == "antigravity" {
            antigravityAccounts = list
            saveAntigravityAccountsToDisk()
        } else {
            providerAccounts[providerId] = list
            saveProviderAccountsToDisk()
        }
    }

    func upsertAccount(providerId: String, email: String, credentialsJSON: String, manual: Bool = false) -> Bool {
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

    func buildAntigravityPayloads() -> [AntigravityAccountBridgePayload] {
        buildAccountPayloads(for: "antigravity")
    }

    func buildAccountPayloads(for providerId: String) -> [AntigravityAccountBridgePayload] {
        accounts(for: providerId).compactMap { rec in
            let json = getSecret(accountKey: providerAccountKeychainKey(providerId: providerId, accountId: rec.id))
            guard !json.isEmpty else { return nil }
            let customLabel = rec.label.trimmingCharacters(in: .whitespacesAndNewlines)
            return AntigravityAccountBridgePayload(id: rec.id, email: rec.email, label: customLabel.isEmpty ? rec.email : customLabel, credentialsJSON: json)
        }
    }

}
