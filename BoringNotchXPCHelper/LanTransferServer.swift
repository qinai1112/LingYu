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

    struct WebItem: Codable {
        let id: String
        let kind: String
        let title: String
        let fileSize: Int64
        let text: String?
        let timestamp: Double
        let isImage: Bool
    }

    struct WebStatePayload: Codable {
        let unchanged: Bool
        let revision: Int
        let deviceName: String
        let items: [WebItem]?
    }

    let stateLock = NSLock()
    let networkQueue = DispatchQueue(label: "theboringteam.boringnotch.lantransfer.net", qos: .userInitiated, attributes: .concurrent)
    let ioQueue = DispatchQueue(label: "theboringteam.boringnotch.lantransfer.io", qos: .userInitiated, attributes: .concurrent)

    var listener: NWListener?
    var pathMonitor: NWPathMonitor?
    var activeConnections: [ObjectIdentifier: NWConnection] = [:]
    var activeOutgoingFDs: Set<Int32> = []
    var outgoingCancelled: Bool = false
    var isRunning: Bool = false
    var currentIP: String = ""
    var currentPort: Int = 0
    var sessionToken: String = ""
    var onlyPairedPeers: Bool = false
    var selfKvmPeerId: String = ""
    var trustedPeerSecrets: [String: String] = [:]
    var revision: Int = 0
    var items: [TransferItem] = []
    var activeTransfers: [String: ActiveTransfer] = [:]
    var cachedDeviceName: String = ""

    static let maxHistoryItems = 60
    static let maxConcurrentConnections = 16
    static let headerMaxBytes = 32_768
    static let chunkSize = 524_288 // 512 KB high-speed LAN streaming chunks
    static let maxTextPayloadBytes = 2 * 1024 * 1024 // 2 MB text cap
    static let safePreviewExtensions: Set<String> = ["png", "jpg", "jpeg", "webp", "gif"]
    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "heif", "webp", "gif", "bmp", "tiff", "tif"]

    var historyFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("boringNotch/transfer_history.json")
    }

    let saveQueue = DispatchQueue(label: "theboringteam.boringnotch.lantransfer.save", qos: .utility)

    private init() {
        let name = Host.current().localizedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        cachedDeviceName = name.isEmpty ? "Mac" : name
        loadHistoryFromDisk()
    }

    func loadHistoryFromDisk() {
        guard let data = try? Data(contentsOf: historyFileURL),
              let decoded = try? JSONDecoder().decode([TransferItem].self, from: data) else {
            return
        }
        stateLock.lock()
        items = Array(decoded.prefix(Self.maxHistoryItems))
        stateLock.unlock()
    }

    func persistHistorySnapshot(_ snapshot: [TransferItem]) {
        let url = historyFileURL
        saveQueue.async {
            let dir = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    static func randomTokenHex(bytes: Int = 12) -> String {
        var raw = [UInt8](repeating: 0, count: bytes)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes, &raw)
        return raw.map { String(format: "%02x", $0) }.joined()
    }

    static func hmacHex(secret: String, message: String) -> String {
        let key = SymmetricKey(data: Data(secret.utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: key)
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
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

    func cleanupOrphanedPartFiles(in dir: URL) {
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

    func tryStartListener(on portValue: UInt16) -> (listener: NWListener?, boundPort: UInt16?, error: String?) {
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

    func handleListenerUnexpectedFailure(_ failedListener: NWListener) {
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

    func zipDirectoryIfNeeded(_ path: String) -> (filePath: String, displayName: String, isTempZip: Bool)? {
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

    func buildPeerAuthHeaders(targetBaseURL: String) -> [(String, String)] {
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

}
