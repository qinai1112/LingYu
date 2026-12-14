//
//  ArchiveManager.swift
//  boringNotch
//
//  Client-side state machine for the Archive ("压缩解压") sub-mode inside the Convert tab:
//  - Smart routing between Compress & Extract (supports folders, multi-file, archives & multi-volume sets)
//  - L1 zero-download native ZIP/TAR + L2 one-click 7zz installer & progress polling via BoringNotchXPCHelper
//  - Sandbox-safe drag-out staging, Quick Transfer handoff, Finder reveal, and closed-notch progress pill.
//

import AppKit
import Combine
import Foundation
import SwiftUI
import UniformTypeIdentifiers

enum ConvertTabSubMode: String, Equatable {
    case convert
    case smart
    case pdf
    case archive
}

enum ArchiveSplitPreset: Int, CaseIterable, Identifiable {
    case none = 0
    case email25 = 25
    case wechat95 = 95
    case medium500 = 500
    case fat4096 = 4096

    var id: Int { rawValue }

    var shortTitle: String {
        switch self {
        case .none: return "不分卷"
        case .email25: return "25MB"
        case .wechat95: return "95MB"
        case .medium500: return "500MB"
        case .fat4096: return "4GB"
        }
    }

    var menuTitle: String {
        switch self {
        case .none: return "不分卷（单个归档）"
        case .email25: return "邮件附件 · 每卷 25 MB"
        case .wechat95: return "微信传输 · 每卷 95 MB"
        case .medium500: return "常规大包 · 每卷 500 MB"
        case .fat4096: return "FAT32 盘 · 每卷 4 GB"
        }
    }
}

struct ArchiveCompletionResult: Equatable {
    let isExtract: Bool
    let outputPath: String
    let outputPaths: [String]
    let inputBytes: Int64
    let outputBytes: Int64
    let itemCount: Int
    let summaryText: String

    var primaryName: String {
        URL(fileURLWithPath: outputPath).lastPathComponent
    }

    var detailLabel: String {
        if isExtract {
            let sizeStr = outputBytes > 0 ? " · \(ArchiveManager.formatBytes(outputBytes))" : ""
            return "已解压 \(max(1, itemCount)) 项\(sizeStr)"
        }
        var parts: [String] = []
        if outputPaths.count > 1 {
            parts.append("共 \(outputPaths.count) 卷")
        }
        if outputBytes > 0 {
            parts.append(ArchiveManager.formatBytes(outputBytes))
            if inputBytes > 0 && outputBytes < inputBytes {
                let saved = Int(round((1.0 - Double(outputBytes) / Double(inputBytes)) * 100.0))
                if saved >= 3 {
                    parts.append("省 \(saved)%")
                }
            }
        }
        return parts.isEmpty ? summaryText : parts.joined(separator: " · ")
    }
}

enum ArchivePhase: Equatable {
    case idle
    case readyCompress
    case readyExtract
    case running
    case completed(ArchiveCompletionResult)
    case failed(message: String, code: String)
}

@MainActor
final class ArchiveManager: ObservableObject {
    static let shared = ArchiveManager()

    @Published private(set) var phase: ArchivePhase = .idle
    @Published private(set) var inputPaths: [String] = []
    @Published private(set) var primaryPath: String = ""
    @Published private(set) var primaryName: String = ""
    @Published private(set) var totalBytes: Int64 = 0
    @Published private(set) var hasDirectory: Bool = false
    @Published private(set) var archiveFormatTag: String = ""
    @Published private(set) var isEncrypted: Bool = false
    @Published private(set) var requires7zz: Bool = false
    @Published private(set) var isVolumeSet: Bool = false
    @Published private(set) var volumeCount: Int = 0
    @Published private(set) var missingVolumeMessage: String = ""
    @Published private(set) var hasLegacyEncoding: Bool = false

    @Published private(set) var has7zz: Bool = false
    @Published private(set) var sevenZipVersion: String = ""
    @Published private(set) var isInstalling7zz: Bool = false

