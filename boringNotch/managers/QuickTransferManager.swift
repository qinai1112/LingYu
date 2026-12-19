//
//  QuickTransferManager.swift
//  boringNotch
//
//  Client-side state machine for the 8th notch tab ("快传"):
//  - Controls the unsandboxed LAN HTTP server in BoringNotchXPCHelper.
//  - Strictly OFF by default on app launch (zero background timers, zero open ports, 0% CPU/GPU).
//  - Supports bidirectional streaming file transfer (Phone <-> Mac) and text/link sharing,
//    live transfer progress polling while running, QR code rendering, and Finder integration.
//

import AppKit
import Combine
import Defaults
import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct QuickTransferPeer: Identifiable, Codable, Equatable {
    let peerId: String
    let deviceName: String
    let platform: String
    let ip: String
    let port: Int
    let lastSeen: Double

    var id: String { peerId }
    var baseURL: String { "http://\(ip):\(port)" }
    var platformBadge: String {
        platform.lowercased() == "windows" ? "Win" : "Mac"
    }
}

struct QuickTransferItem: Identifiable, Codable, Equatable {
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

    var isFile: Bool {
        kind == "receivedFile" || kind == "sharedFile"
    }

    var isFromPhone: Bool {
        kind == "receivedFile" || kind == "receivedText"
    }

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
    }

    var detectedURL: URL? {
        guard let text else { return nil }
        let pattern = #"https?://[^\s]+"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text) else {
            return nil
        }
        return URL(string: String(text[range]))
    }

    var formattedTime: String {
        let date = Date(timeIntervalSince1970: timestamp)
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: date)
    }
}

struct QuickTransferProgress: Codable, Equatable {
    let id: String
    /// "upload" (Phone -> Mac) | "download" (Mac -> Phone)
    let direction: String
    let fileName: String
    let transferredBytes: Int64
    let totalBytes: Int64
    let progress: Double
    let updatedAt: Double

    var isPhoneToMac: Bool {
        direction == "upload"
    }

    var percentageText: String {
        "\(Int(round(min(1.0, max(0.0, progress)) * 100)))%"
    }

    var sizeSummary: String {
        let cur = ByteCountFormatter.string(fromByteCount: transferredBytes, countStyle: .file)
        let tot = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
        return "\(cur) / \(tot)"
    }
}

private struct LanTransferSnapshotPayload: Codable {
    let running: Bool
    let url: String
    let ip: String
    let port: Int
    let saveDir: String
    let revision: Int
    let activeTransfer: QuickTransferProgress?
    let items: [QuickTransferItem]
    let peers: [QuickTransferPeer]?
}

enum PendingTransferPayload: Equatable {
    case files([URL])
    case text(String)

    var headerPrompt: String {
        switch self {
        case .files(let urls):
            return urls.count == 1 ? "发送文件给谁？" : "发送 \(urls.count) 项给谁？"
        case .text:
            return "发送文字给谁？"
        }
    }

    var summaryTitle: String {
        switch self {
        case .files(let urls):
            guard let first = urls.first else { return "" }
            return urls.count == 1 ? first.lastPathComponent : "\(first.lastPathComponent) 等 \(urls.count) 项"
        case .text(let str):
            let flat = str.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            return flat.count > 26 ? String(flat.prefix(26)) + "…" : flat
        }
    }
}

@MainActor
final class QuickTransferManager: ObservableObject {
    static let shared = QuickTransferManager()

    static let defaultPort: Int = 18765

    @Published private(set) var isRunning: Bool = false
    @Published private(set) var isBusyToggling: Bool = false
    @Published private(set) var serverURL: String = ""
    @Published private(set) var serverIP: String = ""
    @Published private(set) var serverPort: Int = 0
    @Published private(set) var saveDirPath: String = ""
    @Published private(set) var qrImage: NSImage? = nil
    @Published private(set) var items: [QuickTransferItem] = []
    @Published private(set) var peers: [QuickTransferPeer] = []
    @Published private(set) var activeTransfer: QuickTransferProgress? = nil

    @Published private(set) var statusBanner: String? = nil
    @Published private(set) var statusIsError: Bool = false
    @Published private(set) var closedNotchToast: String? = nil

    @Published var isComposingText: Bool = false
    @Published var draftText: String = ""
    @Published var wantsKeyboardFocus: Bool = false
    @Published private(set) var pendingPayload: PendingTransferPayload? = nil

