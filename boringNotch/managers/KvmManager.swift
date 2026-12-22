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

// MARK: - MainActor SwiftUI Coordinator

@MainActor
final class KvmManager: ObservableObject {
    static let shared = KvmManager()

    @Published var discoveredPeers: [KvmDiscoveredPeer] = []
    @Published var trustedPeers: [KvmTrustedPeer] = []
    @Published var roundTrip: Int?
    @Published var lastClipboardSync: Date?
    @Published var lastDisplayResult = "尚未请求切换"
    @Published var nicknames = UserDefaults.standard.dictionary(forKey:"ly.kvm.alias") as? [String:String] ?? [:] {
        didSet { UserDefaults.standard.set(nicknames,forKey:"ly.kvm.alias") }
    }
    func displayName(_ id: String, _ fallback: String) -> String {
        guard let value = nicknames[id], !value.isEmpty else { return fallback }
        return value
    }
    private func reportDisplay(_ ok: Bool) {
        lastDisplayResult = ok ? "已发送切换指令" : "切换失败，请检查 DDC 与输入源"
        if !ok { showToast(lastDisplayResult) }
    }
    @Published var phase: KvmControlPhase = .idle
    @Published var statusBanner: String?
    @Published var pendingPairPrompt: KvmPendingPairPrompt?

    private let engine: KvmNetworkAndInputEngine
    private var bannerClearTask: Task<Void, Never>?
    private var observingClipboard = false
    private var lastPasteboardChangeCount: Int = NSPasteboard.general.changeCount
    private var lastRemoteClipboardHash: String = ""
    private var pairCompletionHandler: ((Bool) -> Void)?

