import CommonCrypto
import Darwin
import Foundation
import Security
import SQLite3

extension AiQuotaEngine {
    // MARK: - 3b. Antigravity Multi-Account OAuth Login & CodexBar One-Click Import

    func importCodexBarAntigravityAccounts() -> String {
        var found: [ImportedAntigravityAccount] = []
        var seenEmails = Set<String>()

        func appendAccount(rawToken: String, fallbackLabel: String?) {
            var jsonData = rawToken.data(using: .utf8)
            var obj: [String: Any]? = jsonData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            if obj == nil, let b64 = Data(base64Encoded: rawToken) {
                obj = try? JSONSerialization.jsonObject(with: b64) as? [String: Any]
                jsonData = b64
            }
            guard let dict = obj,
                  let refresh = (dict["refresh_token"] as? String) ?? (dict["refreshToken"] as? String),
                  !refresh.isEmpty,
                  let cleanData = jsonData,
                  let cleanJSON = String(data: cleanData, encoding: .utf8) else {
                return
            }
            let email = ((dict["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                ?? extractEmailFromJWT((dict["id_token"] as? String) ?? (dict["idToken"] as? String))
                ?? fallbackLabel
                ?? "Antigravity"
            let key = email.lowercased()
            guard !seenEmails.contains(key) else { return }
            seenEmails.insert(key)
            found.append(ImportedAntigravityAccount(
                id: UUID().uuidString,
                email: email,
                label: email,
                credentialsJSON: cleanJSON
            ))
        }

        let cfgPath = NSHomeDirectory() + "/.config/codexbar/config.json"
        if let data = try? Data(contentsOf: URL(fileURLWithPath: cfgPath)),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let providers = root["providers"] as? [[String: Any]],
           let ag = providers.first(where: { ($0["id"] as? String) == "antigravity" }),
           let tokenAccounts = ag["tokenAccounts"] as? [String: Any],
           let accounts = tokenAccounts["accounts"] as? [[String: Any]] {
            for acc in accounts {
                if let tok = acc["token"] as? String {
                    let lbl = (acc["externalIdentifier"] as? String) ?? (acc["label"] as? String)
                    appendAccount(rawToken: tok, fallbackLabel: lbl)
                }
            }
        }

        let singlePath = NSHomeDirectory() + "/.codexbar/antigravity/oauth_creds.json"
        if let raw = try? String(contentsOfFile: singlePath, encoding: .utf8) {
            appendAccount(rawToken: raw, fallbackLabel: nil)
        }

        guard let out = try? JSONEncoder().encode(found),
              let str = String(data: out, encoding: .utf8) else {
            return "[]"
        }
        return str
    }

    func startAntigravityOAuthLogin() -> String {
        func replyErr(_ msg: String) -> String {
            let r = AntigravityOAuthLoginReply(ok: false, email: nil, credentialsJSON: nil, error: msg)
            return (try? JSONEncoder().encode(r)).flatMap { String(data: $0, encoding: .utf8) } ?? "{\"ok\":false}"
        }

        guard let client = discoverAntigravityOAuthClient() else {
            return replyErr("未检测到 Antigravity 客户端，请先安装 Antigravity.app")
        }

        // Bind ephemeral local loopback server on 127.0.0.1:0
        let serverFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard serverFD >= 0 else { return replyErr("无法创建本地回调端口") }
        defer { Darwin.close(serverFD) }

        var yes: Int32 = 1
        Darwin.setsockopt(serverFD, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(serverFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else { return replyErr("本地回调绑定失败") }

        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(serverFD, $0, &addrLen)
            }
        }
        let port = Int(UInt16(bigEndian: boundAddr.sin_port))
        guard port > 0, Darwin.listen(serverFD, 4) == 0 else {
            return replyErr("无法监听本地回调端口")
        }

        let state = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let redirectURI = "http://127.0.0.1:\(port)/oauth-callback"
        let query = formURLEncoded([
            ("client_id", client.clientId),
            ("redirect_uri", redirectURI),
            ("response_type", "code"),
            ("scope", "openid https://www.googleapis.com/auth/userinfo.email https://www.googleapis.com/auth/cloud-platform"),
            ("access_type", "offline"),
            ("prompt", "consent select_account"),
            ("state", state)
        ])
        let authURL = "https://accounts.google.com/o/oauth2/v2/auth?\(query)"

        _ = runCommand("/usr/bin/open", args: [authURL])

        // Wait up to 120 seconds for browser callback
        let deadline = Date().addingTimeInterval(120)
        var authCode: String? = nil

        while Date() < deadline {
            var pfd = pollfd(fd: serverFD, events: Int16(POLLIN), revents: 0)
            let pr = Darwin.poll(&pfd, 1, 1000)
            if pr <= 0 { continue }

            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let cfd = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(serverFD, $0, &clientLen)
                }
            }
            if cfd < 0 { continue }

            var buf = [UInt8](repeating: 0, count: 8192)
            let n = Darwin.read(cfd, &buf, buf.count - 1)
            let reqText = n > 0 ? (String(bytes: buf[0..<n], encoding: .utf8) ?? "") : ""
            let firstLine = reqText.components(separatedBy: "\r\n").first ?? ""
            let parts = firstLine.split(separator: " ")
            let pathPart = parts.count >= 2 ? String(parts[1]) : "/"

            if pathPart.hasPrefix("/oauth-callback"),
               let comps = URLComponents(string: "http://127.0.0.1\(pathPart)") {
                let items = comps.queryItems ?? []
                let retState = items.first(where: { $0.name == "state" })?.value
                let code = items.first(where: { $0.name == "code" })?.value
                let errParam = items.first(where: { $0.name == "error" })?.value

                if let code, !code.isEmpty, retState == state {
                    authCode = code
                    let html = "<!doctype html><html><meta charset='utf-8'><body style='background:#111;color:#fff;font-family:-apple-system,sans-serif;display:flex;align-items:center;justify-content:center;height:100vh;margin:0'><div style='text-align:center'><h2>✅ 灵屿授权成功</h2><p style='opacity:.7'>Antigravity 账号已连接，可以关闭此标签页返回灵屿。</p></div></body></html>"
                    let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nConnection: close\r\n\r\n\(html)"
                    _ = resp.withCString { Darwin.write(cfd, $0, strlen($0)) }
                    Darwin.close(cfd)
                    break
                } else if let errParam {
                    let html = "<!doctype html><html><meta charset='utf-8'><body style='background:#111;color:#fff;font-family:-apple-system,sans-serif;display:flex;align-items:center;justify-content:center;height:100vh;margin:0'><div><h2>授权已取消 (\(errParam))</h2></div></body></html>"
                    let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nConnection: close\r\n\r\n\(html)"
                    _ = resp.withCString { Darwin.write(cfd, $0, strlen($0)) }
                    Darwin.close(cfd)
                    return replyErr("授权未完成：\(errParam)")
                }
            }

            let resp404 = "HTTP/1.1 404 Not Found\r\nConnection: close\r\n\r\n"
            _ = resp404.withCString { Darwin.write(cfd, $0, strlen($0)) }
            Darwin.close(cfd)
        }

        guard let code = authCode else {
            return replyErr("等待登录超时（120 秒）")
        }

        // Exchange authorization code for tokens
        let form = formURLEncoded([
            ("client_id", client.clientId),
            ("client_secret", client.clientSecret),
            ("code", code),
            ("redirect_uri", redirectURI),
            ("grant_type", "authorization_code")
        ])
        guard let (status, data) = httpRequest(
            url: "https://oauth2.googleapis.com/token",
            method: "POST",
            headers: ["Content-Type": "application/x-www-form-urlencoded"],
            body: form.data(using: .utf8)
        ), status == 200,
           let tokenJSON = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let accessToken = tokenJSON["access_token"] as? String, !accessToken.isEmpty else {
            return replyErr("交换 Google 令牌失败")
        }

        let refreshToken = (tokenJSON["refresh_token"] as? String) ?? ""
        let idToken = tokenJSON["id_token"] as? String
        let expiresIn = numberDouble(tokenJSON["expires_in"]) ?? 3600
        let expiryMs = (Date().timeIntervalSince1970 + expiresIn) * 1000.0

        var email = extractEmailFromJWT(idToken)
        if email == nil,
           let (ust, udata) = httpRequest(
               url: "https://www.googleapis.com/oauth2/v2/userinfo",
               method: "GET",
               headers: ["Authorization": "Bearer \(accessToken)"]
           ), ust == 200,
           let ujson = try? JSONSerialization.jsonObject(with: udata) as? [String: Any],
           let e = ujson["email"] as? String, !e.isEmpty {
            email = e
        }

        var credDict: [String: Any] = [
            "access_token": accessToken,
            "refresh_token": refreshToken,
            "expiry_date": expiryMs,
            "client_id": client.clientId,
            "client_secret": client.clientSecret
        ]
        if let idToken { credDict["id_token"] = idToken }
        if let email { credDict["email"] = email }

        guard let credData = try? JSONSerialization.data(withJSONObject: credDict),
              let credStr = String(data: credData, encoding: .utf8) else {
            return replyErr("序列化凭据失败")
        }

        let okReply = AntigravityOAuthLoginReply(ok: true, email: email ?? "Google 账号", credentialsJSON: credStr, error: nil)
        return (try? JSONEncoder().encode(okReply)).flatMap { String(data: $0, encoding: .utf8) } ?? "{\"ok\":false}"
    }

    // MARK: - 3c. Universal Multi-Account OAuth Login & Local Account Import (Codex / Claude / Gemini / Copilot / Cursor)

    func encodeOAuthReply(_ reply: AntigravityOAuthLoginReply) -> String {
        (try? JSONEncoder().encode(reply)).flatMap { String(data: $0, encoding: .utf8) } ?? "{\"ok\":false}"
    }

    func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    func sha256Base64URL(_ text: String) -> String {
        let input = Data(text.utf8)
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        input.withUnsafeBytes { rawBuf in
            _ = CC_SHA256(rawBuf.baseAddress, CC_LONG(input.count), &digest)
        }
        return base64URLEncode(Data(digest))
    }

    func randomPKCEVerifier() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return base64URLEncode(Data(bytes))
    }

