import CryptoKit
import Darwin
import Foundation
import Network
import Security
import UniformTypeIdentifiers

extension LanTransferServer {
    // MARK: - Direct Peer Push (Mac -> Windows / Mac, zero QR needed)

    func probePeersNow() -> Bool {
        stateLock.lock()
        let running = isRunning
        stateLock.unlock()
        if running {
            LanPeerDiscovery.shared.probeNow()
        }
        return running
    }

    func sendFilesToPeer(baseURL: String, peerName: String, filePaths: [String]) -> Bool {
        let fm = FileManager.default
        let resolvedInputs = filePaths.compactMap { zipDirectoryIfNeeded($0) }
        guard !resolvedInputs.isEmpty else { return false }

        stateLock.lock()
        outgoingCancelled = false
        stateLock.unlock()

        let senderEncoded = encodeRFC5987(LanPeerDiscovery.shared.localDeviceName)
        let authHeaders = buildPeerAuthHeaders(targetBaseURL: baseURL)
        var sentAny = false

        for entry in resolvedInputs {
            stateLock.lock()
            let cancelled = outgoingCancelled
            stateLock.unlock()
            if cancelled {
                if entry.isTempZip { try? fm.removeItem(atPath: entry.filePath) }
                break
            }

            let path = entry.filePath
            let fileURL = URL(fileURLWithPath: path)
            let fileName = entry.displayName
            let attrs = try? fm.attributesOfItem(atPath: path)
            let totalSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            let encodedName = encodeRFC5987(fileName)

            guard let targetURL = URL(string: "\(baseURL)/api/upload?name=\(encodedName)") else {
                if entry.isTempZip { try? fm.removeItem(atPath: path) }
                continue
            }

            let transferId = UUID().uuidString
            updateActiveTransfer(id: transferId, direction: "download", fileName: fileName, transferred: 0, total: totalSize)

            var request = URLRequest(url: targetURL)
            request.httpMethod = "POST"
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            request.setValue("\(totalSize)", forHTTPHeaderField: "Content-Length")
            request.setValue(encodedName, forHTTPHeaderField: "X-File-Name")
            request.setValue(senderEncoded, forHTTPHeaderField: "X-Sender-Name")
            request.setValue("macOS", forHTTPHeaderField: "X-Sender-Platform")
            for (k, v) in authHeaders {
                request.setValue(v, forHTTPHeaderField: k)
            }

            let sem = DispatchSemaphore(value: 0)
            var uploadOk = false

            // Fast-path: raw POSIX TCP streaming bound directly to physical LAN interface (en0/en1),
            // bypassing VPN/TUN (Shadowrocket utun) & system HTTP proxies with a 2 MB socket buffer.
            if let host = targetURL.host,
               let portVal = targetURL.port ?? (targetURL.scheme == "http" ? 80 : nil),
               let directOk = uploadFileDirectLAN(
                    host: host,
                    port: UInt16(portVal),
                    requestPath: "/api/upload?name=\(encodedName)",
                    fileURL: fileURL,
                    totalSize: totalSize,
                    encodedName: encodedName,
                    senderEncoded: senderEncoded,
                    extraHeaders: authHeaders,
                    onProgress: { [weak self] sent in
                        self?.updateActiveTransfer(id: transferId, direction: "download", fileName: fileName, transferred: sent, total: totalSize)
                    }
               ) {
                uploadOk = directOk
            } else {
                let delegate = PeerUploadProgressDelegate(onProgress: { [weak self] sent, expected in
                    let total = expected > 0 ? expected : totalSize
                    self?.updateActiveTransfer(id: transferId, direction: "download", fileName: fileName, transferred: sent, total: total)
                })
                let config = URLSessionConfiguration.ephemeral
                config.connectionProxyDictionary = Self.disabledProxyDictionary
                config.timeoutIntervalForRequest = 30
                config.timeoutIntervalForResource = 3600
                let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)

                let task = session.uploadTask(with: request, fromFile: fileURL) { _, response, error in
                    if error == nil, let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                        uploadOk = true
                    }
                    sem.signal()
                }
                task.resume()
                _ = sem.wait(timeout: .now() + 3600)
                session.finishTasksAndInvalidate()
            }
            removeActiveTransfer(id: transferId)

            if entry.isTempZip {
                try? fm.removeItem(atPath: path)
            }