    var isAccessibilityGranted: Bool {
        AXIsProcessTrusted() && CGPreflightPostEventAccess()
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

    var selfPeerIdValue: String {
        engine.selfPeerId
    }

    func trustedSecret(forPeerId peerId: String) -> String? {
        trustedPeers.first(where: { $0.peerId == peerId })?.secret
    }

    func trustedPeerSecretsMap() -> [String: String] {
        Dictionary(uniqueKeysWithValues: trustedPeers.map { ($0.peerId, $0.secret) })
    }

    func startIfEnabled() {
        syncConfigToEngine()
        if Defaults[.kvmEnabled] {
            engine.start()
        } else {
            stopSynchronously()
        }
    }

    func stopSynchronously() {
        stopClipboardSyncLoop()
        engine.stopSynchronously()
        phase = .idle
    }

    func releaseControlForSystemSleepOrLock() {
        if isControllingRemote {
            engine.stopHostControl(sendLeave: true, switchBackVcp: nil)
        } else if isBeingControlled {
            engine.requestRemoteRelease(switchBackVcp: 0, reason: "sleep")
        }
    }

    func handleSystemWake() {
        guard Defaults[.kvmEnabled] else { return }
        engine.probePeersNow()
    }

    func refreshPeersNow() {
        engine.probePeersNow()
    }

    func refreshDisplayBounds() {
        engine.refreshDisplayBoundsNow()
    }

    func syncConfigToEngine() {
        if isActiveSession && Defaults[.kvmEnabled] && Defaults[.kvmSyncClipboard] {
            startClipboardSyncLoop()
        } else {
            stopClipboardSyncLoop()
        }
        let map = Dictionary(uniqueKeysWithValues: trustedPeers.map { ($0.peerId, $0) })
        engine.updateConfig(
            trusted: map,
            mapCmd: Defaults[.kvmMapCmdToCtrl],
            invert: Defaults[.kvmInvertScroll],
            clipSync: Defaults[.kvmSyncClipboard],
            linkDisplay: Defaults[.kvmLinkDisplaySwitch],
            localInputVcp: Defaults[.kvmLocalInputSource],
            remoteInputVcp: Defaults[.kvmRemoteInputSource],
            onlyPaired: Defaults[.kvmOnlyPairedMode]
        )
        QuickTransferManager.shared.syncSecurityConfigToServer()
    }

    func notifyShutdownToRemoteIfControlled() {
        if isBeingControlled {
            let vcp = Defaults[.kvmLinkDisplaySwitch] ? Defaults[.kvmRemoteInputSource] : 0
            engine.requestRemoteRelease(switchBackVcp: vcp, reason: "shutdown")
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
                        self.reportDisplay(await XPCHelperClient.shared.setExternalDisplayInputSource(remoteVcp))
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
                    self.reportDisplay(await XPCHelperClient.shared.setExternalDisplayInputSource(remoteVcp))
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

    // MARK: - Clipboard Sync Loop (Active Session Only -> 0Hz Idle Wakeups)

    private static let concealedPasteboardTypes: Set<NSPasteboard.PasteboardType> = [
        NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"),
        NSPasteboard.PasteboardType("org.nspasteboard.TransientType"),
        NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType"),
        NSPasteboard.PasteboardType("com.agilebits.onepassword"),
        NSPasteboard.PasteboardType("de.petermaurer.TransientPasteboardType")
    ]

    private func startClipboardSyncLoop() {
        guard !observingClipboard, Defaults[.kvmEnabled], Defaults[.kvmSyncClipboard], isActiveSession else { return }
        observingClipboard = true
        lastPasteboardChangeCount = NSPasteboard.general.changeCount
        PasteboardChanges.shared.observe(.kvm) { [weak self] count in
            guard let self, self.isActiveSession, Defaults[.kvmEnabled], Defaults[.kvmSyncClipboard],
                  count != self.lastPasteboardChangeCount else { return }
            self.lastPasteboardChangeCount = count
            let pb = NSPasteboard.general
            guard Set(pb.types ?? []).isDisjoint(with: Self.concealedPasteboardTypes),
                  let text = pb.string(forType: .string), !text.isEmpty else { return }
            if KvmWire.sha256Hex(text) != self.lastRemoteClipboardHash {
                self.engine.sendClipboardTextIfConnected(text)
            }
            self.lastRemoteClipboardHash = ""
        }
    }

    private func stopClipboardSyncLoop() {
        PasteboardChanges.shared.remove(.kvm)
        observingClipboard = false
    }

    // MARK: - Persistence & Engine Callbacks

    private func bindEngineCallbacks() {
        engine.onPeersUpdated = { [weak self] peers in
            Task { @MainActor in
                self?.discoveredPeers = peers
            }
        }
        engine.onLatency = { [weak self] ms in
            Task { @MainActor in
                guard let self, case .controlling(let id,let peer) = self.phase else { return }
                if self.roundTrip == nil {
                    let name = self.displayName(id,peer)
                    self.showToast("已连接 · " + name)
                    UserDefaults.standard.set(Date(),forKey:"ly.kvm.last."+id)
                    ActionFeedbackCenter.shared.reportSuccess(id:"kvm.connected",title:"已连接 " + name,mirrorToClosedNotch:true)
                }
                if self.roundTrip != ms { self.roundTrip = ms }
            }
        }
        engine.onPhaseChanged = { [weak self] newPhase in
            Task { @MainActor in
                guard let self else { return }
                if self.phase != newPhase {
                    self.roundTrip = nil
                    self.lastClipboardSync = nil
                    if case .controlledBy(let id,let peer) = newPhase {
                        UserDefaults.standard.set(Date(),forKey:"ly.kvm.last."+id)
                        if self.isAccessibilityGranted {
                            self.showToast("键鼠来自 " + self.displayName(id,peer))
                        }
                    }
                }
                self.phase = newPhase
                if newPhase == .idle {
                    self.stopClipboardSyncLoop()
                } else {
                    self.startClipboardSyncLoop()
                }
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
                if pb.setString(text, forType: .string) { self.lastClipboardSync = Date() }
                self.lastPasteboardChangeCount = pb.changeCount
            }
        }
        engine.onSwitchDisplayRequested = { [weak self] vcp in
            Task { @MainActor in
                let ok = await XPCHelperClient.shared.setExternalDisplayInputSource(vcp)
                self?.reportDisplay(ok)
                await MediaDeckManager.shared.refreshDisplay(forceHardwareRead: true)
            }
        }
        engine.onAccessibilityRequired = {
            Task { @MainActor in
                let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                _ = AXIsProcessTrustedWithOptions(opts)
                _ = CGRequestPostEventAccess()
            }
        }
    }

    private func presentNativePairingAlert(_ prompt: KvmPendingPairPrompt) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "收到局域网跨机控制配对请求"
        alert.informativeText = "请求设备：\(prompt.deviceName)（\(prompt.platform)）\n6 位核对码：\(prompt.pin)\n\n⚠️ 为防误按回车，默认选项为「拒绝」。仅确认是本人设备后点击「允许信任并配对」。"
        // Default first button is REJECT so accidental Enter/Space while typing NEVER grants control!
        alert.addButton(withTitle: "拒绝")
        alert.addButton(withTitle: "允许信任并配对")
        let response = alert.runModal()
        resolveIncomingPairing(approved: response == .alertSecondButtonReturn)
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
