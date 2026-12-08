//
//  KvmManager.swift
//  boringNotch
//
//  LingYu Cross-Device Software KVM Engine (LINGYU_KVM_V1):
//  - Symmetric macOS <-> Windows LAN keyboard & mouse sharing.
//  - Wi-Fi jitter-proof dual transport:
//      * UDP 18769 (WMM VO high-priority queue, DSCP EF): real-time relative mouse motion (zero HOL blocking)
//      * TCP 18768 (TCP_NODELAY, IP_BOUND_IF physical LAN): authenticated control, keys, clicks, scroll, clipboard
//      * UDP 18767: lightweight always-ready peer discovery beacon (works even at Windows Lock Screen)
//  - Zero accidental input on host: CGEventTap swallows all local input & hides cursor while controlling peer.
//  - Display input linkage: switching DDC input source automatically hands off / reclaims keyboard & mouse,
//    supports silent reconnect while Windows boots into Lock Screen, and auto-reclaims on Windows shutdown.
//  - Emergency escape hatch: triple-press Esc within 900ms always restores local control immediately.
//

import AppKit
import ApplicationServices
import Combine
import CryptoKit
import Darwin
import Defaults
import Foundation

// MARK: - Models

struct KvmDiscoveredPeer: Identifiable, Equatable, Codable {
    var id: String { peerId }
    let peerId: String
    var deviceName: String
    var platform: String
    var ip: String
    var tcpPort: Int
    var udpPort: Int
    var lockScreenCapable: Bool
    var lastSeen: Double
}

struct KvmTrustedPeer: Codable, Equatable, Identifiable {
    var id: String { peerId }
    let peerId: String
    var deviceName: String
    var platform: String
    var lastIP: String
    var tcpPort: Int
    var udpPort: Int
    var secret: String
}

struct KvmPendingPairPrompt: Identifiable, Equatable {
    let id = UUID()
    let peerId: String
    let deviceName: String
    let platform: String
    let pin: String
    let secret: String
}

enum KvmControlPhase: Equatable {
    case idle
    case waitingBoot(peerName: String)       // Switched display; silently reconnecting while remote PC boots
    case controlling(peerId: String, peerName: String)
    case controlledBy(peerId: String, peerName: String)
}

// MARK: - USB HID Page 0x07 <-> macOS Virtual KeyCode Mapping

private enum KvmHidMap {
    static let syntheticEventTag: Int64 = 0x4C59_4B56 // "LYKV"

    // macOS CGKeyCode -> USB HID Usage ID (Page 0x07)
    static let macToHid: [UInt16: UInt16] = [
        0x00: 0x04, // A
        0x0B: 0x05, // B
        0x08: 0x06, // C
        0x02: 0x07, // D
        0x0E: 0x08, // E
        0x03: 0x09, // F
        0x05: 0x0A, // G
        0x04: 0x0B, // H
        0x22: 0x0C, // I
        0x26: 0x0D, // J
        0x28: 0x0E, // K
        0x25: 0x0F, // L
        0x2E: 0x10, // M
        0x2D: 0x11, // N
        0x1F: 0x12, // O
        0x23: 0x13, // P
        0x0C: 0x14, // Q
        0x0F: 0x15, // R
        0x01: 0x16, // S
        0x11: 0x17, // T
        0x20: 0x18, // U
        0x09: 0x19, // V
        0x0D: 0x1A, // W
        0x07: 0x1B, // X
        0x10: 0x1C, // Y
        0x06: 0x1D, // Z

        0x12: 0x1E, // 1
        0x13: 0x1F, // 2
        0x14: 0x20, // 3
        0x15: 0x21, // 4
        0x17: 0x22, // 5
        0x16: 0x23, // 6
        0x1A: 0x24, // 7
        0x1C: 0x25, // 8
        0x19: 0x26, // 9
        0x1D: 0x27, // 0

        0x24: 0x28, // Return
        0x35: 0x29, // Escape
        0x33: 0x2A, // Backspace
        0x30: 0x2B, // Tab
        0x31: 0x2C, // Space
        0x1B: 0x2D, // -
        0x18: 0x2E, // =
        0x21: 0x2F, // [
        0x1E: 0x30, // ]
        0x2A: 0x31, // \
        0x29: 0x33, // ;
        0x27: 0x34, // '
        0x32: 0x35, // `
        0x2B: 0x36, // ,
        0x2F: 0x37, // .
        0x2C: 0x38, // /
        0x39: 0x39, // CapsLock

        0x7A: 0x3A, // F1
        0x78: 0x3B, // F2
        0x63: 0x3C, // F3
        0x76: 0x3D, // F4
        0x60: 0x3E, // F5
        0x61: 0x3F, // F6
        0x62: 0x40, // F7
        0x64: 0x41, // F8
        0x65: 0x42, // F9
        0x6D: 0x43, // F10
        0x67: 0x44, // F11
        0x6F: 0x45, // F12

        0x72: 0x49, // Insert / Help
        0x73: 0x4A, // Home
        0x74: 0x4B, // PageUp
        0x75: 0x4C, // Forward Delete
        0x77: 0x4D, // End
        0x79: 0x4E, // PageDown
        0x7C: 0x4F, // Right Arrow
        0x7B: 0x50, // Left Arrow
        0x7D: 0x51, // Down Arrow
        0x7E: 0x52, // Up Arrow

        // Numpad
        0x47: 0x53, // NumLock / Clear
        0x4B: 0x54, // KP /
        0x43: 0x55, // KP *
        0x4E: 0x56, // KP -
        0x45: 0x57, // KP +
        0x4C: 0x58, // KP Enter
        0x53: 0x59, // KP 1
        0x54: 0x5A, // KP 2
        0x55: 0x5B, // KP 3
        0x56: 0x5C, // KP 4
        0x57: 0x5D, // KP 5
        0x58: 0x5E, // KP 6
        0x59: 0x5F, // KP 7
        0x5B: 0x60, // KP 8
        0x5C: 0x61, // KP 9
        0x52: 0x62, // KP 0
        0x41: 0x63, // KP .

        // Modifiers
        0x3B: 0xE0, // Left Control
        0x38: 0xE1, // Left Shift
        0x3A: 0xE2, // Left Option / Alt
        0x37: 0xE3, // Left Command / GUI
        0x3E: 0xE4, // Right Control
        0x3C: 0xE5, // Right Shift
        0x3D: 0xE6, // Right Option / Alt
        0x36: 0xE7  // Right Command / GUI
    ]

    static let hidToMac: [UInt16: UInt16] = {
        var map: [UInt16: UInt16] = [:]
        for (mac, hid) in macToHid {
            map[hid] = mac
        }
        return map
    }()

    static func remapHidCrossPlatform(_ hid: UInt16, mapCmdToCtrl: Bool) -> UInt16 {
        guard mapCmdToCtrl else { return hid }
        switch hid {
        case 0xE3: return 0xE0 // LGui <-> LCtrl
        case 0xE0: return 0xE3 // LCtrl <-> LGui
        case 0xE7: return 0xE4 // RGui <-> RCtrl
        case 0xE4: return 0xE7 // RCtrl <-> RGui
        default: return hid
        }
    }
}

// MARK: - Protocol Constants

private enum KvmWire {
    static let discoveryPort: UInt16 = 18767
    static let tcpPort: UInt16 = 18768
    static let udpPort: UInt16 = 18769
    static let magic = "LINGYU_KVM_V1"

    static let msgChallenge: UInt8 = 0x02
    static let msgAuth: UInt8 = 0x03
    static let msgPairRequest: UInt8 = 0x04
    static let msgAuthResult: UInt8 = 0x05
    static let msgEnterControl: UInt8 = 0x10
    static let msgLeaveControl: UInt8 = 0x11
    static let msgReleaseRequest: UInt8 = 0x12
    static let msgMouseButton: UInt8 = 0x20
    static let msgMouseWheel: UInt8 = 0x21
    static let msgKeyEvent: UInt8 = 0x22
    static let msgMouseMoveRelTcp: UInt8 = 0x23
    static let msgMouseMoveAbsTcp: UInt8 = 0x24
    static let msgClipboardText: UInt8 = 0x30
    static let msgPing: UInt8 = 0x40
    static let msgPong: UInt8 = 0x41