    private var pollTask: Task<Void, Never>?
    private var statusClearTask: Task<Void, Never>?
    private var hasPickerInteractionLock: Bool = false
    private var closedToastTask: Task<Void, Never>?
    private var seenItemIds: Set<String> = []
    private var hasSeededSeenIds: Bool = false

    private var historyFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("boringNotch/transfer_history.json")
    }

    private init() {
        // Strictly OFF by default on app launch — zero timers, zero network sockets.
        loadHistoryFromDisk()
    }

    func onViewAppear() {
        if isRunning {
            probePeers()
        } else {
            loadHistoryFromDisk()
        }
    }

    private func loadHistoryFromDisk() {
        guard let data = try? Data(contentsOf: historyFileURL),
              let decoded = try? JSONDecoder().decode([QuickTransferItem].self, from: data) else {
            return
        }
        let trimmed = Array(decoded.prefix(60))
        if items != trimmed {
            items = trimmed
        }
        for item in trimmed {
            seenItemIds.insert(item.id)
        }
        hasSeededSeenIds = true
    }

    private func saveHistoryToDisk() {
        let snapshot = items
        let url = historyFileURL
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: url, options: .atomic)
        }
    }

    var shouldShowClosedBanner: Bool {
        activeTransfer != nil || closedNotchToast != nil
    }

    // MARK: - Server Lifecycle

    func toggleServer() {
        if isRunning {
            stopServer()
        } else {
            startServer()
        }
    }

    func startServer(completion: ((Bool) -> Void)? = nil) {
        guard !isBusyToggling else {
            completion?(isRunning)
            return
        }
        if isRunning {
            completion?(true)
            return
        }

        isBusyToggling = true
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            await self.pushSecurityConfigNow()
            let info = await XPCHelperClient.shared.startLanTransferServer(preferredPort: Self.defaultPort)
            self.isBusyToggling = false

            guard let info, info["ok"] == "1", let url = info["url"], !url.isEmpty else {
                let err = info?["error"]?.isEmpty == false ? info!["error"]! : "启动快传服务失败"
                self.isRunning = false
                self.showStatus(err, isError: true)
                completion?(false)
                return
            }

            self.serverURL = url
            self.serverIP = info["ip"] ?? ""
            self.serverPort = Int(info["port"] ?? "0") ?? 0
            self.saveDirPath = info["saveDir"] ?? ""
            self.qrImage = ImageToolsManager.generateQRCodeImage(from: url)
            self.isRunning = true

            if self.serverIP == "127.0.0.1" {
                self.showStatus("未检测到局域网连接，请检查 Wi-Fi/网线", isError: true)
            } else {
                self.showStatus("快传已开启 · 电脑自动发现 / 手机扫码连")
            }

            await self.refreshStateOnce()
            self.startPollingWhileRunning()
            completion?(true)
        }
    }

    private var pendingSendIDs = Set<String>()
    private var snapshotGeneration: UInt = 0

    private func clearTransferProgress() {
        snapshotGeneration &+= 1
        if let current = activeTransfer {
            ActionFeedbackCenter.shared.dismissProgress(id: "transfer.active.\(current.id)")
        }
        activeTransfer = nil
        for id in pendingSendIDs { ActionFeedbackCenter.shared.dismissProgress(id: id) }
        pendingSendIDs.removeAll()
    }

    func stopServer() {
        clearTransferProgress()
        pollTask?.cancel()
        pollTask = nil
        setPendingPayload(nil)
        isComposingText = false
        releaseKeyboardFocus()

        isBusyToggling = true
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            _ = await XPCHelperClient.shared.stopLanTransferServer()
            self.isBusyToggling = false
            self.isRunning = false
            self.activeTransfer = nil
            self.closedNotchToast = nil
            self.serverURL = ""
            self.serverPort = 0
            self.qrImage = nil
            self.peers = []
            self.showStatus("服务已关闭 · 零资源占用")
        }
    }

    func stopServerSynchronously() {
        clearTransferProgress()
        pollTask?.cancel()
        pollTask = nil
        if isRunning {
            XPCHelperClient.shared.stopLanTransferServerSynchronously()
            isRunning = false
        }
    }

    // MARK: - Polling (ONLY runs while isRunning == true)

    private func startPollingWhileRunning() {
        pollTask?.cancel()
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self = self, self.isRunning else { break }
                let delayMs: UInt64 = (self.activeTransfer != nil) ? 240 : 1100
                try? await Task.sleep(for: .milliseconds(delayMs))
                if Task.isCancelled || !self.isRunning { break }
                await self.refreshStateOnce()
            }
        }
    }

    private func refreshStateOnce() async {
        let totalStart = ProcessInfo.processInfo.systemUptime
        RuntimeDiagnostics.shared.recordTimerCallback()
        let generation = snapshotGeneration
        guard let json = await XPCHelperClient.shared.getLanTransferState(),
              generation == snapshotGeneration, !Task.isCancelled,
              let data = json.data(using: .utf8),
              let snapshot = try? JSONDecoder().decode(LanTransferSnapshotPayload.self, from: data) else {
            return
        }
        let localStart = ProcessInfo.processInfo.systemUptime

        if snapshot.running != isRunning {
            isRunning = snapshot.running
            if !snapshot.running {
                pollTask?.cancel()
                pollTask = nil
            }
        }

        if !snapshot.saveDir.isEmpty {
            saveDirPath = snapshot.saveDir
        }

        if snapshot.running && !snapshot.url.isEmpty && snapshot.url != serverURL {
            serverURL = snapshot.url
            serverIP = snapshot.ip
            serverPort = snapshot.port
            qrImage = ImageToolsManager.generateQRCodeImage(from: snapshot.url)
        }

        if let prev = activeTransfer, prev.id != snapshot.activeTransfer?.id || !snapshot.running {
            ActionFeedbackCenter.shared.dismissProgress(id: "transfer.active.\(prev.id)")
        }
        if activeTransfer != snapshot.activeTransfer { activeTransfer = snapshot.activeTransfer }
        if snapshot.running, let cur = snapshot.activeTransfer {
            let dirTitle = cur.isPhoneToMac ? "正在接收 \(cur.fileName)" : "正在发送 \(cur.fileName)"
            ActionFeedbackCenter.shared.reportProgress(
                id: "transfer.active.\(cur.id)",
                title: dirTitle,
                progress: cur.progress,
                detail: cur.sizeSummary,
                mirrorToClosedNotch: true
            )
        } else if !snapshot.running {
            activeTransfer = nil
        }

        // Detect newly arrived items to trigger closed-notch banner toast
        if hasSeededSeenIds {
            let newIncoming = snapshot.items.filter { $0.isFromPhone && !seenItemIds.contains($0.id) }
            if let newest = newIncoming.first {
                let fromPrefix = (newest.senderName?.isEmpty == false) ? "来自 \(newest.senderName!)：" : ""
                if newest.kind == "receivedFile" {
                    let msg = fromPrefix.isEmpty ? "已接收：\(newest.title)" : "收到\(fromPrefix)\(newest.title)"
                    showClosedToast(msg)
                    let savedFilePath = newest.filePath
                    BoringViewCoordinator.shared.resultReady(.transfer)
                ActionFeedbackCenter.shared.reportSuccess(
                        id: "transfer.recv.\(newest.id)",
                        title: msg,
                        primaryAction: savedFilePath.map { path in
                            ActionFeedbackAction(label: "查看", accessibilityLabel: "在访达中查看接收文件") {
                                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                            }
                        },
                        mirrorToClosedNotch: false
                    )
                } else {
                    showClosedToast(fromPrefix.isEmpty ? "收到跨设备文字" : "收到来自 \(newest.senderName!) 的文字")
                }
            }
        } else {
            hasSeededSeenIds = true
        }
        for item in snapshot.items {
            seenItemIds.insert(item.id)
        }

        let newPeers = snapshot.peers ?? []
        if peers != newPeers {
            peers = newPeers
        }

        if items != snapshot.items {
            items = snapshot.items
        }
        let end = ProcessInfo.processInfo.systemUptime
        RuntimeDiagnostics.shared.recordModuleExecution(
            id: "transfer.poll",
            displayName: "文件快传状态",
            localMs: (end - localStart) * 1000.0,
            totalMs: (end - totalStart) * 1000.0,
            includesExternalWait: true
        )
    }

    // MARK: - Sharing Files & Text (Mac -> Phone)

    func handleDroppedProviders(_ providers: [NSItemProvider]) -> Bool {
        let fileProviders = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
            || $0.hasItemConformingToTypeIdentifier(UTType.image.identifier)
            || ($0.hasItemConformingToTypeIdentifier(UTType.data.identifier)
                && !$0.hasItemConformingToTypeIdentifier(UTType.utf8PlainText.identifier)
                && !$0.hasItemConformingToTypeIdentifier(UTType.plainText.identifier)
                && !$0.hasItemConformingToTypeIdentifier(UTType.url.identifier))
        }
        if !fileProviders.isEmpty {
            Task { @MainActor [weak self] in
                var urls: [URL] = []
                for provider in fileProviders {
                    if let url = await Self.extractFileURL(from: provider) {
                        urls.append(url)
                    } else if let tempURL = await provider.extractPromisedFileToTemp() {
                        urls.append(tempURL)
                    }
                }
                if !urls.isEmpty {
                    self?.shareFiles(urls)
                }
            }
            return true
        }

        // Also allow dropping plain text or URLs directly to share with phone
        let textProviders = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.utf8PlainText.identifier)
            || $0.hasItemConformingToTypeIdentifier(UTType.plainText.identifier)
            || $0.hasItemConformingToTypeIdentifier(UTType.url.identifier)
        }
        if let first = textProviders.first {
            Task { @MainActor [weak self] in
                if let text = await Self.extractDroppedText(from: first), !text.isEmpty {
                    self?.sendTextToPhone(text)
                }
            }
            return true
        }
        return false
    }

    func syncSecurityConfigToServer() {
        Task { @MainActor [weak self] in
            await self?.pushSecurityConfigNow()
        }
    }

    private func pushSecurityConfigNow() async {
        let onlyPaired = Defaults[.transferOnlyPairedPeers]
        let selfPeerId = KvmManager.shared.selfPeerIdValue
        let map = KvmManager.shared.trustedPeerSecretsMap()
        let json: String
        if let data = try? JSONEncoder().encode(map), let str = String(data: data, encoding: .utf8) {
            json = str
        } else {
            json = "{}"
        }
        _ = await XPCHelperClient.shared.lanTransferUpdateSecurityConfig(
            onlyPairedPeers: onlyPaired,
            selfPeerId: selfPeerId,
            trustedSecretsJSON: json
        )
    }

    func refreshNetworkStateIfRunning() {
        guard isRunning else { return }
        Task { @MainActor [weak self] in
            _ = await XPCHelperClient.shared.lanTransferRefreshNetwork()
            await self?.refreshStateOnce()
        }
    }

    func cancelActiveTransfer() {
        Task { @MainActor [weak self] in
            let cancelled = await XPCHelperClient.shared.lanTransferCancelActive()
            guard cancelled else {
                self?.showStatus("取消传输失败，请检查连接", isError: true)
                return
            }
            self?.clearTransferProgress()
            await self?.refreshStateOnce()
            self?.showStatus("已取消当前传输")
        }
    }

    func isPeerTrusted(_ peer: QuickTransferPeer) -> Bool {
        KvmManager.shared.trustedPeers.contains(where: { $0.peerId == peer.peerId })
    }

    var sortedPeers: [QuickTransferPeer] {
        let kvm = KvmManager.shared
        let preferredId = Defaults[.kvmPreferredPeerId]
        let trustedIds = Set(kvm.trustedPeers.map(\.peerId))
        return peers.sorted { lhs, rhs in
            let lPref = (lhs.peerId == preferredId)
            let rPref = (rhs.peerId == preferredId)
            if lPref != rPref { return lPref }
            let lTrust = trustedIds.contains(lhs.peerId)
            let rTrust = trustedIds.contains(rhs.peerId)
            if lTrust != rTrust { return lTrust }
            return lhs.deviceName.localizedCaseInsensitiveCompare(rhs.deviceName) == .orderedAscending
        }
    }

    var singleAutoPeerName: String? {
        preferredSingleAutoPeer()?.deviceName
    }

    var willPromptTargetOnDrop: Bool {
        shouldShowTargetPicker()
    }

    private func setPendingPayload(_ payload: PendingTransferPayload?) {
        pendingPayload = payload
        if payload != nil {
            isComposingText = false
            releaseKeyboardFocus()
            if !hasPickerInteractionLock {
                hasPickerInteractionLock = true
                SharingStateManager.shared.beginInteraction()
            }
        } else if hasPickerInteractionLock {
            hasPickerInteractionLock = false
            SharingStateManager.shared.endInteraction()
        }
    }

    func cancelPendingPayload() {
        setPendingPayload(nil)
    }

    func confirmPendingPayload(to peer: QuickTransferPeer) {
        guard let payload = pendingPayload else { return }
        setPendingPayload(nil)
        switch payload {
        case .files(let urls):
            sendFiles(urls, to: peer)
        case .text(let text):
            sendText(text, to: peer)
        }
    }

    func confirmPendingPayloadToWeb() {
        guard let payload = pendingPayload else { return }
        setPendingPayload(nil)
        switch payload {
        case .files(let urls):
            shareFilesLocallyForWeb(urls, autoStarted: false)
        case .text(let text):
            shareTextLocallyForWeb(text, autoStarted: false)
        }
    }

    private func preferredSingleAutoPeer() -> QuickTransferPeer? {
        let list = sortedPeers
        guard list.count == 1, let only = list.first else { return nil }
        if isPeerTrusted(only) || !Defaults[.transferOnlyPairedPeers] {
            return only
        }
        return nil
    }

    private func shouldShowTargetPicker() -> Bool {
        let list = sortedPeers
        if list.count >= 2 { return true }
        // Single untrusted peer under strict dorm mode: let user deliberately pick instead of silently ignoring
        if list.count == 1, let only = list.first, !isPeerTrusted(only), Defaults[.transferOnlyPairedPeers] {
            return true
        }
        return false
    }

    func shareFilesLocallyForWeb(_ urls: [URL], autoStarted: Bool = false) {
        let paths = urls.map(\.path)
        guard !paths.isEmpty else { return }
        let runShare: (Bool) -> Void = { [weak self] startedNow in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                let ok = await XPCHelperClient.shared.lanTransferShareFiles(paths)
                if ok {
                    await self.refreshStateOnce()
                    let msg = startedNow
                        ? "已开启快传并共享 \(paths.count) 项到扫码页"
                        : "已共享 \(paths.count) 项，手机扫码可下载"
                    self.showStatus(msg)
                } else {
                    self.showStatus("未找到可共享的文件", isError: true)
                }
            }
        }
        if isRunning {
            runShare(autoStarted)
        } else {
            startServer { started in
                if started { runShare(true) }
            }
        }
    }

    func handleDroppedProvidersForWeb(_ providers: [NSItemProvider]) -> Bool {
        let fileProviders = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
            || $0.hasItemConformingToTypeIdentifier(UTType.image.identifier)
            || $0.hasItemConformingToTypeIdentifier(UTType.item.identifier)
            || $0.hasItemConformingToTypeIdentifier(UTType.data.identifier)
        }
        guard !fileProviders.isEmpty else { return false }
        Task { @MainActor [weak self] in
            var urls: [URL] = []
            for provider in fileProviders {
                if let url = await Self.extractFileURL(from: provider) {
                    urls.append(url)
                } else if let tempURL = await provider.extractPromisedFileToTemp() {
                    urls.append(tempURL)
                }
            }
            if !urls.isEmpty {
                self?.shareFilesLocallyForWeb(urls)
            }
        }
        return true
    }

    func shareFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }

        let routeFiles: (Bool) -> Void = { [weak self] autoStarted in
            guard let self = self else { return }
            if self.shouldShowTargetPicker() {
                self.setPendingPayload(.files(urls))
                return
            }
            if let peer = self.preferredSingleAutoPeer() {
                self.sendFiles(urls, to: peer)
                return
            }
            self.shareFilesLocallyForWeb(urls, autoStarted: autoStarted)
        }

        if isRunning {
            routeFiles(false)
        } else {
            startServer { [weak self] started in
                guard started, let self = self else { return }
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(280))
                    await self?.refreshStateOnce()
                    routeFiles(true)
                }
            }
        }
    }

    func openFilePicker() {
        SharingStateManager.shared.beginInteraction()
        let panel = NSOpenPanel()
        panel.title = "选择要跨设备传输的文件或文件夹"
        panel.prompt = "开始传输"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = true

        NSApp.activate(ignoringOtherApps: true)
        let response = panel.runModal()
        SharingStateManager.shared.endInteraction()

        if response == .OK && !panel.urls.isEmpty {
            shareFiles(panel.urls)
        }
    }

    func probePeers() {
        guard isRunning else { return }
        Task { @MainActor [weak self] in
            _ = await XPCHelperClient.shared.lanTransferProbePeers()
            try? await Task.sleep(for: .milliseconds(260))
            await self?.refreshStateOnce()
        }
    }

    func openFilePicker(for peer: QuickTransferPeer) {
        SharingStateManager.shared.beginInteraction()
        let panel = NSOpenPanel()
        panel.title = "选择文件或文件夹免扫码直传给 \(peer.deviceName)"
        panel.prompt = "直传到 \(peer.deviceName)"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = true

        NSApp.activate(ignoringOtherApps: true)
        let response = panel.runModal()
        SharingStateManager.shared.endInteraction()

        if response == .OK && !panel.urls.isEmpty {
            sendFiles(panel.urls, to: peer)
        }
    }

    func sendFiles(_ urls: [URL], to peer: QuickTransferPeer) {
        let paths = urls.map(\.path)
        guard !paths.isEmpty else { return }
        let opId = "transfer.send.\(peer.peerId).\(UUID().uuidString)"
        pendingSendIDs.insert(opId)
        let label = paths.count == 1 ? urls[0].lastPathComponent : "\(paths.count) 个文件"
        showStatus("正在直传到 \(peer.deviceName)…")
        ActionFeedbackCenter.shared.reportProgress(
            id: opId,
            title: "正在发送到 \(peer.deviceName)：\(label)",
            progress: nil,
            mirrorToClosedNotch: true
        )
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            let totalStart = ProcessInfo.processInfo.systemUptime
            let ok = await XPCHelperClient.shared.lanTransferSendFilesToPeer(
                baseURL: peer.baseURL,
                peerName: peer.deviceName,
                filePaths: paths
            )
            let totalEnd = ProcessInfo.processInfo.systemUptime
            RuntimeDiagnostics.shared.recordModuleExecution(
                id: "transfer.send",
                displayName: "文件快传发送",
                localMs: nil, // Only end-to-end latency is measured here.
                totalMs: (totalEnd - totalStart) * 1000.0,
                includesExternalWait: true
            )
            await self.refreshStateOnce()
            guard self.pendingSendIDs.remove(opId) != nil else { return }
            if ok {
                self.showStatus("已直传 \(paths.count) 个文件到 \(peer.deviceName)")
                BoringViewCoordinator.shared.resultReady(.transfer)
                ActionFeedbackCenter.shared.reportSuccess(
                    id: opId,
                    title: "已发送到 \(peer.deviceName)（\(label)）",
                    mirrorToClosedNotch: true
                )
            } else {
                self.showStatus("直传到 \(peer.deviceName) 失败，请检查对方快传是否开启", isError: true)
                let sourcesExist = urls.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }
                let retry: ActionFeedbackAction? = sourcesExist ? ActionFeedbackAction(
                    label: "重试",
                    accessibilityLabel: "重试发送到 \(peer.deviceName)"
                ) { [weak self] in
                    guard let self else { return }
                    guard urls.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) else {
                        ActionFeedbackCenter.shared.reportError(
                            id: "\(opId).missing",
                            title: "源文件已移走，无法重试"
                        )
                        return
                    }
                    self.sendFiles(urls, to: peer)
                } : nil
                ActionFeedbackCenter.shared.reportError(
                    id: opId,
                    title: "发送到 \(peer.deviceName) 失败",
                    detail: "请检查对方快传是否开启",
                    retryAction: retry,
                    mirrorToClosedNotch: true
                )
            }
        }
    }

    func handleDroppedProviders(_ providers: [NSItemProvider], forPeer peer: QuickTransferPeer) -> Bool {
        let fileProviders = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
            || $0.hasItemConformingToTypeIdentifier(UTType.image.identifier)
            || $0.hasItemConformingToTypeIdentifier(UTType.item.identifier)
            || $0.hasItemConformingToTypeIdentifier(UTType.data.identifier)
        }
        if !fileProviders.isEmpty {
            Task { @MainActor [weak self] in
                var urls: [URL] = []
                for provider in fileProviders {
                    if let url = await Self.extractFileURL(from: provider) {
                        urls.append(url)
                    } else if let tempURL = await provider.extractPromisedFileToTemp() {
                        urls.append(tempURL)
                    }
                }
                if !urls.isEmpty {
                    self?.sendFiles(urls, to: peer)
                }
            }
            return true
        }
        return false
    }

    func sendText(_ text: String, to peer: QuickTransferPeer) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let opId = "transfer.text.\(peer.peerId).\(UUID().uuidString)"
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            let ok = await XPCHelperClient.shared.lanTransferSendTextToPeer(
                baseURL: peer.baseURL,
                peerName: peer.deviceName,
                text: trimmed
            )
            await self.refreshStateOnce()
            if ok {
                self.showStatus("已发送文字到 \(peer.deviceName)")
                BoringViewCoordinator.shared.resultReady(.transfer)
                ActionFeedbackCenter.shared.reportSuccess(
                    id: opId,
                    title: "已发送文字到 \(peer.deviceName)",
                    mirrorToClosedNotch: true
                )
            } else {
                self.showStatus("发送文字到 \(peer.deviceName) 失败", isError: true)
                ActionFeedbackCenter.shared.reportError(
                    id: opId,
                    title: "发送文字到 \(peer.deviceName) 失败",
                    retryAction: ActionFeedbackAction(label: "重试", accessibilityLabel: "重试发送文字") { [weak self] in
                        self?.sendText(trimmed, to: peer)
                    },
                    mirrorToClosedNotch: true
                )
            }
        }
    }

    func sendClipboardText() {
        let pb = NSPasteboard.general
        if let str = pb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !str.isEmpty {
            sendTextToPhone(str)
            return
        }
        // Also support sending copied screenshots/images directly!
        if let pngData = pb.data(forType: .png)
            ?? (pb.data(forType: .tiff).flatMap { NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) }) {
            let name = "剪贴板图片_\(Int(Date().timeIntervalSince1970)).png"
            Task { @MainActor [weak self] in
                if let url = await TemporaryFileStorageService.shared.createTempFile(for: .data(pngData, suggestedName: name)) {
                    self?.shareFiles([url])
                }
            }
            return
        }
        showStatus("剪贴板里没有文字、链接或图片", isError: true)
    }

    func sendDraftText() {
        let trimmed = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            showStatus("请先输入文字或链接", isError: true)
            return
        }
        draftText = ""
        isComposingText = false
        releaseKeyboardFocus()
        sendTextToPhone(trimmed)
    }

    func shareTextLocallyForWeb(_ text: String, autoStarted: Bool = false) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            let ok = await XPCHelperClient.shared.lanTransferAddText(trimmed)
            if ok {
                await self.refreshStateOnce()
                self.showStatus(autoStarted ? "已开启快传并发送文字" : "已发送文字到快传网页")
            }
        }
    }

    func sendTextToPhone(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let routeText: (Bool) -> Void = { [weak self] autoStarted in
            guard let self = self else { return }
            if self.shouldShowTargetPicker() {
                self.setPendingPayload(.text(trimmed))
                return
            }
            if let targetPeer = self.preferredSingleAutoPeer() {
                self.sendText(trimmed, to: targetPeer)
                return
            }
            self.shareTextLocallyForWeb(trimmed, autoStarted: autoStarted)
        }

        if isRunning {
            routeText(false)
        } else {
            startServer { [weak self] started in
                guard started, let self = self else { return }
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(260))
                    await self?.refreshStateOnce()
                    routeText(true)
                }
            }
        }
    }

    // MARK: - Item & Utility Actions

    func copyServerURL() {
        guard !serverURL.isEmpty else { return }
        copyText(serverURL, toast: "已复制局域网网址")
    }

    func showLargeQRPopup() {
        guard !serverURL.isEmpty else { return }
        ImageToolsManager.shared.showQRCodePopup(for: serverURL)
    }

    func openSaveDirectory() {
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            let path = await XPCHelperClient.shared.getLanTransferSaveDirectory() ?? self.saveDirPath
            guard !path.isEmpty else { return }
            self.saveDirPath = path
            let ok = await XPCHelperClient.shared.lanTransferOpenPath(path, revealInFinder: false)
            if !ok {
                NSWorkspace.shared.open(URL(fileURLWithPath: path, isDirectory: true))
            }
        }
    }

    func revealInFinder(_ path: String) {
        guard !path.isEmpty else { return }
        Task { @MainActor in
            let ok = await XPCHelperClient.shared.lanTransferOpenPath(path, revealInFinder: true)
            if !ok {
                let url = URL(fileURLWithPath: path)
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        }
    }

    func openFile(_ path: String) {
        guard !path.isEmpty else { return }
        Task { @MainActor [weak self] in
            let ok = await XPCHelperClient.shared.lanTransferOpenPath(path, revealInFinder: false)
            if !ok {
                self?.showStatus("文件已移动或不存在", isError: true)
            }
        }
    }

    func copyText(_ text: String, toast: String = "已复制到剪贴板") {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        showStatus(toast)
    }

    func openURL(_ url: URL) {
        NSWorkspace.shared.open(url)
    }

    func sendTextToTranslation(_ text: String) {
        withAnimation(.smooth) {
            BoringViewCoordinator.shared.currentView = .translation
        }
        TranslationManager.shared.translateText(text, originHint: "局域网快传")
    }

    func removeItem(_ id: String) {
        self.items.removeAll { $0.id == id }
        self.saveHistoryToDisk()
        Task { @MainActor in
            _ = await XPCHelperClient.shared.lanTransferRemoveItem(id)
        }
    }

    func clearItems() {
        self.items = []
        self.saveHistoryToDisk()
        self.showStatus("已清空列表（原文件保留在磁盘）")
        Task { @MainActor in
            _ = await XPCHelperClient.shared.lanTransferClearItems()
        }
    }

    func iconForFile(at path: String?) -> NSImage? {
        guard let path, !path.isEmpty else { return nil }
        let icon = NSWorkspace.shared.icon(forFile: path)
        icon.size = NSSize(width: 28, height: 28)
        return icon
    }

    // MARK: - Keyboard Focus Management (Inline Text Composer)

    func releaseKeyboardFocus(reactivateFrontmostApp: Bool = false) {
        var notchWasKey = false
        for window in NSApp.windows where window is BoringNotchSkyLightWindow || window is BoringNotchWindow {
            if window.isKeyWindow {
                notchWasKey = true
            }
            if window.firstResponder is NSTextView {
                window.makeFirstResponder(nil)
            }
        }
        if wantsKeyboardFocus {
            wantsKeyboardFocus = false
        }
        if reactivateFrontmostApp && notchWasKey {
            if let frontApp = NSWorkspace.shared.frontmostApplication,
               frontApp.bundleIdentifier != Bundle.main.bundleIdentifier {
                frontApp.activate()
            }
        }
    }

    // MARK: - Status & Toast Helpers

    private func showStatus(_ message: String, isError: Bool = false) {
        statusClearTask?.cancel()
        statusIsError = isError
        statusBanner = message
        statusClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.4))
            guard !Task.isCancelled else { return }
            self?.statusBanner = nil
        }
    }

    private func showClosedToast(_ message: String) {
        closedToastTask?.cancel()
        withAnimation(.smooth) {
            closedNotchToast = message
        }
        closedToastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.8))
            guard !Task.isCancelled else { return }
            withAnimation(.smooth) {
                self?.closedNotchToast = nil
            }
        }
    }

    // MARK: - NSItemProvider Extraction Helpers

    private static func extractFileURL(from provider: NSItemProvider) async -> URL? {
        guard provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) else { return nil }
        return await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                var resolved: URL?
                if let data = item as? Data,
                   let str = String(data: data, encoding: .utf8),
                   let url = URL(string: str) {
                    resolved = url
                } else if let url = item as? URL {
                    resolved = url
                } else if let nsurl = item as? NSURL, let url = nsurl as URL? {
                    resolved = url
                }
                if let u = resolved {
                    resolved = u.normalizedFilePathURL
                }
                continuation.resume(returning: resolved)
            }
        }
    }

    private static func extractDroppedText(from provider: NSItemProvider) async -> String? {
        let typeId = provider.hasItemConformingToTypeIdentifier(UTType.utf8PlainText.identifier)
            ? UTType.utf8PlainText.identifier
            : UTType.url.identifier

        return await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: typeId, options: nil) { item, _ in
                if let str = item as? String {
                    continuation.resume(returning: str)
                } else if let url = item as? URL {
                    continuation.resume(returning: url.absoluteString)
                } else if let data = item as? Data, let str = String(data: data, encoding: .utf8) {
                    continuation.resume(returning: str)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }
}
