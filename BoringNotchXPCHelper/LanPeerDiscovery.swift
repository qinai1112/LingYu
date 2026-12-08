//
//  LanPeerDiscovery.swift
//  BoringNotchXPCHelper
//
//  Lightweight POSIX UDP discovery on port 18766 implementing BORING_NOTCH_PEER_V1.
//  - Runs strictly while LanTransferServer is active (zero open sockets / zero timers when OFF).
//  - Filters out proxy TUN / virtual interfaces (utun / awdl / bridge / 198.18.x.x).
//  - Automatically discovers nearby Windows & macOS Boring Notch peers for zero-QR direct transfer.
//

import Darwin
import Foundation

final class LanPeerDiscovery {
    static let shared = LanPeerDiscovery()

    static let discoveryPort: UInt16 = 18766
    private static let magic = "BORING_NOTCH_PEER_V1"
    private static let peerTimeoutSeconds: TimeInterval = 9.0

    struct Peer: Codable, Equatable {
        let peerId: String
        let deviceName: String
        let platform: String
        let ip: String
        let port: Int
        let lastSeen: Double
    }

    private struct BeaconPacket: Codable {
        let magic: String
        let type: String
        let peerId: String
        let deviceName: String
        let platform: String
        let ip: String
        let port: Int
        let timestamp: Double
    }

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "theboringteam.boringnotch.lanpeer.udp", qos: .utility)

    private var socketFD: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var heartbeatTimer: DispatchSourceTimer?
    private var isRunning = false
    private var localIP = ""
    private var httpPort = 0
    private var peers: [String: Peer] = [:]

    private var selfPeerId: String

    private init() {
        let key = "theboringteam.boringnotch.lanPeerId"
        if let saved = UserDefaults.standard.string(forKey: key), !saved.isEmpty {
            selfPeerId = saved
        } else {
            let fresh = UUID().uuidString
            UserDefaults.standard.set(fresh, forKey: key)
            selfPeerId = fresh
        }
    }

    var localPeerId: String {
        lock.lock()
        defer { lock.unlock() }
        return selfPeerId
    }

    func updatePeerId(_ newPeerId: String) {
        let trimmed = newPeerId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lock.lock()
        let changed = (self.selfPeerId != trimmed)
        self.selfPeerId = trimmed
        self.peers.removeValue(forKey: trimmed)
        let running = self.isRunning
        lock.unlock()
        if changed {
            UserDefaults.standard.set(trimmed, forKey: "theboringteam.boringnotch.lanPeerId")
            if running {
                probeNow()
            }
        }
    }

    var localDeviceName: String {
        let name = Host.current().localizedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? "Mac" : name
    }

    func start(localIP: String, httpPort: Int) {
        stop()

        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))

        // Non-blocking socket for DispatchSourceRead
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        var bindAddr = sockaddr_in()
        bindAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        bindAddr.sin_family = sa_family_t(AF_INET)
        bindAddr.sin_port = Self.discoveryPort.bigEndian
        bindAddr.sin_addr = in_addr(s_addr: INADDR_ANY)

        let bindOk = withUnsafePointer(to: &bindAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.bind(fd, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }

        let readSrc = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        readSrc.setEventHandler { [weak self] in
            self?.drainIncomingPackets()
        }
        readSrc.setCancelHandler {
            Darwin.close(fd)
        }

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 2.5, repeating: 2.5, leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            self?.sendBeacon(type: "announce")
            self?.pruneExpiredPeers()
        }

        lock.lock()
        self.socketFD = fd
        self.localIP = localIP
        self.httpPort = httpPort
        self.isRunning = true
        self.readSource = bindOk ? readSrc : nil
        self.heartbeatTimer = timer
        lock.unlock()

        if bindOk {
            readSrc.resume()
        } else {
            // Do not close fd inside cancel handler for send-only fallback
            readSrc.setCancelHandler {}
            readSrc.cancel()
        }
        timer.resume()

        queue.async { [weak self] in
            self?.sendBeacon(type: "probe")
            self?.sendBeacon(type: "announce")
        }
    }

    func updateLocalIP(_ newIP: String) {
        guard !newIP.isEmpty else { return }
        lock.lock()
        let changed = (self.localIP != newIP)
        self.localIP = newIP
        let running = self.isRunning
        lock.unlock()
        if changed && running {
            probeNow()
        }
    }

    func probeNow() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.sendBeacon(type: "probe")
            self.sendBeacon(type: "announce")
        }
    }

    func stop() {
        lock.lock()
        let wasRunning = isRunning
        let fd = socketFD
        let rSrc = readSource
        let hTimer = heartbeatTimer
        isRunning = false
        socketFD = -1
        readSource = nil
        heartbeatTimer = nil
        peers.removeAll()
        lock.unlock()

        hTimer?.cancel()
        queue.async { [weak self] in
            if wasRunning && fd >= 0 {
                self?.sendBeaconOnFD(fd, type: "bye")
            }
            if let rSrc {
                // readSrc cancel handler closes fd safely after libdispatch unregisters it
                rSrc.cancel()
            } else if fd >= 0 {
                Darwin.close(fd)
            }
        }
    }

    func currentPeers() -> [Peer] {
        pruneExpiredPeers()
        lock.lock()
        let list = Array(peers.values).sorted { $0.deviceName.localizedCaseInsensitiveCompare($1.deviceName) == .orderedAscending }
        lock.unlock()
        return list
    }

    // MARK: - Packet Send / Receive

    private func sendBeacon(type: String) {
        lock.lock()
        let fd = socketFD
        let running = isRunning
        lock.unlock()
        guard running, fd >= 0 else { return }
        sendBeaconOnFD(fd, type: type)
    }

    private func sendBeaconOnFD(_ fd: Int32, type: String) {
        lock.lock()
        let ip = localIP
        let port = httpPort
        let peerId = selfPeerId
        lock.unlock()
        guard port > 0 else { return }

        let packet = BeaconPacket(
            magic: Self.magic,
            type: type,
            peerId: peerId,
            deviceName: localDeviceName,
            platform: "macOS",
            ip: ip,
            port: port,
            timestamp: Date().timeIntervalSince1970
        )

        guard let data = try? JSONEncoder().encode(packet) else { return }
        // Bind strictly to physical LAN interface (en0/en1) so VPN/Shadowrocket utun NEVER swallows UDP 18766 broadcasts!
        if let bestIf = LanTransferServer.shared.detectBestLANInterface() {
            var ifIdx = if_nametoindex(bestIf.ifName)
            if ifIdx > 0 {
                setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &ifIdx, socklen_t(MemoryLayout<UInt32>.size))
            }
        }
        var targets = computeBroadcastAddresses()
        lock.lock()
        for existing in peers.values where !existing.ip.isEmpty {
            if !targets.contains(existing.ip) {
                targets.append(existing.ip)
            }
        }
        lock.unlock()

        data.withUnsafeBytes { rawBuf in
            guard let basePtr = rawBuf.baseAddress else { return }
            for bcastIP in targets {
                var dest = sockaddr_in()
                dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                dest.sin_family = sa_family_t(AF_INET)
                dest.sin_port = Self.discoveryPort.bigEndian
                if inet_pton(AF_INET, bcastIP, &dest.sin_addr) != 1 { continue }

                withUnsafePointer(to: &dest) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                        _ = Darwin.sendto(fd, basePtr, data.count, 0, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }
    }

    private func drainIncomingPackets() {
        lock.lock()
        let fd = socketFD
        let running = isRunning
        lock.unlock()
        guard running, fd >= 0 else { return }

        var buffer = [UInt8](repeating: 0, count: 2048)
        while true {
            var senderAddr = sockaddr_in()
            var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let bytesRead = withUnsafeMutablePointer(to: &senderAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    Darwin.recvfrom(fd, &buffer, buffer.count, 0, saPtr, &addrLen)
                }
            }
            if bytesRead <= 0 {
                break
            }

            var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var addrCopy = senderAddr.sin_addr
            let remoteIP = inet_ntop(AF_INET, &addrCopy, &ipBuf, socklen_t(INET_ADDRSTRLEN)) != nil
                ? String(cString: ipBuf)
                : ""

            let data = Data(buffer.prefix(bytesRead))
            handleIncomingData(data, remoteIP: remoteIP)
        }
    }

    private func isRFC1918LAN(_ ip: String) -> Bool {
        if ip.hasPrefix("192.168.") || ip.hasPrefix("10.") { return true }
        if ip.hasPrefix("172.") {
            let parts = ip.split(separator: ".")
            if parts.count == 4, let second = Int(parts[1]), (16...31).contains(second) {
                return true
            }
        }
        return false
    }

    private func handleIncomingData(_ data: Data, remoteIP: String) {
        guard let pkt = try? JSONDecoder().decode(BeaconPacket.self, from: data),
              pkt.magic == Self.magic,
              !pkt.peerId.isEmpty,
              pkt.peerId != localPeerId else {
            return
        }

        // Always trust the real UDP source IP (prevents LAN spoofing & SSRF via forged pkt.ip)
        guard !remoteIP.isEmpty, remoteIP != "0.0.0.0", isRFC1918LAN(remoteIP) else { return }

        if pkt.type == "bye" {
            lock.lock()
            if let existing = peers[pkt.peerId], existing.ip == remoteIP {
                peers.removeValue(forKey: pkt.peerId)
            }
            lock.unlock()
            return
        }

        if pkt.type == "probe" {
            sendBeacon(type: "announce")
        }

        guard pkt.port > 0, pkt.port <= 65535 else { return }

        let peer = Peer(
            peerId: pkt.peerId,
            deviceName: pkt.deviceName.isEmpty ? "灵屿设备" : pkt.deviceName,
            platform: pkt.platform.isEmpty ? "Windows" : pkt.platform,
            ip: remoteIP,
            port: pkt.port,
            lastSeen: Date().timeIntervalSince1970
        )

        lock.lock()
        // Deduplicate stale peerId entries sharing the exact same (ip, port)
        peers = peers.filter { $0.key == pkt.peerId || !($0.value.ip == remoteIP && $0.value.port == pkt.port) }
        peers[pkt.peerId] = peer
        lock.unlock()
    }

    private func pruneExpiredPeers() {
        let cutoff = Date().timeIntervalSince1970 - Self.peerTimeoutSeconds
        lock.lock()
        peers = peers.filter { $0.value.lastSeen >= cutoff }
        lock.unlock()
    }

    private func computeBroadcastAddresses() -> [String] {
        var result: [String] = []
        var seen = Set<String>()

        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifaddr) == 0, let first = ifaddr {
            defer { freeifaddrs(ifaddr) }
            let excludedPrefixes = ["lo", "utun", "awdl", "llw", "bridge", "ap", "gif", "stf", "anpi", "ipsec", "ppp", "vmnet", "vmenet"]

            var ptr: UnsafeMutablePointer<ifaddrs>? = first
            while let current = ptr {
                defer { ptr = current.pointee.ifa_next }

                let flags = Int32(current.pointee.ifa_flags)
                guard (flags & IFF_UP) != 0,
                      (flags & IFF_RUNNING) != 0,
                      (flags & IFF_LOOPBACK) == 0,
                      let addr = current.pointee.ifa_addr,
                      addr.pointee.sa_family == UInt8(AF_INET),
                      let mask = current.pointee.ifa_netmask else {
                    continue
                }

                let ifName = String(cString: current.pointee.ifa_name)
                if excludedPrefixes.contains(where: { ifName.hasPrefix($0) }) { continue }

                let ipIn = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                let maskIn = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }

                var ipStrBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                var ipCopy = ipIn
                if inet_ntop(AF_INET, &ipCopy, &ipStrBuf, socklen_t(INET_ADDRSTRLEN)) != nil {
                    let ipStr = String(cString: ipStrBuf)
                    if ipStr.hasPrefix("127.") || ipStr.hasPrefix("169.254.") || ipStr.hasPrefix("198.18.") || ipStr.hasPrefix("198.19.") {
                        continue
                    }
                }

                var bcast = in_addr(s_addr: ipIn.s_addr | ~maskIn.s_addr)
                var bcastBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                if inet_ntop(AF_INET, &bcast, &bcastBuf, socklen_t(INET_ADDRSTRLEN)) != nil {
                    let bcastStr = String(cString: bcastBuf)
                    if seen.insert(bcastStr).inserted {
                        result.append(bcastStr)
                    }
                }
            }
        }

        if seen.insert("255.255.255.255").inserted {
            result.append("255.255.255.255")
        }
        return result
    }
}
