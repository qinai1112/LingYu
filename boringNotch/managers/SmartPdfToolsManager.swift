//
//  SmartPdfToolsManager.swift
//  boringNotch
//
//  Client-side state machines for:
//  1. SmartFileManager (Clop-style target-size compression, resolution-first, EXIF strip,
//     batch resize, batch rename with live preview, format convert & clean ZIP)
//  2. PdfToolboxManager (offline PDF merge, visual page manager, compression, blank-page detection,
//     diagonal watermark, known-password removal)
//

import AppKit
import Combine
import Foundation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Smart File Processing Models & Manager

enum SmartTargetSizePreset: String, CaseIterable, Identifiable {
    case mb1 = "1MB"
    case mb2 = "2MB"
    case mb5 = "5MB"
    case custom = "自定义"
    case unlimited = "不限"

    var id: String { rawValue }

    func bytes(customMBText: String) -> Int? {
        switch self {
        case .mb1: return 1 * 1024 * 1024
        case .mb2: return 2 * 1024 * 1024
        case .mb5: return 5 * 1024 * 1024
        case .unlimited: return nil
        case .custom:
            let cleaned = customMBText.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleaned.lowercased().hasSuffix("kb"),
               let kb = Double(cleaned.dropLast(2).trimmingCharacters(in: .whitespaces)), kb > 10 {
                return Int(kb * 1024)
            }
            if let mb = Double(cleaned.replacingOccurrences(of: "MB", with: "", options: .caseInsensitive).trimmingCharacters(in: .whitespaces)), mb > 0.05 {
                return Int(mb * 1024 * 1024)
            }
            return nil
        }
    }
}

enum SmartResizeMode: String, CaseIterable, Identifiable {
    case keep = "keep"
    case maxEdge = "maxEdge"
    case exactFit = "exactFit"
    case exactCrop = "exactCrop"
    case percent = "percent"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .keep: return "保持原尺寸"
        case .maxEdge: return "限制长边"
        case .exactFit: return "统一宽×高(适应)"
        case .exactCrop: return "统一宽×高(裁切)"
        case .percent: return "百分比缩放"
        }
    }
}

enum SmartOutputFormat: String, CaseIterable, Identifiable {
    case keep = "keep"
    case jpg = "jpg"
    case webp = "webp"
    case png = "png"
    case heic = "heic"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .keep: return "原格式"
        case .jpg: return "JPG"
        case .webp: return "WebP"
        case .png: return "PNG"
        case .heic: return "HEIC"
        }
    }
}

enum SmartProcessPhase: Equatable {
    case idle
    case running
    case completed(outputPath: String, outputPaths: [String], summary: String)
    case failed(message: String)
}

@MainActor
final class SmartFileManager: ObservableObject {
    static let shared = SmartFileManager()

    @Published var inputURLs: [URL] = []
    @Published var targetSizePreset: SmartTargetSizePreset = .mb2
    @Published var customSizeText: String = "1.5"
    @Published var preferOriginalResolution: Bool = true
    @Published var stripExif: Bool = true

    @Published var resizeMode: SmartResizeMode = .keep
    @Published var resizeMaxEdge: Int = 1920
    @Published var resizeWidth: Int = 1920
    @Published var resizeHeight: Int = 1080
    @Published var resizePercent: Int = 75

    @Published var renameEnabled: Bool = false
    @Published var renamePrefix: String = ""
    @Published var renameSuffix: String = "_opt"
    @Published var renameFind: String = ""
    @Published var renameReplace: String = ""
    @Published var renameTemplate: String = ""

    @Published var outputFormat: SmartOutputFormat = .keep
    @Published var packageAsZip: Bool = false
    @Published var overwriteOriginal: Bool = false

    @Published private(set) var phase: SmartProcessPhase = .idle
    @Published private(set) var progress: Double = 0
    @Published private(set) var stageText: String = ""
    @Published private(set) var stagedDragURL: URL? = nil

    private var activeJobId: String?
    private var pollTask: Task<Void, Never>?

    private init() {}

    var totalInputBytes: Int64 {
        inputURLs.reduce(Int64(0)) { sum, url in
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
            return sum + size
        }
    }

    var formattedTotalSize: String {
        ByteCountFormatter.string(fromByteCount: totalInputBytes, countStyle: .file)
    }

