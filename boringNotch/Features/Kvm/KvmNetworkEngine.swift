import AppKit
import ApplicationServices
import Combine
import CryptoKit
import Darwin
import Defaults
import Foundation

// MARK: - Low-level Socket & Input Engine (Thread-Safe, Zero Main-Thread Blocking)

final class KvmNetworkAndInputEngine: @unchecked Sendable {
    let lock = NSLock()
    let netQueue = DispatchQueue(label: "lingyu.kvm.net", qos: .userInteractive, attributes: .concurrent)
    let hostTcpSendQueue = DispatchQueue(label: "lingyu.kvm.tcp.send", qos: .userInteractive)
    let incomingTcpSendQueue = DispatchQueue(label: "lingyu.kvm.incoming.send", qos: .userInteractive)
    let discoveryQueue = DispatchQueue(label: "lingyu.kvm.discovery", qos: .utility)

    let selfPeerId: String
    let localDeviceName: String

    // State callbacks -> MainActor
    var onPeersUpdated: (([KvmDiscoveredPeer]) -> Void)?
    var onLatency: ((Int) -> Void)?
    var onPhaseChanged: ((KvmControlPhase) -> Void)?
    var onToast: ((String) -> Void)?
    var onPairingRequested: ((KvmPendingPairPrompt, @escaping (Bool) -> Void) -> Void)?
    var onPeerTrusted: ((KvmTrustedPeer) -> Void)?
    var onRemoteClipboardText: ((String) -> Void)?
    var onSwitchDisplayRequested: ((Int) -> Void)?
    var onAccessibilityRequired: (() -> Void)?

    // Settings snapshot (updated from MainActor)
    var trustedPeers: [String: KvmTrustedPeer] = [:]
    var mapCmdToCtrl: Bool = true
    var invertScroll: Bool = true
    var syncClipboard: Bool = true
    var linkDisplaySwitch: Bool = true
    var localInputSourceVcp: Int = 0x11
    var remoteInputSourceVcp: Int = 0x0F
    var onlyPairedMode: Bool = false

    // Discovery
    var running = false
    var discoveryFD: Int32 = -1
    var discoveryReadSrc: DispatchSourceRead?
    var discoveryTimer: DispatchSourceTimer?
    var discoveredPeers: [String: KvmDiscoveredPeer] = [:]
    var lastProbeReplyTime: CFAbsoluteTime = 0

    // Pairing spam protection
    var isPairPromptInFlight: Bool = false
    var pairCooldownByIP: [String: CFAbsoluteTime] = [:]

    // Server (Client / Receiver role: remote peer controlling THIS Mac)
    var tcpListenFD: Int32 = -1
    var udpRecvFD: Int32 = -1
    var incomingTcpFD: Int32 = -1
    var incomingRemoteIP: String = ""
    var incomingPeerId: String = ""
    var incomingPeerName: String = ""
    var incomingPeerPlatform: String = ""
    var incomingSessionPrefix: [UInt8] = []
    var incomingSessionCipher: KvmSessionCipher?
    var incomingUdpSeq: UInt32 = 0
    var incomingMapCmdToCtrl: Bool = true
    var incomingInvertScroll: Bool = true
    var injectedCursorPos: CGPoint = .zero
    var cachedUnionBounds: CGRect = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    var cachedBoundsLastRefresh: CFAbsoluteTime = 0
    var scrollRemY: Double = 0
    var scrollRemX: Double = 0
    var injectedButtonMask: UInt32 = 0
    var injectedModifierFlags: CGEventFlags = []
    var injectedHeldHidKeys: Set<UInt16> = []
    var injectEventSource: CGEventSource?
    var lastClickTime: CFAbsoluteTime = 0
    var lastClickPos: CGPoint = .zero
    var lastClickButton: UInt8 = 255
    var lastClickCount: Int64 = 1

    // Outgoing (Host / Controller role: THIS Mac controlling remote peer)
    var isHostActive = false
    var hostTargetPeerId: String = ""
    var hostTargetPeerName: String = ""
    var hostTargetPlatform: String = "Windows"
    var hostTargetIP: String = ""
    var hostTargetTcpPort: Int = Int(KvmWire.tcpPort)
    var hostTargetUdpPort: Int = Int(KvmWire.udpPort)
    var hostTcpFD: Int32 = -1
    var hostUdpFD: Int32 = -1
    var hostSessionPrefix: [UInt8] = []
    var hostSessionCipher: KvmSessionCipher?
    var hostUdpSeq: UInt32 = 0
    var hostNormX: Float = 0.5
    var hostNormY: Float = 0.5
    var hostScreenW: Float = 1920.0
    var hostScreenH: Float = 1080.0
    var hostMouseDirty: Bool = false
    var hostUdpFlushTimer: DispatchSourceTimer?
    var hostUdpFlushTimerRunning: Bool = false
    var hostHeartbeatTimer: DispatchSourceTimer?

    /// Rollback switch: on-demand 5ms coalesced mouse flush (0 wakeups/sec while stationary).
    static let useOnDemandMouseFlush: Bool = true
    var hostReconnectGeneration: Int = 0
    var hostLastPongTime: CFAbsoluteTime = 0
    var hostConnected: Bool = false

    // CGEventTap (runs on dedicated thread only while Host is active)
    var eventTap: CFMachPort?
    var tapRunLoop: CFRunLoop?
    var tapThread: Thread?
    var lastModifierFlagsRaw: UInt64 = 0
    var recentEscTimes: [CFAbsoluteTime] = []
    var cursorHiddenByKvm = false

