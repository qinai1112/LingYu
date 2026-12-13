//
//  LanTransferServer.swift
//  BoringNotchXPCHelper
//
//  Lightweight, zero-dependency, event-driven LAN HTTP file & text transfer server
//  built on Apple's Network.framework (NWListener / NWConnection).
//  - Starts strictly on demand (OFF by default on app launch) and cancels all sockets
//    immediately when stopped (0% CPU/GPU, zero open ports when OFF).
//  - Uses raw streaming I/O (256 KB chunks) for uploads & downloads so multi-GB files
//    transfer at full LAN speed with flat memory usage.
//  - Non-destructive: Mac -> Phone streams original files read-only; Phone -> Mac saves
//    into ~/Downloads/BoringNotch快传 with auto-numbered unique filenames.
//

import CryptoKit
import Darwin
import Foundation
import Network
import Security
import UniformTypeIdentifiers

final class LanTransferServer {
    static let shared = LanTransferServer()

    struct TransferItem: Codable {
        let id: String
        /// "receivedFile" | "sharedFile" | "receivedText" | "sentText"
        let kind: String
        let title: String
        let filePath: String?
        let fileSize: Int64
        let text: String?
        let senderName: String?
        let senderPlatform: String?
        let timestamp: Double
    }

    struct ActiveTransfer: Codable {
        let id: String
        /// "upload" (Phone -> Mac) | "download" (Mac -> Phone)
        let direction: String
        let fileName: String
        let transferredBytes: Int64
        let totalBytes: Int64
        let progress: Double
        let updatedAt: Double
    }

    struct ServerSnapshot: Codable {
        let running: Bool
        let url: String
        let ip: String
        let port: Int
        let saveDir: String
        let revision: Int
        let activeTransfer: ActiveTransfer?
        let items: [TransferItem]
        let peers: [LanPeerDiscovery.Peer]
    }

    private struct WebItem: Codable {
        let id: String
        let kind: String
        let title: String
        let fileSize: Int64
        let text: String?
        let timestamp: Double
        let isImage: Bool
    }

    private struct WebStatePayload: Codable {
        let unchanged: Bool
        let revision: Int
        let deviceName: String
        let items: [WebItem]?
    }

    private let stateLock = NSLock()
    private let networkQueue = DispatchQueue(label: "theboringteam.boringnotch.lantransfer.net", qos: .userInitiated, attributes: .concurrent)
    private let ioQueue = DispatchQueue(label: "theboringteam.boringnotch.lantransfer.io", qos: .userInitiated, attributes: .concurrent)