    var isBusy: Bool {
        if case .running = phase { return true }
        return false
    }

    func loadURLs(_ urls: [URL], append: Bool = false) {
        let local = urls.filter { $0.isFileURL }.map(\.normalizedFilePathURL)
        guard !local.isEmpty else { return }
        if append {
            var existing = Set(inputURLs.map(\.path))
            for u in local where existing.insert(u.path).inserted {
                inputURLs.append(u)
            }
        } else {
            inputURLs = local
        }
        phase = .idle
        stagedDragURL = nil

        // Smart default: if user drops a huge image (> 4MB), preselect 2MB target; if <= 2MB, 1MB
        if !append, totalInputBytes > 4 * 1024 * 1024 {
            targetSizePreset = .mb2
        } else if !append, totalInputBytes > 1024 * 1024 {
            targetSizePreset = .mb1
        }
    }

    func loadFromShelf(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        loadURLs(urls, append: false)
        FileConverterManager.shared.activeSubMode = .smart
        withAnimation(.smooth) {
            BoringViewCoordinator.shared.currentView = .converter
        }
    }

    func clearFiles() {
        cancelJob()
        inputURLs = []
        phase = .idle
        progress = 0
        stageText = ""
        stagedDragURL = nil
    }

    func openPicker() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.title = "选择需要智能处理的图片或文件"
        if panel.runModal() == .OK, !panel.urls.isEmpty {
            loadURLs(panel.urls, append: false)
        }
    }

    func previewRenameSample() -> String? {
        guard let first = inputURLs.first else { return nil }
        let base = first.deletingPathExtension().lastPathComponent
        let srcExt = first.pathExtension.lowercased()
        let outExt = outputFormat == .keep ? (srcExt.isEmpty ? "jpg" : srcExt) : outputFormat.rawValue
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd"
        let today = df.string(from: Date())
        let newBase: String
        if renameEnabled {
            let tpl = renameTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
            if !tpl.isEmpty {
                var r = tpl
                    .replacingOccurrences(of: "{name}", with: base)
                    .replacingOccurrences(of: "{date}", with: today)
                    .replacingOccurrences(of: "{001}", with: "001")
                    .replacingOccurrences(of: "{01}", with: "01")
                    .replacingOccurrences(of: "{n}", with: "1")
                if !renameFind.isEmpty {
                    r = r.replacingOccurrences(of: renameFind, with: renameReplace)
                }
                newBase = r
            } else {
                var b = base
                if !renameFind.isEmpty {
                    b = b.replacingOccurrences(of: renameFind, with: renameReplace)
                }
                newBase = "\(renamePrefix)\(b)\(renameSuffix)"
            }
        } else {
            newBase = overwriteOriginal ? base : "\(base)_opt"
        }
        return "\(first.lastPathComponent) → \(newBase).\(outExt)"
    }

    func runProcess() {
        guard !inputURLs.isEmpty, !isBusy else { return }

        struct Payload: Encodable {
            let inputPaths: [String]
            let targetMaxBytes: Int?
            let preferOriginalResolution: Bool
            let stripExif: Bool
            let resizeMode: String
            let resizeMaxEdge: Int
            let resizeWidth: Int
            let resizeHeight: Int
            let resizePercent: Int
            let renameEnabled: Bool
            let renamePrefix: String
            let renameSuffix: String
            let renameFind: String
            let renameReplace: String
            let renameTemplate: String
            let outputFormat: String
            let packageAsZip: Bool
            let overwriteOriginal: Bool
        }

        let payload = Payload(
            inputPaths: inputURLs.map(\.path),
            targetMaxBytes: targetSizePreset.bytes(customMBText: customSizeText),
            preferOriginalResolution: preferOriginalResolution,
            stripExif: stripExif,
            resizeMode: resizeMode.rawValue,
            resizeMaxEdge: resizeMaxEdge,
            resizeWidth: resizeWidth,
            resizeHeight: resizeHeight,
            resizePercent: resizePercent,
            renameEnabled: renameEnabled,
            renamePrefix: renamePrefix,
            renameSuffix: renameSuffix,
            renameFind: renameFind,
            renameReplace: renameReplace,
            renameTemplate: renameTemplate,
            outputFormat: outputFormat.rawValue,
            packageAsZip: packageAsZip,
            overwriteOriginal: overwriteOriginal
        )

        guard let data = try? JSONEncoder().encode(payload),
              let json = String(data: data, encoding: .utf8)
        else { return }

        let jobId = UUID().uuidString
        activeJobId = jobId
        phase = .running
        progress = 0.04
        stageText = "启动智能处理…"
        stagedDragURL = nil

        Task {
            let started = await XPCHelperClient.shared.startSmartFileProcess(jobId: jobId, optionsJSON: json)
            guard started else {
                phase = .failed(message: "无法启动智能处理助手")
                activeJobId = nil
                return
            }
            startPolling(jobId: jobId)
        }
    }

    func cancelJob() {
        pollTask?.cancel()
        pollTask = nil
        if let jobId = activeJobId {
            activeJobId = nil
            Task { _ = await XPCHelperClient.shared.cancelSmartFileProcess(jobId: jobId) }
        }
        LiveActivityHub.shared.removeExternal(id: "local.smartfile")
        if case .running = phase {
            phase = .idle
            progress = 0
            stageText = ""
        }
    }

    func revealOutput(_ path: String) {
        Task { _ = await XPCHelperClient.shared.lanTransferOpenPath(path: path, revealInFinder: true) }
    }

    private func startPolling(jobId: String) {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(160))
                guard let self, self.activeJobId == jobId else { return }
                guard let status = await XPCHelperClient.shared.getSmartFileProcessStatus(jobId: jobId) else { continue }
                let st = status["state"] ?? "running"
                self.progress = Double(status["progress"] ?? "0") ?? self.progress
                self.stageText = status["stage"] ?? self.stageText

                if st == "running" {
                    let pct = Int(round(self.progress * 100))
                    LiveActivityHub.shared.upsertExternal(LiveActivityItem(
                        id: "local.smartfile",
                        source: .localApi,
                        priority: 62,
                        status: .running,
                        progress: self.progress,
                        title: "智能文件处理中",
                        compactText: "\(pct)%",
                        icon: "sparkles",
                        accentHex: "#38BDF8",
                        expiresAt: Date().addingTimeInterval(30)
                    ))
                } else if st == "completed" {
                    let outPath = status["outputPath"] ?? ""
                    let summary = status["summary"] ?? "处理完成"
                    let paths: [String] = {
                        if let raw = status["outputPathsJSON"]?.data(using: .utf8),
                           let arr = try? JSONDecoder().decode([String].self, from: raw) {
                            return arr
                        }
                        return outPath.isEmpty ? [] : [outPath]
                    }()
                    self.activeJobId = nil
                    self.progress = 1.0
                    self.phase = .completed(outputPath: outPath, outputPaths: paths, summary: summary)
                    LiveActivityHub.shared.upsertExternal(LiveActivityItem(
                        id: "local.smartfile",
                        source: .localApi,
                        priority: 72,
                        status: .success,
                        progress: 1.0,
                        title: "✓ 智能处理完成",
                        compactText: summary,
                        icon: "check",
                        accentHex: "#22C55E",
                        expiresAt: Date().addingTimeInterval(6)
                    ))
                    await self.prepareDragStage(for: outPath)
                    return
                } else if st == "failed" {
                    self.activeJobId = nil
                    self.phase = .failed(message: status["error"] ?? "处理失败")
                    LiveActivityHub.shared.removeExternal(id: "local.smartfile")
                    return
                } else if st == "cancelled" {
                    self.activeJobId = nil
                    self.phase = .idle
                    LiveActivityHub.shared.removeExternal(id: "local.smartfile")
                    return
                }
            }
        }
    }

    private func prepareDragStage(for sourcePath: String) async {
        guard !sourcePath.isEmpty else { return }
        let destDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LingYuSmartDrag", isDirectory: true)
        try? FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
        if let staged = await XPCHelperClient.shared.prepareArchiveDragPath(sourcePath: sourcePath, destDir: destDir.path) {
            stagedDragURL = URL(fileURLWithPath: staged)
        }
    }
}

