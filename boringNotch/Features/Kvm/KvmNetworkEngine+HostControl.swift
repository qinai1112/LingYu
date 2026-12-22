import AppKit
import ApplicationServices
import Combine
import CryptoKit
import Darwin
import Defaults
import Foundation

extension KvmNetworkAndInputEngine {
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
        hostUdpFlushTimerRunning = false
        let hbTmr = hostHeartbeatTimer; hostHeartbeatTimer = nil
        let cipher = hostSessionCipher; hostSessionCipher = nil
        hostSessionPrefix = []
        hostMouseDirty = false
        lock.unlock()

        flushTmr?.cancel()
        hbTmr?.cancel()

        // Never block @MainActor with hostTcpSendQueue.sync; drain & close FD on serial queue to prevent UAF!
        if tcpFD >= 0 || udpFD >= 0 {
            let leavePayload: Data
            if let vcp = switchBackVcp, vcp > 0,
               let d = try? JSONEncoder().encode(LeaveControlMsg(switchDisplayVcp: vcp)) {
                leavePayload = d
            } else {
                leavePayload = Data()
            }
            hostTcpSendQueue.async { [weak self] in
                var leaveSent = false
                if sendLeave && tcpFD >= 0, let self {
                    leaveSent = self.sendSessionFrame(fd: tcpFD, type: KvmWire.msgLeaveControl, payload: leavePayload, cipher: cipher)
                }
                if tcpFD >= 0 {
                    Darwin.shutdown(tcpFD, SHUT_RDWR)
                    Darwin.close(tcpFD)
                }
                if udpFD >= 0 {
                    Darwin.close(udpFD)
                }
                // Only run local fallback DDC switch if peer did NOT receive LEAVE_CONTROL (avoids dual-end I2C collision)
                if !leaveSent, let vcp = switchBackVcp, vcp > 0 {
                    self?.onSwitchDisplayRequested?(vcp)
                }
            }
        } else if let vcp = switchBackVcp, vcp > 0 {
            onSwitchDisplayRequested?(vcp)
        }

        stopHostEventTap()