    // User options
    @Published var cleanMacFiles: Bool = true
    @Published var splitPreset: ArchiveSplitPreset = .none
    @Published var encryptEnabled: Bool = false
    @Published var encryptFileNames: Bool = true
    @Published var compressPassword: String = ""
    @Published var extractPassword: String = ""
    @Published var showPasswordText: Bool = false
    @Published var isPasswordEditorOpen: Bool = false

    // Live progress & closed-notch status
    @Published private(set) var progress: Double = 0.0
    @Published private(set) var stageText: String = ""
    @Published private(set) var activeActionTitle: String = ""
    @Published private(set) var closedDoneBanner: String? = nil
    @Published private(set) var stagedDragURL: URL? = nil
    @Published var wantsKeyboardFocus: Bool = false

    private var activeJobId: String?
    private var pollTask: Task<Void, Never>?
    private var closedBannerTask: Task<Void, Never>?
    private var lastOperationWasExtract: Bool = false
    private var loadGeneration: UInt64 = 0

    private static let archiveSingleExts: Set<String> = [
        "zip", "7z", "rar", "tar", "tgz", "tbz2", "tbz", "txz", "tzst",
        "gz", "bz2", "xz", "zst", "lzma", "lz4", "iso", "dmg", "cab", "wim", "cpio", "zipx"
    ]

    private init() {
        Task {
            await refreshEngineStatus()
        }
    }

    var isBusy: Bool {
        if case .running = phase { return true }
        return false
    }

    var shouldShowClosedBanner: Bool {
        isBusy || closedDoneBanner != nil
    }

    var primaryDisplayName: String {
        if inputPaths.count > 1 && !isVolumeSet {
            return "\(primaryName) 等 \(inputPaths.count) 项"
        }
        return primaryName
    }

    var primaryBadgeText: String {
        if isVolumeSet {
            return "\(archiveFormatTag) · \(volumeCount)卷"
        }
        if case .readyExtract = phase {
            return archiveFormatTag.isEmpty ? "归档" : archiveFormatTag
        }
        if inputPaths.count > 1 {
            return "\(inputPaths.count) 项"
        }
        if hasDirectory {
            return "文件夹"
        }
        let ext = URL(fileURLWithPath: primaryPath).pathExtension.uppercased()
        return ext.isEmpty ? "FILE" : ext
    }

    var totalSizeLabel: String {
        Self.formatBytes(totalBytes)
    }

    func fileIconForPrimary() -> NSImage? {
        guard !primaryPath.isEmpty else { return nil }
        return NSWorkspace.shared.icon(forFile: primaryPath)
    }

    func savedDirectoryLabel(for outputPath: String) -> String {
        guard !outputPath.isEmpty else { return "已保存至原文件同目录" }
        let outDir = URL(fileURLWithPath: outputPath).deletingLastPathComponent().standardizedFileURL.path
        if !primaryPath.isEmpty {
            let srcDir = URL(fileURLWithPath: primaryPath).deletingLastPathComponent().standardizedFileURL.path
            if outDir == srcDir {
                return "已保存至原文件同目录（未覆盖原文件）"
            }
        }
        if let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first?.standardizedFileURL.path,
           outDir == desktop {
            return "已保存至桌面"
        }
        let dirName = URL(fileURLWithPath: outDir).lastPathComponent
        return dirName.isEmpty ? "已保存至原文件同目录" : "已保存至 \(dirName)"
    }

    // MARK: - Static Classification Helper for Smart Auto-Routing

