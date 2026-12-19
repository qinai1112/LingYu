//
//  FileConverterManager.swift
//  boringNotch
//
//  Client-side state machine for the 7th notch tab ("转换"): manages dropped source files,
//  determines compatible target formats, streams live conversion progress from BoringNotchXPCHelper,
//  and supports cancellation & Finder reveal.
//

import AppKit
import Combine
import Foundation
import SwiftUI
import UniformTypeIdentifiers

enum SourceFileKind: Equatable {
    case images
    case pdf
    case document
    case video
    case audio
    case unsupported

    var displayName: String {
        switch self {
        case .images: return "图片"
        case .pdf: return "PDF 文档"
        case .document: return "文档"
        case .video: return "视频"
        case .audio: return "音频"
        case .unsupported: return "暂不支持"
        }
    }

    var systemIcon: String {
        switch self {
        case .images: return "photo.on.rectangle.angled"
        case .pdf: return "doc.richtext"
        case .document: return "doc.text"
        case .video: return "film"
        case .audio: return "waveform"
        case .unsupported: return "questionmark.folder"
        }
    }
}

struct ConversionTargetOption: Identifiable, Equatable {
    let id: String
    let title: String
    let subtitle: String?
    let accent: Bool
}

enum ConversionPhase: Equatable {
    case idle
    case ready
    case converting
    case completed(outputPath: String)
    case failed(message: String)
}

@MainActor
final class FileConverterManager: ObservableObject {
    static let shared = FileConverterManager()

    @Published var activeSubMode: ConvertTabSubMode = .convert
    @Published var dragHoveredSubMode: ConvertTabSubMode? = nil
    @Published private(set) var inputURLs: [URL] = []
    @Published private(set) var sourceKind: SourceFileKind = .unsupported
    @Published private(set) var targetOptions: [ConversionTargetOption] = []
    @Published private(set) var phase: ConversionPhase = .idle
    @Published private(set) var activeTargetTitle: String = ""
    @Published private(set) var progress: Double = 0.0
    @Published private(set) var stageText: String = ""
    @Published private(set) var ffmpegAvailable: Bool = true

    private weak var convertPillView: NSView?
    private weak var smartPillView: NSView?
    private weak var pdfPillView: NSView?
    private weak var archivePillView: NSView?
    private var activeJobId: String?
    private var pollTask: Task<Void, Never>?

    private static let imageExts: Set<String> = [
        "png", "jpg", "jpeg", "heic", "heif", "webp", "tiff", "tif", "bmp", "gif", "avif", "icns"
    ]
    private static let docExts: Set<String> = [
        "docx", "doc", "rtf", "txt", "html", "htm", "md", "markdown", "odt", "webarchive"
    ]
    private static let videoExts: Set<String> = [
        "mp4", "mov", "mkv", "avi", "flv", "wmv", "webm", "m4v", "ts", "mts", "mpg", "mpeg", "3gp", "ogv"
    ]
    private static let audioExts: Set<String> = [
        "mp3", "m4a", "wav", "flac", "aac", "ogg", "opus", "wma", "aiff", "aif"
    ]

    private init() {
        Task {
            await refreshFFmpegAvailability()
        }
    }

    func refreshFFmpegAvailability() async {
        ffmpegAvailable = await XPCHelperClient.shared.isFFmpegAvailable()
    }

    // MARK: - Source Metadata Helpers

    var primaryFileName: String {
        guard let first = inputURLs.first else { return "" }
        if inputURLs.count > 1 {
            return "\(first.lastPathComponent) 等 \(inputURLs.count) 个文件"
        }
        return first.lastPathComponent
    }

    var primaryExtensionUpper: String {
        guard let first = inputURLs.first else { return "" }
        let ext = first.pathExtension.uppercased()
        if inputURLs.count > 1 {
            return "\(inputURLs.count) 张图"
        }
        return ext.isEmpty ? "FILE" : ext
    }

