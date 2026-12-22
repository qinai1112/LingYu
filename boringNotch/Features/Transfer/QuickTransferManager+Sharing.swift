import AppKit
import Combine
import Defaults
import Foundation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
extension QuickTransferManager {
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

    func pushSecurityConfigNow() async {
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

    func setPendingPayload(_ payload: PendingTransferPayload?) {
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

    func preferredSingleAutoPeer() -> QuickTransferPeer? {
        let list = sortedPeers
        guard list.count == 1, let only = list.first else { return nil }
        if isPeerTrusted(only) || !Defaults[.transferOnlyPairedPeers] {
            return only
        }
        return nil
    }

    func shouldShowTargetPicker() -> Bool {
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

    func showStatus(_ message: String, isError: Bool = false) {
        statusClearTask?.cancel()
        statusIsError = isError
        statusBanner = message
        statusClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.4))
            guard !Task.isCancelled else { return }
            self?.statusBanner = nil
        }
    }

    func showClosedToast(_ message: String) {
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

    static func extractFileURL(from provider: NSItemProvider) async -> URL? {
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

    static func extractDroppedText(from provider: NSItemProvider) async -> String? {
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