    nonisolated static func looksLikeArchive(url: URL) -> Bool {
        let lower = url.lastPathComponent.lowercased()
        let compounds = [".tar.gz", ".tar.bz2", ".tar.xz", ".tar.zst", ".tar.lz4"]
        if compounds.contains(where: { lower.hasSuffix($0) }) { return true }
        if lower.range(of: #"\.(7z|zip|tar|rar)\.\d{3}$"#, options: .regularExpression) != nil { return true }
        if lower.range(of: #"\.part\d+\.rar$"#, options: .regularExpression) != nil { return true }
        if lower.range(of: #"\.z\d{2}$"#, options: .regularExpression) != nil { return true }
        return archiveSingleExts.contains(url.pathExtension.lowercased())
    }

    // MARK: - Engine Status & One-Click 7zz Setup

    func refreshEngineStatus() async {
        guard let json = await XPCHelperClient.shared.getArchiveEngineStatus(),
              let data = json.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }
        has7zz = dict["has7zz"] as? Bool ?? false
        sevenZipVersion = dict["version"] as? String ?? ""
    }

    func install7zzOneClick() {
        guard !isBusy && !isInstalling7zz else { return }

        releaseKeyboardFocus()
        pollTask?.cancel()
        pollTask = nil

        let jobId = UUID().uuidString
        activeJobId = jobId
        isInstalling7zz = true
        activeActionTitle = "配置 7-Zip"
        progress = 0.04
        stageText = "正在从官方源下载 7-Zip 完整引擎…"
        phase = .running

        pollTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let started = await XPCHelperClient.shared.startArchiveInstall7zz(jobId: jobId)
            guard started else {
                self.isInstalling7zz = false
                self.phase = .failed(message: "无法启动 7-Zip 安装任务，请重试", code: "")
                self.activeJobId = nil
                return
            }
            await self.pollUntilDone(jobId: jobId, isInstallJob: true)
        }
    }

    // MARK: - Load Input Paths

    func loadPaths(_ paths: [String], autoStartZip: Bool = false) {
        guard !paths.isEmpty else { return }
        if isBusy { return }

        releaseKeyboardFocus()
        stagedDragURL = nil
        extractPassword = ""
        isPasswordEditorOpen = false

        loadGeneration &+= 1
        let expectedGen = loadGeneration

        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let json = await XPCHelperClient.shared.inspectArchivePaths(paths),
                  self.loadGeneration == expectedGen,
                  let data = json.data(using: .utf8),
                  let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (dict["valid"] as? Bool) == true else {
                return
            }

            let resolvedPaths = dict["paths"] as? [String] ?? paths
            self.inputPaths = resolvedPaths
            self.primaryPath = dict["primaryPath"] as? String ?? resolvedPaths[0]
            self.primaryName = dict["primaryName"] as? String ?? URL(fileURLWithPath: self.primaryPath).lastPathComponent
            self.totalBytes = (dict["totalBytes"] as? NSNumber)?.int64Value ?? 0
            self.hasDirectory = dict["hasDirectory"] as? Bool ?? false
            self.archiveFormatTag = dict["archiveFormat"] as? String ?? ""
            self.isEncrypted = dict["isEncrypted"] as? Bool ?? false
            self.requires7zz = dict["requires7zz"] as? Bool ?? false
            self.has7zz = dict["has7zz"] as? Bool ?? self.has7zz
            self.isVolumeSet = dict["isVolumeSet"] as? Bool ?? false
            self.volumeCount = dict["volumeCount"] as? Int ?? 0
            self.missingVolumeMessage = dict["missingVolumeMessage"] as? String ?? ""
            self.hasLegacyEncoding = dict["hasLegacyEncoding"] as? Bool ?? false

            let isArchive = dict["isArchive"] as? Bool ?? false
            self.progress = 0.0
            self.stageText = ""

            if isArchive {
                if !self.missingVolumeMessage.isEmpty {
                    self.phase = .failed(message: self.missingVolumeMessage, code: "missingVolume")
                } else {
                    self.phase = .readyExtract
                    self.isPasswordEditorOpen = self.isEncrypted
                }
            } else {
                self.phase = .readyCompress
                if autoStartZip {
                    self.startCompress(format: "zip")
                }
            }
        }
    }

    func openPicker() {
        SharingStateManager.shared.beginInteraction()
        let panel = NSOpenPanel()
        panel.title = "选择要压缩的文件/文件夹，或要解压的压缩包"
        panel.prompt = "选择"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = true

        NSApp.activate(ignoringOtherApps: true)
        let response = panel.runModal()
        SharingStateManager.shared.endInteraction()

        if response == .OK && !panel.urls.isEmpty {
            loadPaths(panel.urls.map(\.path))
        }
    }