    static func hmacHex(secret: String, message: String) -> String {
        let key = SymmetricKey(data: Data(secret.utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: key)
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    static func sha256Hex(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func randomHex(bytes: Int) -> String {
        var raw = [UInt8](repeating: 0, count: bytes)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes, &raw)
        return raw.map { String(format: "%02x", $0) }.joined()
    }

    static func hexToBytes(_ hex: String) -> [UInt8] {
        let chars = Array(hex)
        var out: [UInt8] = []
        out.reserveCapacity(chars.count / 2)
        var i = 0
        while i + 1 < chars.count {
            if let b = UInt8(String(chars[i...i + 1]), radix: 16) {
                out.append(b)
            }
            i += 2
        }
        return out
    }
}

// MARK: - Low-level Socket & Input Engine (Thread-Safe, Zero Main-Thread Blocking)

private final class KvmNetworkAndInputEngine: @unchecked Sendable {
    private let lock = NSLock()
    private let netQueue = DispatchQueue(label: "lingyu.kvm.net", qos: .userInteractive, attributes: .concurrent)
    private let hostTcpSendQueue = DispatchQueue(label: "lingyu.kvm.tcp.send", qos: .userInteractive)
    private let discoveryQueue = DispatchQueue(label: "lingyu.kvm.discovery", qos: .utility)

    let selfPeerId: String
    var localDeviceName: String {
        let name = Host.current().localizedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? "Mac" : name
    }

    // State callbacks -> MainActor
    var onPeersUpdated: (([KvmDiscoveredPeer]) -> Void)?
    var onPhaseChanged: ((KvmControlPhase) -> Void)?
    var onToast: ((String) -> Void)?
    var onPairingRequested: ((KvmPendingPairPrompt, @escaping (Bool) -> Void) -> Void)?
    var onPeerTrusted: ((KvmTrustedPeer) -> Void)?
    var onRemoteClipboardText: ((String) -> Void)?
    var onSwitchDisplayRequested: ((Int) -> Void)?
    var onAccessibilityRequired: (() -> Void)?

    // Settings snapshot (updated from MainActor)
    private var trustedPeers: [String: KvmTrustedPeer] = [:]
    private var mapCmdToCtrl: Bool = true
    private var invertScroll: Bool = true
    private var syncClipboard: Bool = true
    private var linkDisplaySwitch: Bool = true
    private var localInputSourceVcp: Int = 0x11
    private var remoteInputSourceVcp: Int = 0x0F

    // Discovery
    private var running = false
    private var discoveryFD: Int32 = -1
    private var discoveryReadSrc: DispatchSourceRead?
    private var discoveryTimer: DispatchSourceTimer?
    private var discoveredPeers: [String: KvmDiscoveredPeer] = [:]

    // Server (Client / Receiver role: remote peer controlling THIS Mac)
    private var tcpListenFD: Int32 = -1
    private var udpRecvFD: Int32 = -1
    private var incomingTcpFD: Int32 = -1
    private var incomingPeerId: String = ""
    private var incomingPeerName: String = ""
    private var incomingPeerPlatform: String = ""
    private var incomingSessionPrefix: [UInt8] = []
    private var incomingUdpSeq: UInt32 = 0
    private var incomingMapCmdToCtrl: Bool = true
    private var incomingInvertScroll: Bool = true
    private var injectedCursorPos: CGPoint = .zero
    private var injectedButtonMask: UInt32 = 0
    private var injectedModifierFlags: CGEventFlags = []
    private var injectedHeldHidKeys: Set<UInt16> = []
    private var injectEventSource: CGEventSource?
    private var lastClickTime: CFAbsoluteTime = 0
    private var lastClickPos: CGPoint = .zero
    private var lastClickButton: UInt8 = 255
    private var lastClickCount: Int64 = 1

    // Outgoing (Host / Controller role: THIS Mac controlling remote peer)
    private var isHostActive = false
    private var hostTargetPeerId: String = ""
    private var hostTargetPeerName: String = ""
    private var hostTargetPlatform: String = "Windows"
    private var hostTargetIP: String = ""
    private var hostTargetTcpPort: Int = Int(KvmWire.tcpPort)
    private var hostTargetUdpPort: Int = Int(KvmWire.udpPort)
    private var hostTcpFD: Int32 = -1
    private var hostUdpFD: Int32 = -1
    private var hostSessionPrefix: [UInt8] = []
    private var hostUdpSeq: UInt32 = 0
    private var hostNormX: Float = 0.5
    private var hostNormY: Float = 0.5
    private var hostScreenW: Float = 1920.0
    private var hostScreenH: Float = 1080.0
    private var hostMouseDirty: Bool = false
    private var hostUdpFlushTimer: DispatchSourceTimer?
    private var hostHeartbeatTimer: DispatchSourceTimer?
    private var hostReconnectGeneration: Int = 0
    private var hostLastPongTime: CFAbsoluteTime = 0
    private var hostConnected: Bool = false

    // CGEventTap (runs on dedicated thread only while Host is active)
    private var eventTap: CFMachPort?
    private var tapRunLoop: CFRunLoop?
    private var tapThread: Thread?
    private var lastModifierFlagsRaw: UInt64 = 0
    private var recentEscTimes: [CFAbsoluteTime] = []
    private var cursorHiddenByKvm = false

    init(peerId: String) {
        self.selfPeerId = peerId
        let src = CGEventSource(stateID: .hidSystemState)
        src?.localEventsSuppressionInterval = 0.0
        self.injectEventSource = src
    }

    func updateConfig(trusted: [String: KvmTrustedPeer], mapCmd: Bool, invert: Bool, clipSync: Bool, linkDisplay: Bool, localInputVcp: Int, remoteInputVcp: Int) {
        lock.lock()
        trustedPeers = trusted
        mapCmdToCtrl = mapCmd
        invertScroll = invert
        syncClipboard = clipSync
        linkDisplaySwitch = linkDisplay
        localInputSourceVcp = localInputVcp
        remoteInputSourceVcp = remoteInputVcp
        lock.unlock()
    }

    // MARK: - Lifecycle

    func start() {
        lock.lock()
        if running {
            lock.unlock()
            return
        }
        running = true
        lock.unlock()

        startDiscovery()
        startTcpServer()
        startUdpMouseReceiver()
    }

    func stopSynchronously() {
        stopHostControl(sendLeave: true, switchBackVcp: nil)

        lock.lock()
        let wasRunning = running
        running = false
        let dFD = discoveryFD; discoveryFD = -1
        let dSrc = discoveryReadSrc; discoveryReadSrc = nil
        let dTmr = discoveryTimer; discoveryTimer = nil
        let tFD = tcpListenFD; tcpListenFD = -1
        let uFD = udpRecvFD; udpRecvFD = -1
        let inFD = incomingTcpFD; incomingTcpFD = -1
        incomingPeerId = ""
        incomingPeerName = ""
        incomingSessionPrefix = []
        lock.unlock()

        if wasRunning && dFD >= 0 {
            sendDiscoveryBeacon(fd: dFD, type: "bye")
        }
        dTmr?.cancel()
        dSrc?.cancel()
        if dFD >= 0 { Darwin.close(dFD) }
        if tFD >= 0 { Darwin.close(tFD) }
        if uFD >= 0 { Darwin.close(uFD) }
        if inFD >= 0 { Darwin.close(inFD) }

        releaseAllInjectedInputs()
    }

    func probePeersNow() {
        discoveryQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let fd = self.discoveryFD
            self.lock.unlock()
            if fd >= 0 {
                self.sendDiscoveryBeacon(fd: fd, type: "probe")
                self.sendDiscoveryBeacon(fd: fd, type: "announce")
            }
        }
    }

    // MARK: - Physical LAN Detection

    private func detectBestLANInterface() -> (ip: String, ifName: String, broadcast: String)? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var best: (ip: String, ifName: String, broadcast: String, score: Int)?
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        let excluded = ["lo", "utun", "awdl", "llw", "bridge", "ap", "gif", "stf", "anpi", "ipsec", "ppp", "vmnet", "vmenet"]

        while let cur = ptr {
            defer { ptr = cur.pointee.ifa_next }
            let flags = Int32(cur.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_RUNNING) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            guard let addr = cur.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let ifName = String(cString: cur.pointee.ifa_name)
            if excluded.contains(where: { ifName.hasPrefix($0) }) { continue }

            var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostBuf, socklen_t(hostBuf.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: hostBuf)
            if ip.hasPrefix("127.") || ip.hasPrefix("169.254.") || ip.hasPrefix("198.18.") || ip.hasPrefix("198.19.") { continue }

            var bcast = "255.255.255.255"
            if (flags & IFF_BROADCAST) != 0, let dst = cur.pointee.ifa_dstaddr, dst.pointee.sa_family == UInt8(AF_INET) {
                var bBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(dst, socklen_t(dst.pointee.sa_len), &bBuf, socklen_t(bBuf.count), nil, 0, NI_NUMERICHOST) == 0 {
                    bcast = String(cString: bBuf)
                }
            }

            var score = ifName == "en0" ? 110 : (ifName == "en1" ? 100 : (ifName.hasPrefix("en") ? 80 : 30))
            if ip.hasPrefix("192.168.") || ip.hasPrefix("10.") { score += 10 }
            if best == nil || score > best!.score {
                best = (ip, ifName, bcast, score)
            }
        }
        return best.map { ($0.ip, $0.ifName, $0.broadcast) }
    }

    private func isRFC1918(_ ip: String) -> Bool {
        ip.hasPrefix("192.168.") || ip.hasPrefix("10.") || ip.hasPrefix("172.")
    }