// MARK: - Offline PDF Toolbox Models & Manager

struct PdfPageEntry: Identifiable, Equatable {
    let id: UUID = UUID()
    let originalIndex: Int
    var rotation: Int
    let width: Int
    let height: Int
    let thumbPath: String
    var isBlank: Bool = false
}

struct PdfInspectInfo: Equatable {
    let path: String
    let fileName: String
    let fileSize: Int64
    let isEncrypted: Bool
    let isUnlocked: Bool
    let pageCount: Int
}

enum PdfCompressLevel: String, CaseIterable, Identifiable {
    case light = "light"
    case balanced = "balanced"
    case extreme = "extreme"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .light: return "轻度(高清)"
        case .balanced: return "均衡(推荐)"
        case .extreme: return "极限(小体积)"
        }
    }
}

enum PdfToolboxPhase: Equatable {
    case idle
    case running
    case completed(outputPath: String, summary: String)
    case failed(message: String)
}

@MainActor
final class PdfToolboxManager: ObservableObject {
    static let shared = PdfToolboxManager()

    @Published var inputURLs: [URL] = []
    @Published var inspectInfo: PdfInspectInfo? = nil
    @Published var pages: [PdfPageEntry] = []
    @Published var password: String = ""
    @Published var compressLevel: PdfCompressLevel = .balanced
    @Published var targetCompressMB: String = ""
    @Published var watermarkText: String = "内部资料 · 仅供查阅"
    @Published var watermarkOpacity: Double = 0.22
    @Published var blankPageIndices: Set<Int> = []
    @Published var blankScanMessage: String = ""