    init(peerId: String) {
        self.selfPeerId = peerId
        let rawName = ProcessInfo.processInfo.hostName
            .replacingOccurrences(of: ".local", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let localized = Host.current().localizedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.localDeviceName = !localized.isEmpty ? localized : (!rawName.isEmpty ? rawName : "Mac")
        let src = CGEventSource(stateID: .hidSystemState)
        src?.localEventsSuppressionInterval = 0.0
        self.injectEventSource = src
        self.cachedUnionBounds = Self.computeUnionDisplayBounds()
        self.cachedBoundsLastRefresh = CFAbsoluteTimeGetCurrent()
    }

    func updateConfig(trusted: [String: KvmTrustedPeer], mapCmd: Bool, invert: Bool, clipSync: Bool, linkDisplay: Bool, localInputVcp: Int, remoteInputVcp: Int, onlyPaired: Bool) {
        lock.lock()
        trustedPeers = trusted
        mapCmdToCtrl = mapCmd
        invertScroll = invert
        syncClipboard = clipSync
        linkDisplaySwitch = linkDisplay
        localInputSourceVcp = localInputVcp
        remoteInputSourceVcp = remoteInputVcp
        onlyPairedMode = onlyPaired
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

    func detectBestLANInterface() -> (ip: String, ifName: String, broadcast: String)? {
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

    func isRFC1918(_ ip: String) -> Bool {
        if ip.hasPrefix("192.168.") || ip.hasPrefix("10.") { return true }
        if ip.hasPrefix("172.") {
            let parts = ip.split(separator: ".")
            if parts.count == 4, let second = Int(parts[1]), (16...31).contains(second) {
                return true
            }
        }
        return false
    }

    func bindSocketToPhysicalLAN(_ fd: Int32, targetIP: String) {
        guard isRFC1918(targetIP), let info = detectBestLANInterface() else { return }
        var ifIdx = if_nametoindex(info.ifName)
        if ifIdx > 0 {
            setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &ifIdx, socklen_t(MemoryLayout<UInt32>.size))
        }
    }


    // MARK: - Socket Framing Helpers

    func connectTcpDirect(ip: String, port: UInt16, timeoutSec: Int) -> Int32? {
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

    func sendSessionFrame(fd: Int32, type: UInt8, payload: Data, cipher: KvmSessionCipher?) -> Bool {
        if let cipher {
            guard let sealed = cipher.sealFrame(innerType: type, innerPayload: payload) else { return false }
            return sendFrame(fd: fd, type: KvmWire.msgEncryptedFrame, payload: sealed)
        }
        return sendFrame(fd: fd, type: type, payload: payload)
    }

    func readSessionFrame(fd: Int32, cipher: KvmSessionCipher?) -> (UInt8, Data)? {
        guard let (rawType, rawPayload) = readFrame(fd: fd) else { return nil }
        if let cipher {
            guard rawType == KvmWire.msgEncryptedFrame else { return nil }
            return cipher.openFrame(rawPayload)
        }
        return (rawType, rawPayload)
    }

    func sendFrame(fd: Int32, type: UInt8, payload: Data) -> Bool {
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

    func readFrame(fd: Int32) -> (UInt8, Data)? {
        guard let lenBytes = readExact(fd: fd, count: 4) else { return nil }
        let len = (UInt32(lenBytes[0]) << 24) | (UInt32(lenBytes[1]) << 16) | (UInt32(lenBytes[2]) << 8) | UInt32(lenBytes[3])
        guard len >= 1 && len <= 1_048_576 else { return nil }
        guard let body = readExact(fd: fd, count: Int(len)) else { return nil }
        let type = body[0]
        let payload = body.count > 1 ? Data(body[1...]) : Data()
        return (type, payload)
    }

    func readExact(fd: Int32, count: Int) -> [UInt8]? {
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

    func readBEUInt16(_ data: Data, offset: Int) -> UInt16 {
        (UInt16(data[offset]) << 8) | UInt16(data[offset + 1])
    }

    func readBEInt32(_ data: Data, offset: Int) -> Int32 {
        let u = (UInt32(data[offset]) << 24) | (UInt32(data[offset + 1]) << 16) | (UInt32(data[offset + 2]) << 8) | UInt32(data[offset + 3])
        return Int32(bitPattern: u)
    }

    func readBEFloat32(_ data: Data, offset: Int) -> Float {
        let u = (UInt32(data[offset]) << 24) | (UInt32(data[offset + 1]) << 16) | (UInt32(data[offset + 2]) << 8) | UInt32(data[offset + 3])
        return Float(bitPattern: u)
    }

    func writeBEInt32(_ val: Int32, into buf: inout [UInt8], offset: Int) {
        let u = UInt32(bitPattern: val)
        buf[offset] = UInt8((u >> 24) & 0xFF)
        buf[offset + 1] = UInt8((u >> 16) & 0xFF)
        buf[offset + 2] = UInt8((u >> 8) & 0xFF)
        buf[offset + 3] = UInt8(u & 0xFF)
    }

    func writeBEFloat32(_ val: Float, into buf: inout [UInt8], offset: Int) {
        let u = val.bitPattern
        buf[offset] = UInt8((u >> 24) & 0xFF)
        buf[offset + 1] = UInt8((u >> 16) & 0xFF)
        buf[offset + 2] = UInt8((u >> 8) & 0xFF)
        buf[offset + 3] = UInt8(u & 0xFF)
    }
}