    private var listener: NWListener?
    private var pathMonitor: NWPathMonitor?
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]
    private var activeOutgoingFDs: Set<Int32> = []
    private var outgoingCancelled: Bool = false
    private var isRunning: Bool = false
    private var currentIP: String = ""
    private var currentPort: Int = 0
    private var sessionToken: String = ""
    private var onlyPairedPeers: Bool = false
    private var selfKvmPeerId: String = ""
    private var trustedPeerSecrets: [String: String] = [:]
    private var revision: Int = 0
    private var items: [TransferItem] = []
    private var activeTransfers: [String: ActiveTransfer] = [:]
    private var cachedDeviceName: String = ""

    private static let maxHistoryItems = 60
    private static let maxConcurrentConnections = 16
    private static let headerMaxBytes = 32_768
    private static let chunkSize = 524_288 // 512 KB high-speed LAN streaming chunks
    private static let maxTextPayloadBytes = 2 * 1024 * 1024 // 2 MB text cap
    private static let safePreviewExtensions: Set<String> = ["png", "jpg", "jpeg", "webp", "gif"]
    private static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "heif", "webp", "gif", "bmp", "tiff", "tif"]

    private var historyFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("boringNotch/transfer_history.json")
    }

    private let saveQueue = DispatchQueue(label: "theboringteam.boringnotch.lantransfer.save", qos: .utility)

    private init() {
        let name = Host.current().localizedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        cachedDeviceName = name.isEmpty ? "Mac" : name
        loadHistoryFromDisk()
    }

    private func loadHistoryFromDisk() {
        guard let data = try? Data(contentsOf: historyFileURL),
              let decoded = try? JSONDecoder().decode([TransferItem].self, from: data) else {
            return
        }
        stateLock.lock()
        items = Array(decoded.prefix(Self.maxHistoryItems))
        stateLock.unlock()
    }

    private func persistHistorySnapshot(_ snapshot: [TransferItem]) {
        let url = historyFileURL
        saveQueue.async {
            let dir = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    private static func randomTokenHex(bytes: Int = 12) -> String {
        var raw = [UInt8](repeating: 0, count: bytes)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes, &raw)
        return raw.map { String(format: "%02x", $0) }.joined()
    }

    private static func hmacHex(secret: String, message: String) -> String {
        let key = SymmetricKey(data: Data(secret.utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: key)
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    private static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ab.count == bb.count, !ab.isEmpty else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count { diff |= (ab[i] ^ bb[i]) }
        return diff == 0
    }

    func updateSecurityConfig(onlyPairedPeers: Bool, selfPeerId: String, trustedSecretsJSON: String) {
        var parsed: [String: String] = [:]
        if let data = trustedSecretsJSON.data(using: .utf8),
           let dict = try? JSONDecoder().decode([String: String].self, from: data) {
            parsed = dict
        }
        stateLock.lock()
        self.onlyPairedPeers = onlyPairedPeers
        if !selfPeerId.isEmpty {
            self.selfKvmPeerId = selfPeerId
        }
        self.trustedPeerSecrets = parsed
        stateLock.unlock()

        if !selfPeerId.isEmpty {
            LanPeerDiscovery.shared.updatePeerId(selfPeerId)
        }
    }

    func cancelActiveTransfers() {
        stateLock.lock()
        outgoingCancelled = true
        let fds = Array(activeOutgoingFDs)
        activeOutgoingFDs.removeAll()
        activeTransfers.removeAll()
        stateLock.unlock()
        for fd in fds where fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
        }
    }

    func refreshNetworkState() {
        let detected = detectBestLANIPv4() ?? ""
        guard !detected.isEmpty else { return }
        stateLock.lock()
        let running = isRunning
        let changed = (currentIP != detected)
        if running && changed {
            currentIP = detected
            revision += 1
        }
        stateLock.unlock()
        if running && changed {
            LanPeerDiscovery.shared.updateLocalIP(detected)
        }
    }

    private func cleanupOrphanedPartFiles(in dir: URL) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for url in entries {
            let name = url.lastPathComponent
            if name.hasPrefix(".bn_upload_") && name.hasSuffix(".part") {
                try? fm.removeItem(at: url)
            }
        }
    }

    // MARK: - Save Directory

    var saveDirectoryURL: URL {
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Downloads", isDirectory: true)
        return downloads.appendingPathComponent("灵屿快传", isDirectory: true)
    }

    func ensureSaveDirectoryPath() -> String {
        let dir = saveDirectoryURL
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.path
    }

    // MARK: - Public Lifecycle API (called from XPC)

    func startServer(preferredPort: Int) -> [String: String] {
        stateLock.lock()
        if isRunning, let _ = listener, currentPort > 0 {
            let ip = detectBestLANIPv4() ?? (currentIP.isEmpty ? "127.0.0.1" : currentIP)
            currentIP = ip
            let tok = sessionToken.isEmpty ? Self.randomTokenHex() : sessionToken
            sessionToken = tok
            let url = "http://\(ip):\(currentPort)/?t=\(tok)"
            let portStr = "\(currentPort)"
            stateLock.unlock()
            return [
                "ok": "1",
                "url": url,
                "ip": ip,
                "port": portStr,
                "saveDir": ensureSaveDirectoryPath(),
                "error": ""
            ]
        }
        stateLock.unlock()

        let basePort = (preferredPort >= 1024 && preferredPort <= 65000) ? preferredPort : 18765
        var candidatePorts: [UInt16] = (0..<16).compactMap { offset in
            let p = basePort + offset
            return p <= 65535 ? UInt16(p) : nil
        }
        candidatePorts.append(0) // final fallback: OS ephemeral port

        var lastError = "无法启动本地网络监听"

        for port in candidatePorts {
            let attempt = tryStartListener(on: port)
            if let startedListener = attempt.listener, let boundPort = attempt.boundPort {
                let detectedIP = detectBestLANIPv4() ?? "127.0.0.1"
                let saveDir = ensureSaveDirectoryPath()
                cleanupOrphanedPartFiles(in: saveDirectoryURL)
                let tok = Self.randomTokenHex()
                let url = "http://\(detectedIP):\(boundPort)/?t=\(tok)"

                let monitor = NWPathMonitor()
                monitor.pathUpdateHandler = { [weak self] _ in
                    self?.refreshNetworkState()
                }
                monitor.start(queue: networkQueue)

                stateLock.lock()
                listener = startedListener
                pathMonitor?.cancel()
                pathMonitor = monitor
                isRunning = true
                outgoingCancelled = false
                currentIP = detectedIP
                currentPort = Int(boundPort)
                sessionToken = tok
                revision += 1
                stateLock.unlock()

                LanPeerDiscovery.shared.start(localIP: detectedIP, httpPort: Int(boundPort))

                return [
                    "ok": "1",
                    "url": url,
                    "ip": detectedIP,
                    "port": "\(boundPort)",
                    "saveDir": saveDir,
                    "error": ""
                ]
            } else if let err = attempt.error {
                lastError = err
            }
        }

        return [
            "ok": "0",
            "url": "",
            "ip": "",
            "port": "0",
            "saveDir": saveDirectoryURL.path,
            "error": lastError
        ]
    }

    private func tryStartListener(on portValue: UInt16) -> (listener: NWListener?, boundPort: UInt16?, error: String?) {
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcpOptions)
        params.allowLocalEndpointReuse = false

        let nwListener: NWListener
        do {
            if portValue == 0 {
                nwListener = try NWListener(using: params)
            } else if let nwPort = NWEndpoint.Port(rawValue: portValue) {
                nwListener = try NWListener(using: params, on: nwPort)
            } else {
                return (nil, nil, "无效端口")
            }
        } catch {
            return (nil, nil, error.localizedDescription)
        }

        let readyLock = NSLock()
        var settled = false
        var succeeded = false
        var errorMessage: String?
        let sem = DispatchSemaphore(value: 0)

        nwListener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                readyLock.lock()
                if !settled {
                    settled = true
                    succeeded = true
                    sem.signal()
                }
                readyLock.unlock()
            case .failed(let err):
                readyLock.lock()
                if !settled {
                    settled = true
                    succeeded = false
                    errorMessage = err.localizedDescription
                    sem.signal()
                }
                readyLock.unlock()
                // If it failed later while running, tear down cleanly
                self?.handleListenerUnexpectedFailure(nwListener)
            case .cancelled:
                readyLock.lock()
                if !settled {
                    settled = true
                    succeeded = false
                    errorMessage = "监听已取消"
                    sem.signal()
                }
                readyLock.unlock()
            default:
                break
            }
        }

        nwListener.newConnectionHandler = { [weak self] connection in
            self?.acceptConnection(connection)
        }

        nwListener.start(queue: networkQueue)
        let waitResult = sem.wait(timeout: .now() + 2.5)

        readyLock.lock()
        let ok = (waitResult == .success) && succeeded
        let errMsg = errorMessage
        readyLock.unlock()

        if ok, let actualPort = nwListener.port?.rawValue, actualPort > 0 {
            return (nwListener, actualPort, nil)
        } else {
            nwListener.stateUpdateHandler = nil
            nwListener.newConnectionHandler = nil
            nwListener.cancel()
            return (nil, nil, errMsg ?? "端口绑定超时")
        }
    }

    private func handleListenerUnexpectedFailure(_ failedListener: NWListener) {
        stateLock.lock()
        guard listener === failedListener else {
            stateLock.unlock()
            return
        }
        listener = nil
        isRunning = false
        currentPort = 0
        activeTransfers.removeAll()
        let conns = Array(activeConnections.values)
        activeConnections.removeAll()
        stateLock.unlock()

        LanPeerDiscovery.shared.stop()
        failedListener.cancel()
        for c in conns { c.cancel() }
    }

    func stopServer() -> Bool {
        stateLock.lock()
        let currentListener = listener
        let monitor = pathMonitor
        listener = nil
        pathMonitor = nil
        isRunning = false
        currentPort = 0
        sessionToken = ""
        outgoingCancelled = true
        let outFDs = Array(activeOutgoingFDs)
        activeOutgoingFDs.removeAll()
        activeTransfers.removeAll()
        let conns = Array(activeConnections.values)
        activeConnections.removeAll()
        stateLock.unlock()

        monitor?.cancel()
        LanPeerDiscovery.shared.stop()
        currentListener?.stateUpdateHandler = nil
        currentListener?.newConnectionHandler = nil
        currentListener?.cancel()
        for conn in conns {
            conn.stateUpdateHandler = nil
            conn.cancel()
        }
        for fd in outFDs where fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
        }
        return true
    }

    // MARK: - Public State & Item Management

    func stateSnapshotJSON() -> String? {
        stateLock.lock()
        let running = isRunning
        let ip = running ? (currentIP.isEmpty ? (detectBestLANIPv4() ?? "127.0.0.1") : currentIP) : currentIP
        let port = currentPort
        let tok = sessionToken
        let url = (running && port > 0 && !ip.isEmpty) ? (tok.isEmpty ? "http://\(ip):\(port)" : "http://\(ip):\(port)/?t=\(tok)") : ""
        let rev = revision
        let currentItems = items
        let active = activeTransfers.values.sorted(by: { $0.updatedAt > $1.updatedAt }).first
        stateLock.unlock()

        let snapshot = ServerSnapshot(
            running: running,
            url: url,
            ip: ip,
            port: port,
            saveDir: saveDirectoryURL.path,
            revision: rev,
            activeTransfer: active,
            items: currentItems,
            peers: running ? LanPeerDiscovery.shared.currentPeers() : []
        )

        guard let data = try? JSONEncoder().encode(snapshot) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func zipDirectoryIfNeeded(_ path: String) -> (filePath: String, displayName: String, isTempZip: Bool)? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir) else { return nil }
        let srcURL = URL(fileURLWithPath: path)
        if !isDir.boolValue {
            return (path, srcURL.lastPathComponent, false)
        }
        // Auto-zip directory into an isolated temp archive
        let tempRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("LingYuTransferZips", isDirectory: true)
        try? fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        let safeFolderName = sanitizeFileName(srcURL.lastPathComponent)
        let zipName = "\(safeFolderName).zip"
        let zipURL = tempRoot.appendingPathComponent("\(UUID().uuidString)_\(zipName)")

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        proc.currentDirectoryURL = srcURL.deletingLastPathComponent()
        proc.arguments = ["-r", "-q", zipURL.path, "--", "./\(srcURL.lastPathComponent)"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            if proc.terminationStatus == 0, fm.fileExists(atPath: zipURL.path) {
                return (zipURL.path, zipName, true)
            }
        } catch {}
        try? fm.removeItem(at: zipURL)
        return nil
    }

    private func buildPeerAuthHeaders(targetBaseURL: String) -> [(String, String)] {
        stateLock.lock()
        let peerId = selfKvmPeerId.isEmpty ? LanPeerDiscovery.shared.localPeerId : selfKvmPeerId
        let secrets = trustedPeerSecrets
        stateLock.unlock()

        // Match target peer by discovered IP/port or single trusted secret
        var matchedSecret: String?
        if let url = URL(string: targetBaseURL), let host = url.host {
            let discovered = LanPeerDiscovery.shared.currentPeers()
            if let dp = discovered.first(where: { $0.ip == host }),
               let sec = secrets[dp.peerId], !sec.isEmpty {
                matchedSecret = sec
            }
        }
        if matchedSecret == nil && secrets.count == 1 {
            matchedSecret = secrets.values.first
        }
        guard let secret = matchedSecret, !secret.isEmpty, !peerId.isEmpty else { return [] }
        let ts = "\(Int(Date().timeIntervalSince1970))"
        let auth = Self.hmacHex(secret: secret, message: "LINGYU_TRANSFER:\(peerId):\(ts)")
        return [
            ("X-LingYu-Peer-Id", peerId),
            ("X-LingYu-Timestamp", ts),
            ("X-LingYu-Auth", auth)
        ]
    }

    func shareFiles(_ filePaths: [String]) -> Bool {
        let fm = FileManager.default
        var added: [TransferItem] = []

        for rawPath in filePaths {
            guard let resolved = zipDirectoryIfNeeded(rawPath) else { continue }
            let attrs = try? fm.attributesOfItem(atPath: resolved.filePath)
            let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0

            let item = TransferItem(
                id: UUID().uuidString,
                kind: "sharedFile",
                title: resolved.displayName,
                filePath: resolved.filePath,
                fileSize: size,
                text: nil,
                senderName: nil,
                senderPlatform: nil,
                timestamp: Date().timeIntervalSince1970
            )
            added.append(item)
        }

        guard !added.isEmpty else { return false }

        stateLock.lock()
        // Deduplicate by exact path for sharedFile so re-dragging brings it cleanly to top
        let addedPaths = Set(added.compactMap(\.filePath))
        items.removeAll { $0.kind == "sharedFile" && ($0.filePath.map { addedPaths.contains($0) } ?? false) }
        items.insert(contentsOf: added, at: 0)
        if items.count > Self.maxHistoryItems {
            items = Array(items.prefix(Self.maxHistoryItems))
        }
        revision += 1
        let snapshot = items
        stateLock.unlock()
        persistHistorySnapshot(snapshot)
        return true
    }

    func addSentText(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let titlePreview = String(trimmed.replacingOccurrences(of: "\n", with: " ").prefix(60))
        let item = TransferItem(
            id: UUID().uuidString,
            kind: "sentText",
            title: titlePreview,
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
        return true
    }

    func removeItem(_ itemId: String) -> Bool {
        stateLock.lock()
        let before = items.count
        items.removeAll { $0.id == itemId }
        let removed = items.count != before
        var snapshot: [TransferItem]? = nil
        if removed {
            revision += 1
            snapshot = items
        }
        stateLock.unlock()
        if let snapshot {
            persistHistorySnapshot(snapshot)
        }
        return removed
    }

    func clearItems() -> Bool {
        stateLock.lock()
        items.removeAll()
        revision += 1
        let snapshot = items
        stateLock.unlock()
        persistHistorySnapshot(snapshot)
        return true
    }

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

    private static var disabledProxyDictionary: [AnyHashable: Any] {
        [
            "HTTPEnable": 0,
            "HTTPSEnable": 0,
            "SOCKSEnable": 0,
            "ProxyAutoConfigEnable": 0,
            "ProxyAutoDiscoveryEnable": 0
        ]
    }

    private func connectDirectLAN(host: String, port: UInt16, timeoutMs: Int32 = 5000) -> Int32? {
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

    private func postTextDirectLAN(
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
    private func uploadFileDirectLAN(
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

    private func sendAll(fd: Int32, data: Data) -> Bool {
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

    private final class PeerUploadProgressDelegate: NSObject, URLSessionTaskDelegate {
        let onProgress: (Int64, Int64) -> Void
        init(onProgress: @escaping (Int64, Int64) -> Void) {
            self.onProgress = onProgress
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
            onProgress(totalBytesSent, totalBytesExpectedToSend)
        }
    }

    // MARK: - Connection Handling

    private func acceptConnection(_ connection: NWConnection) {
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

    private func unregisterConnection(_ key: ObjectIdentifier) {
        stateLock.lock()
        activeConnections.removeValue(forKey: key)
        stateLock.unlock()
    }

    private func closeConnection(_ connection: NWConnection) {
        unregisterConnection(ObjectIdentifier(connection))
        connection.cancel()
    }

    private static let headerDelimiter = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n

    private func readRequestHeaders(connection: NWConnection, buffer: Data, onHeaderComplete: @escaping () -> Void) {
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

    private func extractCookieToken(_ cookieHeader: String?) -> String? {
        guard let cookieHeader, !cookieHeader.isEmpty else { return nil }
        for part in cookieHeader.split(separator: ";") {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("ly_tok=") {
                return String(trimmed.dropFirst("ly_tok=".count))
            }
        }
        return nil
    }

    private func isOriginAllowed(_ headers: [String: String]) -> Bool {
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

    private func verifyPairedPeerHMAC(_ headers: [String: String]) -> Bool {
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

    private func isAuthorized(headers: [String: String], queryItems: [URLQueryItem], allowUnpairedPush: Bool) -> Bool {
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

    private func handleParsedHeader(connection: NWConnection, headerData: Data, bodyPrefix: Data) {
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

    private func handleGetWebState(connection: NWConnection, queryItems: [URLQueryItem]) {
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

    private func handlePostText(connection: NWConnection, headers: [String: String], bodyPrefix: Data) {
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

    private func readFixedBody(connection: NWConnection, accumulated: Data, targetLength: Int, completion: @escaping (Data?) -> Void) {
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

    private func handlePostUpload(connection: NWConnection, headers: [String: String], queryItems: [URLQueryItem], bodyPrefix: Data) {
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

    private func streamNextUploadChunk(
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

    private func finishUpload(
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

    private func abortUpload(connection: NWConnection, fileHandle: FileHandle, tempURL: URL, transferId: String) {
        try? fileHandle.close()
        try? FileManager.default.removeItem(at: tempURL)
        removeActiveTransfer(id: transferId)
        closeConnection(connection)
    }

    // MARK: - Route: GET/HEAD /api/download/<id> & /api/preview/<id> (Streaming Backpressure)

    private func handleFileDownload(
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

    private func streamNextDownloadChunk(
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

    private func sendSimpleResponse(connection: NWConnection, status: String, contentType: String, body: Data, extraHeaders: [String] = []) {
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

    private func updateActiveTransfer(id: String, direction: String, fileName: String, transferred: Int64, total: Int64) {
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

    private func removeActiveTransfer(id: String) {
        stateLock.lock()
        activeTransfers.removeValue(forKey: id)
        stateLock.unlock()
    }

    // MARK: - Filename, MIME, and LAN IP Utilities

    private func sanitizeFileName(_ raw: String) -> String {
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

    private func uniqueFileURL(in directory: URL, preferredName: String) -> URL {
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

    private func mimeTypeForURL(_ url: URL) -> String {
        let ext = url.pathExtension
        if !ext.isEmpty, let ut = UTType(filenameExtension: ext), let mime = ut.preferredMIMEType {
            return mime
        }
        return "application/octet-stream"
    }

    private func asciiFilenameFallback(_ name: String) -> String {
        let allowed = name.unicodeScalars.filter { $0.isASCII && $0.value >= 32 && $0.value < 127 && $0 != "\"" && $0 != "\\" }
        let str = String(String.UnicodeScalarView(allowed)).trimmingCharacters(in: .whitespacesAndNewlines)
        if !str.isEmpty && !str.hasPrefix(".") {
            return str
        }
        let ext = URL(fileURLWithPath: name).pathExtension
        let asciiExt = String(ext.unicodeScalars.filter { $0.isASCII && CharacterSet.alphanumerics.contains($0) })
        return asciiExt.isEmpty ? "download" : "download.\(asciiExt)"
    }

    private func encodeRFC5987(_ string: String) -> String {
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

    private func isRFC1918(_ ip: String) -> Bool {
        if ip.hasPrefix("192.168.") || ip.hasPrefix("10.") { return true }
        if ip.hasPrefix("172.") {
            let parts = ip.split(separator: ".")
            if parts.count == 4, let second = Int(parts[1]), second >= 16 && second <= 31 {
                return true
            }
        }
        return false
    }

    // MARK: - Embedded Mobile Web App (Zero-Install, iOS / Android / Desktop)

    private static let mobileWebHTML: String = """
<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no">
<title>灵屿快传</title>
<style>
  :root {
    --bg: #0b0d12;
    --card: #151821;
    --card-2: #1c202c;
    --border: rgba(255,255,255,0.09);
    --text: #f3f5f8;
    --muted: #8b95a7;
    --accent: #3b82f6;
    --accent-2: #2563eb;
    --green: #22c55e;
    --purple: #a855f7;
    --danger: #ef4444;
  }
  * { box-sizing: border-box; -webkit-tap-highlight-color: transparent; }
  body {
    margin: 0;
    padding: 16px 14px 36px;
    background: var(--bg);
    color: var(--text);
    font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", "Helvetica Neue", sans-serif;
    line-height: 1.45;
  }
  .wrap { max-width: 560px; margin: 0 auto; }
  .header {
    display: flex;
    align-items: center;
    justify-content: space-between;
    margin-bottom: 14px;
    padding: 2px 4px;
  }
  .title-box { display: flex; align-items: center; gap: 8px; }
  .dot {
    width: 9px; height: 9px; border-radius: 50%;
    background: var(--green);
    box-shadow: 0 0 10px rgba(34,197,94,0.75);
  }
  .dot.offline { background: var(--danger); box-shadow: none; }
  h1 { font-size: 18px; font-weight: 700; margin: 0; letter-spacing: -0.2px; }
  .dev-badge {
    font-size: 12px; color: var(--muted);
    background: var(--card); border: 1px solid var(--border);
    padding: 4px 10px; border-radius: 999px;
  }
  .card {
    background: var(--card);
    border: 1px solid var(--border);
    border-radius: 16px;
    padding: 14px;
    margin-bottom: 14px;
  }
  .card-title {
    font-size: 13px; font-weight: 600; color: var(--muted);
    margin: 0 0 10px;
    display: flex; align-items: center; justify-content: space-between;
  }
  .upload-btn {
    display: flex; flex-direction: column; align-items: center; justify-content: center;
    width: 100%; padding: 20px 14px;
    border: 1.5px dashed rgba(59,130,246,0.55);
    border-radius: 14px;
    background: rgba(59,130,246,0.10);
    color: var(--text);
    cursor: pointer;
    transition: transform .12s, background .15s;
  }
  .upload-btn:active { transform: scale(0.985); background: rgba(59,130,246,0.18); }
  .upload-btn .big { font-size: 16px; font-weight: 600; margin-top: 4px; }
  .upload-btn .sub { font-size: 12px; color: var(--muted); margin-top: 3px; }
  .progress-box {
    display: none;
    margin-top: 12px;
    padding: 11px 12px;
    border-radius: 12px;
    background: var(--card-2);
    border: 1px solid rgba(59,130,246,0.35);
  }
  .progress-top {
    display: flex; justify-content: space-between; align-items: center; gap: 8px;
    font-size: 12.5px; margin-bottom: 7px;
  }
  .progress-name { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; font-weight: 600; }
  .progress-pct { color: #60a5fa; font-weight: 700; font-variant-numeric: tabular-nums; flex-shrink: 0; }
  .bar-bg { height: 7px; border-radius: 999px; background: rgba(255,255,255,0.12); overflow: hidden; }
  .bar-fill { height: 100%; width: 0%; background: linear-gradient(90deg, #3b82f6, #60a5fa); transition: width .12s linear; }
  .progress-foot {
    display: flex; justify-content: space-between; align-items: center;
    margin-top: 7px; font-size: 11.5px; color: var(--muted);
  }
  .cancel-btn {
    border: none; background: rgba(239,68,68,0.16); color: #f87171;
    padding: 4px 10px; border-radius: 999px; font-size: 11.5px; font-weight: 600; cursor: pointer;
  }
  .text-row { display: flex; gap: 8px; margin-top: 12px; align-items: stretch; }
  textarea {
    flex: 1; min-height: 44px; max-height: 120px; resize: vertical;
    background: var(--card-2); color: var(--text);
    border: 1px solid var(--border); border-radius: 12px;
    padding: 10px 12px; font-size: 14px; font-family: inherit; outline: none;
  }
  textarea:focus { border-color: rgba(59,130,246,0.65); }
  .send-btn {
    border: none; border-radius: 12px; padding: 0 16px;
    background: var(--accent); color: #fff;
    font-size: 14px; font-weight: 600; cursor: pointer; flex-shrink: 0;
  }
  .send-btn:active { background: var(--accent-2); }
  .list { display: flex; flex-direction: column; gap: 9px; }
  .item {
    background: var(--card-2);
    border: 1px solid var(--border);
    border-radius: 13px;
    padding: 11px 12px;
    display: flex; flex-direction: column; gap: 8px;
  }
  .item-row { display: flex; align-items: center; justify-content: space-between; gap: 10px; }
  .item-info { min-width: 0; flex: 1; }
  .item-name {
    font-size: 14px; font-weight: 600; word-break: break-all;
    display: -webkit-box; -webkit-line-clamp: 2; -webkit-box-orient: vertical; overflow: hidden;
  }
  .item-text {
    font-size: 14px; color: #e5eaf3; white-space: pre-wrap; word-break: break-word;
    max-height: 140px; overflow-y: auto;
  }
  .item-meta { font-size: 11.5px; color: var(--muted); margin-top: 2px; display: flex; gap: 8px; align-items: center; }
  .tag {
    font-size: 10.5px; font-weight: 600; padding: 2px 7px; border-radius: 999px;
  }
  .tag-mac { background: rgba(59,130,246,0.18); color: #60a5fa; }
  .tag-phone { background: rgba(34,197,94,0.16); color: #4ade80; }
  .tag-text { background: rgba(168,85,247,0.18); color: #c084fc; }
  .actions { display: flex; gap: 8px; flex-wrap: wrap; }
  .act-btn {
    text-decoration: none; border: none; cursor: pointer;
    padding: 7px 13px; border-radius: 10px; font-size: 13px; font-weight: 600;
    display: inline-flex; align-items: center; gap: 5px;
  }
  .act-primary { background: var(--accent); color: #fff; }
  .act-secondary { background: rgba(255,255,255,0.09); color: var(--text); }
  .thumb {
    width: 48px; height: 48px; border-radius: 9px; object-fit: cover;
    background: rgba(255,255,255,0.05); flex-shrink: 0; border: 1px solid var(--border);
  }
  .empty { text-align: center; padding: 18px 8px; font-size: 13px; color: var(--muted); }
  .toast {
    position: fixed; left: 50%; bottom: 24px; transform: translateX(-50%) translateY(20px);
    background: rgba(24,28,38,0.96); color: #fff;
    border: 1px solid rgba(255,255,255,0.15);
    padding: 9px 16px; border-radius: 999px; font-size: 13px; font-weight: 500;
    opacity: 0; pointer-events: none; transition: all .2s ease; z-index: 99;
    box-shadow: 0 10px 28px rgba(0,0,0,0.45);
  }
  .toast.show { opacity: 1; transform: translateX(-50%) translateY(0); }
</style>
</head>
<body>
<div class="wrap">
  <div class="header">
    <div class="title-box">
      <div id="statusDot" class="dot"></div>
      <h1>灵屿快传</h1>
    </div>
    <div id="deviceBadge" class="dev-badge">已连接 Mac</div>
  </div>

  <div class="card">
    <div class="card-title">
      <span>发给 Mac</span>
      <span style="font-weight:400;font-size:11.5px;">原画质直传 · 支持多选</span>
    </div>

    <label class="upload-btn" for="fileInput">
      <svg width="26" height="26" viewBox="0 0 24 24" fill="none" stroke="#60a5fa" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
        <path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4"></path>
        <polyline points="17 8 12 3 7 8"></polyline>
        <line x1="12" y1="3" x2="12" y2="15"></line>
      </svg>
      <div class="big">选择照片 / 视频 / 任意文件</div>
      <div class="sub">自动保存到 Mac「下载 / 灵屿快传」</div>
    </label>
    <input id="fileInput" type="file" multiple style="display:none">

    <div id="progressBox" class="progress-box">
      <div class="progress-top">
        <span id="progressName" class="progress-name">准备上传…</span>
        <span id="progressPct" class="progress-pct">0%</span>
      </div>
      <div class="bar-bg"><div id="progressFill" class="bar-fill"></div></div>
      <div class="progress-foot">
        <span id="progressDetail">0 MB / 0 MB</span>
        <button id="cancelBtn" class="cancel-btn" type="button">取消</button>
      </div>
    </div>

    <div class="text-row">
      <textarea id="textInput" rows="1" placeholder="输入文字或粘贴链接发给 Mac…"></textarea>
      <button id="sendTextBtn" class="send-btn" type="button">发送</button>
    </div>
  </div>

  <div class="card">
    <div class="card-title">
      <span>Mac 发来的内容</span>
      <span id="macCount" style="font-weight:500;">0 条</span>
    </div>
    <div id="macList" class="list">
      <div class="empty">把文件拖到 Mac 灵动岛「快传」里，这里会自动出现下载卡片</div>
    </div>
  </div>

  <div class="card">
    <div class="card-title">
      <span>已发给 Mac</span>
      <span id="phoneCount" style="font-weight:500;">0 条</span>
    </div>
    <div id="phoneList" class="list">
      <div class="empty">还没有发给 Mac 的记录</div>
    </div>
  </div>
</div>

<div id="toast" class="toast"></div>

<script>
let lastRev = -1;
let currentXHR = null;
let uploadCancelled = false;

const $ = (id) => document.getElementById(id);

function showToast(msg) {
  const el = $('toast');
  el.textContent = msg;
  el.classList.add('show');
  clearTimeout(showToast._t);
  showToast._t = setTimeout(() => el.classList.remove('show'), 2200);
}

function fmtSize(bytes) {
  if (!bytes || bytes <= 0) return '0 B';
  const units = ['B', 'KB', 'MB', 'GB'];
  let v = bytes, i = 0;
  while (v >= 1024 && i < units.length - 1) { v /= 1024; i++; }
  return v.toFixed(i === 0 ? 0 : (v >= 100 ? 0 : 1)) + ' ' + units[i];
}

function fmtTime(ts) {
  const d = new Date(ts * 1000);
  const hh = String(d.getHours()).padStart(2, '0');
  const mm = String(d.getMinutes()).padStart(2, '0');
  return hh + ':' + mm;
}

function extractURL(text) {
  if (!text) return null;
  const m = text.match(/https?:\\/\\/[^\\s]+/i);
  return m ? m[0] : null;
}

function copyText(text) {
  if (navigator.clipboard && window.isSecureContext) {
    navigator.clipboard.writeText(text).then(() => showToast('已复制到手机剪贴板')).catch(() => fallbackCopy(text));
  } else {
    fallbackCopy(text);
  }
}

function fallbackCopy(text) {
  const ta = document.createElement('textarea');
  ta.value = text;
  ta.setAttribute('readonly', '');
  ta.style.position = 'fixed';
  ta.style.top = '-9999px';
  ta.style.left = '-9999px';
  document.body.appendChild(ta);
  ta.focus();
  ta.select();
  ta.setSelectionRange(0, text.length);
  let ok = false;
  try { ok = document.execCommand('copy'); } catch (e) {}
  document.body.removeChild(ta);
  showToast(ok ? '已复制到手机剪贴板' : '请长按文字手动复制');
}

function escHTML(str) {
  return String(str).replace(/[&<>"']/g, (c) => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
}

function renderLists(items) {
  const fromMac = items.filter(x => x.kind === 'sharedFile' || x.kind === 'sentText');
  const toMac = items.filter(x => x.kind === 'receivedFile' || x.kind === 'receivedText');

  $('macCount').textContent = fromMac.length + ' 条';
  $('phoneCount').textContent = toMac.length + ' 条';

  if (fromMac.length === 0) {
    $('macList').innerHTML = '<div class="empty">把文件拖到 Mac 灵动岛「快传」里，这里会自动出现下载卡片</div>';
  } else {
    $('macList').innerHTML = '';
    fromMac.forEach(item => {
      const card = document.createElement('div');
      card.className = 'item';
      if (item.kind === 'sharedFile') {
        const dlUrl = '/api/download/' + encodeURIComponent(item.id);
        const pvUrl = '/api/preview/' + encodeURIComponent(item.id);
        card.innerHTML = `
          <div class="item-row">
            ${item.isImage ? `<a href="${pvUrl}" target="_blank"><img class="thumb" src="${pvUrl}" loading="lazy"></a>` : ''}
            <div class="item-info">
              <div class="item-name">${escHTML(item.title)}</div>
              <div class="item-meta">
                <span class="tag tag-mac">Mac 文件</span>
                <span>${fmtSize(item.fileSize)}</span>
                <span>${fmtTime(item.timestamp)}</span>
              </div>
            </div>
          </div>
          <div class="actions">
            <a class="act-btn act-primary" href="${dlUrl}" download="${escHTML(item.title)}">下载保存</a>
            ${item.isImage ? `<a class="act-btn act-secondary" href="${pvUrl}" target="_blank">原图预览</a>` : ''}
          </div>
        `;
      } else {
        const txt = item.text || item.title || '';
        const link = extractURL(txt);
        card.innerHTML = `
          <div class="item-text">${escHTML(txt)}</div>
          <div class="item-meta">
            <span class="tag tag-text">Mac 文字</span>
            <span>${fmtTime(item.timestamp)}</span>
          </div>
          <div class="actions"></div>
        `;
        const actions = card.querySelector('.actions');
        const cp = document.createElement('button');
        cp.className = 'act-btn act-primary';
        cp.textContent = '复制文字';
        cp.onclick = () => copyText(txt);
        actions.appendChild(cp);
        if (link) {
          const a = document.createElement('a');
          a.className = 'act-btn act-secondary';
          a.href = link;
          a.target = '_blank';
          a.rel = 'noopener';
          a.textContent = '打开链接';
          actions.appendChild(a);
        }
      }
      $('macList').appendChild(card);
    });
  }

  if (toMac.length === 0) {
    $('phoneList').innerHTML = '<div class="empty">还没有发给 Mac 的记录</div>';
  } else {
    $('phoneList').innerHTML = '';
    toMac.forEach(item => {
      const card = document.createElement('div');
      card.className = 'item';
      if (item.kind === 'receivedFile') {
        card.innerHTML = `
          <div class="item-info">
            <div class="item-name">${escHTML(item.title)}</div>
            <div class="item-meta">
              <span class="tag tag-phone">已存入 Mac</span>
              <span>${fmtSize(item.fileSize)}</span>
              <span>${fmtTime(item.timestamp)}</span>
            </div>
          </div>
        `;
      } else {
        card.innerHTML = `
          <div class="item-text">${escHTML(item.text || item.title || '')}</div>
          <div class="item-meta">
            <span class="tag tag-phone">已发文字</span>
            <span>${fmtTime(item.timestamp)}</span>
          </div>
        `;
      }
      $('phoneList').appendChild(card);
    });
  }
}

async function pollState(force) {
  if (document.hidden && !force) return;
  try {
    const url = force ? '/api/state' : ('/api/state?rev=' + lastRev);
    const res = await fetch(url, { cache: 'no-store' });
    if (!res.ok) throw new Error('HTTP ' + res.status);
    const data = await res.json();
    $('statusDot').classList.remove('offline');
    if (data.deviceName) $('deviceBadge').textContent = data.deviceName;
    if (!data.unchanged) {
      lastRev = data.revision;
      renderLists(data.items || []);
    }
  } catch (e) {
    $('statusDot').classList.add('offline');
    $('deviceBadge').textContent = '连接已断开';
  }
}

function uploadSingleFile(file, idx, totalCount) {
  return new Promise((resolve, reject) => {
    const xhr = new XMLHttpRequest();
    currentXHR = xhr;
    const startTs = Date.now();
    $('progressBox').style.display = 'block';
    const prefix = totalCount > 1 ? `(${idx + 1}/${totalCount}) ` : '';
    $('progressName').textContent = prefix + file.name;
    $('progressPct').textContent = '0%';
    $('progressFill').style.width = '0%';
    $('progressDetail').textContent = '0 B / ' + fmtSize(file.size);

    xhr.upload.onprogress = (e) => {
      if (!e.lengthComputable) return;
      const pct = Math.min(100, Math.round((e.loaded / e.total) * 100));
      const elapsed = Math.max(0.1, (Date.now() - startTs) / 1000);
      const speed = fmtSize(e.loaded / elapsed) + '/s';
      $('progressPct').textContent = pct + '%';
      $('progressFill').style.width = pct + '%';
      $('progressDetail').textContent = `${fmtSize(e.loaded)} / ${fmtSize(e.total)} · ${speed}`;
    };

    xhr.onload = () => {
      currentXHR = null;
      if (xhr.status >= 200 && xhr.status < 300) {
        resolve();
      } else {
        reject(new Error('HTTP ' + xhr.status));
      }
    };
    xhr.onerror = () => { currentXHR = null; reject(new Error('网络错误')); };
    xhr.onabort = () => { currentXHR = null; reject(new Error('已取消')); };

    xhr.open('POST', '/api/upload?name=' + encodeURIComponent(file.name), true);
    xhr.setRequestHeader('Content-Type', 'application/octet-stream');
    xhr.send(file);
  });
}

$('fileInput').addEventListener('change', async (e) => {
  const files = Array.from(e.target.files || []);
  e.target.value = '';
  if (!files.length) return;
  uploadCancelled = false;
  let successCount = 0;
  for (let i = 0; i < files.length; i++) {
    if (uploadCancelled) break;
    try {
      await uploadSingleFile(files[i], i, files.length);
      successCount++;
      pollState(true);
    } catch (err) {
      if (uploadCancelled) {
        showToast('已取消上传');
      } else {
        showToast('上传失败：' + err.message);
      }
      break;
    }
  }
  $('progressBox').style.display = 'none';
  if (successCount > 0 && !uploadCancelled) {
    showToast(`已传送 ${successCount} 个文件到 Mac`);
    pollState(true);
  }
});

$('cancelBtn').addEventListener('click', () => {
  uploadCancelled = true;
  if (currentXHR) currentXHR.abort();
});

$('sendTextBtn').addEventListener('click', async () => {
  const txt = $('textInput').value.trim();
  if (!txt) { showToast('请先输入文字或链接'); return; }
  $('sendTextBtn').disabled = true;
  try {
    const res = await fetch('/api/text', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json; charset=utf-8' },
      body: JSON.stringify({ text: txt })
    });
    if (!res.ok) throw new Error('HTTP ' + res.status);
    $('textInput').value = '';
    showToast('已发送文字到 Mac');
    pollState(true);
  } catch (err) {
    showToast('发送失败：' + err.message);
  } finally {
    $('sendTextBtn').disabled = false;
  }
});

document.addEventListener('visibilitychange', () => {
  if (!document.hidden) pollState(true);
});

pollState(true);
setInterval(() => pollState(false), 1200);
</script>
</body>
</html>
"""
}