    private func bindSocketToPhysicalLAN(_ fd: Int32, targetIP: String) {
        guard isRFC1918(targetIP), let info = detectBestLANInterface() else { return }
        var ifIdx = if_nametoindex(info.ifName)
        if ifIdx > 0 {
            setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &ifIdx, socklen_t(MemoryLayout<UInt32>.size))
        }
    }

    // MARK: - UDP Discovery (Port 18767)

    private struct DiscoveryPacket: Codable {
        let magic: String
        let type: String
        let peerId: String
        let deviceName: String
        let platform: String
        let ip: String
        let tcpPort: Int
        let udpPort: Int
        let lockScreenCapable: Bool
    }

    private func startDiscovery() {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }

        var bindAddr = sockaddr_in()
        bindAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        bindAddr.sin_family = sa_family_t(AF_INET)
        bindAddr.sin_port = KvmWire.discoveryPort.bigEndian
        bindAddr.sin_addr = in_addr(s_addr: INADDR_ANY)

        let bindOk = withUnsafePointer(to: &bindAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }

        let readSrc = DispatchSource.makeReadSource(fileDescriptor: fd, queue: discoveryQueue)
        readSrc.setEventHandler { [weak self] in
            self?.drainDiscoveryPackets()
        }

        let timer = DispatchSource.makeTimerSource(queue: discoveryQueue)
        timer.schedule(deadline: .now() + 2.8, repeating: 3.0, leeway: .milliseconds(300))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let curFD = self.discoveryFD
            self.lock.unlock()
            if curFD >= 0 {
                self.sendDiscoveryBeacon(fd: curFD, type: "announce")
                self.pruneExpiredPeers()
            }
        }

        lock.lock()
        discoveryFD = fd
        discoveryReadSrc = bindOk ? readSrc : nil
        discoveryTimer = timer
        lock.unlock()

        if bindOk { readSrc.resume() } else { readSrc.cancel() }
        timer.resume()

        discoveryQueue.async { [weak self] in
            self?.sendDiscoveryBeacon(fd: fd, type: "probe")
            self?.sendDiscoveryBeacon(fd: fd, type: "announce")
        }
    }

    private func sendDiscoveryBeacon(fd: Int32, type: String) {
        guard let lan = detectBestLANInterface() else { return }
        let pkt = DiscoveryPacket(
            magic: KvmWire.magic,
            type: type,
            peerId: selfPeerId,
            deviceName: localDeviceName,
            platform: "macOS",
            ip: lan.ip,
            tcpPort: Int(KvmWire.tcpPort),
            udpPort: Int(KvmWire.udpPort),
            lockScreenCapable: false
        )
        guard let data = try? JSONEncoder().encode(pkt) else { return }

        var targets: Set<String> = [lan.broadcast, "255.255.255.255"]
        lock.lock()
        for t in trustedPeers.values where !t.lastIP.isEmpty {
            targets.insert(t.lastIP)
        }
        lock.unlock()

        var ifIdx = if_nametoindex(lan.ifName)
        if ifIdx > 0 {
            setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &ifIdx, socklen_t(MemoryLayout<UInt32>.size))
        }

        for ip in targets {
            var dst = sockaddr_in()
            dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            dst.sin_family = sa_family_t(AF_INET)
            dst.sin_port = KvmWire.discoveryPort.bigEndian
            guard ip.withCString({ inet_pton(AF_INET, $0, &dst.sin_addr) }) == 1 else { continue }
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                withUnsafePointer(to: &dst) { dstPtr in
                    dstPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                        _ = Darwin.sendto(fd, base, raw.count, 0, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }
    }

    private func drainDiscoveryPackets() {
        lock.lock()
        let fd = discoveryFD
        lock.unlock()
        guard fd >= 0 else { return }

        var buf = [UInt8](repeating: 0, count: 2048)
        while true {
            var src = sockaddr_in()
            var srcLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &src) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    Darwin.recvfrom(fd, &buf, buf.count, 0, saPtr, &srcLen)
                }
            }
            if n <= 0 { break }

            var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var addrCopy = src.sin_addr
            inet_ntop(AF_INET, &addrCopy, &ipBuf, socklen_t(ipBuf.count))
            let senderIP = String(cString: ipBuf)

            let payload = Data(buf[0..<n])
            guard let pkt = try? JSONDecoder().decode(DiscoveryPacket.self, from: payload),
                  pkt.magic == KvmWire.magic,
                  pkt.peerId != selfPeerId else {
                continue
            }

            let resolvedIP = (!senderIP.isEmpty && senderIP != "0.0.0.0") ? senderIP : pkt.ip
            if pkt.type == "bye" {
                lock.lock()
                discoveredPeers.removeValue(forKey: pkt.peerId)
                let snap = sortedPeersLocked()
                lock.unlock()
                onPeersUpdated?(snap)
                continue
            }

            let peer = KvmDiscoveredPeer(
                peerId: pkt.peerId,
                deviceName: pkt.deviceName,
                platform: pkt.platform,
                ip: resolvedIP,
                tcpPort: pkt.tcpPort > 0 ? pkt.tcpPort : Int(KvmWire.tcpPort),
                udpPort: pkt.udpPort > 0 ? pkt.udpPort : Int(KvmWire.udpPort),
                lockScreenCapable: pkt.lockScreenCapable,
                lastSeen: Date().timeIntervalSince1970
            )
            lock.lock()
            discoveredPeers[peer.peerId] = peer
            if var trusted = trustedPeers[peer.peerId], trusted.lastIP != resolvedIP {
                trusted.lastIP = resolvedIP
                trusted.deviceName = peer.deviceName
                trustedPeers[peer.peerId] = trusted
                let updatedTrusted = trusted
                lock.unlock()
                onPeerTrusted?(updatedTrusted)
            } else {
                lock.unlock()
            }

            lock.lock()
            let snap = sortedPeersLocked()
            lock.unlock()
            onPeersUpdated?(snap)

            if pkt.type == "probe" {
                sendDiscoveryBeacon(fd: fd, type: "announce")
            }
        }
    }

    private func pruneExpiredPeers() {
        let cutoff = Date().timeIntervalSince1970 - 11.0
        lock.lock()
        let before = discoveredPeers.count
        discoveredPeers = discoveredPeers.filter { $0.value.lastSeen >= cutoff }
        let changed = discoveredPeers.count != before
        let snap = sortedPeersLocked()
        lock.unlock()
        if changed {
            onPeersUpdated?(snap)
        }
    }

    private func sortedPeersLocked() -> [KvmDiscoveredPeer] {
        discoveredPeers.values.sorted { $0.deviceName.localizedCaseInsensitiveCompare($1.deviceName) == .orderedAscending }
    }

    // MARK: - TCP Server (Incoming Remote Control / Pairing / Release Requests)

    private func startTcpServer() {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return }

        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = KvmWire.tcpPort.bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_ANY)

        let bindOk = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard bindOk, Darwin.listen(fd, 8) == 0 else {
            Darwin.close(fd)
            return
        }

        lock.lock()
        tcpListenFD = fd
        lock.unlock()

        netQueue.async { [weak self] in
            self?.tcpAcceptLoop(listenFD: fd)
        }
    }

    private func tcpAcceptLoop(listenFD: Int32) {
        while true {
            var clientAddr = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listenFD, $0, &len)
                }
            }
            if clientFD < 0 {
                lock.lock()
                let stillRunning = running && tcpListenFD == listenFD
                lock.unlock()
                if !stillRunning { break }
                if errno == EINTR { continue }
                usleep(50_000)
                continue
            }

            var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var addrCopy = clientAddr.sin_addr
            inet_ntop(AF_INET, &addrCopy, &ipBuf, socklen_t(ipBuf.count))
            let remoteIP = String(cString: ipBuf)

            netQueue.async { [weak self] in
                self?.handleIncomingClient(fd: clientFD, remoteIP: remoteIP)
            }
        }
    }

    private struct ChallengeMsg: Codable {
        let peerId: String
        let deviceName: String
        let platform: String
        let nonce: String
    }

    private struct AuthMsg: Codable {
        let peerId: String
        let deviceName: String
        let platform: String
        let hmac: String
        let role: String?
    }

    private struct PairRequestMsg: Codable {
        let peerId: String
        let deviceName: String
        let platform: String
        let secret: String
        let pin: String
    }

    private struct AuthResultMsg: Codable {
        let ok: Bool
        let reason: String?
        let sessionToken: String?
        let udpPort: Int?
        let peerId: String?
        let deviceName: String?
        let platform: String?
    }

    private struct EnterControlMsg: Codable {
        let mapCmdToCtrl: Bool
        let invertScroll: Bool
    }

    private struct LeaveControlMsg: Codable {
        let switchDisplayVcp: Int?
    }

    private struct ReleaseRequestMsg: Codable {
        let switchDisplayVcp: Int
        let reason: String
    }

    private func handleIncomingClient(fd: Int32, remoteIP: String) {
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 15, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let nonce = KvmWire.randomHex(bytes: 16)
        let challenge = ChallengeMsg(peerId: selfPeerId, deviceName: localDeviceName, platform: "macOS", nonce: nonce)
        guard let challengeData = try? JSONEncoder().encode(challenge),
              sendFrame(fd: fd, type: KvmWire.msgChallenge, payload: challengeData) else {
            Darwin.close(fd)
            return
        }

        guard let (firstType, firstPayload) = readFrame(fd: fd) else {
            Darwin.close(fd)
            return
        }

        var authedPeerId = ""
        var authedPeerName = ""
        var authedPlatform = "Windows"
        var role = "control"

        if firstType == KvmWire.msgPairRequest {
            guard let req = try? JSONDecoder().decode(PairRequestMsg.self, from: firstPayload) else {
                Darwin.close(fd)
                return
            }
            let sem = DispatchSemaphore(value: 0)
            var approved = false
            let prompt = KvmPendingPairPrompt(
                peerId: req.peerId,
                deviceName: req.deviceName,
                platform: req.platform,
                pin: req.pin,
                secret: req.secret
            )
            onPairingRequested?(prompt) { ok in
                approved = ok
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 45)
            guard approved else {
                let errRes = AuthResultMsg(ok: false, reason: "对方拒绝了配对请求", sessionToken: nil, udpPort: nil, peerId: selfPeerId, deviceName: localDeviceName, platform: "macOS")
                if let d = try? JSONEncoder().encode(errRes) {
                    _ = sendFrame(fd: fd, type: KvmWire.msgAuthResult, payload: d)
                }
                Darwin.close(fd)
                return
            }

            let trusted = KvmTrustedPeer(
                peerId: req.peerId,
                deviceName: req.deviceName,
                platform: req.platform,
                lastIP: remoteIP,
                tcpPort: Int(KvmWire.tcpPort),
                udpPort: Int(KvmWire.udpPort),
                secret: req.secret
            )
            lock.lock()
            trustedPeers[trusted.peerId] = trusted
            lock.unlock()
            onPeerTrusted?(trusted)

            authedPeerId = req.peerId
            authedPeerName = req.deviceName
            authedPlatform = req.platform
            role = "pair"
        } else if firstType == KvmWire.msgAuth {
            guard let auth = try? JSONDecoder().decode(AuthMsg.self, from: firstPayload) else {
                Darwin.close(fd)
                return
            }
            lock.lock()
            let trusted = trustedPeers[auth.peerId]
            lock.unlock()
            guard let trusted else {
                let errRes = AuthResultMsg(ok: false, reason: "未配对设备", sessionToken: nil, udpPort: nil, peerId: selfPeerId, deviceName: localDeviceName, platform: "macOS")
                if let d = try? JSONEncoder().encode(errRes) {
                    _ = sendFrame(fd: fd, type: KvmWire.msgAuthResult, payload: d)
                }
                Darwin.close(fd)
                return
            }
            let expected = KvmWire.hmacHex(secret: trusted.secret, message: "LINGYU_KVM_AUTH:\(nonce):\(auth.peerId)")
            guard expected == auth.hmac else {
                let errRes = AuthResultMsg(ok: false, reason: "密钥校验失败", sessionToken: nil, udpPort: nil, peerId: selfPeerId, deviceName: localDeviceName, platform: "macOS")
                if let d = try? JSONEncoder().encode(errRes) {
                    _ = sendFrame(fd: fd, type: KvmWire.msgAuthResult, payload: d)
                }
                Darwin.close(fd)
                return
            }
            authedPeerId = auth.peerId
            authedPeerName = auth.deviceName.isEmpty ? trusted.deviceName : auth.deviceName
            authedPlatform = auth.platform
            role = auth.role ?? "control"
        } else {
            Darwin.close(fd)
            return
        }

        let sessionToken = KvmWire.randomHex(bytes: 16)
        let okRes = AuthResultMsg(
            ok: true,
            reason: nil,
            sessionToken: sessionToken,
            udpPort: Int(KvmWire.udpPort),
            peerId: selfPeerId,
            deviceName: localDeviceName,
            platform: "macOS"
        )
        guard let okData = try? JSONEncoder().encode(okRes),
              sendFrame(fd: fd, type: KvmWire.msgAuthResult, payload: okData) else {
            Darwin.close(fd)
            return
        }

        if role == "pair" {
            onToast?("已信任并配对 \(authedPeerName)")
            Darwin.close(fd)
            return
        }

        if role == "release" {
            if let (mType, mPayload) = readFrame(fd: fd), mType == KvmWire.msgReleaseRequest {
                handleReleaseRequestPayload(mPayload)
            }
            Darwin.close(fd)
            return
        }

        // Prevent loop: if THIS Mac was controlling someone, release host first!
        stopHostControl(sendLeave: true, switchBackVcp: nil)

        // Replace any previous incoming controller
        let sessionPrefix = Array(KvmWire.hexToBytes(sessionToken).prefix(8))
        lock.lock()
        let oldFD = incomingTcpFD
        incomingTcpFD = fd
        incomingPeerId = authedPeerId
        incomingPeerName = authedPeerName
        incomingPeerPlatform = authedPlatform
        incomingSessionPrefix = sessionPrefix
        incomingUdpSeq = 0
        injectedCursorPos = CGEvent(source: nil)?.location ?? CGPoint(x: 640, y: 400)
        lock.unlock()
        if oldFD >= 0 && oldFD != fd {
            Darwin.close(oldFD)
        }

        // Shorter timeout for active heartbeat loop
        var activeTv = timeval(tv_sec: 6, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &activeTv, socklen_t(MemoryLayout<timeval>.size))

        var controlEntered = false

        while true {
            guard let (msgType, payload) = readFrame(fd: fd) else { break }
            switch msgType {
            case KvmWire.msgEnterControl:
                if let cfg = try? JSONDecoder().decode(EnterControlMsg.self, from: payload) {
                    lock.lock()
                    incomingMapCmdToCtrl = cfg.mapCmdToCtrl
                    incomingInvertScroll = cfg.invertScroll
                    injectedCursorPos = CGEvent(source: nil)?.location ?? injectedCursorPos
                    lock.unlock()
                }
                controlEntered = true
                onPhaseChanged?(.controlledBy(peerId: authedPeerId, peerName: authedPeerName))
                if !AXIsProcessTrusted() {
                    onAccessibilityRequired?()
                    onToast?("Mac 辅助功能未授权（仅可移鼠标无法点击），请在系统设置删掉重加灵屿")
                } else {
                    onToast?("\(authedPeerName) 正在控制本机")
                }

            case KvmWire.msgLeaveControl:
                controlEntered = false
                releaseAllInjectedInputs()
                onPhaseChanged?(.idle)
                onToast?("\(authedPeerName) 已归还控制权")
                if !payload.isEmpty,
                   let leaveMsg = try? JSONDecoder().decode(LeaveControlMsg.self, from: payload),
                   let vcp = leaveMsg.switchDisplayVcp, vcp > 0 {
                    // Execute DDC switch back from Mac's active input port!
                    onSwitchDisplayRequested?(vcp)
                }

            case KvmWire.msgReleaseRequest:
                handleReleaseRequestPayload(payload)

            case KvmWire.msgMouseButton:
                if payload.count >= 2 {
                    injectMouseButton(button: payload[0], isDown: payload[1] != 0)
                }

            case KvmWire.msgMouseWheel:
                if payload.count >= 8 {
                    let dy = readBEInt32(payload, offset: 0)
                    let dx = readBEInt32(payload, offset: 4)
                    injectMouseWheel(deltaY: dy, deltaX: dx)
                }

            case KvmWire.msgMouseMoveRelTcp:
                if payload.count >= 8 {
                    let dx = readBEFloat32(payload, offset: 0)
                    let dy = readBEFloat32(payload, offset: 4)
                    injectMouseMoveRel(dx: dx, dy: dy)
                }

            case KvmWire.msgMouseMoveAbsTcp:
                if payload.count >= 8 {
                    let nx = readBEFloat32(payload, offset: 0)
                    let ny = readBEFloat32(payload, offset: 4)
                    injectMouseMoveAbs(nx: nx, ny: ny)
                }

            case KvmWire.msgKeyEvent:
                if payload.count >= 3 {
                    let hid = readBEUInt16(payload, offset: 0)
                    let isDown = payload[2] != 0
                    injectKeyEvent(hid: hid, isDown: isDown)
                }

            case KvmWire.msgClipboardText:
                if let text = String(data: payload, encoding: .utf8), !text.isEmpty {
                    onRemoteClipboardText?(text)
                }

            case KvmWire.msgPing:
                _ = sendFrame(fd: fd, type: KvmWire.msgPong, payload: payload)

            default:
                break
            }
        }

        // Cleanup incoming session
        var shouldClearPhase = false
        lock.lock()
        if incomingTcpFD == fd {
            incomingTcpFD = -1
            incomingPeerId = ""
            incomingPeerName = ""
            incomingSessionPrefix = []
            shouldClearPhase = controlEntered
        }
        lock.unlock()
        Darwin.close(fd)
        releaseAllInjectedInputs()
        if shouldClearPhase {
            onPhaseChanged?(.idle)
        }
    }

    private func handleReleaseRequestPayload(_ payload: Data) {
        let req = try? JSONDecoder().decode(ReleaseRequestMsg.self, from: payload)
        let reason = req?.reason ?? "remote"
        let vcp = req?.switchDisplayVcp ?? 0
        // Always send LEAVE_CONTROL confirmation back so both sides converge to Idle in 0ms!
        stopHostControl(sendLeave: true, switchBackVcp: vcp > 0 ? vcp : nil)
        if reason == "shutdown" {
            onToast?("对方已关机 · 键鼠与显示器已自动切回本机")
        } else if reason != "takeover" {
            onToast?("已切回本机键鼠控制")
        }
    }

    // MARK: - UDP Fast Mouse Receiver (Port 18769)

    private func startUdpMouseReceiver() {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return }

        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var rcvBuf: Int32 = 512 * 1024
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcvBuf, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = KvmWire.udpPort.bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_ANY)

        let bindOk = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard bindOk else {
            Darwin.close(fd)
            return
        }

        lock.lock()
        udpRecvFD = fd
        lock.unlock()

        netQueue.async { [weak self] in
            var buf = [UInt8](repeating: 0, count: 64)
            while true {
                let n = Darwin.recv(fd, &buf, buf.count, 0)
                if n <= 0 {
                    guard let self else { break }
                    self.lock.lock()
                    let keep = self.running && self.udpRecvFD == fd
                    self.lock.unlock()
                    if !keep { break }
                    if errno == EINTR { continue }
                    usleep(10_000)
                    continue
                }
                guard n >= 21, (buf[8] == 0x01 || buf[8] == 0x02), let self else { continue }
                let kind = buf[8]
                self.lock.lock()
                let prefix = self.incomingSessionPrefix
                let active = self.incomingTcpFD >= 0 && prefix.count == 8
                var match = active
                if match {
                    for i in 0..<8 where buf[i] != prefix[i] {
                        match = false
                        break
                    }
                }
                let seq = (UInt32(buf[9]) << 24) | (UInt32(buf[10]) << 16) | (UInt32(buf[11]) << 8) | UInt32(buf[12])
                if match && seq > self.incomingUdpSeq {
                    self.incomingUdpSeq = seq
                } else {
                    match = false
                }
                self.lock.unlock()
                guard match else { continue }

                let v1Bits = (UInt32(buf[13]) << 24) | (UInt32(buf[14]) << 16) | (UInt32(buf[15]) << 8) | UInt32(buf[16])
                let v2Bits = (UInt32(buf[17]) << 24) | (UInt32(buf[18]) << 16) | (UInt32(buf[19]) << 8) | UInt32(buf[20])
                if kind == 0x02 {
                    self.injectMouseMoveAbs(nx: Float(bitPattern: v1Bits), ny: Float(bitPattern: v2Bits))
                } else {
                    self.injectMouseMoveRel(dx: Float(bitPattern: v1Bits), dy: Float(bitPattern: v2Bits))
                }
            }
        }
    }

    // MARK: - macOS Client Input Injection (When Windows Controls Mac)

    private func unionDisplayBounds() -> CGRect {
        var displayCount: UInt32 = 0
        var displays = [CGDirectDisplayID](repeating: 0, count: 8)
        if CGGetActiveDisplayList(8, &displays, &displayCount) == .success, displayCount > 0 {
            var unionRect = CGDisplayBounds(displays[0])
            for i in 1..<Int(displayCount) {
                unionRect = unionRect.union(CGDisplayBounds(displays[i]))
            }
            return unionRect
        }
        return CGRect(x: 0, y: 0, width: 1920, height: 1080)
    }

    private func clampToAllDisplays(_ pt: CGPoint) -> CGPoint {
        let unionRect = unionDisplayBounds()
        return CGPoint(
            x: max(unionRect.minX, min(unionRect.maxX - 1, pt.x)),
            y: max(unionRect.minY, min(unionRect.maxY - 1, pt.y))
        )
    }

    private func injectMouseMoveAbs(nx: Float, ny: Float) {
        let clampedX = CGFloat(max(0, min(1, nx)))
        let clampedY = CGFloat(max(0, min(1, ny)))
        let bounds = unionDisplayBounds()
        let next = CGPoint(
            x: bounds.minX + clampedX * max(1, bounds.width - 1),
            y: bounds.minY + clampedY * max(1, bounds.height - 1)
        )

        lock.lock()
        let prev = injectedCursorPos
        injectedCursorPos = next
        let btnMask = injectedButtonMask
        lock.unlock()

        let evType: CGEventType
        let btn: CGMouseButton
        if (btnMask & 1) != 0 {
            evType = .leftMouseDragged; btn = .left
        } else if (btnMask & 2) != 0 {
            evType = .rightMouseDragged; btn = .right
        } else if (btnMask & 4) != 0 {
            evType = .otherMouseDragged; btn = .center
        } else {
            evType = .mouseMoved; btn = .left
        }

        CGWarpMouseCursorPosition(next)
        if let ev = CGEvent(mouseEventSource: injectEventSource, mouseType: evType, mouseCursorPosition: next, mouseButton: btn) {
            ev.setIntegerValueField(.eventSourceUserData, value: KvmHidMap.syntheticEventTag)
            ev.setDoubleValueField(.mouseEventDeltaX, value: Double(next.x - prev.x))
            ev.setDoubleValueField(.mouseEventDeltaY, value: Double(next.y - prev.y))
            ev.post(tap: .cghidEventTap)
        }
    }

    private func injectMouseMoveRel(dx: Float, dy: Float) {
        lock.lock()
        let cur = injectedCursorPos
        let next = clampToAllDisplays(CGPoint(x: cur.x + CGFloat(dx), y: cur.y + CGFloat(dy)))
        injectedCursorPos = next
        let btnMask = injectedButtonMask
        lock.unlock()

        let evType: CGEventType
        let btn: CGMouseButton
        if (btnMask & 1) != 0 {
            evType = .leftMouseDragged; btn = .left
        } else if (btnMask & 2) != 0 {
            evType = .rightMouseDragged; btn = .right
        } else if (btnMask & 4) != 0 {
            evType = .otherMouseDragged; btn = .center
        } else {
            evType = .mouseMoved; btn = .left
        }

        CGWarpMouseCursorPosition(next)
        if let ev = CGEvent(mouseEventSource: injectEventSource, mouseType: evType, mouseCursorPosition: next, mouseButton: btn) {
            ev.setIntegerValueField(.eventSourceUserData, value: KvmHidMap.syntheticEventTag)
            ev.setDoubleValueField(.mouseEventDeltaX, value: Double(dx))
            ev.setDoubleValueField(.mouseEventDeltaY, value: Double(dy))
            ev.post(tap: .cghidEventTap)
        }
    }

    private func injectMouseButton(button: UInt8, isDown: Bool) {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        let pos = injectedCursorPos
        let bit: UInt32 = 1 << UInt32(min(button, 4))
        if isDown { injectedButtonMask |= bit } else { injectedButtonMask &= ~bit }
        let flags = injectedModifierFlags
        let clickState: Int64
        if isDown {
            let dx = pos.x - lastClickPos.x
            let dy = pos.y - lastClickPos.y
            let nearSameSpot = (dx * dx + dy * dy) <= 36.0
            if button == lastClickButton && (now - lastClickTime) <= 0.45 && nearSameSpot {
                lastClickCount = min(3, lastClickCount + 1)
            } else {
                lastClickCount = 1
            }
            lastClickTime = now
            lastClickPos = pos
            lastClickButton = button
            clickState = lastClickCount
        } else {
            clickState = (button == lastClickButton) ? max(1, lastClickCount) : 1
        }
        lock.unlock()

        let (evType, cgBtn, btnNum): (CGEventType, CGMouseButton, Int64) = {
            switch button {
            case 0: return (isDown ? .leftMouseDown : .leftMouseUp, .left, 0)
            case 1: return (isDown ? .rightMouseDown : .rightMouseUp, .right, 1)
            case 2: return (isDown ? .otherMouseDown : .otherMouseUp, .center, 2)
            case 3: return (isDown ? .otherMouseDown : .otherMouseUp, .center, 3)
            default: return (isDown ? .otherMouseDown : .otherMouseUp, .center, 4)
            }
        }()

        if let ev = CGEvent(mouseEventSource: injectEventSource, mouseType: evType, mouseCursorPosition: pos, mouseButton: cgBtn) {
            ev.setIntegerValueField(.eventSourceUserData, value: KvmHidMap.syntheticEventTag)
            ev.setIntegerValueField(.mouseEventButtonNumber, value: btnNum)
            ev.setIntegerValueField(.mouseEventClickState, value: clickState)
            ev.flags = flags
            ev.post(tap: .cghidEventTap)
        }
    }

    private func injectMouseWheel(deltaY: Int32, deltaX: Int32) {
        // Host already normalized scroll direction to target platform (+120 = scroll up).
        let py = deltaY / 3
        let px = deltaX / 3
        if let ev = CGEvent(scrollWheelEvent2Source: injectEventSource, units: .pixel, wheelCount: 2, wheel1: py, wheel2: px, wheel3: 0) {
            ev.setIntegerValueField(.eventSourceUserData, value: KvmHidMap.syntheticEventTag)
            ev.post(tap: .cghidEventTap)
        }
    }

    private func injectKeyEvent(hid: UInt16, isDown: Bool) {
        // Host already applied cross-platform Cmd<->Ctrl mapping; inject exact HID key directly.
        lock.lock()
        if isDown { injectedHeldHidKeys.insert(hid) } else { injectedHeldHidKeys.remove(hid) }

        switch hid {
        case 0xE0, 0xE4: if isDown { injectedModifierFlags.insert(.maskControl) } else { injectedModifierFlags.remove(.maskControl) }
        case 0xE1, 0xE5: if isDown { injectedModifierFlags.insert(.maskShift) } else { injectedModifierFlags.remove(.maskShift) }
        case 0xE2, 0xE6: if isDown { injectedModifierFlags.insert(.maskAlternate) } else { injectedModifierFlags.remove(.maskAlternate) }
        case 0xE3, 0xE7: if isDown { injectedModifierFlags.insert(.maskCommand) } else { injectedModifierFlags.remove(.maskCommand) }
        case 0x39: if isDown { injectedModifierFlags.formSymmetricDifference(.maskAlphaShift) }
        default: break
        }
        let flags = injectedModifierFlags
        lock.unlock()

        guard let macKey = KvmHidMap.hidToMac[hid] else { return }
        if let ev = CGEvent(keyboardEventSource: injectEventSource, virtualKey: macKey, keyDown: isDown) {
            ev.setIntegerValueField(.eventSourceUserData, value: KvmHidMap.syntheticEventTag)
            ev.flags = flags
            ev.post(tap: .cghidEventTap)
        }
    }

    private func releaseAllInjectedInputs() {
        lock.lock()
        let keys = Array(injectedHeldHidKeys)
        let btnMask = injectedButtonMask
        injectedHeldHidKeys.removeAll()
        injectedButtonMask = 0
        injectedModifierFlags = []
        lock.unlock()

        for hid in keys {
            if let macKey = KvmHidMap.hidToMac[hid],
               let ev = CGEvent(keyboardEventSource: nil, virtualKey: macKey, keyDown: false) {
                ev.setIntegerValueField(.eventSourceUserData, value: KvmHidMap.syntheticEventTag)
                ev.post(tap: .cghidEventTap)
            }
        }
        for b: UInt8 in 0..<5 where (btnMask & (1 << UInt32(b))) != 0 {
            injectMouseButton(button: b, isDown: false)
        }
    }

    // MARK: - Pairing Request (Host -> Client)

    func requestPairing(peer: KvmDiscoveredPeer, completion: @escaping (Bool, String) -> Void) {
        netQueue.async { [weak self] in
            guard let self else { return }
            let pin = String(format: "%06d", Int.random(in: 100000...999999))
            let secret = KvmWire.randomHex(bytes: 32)
            self.onToast?("配对请求已发往 \(peer.deviceName) · 核对码 \(pin)")

            guard let fd = self.connectTcpDirect(ip: peer.ip, port: UInt16(peer.tcpPort), timeoutSec: 4) else {
                completion(false, "无法连接到 \(peer.deviceName)")
                return
            }
            defer { Darwin.close(fd) }

            var tv = timeval(tv_sec: 48, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

            guard let (cType, _) = self.readFrame(fd: fd), cType == KvmWire.msgChallenge else {
                completion(false, "握手失败")
                return
            }

            let req = PairRequestMsg(peerId: self.selfPeerId, deviceName: self.localDeviceName, platform: "macOS", secret: secret, pin: pin)
            guard let reqData = try? JSONEncoder().encode(req),
                  self.sendFrame(fd: fd, type: KvmWire.msgPairRequest, payload: reqData),
                  let (rType, rPayload) = self.readFrame(fd: fd),
                  rType == KvmWire.msgAuthResult,
                  let res = try? JSONDecoder().decode(AuthResultMsg.self, from: rPayload) else {
                completion(false, "等待对方确认超时")
                return
            }

            if res.ok {
                let trusted = KvmTrustedPeer(
                    peerId: peer.peerId,
                    deviceName: peer.deviceName,
                    platform: peer.platform,
                    lastIP: peer.ip,
                    tcpPort: peer.tcpPort,
                    udpPort: peer.udpPort,
                    secret: secret
                )
                self.lock.lock()
                self.trustedPeers[trusted.peerId] = trusted
                self.lock.unlock()
                self.onPeerTrusted?(trusted)
                completion(true, "已成功配对 \(peer.deviceName)")
            } else {
                completion(false, res.reason ?? "对方拒绝了配对")
            }
        }
    }

    // MARK: - Host Mode (THIS Mac Controlling Remote Peer)

    @discardableResult
    func startHostControl(peer: KvmTrustedPeer, liveIP: String?, waitForBoot: Bool) -> Bool {
        // Ensure Accessibility permission BEFORE grabbing event tap or switching monitor!
        if !AXIsProcessTrusted() {
            onAccessibilityRequired?()
            onToast?("请先在「系统设置 → 辅助功能」删掉旧灵屿并重新添加，再点接管")
            return false
        }

        // If a remote peer is currently controlling us, ask it to release first
        requestRemoteRelease(switchBackVcp: 0, reason: "takeover")

        let targetIP = (liveIP?.isEmpty == false) ? liveIP! : peer.lastIP
        guard !targetIP.isEmpty else {
            onToast?("未找到目标设备局域网地址")
            return false
        }

        let mainBounds = CGDisplayBounds(CGMainDisplayID())
        let scrW = Float(max(800, mainBounds.width))
        let scrH = Float(max(600, mainBounds.height))

        lock.lock()
        hostReconnectGeneration += 1
        let gen = hostReconnectGeneration
        isHostActive = true
        hostConnected = false
        hostTargetPeerId = peer.peerId
        hostTargetPeerName = peer.deviceName
        hostTargetPlatform = peer.platform
        hostTargetIP = targetIP
        hostTargetTcpPort = peer.tcpPort > 0 ? peer.tcpPort : Int(KvmWire.tcpPort)
        hostTargetUdpPort = peer.udpPort > 0 ? peer.udpPort : Int(KvmWire.udpPort)
        hostScreenW = scrW
        hostScreenH = scrH
        hostNormX = 0.5
        hostNormY = 0.5
        hostMouseDirty = true
        recentEscTimes.removeAll()
        lock.unlock()

        if !waitForBoot {
            startHostEventTap()
        } else {
            onToast?("等待 \(peer.deviceName) 开机上线…（上线后自动切屏并接管）")
        }
        onPhaseChanged?(waitForBoot ? .waitingBoot(peerName: peer.deviceName) : .controlling(peerId: peer.peerId, peerName: peer.deviceName))

        netQueue.async { [weak self] in
            self?.hostConnectionLoop(generation: gen, secret: peer.secret, waitForBoot: waitForBoot)
        }
        return true
    }

    func stopHostControl(sendLeave: Bool, switchBackVcp: Int?) {
        lock.lock()
        let wasActive = isHostActive
        hostReconnectGeneration += 1
        isHostActive = false
        hostConnected = false
        let tcpFD = hostTcpFD; hostTcpFD = -1
        let udpFD = hostUdpFD; hostUdpFD = -1
        let flushTmr = hostUdpFlushTimer; hostUdpFlushTimer = nil
        let hbTmr = hostHeartbeatTimer; hostHeartbeatTimer = nil
        hostSessionPrefix = []
        hostMouseDirty = false
        lock.unlock()

        flushTmr?.cancel()
        hbTmr?.cancel()

        if sendLeave && tcpFD >= 0 {
            let leavePayload: Data
            if let vcp = switchBackVcp, vcp > 0,
               let d = try? JSONEncoder().encode(LeaveControlMsg(switchDisplayVcp: vcp)) {
                leavePayload = d
            } else {
                leavePayload = Data()
            }
            hostTcpSendQueue.sync {
                _ = self.sendFrame(fd: tcpFD, type: KvmWire.msgLeaveControl, payload: leavePayload)
            }
        }
        if tcpFD >= 0 { Darwin.close(tcpFD) }
        if udpFD >= 0 { Darwin.close(udpFD) }

        stopHostEventTap()

        if wasActive {
            onPhaseChanged?(.idle)
        }
        if let vcp = switchBackVcp, vcp > 0 {
            onSwitchDisplayRequested?(vcp)
        }
    }

    /// Ask the peer that is currently controlling THIS Mac to release control back to itself,
    /// AND immediately drop the local incoming session so Mac's UI transitions to Idle in 0ms!
    func requestRemoteRelease(switchBackVcp: Int, reason: String) {
        lock.lock()
        let inFD = incomingTcpFD
        let wasControlled = inFD >= 0
        incomingTcpFD = -1
        incomingPeerId = ""
        incomingPeerName = ""
        incomingSessionPrefix = []
        lock.unlock()

        if inFD >= 0 {
            let msg = ReleaseRequestMsg(switchDisplayVcp: switchBackVcp, reason: reason)
            if let data = try? JSONEncoder().encode(msg) {
                _ = sendFrame(fd: inFD, type: KvmWire.msgReleaseRequest, payload: data)
            }
            Darwin.shutdown(inFD, SHUT_RDWR)
            Darwin.close(inFD)
        }
        releaseAllInjectedInputs()
        if wasControlled {
            onPhaseChanged?(.idle)
        }
    }

    func sendClipboardTextIfConnected(_ text: String) {
        guard !text.isEmpty else { return }
        let utf8 = Data(text.utf8)
        guard utf8.count <= 512 * 1024 else { return }

        lock.lock()
        let clipOn = syncClipboard
        let outFD = hostConnected ? hostTcpFD : -1
        let inFD = incomingTcpFD
        lock.unlock()
        guard clipOn else { return }

        if outFD >= 0 {
            hostTcpSendQueue.async { [weak self] in
                _ = self?.sendFrame(fd: outFD, type: KvmWire.msgClipboardText, payload: utf8)
            }
        } else if inFD >= 0 {
            netQueue.async { [weak self] in
                _ = self?.sendFrame(fd: inFD, type: KvmWire.msgClipboardText, payload: utf8)
            }
        }
    }

    private func hostConnectionLoop(generation: Int, secret: String, waitForBoot: Bool) {
        var attempt = 0
        while true {
            lock.lock()
            let active = isHostActive && hostReconnectGeneration == generation
            let peerId = hostTargetPeerId
            let peerName = hostTargetPeerName
            // Always pick latest discovered IP in case DHCP assigned new address on boot
            let ip = discoveredPeers[peerId]?.ip ?? hostTargetIP
            let tcpPort = discoveredPeers[peerId]?.tcpPort ?? hostTargetTcpPort
            let udpPort = discoveredPeers[peerId]?.udpPort ?? hostTargetUdpPort
            let mapCmd = mapCmdToCtrl
            let invScroll = invertScroll
            lock.unlock()

            guard active else { return }
            attempt += 1

            if let fd = connectTcpDirect(ip: ip, port: UInt16(tcpPort), timeoutSec: 2) {
                var tv = timeval(tv_sec: 5, tv_usec: 0)
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

                if let (cType, cPayload) = readFrame(fd: fd),
                   cType == KvmWire.msgChallenge,
                   let challenge = try? JSONDecoder().decode(ChallengeMsg.self, from: cPayload) {

                    let hmac = KvmWire.hmacHex(secret: secret, message: "LINGYU_KVM_AUTH:\(challenge.nonce):\(selfPeerId)")
                    let auth = AuthMsg(peerId: selfPeerId, deviceName: localDeviceName, platform: "macOS", hmac: hmac, role: "control")

                    if let authData = try? JSONEncoder().encode(auth),
                       sendFrame(fd: fd, type: KvmWire.msgAuth, payload: authData),
                       let (rType, rPayload) = readFrame(fd: fd),
                       rType == KvmWire.msgAuthResult,
                       let res = try? JSONDecoder().decode(AuthResultMsg.self, from: rPayload),
                       res.ok,
                       let token = res.sessionToken {

                        let prefix = Array(KvmWire.hexToBytes(token).prefix(8))
                        let targetUdp = res.udpPort ?? udpPort
                        let udpFD = openHighPriorityUdpSocket(targetIP: ip, port: UInt16(targetUdp))

                        let enterMsg = EnterControlMsg(mapCmdToCtrl: mapCmd, invertScroll: invScroll)
                        if let enterData = try? JSONEncoder().encode(enterMsg) {
                            _ = sendFrame(fd: fd, type: KvmWire.msgEnterControl, payload: enterData)
                        }

                        lock.lock()
                        guard isHostActive && hostReconnectGeneration == generation else {
                            lock.unlock()
                            Darwin.close(fd)
                            if udpFD >= 0 { Darwin.close(udpFD) }
                            return
                        }
                        hostTcpFD = fd
                        hostUdpFD = udpFD
                        hostTargetIP = ip
                        hostTargetUdpPort = targetUdp
                        hostSessionPrefix = prefix
                        hostUdpSeq = 0
                        hostConnected = true
                        hostLastPongTime = CFAbsoluteTimeGetCurrent()
                        let shouldAutoSwitchOnBoot = waitForBoot && linkDisplaySwitch
                        let bootRemoteVcp = remoteInputSourceVcp
                        lock.unlock()

                        if waitForBoot {
                            startHostEventTap()
                        }
                        startHostTimers(generation: generation)
                        onPhaseChanged?(.controlling(peerId: peerId, peerName: peerName))
                        if shouldAutoSwitchOnBoot && bootRemoteVcp > 0 {
                            onSwitchDisplayRequested?(bootRemoteVcp)
                        }
                        onToast?(waitForBoot ? "已自动连接并接管 \(peerName) 键鼠" : "已接管 \(peerName) 键鼠")

                        // Read loop for PONG, clipboard sync, and RELEASE_REQUEST from remote
                        while true {
                            guard let (mType, mPayload) = readFrame(fd: fd) else { break }
                            switch mType {
                            case KvmWire.msgPong:
                                lock.lock()
                                hostLastPongTime = CFAbsoluteTimeGetCurrent()
                                lock.unlock()
                            case KvmWire.msgClipboardText:
                                if let text = String(data: mPayload, encoding: .utf8), !text.isEmpty {
                                    onRemoteClipboardText?(text)
                                }
                            case KvmWire.msgReleaseRequest:
                                handleReleaseRequestPayload(mPayload)
                                return
                            default:
                                break
                            }
                        }

                        // Disconnected cleanly or dropped
                        lock.lock()
                        let stillActive = isHostActive && hostReconnectGeneration == generation
                        hostConnected = false
                        if hostTcpFD == fd { hostTcpFD = -1 }
                        if hostUdpFD == udpFD { hostUdpFD = -1 }
                        hostUdpFlushTimer?.cancel(); hostUdpFlushTimer = nil
                        hostHeartbeatTimer?.cancel(); hostHeartbeatTimer = nil
                        lock.unlock()
                        Darwin.close(fd)
                        if udpFD >= 0 { Darwin.close(udpFD) }

                        if !stillActive { return }
                        // Remote dropped unexpectedly (e.g. reboot/sleep) -> release control safely
                        onToast?("与 \(peerName) 连接断开 · 已自动归还本机键鼠")
                        stopHostControl(sendLeave: false, switchBackVcp: nil)
                        return
                    }
                }
                Darwin.close(fd)
            }

            if !waitForBoot && attempt >= 2 {
                onToast?("无法连接 \(peerName)（请确认对方灵屿在线）")
                stopHostControl(sendLeave: false, switchBackVcp: nil)
                return
            }

            // Wait for remote PC boot into Lock Screen (retry every 500ms up to 180s)
            if waitForBoot && attempt >= 360 {
                onToast?("等待 \(peerName) 上线超时 · 已取消等待")
                stopHostControl(sendLeave: false, switchBackVcp: nil)
                return
            }
            usleep(500_000)
        }
    }

    private func openHighPriorityUdpSocket(targetIP: String, port: UInt16) -> Int32 {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return -1 }

        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        bindSocketToPhysicalLAN(fd, targetIP: targetIP)

        // Wi-Fi WMM highest priority Voice/Interactive hardware queue + DSCP EF
        var svcType: Int32 = NET_SERVICE_TYPE_VO
        setsockopt(fd, SOL_SOCKET, SO_NET_SERVICE_TYPE, &svcType, socklen_t(MemoryLayout<Int32>.size))
        var tos: Int32 = 0xB8
        setsockopt(fd, IPPROTO_IP, IP_TOS, &tos, socklen_t(MemoryLayout<Int32>.size))

        var dst = sockaddr_in()
        dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        dst.sin_family = sa_family_t(AF_INET)
        dst.sin_port = port.bigEndian
        guard targetIP.withCString({ inet_pton(AF_INET, $0, &dst.sin_addr) }) == 1 else {
            Darwin.close(fd)
            return -1
        }
        let ok = withUnsafePointer(to: &dst) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        if !ok {
            Darwin.close(fd)
            return -1
        }
        return fd
    }

    private func startHostTimers(generation: Int) {
        // 5ms (200Hz) mouse delta flush timer over WMM-VO UDP
        let flushTmr = DispatchSource.makeTimerSource(queue: netQueue)
        flushTmr.schedule(deadline: .now() + .milliseconds(5), repeating: .milliseconds(5), leeway: .milliseconds(1))
        flushTmr.setEventHandler { [weak self] in
            self?.flushPendingMouseDelta(generation: generation)
        }

        // 1.5s TCP heartbeat
        let hbTmr = DispatchSource.makeTimerSource(queue: netQueue)
        hbTmr.schedule(deadline: .now() + 1.5, repeating: 1.5, leeway: .milliseconds(200))
        hbTmr.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let active = self.isHostActive && self.hostReconnectGeneration == generation && self.hostConnected
            let fd = self.hostTcpFD
            let lastPong = self.hostLastPongTime
            self.lock.unlock()
            guard active, fd >= 0 else { return }

            if CFAbsoluteTimeGetCurrent() - lastPong > 6.5 {
                self.onToast?("连接心跳超时 · 已自动归还本机键鼠")
                self.stopHostControl(sendLeave: false, switchBackVcp: nil)
                return
            }
            var ts = UInt64(Date().timeIntervalSince1970 * 1000).bigEndian
            let data = withUnsafeBytes(of: &ts) { Data($0) }
            self.hostTcpSendQueue.async { [weak self] in
                _ = self?.sendFrame(fd: fd, type: KvmWire.msgPing, payload: data)
            }
        }

        lock.lock()
        hostUdpFlushTimer?.cancel()
        hostHeartbeatTimer?.cancel()
        hostUdpFlushTimer = flushTmr
        hostHeartbeatTimer = hbTmr
        lock.unlock()

        flushTmr.resume()
        hbTmr.resume()
    }

    private func flushPendingMouseDelta(generation: Int) {
        lock.lock()
        guard isHostActive && hostReconnectGeneration == generation && hostConnected else {
            lock.unlock()
            return
        }
        if !hostMouseDirty {
            lock.unlock()
            return
        }
        hostMouseDirty = false
        let nx = hostNormX
        let ny = hostNormY
        hostUdpSeq &+= 1
        let seq = hostUdpSeq
        let udpFD = hostUdpFD
        let tcpFD = hostTcpFD
        let prefix = hostSessionPrefix
        lock.unlock()

        if udpFD >= 0 && prefix.count == 8 {
            var pkt = [UInt8](repeating: 0, count: 24)
            for i in 0..<8 { pkt[i] = prefix[i] }
            pkt[8] = 0x02 // Normalized absolute cursor [0..1] -> zero double-acceleration, zero drift!
            pkt[9] = UInt8((seq >> 24) & 0xFF)
            pkt[10] = UInt8((seq >> 16) & 0xFF)
            pkt[11] = UInt8((seq >> 8) & 0xFF)
            pkt[12] = UInt8(seq & 0xFF)
            writeBEFloat32(nx, into: &pkt, offset: 13)
            writeBEFloat32(ny, into: &pkt, offset: 17)
            let sent = pkt.withUnsafeBytes { Darwin.send(udpFD, $0.baseAddress!, 24, 0) }
            if sent == 24 { return }
        }

        // TCP fallback if UDP socket unavailable
        if tcpFD >= 0 {
            var payload = [UInt8](repeating: 0, count: 8)
            writeBEFloat32(nx, into: &payload, offset: 0)
            writeBEFloat32(ny, into: &payload, offset: 4)
            let data = Data(payload)
            hostTcpSendQueue.async { [weak self] in
                _ = self?.sendFrame(fd: tcpFD, type: KvmWire.msgMouseMoveAbsTcp, payload: data)
            }
        }
    }

    // MARK: - Host Event Tap (Swallows All Local Mac Mouse/Keyboard Input)

    private static func buildHostTapEventMask() -> CGEventMask {
        let types: [CGEventType] = [
            .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
            .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
            .otherMouseDown, .otherMouseUp, .scrollWheel,
            .keyDown, .keyUp, .flagsChanged
        ]
        return types.reduce(CGEventMask(0)) { partial, t in
            partial | (CGEventMask(1) << CGEventMask(t.rawValue))
        }
    }

    private func startHostEventTap() {
        stopHostEventTap()

        // Disassociate & hide Mac cursor so Mac windows receive ZERO hover/click/scroll/typing
        CGAssociateMouseAndMouseCursorPosition(0)
        CGDisplayHideCursor(CGMainDisplayID())
        lock.lock()
        cursorHiddenByKvm = true
        lastModifierFlagsRaw = CGEventSource.flagsState(.hidSystemState).rawValue
        lock.unlock()

        let thread = Thread { [weak self] in
            self?.runHostEventTapLoop()
        }
        thread.name = "LingYuKvmEventTap"
        thread.qualityOfService = QualityOfService.userInteractive

        lock.lock()
        tapThread = thread
        lock.unlock()
        thread.start()
    }

    private func runHostEventTapLoop() {
        let mask = Self.buildHostTapEventMask()
        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let eng = Unmanaged<KvmNetworkAndInputEngine>.fromOpaque(refcon).takeUnretainedValue()
                return eng.handleHostTapEvent(type: type, event: event)
            },
            userInfo: userInfo
        ) else {
            onToast?("未能创建键鼠拦截通道，请检查 macOS 辅助功能权限")
            stopHostControl(sendLeave: false, switchBackVcp: nil)
            return
        }

        let rl = CFRunLoopGetCurrent()
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(rl, src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        lock.lock()
        eventTap = tap
        tapRunLoop = rl
        lock.unlock()

        CFRunLoopRun()

        CGEvent.tapEnable(tap: tap, enable: false)
        CFMachPortInvalidate(tap)
    }

    private func stopHostEventTap() {
        lock.lock()
        let tap = eventTap; eventTap = nil
        let rl = tapRunLoop; tapRunLoop = nil
        tapThread = nil
        let wasHidden = cursorHiddenByKvm
        cursorHiddenByKvm = false
        lock.unlock()

        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let rl {
            CFRunLoopStop(rl)
        }
        if wasHidden {
            CGAssociateMouseAndMouseCursorPosition(1)
            CGDisplayShowCursor(CGMainDisplayID())
        }
    }

    private func handleHostTapEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            lock.lock()
            let tap = eventTap
            let active = isHostActive
            lock.unlock()
            if active, let tap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        if event.getIntegerValueField(.eventSourceUserData) == KvmHidMap.syntheticEventTag {
            return Unmanaged.passUnretained(event)
        }

        lock.lock()
        let active = isHostActive
        let connected = hostConnected
        let tcpFD = hostTcpFD
        let invScroll = invertScroll
        let targetIsWin = hostTargetPlatform != "macOS"
        lock.unlock()

        guard active else {
            return Unmanaged.passUnretained(event)
        }

        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            if connected {
                let rawDx = Float(event.getDoubleValueField(.mouseEventDeltaX))
                let rawDy = Float(event.getDoubleValueField(.mouseEventDeltaY))
                if rawDx != 0 || rawDy != 0 {
                    // Clamp extreme single-event spikes and map 1:1 in normalized display space
                    let dx = max(-160, min(160, rawDx))
                    let dy = max(-160, min(160, rawDy))
                    lock.lock()
                    hostNormX = max(0, min(1, hostNormX + dx / hostScreenW))
                    hostNormY = max(0, min(1, hostNormY + dy / hostScreenH))
                    hostMouseDirty = true
                    lock.unlock()
                }
            }
            return nil // Swallowed!

        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp:
            if connected && tcpFD >= 0 {
                let (btn, down): (UInt8, UInt8) = {
                    switch type {
                    case .leftMouseDown: return (0, 1)
                    case .leftMouseUp: return (0, 0)
                    case .rightMouseDown: return (1, 1)
                    case .rightMouseUp: return (1, 0)
                    case .otherMouseDown:
                        let n = event.getIntegerValueField(.mouseEventButtonNumber)
                        return (UInt8(min(4, max(2, n))), 1)
                    default:
                        let n = event.getIntegerValueField(.mouseEventButtonNumber)
                        return (UInt8(min(4, max(2, n))), 0)
                    }
                }()
                let payload = Data([btn, down])
                hostTcpSendQueue.async { [weak self] in
                    _ = self?.sendFrame(fd: tcpFD, type: KvmWire.msgMouseButton, payload: payload)
                }
            }
            return nil

        case .scrollWheel:
            if connected && tcpFD >= 0 {
                let isContinuous = event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0
                let rawY: Int32
                let rawX: Int32
                if isContinuous {
                    rawY = Int32(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)) * 4
                    rawX = Int32(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2)) * 4
                } else {
                    rawY = Int32(event.getIntegerValueField(.scrollWheelEventDeltaAxis1)) * 120
                    rawX = Int32(event.getIntegerValueField(.scrollWheelEventDeltaAxis2)) * 120
                }
                let sign: Int32 = (invScroll && targetIsWin) ? -1 : 1
                var bytes = [UInt8](repeating: 0, count: 8)
                writeBEInt32(rawY * sign, into: &bytes, offset: 0)
                writeBEInt32(rawX * sign, into: &bytes, offset: 4)
                let payload = Data(bytes)
                hostTcpSendQueue.async { [weak self] in
                    _ = self?.sendFrame(fd: tcpFD, type: KvmWire.msgMouseWheel, payload: payload)
                }
            }
            return nil

        case .keyDown, .keyUp:
            let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            let isDown = (type == .keyDown)

            // Emergency escape hatch: triple-press Esc within 900ms always reclaims local Mac + switches display back!
            if keyCode == 0x35 && isDown {
                let now = CFAbsoluteTimeGetCurrent()
                lock.lock()
                recentEscTimes = recentEscTimes.filter { now - $0 < 0.9 }
                recentEscTimes.append(now)
                let triggered = recentEscTimes.count >= 3
                if triggered { recentEscTimes.removeAll() }
                lock.unlock()
                if triggered {
                    lock.lock()
                    let backVcp = linkDisplaySwitch ? localInputSourceVcp : nil
                    lock.unlock()
                    netQueue.async { [weak self] in
                        self?.onToast?("已触发连按 3 次 Esc 紧急逃生 · 归还本机控制")
                        self?.stopHostControl(sendLeave: true, switchBackVcp: backVcp)
                    }
                    return nil
                }
            }

            if connected && tcpFD >= 0, let hid = KvmHidMap.macToHid[keyCode] {
                sendKeyHid(tcpFD: tcpFD, hid: hid, isDown: isDown)
            }
            return nil

        case .flagsChanged:
            let newRaw = event.flags.rawValue
            lock.lock()
            let oldRaw = lastModifierFlagsRaw
            lastModifierFlagsRaw = newRaw
            lock.unlock()

            let diff = newRaw ^ oldRaw
            // Device-specific left/right modifier bits (IOKit/IOLLEvent.h)
            let checks: [(UInt64, UInt16)] = [
                (0x0000_0001, 0xE0), // NX_DEVICELCTLKEYMASK
                (0x0000_2000, 0xE4), // NX_DEVICERCTLKEYMASK
                (0x0000_0002, 0xE1), // NX_DEVICELSHIFTKEYMASK
                (0x0000_0004, 0xE5), // NX_DEVICERSHIFTKEYMASK
                (0x0000_0020, 0xE2), // NX_DEVICELALTKEYMASK
                (0x0000_0040, 0xE6), // NX_DEVICERALTKEYMASK
                (0x0000_0008, 0xE3), // NX_DEVICELCMDKEYMASK
                (0x0000_0010, 0xE7), // NX_DEVICERCMDKEYMASK
                (CGEventFlags.maskAlphaShift.rawValue, 0x39) // CapsLock
            ]
            if connected && tcpFD >= 0 {
                for (bit, hid) in checks where (diff & bit) != 0 {
                    let isDown = (newRaw & bit) != 0
                    sendKeyHid(tcpFD: tcpFD, hid: hid, isDown: isDown)
                }
            }
            return nil

        default:
            return nil
        }
    }

    private func sendKeyHid(tcpFD: Int32, hid rawHid: UInt16, isDown: Bool) {
        lock.lock()
        let doRemap = mapCmdToCtrl && (hostTargetPlatform != "macOS")
        lock.unlock()
        let hid = KvmHidMap.remapHidCrossPlatform(rawHid, mapCmdToCtrl: doRemap)
        let payload = Data([UInt8((hid >> 8) & 0xFF), UInt8(hid & 0xFF), isDown ? 1 : 0, 0])
        hostTcpSendQueue.async { [weak self] in
            _ = self?.sendFrame(fd: tcpFD, type: KvmWire.msgKeyEvent, payload: payload)
        }
    }

    // MARK: - Socket Framing Helpers

    private func connectTcpDirect(ip: String, port: UInt16, timeoutSec: Int) -> Int32? {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard ip.withCString({ inet_pton(AF_INET, $0, &addr.sin_addr) }) == 1 else { return nil }

        let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return nil }

        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        bindSocketToPhysicalLAN(fd, targetIP: ip)

        // Non-blocking connect with poll() timeout so dead IPs fail fast
        let origFlags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, origFlags | O_NONBLOCK)

        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc != 0 && errno != EINPROGRESS {
            Darwin.close(fd)
            return nil
        }

        if rc != 0 {
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let pr = Darwin.poll(&pfd, 1, Int32(timeoutSec * 1000))
            if pr <= 0 {
                Darwin.close(fd)
                return nil
            }
            var soErr: Int32 = 0
            var errLen = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &errLen)
            if soErr != 0 {
                Darwin.close(fd)
                return nil
            }
        }

        _ = fcntl(fd, F_SETFL, origFlags)
        var sndTv = timeval(tv_sec: 0, tv_usec: 500_000)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &sndTv, socklen_t(MemoryLayout<timeval>.size))
        return fd
    }

    private func sendFrame(fd: Int32, type: UInt8, payload: Data) -> Bool {
        let totalLen = UInt32(1 + payload.count)
        var header: [UInt8] = [
            UInt8((totalLen >> 24) & 0xFF),
            UInt8((totalLen >> 16) & 0xFF),
            UInt8((totalLen >> 8) & 0xFF),
            UInt8(totalLen & 0xFF),
            type
        ]
        var packet = Data(capacity: 5 + payload.count)
        packet.append(&header, count: 5)
        packet.append(payload)

        return packet.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var off = 0
            while off < raw.count {
                let n = Darwin.send(fd, base.advanced(by: off), raw.count - off, 0)
                if n > 0 { off += n }
                else if n < 0 && errno == EINTR { continue }
                else { return false }
            }
            return true
        }
    }

    private func readFrame(fd: Int32) -> (UInt8, Data)? {
        guard let lenBytes = readExact(fd: fd, count: 4) else { return nil }
        let len = (UInt32(lenBytes[0]) << 24) | (UInt32(lenBytes[1]) << 16) | (UInt32(lenBytes[2]) << 8) | UInt32(lenBytes[3])
        guard len >= 1 && len <= 1_048_576 else { return nil }
        guard let body = readExact(fd: fd, count: Int(len)) else { return nil }
        let type = body[0]
        let payload = body.count > 1 ? Data(body[1...]) : Data()
        return (type, payload)
    }

    private func readExact(fd: Int32, count: Int) -> [UInt8]? {
        var buf = [UInt8](repeating: 0, count: count)
        var off = 0
        while off < count {
            let n = buf.withUnsafeMutableBytes { raw in
                Darwin.recv(fd, raw.baseAddress!.advanced(by: off), count - off, 0)
            }
            if n > 0 { off += n }
            else if n < 0 && errno == EINTR { continue }
            else { return nil }
        }
        return buf
    }

    private func readBEUInt16(_ data: Data, offset: Int) -> UInt16 {
        (UInt16(data[offset]) << 8) | UInt16(data[offset + 1])
    }

    private func readBEInt32(_ data: Data, offset: Int) -> Int32 {
        let u = (UInt32(data[offset]) << 24) | (UInt32(data[offset + 1]) << 16) | (UInt32(data[offset + 2]) << 8) | UInt32(data[offset + 3])
        return Int32(bitPattern: u)
    }

    private func readBEFloat32(_ data: Data, offset: Int) -> Float {
        let u = (UInt32(data[offset]) << 24) | (UInt32(data[offset + 1]) << 16) | (UInt32(data[offset + 2]) << 8) | UInt32(data[offset + 3])
        return Float(bitPattern: u)
    }

    private func writeBEInt32(_ val: Int32, into buf: inout [UInt8], offset: Int) {
        let u = UInt32(bitPattern: val)
        buf[offset] = UInt8((u >> 24) & 0xFF)
        buf[offset + 1] = UInt8((u >> 16) & 0xFF)
        buf[offset + 2] = UInt8((u >> 8) & 0xFF)
        buf[offset + 3] = UInt8(u & 0xFF)
    }

    private func writeBEFloat32(_ val: Float, into buf: inout [UInt8], offset: Int) {
        let u = val.bitPattern
        buf[offset] = UInt8((u >> 24) & 0xFF)
        buf[offset + 1] = UInt8((u >> 16) & 0xFF)
        buf[offset + 2] = UInt8((u >> 8) & 0xFF)
        buf[offset + 3] = UInt8(u & 0xFF)
    }
}