    @Published private(set) var phase: PdfToolboxPhase = .idle
    @Published private(set) var progress: Double = 0
    @Published private(set) var stageText: String = ""
    @Published private(set) var isInspecting: Bool = false
    @Published private(set) var stagedDragURL: URL? = nil

    private var activeJobId: String?
    private var pollTask: Task<Void, Never>?

    private init() {}

    var isBusy: Bool {
        if case .running = phase { return true }
        return false
    }

    func loadURLs(_ urls: [URL], append: Bool = false) {
        let pdfs = urls.filter { $0.isFileURL && $0.pathExtension.lowercased() == "pdf" }.map(\.normalizedFilePathURL)
        guard !pdfs.isEmpty else { return }
        if append {
            var existing = Set(inputURLs.map(\.path))
            for u in pdfs where existing.insert(u.path).inserted {
                inputURLs.append(u)
            }
        } else {
            inputURLs = pdfs
        }
        phase = .idle
        blankPageIndices = []
        blankScanMessage = ""
        stagedDragURL = nil
        if let first = inputURLs.first {
            inspectPrimary(path: first.path)
        }
    }

    func clearFiles() {
        pollTask?.cancel()
        activeJobId = nil
        inputURLs = []
        inspectInfo = nil
        pages = []
        blankPageIndices = []
        blankScanMessage = ""
        phase = .idle
        stagedDragURL = nil
    }