    func loadFromShelf(_ urls: [URL]) {
        let paths = urls.map(\.path)
        guard !paths.isEmpty else { return }
        FileConverterManager.shared.activeSubMode = .archive
        BoringViewCoordinator.shared.currentView = .converter
        loadPaths(paths)
    }

    func clearFiles() {
        cancelActiveJob()
        releaseKeyboardFocus()
        inputPaths = []
        primaryPath = ""
        primaryName = ""
        totalBytes = 0
        hasDirectory = false
        archiveFormatTag = ""
        isEncrypted = false
        requires7zz = false
        isVolumeSet = false
        volumeCount = 0
        missingVolumeMessage = ""
        hasLegacyEncoding = false
        compressPassword = ""
        extractPassword = ""
        encryptEnabled = false
        splitPreset = .none
        isPasswordEditorOpen = false
        stagedDragURL = nil
        progress = 0.0
        stageText = ""
        phase = .idle
    }

    func returnToReadyState() {
        releaseKeyboardFocus()
        progress = 0.0
        stageText = ""
        stagedDragURL = nil
        guard !inputPaths.isEmpty else {
            phase = .idle
            return
        }
        if !missingVolumeMessage.isEmpty {
            phase = .failed(message: missingVolumeMessage, code: "missingVolume")
        } else if !archiveFormatTag.isEmpty && inputPaths.count == 1 && !hasDirectory {
            phase = .readyExtract
        } else {
            phase = .readyCompress
        }
    }

    // MARK: - Compress & Extract Execution

    func startCompress(format: String) {
        guard !inputPaths.isEmpty, !isBusy else { return }

        let pwd = encryptEnabled ? compressPassword : ""
        if encryptEnabled && pwd.isEmpty {
            isPasswordEditorOpen = true
            return
        }

        releaseKeyboardFocus()
        pollTask?.cancel()
        pollTask = nil

        let jobId = UUID().uuidString
        activeJobId = jobId
        lastOperationWasExtract = false
        stagedDragURL = nil
        activeActionTitle = "压 \(format.uppercased())"
        progress = 0.03
        stageText = "正在启动 \(format.uppercased()) 压缩…"
        phase = .running

        let payload: [String: Any] = [
            "inputPaths": inputPaths,
            "format": format,
            "password": pwd,
            "encryptFileNames": encryptFileNames,
            "splitVolumeMB": splitPreset.rawValue,
            "cleanMacFiles": cleanMacFiles,
            "outputDir": ""
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else {
            phase = .failed(message: "参数序列化失败", code: "")
            activeJobId = nil
            return
        }

        pollTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let started = await XPCHelperClient.shared.startArchiveCompress(jobId: jobId, optionsJSON: json)
            guard started else {
                self.phase = .failed(message: "无法启动压缩引擎，请确认源文件存在", code: "")
                self.activeJobId = nil
                return
            }
            await self.pollUntilDone(jobId: jobId, isInstallJob: false)
        }
    }

    func startExtract(toDesktop: Bool) {
        guard !primaryPath.isEmpty, !isBusy else { return }
        if !missingVolumeMessage.isEmpty {
            phase = .failed(message: missingVolumeMessage, code: "missingVolume")
            return
        }

        releaseKeyboardFocus()
        pollTask?.cancel()
        pollTask = nil

        let jobId = UUID().uuidString
        activeJobId = jobId
        lastOperationWasExtract = true
        stagedDragURL = nil
        let tag = archiveFormatTag.isEmpty ? "归档" : archiveFormatTag
        activeActionTitle = "解 \(tag)"
        progress = 0.03
        stageText = toDesktop ? "正在解压到桌面…" : "正在智能解压…"
        phase = .running

        let payload: [String: Any] = [
            "archivePath": primaryPath,
            "password": extractPassword,
            "toDesktop": toDesktop
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else {
            phase = .failed(message: "参数序列化失败", code: "")
            activeJobId = nil
            return
        }

        pollTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let started = await XPCHelperClient.shared.startArchiveExtract(jobId: jobId, optionsJSON: json)
            guard started else {
                self.phase = .failed(message: "无法启动解压引擎，请确认压缩包存在", code: "")
                self.activeJobId = nil
                return
            }
            await self.pollUntilDone(jobId: jobId, isInstallJob: false)
        }
    }

