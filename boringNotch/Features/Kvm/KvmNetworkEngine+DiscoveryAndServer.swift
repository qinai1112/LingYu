import AppKit
import ApplicationServices
import Combine
import CryptoKit
import Darwin
import Defaults
import Foundation

extension KvmNetworkAndInputEngine {
    // MARK: - UDP Discovery (Port 18767)

    struct DiscoveryPacket: Codable {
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

    func startDiscovery() {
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

    func sendDiscoveryBeacon(fd: Int32, type: String) {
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

    func drainDiscoveryPackets() {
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
        guard isRFC1918(resolvedIP) else { continue }
        if pkt.type == "bye" {
            lock.lock()
            if let existing = discoveredPeers[pkt.peerId], existing.ip == resolvedIP {
                discoveredPeers.removeValue(forKey: pkt.peerId)
                let snap = sortedPeersLocked()
                lock.unlock()
                onPeersUpdated?(snap)
            } else {
                lock.unlock()
            }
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
        // Never overwrite trustedPeers[peerId].lastIP from unauthenticated UDP beacons!
        // Only update discoveredPeers for live display; trusted.lastIP updates after mutual TCP auth.
        let prevPeer = discoveredPeers[peer.peerId]
        discoveredPeers[peer.peerId] = peer
        let listChanged = prevPeer == nil
            || prevPeer?.ip != peer.ip
            || prevPeer?.deviceName != peer.deviceName
            || prevPeer?.tcpPort != peer.tcpPort
            || prevPeer?.lockScreenCapable != peer.lockScreenCapable
        let snap = listChanged ? sortedPeersLocked() : nil
        let now = CFAbsoluteTimeGetCurrent()
        let shouldReplyProbe = (pkt.type == "probe") && (now - lastProbeReplyTime >= 1.5)
        if shouldReplyProbe { lastProbeReplyTime = now }
        lock.unlock()

        if let snap {
            onPeersUpdated?(snap)
        }
        if shouldReplyProbe {
            sendDiscoveryBeacon(fd: fd, type: "announce")
        }
        }
    }

    func pruneExpiredPeers() {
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

    func sortedPeersLocked() -> [KvmDiscoveredPeer] {
        discoveredPeers.values.sorted { $0.deviceName.localizedCaseInsensitiveCompare($1.deviceName) == .orderedAscending }
    }

    // MARK: - TCP Server (Incoming Remote Control / Pairing / Release Requests)

    func startTcpServer() {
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

    func tcpAcceptLoop(listenFD: Int32) {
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

    struct ChallengeMsg: Codable {
        let peerId: String
        let deviceName: String
        let platform: String
        let nonce: String
    }

    struct AuthMsg: Codable {
        let peerId: String
        let deviceName: String
        let platform: String
        let hmac: String
        let role: String?
        let clientNonce: String?
        let enc: String?
    }

    struct PairRequestMsg: Codable {
        let peerId: String
        let deviceName: String
        let platform: String
        let secret: String
        let pin: String
    }

    struct AuthResultMsg: Codable {
        let ok: Bool
        let reason: String?
        let sessionToken: String?
        let udpPort: Int?
        let peerId: String?
        let deviceName: String?
        let platform: String?
        let serverHmac: String?
        let enc: String?
        let screenW: Int?
        let screenH: Int?
        let cursorNormX: Float?
        let cursorNormY: Float?
    }

    struct EnterControlMsg: Codable {
        let mapCmdToCtrl: Bool
        let invertScroll: Bool
    }

    struct LeaveControlMsg: Codable {
        let switchDisplayVcp: Int?
    }

    struct ReleaseRequestMsg: Codable {
        let switchDisplayVcp: Int
        let reason: String
    }

    struct SwitchDisplayMsg: Codable {
        let switchDisplayVcp: Int
    }

    func handleIncomingClient(fd: Int32, remoteIP: String) {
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
        var authedSecret = ""
        var clientNonce = ""
        var negotiateEnc = false

        if firstType == KvmWire.msgPairRequest {
            guard let req = try? JSONDecoder().decode(PairRequestMsg.self, from: firstPayload),
                  !req.peerId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  req.secret.count >= 32 else {
                Darwin.close(fd)
                return
            }

            let now = CFAbsoluteTimeGetCurrent()
            var rejectReason: String?
            lock.lock()
            if onlyPairedMode {
                rejectReason = "对方开启了宿舍免打扰（仅响应已配对设备）"
            } else if trustedPeers[req.peerId] != nil {
                rejectReason = "该设备已配对（如需重新配对请先取消信任）"
            } else if isPairPromptInFlight {
                rejectReason = "对方正在处理另一条配对请求，请稍后再试"
            } else if let lastAt = pairCooldownByIP[remoteIP], now - lastAt < 25.0 {
                rejectReason = "请求过于频繁，请 25 秒后再试"
            } else {
                isPairPromptInFlight = true
                pairCooldownByIP[remoteIP] = now
            }
            lock.unlock()

            if let reason = rejectReason {
                let errRes = AuthResultMsg(ok: false, reason: reason, sessionToken: nil, udpPort: nil, peerId: selfPeerId, deviceName: localDeviceName, platform: "macOS", serverHmac: nil, enc: nil, screenW: nil, screenH: nil, cursorNormX: nil, cursorNormY: nil)
                if let d = try? JSONEncoder().encode(errRes) {
                    _ = sendFrame(fd: fd, type: KvmWire.msgAuthResult, payload: d)
                }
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
            lock.lock()
            isPairPromptInFlight = false
            lock.unlock()

            guard approved else {
                let errRes = AuthResultMsg(ok: false, reason: "对方拒绝了配对请求", sessionToken: nil, udpPort: nil, peerId: selfPeerId, deviceName: localDeviceName, platform: "macOS", serverHmac: nil, enc: nil, screenW: nil, screenH: nil, cursorNormX: nil, cursorNormY: nil)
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
            authedSecret = req.secret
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
                let errRes = AuthResultMsg(ok: false, reason: "未配对设备", sessionToken: nil, udpPort: nil, peerId: selfPeerId, deviceName: localDeviceName, platform: "macOS", serverHmac: nil, enc: nil, screenW: nil, screenH: nil, cursorNormX: nil, cursorNormY: nil)
                if let d = try? JSONEncoder().encode(errRes) {
                    _ = sendFrame(fd: fd, type: KvmWire.msgAuthResult, payload: d)
                }
                Darwin.close(fd)
                return
            }
            let expected = KvmWire.hmacHex(secret: trusted.secret, message: "LINGYU_KVM_AUTH:\(nonce):\(auth.peerId)")
            guard KvmWire.constantTimeEquals(expected, auth.hmac) else {
                let errRes = AuthResultMsg(ok: false, reason: "密钥校验失败", sessionToken: nil, udpPort: nil, peerId: selfPeerId, deviceName: localDeviceName, platform: "macOS", serverHmac: nil, enc: nil, screenW: nil, screenH: nil, cursorNormX: nil, cursorNormY: nil)
                if let d = try? JSONEncoder().encode(errRes) {
                    _ = sendFrame(fd: fd, type: KvmWire.msgAuthResult, payload: d)
                }
                Darwin.close(fd)
                return
            }
            authedPeerId = auth.peerId
            authedPeerName = auth.deviceName.isEmpty ? trusted.deviceName : auth.deviceName
            authedPlatform = auth.platform
            authedSecret = trusted.secret
            clientNonce = auth.clientNonce ?? ""
            negotiateEnc = (auth.enc == "aes-256-gcm" && !clientNonce.isEmpty)
            role = auth.role ?? "control"

            // Update trusted.lastIP only after verified HMAC auth!
            if trusted.lastIP != remoteIP || trusted.deviceName != authedPeerName {
                var updated = trusted
                updated.lastIP = remoteIP
                updated.deviceName = authedPeerName
                lock.lock()
                trustedPeers[updated.peerId] = updated
                lock.unlock()
                onPeerTrusted?(updated)
            }
        } else {
            Darwin.close(fd)
            return
        }

        let sessionToken = KvmWire.randomHex(bytes: 16)
        let serverHmac: String? = (!authedSecret.isEmpty && !clientNonce.isEmpty)
            ? KvmWire.hmacHex(secret: authedSecret, message: "LINGYU_KVM_SERVER_AUTH:\(nonce):\(clientNonce):\(sessionToken)")
            : nil
        let sessionCipher: KvmSessionCipher? = negotiateEnc
            ? KvmSessionCipher(key: KvmWire.deriveSessionKey(secret: authedSecret, serverNonce: nonce, clientNonce: clientNonce), isHost: false)
            : nil

        let curBounds = currentUnionDisplayBounds(forceRefresh: true)
        let curCursor = CGEvent(source: nil)?.location ?? CGPoint(x: curBounds.midX, y: curBounds.midY)
        let curNormX = Float(max(0, min(1, (curCursor.x - curBounds.minX) / max(1, curBounds.width - 1))))
        let curNormY = Float(max(0, min(1, (curCursor.y - curBounds.minY) / max(1, curBounds.height - 1))))

        let okRes = AuthResultMsg(
            ok: true,
            reason: nil,
            sessionToken: sessionToken,
            udpPort: Int(KvmWire.udpPort),
            peerId: selfPeerId,
            deviceName: localDeviceName,
            platform: "macOS",
            serverHmac: serverHmac,
            enc: negotiateEnc ? "aes-256-gcm" : nil,
            screenW: Int(curBounds.width),
            screenH: Int(curBounds.height),
            cursorNormX: curNormX,
            cursorNormY: curNormY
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
            if let (mType, mPayload) = readSessionFrame(fd: fd, cipher: sessionCipher), mType == KvmWire.msgReleaseRequest {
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
        incomingRemoteIP = remoteIP
        incomingPeerId = authedPeerId
        incomingPeerName = authedPeerName
        incomingPeerPlatform = authedPlatform
        incomingSessionPrefix = sessionPrefix
        incomingSessionCipher = sessionCipher
        incomingUdpSeq = 0
        scrollRemX = 0
        scrollRemY = 0
        injectedCursorPos = curCursor
        lock.unlock()
        if oldFD >= 0 && oldFD != fd {
            incomingTcpSendQueue.async {
                Darwin.shutdown(oldFD, SHUT_RDWR)
                Darwin.close(oldFD)
            }
        }

        // Shorter timeout for active heartbeat loop
        var activeTv = timeval(tv_sec: 6, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &activeTv, socklen_t(MemoryLayout<timeval>.size))

        var controlEntered = false

        while true {
            guard let (msgType, payload) = readSessionFrame(fd: fd, cipher: sessionCipher) else { break }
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
                // Defensively re-associate/show cursor and refresh display bounds on every EnterControl
                // so prior display input switches or host sessions never leave cursor dissociated or bounds stale.
                CGAssociateMouseAndMouseCursorPosition(1)
                CGDisplayShowCursor(CGMainDisplayID())
                let freshBounds = currentUnionDisplayBounds(forceRefresh: true)
                if injectEventSource == nil {
                    let src = CGEventSource(stateID: .hidSystemState)
                    src?.localEventsSuppressionInterval = 0.0
                    injectEventSource = src
                }
                let axTrusted = AXIsProcessTrusted()
                let postTrusted = CGPreflightPostEventAccess()
                NSLog("[KVM] EnterControl from %@ (%@): axTrusted=%d postTrusted=%d bounds=%.0fx%.0f",
                      authedPeerName, remoteIP, axTrusted ? 1 : 0, postTrusted ? 1 : 0, freshBounds.width, freshBounds.height)
                onPhaseChanged?(.controlledBy(peerId: authedPeerId, peerName: authedPeerName))
                if !axTrusted || !postTrusted {
                    onAccessibilityRequired?()
                    onToast?("Mac 辅助功能/事件注入未授权，请在「系统设置 → 辅助功能」重新勾选灵屿")
                } else {
                    onToast?("\(authedPeerName) 正在控制本机\(sessionCipher != nil ? "（已加密）" : "")")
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

            case KvmWire.msgSwitchDisplay:
                if !payload.isEmpty,
                   let msg = try? JSONDecoder().decode(SwitchDisplayMsg.self, from: payload),
                   msg.switchDisplayVcp > 0 {
                    NSLog("[KVM] SwitchDisplay request from %@: vcp=0x%02X", authedPeerName, msg.switchDisplayVcp)
                    onSwitchDisplayRequested?(msg.switchDisplayVcp)
                }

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
                incomingTcpSendQueue.async { [weak self] in
                    guard let self else { return }
                    self.lock.lock()
                    let stillOpen = (self.incomingTcpFD == fd)
                    self.lock.unlock()
                    guard stillOpen else { return }
                    _ = self.sendSessionFrame(fd: fd, type: KvmWire.msgPong, payload: payload, cipher: sessionCipher)
                }

            default:
                break
            }
        }

        // Cleanup incoming session
        var shouldClearPhase = false
        var shouldClose = false
        lock.lock()
        if incomingTcpFD == fd {
            incomingTcpFD = -1
            incomingRemoteIP = ""
            incomingPeerId = ""
            incomingPeerName = ""
            incomingSessionPrefix = []
            incomingSessionCipher = nil
            shouldClearPhase = controlEntered
            shouldClose = true
        }
        lock.unlock()
        if shouldClose {
            incomingTcpSendQueue.async {
                Darwin.close(fd)
            }
        }
        releaseAllInjectedInputs()
        if shouldClearPhase {
            onPhaseChanged?(.idle)
        }
    }

    func handleReleaseRequestPayload(_ payload: Data) {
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

    func startUdpMouseReceiver() {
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
            var buf = [UInt8](repeating: 0, count: 96)
            while true {
                var src = sockaddr_in()
                var srcLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = withUnsafeMutablePointer(to: &src) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                        Darwin.recvfrom(fd, &buf, buf.count, 0, saPtr, &srcLen)
                    }
                }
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
                guard n >= 21, let self else { continue }
                let kind = buf[8]
                guard kind == 0x01 || kind == 0x02 || kind == 0x03 else { continue }

                var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                var addrCopy = src.sin_addr
                inet_ntop(AF_INET, &addrCopy, &ipBuf, socklen_t(ipBuf.count))
                let senderIP = String(cString: ipBuf)

                self.lock.lock()
                let prefix = self.incomingSessionPrefix
                let expectedIP = self.incomingRemoteIP
                let cipher = self.incomingSessionCipher
                let active = self.incomingTcpFD >= 0 && prefix.count == 8 && (expectedIP.isEmpty || senderIP == expectedIP)
                var match = active
                if match {
                    for i in 0..<8 where buf[i] != prefix[i] {
                        match = false
                        break
                    }
                }
                // If session negotiated encryption, reject unencrypted UDP packets
                if match && cipher != nil && kind != 0x03 {
                    match = false
                }
                let seq = (UInt32(buf[9]) << 24) | (UInt32(buf[10]) << 16) | (UInt32(buf[11]) << 8) | UInt32(buf[12])
                let seqDelta = seq &- self.incomingUdpSeq
                if match && seq > self.incomingUdpSeq && seqDelta < 1_000_000 {
                    // Wait to advance incomingUdpSeq until AEAD verifies if encrypted
                    if cipher == nil {
                        self.incomingUdpSeq = seq
                    }
                } else {
                    match = false
                }
                self.lock.unlock()
                guard match else { continue }

                if kind == 0x03 {
                    guard let cipher, let (nx, ny) = cipher.openUdpMouse(buf, length: n) else { continue }
                    self.lock.lock()
                    if seq > self.incomingUdpSeq { self.incomingUdpSeq = seq }
                    self.lock.unlock()
                    self.injectMouseMoveAbs(nx: nx, ny: ny)
                } else {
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
    }

}