    func openPicker(append: Bool = false) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.pdf]
        panel.title = "选择 PDF 文档"
        if panel.runModal() == .OK, !panel.urls.isEmpty {
            loadURLs(panel.urls, append: append)
        }
    }

    func moveInputFile(from idx: Int, offset: Int) {
        let target = idx + offset
        guard inputURLs.indices.contains(idx), inputURLs.indices.contains(target) else { return }
        let item = inputURLs.remove(at: idx)
        inputURLs.insert(item, at: target)
    }

    func removeInputFile(at idx: Int) {
        guard inputURLs.indices.contains(idx) else { return }
        inputURLs.remove(at: idx)
        if let first = inputURLs.first {
            inspectPrimary(path: first.path)
        } else {
            clearFiles()
        }
    }

    func inspectPrimary(path: String? = nil) {
        guard let targetPath = path ?? inputURLs.first?.path else { return }
        isInspecting = true
        let pwd = password
        Task {
            defer { isInspecting = false }
            guard let json = await XPCHelperClient.shared.inspectPdfDocument(path: targetPath, password: pwd),
                  let data = json.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return }

            let info = PdfInspectInfo(
                path: (obj["path"] as? String) ?? targetPath,
                fileName: (obj["fileName"] as? String) ?? URL(fileURLWithPath: targetPath).lastPathComponent,
                fileSize: (obj["fileSize"] as? NSNumber)?.int64Value ?? 0,
                isEncrypted: (obj["isEncrypted"] as? Bool) ?? false,
                isUnlocked: (obj["isUnlocked"] as? Bool) ?? true,
                pageCount: (obj["pageCount"] as? Int) ?? 0
            )
            inspectInfo = info

            let rawPages = (obj["pages"] as? [[String: Any]]) ?? []
            pages = rawPages.map { p in
                PdfPageEntry(
                    originalIndex: (p["index"] as? Int) ?? 0,
                    rotation: (p["rotation"] as? Int) ?? 0,
                    width: (p["width"] as? Int) ?? 595,
                    height: (p["height"] as? Int) ?? 842,
                    thumbPath: (p["thumbPath"] as? String) ?? "",
                    isBlank: blankPageIndices.contains((p["index"] as? Int) ?? -1)
                )
            }
        }
    }

    func scanBlankPages(autoRemove: Bool = false) {
        guard let first = inputURLs.first else { return }
        blankScanMessage = "正在检测空白页…"
        let pwd = password
        Task {
            guard let json = await XPCHelperClient.shared.detectBlankPdfPages(path: first.path, password: pwd),
                  let data = json.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let indices = obj["blankIndices"] as? [Int]
            else {
                blankScanMessage = "空白页检测失败（如文档加密请先输入密码）"
                return
            }
            blankPageIndices = Set(indices)
            for i in pages.indices {
                pages[i].isBlank = blankPageIndices.contains(pages[i].originalIndex)
            }
            if indices.isEmpty {
                blankScanMessage = "未检测到空白页，文档很干净"
            } else {
                let pageNums = indices.map { "\($0 + 1)" }.joined(separator: ", ")
                blankScanMessage = "检测到 \(indices.count) 个空白页（第 \(pageNums) 页）"
                if autoRemove {
                    let kept = pages.filter { !blankPageIndices.contains($0.originalIndex) }
                    if kept.isEmpty {
                        phase = .failed(message: "全部页面均为空白页，已取消删除")
                    } else {
                        runApplyPages(kept)
                    }
                }
            }
        }
    }

    func runMerge() {
        guard inputURLs.count >= 2 else {
            phase = .failed(message: "请至少拖入 2 个 PDF 文件进行合并")
            return
        }
        startToolboxJob(action: "merge")
    }

    func runCompress() {
        guard !inputURLs.isEmpty else { return }
        let limitBytes: Int? = {
            let trimmed = targetCompressMB.trimmingCharacters(in: .whitespacesAndNewlines)
            if let mb = Double(trimmed), mb > 0.1 { return Int(mb * 1024 * 1024) }
            return nil
        }()
        startToolboxJob(action: "compress", compressLevel: compressLevel.rawValue, targetMaxBytes: limitBytes)
    }

    func runWatermark() {
        guard !inputURLs.isEmpty else { return }
        startToolboxJob(action: "watermark", watermarkText: watermarkText, watermarkOpacity: watermarkOpacity)
    }

    func runDecrypt() {
        guard !inputURLs.isEmpty else { return }
        startToolboxJob(action: "decrypt")
    }

    func runApplyPages(_ customPages: [PdfPageEntry]) {
        guard !inputURLs.isEmpty, !customPages.isEmpty else { return }
        let ops = customPages.map { ["index": $0.originalIndex, "rotation": $0.rotation] }
        startToolboxJob(action: "applyPages", pageOps: ops)
    }

    func extractPageRange(_ rangeSpec: String) {
        let total = pages.count
        guard total > 0 else { return }
        let parsed = Self.parsePageRange(rangeSpec, maxPage: total)
        guard !parsed.isEmpty else {
            phase = .failed(message: "页码范围无效（示例：1-3, 5, 8-10）")
            return
        }
        let subset = parsed.compactMap { idx in pages.indices.contains(idx) ? pages[idx] : nil }
        runApplyPages(subset)
    }

    static func parsePageRange(_ spec: String, maxPage: Int) -> [Int] {
        var result: [Int] = []
        let parts = spec.split(whereSeparator: { $0 == "," || $0 == "，" || $0 == " " })
        for rawPart in parts {
            let token = rawPart.trimmingCharacters(in: .whitespaces)
            if token.contains("-") {
                let bounds = token.split(separator: "-", maxSplits: 1)
                if bounds.count == 2, let a = Int(bounds[0]), let b = Int(bounds[1]) {
                    let lo = max(1, min(a, b))
                    let hi = min(maxPage, max(a, b))
                    if lo <= hi {
                        for p in lo...hi { result.append(p - 1) }
                    }
                }
            } else if let single = Int(token), single >= 1, single <= maxPage {
                result.append(single - 1)
            }
        }
        return result
    }

    func revealOutput(_ path: String) {
        Task { _ = await XPCHelperClient.shared.lanTransferOpenPath(path: path, revealInFinder: true) }
    }

    private func startToolboxJob(
        action: String,
        pageOps: [[String: Int]]? = nil,
        compressLevel: String? = nil,
        targetMaxBytes: Int? = nil,
        watermarkText: String? = nil,
        watermarkOpacity: Double? = nil
    ) {
        guard !isBusy, !inputURLs.isEmpty else { return }
        var dict: [String: Any] = [
            "action": action,
            "inputPaths": inputURLs.map(\.path),
            "password": password
        ]
        if let pageOps { dict["pageOps"] = pageOps }
        if let compressLevel { dict["compressLevel"] = compressLevel }
        if let targetMaxBytes { dict["targetMaxBytes"] = targetMaxBytes }
        if let watermarkText { dict["watermarkText"] = watermarkText }
        if let watermarkOpacity { dict["watermarkOpacity"] = watermarkOpacity }

        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let json = String(data: data, encoding: .utf8)
        else { return }

        let jobId = UUID().uuidString
        activeJobId = jobId
        phase = .running
        progress = 0.05
        stageText = "正在离线处理 PDF…"
        stagedDragURL = nil

        Task {
            let started = await XPCHelperClient.shared.startPdfToolboxJob(jobId: jobId, optionsJSON: json)
            guard started else {
                phase = .failed(message: "无法启动 PDF 助手")
                activeJobId = nil
                return
            }
            pollJob(jobId: jobId)
        }
    }

    private func pollJob(jobId: String) {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(160))
                guard let self, self.activeJobId == jobId else { return }
                guard let status = await XPCHelperClient.shared.getPdfToolboxStatus(jobId: jobId) else { continue }
                let st = status["state"] ?? "running"
                self.progress = Double(status["progress"] ?? "0") ?? self.progress
                self.stageText = status["stage"] ?? self.stageText

                if st == "running" {
                    LiveActivityHub.shared.upsertExternal(LiveActivityItem(
                        id: "local.pdftool",
                        source: .localApi,
                        priority: 62,
                        status: .running,
                        progress: self.progress,
                        title: "离线 PDF 处理中",
                        compactText: "\(Int(round(self.progress * 100)))%",
                        icon: "doc.richtext",
                        accentHex: "#F97316",
                        expiresAt: Date().addingTimeInterval(30)
                    ))
                } else if st == "completed" {
                    let outPath = status["outputPath"] ?? ""
                    let summary = status["summary"] ?? "PDF 处理完成"
                    self.activeJobId = nil
                    self.progress = 1.0
                    self.phase = .completed(outputPath: outPath, summary: summary)
                    LiveActivityHub.shared.upsertExternal(LiveActivityItem(
                        id: "local.pdftool",
                        source: .localApi,
                        priority: 72,
                        status: .success,
                        progress: 1.0,
                        title: "✓ PDF 处理完成",
                        compactText: summary,
                        icon: "check",
                        accentHex: "#22C55E",
                        expiresAt: Date().addingTimeInterval(6)
                    ))
                    let destDir = FileManager.default.temporaryDirectory
                        .appendingPathComponent("LingYuPdfDrag", isDirectory: true)
                    try? FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
                    if let staged = await XPCHelperClient.shared.prepareArchiveDragPath(sourcePath: outPath, destDir: destDir.path) {
                        self.stagedDragURL = URL(fileURLWithPath: staged)
                    }
                    return
                } else if st == "failed" {
                    self.activeJobId = nil
                    self.phase = .failed(message: status["error"] ?? "PDF 处理失败")
                    LiveActivityHub.shared.removeExternal(id: "local.pdftool")
                    return
                }
            }
        }
    }
}