    func startProviderOAuthLogin(providerId: String) -> String {
        switch providerId {
        case "antigravity", "gemini":
            return startAntigravityOAuthLogin()
        case "codex":
            return startCodexOAuthLogin()
        default:
            return encodeOAuthReply(AntigravityOAuthLoginReply(ok: false, email: nil, credentialsJSON: nil, error: "该平台不支持本地回调 OAuth，请使用本机导入或手动添加"))
        }
    }

    func startCodexOAuthLogin() -> String {
        func replyErr(_ msg: String) -> String {
            encodeOAuthReply(AntigravityOAuthLoginReply(ok: false, email: nil, credentialsJSON: nil, error: msg))
        }

        // OpenAI Codex CLI registered redirect URI uses localhost:1455/auth/callback
        let serverFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard serverFD >= 0 else { return replyErr("无法创建本地回调端口") }
        defer { Darwin.close(serverFD) }

        var yes: Int32 = 1
        Darwin.setsockopt(serverFD, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(1455).bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(serverFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            return replyErr("回调端口 1455 被占用（请先关闭正在登录中的 Codex CLI 后重试）")
        }
        guard Darwin.listen(serverFD, 4) == 0 else {
            return replyErr("无法监听本地回调端口 1455")
        }

        let verifier = randomPKCEVerifier()
        let challenge = sha256Base64URL(verifier)
        let state = randomPKCEVerifier()
        let redirectURI = "http://localhost:1455/auth/callback"
        let query = formURLEncoded([
            ("response_type", "code"),
            ("client_id", Self.codexOAuthClientID),
            ("redirect_uri", redirectURI),
            ("scope", "openid profile email offline_access"),
            ("code_challenge", challenge),
            ("code_challenge_method", "S256"),
            ("id_token_add_organizations", "true"),
            ("codex_cli_simplified_flow", "true"),
            ("state", state)
        ])
        let authURL = "https://auth.openai.com/oauth/authorize?\(query)"
        _ = runCommand("/usr/bin/open", args: [authURL])

        let deadline = Date().addingTimeInterval(150)
        var authCode: String? = nil

        while Date() < deadline {
            var pfd = pollfd(fd: serverFD, events: Int16(POLLIN), revents: 0)
            let pr = Darwin.poll(&pfd, 1, 1000)
            if pr <= 0 { continue }

            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let cfd = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(serverFD, $0, &clientLen)
                }
            }
            if cfd < 0 { continue }

            var buf = [UInt8](repeating: 0, count: 8192)
            let n = Darwin.read(cfd, &buf, buf.count - 1)
            let reqText = n > 0 ? (String(bytes: buf[0..<n], encoding: .utf8) ?? "") : ""
            let firstLine = reqText.components(separatedBy: "\r\n").first ?? ""
            let parts = firstLine.split(separator: " ")
            let pathPart = parts.count >= 2 ? String(parts[1]) : "/"

            if pathPart.hasPrefix("/auth/callback"),
               let comps = URLComponents(string: "http://localhost:1455\(pathPart)") {
                let items = comps.queryItems ?? []
                let retState = items.first(where: { $0.name == "state" })?.value
                let code = items.first(where: { $0.name == "code" })?.value
                let errParam = items.first(where: { $0.name == "error" })?.value

                if let code, !code.isEmpty, retState == state {
                    authCode = code
                    let html = "<!doctype html><html><meta charset='utf-8'><body style='background:#111;color:#fff;font-family:-apple-system,sans-serif;display:flex;align-items:center;justify-content:center;height:100vh;margin:0'><div style='text-align:center'><h2>✅ 灵屿授权成功</h2><p style='opacity:.7'>Codex 账号已添加到灵屿，可关闭此标签页。</p></div></body></html>"
                    let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nConnection: close\r\n\r\n\(html)"
                    _ = resp.withCString { Darwin.write(cfd, $0, strlen($0)) }
                    Darwin.close(cfd)
                    break
                } else if let errParam {
                    let html = "<!doctype html><html><meta charset='utf-8'><body style='background:#111;color:#fff;font-family:-apple-system,sans-serif;display:flex;align-items:center;justify-content:center;height:100vh;margin:0'><div><h2>授权已取消 (\(errParam))</h2></div></body></html>"
                    let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nConnection: close\r\n\r\n\(html)"
                    _ = resp.withCString { Darwin.write(cfd, $0, strlen($0)) }
                    Darwin.close(cfd)
                    return replyErr("授权未完成：\(errParam)")
                }
            }

            let resp404 = "HTTP/1.1 404 Not Found\r\nConnection: close\r\n\r\n"
            _ = resp404.withCString { Darwin.write(cfd, $0, strlen($0)) }
            Darwin.close(cfd)
        }