        if wasActive {
            onPhaseChanged?(.idle)
        }
    }

    /// Ask the peer that is currently controlling THIS Mac to release control back to itself,
    /// AND immediately drop the local incoming session so Mac's UI transitions to Idle in 0ms!
    func requestRemoteRelease(switchBackVcp: Int, reason: String) {
        lock.lock()
        let inFD = incomingTcpFD
        let wasControlled = inFD >= 0
        let cipher = incomingSessionCipher
        incomingTcpFD = -1
        incomingRemoteIP = ""
        incomingPeerId = ""
        incomingPeerName = ""
        incomingSessionPrefix = []
        incomingSessionCipher = nil
        lock.unlock()

        if inFD >= 0 {
            let msg = ReleaseRequestMsg(switchDisplayVcp: switchBackVcp, reason: reason)
            let data = try? JSONEncoder().encode(msg)
            incomingTcpSendQueue.async { [weak self] in
                if let data, let self {
                    _ = self.sendSessionFrame(fd: inFD, type: KvmWire.msgReleaseRequest, payload: data, cipher: cipher)
                }
                Darwin.shutdown(inFD, SHUT_RDWR)
                Darwin.close(inFD)
            }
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
        let outCipher = hostSessionCipher
        let inFD = incomingTcpFD
        let inCipher = incomingSessionCipher
        lock.unlock()
        guard clipOn else { return }

        if outFD >= 0 {
            hostTcpSendQueue.async { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let valid = (self.hostTcpFD == outFD && self.hostConnected)
                self.lock.unlock()
                guard valid else { return }
                _ = self.sendSessionFrame(fd: outFD, type: KvmWire.msgClipboardText, payload: utf8, cipher: outCipher)
            }
        } else if inFD >= 0 {
            incomingTcpSendQueue.async { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let valid = (self.incomingTcpFD == inFD)
                self.lock.unlock()
                guard valid else { return }
                _ = self.sendSessionFrame(fd: inFD, type: KvmWire.msgClipboardText, payload: utf8, cipher: inCipher)
            }
        }
    }

    func hostConnectionLoop(generation: Int, secret: String, waitForBoot: Bool) {
        var attempt = 0
        let bootDeadline = CFAbsoluteTimeGetCurrent() + 180.0 // Exact 3-minute wall-clock deadline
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

                    let clientNonce = KvmWire.randomHex(bytes: 16)
                    let hmac = KvmWire.hmacHex(secret: secret, message: "LINGYU_KVM_AUTH:\(challenge.nonce):\(selfPeerId)")
                    let auth = AuthMsg(
                        peerId: selfPeerId,
                        deviceName: localDeviceName,
                        platform: "macOS",
                        hmac: hmac,
                        role: "control",
                        clientNonce: clientNonce,
                        enc: "aes-256-gcm"
                    )

                    if let authData = try? JSONEncoder().encode(auth),
                       sendFrame(fd: fd, type: KvmWire.msgAuth, payload: authData),
                       let (rType, rPayload) = readFrame(fd: fd),
                       rType == KvmWire.msgAuthResult,
                       let res = try? JSONDecoder().decode(AuthResultMsg.self, from: rPayload) {

                        if !res.ok {
                            Darwin.close(fd)
                            let reason = res.reason ?? "对方拒绝连接（请重新配对）"
                            onToast?("无法接管 \(peerName)：\(reason)")
                            stopHostControl(sendLeave: false, switchBackVcp: nil)
                            return
                        }

                        if let token = res.sessionToken, token.count >= 16 {
                            // Mutual authentication check whenever server supports serverHmac (v4.2+)
                            if let serverHmac = res.serverHmac {
                                let expectedServerHmac = KvmWire.hmacHex(
                                    secret: secret,
                                    message: "LINGYU_KVM_SERVER_AUTH:\(challenge.nonce):\(clientNonce):\(token)"
                                )
                                guard KvmWire.constantTimeEquals(expectedServerHmac, serverHmac) else {
                                    Darwin.close(fd)
                                    onToast?("安全校验失败：目标主机身份验证未通过，已中断连接")
                                    stopHostControl(sendLeave: false, switchBackVcp: nil)
                                    return
                                }
                            }

                            let cipher: KvmSessionCipher? = (res.enc == "aes-256-gcm")
                                ? KvmSessionCipher(key: KvmWire.deriveSessionKey(secret: secret, serverNonce: challenge.nonce, clientNonce: clientNonce), isHost: true)
                                : nil

                            let prefix = Array(KvmWire.hexToBytes(token).prefix(8))
                            let targetUdp = res.udpPort ?? udpPort
                            let udpFD = openHighPriorityUdpSocket(targetIP: ip, port: UInt16(targetUdp))

                            let enterMsg = EnterControlMsg(mapCmdToCtrl: mapCmd, invertScroll: invScroll)
                            if let enterData = try? JSONEncoder().encode(enterMsg) {
                                _ = sendSessionFrame(fd: fd, type: KvmWire.msgEnterControl, payload: enterData, cipher: cipher)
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
                            hostSessionCipher = cipher
                            hostUdpSeq = 0
                            if let rw = res.screenW, let rh = res.screenH, rw >= 640, rh >= 480 {
                                hostScreenW = Float(rw)
                                hostScreenH = Float(rh)
                            }
                            if let cnx = res.cursorNormX, let cny = res.cursorNormY,
                               cnx >= 0, cnx <= 1, cny >= 0, cny <= 1 {
                                hostNormX = cnx
                                hostNormY = cny
                                hostMouseDirty = false
                            }
                            // Update trusted.lastIP now that mutual auth succeeded
                            var updatedTrusted: KvmTrustedPeer?
                            if var trusted = trustedPeers[peerId], trusted.lastIP != ip {
                                trusted.lastIP = ip
                                trustedPeers[peerId] = trusted
                                updatedTrusted = trusted
                            }
                            hostConnected = true
                            hostLastPongTime = CFAbsoluteTimeGetCurrent()
                            let shouldAutoSwitchOnBoot = waitForBoot && linkDisplaySwitch
                            let bootRemoteVcp = remoteInputSourceVcp
                            lock.unlock()

                            if let updatedTrusted {
                                onPeerTrusted?(updatedTrusted)
                            }

                            if waitForBoot {
                                startHostEventTap()
                            }
                            startHostTimers(generation: generation)
                            onPhaseChanged?(.controlling(peerId: peerId, peerName: peerName))
                            if shouldAutoSwitchOnBoot && bootRemoteVcp > 0 {
                                onSwitchDisplayRequested?(bootRemoteVcp)
                            }
                            let encLabel = cipher != nil ? "（已加密）" : ""
                            onToast?(waitForBoot ? "已自动连接并接管 \(peerName) 键鼠\(encLabel)" : "已接管 \(peerName) 键鼠\(encLabel)")

                            // Read loop for PONG, clipboard sync, and RELEASE_REQUEST from remote
                            while true {
                                guard let (mType, mPayload) = readSessionFrame(fd: fd, cipher: cipher) else { break }
                                switch mType {
                                case KvmWire.msgPong:
                                    lock.lock()
                                    hostLastPongTime = CFAbsoluteTimeGetCurrent()
                                    lock.unlock()
                                    if mPayload.count == 8 {
                                        let sent = mPayload.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).bigEndian }
                                        let now = UInt64(Date().timeIntervalSince1970 * 1000)
                                        if now >= sent && now - sent < 6500 { onLatency?(Int(now - sent)) }
                                    }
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
                            var shouldCloseNow = false
                            lock.lock()
                            let stillActive = isHostActive && hostReconnectGeneration == generation
                            hostConnected = false
                            if hostTcpFD == fd {
                                hostTcpFD = -1
                                hostSessionCipher = nil
                                shouldCloseNow = true
                            }
                            let closeUdpFD = (hostUdpFD == udpFD) ? udpFD : -1
                            if hostUdpFD == udpFD { hostUdpFD = -1 }
                            hostUdpFlushTimer?.cancel(); hostUdpFlushTimer = nil
                            hostUdpFlushTimerRunning = false
                            hostHeartbeatTimer?.cancel(); hostHeartbeatTimer = nil
                            lock.unlock()

                            if shouldCloseNow || closeUdpFD >= 0 {
                                hostTcpSendQueue.async {
                                    if shouldCloseNow { Darwin.close(fd) }
                                    if closeUdpFD >= 0 { Darwin.close(closeUdpFD) }
                                }
                            }

                            if !stillActive { return }
                            onToast?("与 \(peerName) 连接断开 · 已自动归还本机键鼠")
                            stopHostControl(sendLeave: false, switchBackVcp: nil)
                            return
                        }
                    }
                }
                Darwin.close(fd)
            }

            if !waitForBoot && attempt >= 2 {
                onToast?("无法连接 \(peerName)（请确认对方灵屿在线）")
                stopHostControl(sendLeave: false, switchBackVcp: nil)
                return
            }

            // Wait for remote PC boot into Lock Screen (strict 180s wall-clock deadline)
            if waitForBoot && CFAbsoluteTimeGetCurrent() >= bootDeadline {
                onToast?("等待 \(peerName) 上线超时（已等 3 分钟）· 已取消等待")
                stopHostControl(sendLeave: false, switchBackVcp: nil)
                return
            }
            usleep(500_000)
        }
    }

    func openHighPriorityUdpSocket(targetIP: String, port: UInt16) -> Int32 {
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

    func startHostTimers(generation: Int) {
        // 1.5s TCP heartbeat (unchanged wire protocol & timeout behavior)
        let hbTmr = DispatchSource.makeTimerSource(queue: netQueue)
        hbTmr.schedule(deadline: .now() + 1.5, repeating: 1.5, leeway: .milliseconds(200))
        hbTmr.setEventHandler { [weak self] in
            guard let self else { return }
            let start = ProcessInfo.processInfo.systemUptime
            RuntimeDiagnostics.shared.recordTimerCallback()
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
            self.enqueueHostFrame(fd: fd, type: KvmWire.msgPing, payload: data)
            let elapsedMs = (ProcessInfo.processInfo.systemUptime - start) * 1000.0
            RuntimeDiagnostics.shared.recordModuleExecution(
                id: "kvm.heartbeat",
                displayName: "跨机键鼠心跳",
                localMs: elapsedMs,
                totalMs: elapsedMs,
                includesExternalWait: false
            )
        }

        if Self.useOnDemandMouseFlush {
            // Zero-idle mouse timer: armed strictly on demand when cursor actually moves
            lock.lock()
            hostUdpFlushTimer?.cancel()
            hostUdpFlushTimer = nil
            hostUdpFlushTimerRunning = false
            hostHeartbeatTimer?.cancel()
            hostHeartbeatTimer = hbTmr
            lock.unlock()
            hbTmr.resume()
        } else {
            // Legacy 5ms always-on rollback path
            let flushTmr = DispatchSource.makeTimerSource(queue: netQueue)
            flushTmr.schedule(deadline: .now() + .milliseconds(5), repeating: .milliseconds(5), leeway: .milliseconds(1))
            flushTmr.setEventHandler { [weak self] in
                self?.flushPendingMouseDelta(generation: generation, fromTimer: true)
            }
            lock.lock()
            hostUdpFlushTimer?.cancel()
            hostHeartbeatTimer?.cancel()
            hostUdpFlushTimer = flushTmr
            hostUdpFlushTimerRunning = true
            hostHeartbeatTimer = hbTmr
            lock.unlock()
            flushTmr.resume()
            hbTmr.resume()
        }
    }

    func armOnDemandMouseFlush(generation: Int) {
        netQueue.async { [weak self] in
            guard let self else { return }
            // Send first movement frame immediately (0ms added latency)
            self.flushPendingMouseDelta(generation: generation, fromTimer: false)

            self.lock.lock()
            let stillValid = self.isHostActive && self.hostReconnectGeneration == generation && self.hostConnected
            if !stillValid {
                self.hostUdpFlushTimer?.cancel()
                self.hostUdpFlushTimer = nil
                self.hostUdpFlushTimerRunning = false
                self.lock.unlock()
                return
            }
            // Start 5ms coalescing timer for subsequent continuous motion; auto-stops once mouse rests
            let flushTmr = DispatchSource.makeTimerSource(queue: self.netQueue)
            flushTmr.schedule(deadline: .now() + .milliseconds(5), repeating: .milliseconds(5), leeway: .milliseconds(1))
            flushTmr.setEventHandler { [weak self] in
                self?.flushPendingMouseDelta(generation: generation, fromTimer: true)
            }
            self.hostUdpFlushTimer?.cancel()
            self.hostUdpFlushTimer = flushTmr
            self.hostUdpFlushTimerRunning = true
            self.lock.unlock()
            flushTmr.resume()
        }
    }

    func enqueueHostFrame(fd: Int32, type: UInt8, payload: Data) {
        hostTcpSendQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let valid = (self.hostTcpFD == fd && self.hostConnected)
            let cipher = self.hostSessionCipher
            self.lock.unlock()
            guard valid else { return }
            _ = self.sendSessionFrame(fd: fd, type: type, payload: payload, cipher: cipher)
        }
    }

    func flushPendingMouseDelta(generation: Int, fromTimer: Bool = true) {
        lock.lock()
        guard isHostActive && hostReconnectGeneration == generation && hostConnected else {
            if Self.useOnDemandMouseFlush && fromTimer {
                hostUdpFlushTimer?.cancel()
                hostUdpFlushTimer = nil
                hostUdpFlushTimerRunning = false
            }
            lock.unlock()
            return
        }
        if !hostMouseDirty {
            if Self.useOnDemandMouseFlush && fromTimer {
                // Mouse is stationary and final frame has been delivered -> stop 5ms timer (0% idle wakeups)
                hostUdpFlushTimer?.cancel()
                hostUdpFlushTimer = nil
                hostUdpFlushTimerRunning = false
            }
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
        let cipher = hostSessionCipher
        lock.unlock()

        if udpFD >= 0 && prefix.count == 8 {
            if let cipher, let encPkt = cipher.sealUdpMouse(prefix: prefix, seq: seq, nx: nx, ny: ny) {
                let sent = encPkt.withUnsafeBytes { Darwin.send(udpFD, $0.baseAddress!, encPkt.count, 0) }
                if sent == encPkt.count { return }
            } else if cipher == nil {
                var pkt = [UInt8](repeating: 0, count: 24)
                for i in 0..<8 { pkt[i] = prefix[i] }
                pkt[8] = 0x02 // Normalized absolute cursor [0..1]
                pkt[9] = UInt8((seq >> 24) & 0xFF)
                pkt[10] = UInt8((seq >> 16) & 0xFF)
                pkt[11] = UInt8((seq >> 8) & 0xFF)
                pkt[12] = UInt8(seq & 0xFF)
                writeBEFloat32(nx, into: &pkt, offset: 13)
                writeBEFloat32(ny, into: &pkt, offset: 17)
                let sent = pkt.withUnsafeBytes { Darwin.send(udpFD, $0.baseAddress!, 24, 0) }
                if sent == 24 { return }
            }
        }

        // TCP fallback if UDP socket unavailable
        if tcpFD >= 0 {
            var payload = [UInt8](repeating: 0, count: 8)
            writeBEFloat32(nx, into: &payload, offset: 0)
            writeBEFloat32(ny, into: &payload, offset: 4)
            enqueueHostFrame(fd: tcpFD, type: KvmWire.msgMouseMoveAbsTcp, payload: Data(payload))
        }
    }

    // MARK: - Host Event Tap (Swallows All Local Mac Mouse/Keyboard Input)

    static func buildHostTapEventMask() -> CGEventMask {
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

    func startHostEventTap() {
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

    func runHostEventTapLoop() {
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

    func stopHostEventTap() {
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

    func handleHostTapEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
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
                    let shouldArm = Self.useOnDemandMouseFlush && !hostUdpFlushTimerRunning
                    let gen = hostReconnectGeneration
                    if shouldArm {
                        hostUdpFlushTimerRunning = true
                    }
                    lock.unlock()
                    if shouldArm {
                        armOnDemandMouseFlush(generation: gen)
                    }
                }
            }
            return nil // Swallowed!

        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp:
            if connected && tcpFD >= 0 {
                // Ensure final cursor position arrives before button click/release
                lock.lock()
                let dirtyBeforeClick = hostMouseDirty
                let gen = hostReconnectGeneration
                lock.unlock()
                if dirtyBeforeClick {
                    flushPendingMouseDelta(generation: gen, fromTimer: false)
                }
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
                enqueueHostFrame(fd: tcpFD, type: KvmWire.msgMouseButton, payload: payload)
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
                let signY: Int32 = (invScroll && targetIsWin) ? -1 : 1
                // Windows MOUSEEVENTF_HWHEEL has opposite horizontal sign convention vs macOS axis2
                let signX: Int32 = targetIsWin ? (invScroll ? 1 : -1) : 1
                var bytes = [UInt8](repeating: 0, count: 8)
                writeBEInt32(rawY * signY, into: &bytes, offset: 0)
                writeBEInt32(rawX * signX, into: &bytes, offset: 4)
                enqueueHostFrame(fd: tcpFD, type: KvmWire.msgMouseWheel, payload: Data(bytes))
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
                    if hid == 0x39 {
                        // macOS reports CapsLock as a latch toggle; pulse Down + Up so Windows toggles cleanly without sticking!
                        sendKeyHid(tcpFD: tcpFD, hid: 0x39, isDown: true)
                        sendKeyHid(tcpFD: tcpFD, hid: 0x39, isDown: false)
                    } else {
                        let isDown = (newRaw & bit) != 0
                        sendKeyHid(tcpFD: tcpFD, hid: hid, isDown: isDown)
                    }
                }
            }
            return nil

        default:
            return nil
        }
    }

    func sendKeyHid(tcpFD: Int32, hid rawHid: UInt16, isDown: Bool) {
        lock.lock()
        let doRemap = mapCmdToCtrl && (hostTargetPlatform != "macOS")
        lock.unlock()
        let hid = KvmHidMap.remapHidCrossPlatform(rawHid, mapCmdToCtrl: doRemap)
        let payload = Data([UInt8((hid >> 8) & 0xFF), UInt8(hid & 0xFF), isDown ? 1 : 0, 0])
        enqueueHostFrame(fd: tcpFD, type: KvmWire.msgKeyEvent, payload: payload)
    }

}