// MARK: - MainActor SwiftUI Coordinator

@MainActor
final class KvmManager: ObservableObject {
    static let shared = KvmManager()

    @Published var discoveredPeers: [KvmDiscoveredPeer] = []
    @Published var trustedPeers: [KvmTrustedPeer] = []
    @Published var phase: KvmControlPhase = .idle
    @Published var statusBanner: String?
    @Published var pendingPairPrompt: KvmPendingPairPrompt?

    private let engine: KvmNetworkAndInputEngine
    private var bannerClearTask: Task<Void, Never>?
    private var clipboardMonitorTask: Task<Void, Never>?
    private var lastPasteboardChangeCount: Int = NSPasteboard.general.changeCount
    private var lastRemoteClipboardHash: String = ""
    private var pairCompletionHandler: ((Bool) -> Void)?

    var isAccessibilityGranted: Bool {
        AXIsProcessTrusted()
    }

    var isControllingRemote: Bool {
        switch phase {
        case .controlling, .waitingBoot: return true
        default: return false
        }
    }

    var isBeingControlled: Bool {
        if case .controlledBy = phase { return true }
        return false
    }

    var isActiveSession: Bool {
        phase != .idle
    }

    var activePeerDisplayName: String {
        switch phase {
        case .controlling(_, let name), .controlledBy(_, let name), .waitingBoot(let name):
            return name
        case .idle:
            return primaryTargetPeer?.deviceName ?? ""
        }
    }