            if uploadOk {
                sentAny = true
                let item = TransferItem(
                    id: UUID().uuidString,
                    kind: "sharedFile",
                    title: "\(fileName) → \(peerName)",
                    filePath: entry.isTempZip ? nil : path,
                    fileSize: totalSize,
                    text: nil,
                    senderName: nil,
                    senderPlatform: nil,
                    timestamp: Date().timeIntervalSince1970
                )
                stateLock.lock()
                items.insert(item, at: 0)
                if items.count > Self.maxHistoryItems {
                    items = Array(items.prefix(Self.maxHistoryItems))
                }
                revision += 1
                let snapshot = items
                stateLock.unlock()
                persistHistorySnapshot(snapshot)
            }
        }

        return sentAny
    }

    func sendTextToPeer(baseURL: String, peerName: String, text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let targetURL = URL(string: "\(baseURL)/api/text") else { return false }

        struct OutgoingText: Codable {
            let text: String
            let sender: String
            let platform: String
        }
        let sender = LanPeerDiscovery.shared.localDeviceName
        guard let body = try? JSONEncoder().encode(OutgoingText(text: trimmed, sender: sender, platform: "macOS")) else {
            return false
        }
        let authHeaders = buildPeerAuthHeaders(targetBaseURL: baseURL)

        var ok = false
        if let host = targetURL.host,
           let portVal = targetURL.port ?? (targetURL.scheme == "http" ? 80 : nil),
           let directOk = postTextDirectLAN(
                host: host,
                port: UInt16(portVal),
                body: body,
                senderEncoded: encodeRFC5987(sender),
                extraHeaders: authHeaders
           ) {
            ok = directOk
        } else {
            var request = URLRequest(url: targetURL)
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            request.setValue(encodeRFC5987(sender), forHTTPHeaderField: "X-Sender-Name")
            request.setValue("macOS", forHTTPHeaderField: "X-Sender-Platform")
            for (k, v) in authHeaders {
                request.setValue(v, forHTTPHeaderField: k)
            }

            let sem = DispatchSemaphore(value: 0)
            let config = URLSessionConfiguration.ephemeral
            config.connectionProxyDictionary = Self.disabledProxyDictionary
            config.timeoutIntervalForRequest = 10
            let session = URLSession(configuration: config)
            let task = session.dataTask(with: request) { _, response, error in
                if error == nil, let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                    ok = true
                }
                sem.signal()
            }
            task.resume()
            _ = sem.wait(timeout: .now() + 10)
            session.finishTasksAndInvalidate()
        }

        if ok {
            let titlePreview = String(trimmed.replacingOccurrences(of: "\n", with: " ").prefix(52))
            let item = TransferItem(
                id: UUID().uuidString,
                kind: "sentText",
                title: "\(titlePreview) → \(peerName)",
                filePath: nil,
                fileSize: Int64(trimmed.utf8.count),
                text: trimmed,
                senderName: nil,
                senderPlatform: nil,
                timestamp: Date().timeIntervalSince1970
            )
            stateLock.lock()
            items.insert(item, at: 0)
            if items.count > Self.maxHistoryItems {
                items = Array(items.prefix(Self.maxHistoryItems))
            }
            revision += 1
            let snapshot = items
            stateLock.unlock()
            persistHistorySnapshot(snapshot)
        }
        return ok
    }

    static var disabledProxyDictionary: [AnyHashable: Any] {
        [
            "HTTPEnable": 0,
            "HTTPSEnable": 0,
            "SOCKSEnable": 0,
            "ProxyAutoConfigEnable": 0,
            "ProxyAutoDiscoveryEnable": 0
        ]
    }

    func connectDirectLAN(host: String, port: UInt16, timeoutMs: Int32 = 5000) -> Int32? {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard host.withCString({ inet_pton(AF_INET, $0, &addr.sin_addr) }) == 1 else {
            return nil
        }

        let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return -1 }

        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))

        if isRFC1918(host), let bestIf = detectBestLANInterface() {
            var ifIdx = if_nametoindex(bestIf.ifName)
            if ifIdx > 0 {
                setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &ifIdx, socklen_t(MemoryLayout<UInt32>.size))
            }
        }

        // Non-blocking connect with poll() so dead peers fail in 5s instead of 75s
        let origFlags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, origFlags | O_NONBLOCK)
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.connect(fd, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc != 0 && errno != EINPROGRESS {
            Darwin.close(fd)
            return -1
        }
        if rc != 0 {
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let pr = Darwin.poll(&pfd, 1, timeoutMs)
            if pr <= 0 {
                Darwin.close(fd)
                return -1
            }
            var soErr: Int32 = 0
            var errLen = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &errLen)
            if soErr != 0 {
                Darwin.close(fd)
                return -1
            }
        }
        _ = fcntl(fd, F_SETFL, origFlags)
        return fd
    }

    func postTextDirectLAN(
        host: String,
        port: UInt16,
        body: Data,
        senderEncoded: String,
        extraHeaders: [(String, String)]
    ) -> Bool? {
        guard let fd = connectDirectLAN(host: host, port: port, timeoutMs: 5000) else { return nil }
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }

        var tv = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var header =
            "POST /api/text HTTP/1.1\r\n" +
            "Host: \(host):\(port)\r\n" +
            "Content-Type: application/json; charset=utf-8\r\n" +
            "Content-Length: \(body.count)\r\n" +
            "X-Sender-Name: \(senderEncoded)\r\n" +
            "X-Sender-Platform: macOS\r\n"
        for (k, v) in extraHeaders {
            header += "\(k): \(v)\r\n"
        }
        header += "Connection: close\r\n\r\n"

        guard sendAll(fd: fd, data: Data(header.utf8)), sendAll(fd: fd, data: body) else { return false }
        var respBuf = [UInt8](repeating: 0, count: 1024)
        let n = Darwin.recv(fd, &respBuf, respBuf.count, 0)
        guard n > 0 else { return false }
        let respText = String(decoding: respBuf[0..<n], as: UTF8.self)
        return respText.hasPrefix("HTTP/1.1 200") || respText.hasPrefix("HTTP/1.0 200") || respText.contains(" 200 ")
    }

    /// Direct kernel-bound TCP upload streaming over physical LAN (en0/en1) with 2 MB socket buffer & TCP_NODELAY.
    /// Returns nil only if `host` is not a direct IPv4 literal (caller falls back to URLSession).
    func uploadFileDirectLAN(
        host: String,
        port: UInt16,
        requestPath: String,
        fileURL: URL,
        totalSize: Int64,
        encodedName: String,
        senderEncoded: String,
        extraHeaders: [(String, String)],
        onProgress: (Int64) -> Void
    ) -> Bool? {
        guard let fd = connectDirectLAN(host: host, port: port, timeoutMs: 5000) else {
            return nil
        }
        guard fd >= 0 else { return false }

        guard let fh = try? FileHandle(forReadingFrom: fileURL) else {
            Darwin.close(fd)
            return false
        }
        stateLock.lock()
        activeOutgoingFDs.insert(fd)
        stateLock.unlock()
        defer {
            stateLock.lock()
            activeOutgoingFDs.remove(fd)
            stateLock.unlock()
            try? fh.close()
            Darwin.close(fd)
        }

        var sndBuf: Int32 = 2 * 1024 * 1024
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sndBuf, socklen_t(MemoryLayout<Int32>.size))

        var sndTimeout = timeval(tv_sec: 30, tv_usec: 0)
        var rcvTimeout = timeval(tv_sec: 60, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &sndTimeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &rcvTimeout, socklen_t(MemoryLayout<timeval>.size))

        var header =
            "POST \(requestPath) HTTP/1.1\r\n" +
            "Host: \(host):\(port)\r\n" +
            "Content-Type: application/octet-stream\r\n" +
            "Content-Length: \(totalSize)\r\n" +
            "X-File-Name: \(encodedName)\r\n" +
            "X-Sender-Name: \(senderEncoded)\r\n" +
            "X-Sender-Platform: macOS\r\n"
        for (k, v) in extraHeaders {
            header += "\(k): \(v)\r\n"
        }
        header += "Connection: close\r\n\r\n"

        guard sendAll(fd: fd, data: Data(header.utf8)) else { return false }

        var sentTotal: Int64 = 0
        var lastNotify = CFAbsoluteTimeGetCurrent()
        while sentTotal < totalSize {
            stateLock.lock()
            let cancelled = outgoingCancelled
            stateLock.unlock()
            if cancelled { return false }

            let chunk: Data
            do {
                guard let readData = try fh.read(upToCount: Self.chunkSize), !readData.isEmpty else {
                    break
                }
                chunk = readData
            } catch {
                return false
            }
            guard sendAll(fd: fd, data: chunk) else { return false }
            sentTotal += Int64(chunk.count)

            let now = CFAbsoluteTimeGetCurrent()
            if now - lastNotify >= 0.12 || sentTotal >= totalSize {
                lastNotify = now
                onProgress(sentTotal)
            }
        }

        var respBuf = [UInt8](repeating: 0, count: 1024)
        let n = Darwin.recv(fd, &respBuf, respBuf.count, 0)
        guard n > 0 else { return false }
        let respText = String(decoding: respBuf[0..<n], as: UTF8.self)
        return respText.hasPrefix("HTTP/1.1 200") || respText.hasPrefix("HTTP/1.0 200") || respText.contains(" 200 ")
    }

    func sendAll(fd: Int32, data: Data) -> Bool {
        return data.withUnsafeBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress else { return true }
            var offset = 0
            let total = rawBuf.count
            while offset < total {
                let n = Darwin.send(fd, base.advanced(by: offset), total - offset, 0)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }

    final class PeerUploadProgressDelegate: NSObject, URLSessionTaskDelegate {
        let onProgress: (Int64, Int64) -> Void
        init(onProgress: @escaping (Int64, Int64) -> Void) {
            self.onProgress = onProgress
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
            onProgress(totalBytesSent, totalBytesExpectedToSend)
        }
    }

}
