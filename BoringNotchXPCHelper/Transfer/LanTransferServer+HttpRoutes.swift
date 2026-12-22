import CryptoKit
import Darwin
import Foundation
import Network
import Security
import UniformTypeIdentifiers

extension LanTransferServer {
    // MARK: - Connection Handling

    func acceptConnection(_ connection: NWConnection) {
        let connKey = ObjectIdentifier(connection)
        stateLock.lock()
        guard isRunning, activeConnections.count < Self.maxConcurrentConnections else {
            stateLock.unlock()
            connection.cancel()
            return
        }
        activeConnections[connKey] = connection
        stateLock.unlock()

        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.unregisterConnection(connKey)
            default:
                break
            }
        }

        connection.start(queue: networkQueue)
        // Slowloris guard: close connection if full HTTP headers don't arrive within 15s
        var headerDone = false
        let deadlineItem = DispatchWorkItem { [weak self] in
            if !headerDone {
                self?.closeConnection(connection)
            }
        }
        networkQueue.asyncAfter(deadline: .now() + 15.0, execute: deadlineItem)
        readRequestHeaders(connection: connection, buffer: Data(), onHeaderComplete: {
            headerDone = true
            deadlineItem.cancel()
        })
    }

    func unregisterConnection(_ key: ObjectIdentifier) {
        stateLock.lock()
        activeConnections.removeValue(forKey: key)
        stateLock.unlock()
    }

    func closeConnection(_ connection: NWConnection) {
        unregisterConnection(ObjectIdentifier(connection))
        connection.cancel()
    }

    static let headerDelimiter = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n

    func readRequestHeaders(connection: NWConnection, buffer: Data, onHeaderComplete: @escaping () -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] content, _, isComplete, error in
            guard let self = self else { return }

            if error != nil {
                onHeaderComplete()
                self.closeConnection(connection)
                return
            }

            var accumulated = buffer
            if let data = content, !data.isEmpty {
                accumulated.append(data)
            }

            if let range = accumulated.range(of: Self.headerDelimiter) {
                onHeaderComplete()
                let headerData = accumulated[..<range.lowerBound]
                let bodyPrefix = Data(accumulated[range.upperBound...])
                self.handleParsedHeader(connection: connection, headerData: Data(headerData), bodyPrefix: bodyPrefix)
                return
            }

            if accumulated.count > Self.headerMaxBytes || isComplete {
                onHeaderComplete()
                self.sendSimpleResponse(connection: connection, status: "400 Bad Request", contentType: "text/plain; charset=utf-8", body: Data("Bad Request".utf8))
                return
            }

            self.readRequestHeaders(connection: connection, buffer: accumulated, onHeaderComplete: onHeaderComplete)
        }
    }

    func extractCookieToken(_ cookieHeader: String?) -> String? {
        guard let cookieHeader, !cookieHeader.isEmpty else { return nil }
        for part in cookieHeader.split(separator: ";") {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("ly_tok=") {
                return String(trimmed.dropFirst("ly_tok=".count))
            }
        }
        return nil
    }

    func isOriginAllowed(_ headers: [String: String]) -> Bool {
        guard let origin = headers["origin"], !origin.isEmpty else { return true }
        stateLock.lock()
        let ip = currentIP
        let port = currentPort
        stateLock.unlock()
        let allowed = [
            "http://\(ip):\(port)",
            "http://127.0.0.1:\(port)",
            "http://localhost:\(port)"
        ]
        return allowed.contains(where: { origin.caseInsensitiveCompare($0) == .orderedSame })
    }

    func verifyPairedPeerHMAC(_ headers: [String: String]) -> Bool {
        guard let peerId = headers["x-lingyu-peer-id"], !peerId.isEmpty,
              let tsStr = headers["x-lingyu-timestamp"], let ts = Int(tsStr),
              let auth = headers["x-lingyu-auth"], !auth.isEmpty else {
            return false
        }
        let now = Int(Date().timeIntervalSince1970)
        guard abs(now - ts) <= 180 else { return false }

        stateLock.lock()
        let secret = trustedPeerSecrets[peerId]
        stateLock.unlock()
        guard let secret, !secret.isEmpty else { return false }
        let expected = Self.hmacHex(secret: secret, message: "LINGYU_TRANSFER:\(peerId):\(tsStr)")
        return Self.constantTimeEquals(expected, auth)
    }

    func isAuthorized(headers: [String: String], queryItems: [URLQueryItem], allowUnpairedPush: Bool) -> Bool {
        stateLock.lock()
        let tok = sessionToken
        let onlyPaired = onlyPairedPeers
        stateLock.unlock()

        // 1. Valid QR session token (query / header / HttpOnly cookie)
        if !tok.isEmpty {
            let qTok = queryItems.first(where: { $0.name == "t" })?.value ?? ""
            let hTok = headers["x-lingyu-token"] ?? ""
            let cTok = extractCookieToken(headers["cookie"]) ?? ""
            if Self.constantTimeEquals(qTok, tok) || Self.constantTimeEquals(hTok, tok) || Self.constantTimeEquals(cTok, tok) {
                return true
            }
        }

        // 2. Paired KVM peer HMAC auth
        if verifyPairedPeerHMAC(headers) {
            return true
        }

        // 3. Unpaired direct push is only allowed when user has NOT enabled "onlyPairedPeers"
        if allowUnpairedPush && !onlyPaired {
            return true
        }
        return false
    }

    func handleParsedHeader(connection: NWConnection, headerData: Data, bodyPrefix: Data) {
        guard let headerString = String(data: headerData, encoding: .utf8) ?? String(data: headerData, encoding: .isoLatin1) else {
            sendSimpleResponse(connection: connection, status: "400 Bad Request", contentType: "text/plain; charset=utf-8", body: Data("Invalid header".utf8))
            return
        }

        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            sendSimpleResponse(connection: connection, status: "400 Bad Request", contentType: "text/plain; charset=utf-8", body: Data("Empty request".utf8))
            return
        }

        let parts = requestLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count >= 2 else {
            sendSimpleResponse(connection: connection, status: "400 Bad Request", contentType: "text/plain; charset=utf-8", body: Data("Malformed request line".utf8))
            return
        }

        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = val
        }

        // Block cross-site browser requests (no CORS: *)
        guard isOriginAllowed(headers) else {
            sendSimpleResponse(connection: connection, status: "403 Forbidden", contentType: "application/json; charset=utf-8", body: Data("{\"ok\":false,\"error\":\"Origin not allowed\"}".utf8))
            return
        }

        let components = URLComponents(string: "http://localhost" + rawTarget)
        let path = components?.path ?? rawTarget
        let queryItems = components?.queryItems ?? []

        if method == "OPTIONS" {
            let head = "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(head.utf8), completion: .contentProcessed { [weak self] _ in
                self?.closeConnection(connection)
            })
            return
        }

        // Route dispatch
        if method == "GET" && path == "/api/ping" {
            struct PingResp: Codable {
                let ok: Bool
                let deviceName: String
                let platform: String
                let peerId: String
            }
            let ping = PingResp(
                ok: true,
                deviceName: LanPeerDiscovery.shared.localDeviceName,
                platform: "macOS",
                peerId: LanPeerDiscovery.shared.localPeerId
            )
            let data = (try? JSONEncoder().encode(ping)) ?? Data("{\"ok\":true,\"platform\":\"macOS\"}".utf8)
            sendSimpleResponse(connection: connection, status: "200 OK", contentType: "application/json; charset=utf-8", body: data)
            return
        }

        if method == "GET" && (path == "/" || path == "/index.html") {
            stateLock.lock()
            let tok = sessionToken
            stateLock.unlock()
            let qTok = queryItems.first(where: { $0.name == "t" })?.value ?? ""
            let cTok = extractCookieToken(headers["cookie"]) ?? ""
            let validWeb = tok.isEmpty || Self.constantTimeEquals(qTok, tok) || Self.constantTimeEquals(cTok, tok)
            guard validWeb else {
                let deniedHtml = "<!doctype html><html lang='zh-CN'><meta charset='utf-8'><meta name='viewport' content='width=device-width,initial-scale=1'><body style='background:#0b0d12;color:#f3f5f8;font-family:-apple-system,sans-serif;display:flex;align-items:center;justify-content:center;min-height:100vh;padding:24px;text-align:center'><div><h2>🔒 访问受保护</h2><p style='color:#8b95a7'>请使用灵屿快传面板里的最新二维码扫码访问。</p></div></body></html>"
                sendSimpleResponse(connection: connection, status: "403 Forbidden", contentType: "text/html; charset=utf-8", body: Data(deniedHtml.utf8))
                return
            }
            let extra = tok.isEmpty ? [] : ["Set-Cookie: ly_tok=\(tok); HttpOnly; SameSite=Strict; Path=/"]
            sendSimpleResponse(
                connection: connection,
                status: "200 OK",
                contentType: "text/html; charset=utf-8",
                body: Data(Self.mobileWebHTML.utf8),
                extraHeaders: extra
            )
            return
        }

        if method == "GET" && path == "/favicon.ico" {
            let head = "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(head.utf8), completion: .contentProcessed { [weak self] _ in
                self?.closeConnection(connection)
            })
            return
        }

        if method == "GET" && path == "/api/state" {
            guard isAuthorized(headers: headers, queryItems: queryItems, allowUnpairedPush: false) else {
                sendSimpleResponse(connection: connection, status: "403 Forbidden", contentType: "application/json; charset=utf-8", body: Data("{\"ok\":false,\"error\":\"Unauthorized\"}".utf8))
                return
            }
            handleGetWebState(connection: connection, queryItems: queryItems)
            return
        }

        if method == "POST" && path == "/api/text" {
            guard isAuthorized(headers: headers, queryItems: queryItems, allowUnpairedPush: true) else {
                sendSimpleResponse(connection: connection, status: "403 Forbidden", contentType: "application/json; charset=utf-8", body: Data("{\"ok\":false,\"error\":\"对方已开启快传隐私保护，仅接收已配对设备\"}".utf8))
                return
            }
            handlePostText(connection: connection, headers: headers, bodyPrefix: bodyPrefix)
            return
        }

        if method == "POST" && path == "/api/upload" {
            guard isAuthorized(headers: headers, queryItems: queryItems, allowUnpairedPush: true) else {
                sendSimpleResponse(connection: connection, status: "403 Forbidden", contentType: "application/json; charset=utf-8", body: Data("{\"ok\":false,\"error\":\"对方已开启快传隐私保护，仅接收已配对设备\"}".utf8))
                return
            }
            handlePostUpload(connection: connection, headers: headers, queryItems: queryItems, bodyPrefix: bodyPrefix)
            return
        }

        if (method == "GET" || method == "HEAD") && (path.hasPrefix("/api/download/") || path.hasPrefix("/api/preview/")) {
            guard isAuthorized(headers: headers, queryItems: queryItems, allowUnpairedPush: false) else {
                sendSimpleResponse(connection: connection, status: "403 Forbidden", contentType: "text/plain; charset=utf-8", body: Data("Forbidden".utf8))
                return
            }
            let isPreview = path.hasPrefix("/api/preview/")
            let prefix = isPreview ? "/api/preview/" : "/api/download/"
            let itemId = String(path.dropFirst(prefix.count))
            handleFileDownload(connection: connection, itemId: itemId, headers: headers, isHead: method == "HEAD", isInlinePreview: isPreview)
            return
        }

        sendSimpleResponse(
            connection: connection,
            status: "404 Not Found",
            contentType: "application/json; charset=utf-8",
            body: Data("{\"ok\":false,\"error\":\"Not Found\"}".utf8)
        )
    }

    // MARK: - Route: GET /api/state

    func handleGetWebState(connection: NWConnection, queryItems: [URLQueryItem]) {
        let clientRev = queryItems.first(where: { $0.name == "rev" })?.value.flatMap { Int($0) }

        stateLock.lock()
        let rev = revision
        if let clientRev, clientRev == rev {
            stateLock.unlock()
            let json = "{\"unchanged\":true,\"revision\":\(rev)}"
            sendSimpleResponse(connection: connection, status: "200 OK", contentType: "application/json; charset=utf-8", body: Data(json.utf8))
            return
        }
        let currentItems = items
        stateLock.unlock()

        let webItems: [WebItem] = currentItems.map { item in
            let ext = URL(fileURLWithPath: item.title).pathExtension.lowercased()
            let isImage = (item.kind == "sharedFile" || item.kind == "receivedFile") && Self.imageExtensions.contains(ext)
            return WebItem(
                id: item.id,
                kind: item.kind,
                title: item.title,
                fileSize: item.fileSize,
                text: item.text,
                timestamp: item.timestamp,
                isImage: isImage
            )
        }

        let deviceName = cachedDeviceName
        let payload = WebStatePayload(unchanged: false, revision: rev, deviceName: deviceName, items: webItems)
        let data = (try? JSONEncoder().encode(payload)) ?? Data("{\"unchanged\":false,\"revision\":0,\"deviceName\":\"Mac\",\"items\":[]}".utf8)
        sendSimpleResponse(connection: connection, status: "200 OK", contentType: "application/json; charset=utf-8", body: data)
    }

    // MARK: - Route: POST /api/text

    func handlePostText(connection: NWConnection, headers: [String: String], bodyPrefix: Data) {
        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        if contentLength <= 0 || contentLength > Self.maxTextPayloadBytes {
            sendSimpleResponse(connection: connection, status: "400 Bad Request", contentType: "application/json; charset=utf-8", body: Data("{\"ok\":false,\"error\":\"Invalid text payload size\"}".utf8))
            return
        }

        if headers["expect"]?.lowercased().contains("100-continue") == true {
            connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .idempotent)
        }

        readFixedBody(connection: connection, accumulated: bodyPrefix, targetLength: contentLength) { [weak self] bodyData in
            guard let self = self else { return }
            guard let bodyData else {
                self.closeConnection(connection)
                return
            }

            struct TextReq: Decodable {
                let text: String
                let sender: String?
                let platform: String?
            }
            let rawText: String
            var senderName = headers["x-sender-name"]?.removingPercentEncoding
            var senderPlatform = headers["x-sender-platform"]
            if let decoded = try? JSONDecoder().decode(TextReq.self, from: bodyData) {
                rawText = decoded.text
                if senderName == nil || senderName?.isEmpty == true { senderName = decoded.sender }
                if senderPlatform == nil || senderPlatform?.isEmpty == true { senderPlatform = decoded.platform }
            } else if let plain = String(data: bodyData, encoding: .utf8) {
                rawText = plain
            } else {
                self.sendSimpleResponse(connection: connection, status: "400 Bad Request", contentType: "application/json; charset=utf-8", body: Data("{\"ok\":false,\"error\":\"Invalid UTF-8\"}".utf8))
                return
            }

            let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                self.sendSimpleResponse(connection: connection, status: "400 Bad Request", contentType: "application/json; charset=utf-8", body: Data("{\"ok\":false,\"error\":\"Empty text\"}".utf8))
                return
            }

            let titlePreview = String(trimmed.replacingOccurrences(of: "\n", with: " ").prefix(60))
            let newItem = TransferItem(
                id: UUID().uuidString,
                kind: "receivedText",
                title: titlePreview,
                filePath: nil,
                fileSize: Int64(trimmed.utf8.count),
                text: trimmed,
                senderName: senderName,
                senderPlatform: senderPlatform,
                timestamp: Date().timeIntervalSince1970
            )

            self.stateLock.lock()
            self.items.insert(newItem, at: 0)
            if self.items.count > Self.maxHistoryItems {
                self.items = Array(self.items.prefix(Self.maxHistoryItems))
            }
            self.revision += 1
            let snapshot = self.items
            self.stateLock.unlock()
            self.persistHistorySnapshot(snapshot)

            let resp = "{\"ok\":true,\"id\":\"\(newItem.id)\"}"
            self.sendSimpleResponse(connection: connection, status: "200 OK", contentType: "application/json; charset=utf-8", body: Data(resp.utf8))
        }
    }

    func readFixedBody(connection: NWConnection, accumulated: Data, targetLength: Int, completion: @escaping (Data?) -> Void) {
        if accumulated.count >= targetLength {
            completion(Data(accumulated.prefix(targetLength)))
            return
        }

        let remaining = min(65_536, targetLength - accumulated.count)
        connection.receive(minimumIncompleteLength: 1, maximumLength: remaining) { [weak self] content, _, isComplete, error in
            guard let self = self else { return }
            if error != nil {
                completion(nil)
                return
            }
            var next = accumulated
            if let data = content, !data.isEmpty {
                next.append(data)
            }
            if next.count >= targetLength {
                completion(Data(next.prefix(targetLength)))
                return
            }
            if isComplete {
                completion(next)
                return
            }
            self.readFixedBody(connection: connection, accumulated: next, targetLength: targetLength, completion: completion)
        }
    }

    // MARK: - Route: POST /api/upload (Streaming to Disk)

    func handlePostUpload(connection: NWConnection, headers: [String: String], queryItems: [URLQueryItem], bodyPrefix: Data) {
        let contentLength = Int64(headers["content-length"] ?? "-1") ?? -1
        guard contentLength >= 0 else {
            sendSimpleResponse(connection: connection, status: "411 Length Required", contentType: "application/json; charset=utf-8", body: Data("{\"ok\":false,\"error\":\"Missing Content-Length\"}".utf8))
            return
        }

        let queryName = queryItems.first(where: { $0.name == "name" })?.value
        let headerName = headers["x-file-name"]?.removingPercentEncoding
        let senderName = headers["x-sender-name"]?.removingPercentEncoding
        let senderPlatform = headers["x-sender-platform"]
        let rawName = queryName ?? headerName ?? "快传文件_\(Int(Date().timeIntervalSince1970))"
        let safeFileName = sanitizeFileName(rawName)

        let dirPath = ensureSaveDirectoryPath()
        let dirURL = URL(fileURLWithPath: dirPath, isDirectory: true)
        let transferId = UUID().uuidString
        let tempURL = dirURL.appendingPathComponent(".bn_upload_\(transferId).part")

        guard FileManager.default.createFile(atPath: tempURL.path, contents: nil),
              let fileHandle = try? FileHandle(forWritingTo: tempURL) else {
            sendSimpleResponse(connection: connection, status: "500 Internal Server Error", contentType: "application/json; charset=utf-8", body: Data("{\"ok\":false,\"error\":\"Cannot create file on Mac\"}".utf8))
            return
        }

        if headers["expect"]?.lowercased().contains("100-continue") == true {
            connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .idempotent)
        }

        updateActiveTransfer(id: transferId, direction: "upload", fileName: safeFileName, transferred: 0, total: contentLength)

        ioQueue.async { [weak self] in
            guard let self = self else { return }
            var received: Int64 = 0

            if !bodyPrefix.isEmpty {
                let toWriteCount = Int(min(Int64(bodyPrefix.count), contentLength))
                if toWriteCount > 0 {
                    do {
                        try fileHandle.write(contentsOf: bodyPrefix.prefix(toWriteCount))
                        received += Int64(toWriteCount)
                    } catch {
                        self.abortUpload(connection: connection, fileHandle: fileHandle, tempURL: tempURL, transferId: transferId)
                        return
                    }
                }
            }

            self.updateActiveTransfer(id: transferId, direction: "upload", fileName: safeFileName, transferred: received, total: contentLength)

            if received >= contentLength {
                self.finishUpload(connection: connection, fileHandle: fileHandle, tempURL: tempURL, dirURL: dirURL, preferredName: safeFileName, fileSize: received, transferId: transferId, senderName: senderName, senderPlatform: senderPlatform)
            } else {
                self.streamNextUploadChunk(connection: connection, fileHandle: fileHandle, tempURL: tempURL, dirURL: dirURL, preferredName: safeFileName, transferId: transferId, receivedSoFar: received, totalLength: contentLength, senderName: senderName, senderPlatform: senderPlatform)
            }
        }
    }

    func streamNextUploadChunk(
        connection: NWConnection,
        fileHandle: FileHandle,
        tempURL: URL,
        dirURL: URL,
        preferredName: String,
        transferId: String,
        receivedSoFar: Int64,
        totalLength: Int64,
        senderName: String?,
        senderPlatform: String?
    ) {
        let remaining = totalLength - receivedSoFar
        let maxRead = Int(min(Int64(Self.chunkSize), remaining))

        connection.receive(minimumIncompleteLength: 1, maximumLength: max(1, maxRead)) { [weak self] content, _, isComplete, error in
            guard let self = self else { return }

            if error != nil {
                self.abortUpload(connection: connection, fileHandle: fileHandle, tempURL: tempURL, transferId: transferId)
                return
            }

            self.ioQueue.async {
                var received = receivedSoFar
                if let data = content, !data.isEmpty {
                    let allowed = Int(min(Int64(data.count), totalLength - received))
                    if allowed > 0 {
                        do {
                            try fileHandle.write(contentsOf: data.prefix(allowed))
                            received += Int64(allowed)
                        } catch {
                            self.abortUpload(connection: connection, fileHandle: fileHandle, tempURL: tempURL, transferId: transferId)
                            return
                        }
                    }
                }

                self.updateActiveTransfer(id: transferId, direction: "upload", fileName: preferredName, transferred: received, total: totalLength)

                if received >= totalLength {
                    self.finishUpload(connection: connection, fileHandle: fileHandle, tempURL: tempURL, dirURL: dirURL, preferredName: preferredName, fileSize: received, transferId: transferId, senderName: senderName, senderPlatform: senderPlatform)
                } else if isComplete {
                    // Client disconnected prematurely before full Content-Length arrived
                    self.abortUpload(connection: connection, fileHandle: fileHandle, tempURL: tempURL, transferId: transferId)
                } else {
                    self.streamNextUploadChunk(connection: connection, fileHandle: fileHandle, tempURL: tempURL, dirURL: dirURL, preferredName: preferredName, transferId: transferId, receivedSoFar: received, totalLength: totalLength, senderName: senderName, senderPlatform: senderPlatform)
                }
            }
        }
    }

    func finishUpload(
        connection: NWConnection,
        fileHandle: FileHandle,
        tempURL: URL,
        dirURL: URL,
        preferredName: String,
        fileSize: Int64,
        transferId: String,
        senderName: String?,
        senderPlatform: String?
    ) {
        try? fileHandle.close()
        removeActiveTransfer(id: transferId)

        let finalURL = uniqueFileURL(in: dirURL, preferredName: preferredName)
        do {
            try FileManager.default.moveItem(at: tempURL, to: finalURL)
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            sendSimpleResponse(connection: connection, status: "500 Internal Server Error", contentType: "application/json; charset=utf-8", body: Data("{\"ok\":false,\"error\":\"Failed to finalize file\"}".utf8))
            return
        }

        let newItem = TransferItem(
            id: UUID().uuidString,
            kind: "receivedFile",
            title: finalURL.lastPathComponent,
            filePath: finalURL.path,
            fileSize: fileSize,
            text: nil,
            senderName: senderName,
            senderPlatform: senderPlatform,
            timestamp: Date().timeIntervalSince1970
        )

        stateLock.lock()
        items.insert(newItem, at: 0)
        if items.count > Self.maxHistoryItems {
            items = Array(items.prefix(Self.maxHistoryItems))
        }
        revision += 1
        let snapshot = items
        stateLock.unlock()
        persistHistorySnapshot(snapshot)

        struct UploadResp: Codable {
            let ok: Bool
            let id: String
            let name: String
        }
        let body = (try? JSONEncoder().encode(UploadResp(ok: true, id: newItem.id, name: newItem.title))) ?? Data("{\"ok\":true}".utf8)
        sendSimpleResponse(connection: connection, status: "200 OK", contentType: "application/json; charset=utf-8", body: body)
    }

    func abortUpload(connection: NWConnection, fileHandle: FileHandle, tempURL: URL, transferId: String) {
        try? fileHandle.close()
        try? FileManager.default.removeItem(at: tempURL)
        removeActiveTransfer(id: transferId)
        closeConnection(connection)
    }

    // MARK: - Route: GET/HEAD /api/download/<id> & /api/preview/<id> (Streaming Backpressure)

    func handleFileDownload(
        connection: NWConnection,
        itemId: String,
        headers: [String: String],
        isHead: Bool,
        isInlinePreview: Bool
    ) {
        stateLock.lock()
        // Only explicitly shared files may be downloaded or previewed (never expose receivedFile items!)
        let found = items.first(where: { $0.id == itemId && $0.kind == "sharedFile" })
        stateLock.unlock()

        guard let item = found, let filePath = item.filePath, FileManager.default.fileExists(atPath: filePath) else {
            sendSimpleResponse(connection: connection, status: "404 Not Found", contentType: "text/plain; charset=utf-8", body: Data("File not found".utf8))
            return
        }

        let fileURL = URL(fileURLWithPath: filePath)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: filePath),
              let totalSize = (attrs[.size] as? NSNumber)?.int64Value else {
            sendSimpleResponse(connection: connection, status: "500 Internal Server Error", contentType: "text/plain; charset=utf-8", body: Data("Cannot read file size".utf8))
            return
        }

        // Parse optional Range header: bytes=start-end
        var startByte: Int64 = 0
        var endByte: Int64 = max(0, totalSize - 1)
        var isPartial = false

        if let rangeHeader = headers["range"]?.lowercased(), rangeHeader.hasPrefix("bytes="), totalSize > 0 {
            let spec = rangeHeader.dropFirst("bytes=".count).split(separator: ",").first ?? ""
            let bounds = spec.split(separator: "-", omittingEmptySubsequences: false)
            if bounds.count == 2 {
                let sStr = String(bounds[0]).trimmingCharacters(in: .whitespaces)
                let eStr = String(bounds[1]).trimmingCharacters(in: .whitespaces)
                if let s = Int64(sStr) {
                    startByte = min(max(0, s), totalSize - 1)
                    if let e = Int64(eStr) {
                        endByte = min(max(startByte, e), totalSize - 1)
                    } else {
                        endByte = totalSize - 1
                    }
                    isPartial = true
                } else if let suffix = Int64(eStr), suffix > 0 {
                    startByte = max(0, totalSize - suffix)
                    endByte = totalSize - 1
                    isPartial = true
                }
            }
        }

        let contentLength: Int64 = (totalSize == 0) ? 0 : (endByte - startByte + 1)
        let ext = fileURL.pathExtension.lowercased()
        let allowInline = isInlinePreview && Self.safePreviewExtensions.contains(ext)
        let mimeType = allowInline ? mimeTypeForURL(fileURL) : "application/octet-stream"
        let statusLine = isPartial ? "HTTP/1.1 206 Partial Content" : "HTTP/1.1 200 OK"

        var headerLines = [
            statusLine,
            "Content-Type: \(mimeType)",
            "Content-Length: \(contentLength)",
            "Accept-Ranges: bytes",
            "X-Content-Type-Options: nosniff",
            "Content-Security-Policy: default-src 'none'; sandbox",
            "Cache-Control: no-store",
            "Connection: close"
        ]
        if isPartial {
            headerLines.append("Content-Range: bytes \(startByte)-\(endByte)/\(totalSize)")
        }
        if allowInline {
            headerLines.append("Content-Disposition: inline; filename*=UTF-8''\(encodeRFC5987(item.title))")
        } else {
            let asciiFallback = asciiFilenameFallback(item.title)
            headerLines.append("Content-Disposition: attachment; filename=\"\(asciiFallback)\"; filename*=UTF-8''\(encodeRFC5987(item.title))")
        }

        let headerBytes = Data((headerLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)

        if isHead || contentLength == 0 {
            connection.send(content: headerBytes, completion: .contentProcessed { [weak self] _ in
                self?.closeConnection(connection)
            })
            return
        }

        guard let fileHandle = try? FileHandle(forReadingFrom: fileURL) else {
            sendSimpleResponse(connection: connection, status: "500 Internal Server Error", contentType: "text/plain; charset=utf-8", body: Data("Cannot open file".utf8))
            return
        }

        do {
            if startByte > 0 {
                try fileHandle.seek(toOffset: UInt64(startByte))
            }
        } catch {
            try? fileHandle.close()
            sendSimpleResponse(connection: connection, status: "500 Internal Server Error", contentType: "text/plain; charset=utf-8", body: Data("Seek error".utf8))
            return
        }

        let trackProgress = !isInlinePreview || contentLength >= 2 * 1024 * 1024
        let transferId = trackProgress ? UUID().uuidString : nil
        if let transferId {
            updateActiveTransfer(id: transferId, direction: "download", fileName: item.title, transferred: 0, total: contentLength)
        }

        connection.send(content: headerBytes, completion: .contentProcessed { [weak self] error in
            guard let self = self else {
                try? fileHandle.close()
                return
            }
            if error != nil {
                try? fileHandle.close()
                if let transferId { self.removeActiveTransfer(id: transferId) }
                self.closeConnection(connection)
                return
            }
            self.streamNextDownloadChunk(
                connection: connection,
                fileHandle: fileHandle,
                fileName: item.title,
                transferId: transferId,
                sentSoFar: 0,
                totalToSend: contentLength
            )
        })
    }

    func streamNextDownloadChunk(
        connection: NWConnection,
        fileHandle: FileHandle,
        fileName: String,
        transferId: String?,
        sentSoFar: Int64,
        totalToSend: Int64
    ) {
        ioQueue.async { [weak self] in
            guard let self = self else {
                try? fileHandle.close()
                return
            }

            let remaining = totalToSend - sentSoFar
            if remaining <= 0 {
                try? fileHandle.close()
                if let transferId { self.removeActiveTransfer(id: transferId) }
                self.closeConnection(connection)
                return
            }

            let readCount = Int(min(Int64(Self.chunkSize), remaining))
            let chunk: Data
            do {
                chunk = try fileHandle.read(upToCount: readCount) ?? Data()
            } catch {
                try? fileHandle.close()
                if let transferId { self.removeActiveTransfer(id: transferId) }
                self.closeConnection(connection)
                return
            }

            if chunk.isEmpty {
                try? fileHandle.close()
                if let transferId { self.removeActiveTransfer(id: transferId) }
                self.closeConnection(connection)
                return
            }

            let newSent = sentSoFar + Int64(chunk.count)
            connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
                guard let self = self else {
                    try? fileHandle.close()
                    return
                }
                if error != nil {
                    try? fileHandle.close()
                    if let transferId { self.removeActiveTransfer(id: transferId) }
                    self.closeConnection(connection)
                    return
                }
                if let transferId {
                    self.updateActiveTransfer(id: transferId, direction: "download", fileName: fileName, transferred: newSent, total: totalToSend)
                }
                if newSent >= totalToSend {
                    try? fileHandle.close()
                    if let transferId { self.removeActiveTransfer(id: transferId) }
                    self.closeConnection(connection)
                } else {
                    self.streamNextDownloadChunk(
                        connection: connection,
                        fileHandle: fileHandle,
                        fileName: fileName,
                        transferId: transferId,
                        sentSoFar: newSent,
                        totalToSend: totalToSend
                    )
                }
            })
        }
    }

    // MARK: - HTTP Response & Progress Helpers

    func sendSimpleResponse(connection: NWConnection, status: String, contentType: String, body: Data, extraHeaders: [String] = []) {
        var lines = [
            "HTTP/1.1 \(status)",
            "Content-Type: \(contentType)",
            "Content-Length: \(body.count)",
            "X-Content-Type-Options: nosniff",
            "Cache-Control: no-store"
        ]
        lines.append(contentsOf: extraHeaders)
        lines.append("Connection: close")
        lines.append("")
        lines.append("")
        let header = lines.joined(separator: "\r\n")

        var packet = Data(header.utf8)
        packet.append(body)
        connection.send(content: packet, completion: .contentProcessed { [weak self] _ in
            self?.closeConnection(connection)
        })
    }

    func updateActiveTransfer(id: String, direction: String, fileName: String, transferred: Int64, total: Int64) {
        let now = Date().timeIntervalSince1970
        stateLock.lock()
        if let prev = activeTransfers[id], transferred < total, (now - prev.updatedAt) < 0.12 {
            stateLock.unlock()
            return
        }
        let ratio = total > 0 ? min(1.0, max(0.0, Double(transferred) / Double(total))) : 1.0
        let info = ActiveTransfer(
            id: id,
            direction: direction,
            fileName: fileName,
            transferredBytes: transferred,
            totalBytes: total,
            progress: ratio,
            updatedAt: now
        )
        activeTransfers[id] = info
        stateLock.unlock()
    }

    func removeActiveTransfer(id: String) {
        stateLock.lock()
        activeTransfers.removeValue(forKey: id)
        stateLock.unlock()
    }

    // MARK: - Filename, MIME, and LAN IP Utilities

    func sanitizeFileName(_ raw: String) -> String {
        let base = URL(fileURLWithPath: raw).lastPathComponent
        // Strip ASCII control chars, NUL, and Unicode BiDi override spoofing chars
        let filteredScalars = base.unicodeScalars.filter { scalar in
            let v = scalar.value
            if v < 0x20 || v == 0x7F { return false }
            if (0x202A...0x202E).contains(v) || (0x2066...0x2069).contains(v) { return false }
            return true
        }
        var cleaned = String(String.UnicodeScalarView(filteredScalars))
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix(".") {
            cleaned.removeFirst()
        }
        // Clamp to 200 UTF-8 bytes while preserving extension
        if cleaned.utf8.count > 200 {
            let ext = URL(fileURLWithPath: cleaned).pathExtension
            let stem = URL(fileURLWithPath: cleaned).deletingPathExtension().lastPathComponent
            let suffix = ext.isEmpty ? "" : ".\(ext)"
            let budget = max(16, 200 - suffix.utf8.count)
            var clipped = ""
            for ch in stem {
                let next = clipped + String(ch)
                if next.utf8.count > budget { break }
                clipped = next
            }
            cleaned = clipped + suffix
        }
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            return "快传文件_\(Int(Date().timeIntervalSince1970))"
        }
        return cleaned
    }

    func uniqueFileURL(in directory: URL, preferredName: String) -> URL {
        let fm = FileManager.default
        let candidate = directory.appendingPathComponent(preferredName)
        if !fm.fileExists(atPath: candidate.path) {
            return candidate
        }
        let ext = candidate.pathExtension
        let stem = candidate.deletingPathExtension().lastPathComponent
        var idx = 1
        while idx < 10_000 {
            let name = ext.isEmpty ? "\(stem) (\(idx))" : "\(stem) (\(idx)).\(ext)"
            let next = directory.appendingPathComponent(name)
            if !fm.fileExists(atPath: next.path) {
                return next
            }
            idx += 1
        }
        return directory.appendingPathComponent("\(UUID().uuidString)_\(preferredName)")
    }

    func mimeTypeForURL(_ url: URL) -> String {
        let ext = url.pathExtension
        if !ext.isEmpty, let ut = UTType(filenameExtension: ext), let mime = ut.preferredMIMEType {
            return mime
        }
        return "application/octet-stream"
    }

    func asciiFilenameFallback(_ name: String) -> String {
        let allowed = name.unicodeScalars.filter { $0.isASCII && $0.value >= 32 && $0.value < 127 && $0 != "\"" && $0 != "\\" }
        let str = String(String.UnicodeScalarView(allowed)).trimmingCharacters(in: .whitespacesAndNewlines)
        if !str.isEmpty && !str.hasPrefix(".") {
            return str
        }
        let ext = URL(fileURLWithPath: name).pathExtension
        let asciiExt = String(ext.unicodeScalars.filter { $0.isASCII && CharacterSet.alphanumerics.contains($0) })
        return asciiExt.isEmpty ? "download" : "download.\(asciiExt)"
    }

    func encodeRFC5987(_ string: String) -> String {
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789!#$&+-.^_`|~")
        var result = ""
        for byte in string.utf8 {
            let scalar = UnicodeScalar(byte)
            if unreserved.contains(scalar) {
                result.append(Character(scalar))
            } else {
                result.append(String(format: "%%%02X", byte))
            }
        }
        return result
    }

    /// Detects the active LAN IPv4 address (e.g. 192.168.x.x on en0/en1),
    /// ignoring loopback, link-local, proxy TUN interfaces (utun / 198.18.x.x), AWDL, and bridges.
    func detectBestLANIPv4() -> String? {
        detectBestLANInterface()?.ip
    }

    func detectBestLANInterface() -> (ip: String, ifName: String)? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var candidates: [(ip: String, ifName: String, score: Int)] = []
        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr

        while let current = ptr {
            defer { ptr = current.pointee.ifa_next }

            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isRunning = (flags & IFF_RUNNING) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            guard isUp && isRunning && !isLoopback else { continue }

            guard let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let ifName = String(cString: current.pointee.ifa_name)

            // Exclude virtual, tunnel, peer-to-peer, and bridge interfaces
            let excludedPrefixes = ["lo", "utun", "awdl", "llw", "bridge", "ap", "gif", "stf", "anpi", "ipsec", "ppp", "vmnet", "vmenet"]
            if excludedPrefixes.contains(where: { ifName.hasPrefix($0) }) {
                continue
            }

            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let res = getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST)
            guard res == 0 else { continue }
            let ip = String(cString: hostname)

            // Skip loopback, link-local, and fake-IP / proxy benchmark ranges (198.18.0.0/15)
            if ip.hasPrefix("127.") || ip.hasPrefix("169.254.") || ip.hasPrefix("198.18.") || ip.hasPrefix("198.19.") {
                continue
            }

            let isPrivate = isRFC1918(ip)
            var score = 0
            if ifName == "en0" || ifName == "en1" {
                score += isPrivate ? 100 : 60
            } else if ifName.hasPrefix("en") {
                score += isPrivate ? 80 : 40
            } else {
                score += isPrivate ? 30 : 10
            }
            // Slightly prefer 192.168.x.x / 10.x.x.x common home LAN subnets
            if ip.hasPrefix("192.168.") || ip.hasPrefix("10.") {
                score += 10
            }

            candidates.append((ip: ip, ifName: ifName, score: score))
        }

        guard let best = candidates.sorted(by: { $0.score > $1.score }).first else { return nil }
        return (best.ip, best.ifName)
    }

    func isRFC1918(_ ip: String) -> Bool {
        if ip.hasPrefix("192.168.") || ip.hasPrefix("10.") { return true }
        if ip.hasPrefix("172.") {
            let parts = ip.split(separator: ".")
            if parts.count == 4, let second = Int(parts[1]), second >= 16 && second <= 31 {
                return true
            }
        }
        return false
    }

}