    var totalSourceSizeLabel: String {
        var total: Int64 = 0
        for url in inputURLs {
            if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += Int64(size)
            }
        }
        return Self.formatBytes(total)
    }

    func fileIconForPrimary() -> NSImage? {
        guard let first = inputURLs.first else { return nil }
        return NSWorkspace.shared.icon(forFile: first.path)
    }

    // MARK: - Sub-Mode Switching & Smart Routing (Format Convert <-> Archive)

    func registerPillView(_ view: NSView, for mode: ConvertTabSubMode) {
        switch mode {
        case .convert: convertPillView = view
        case .smart: smartPillView = view
        case .pdf: pdfPillView = view
        case .archive: archivePillView = view
        }
    }

    private func liveScreenFrame(for view: NSView?) -> CGRect {
        guard let view, let win = view.window, win.isVisible, !view.bounds.isEmpty else {
            return .zero
        }
        let rectInWin = view.convert(view.bounds, to: nil)
        return win.convertToScreen(rectInWin)
    }

    /// Drives four-way spring-loaded hover switching across [ 格式转换 | 智能处理 | PDF 工具 | 压缩解压 ]
    /// using live AppKit screen coordinates (`NSEvent.mouseLocation`).
    func handleDragScreenLocation(_ screenPoint: CGPoint) {
        guard BoringViewCoordinator.shared.currentView == .converter else {
            if dragHoveredSubMode != nil { dragHoveredSubMode = nil }
            return
        }

        let pills: [(ConvertTabSubMode, NSView?)] = [
            (.convert, convertPillView),
            (.smart, smartPillView),
            (.pdf, pdfPillView),
            (.archive, archivePillView)
        ]

        for (mode, view) in pills {
            let rect = liveScreenFrame(for: view)
            if !rect.isEmpty && rect.insetBy(dx: -1.5, dy: -4).contains(screenPoint) {
                if dragHoveredSubMode != mode {
                    dragHoveredSubMode = mode
                }
                if activeSubMode != mode {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        switchSubMode(to: mode, carryExistingFiles: false)
                    }
                }
                return
            }
        }

        if dragHoveredSubMode != nil {
            dragHoveredSubMode = nil
        }
    }

    func preferredModeForDrop(at screenPoint: CGPoint = NSEvent.mouseLocation) -> ConvertTabSubMode? {
        let pills: [(ConvertTabSubMode, NSView?)] = [
            (.archive, archivePillView),
            (.pdf, pdfPillView),
            (.smart, smartPillView),
            (.convert, convertPillView)
        ]
        for (mode, view) in pills {
            let rect = liveScreenFrame(for: view)
            if !rect.isEmpty && rect.insetBy(dx: -1.5, dy: -4).contains(screenPoint) {
                return mode
            }
        }
        return dragHoveredSubMode
    }

    func clearDragHoverState() {
        if dragHoveredSubMode != nil {
            dragHoveredSubMode = nil
        }
    }

    func switchSubMode(to newMode: ConvertTabSubMode, carryExistingFiles: Bool = true) {
        guard activeSubMode != newMode else { return }
        if activeSubMode == .archive {
            ArchiveManager.shared.releaseKeyboardFocus()
        }
        let prevMode = activeSubMode
        activeSubMode = newMode

        guard carryExistingFiles else { return }
        let existingURLs: [URL] = {
            switch prevMode {
            case .convert: return inputURLs
            case .smart: return SmartFileManager.shared.inputURLs
            case .pdf: return PdfToolboxManager.shared.inputURLs
            case .archive: return ArchiveManager.shared.inputPaths.map { URL(fileURLWithPath: $0) }
            }
        }()
        guard !existingURLs.isEmpty else { return }

        switch newMode {
        case .archive:
            if !ArchiveManager.shared.isBusy {
                ArchiveManager.shared.loadPaths(existingURLs.map(\.path))
            }
        case .smart:
            let nonDirs = existingURLs.filter { !isDirectory($0) }
            if !nonDirs.isEmpty && !SmartFileManager.shared.isBusy {
                SmartFileManager.shared.loadURLs(nonDirs)
            }
        case .pdf:
            let pdfs = existingURLs.filter { $0.pathExtension.lowercased() == "pdf" }
            if !pdfs.isEmpty && !PdfToolboxManager.shared.isBusy {
                PdfToolboxManager.shared.loadURLs(pdfs)
            }
        case .convert:
            if !ArchiveManager.shared.hasDirectory,
               let first = existingURLs.first,
               classify(ext: first.pathExtension.lowercased()) != .unsupported {
                setInputFiles(existingURLs)
            }
        }
    }

    func routeIncomingURLs(_ urls: [URL], preferredMode: ConvertTabSubMode? = nil) {
        let localURLs = urls.filter { $0.isFileURL }.map(\.normalizedFilePathURL)
        guard !localURLs.isEmpty else { return }

        let targetMode = preferredMode ?? activeSubMode
        let hasDir = localURLs.contains { isDirectory($0) }
        let anyArchive = localURLs.contains { ArchiveManager.looksLikeArchive(url: $0) }
        let allPdfs = !hasDir && localURLs.allSatisfy { $0.pathExtension.lowercased() == "pdf" }
        let allImages = !hasDir && localURLs.allSatisfy { Self.imageExts.contains($0.pathExtension.lowercased()) }
        let isMixedMulti = localURLs.count > 1 && !allImages && !allPdfs
        let singleConvertible = !hasDir && localURLs.count == 1 && !anyArchive && classify(ext: localURLs[0].pathExtension.lowercased()) != .unsupported

        if targetMode == .smart && !hasDir {
            guard !SmartFileManager.shared.isBusy else { return }
            activeSubMode = .smart
            SmartFileManager.shared.loadURLs(localURLs)
            return
        }

        if (targetMode == .pdf || (allPdfs && localURLs.count > 1)) && allPdfs {
            guard !PdfToolboxManager.shared.isBusy else { return }
            activeSubMode = .pdf
            PdfToolboxManager.shared.loadURLs(localURLs, append: targetMode == .pdf && !PdfToolboxManager.shared.inputURLs.isEmpty)
            return
        }

        let shouldUseArchive: Bool
        if preferredMode == .archive {
            shouldUseArchive = true
        } else if preferredMode == .convert {
            shouldUseArchive = hasDir || anyArchive || isMixedMulti || (!singleConvertible && !allImages)
        } else {
            shouldUseArchive =
                hasDir
                || anyArchive
                || isMixedMulti
                || activeSubMode == .archive
                || (!singleConvertible && !allImages)
        }

        if shouldUseArchive {
            if ArchiveManager.shared.isBusy { return }
            activeSubMode = .archive
            ArchiveManager.shared.loadPaths(localURLs.map(\.path))
        } else {
            activeSubMode = .convert
            setInputFiles(localURLs)
        }
    }

    // MARK: - Selecting / Dropping Files

    func setInputFiles(_ urls: [URL]) {
        let localFiles = urls.filter { $0.isFileURL && !isDirectory($0) }
        guard !localFiles.isEmpty else { return }

        // If converting, do not silently clobber active job; user can cancel first
        if case .converting = phase {
            return
        }

        // If multiple files are dropped and they are images, keep all of them (for merge PDF / batch convert);
        // otherwise use the first dropped file cleanly.
        let imageFiles = localFiles.filter { Self.imageExts.contains($0.pathExtension.lowercased()) }
        let chosen: [URL]
        if localFiles.count > 1 && imageFiles.count == localFiles.count {
            chosen = imageFiles
        } else {
            chosen = [localFiles[0]]
        }

        inputURLs = chosen
        let ext = chosen[0].pathExtension.lowercased()
        sourceKind = classify(ext: ext)
        targetOptions = buildTargetOptions(for: sourceKind, sourceExt: ext, count: chosen.count)
        progress = 0.0
        stageText = ""
        activeTargetTitle = ""

        if sourceKind == .unsupported || targetOptions.isEmpty {
            phase = .failed(message: "暂不支持转换 .\(ext.isEmpty ? "未知" : ext) 格式")
        } else {
            phase = .ready
        }
    }

    func handleDroppedProviders(_ providers: [NSItemProvider], preferredMode: ConvertTabSubMode? = nil) -> Bool {
        let fileProviders = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
            || $0.hasItemConformingToTypeIdentifier(UTType.image.identifier)
            || $0.hasItemConformingToTypeIdentifier(UTType.item.identifier)
            || $0.hasItemConformingToTypeIdentifier(UTType.data.identifier)
        }
        guard !fileProviders.isEmpty else { return false }

        Task { @MainActor [weak self] in
            var collected: [URL] = []
            for provider in fileProviders {
                if let url = await Self.extractFileURL(from: provider) {
                    collected.append(url)
                } else if let tempURL = await provider.extractPromisedFileToTemp() {
                    collected.append(tempURL)
                }
            }
            if !collected.isEmpty {
                self?.routeIncomingURLs(collected, preferredMode: preferredMode)
            }
        }
        return true
    }

    func openFilePicker() {
        SharingStateManager.shared.beginInteraction()
        let panel = NSOpenPanel()
        panel.title = "选择文件或文件夹（自动识别转换 / 压缩 / 解压）"
        panel.prompt = "选择"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = true

        NSApp.activate(ignoringOtherApps: true)
        let response = panel.runModal()
        SharingStateManager.shared.endInteraction()

        if response == .OK && !panel.urls.isEmpty {
            routeIncomingURLs(panel.urls)
        }
    }

    func clearFiles() {
        cancelConversion()
        inputURLs = []
        sourceKind = .unsupported
        targetOptions = []
        phase = .idle
        progress = 0.0
        stageText = ""
        activeTargetTitle = ""
    }

    func returnToTargetSelection() {
        guard !inputURLs.isEmpty else {
            phase = .idle
            return
        }
        progress = 0.0
        stageText = ""
        activeTargetTitle = ""
        phase = .ready
    }

    // MARK: - Conversion Execution & Live Progress Polling

    func startConversion(to option: ConversionTargetOption) {
        guard !inputURLs.isEmpty else { return }

        // Shortcut button from Format Convert pane directly into clean ZIP packing
        if option.id == "archive_zip" {
            let paths = inputURLs.map(\.path)
            activeSubMode = .archive
            ArchiveManager.shared.loadPaths(paths, autoStartZip: true)
            return
        }

        pollTask?.cancel()
        pollTask = nil

        let jobId = UUID().uuidString
        activeJobId = jobId
        activeTargetTitle = option.title
        progress = 0.03
        stageText = "正在启动 \(option.title) 转换…"
        phase = .converting

        let paths = inputURLs.map(\.path)
        let targetFormat = option.id

        pollTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let jobStart = ProcessInfo.processInfo.systemUptime
            let started = await XPCHelperClient.shared.startFileConversion(
                jobId: jobId,
                inputPaths: paths,
                targetFormat: targetFormat
            )

            guard started else {
                if self.activeJobId == jobId {
                    self.phase = .failed(message: "无法启动转换服务，请确认源文件存在")
                    self.activeJobId = nil
                }
                return
            }

            var nilSnapshotCount = 0
            while !Task.isCancelled && self.activeJobId == jobId {
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled, self.activeJobId == jobId else { break }

                guard let snapshot = await XPCHelperClient.shared.getFileConversionStatus(jobId: jobId) else {
                    nilSnapshotCount += 1
                    if nilSnapshotCount >= 5 {
                        self.phase = .failed(message: "转换后台服务异常中断，请重试")
                        self.activeJobId = nil
                        break
                    }
                    continue
                }
                nilSnapshotCount = 0

                let status = snapshot["status"] ?? "running"
                let pct = Double(snapshot["progress"] ?? "0") ?? self.progress
                let stage = snapshot["stage"] ?? ""

                withAnimation(.easeOut(duration: 0.14)) {
                    self.progress = max(self.progress, min(1.0, pct))
                }
                if !stage.isEmpty {
                    self.stageText = stage
                }
                if status == "running" {
                    ActionFeedbackCenter.shared.reportProgress(
                        id: "convert.\(jobId)",
                        title: "转换 \(option.title)：\(stage.isEmpty ? "处理中…" : stage)",
                        progress: self.progress
                    )
                }

                switch status {
                case "completed":
                    let elapsedMs = (ProcessInfo.processInfo.systemUptime - jobStart) * 1000.0
                    RuntimeDiagnostics.shared.recordModuleExecution(
                        id: "convert.job",
                        displayName: "文件格式转换",
                        localMs: nil, // Only end-to-end latency is measured here.
                        totalMs: elapsedMs,
                        includesExternalWait: true
                    )
                    let outPath = snapshot["outputPath"] ?? ""
                    withAnimation(.easeInOut(duration: 0.18)) {
                        self.progress = 1.0
                        self.phase = .completed(outputPath: outPath)
                        BoringViewCoordinator.shared.resultReady(.converter)
                    }
                    self.activeJobId = nil
                    if !outPath.isEmpty {
                        let outURL = URL(fileURLWithPath: outPath)
                        ActionFeedbackCenter.shared.reportSuccess(
                            id: "convert.\(jobId)",
                            title: "转换完成 · \(outURL.lastPathComponent)",
                            primaryAction: ActionFeedbackAction(label: "查看", accessibilityLabel: "在访达中查看转换结果") {
                                NSWorkspace.shared.activateFileViewerSelecting([outURL])
                            }
                        )
                    }
                    return

                case "failed":
                    let elapsedMs = (ProcessInfo.processInfo.systemUptime - jobStart) * 1000.0
                    RuntimeDiagnostics.shared.recordModuleExecution(
                        id: "convert.job",
                        displayName: "文件格式转换",
                        localMs: nil, // Only end-to-end latency is measured here.
                        totalMs: elapsedMs,
                        includesExternalWait: true
                    )
                    let errMsg = snapshot["error"] ?? "转换失败"
                    withAnimation(.easeInOut(duration: 0.18)) {
                        self.phase = .failed(message: errMsg.isEmpty ? "转换失败" : errMsg)
                    }
                    self.activeJobId = nil
                    ActionFeedbackCenter.shared.reportError(
                        id: "convert.\(jobId)",
                        title: errMsg.isEmpty ? "文件转换失败" : errMsg
                    )
                    return

                case "cancelled":
                    ActionFeedbackCenter.shared.dismiss(id: "convert.\(jobId)")
                    withAnimation(.easeInOut(duration: 0.18)) {
                        self.progress = 0.0
                        self.stageText = ""
                        self.phase = self.inputURLs.isEmpty ? .idle : .ready
                    }
                    self.activeJobId = nil
                    return

                default:
                    continue
                }
            }
        }
    }

    func cancelConversion() {
        pollTask?.cancel()
        pollTask = nil
        if let jobId = activeJobId {
            activeJobId = nil
            Task {
                _ = await XPCHelperClient.shared.cancelFileConversion(jobId: jobId)
            }
        }
        if case .converting = phase {
            progress = 0.0
            stageText = ""
            phase = inputURLs.isEmpty ? .idle : .ready
        }
    }

    // MARK: - Output Actions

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

    func savedDirectoryLabel(for outputPath: String) -> String {
        guard !outputPath.isEmpty else { return "已保存至原文件同目录" }
        let outDir = URL(fileURLWithPath: outputPath).deletingLastPathComponent().standardizedFileURL.path
        if let first = inputURLs.first {
            let srcDir = first.deletingLastPathComponent().standardizedFileURL.path
            if outDir == srcDir {
                return "已保存至原文件同目录"
            }
        }
        if let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first?.standardizedFileURL.path,
           outDir == desktop {
            return "已保存至桌面"
        }
        let dirName = URL(fileURLWithPath: outDir).lastPathComponent
        return dirName.isEmpty ? "已保存至原文件同目录" : "已保存至 \(dirName)"
    }

    func outputSummary(for path: String) -> (name: String, detail: String) {
        let url = URL(fileURLWithPath: path)
        let name = url.lastPathComponent
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
            let count = (try? FileManager.default.contentsOfDirectory(atPath: path).count) ?? 0
            return (name, "已生成文件夹 · 共 \(count) 个文件")
        }
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
            return (name, Self.formatBytes(Int64(size)))
        }
        let parentName = url.deletingLastPathComponent().lastPathComponent
        return (name, parentName.isEmpty ? "已完成导出" : "已保存至 \(parentName)")
    }

    // MARK: - Classification & Target Matrix

    private func classify(ext: String) -> SourceFileKind {
        if ext == "pdf" { return .pdf }
        if Self.imageExts.contains(ext) { return .images }
        if Self.docExts.contains(ext) { return .document }
        if Self.videoExts.contains(ext) { return .video }
        if Self.audioExts.contains(ext) { return .audio }
        return .unsupported
    }

    private func buildTargetOptions(for kind: SourceFileKind, sourceExt: String, count: Int) -> [ConversionTargetOption] {
        let quickZip = ConversionTargetOption(id: "archive_zip", title: "打包 ZIP", subtitle: "干净归档", accent: false)
        switch kind {
        case .images:
            let all: [ConversionTargetOption] = [
                ConversionTargetOption(id: "pdf", title: count > 1 ? "合 PDF" : "PDF", subtitle: count > 1 ? "合并多页" : "导出文档", accent: true),
                ConversionTargetOption(id: "jpg", title: "JPG", subtitle: "通用压缩", accent: false),
                ConversionTargetOption(id: "png", title: "PNG", subtitle: "无损透明", accent: false),
                ConversionTargetOption(id: "heic", title: "HEIC", subtitle: "高效小图", accent: false),
                ConversionTargetOption(id: "tiff", title: "TIFF", subtitle: "印刷无损", accent: false),
                ConversionTargetOption(id: "bmp", title: "BMP", subtitle: "位图", accent: false)
            ]
            if count > 1 { return all + [quickZip] }
            let normalizedSrc = (sourceExt == "jpeg") ? "jpg" : (sourceExt == "heif" ? "heic" : (sourceExt == "tif" ? "tiff" : sourceExt))
            return all.filter { $0.id != normalizedSrc } + [quickZip]

        case .pdf:
            return [
                ConversionTargetOption(id: "png", title: "PNG 图片", subtitle: "高清逐页", accent: true),
                ConversionTargetOption(id: "jpg", title: "JPG 图片", subtitle: "小体积页图", accent: false),
                ConversionTargetOption(id: "txt", title: "TXT 文字", subtitle: "提取全文", accent: false),
                ConversionTargetOption(id: "docx", title: "Word", subtitle: "DOCX 文档", accent: false),
                quickZip
            ]

        case .document:
            let all: [ConversionTargetOption] = [
                ConversionTargetOption(id: "pdf", title: "PDF", subtitle: "A4 分页", accent: true),
                ConversionTargetOption(id: "docx", title: "Word", subtitle: "DOCX", accent: false),
                ConversionTargetOption(id: "html", title: "HTML", subtitle: "网页", accent: false),
                ConversionTargetOption(id: "rtf", title: "RTF", subtitle: "富文本", accent: false),
                ConversionTargetOption(id: "txt", title: "TXT", subtitle: "纯文本", accent: false)
            ]
            let normalizedSrc = (sourceExt == "htm") ? "html" : sourceExt
            return all.filter { $0.id != normalizedSrc } + [quickZip]

        case .video:
            var options: [ConversionTargetOption] = []
            if sourceExt != "mp4" {
                options.append(ConversionTargetOption(id: "mp4", title: "MP4", subtitle: "通用高清", accent: true))
                options.append(ConversionTargetOption(id: "mp4_small", title: "MP4 压缩", subtitle: "瘦身省空间", accent: false))
            } else {
                options.append(ConversionTargetOption(id: "mp4_small", title: "MP4 压缩", subtitle: "瘦身省空间", accent: true))
            }
            let moreVideos: [ConversionTargetOption] = [
                ConversionTargetOption(id: "mov", title: "MOV", subtitle: "苹果原生", accent: false),
                ConversionTargetOption(id: "mkv", title: "MKV", subtitle: "高兼容", accent: false),
                ConversionTargetOption(id: "webm", title: "WebM", subtitle: "网页视频", accent: false),
                ConversionTargetOption(id: "avi", title: "AVI", subtitle: "传统兼容", accent: false),
                ConversionTargetOption(id: "gif", title: "GIF 动图", subtitle: "15fps 精简", accent: false),
                ConversionTargetOption(id: "mp3", title: "提取 MP3", subtitle: "音频", accent: false),
                ConversionTargetOption(id: "m4a", title: "提取 M4A", subtitle: "AAC 音频", accent: false),
                ConversionTargetOption(id: "wav", title: "提取 WAV", subtitle: "无损音频", accent: false)
            ]
            options.append(contentsOf: moreVideos.filter { $0.id != sourceExt })
            options.append(quickZip)
            return options

        case .audio:
            let all: [ConversionTargetOption] = [
                ConversionTargetOption(id: "mp3", title: "MP3", subtitle: "通用兼容", accent: true),
                ConversionTargetOption(id: "m4a", title: "M4A", subtitle: "AAC 高效", accent: false),
                ConversionTargetOption(id: "wav", title: "WAV", subtitle: "无损 PCM", accent: false),
                ConversionTargetOption(id: "flac", title: "FLAC", subtitle: "无损压缩", accent: false),
                ConversionTargetOption(id: "ogg", title: "OGG", subtitle: "Opus 轻量", accent: false)
            ]
            return all.filter { $0.id != sourceExt } + [quickZip]

        case .unsupported:
            return []
        }
    }

    // MARK: - Private Utilities

    private func isDirectory(_ url: URL) -> Bool {
        let safeURL = url.normalizedFilePathURL
        return safeURL.accessSecurityScopedResource { scoped in
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: scoped.path, isDirectory: &isDir) && isDir.boolValue
        }
    }

    private static func extractFileURL(from provider: NSItemProvider) async -> URL? {
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            let loaded: URL? = await withCheckedContinuation { continuation in
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    var resolved: URL?
                    if let url = item as? URL {
                        resolved = url
                    } else if let nsurl = item as? NSURL {
                        resolved = nsurl as URL
                    } else if let data = item as? Data {
                        if let raw = String(data: data, encoding: .utf8) {
                            let str = raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\0")))
                            if let url = URL(string: str), url.isFileURL {
                                resolved = url
                            } else if str.hasPrefix("/") {
                                resolved = URL(fileURLWithPath: str)
                            }
                        }
                        if resolved == nil {
                            let bookmark = Bookmark(data: data)
                            resolved = bookmark.resolveURL()
                        }
                    } else if let raw = item as? String {
                        let str = raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\0")))
                        if let url = URL(string: str), url.isFileURL {
                            resolved = url
                        } else if str.hasPrefix("/") {
                            resolved = URL(fileURLWithPath: str)
                        }
                    }
                    continuation.resume(returning: resolved?.normalizedFilePathURL)
                }
            }
            if let loaded, loaded.isFileURL { return loaded }
        }
        if provider.canLoadObject(ofClass: URL.self) {
            return await withCheckedContinuation { continuation in
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url, url.isFileURL else {
                        continuation.resume(returning: nil)
                        return
                    }
                    continuation.resume(returning: url.normalizedFilePathURL)
                }
            }
        }
        return nil
    }

    private static func formatBytes(_ bytes: Int64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let kb = Double(bytes) / 1024.0
        if kb < 1024.0 { return String(format: "%.0f KB", kb) }
        let mb = kb / 1024.0
        if mb < 1024.0 { return String(format: "%.1f MB", mb) }
        return String(format: "%.2f GB", mb / 1024.0)
    }
}