    /// Best paired peer to control (prefers explicitly selected preferred peer, else first online trusted peer, else first saved trusted peer).
    var primaryTargetPeer: KvmTrustedPeer? {
        let pref = Defaults[.kvmPreferredPeerId]
        if !pref.isEmpty, let match = trustedPeers.first(where: { $0.peerId == pref }) {
            return match
        }
        let onlineIds = Set(discoveredPeers.map(\.peerId))
        if let onlineTrusted = trustedPeers.first(where: { onlineIds.contains($0.peerId) }) {
            return onlineTrusted
        }
        return trustedPeers.first
    }

    func isPeerOnline(_ peerId: String) -> Bool {
        discoveredPeers.contains { $0.peerId == peerId }
    }

    func isPeerTrusted(_ peerId: String) -> Bool {
        trustedPeers.contains { $0.peerId == peerId }
    }

    private init() {
        let key = "theboringteam.boringnotch.lanPeerId"
        let peerId: String
        if let saved = UserDefaults.standard.string(forKey: key), !saved.isEmpty {
            peerId = saved
        } else {
            let fresh = UUID().uuidString
            UserDefaults.standard.set(fresh, forKey: key)
            peerId = fresh
        }

        engine = KvmNetworkAndInputEngine(peerId: peerId)
        loadTrustedPeers()
        syncConfigToEngine()
        bindEngineCallbacks()
    }