        guard let code = authCode else {
            return replyErr("等待 Codex 登录超时（150 秒）")
        }

        let form = formURLEncoded([
            ("grant_type", "authorization_code"),
            ("code", code),
            ("redirect_uri", redirectURI),
            ("client_id", Self.codexOAuthClientID),
            ("code_verifier", verifier)
        ])
        guard let (status, data) = httpRequest(
            url: "https://auth.openai.com/oauth/token",
            method: "POST",
            headers: ["Content-Type": "application/x-www-form-urlencoded", "Accept": "application/json"],
            body: form.data(using: .utf8)
        ), status == 200,
           let tokenJSON = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let accessToken = tokenJSON["access_token"] as? String, !accessToken.isEmpty else {
            return replyErr("交换 OpenAI 令牌失败")
        }

        let refreshToken = (tokenJSON["refresh_token"] as? String) ?? ""
        let idToken = tokenJSON["id_token"] as? String
        let email = extractEmailFromJWT(idToken) ?? extractEmailFromJWT(accessToken) ?? "Codex 账号"
        let accountId = extractCodexAccountIdFromJWT(idToken) ?? extractCodexAccountIdFromJWT(accessToken)

        var tokensDict: [String: Any] = [
            "access_token": accessToken,
            "refresh_token": refreshToken
        ]
        if let idToken { tokensDict["id_token"] = idToken }
        if let accountId { tokensDict["account_id"] = accountId }
        let credDict: [String: Any] = [
            "auth_mode": "chatgpt",
            "email": email,
            "tokens": tokensDict
        ]
        guard let credData = try? JSONSerialization.data(withJSONObject: credDict),
              let credStr = String(data: credData, encoding: .utf8) else {
            return replyErr("序列化 Codex 凭据失败")
        }
        return encodeOAuthReply(AntigravityOAuthLoginReply(ok: true, email: email, credentialsJSON: credStr, error: nil))
    }

    func exchangeProviderOAuthCode(providerId: String, code: String, verifier: String, state: String) -> String {
        func replyErr(_ msg: String) -> String {
            encodeOAuthReply(AntigravityOAuthLoginReply(ok: false, email: nil, credentialsJSON: nil, error: msg))
        }
        guard providerId == "claude" else {
            return replyErr("不支持的授权码交换平台")
        }

        let cleaned = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return replyErr("授权码不能为空") }
        let parts = cleaned.split(separator: "#", maxSplits: 1).map(String.init)
        let rawCode = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
        let rawState = (parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : state)

        let payload: [String: Any] = [
            "grant_type": "authorization_code",
            "code": rawCode,
            "state": rawState,
            "client_id": Self.claudeOAuthClientID,
            "redirect_uri": Self.claudeOAuthRedirectURI,
            "code_verifier": verifier
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload),
              let (status, data) = httpRequest(
                url: "https://console.anthropic.com/v1/oauth/token",
                method: "POST",
                headers: ["Content-Type": "application/json", "Accept": "application/json"],
                body: body
              ) else {
            return replyErr("网络请求 Anthropic OAuth 失败")
        }
        guard status == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accessToken = json["access_token"] as? String, !accessToken.isEmpty else {
            return replyErr("交换 Claude 令牌失败（HTTP \(status)），请确认粘贴了完整授权码")
        }

        let refreshToken = (json["refresh_token"] as? String) ?? ""
        let expiresIn = numberDouble(json["expires_in"]) ?? 28800
        let expiresAtMs = (Date().timeIntervalSince1970 + expiresIn) * 1000.0
        let accountObj = json["account"] as? [String: Any]
        let email = (accountObj?["email_address"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? (json["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? "Claude 账号"

        var oauthDict: [String: Any] = [
            "accessToken": accessToken,
            "refreshToken": refreshToken,
            "expiresAt": expiresAtMs,
            "email": email
        ]
        if let scope = json["scope"] as? String { oauthDict["scopes"] = scope.split(separator: " ").map(String.init) }
        let credDict: [String: Any] = [
            "email": email,
            "claudeAiOauth": oauthDict
        ]
        guard let credData = try? JSONSerialization.data(withJSONObject: credDict),
              let credStr = String(data: credData, encoding: .utf8) else {
            return replyErr("序列化 Claude 凭据失败")
        }
        return encodeOAuthReply(AntigravityOAuthLoginReply(ok: true, email: email, credentialsJSON: credStr, error: nil))
    }

    func importLocalProviderAccount(providerId: String) -> String {
        func replyErr(_ msg: String) -> String {
            encodeOAuthReply(AntigravityOAuthLoginReply(ok: false, email: nil, credentialsJSON: nil, error: msg))
        }

        switch providerId {
        case "codex":
            guard let raw = readCodexRawAuth(),
                  let parsed = extractCodexAuthFull(from: raw) else {
                return replyErr("未检测到本机 Codex 登录（~/.codex/auth.json）")
            }
            let email = parsed.email ?? parsed.accountId ?? "Codex 本机账号"
            return encodeOAuthReply(AntigravityOAuthLoginReply(ok: true, email: email, credentialsJSON: raw, error: nil))

        case "claude":
            guard let raw = readClaudeRawCredentials(),
                  let parsed = extractClaudeCredentials(from: raw) else {
                return replyErr("未检测到本机 Claude Code 登录凭据")
            }
            let label = parsed.email ?? "Claude 本机账号"
            return encodeOAuthReply(AntigravityOAuthLoginReply(ok: true, email: label, credentialsJSON: raw, error: nil))

        case "gemini":
            let credsPath = NSHomeDirectory() + "/.gemini/oauth_creds.json"
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: credsPath)),
                  var dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let access = dict["access_token"] as? String, !access.isEmpty else {
                return replyErr("未检测到本机 Gemini CLI 登录（~/.gemini/oauth_creds.json）")
            }
            var email = (dict["email"] as? String) ?? extractEmailFromJWT(dict["id_token"] as? String)
            if email == nil,
               let (st, udata) = httpRequest(url: "https://www.googleapis.com/oauth2/v2/userinfo", method: "GET", headers: ["Authorization": "Bearer \(access)"]),
               st == 200,
               let ujson = try? JSONSerialization.jsonObject(with: udata) as? [String: Any],
               let e = ujson["email"] as? String, !e.isEmpty {
                email = e
            }
            if let email { dict["email"] = email }
            let outJSON = (try? JSONSerialization.data(withJSONObject: dict)).flatMap { String(data: $0, encoding: .utf8) } ?? String(data: data, encoding: .utf8)
            return encodeOAuthReply(AntigravityOAuthLoginReply(ok: true, email: email ?? "Gemini CLI 账号", credentialsJSON: outJSON, error: nil))

        case "copilot":
            guard let tok = resolveCopilotToken(manualKey: nil) else {
                return replyErr("未检测到本机 GitHub Copilot / gh 登录令牌")
            }
            var login = "GitHub Copilot"
            if let (st, udata) = httpRequest(
                url: "https://api.github.com/user",
                method: "GET",
                headers: ["Authorization": "token \(tok)", "Accept": "application/json", "User-Agent": "LingYu-Quota/1.0"]
            ), st == 200,
               let ujson = try? JSONSerialization.jsonObject(with: udata) as? [String: Any],
               let l = ujson["login"] as? String, !l.isEmpty {
                login = l
            }
            let obj: [String: Any] = ["token": tok, "email": login]
            let jsonStr = (try? JSONSerialization.data(withJSONObject: obj)).flatMap { String(data: $0, encoding: .utf8) } ?? tok
            return encodeOAuthReply(AntigravityOAuthLoginReply(ok: true, email: login, credentialsJSON: jsonStr, error: nil))

        case "cursor":
            guard let resolved = resolveCursorCookie(manualCookie: nil) else {
                return replyErr("未检测到本机 Cursor 客户端登录状态")
            }
            let label = resolved.email ?? "Cursor 本机账号"
            let obj: [String: Any] = ["cookie": resolved.cookie, "email": label]
            let jsonStr = (try? JSONSerialization.data(withJSONObject: obj)).flatMap { String(data: $0, encoding: .utf8) } ?? resolved.cookie
            return encodeOAuthReply(AntigravityOAuthLoginReply(ok: true, email: label, credentialsJSON: jsonStr, error: nil))

        default:
            return replyErr("该平台不支持本机导入")
        }
    }

    func discoverAntigravityOAuthClient() -> (clientId: String, clientSecret: String)? {
        cacheLock.lock()
        if let cached = cachedAntigravityClient {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        // 1. Try installed Antigravity.app binaries (works completely independently of CodexBar)
        let appRoots = ["/Applications/Antigravity.app", NSHomeDirectory() + "/Applications/Antigravity.app"]
        let relPaths = [
            "Contents/Resources/bin/language_server",
            "Contents/Resources/bin/language_server_macos",
            "Contents/Resources/app/extensions/antigravity/bin/language_server_macos_arm",
            "Contents/Resources/app/extensions/antigravity/bin/language_server_macos_x64",
            "Contents/Resources/app/out/main.js"
        ]
        for root in appRoots {
            for rel in relPaths {
                let path = (root as NSString).appendingPathComponent(rel)
                guard FileManager.default.fileExists(atPath: path),
                      let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: [.mappedIfSafe]) else { continue }
                if let pair = extractConsumerOAuthClient(from: data) {
                    cacheLock.lock()
                    cachedAntigravityClient = pair
                    cacheLock.unlock()
                    return pair
                }
            }
        }

        // 2. Fallback: existing local Antigravity OAuth file if present
        let fallbackPath = NSHomeDirectory() + "/.codexbar/antigravity/oauth_creds.json"
        if let data = try? Data(contentsOf: URL(fileURLWithPath: fallbackPath)),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let cid = dict["client_id"] as? String, !cid.isEmpty,
           let csec = dict["client_secret"] as? String, !csec.isEmpty {
            let pair = (cid, csec)
            cacheLock.lock()
            cachedAntigravityClient = pair
            cacheLock.unlock()
            return pair
        }

        return nil
    }

    /// Reads the paired consumer ClientID/ClientSecret from the installed Antigravity Mach-O binary.
    func extractConsumerOAuthClient(from data: Data) -> (clientId: String, clientSecret: String)? {
        func word(_ offset: Int) -> UInt32 {
            data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self).littleEndian }
        }
        guard data.count >= 32, word(0) == 0xFEED_FACF,
              [0x0100_000C, 0x0100_0007].contains(word(4)),
              Int(word(20)) <= data.count - 32 else { return nil }

        let commandsEnd = 32 + Int(word(20))
        var command = 32
        var firstClient: (String, String)? = nil

        for _ in 0..<min(word(16), 4096) {
            guard command <= commandsEnd - 8 else { break }
            let size = Int(word(command + 4))
            guard size >= 8, size <= commandsEnd - command else { break }
            defer { command += size }

            guard word(command) == 0x19, size >= 72,
                  data[command + 8..<command + 24].starts(with: Data("__TEXT\0".utf8)),
                  word(command + 24) & 4095 == 0,
                  word(command + 40) == 0, word(command + 44) == 0, word(command + 52) == 0,
                  Int(word(command + 48)) <= data.count else { continue }

            let textEnd = Int(word(command + 48))
            let sections = Int(word(command + 64))
            guard sections <= (size - 72) / 80 else { continue }

            for sIdx in 0..<sections {
                let sec = command + 72 + sIdx * 80
                guard data[sec..<sec + 16].starts(with: Data("__text\0".utf8)),
                      word(sec + 44) == 0 else { continue }
                let start = Int(word(sec + 48))
                let length = Int(word(sec + 40))
                guard start >= commandsEnd, start <= textEnd, length <= textEnd - start else { continue }

                func checkPair(idAddr: Int, idLen: Int, secAddr: Int, secLen: Int) -> (String, String)? {
                    guard (30...256).contains(idLen), secLen == 35,
                          idAddr >= commandsEnd, idAddr <= textEnd - idLen,
                          secAddr >= commandsEnd, secAddr <= textEnd - secLen,
                          let cid = String(data: data[idAddr..<idAddr + idLen], encoding: .ascii),
                          let csec = String(data: data[secAddr..<secAddr + secLen], encoding: .ascii),
                          cid.hasSuffix(".apps.googleusercontent.com"),
                          csec.hasPrefix("GOCSPX-") else { return nil }
                    if cid == Self.antigravityConsumerClientID { return (cid, csec) }
                    if firstClient == nil { firstClient = (cid, csec) }
                    return nil
                }

                let isIntel = word(4) == 0x0100_0007
                if isIntel {
                    let marker = Data([0x48, 0xC7, 0x40, 0x08])
                    var search = start..<(start + length)
                    while let match = data.range(of: marker, in: search) {
                        search = match.upperBound..<search.upperBound
                        let rec = match.lowerBound
                        guard rec >= start, rec <= start + length - 37 else { continue }
                        func intelRef(_ off: Int) -> Int? {
                            guard word(off) & 0x00FF_FFFF == 0x000D_8D48 else { return nil }
                            return off + 7 + Int(Int32(bitPattern: word(off + 3)))
                        }
                        guard let idA = intelRef(rec + 8),
                              let secA = intelRef(rec + 26),
                              data[rec + 15..<rec + 22] == Data([0x48, 0x89, 0x08, 0x48, 0xC7, 0x40, 0x18]),
                              word(rec + 33) == 0x1048_8948 else { continue }
                        if let m = checkPair(idAddr: idA, idLen: Int(word(rec + 4)), secAddr: secA, secLen: Int(word(rec + 22))) {
                            return m
                        }
                    }
                } else {
                    func decodeARM64(_ off: Int) -> (addr: Int, len: Int, rn: UInt32, imm7: Int)? {
                        let page = word(off), add = word(off + 4), count = word(off + 8), store = word(off + 12)
                        guard (page & 0x9F00_0000) == 0x9000_0000 else { return nil }
                        let rt1 = page & 0x1F
                        guard (add & 0xFFC0_0000) == 0x9100_0000, (add & 0x1F) == rt1, ((add >> 5) & 0x1F) == rt1 else { return nil }
                        guard (count & 0xFFE0_0000) == 0xD280_0000 else { return nil }
                        let rt2 = count & 0x1F
                        guard (store & 0xFFC0_0000) == 0xA900_0000, (store & 0x1F) == rt1, ((store >> 10) & 0x1F) == rt2 else { return nil }
                        let rn = (store >> 5) & 0x1F
                        let rawImm7 = Int((store >> 15) & 0x7F)
                        let imm7 = (rawImm7 & 0x40) != 0 ? (rawImm7 - 0x80) : rawImm7
                        let immediate = ((page >> 5) & 0x7FFFF) << 2 | ((page >> 29) & 3)
                        let pages = Int(Int32(bitPattern: immediate << 11) >> 11)
                        let addr = (off & ~4095) + pages * 4096 + Int((add >> 10) & 4095)
                        let len = Int((count >> 5) & 0xFFFF)
                        return (addr, len, rn, imm7)
                    }
                    let aligned = (start + 3) & ~3
                    let scanEnd = start + length - 8
                    var off = aligned + 24
                    while off < scanEnd {
                        if (word(off) & 0xFFFF_FFE0) == 0xD280_0460 {
                            let rec = off - 24
                            if let idS = decodeARM64(rec), let secS = decodeARM64(rec + 16),
                               idS.rn == secS.rn, secS.imm7 == idS.imm7 + 2,
                               let m = checkPair(idAddr: idS.addr, idLen: idS.len, secAddr: secS.addr, secLen: secS.len) {
                                return m
                            }
                        }
                        off += 4
                    }
                }
            }
        }
        return firstClient
    }

}