    func openPreviewWindow() {
        guard !primaryPath.isEmpty else { return }
        releaseKeyboardFocus()
        ArchivePreviewManager.shared.openPreview(archivePath: primaryPath, initialPassword: extractPassword)
    }

    func startExtractSelected(archivePath: String, entryPaths: [String], password: String, toDesktop: Bool) {
        guard !archivePath.isEmpty, !entryPaths.isEmpty, !isBusy else { return }

        releaseKeyboardFocus()
        pollTask?.cancel()
        pollTask = nil

        let jobId = UUID().uuidString
        activeJobId = jobId
        lastOperationWasExtract = true
        stagedDragURL = nil
        activeActionTitle = "提取 \(entryPaths.count) 项"
        progress = 0.04
        stageText = toDesktop ? "正在提取所选到桌面…" : "正在提取所选条目…"
        phase = .running

        let payload: [String: Any] = [
            "archivePath": archivePath,
            "entryPaths": entryPaths,
            "password": password,
            "toDesktop": toDesktop
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else {
            phase = .failed(message: "参数序列化失败", code: "")
            activeJobId = nil
            return
        }

        pollTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let started = await XPCHelperClient.shared.startArchiveExtractSelected(jobId: jobId, optionsJSON: json)
            guard started else {
                self.phase = .failed(message: "无法启动选择性提取引擎", code: "")
                self.activeJobId = nil
                return
            }
            await self.pollUntilDone(jobId: jobId, isInstallJob: false)
        }
    }

    private func pollUntilDone(jobId: String, isInstallJob: Bool) async {
        var nilCount = 0
        while !Task.isCancelled && activeJobId == jobId {
            try? await Task.sleep(for: .milliseconds(110))
            guard !Task.isCancelled, activeJobId == jobId else { break }

            guard let snap = await XPCHelperClient.shared.getArchiveJobStatus(jobId: jobId) else {
                nilCount += 1
                if nilCount >= 6 {
                    isInstalling7zz = false
                    phase = .failed(message: "后台归档服务异常中断，请重试", code: "")
                    activeJobId = nil
                    break
                }
                continue
            }
            nilCount = 0

            let status = snap["status"] ?? "running"
            let pct = Double(snap["progress"] ?? "0") ?? progress
            let stage = snap["stage"] ?? ""

            withAnimation(.easeOut(duration: 0.12)) {
                progress = max(progress, min(1.0, pct))
            }
            if !stage.isEmpty {
                stageText = stage
            }

            switch status {
            case "completed":
                activeJobId = nil
                if isInstallJob {
                    isInstalling7zz = false
                    await refreshEngineStatus()
                    if !inputPaths.isEmpty {
                        loadPaths(inputPaths)
                    } else {
                        phase = .idle
                    }
                    showClosedDoneBanner("7-Zip 完整引擎已就绪")
                    return
                }

                let outPath = snap["outputPath"] ?? ""
                var outPaths = [outPath]
                if let rawList = snap["outputPathsJSON"],
                   let listData = rawList.data(using: .utf8),
                   let arr = try? JSONSerialization.jsonObject(with: listData) as? [String],
                   !arr.isEmpty {
                    outPaths = arr
                }
                let inBytes = Int64(snap["inputBytes"] ?? "0") ?? 0
                let outBytes = Int64(snap["outputBytes"] ?? "0") ?? 0
                let count = Int(snap["itemCount"] ?? "0") ?? 1

                let result = ArchiveCompletionResult(
                    isExtract: lastOperationWasExtract,
                    outputPath: outPath,
                    outputPaths: outPaths,
                    inputBytes: inBytes,
                    outputBytes: outBytes,
                    itemCount: count,
                    summaryText: stage.isEmpty ? (lastOperationWasExtract ? "解压完成" : "压缩完成") : stage
                )

                withAnimation(.easeInOut(duration: 0.18)) {
                    progress = 1.0
                    phase = .completed(result)
                }
                showClosedDoneBanner(lastOperationWasExtract ? "解压完成：\(result.primaryName)" : "打包完成：\(result.primaryName)")
                stageDragOutputInBackground(outPath)
                return

            case "failed":
                activeJobId = nil
                isInstalling7zz = false
                let errMsg = snap["error"] ?? "操作失败"
                let errCode = snap["errorCode"] ?? ""
                if errCode == "needsPassword" {
                    isEncrypted = true
                    isPasswordEditorOpen = true
                }
                withAnimation(.easeInOut(duration: 0.18)) {
                    phase = .failed(message: errMsg.isEmpty ? "操作失败" : errMsg, code: errCode)
                }
                return

            case "cancelled":
                activeJobId = nil
                isInstalling7zz = false
                returnToReadyState()
                return

            default:
                continue
            }
        }
    }

