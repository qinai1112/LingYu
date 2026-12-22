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

@MainActor
final class QuickTransferManager: ObservableObject {
    static let shared = QuickTransferManager()

    static let defaultPort: Int = 18765

    @Published var isRunning: Bool = false
    @Published var isBusyToggling: Bool = false
    @Published var serverURL: String = ""
    @Published var serverIP: String = ""
    @Published var serverPort: Int = 0
    @Published var saveDirPath: String = ""
    @Published var qrImage: NSImage? = nil
    @Published var items: [QuickTransferItem] = []
    @Published var peers: [QuickTransferPeer] = []
    @Published var activeTransfer: QuickTransferProgress? = nil

    @Published var statusBanner: String? = nil
    @Published var statusIsError: Bool = false
    @Published var closedNotchToast: String? = nil

    @Published var isComposingText: Bool = false
    @Published var draftText: String = ""
    @Published var wantsKeyboardFocus: Bool = false
    @Published var pendingPayload: PendingTransferPayload? = nil

    var pollTask: Task<Void, Never>?
    var statusClearTask: Task<Void, Never>?
    var hasPickerInteractionLock: Bool = false
    var closedToastTask: Task<Void, Never>?
    var seenItemIds: Set<String> = []
    var hasSeededSeenIds: Bool = false

    var historyFileURL: URL {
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

    func loadHistoryFromDisk() {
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

    func saveHistoryToDisk() {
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

    var pendingSendIDs = Set<String>()
    var snapshotGeneration: UInt = 0

    func clearTransferProgress() {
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

    func startPollingWhileRunning() {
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

    func refreshStateOnce() async {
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

}