    func startIfEnabled() {
        syncConfigToEngine()
        if Defaults[.kvmEnabled] {
            engine.start()
            startClipboardSyncLoop()
        } else {
            stopSynchronously()
        }
    }

    func stopSynchronously() {
        clipboardMonitorTask?.cancel()
        clipboardMonitorTask = nil
        engine.stopSynchronously()
        phase = .idle
    }

    func refreshPeersNow() {
        engine.probePeersNow()
    }

    func syncConfigToEngine() {
        let map = Dictionary(uniqueKeysWithValues: trustedPeers.map { ($0.peerId, $0) })
        engine.updateConfig(
            trusted: map,
            mapCmd: Defaults[.kvmMapCmdToCtrl],
            invert: Defaults[.kvmInvertScroll],
            clipSync: Defaults[.kvmSyncClipboard],
            linkDisplay: Defaults[.kvmLinkDisplaySwitch],
            localInputVcp: Defaults[.kvmLocalInputSource],
            remoteInputVcp: Defaults[.kvmRemoteInputSource]
        )
    }

    func notifyShutdownToRemoteIfControlled() {
        if isBeingControlled {
            engine.requestRemoteRelease(switchBackVcp: 0x0F, reason: "shutdown")
        }
    }

    // MARK: - User Actions

    func pairWithPeer(_ peer: KvmDiscoveredPeer) {
        engine.requestPairing(peer: peer) { [weak self] ok, msg in
            Task { @MainActor in
                self?.showToast(msg)
                if ok {
                    Defaults[.kvmPreferredPeerId] = peer.peerId
                }
            }
        }
    }