    func cancelActiveJob() {
        pollTask?.cancel()
        pollTask = nil
        if let jobId = activeJobId {
            activeJobId = nil
            Task {
                _ = await XPCHelperClient.shared.cancelArchiveJob(jobId: jobId)
            }
        }
        isInstalling7zz = false
        if case .running = phase {
            returnToReadyState()
        }
    }

    // MARK: - Output Actions (Unsandboxed XPC + Sandbox-Safe Drag Staging + Quick Transfer)

    func revealOutputInFinder(_ path: String) {
        Task {
            _ = await XPCHelperClient.shared.lanTransferOpenPath(path, revealInFinder: true)
        }
    }

    func openOutputFile(_ path: String) {
        Task {
            _ = await XPCHelperClient.shared.lanTransferOpenPath(path, revealInFinder: false)
        }
    }

    func sendResultToQuickTransfer(_ result: ArchiveCompletionResult) {
        let urls = result.outputPaths.filter { !$0.isEmpty }.map { URL(fileURLWithPath: $0) }
        guard !urls.isEmpty else { return }
        QuickTransferManager.shared.shareFiles(urls)
        withAnimation(.smooth) {
            BoringViewCoordinator.shared.currentView = .transfer
        }
    }

    private func stageDragOutputInBackground(_ sourcePath: String) {
        guard !sourcePath.isEmpty else { return }
        let destDir = FileManager.default.temporaryDirectory.path
        Task { @MainActor [weak self] in
            if let staged = await XPCHelperClient.shared.prepareArchiveDragPath(sourcePath: sourcePath, destDir: destDir) {
                self?.stagedDragURL = URL(fileURLWithPath: staged)
            }
        }
    }

    func dragItemProvider(for result: ArchiveCompletionResult) -> NSItemProvider {
        let url = stagedDragURL ?? URL(fileURLWithPath: result.outputPath)
        return NSItemProvider(object: url as NSURL)
    }

    // MARK: - Closed-Notch Completion Banner & Keyboard Focus Lock

    private func showClosedDoneBanner(_ message: String) {
        closedBannerTask?.cancel()
        withAnimation(.easeOut(duration: 0.18)) {
            closedDoneBanner = message
        }
        closedBannerTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(2600))
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.2)) {
                self?.closedDoneBanner = nil
            }
        }
    }

    func dismissClosedDoneBanner() {
        closedBannerTask?.cancel()
        closedDoneBanner = nil
    }

    func releaseKeyboardFocus(reactivateFrontmostApp: Bool = false) {
        var notchWasKey = false
        for window in NSApp.windows where window is BoringNotchSkyLightWindow || window is BoringNotchWindow {
            if window.isKeyWindow {
                notchWasKey = true
            }
            if window.firstResponder is NSTextView || window.firstResponder is NSTextField {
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

    nonisolated static func formatBytes(_ bytes: Int64) -> String {
        if bytes <= 0 { return "0 KB" }
        if bytes < 1024 { return "\(bytes) B" }
        let kb = Double(bytes) / 1024.0
        if kb < 1024.0 { return String(format: "%.0f KB", kb) }
        let mb = kb / 1024.0
        if mb < 1024.0 { return String(format: "%.1f MB", mb) }
        return String(format: "%.2f GB", mb / 1024.0)
    }
}