    func resolveIncomingPairing(approved: Bool) {
        let handler = pairCompletionHandler
        pairCompletionHandler = nil
        pendingPairPrompt = nil
        handler?(approved)
    }

    func removeTrustedPeer(_ peerId: String) {
        trustedPeers.removeAll { $0.peerId == peerId }
        if Defaults[.kvmPreferredPeerId] == peerId {
            Defaults[.kvmPreferredPeerId] = trustedPeers.first?.peerId ?? ""
        }
        saveTrustedPeers()
        syncConfigToEngine()
    }

    /// Pure Start action (called ONLY by explicit "接管" buttons — never confused with Release!).
    func startPrimaryControl() {
        guard phase == .idle else { return }
        if let target = primaryTargetPeer {
            startControlling(trustedPeer: target, waitForBoot: !isPeerOnline(target.peerId), switchDisplayIfLinked: true)
        } else if let firstDiscovered = discoveredPeers.first {
            pairWithPeer(firstDiscovered)
        } else {
            showToast("未发现可配对的局域网灵屿设备")
            engine.probePeersNow()
        }
    }

    /// Pure Release action (called by every "归还 / 释放" button — can NEVER accidentally re-engage control!).
    func releaseControlOnly() {
        switch phase {
        case .waitingBoot:
            // Still waiting for remote PC to boot — display has not switched away yet, just cancel cleanly!
            stopControllingRemote(switchDisplayBackVcp: nil)
        case .controlling:
            let backVcp = Defaults[.kvmLinkDisplaySwitch] ? Defaults[.kvmLocalInputSource] : nil
            stopControllingRemote(switchDisplayBackVcp: backVcp)
        case .controlledBy:
            engine.requestRemoteRelease(switchBackVcp: 0, reason: "user_button")
            if Defaults[.kvmLinkDisplaySwitch] {
                let remoteVcp = Defaults[.kvmRemoteInputSource]
                if remoteVcp > 0 {
                    Task { @MainActor in
                        _ = await XPCHelperClient.shared.setExternalDisplayInputSource(remoteVcp)
                    }
                }
            }
        case .idle:
            // Already idle — do nothing! Prevents stale UI button from accidentally starting control.
            break
        }
    }

    func startControlling(trustedPeer: KvmTrustedPeer, waitForBoot: Bool = false, switchDisplayIfLinked: Bool = true) {
        Defaults[.kvmPreferredPeerId] = trustedPeer.peerId
        syncConfigToEngine()
        let liveIP = discoveredPeers.first(where: { $0.peerId == trustedPeer.peerId })?.ip
        // ONLY switch display input source if Host control actually started (e.g. Accessibility granted)!
        guard engine.startHostControl(peer: trustedPeer, liveIP: liveIP, waitForBoot: waitForBoot) else { return }
        // When waiting for an offline PC to boot, defer DDC switch until it actually connects (prevents No-Signal bounce-back)!
        if !waitForBoot && switchDisplayIfLinked && Defaults[.kvmLinkDisplaySwitch] {
            let remoteVcp = Defaults[.kvmRemoteInputSource]
            if remoteVcp > 0 {
                Task { @MainActor in
                    _ = await XPCHelperClient.shared.setExternalDisplayInputSource(remoteVcp)
                }
            }
        }
    }

    func stopControllingRemote(switchDisplayBackVcp: Int? = nil) {
        engine.stopHostControl(sendLeave: true, switchBackVcp: switchDisplayBackVcp)
    }

    /// Triggered automatically when user clicks an input source button (HDMI 1 / HDMI 2 / DP) in MediaDeckView!
    func handleDisplayInputSelected(_ targetVcp: Int) {
        guard Defaults[.kvmEnabled], Defaults[.kvmLinkDisplaySwitch] else { return }

        let localVcp = Defaults[.kvmLocalInputSource]
        if targetVcp == localVcp {
            // Returning to THIS Mac's input -> reclaim local keyboard/mouse
            if isControllingRemote {
                engine.stopHostControl(sendLeave: true, switchBackVcp: nil)
            } else if isBeingControlled {
                engine.requestRemoteRelease(switchBackVcp: 0, reason: "display_switch")
            }
            return
        }

        // Switching away to another computer's input (e.g. Mac HDMI 1 -> Windows DP)
        Defaults[.kvmRemoteInputSource] = targetVcp
        if isBeingControlled {
            // Remote was controlling Mac -> immediately release remote back to itself!
            engine.requestRemoteRelease(switchBackVcp: 0, reason: "display_switch")
            return
        }

        guard let target = primaryTargetPeer else { return }
        let online = isPeerOnline(target.peerId)
        // Monitor DDC is already being switched by MediaDeckManager.selectInputSource -> switchDisplayIfLinked: false
        startControlling(trustedPeer: target, waitForBoot: !online, switchDisplayIfLinked: false)
    }

    // MARK: - Clipboard Sync Loop

    private func startClipboardSyncLoop() {
        clipboardMonitorTask?.cancel()
        lastPasteboardChangeCount = NSPasteboard.general.changeCount
        clipboardMonitorTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, let self else { break }
                guard Defaults[.kvmEnabled], Defaults[.kvmSyncClipboard], self.isActiveSession else {
                    self.lastPasteboardChangeCount = NSPasteboard.general.changeCount
                    continue
                }
                let pb = NSPasteboard.general
                if pb.changeCount != self.lastPasteboardChangeCount {
                    self.lastPasteboardChangeCount = pb.changeCount
                    if let text = pb.string(forType: .string), !text.isEmpty {
                        let hash = KvmWire.sha256Hex(text)
                        if hash != self.lastRemoteClipboardHash {
                            self.engine.sendClipboardTextIfConnected(text)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Persistence & Engine Callbacks

    private func bindEngineCallbacks() {
        engine.onPeersUpdated = { [weak self] peers in
            Task { @MainActor in
                self?.discoveredPeers = peers
            }
        }
        engine.onPhaseChanged = { [weak self] newPhase in
            Task { @MainActor in
                self?.phase = newPhase
            }
        }
        engine.onToast = { [weak self] msg in
            Task { @MainActor in
                self?.showToast(msg)
            }
        }
        engine.onPeerTrusted = { [weak self] peer in
            Task { @MainActor in
                guard let self else { return }
                if let idx = self.trustedPeers.firstIndex(where: { $0.peerId == peer.peerId }) {
                    self.trustedPeers[idx] = peer
                } else {
                    self.trustedPeers.append(peer)
                }
                if Defaults[.kvmPreferredPeerId].isEmpty {
                    Defaults[.kvmPreferredPeerId] = peer.peerId
                }
                self.saveTrustedPeers()
                self.syncConfigToEngine()
            }
        }
        engine.onPairingRequested = { [weak self] prompt, reply in
            Task { @MainActor in
                guard let self else { reply(false); return }
                self.pendingPairPrompt = prompt
                self.pairCompletionHandler = reply
                self.presentNativePairingAlert(prompt)
            }
        }
        engine.onRemoteClipboardText = { [weak self] text in
            Task { @MainActor in
                guard let self, Defaults[.kvmSyncClipboard] else { return }
                self.lastRemoteClipboardHash = KvmWire.sha256Hex(text)
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(text, forType: .string)
                self.lastPasteboardChangeCount = pb.changeCount
            }
        }
        engine.onSwitchDisplayRequested = { vcp in
            Task { @MainActor in
                _ = await XPCHelperClient.shared.setExternalDisplayInputSource(vcp)
                await MediaDeckManager.shared.refreshDisplay(forceHardwareRead: true)
            }
        }
        engine.onAccessibilityRequired = {
            Task { @MainActor in
                let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                _ = AXIsProcessTrustedWithOptions(opts)
            }
        }
    }

    private func presentNativePairingAlert(_ prompt: KvmPendingPairPrompt) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "允许「\(prompt.deviceName)」跨机控制本机键鼠？"
        alert.informativeText = "平台：\(prompt.platform)\n核对码：\(prompt.pin)\n\n确认信任配对后，以后在局域网内切换信号源或开启键鼠接管将自动免确认连接。"
        alert.addButton(withTitle: "允许信任并配对")
        alert.addButton(withTitle: "拒绝")
        let response = alert.runModal()
        resolveIncomingPairing(approved: response == .alertFirstButtonReturn)
    }

    private func showToast(_ text: String) {
        statusBanner = text
        bannerClearTask?.cancel()
        bannerClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled else { return }
            self?.statusBanner = nil
        }
    }

    private func loadTrustedPeers() {
        guard let data = Defaults[.kvmTrustedPeersJSON].data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String: KvmTrustedPeer].self, from: data) else {
            trustedPeers = []
            return
        }
        trustedPeers = Array(decoded.values).sorted { $0.deviceName < $1.deviceName }
    }

    private func saveTrustedPeers() {
        let map = Dictionary(uniqueKeysWithValues: trustedPeers.map { ($0.peerId, $0) })
        if let data = try? JSONEncoder().encode(map),
           let json = String(data: data, encoding: .utf8) {
            Defaults[.kvmTrustedPeersJSON] = json
        }
    }
}
