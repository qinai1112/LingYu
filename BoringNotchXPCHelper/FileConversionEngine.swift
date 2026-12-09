//
//  FileConversionEngine.swift
//  BoringNotchXPCHelper
//
//  Unsandboxed universal file format conversion engine with real-time progress tracking:
//  - Images <-> JPG / PNG / HEIC / TIFF / BMP / PDF (single & multi-image)
//  - PDF -> PNG / JPG (multi-page) / TXT / DOCX
//  - Documents (DOCX / DOC / RTF / HTML / TXT / MD / ODT) <-> PDF / DOCX / HTML / RTF / TXT
//  - Videos <-> MP4 / MP4(Compressed) / MOV / MKV / WebM / AVI / GIF / MP3 / M4A / WAV (ffmpeg + AVFoundation fallback)
//  - Audio <-> MP3 / M4A / WAV / FLAC / OGG
//

import AppKit
import AVFoundation
import CoreImage
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

final class FileConversionEngine {
    static let shared = FileConversionEngine()
    private static let ciContext = CIContext()

    private final class JobState {
        var status: String = "running" // running, completed, failed, cancelled
        var progress: Double = 0.0
        var stage: String = "准备转换…"
        var outputPath: String = ""
        var error: String = ""
        var isCancelled: Bool = false
        var activeProcess: Process?
        var activeExportSession: AVAssetExportSession?
    }

    private let lock = NSLock()
    private var jobs: [String: JobState] = [:]
    private let workQueue = DispatchQueue(label: "boringNotch.fileConversionEngine", qos: .userInitiated, attributes: .concurrent)

    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "heic", "heif", "webp", "tiff", "tif", "bmp", "gif", "avif", "icns"
    ]
    private static let documentExtensions: Set<String> = [
        "docx", "doc", "rtf", "txt", "html", "htm", "md", "markdown", "odt", "webarchive"
    ]
    private static let videoExtensions: Set<String> = [
        "mp4", "mov", "mkv", "avi", "flv", "wmv", "webm", "m4v", "ts", "mts", "mpg", "mpeg", "3gp", "ogv"
    ]
    private static let audioExtensions: Set<String> = [
        "mp3", "m4a", "wav", "flac", "aac", "ogg", "opus", "wma", "aiff", "aif"
    ]

    private init() {}

    // MARK: - Tool Discovery

    func findFFmpeg() -> String? {
        let candidates = [
            "/opt/homebrew/bin/ffmpeg",
            "/usr/local/bin/ffmpeg",
            "/usr/bin/ffmpeg"
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private func findFFprobe() -> String? {
        let candidates = [
            "/opt/homebrew/bin/ffprobe",
            "/usr/local/bin/ffprobe",
            "/usr/bin/ffprobe"
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    // MARK: - Public XPC Control API

    func startJob(jobId: String, inputPaths: [String], targetFormat: String) -> Bool {
        let validPaths = inputPaths.filter { FileManager.default.fileExists(atPath: $0) }
        guard !validPaths.isEmpty else { return false }

        let state = JobState()
        lock.lock()
        jobs[jobId] = state
        lock.unlock()

        let normalizedTarget = targetFormat.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        workQueue.async { [weak self] in
            self?.runJob(jobId: jobId, inputPaths: validPaths, targetFormat: normalizedTarget)
        }
        return true
    }

    func statusSnapshot(jobId: String) -> [String: String]? {
        lock.lock()
        defer { lock.unlock() }
        guard let job = jobs[jobId] else { return nil }
        return [
            "status": job.status,
            "progress": String(format: "%.4f", max(0.0, min(1.0, job.progress))),
            "stage": job.stage,
            "outputPath": job.outputPath,
            "error": job.error
        ]
    }

    func cancelJob(jobId: String) -> Bool {
        lock.lock()
        guard let job = jobs[jobId] else {
            lock.unlock()
            return false
        }
        job.isCancelled = true
        job.status = "cancelled"
        job.stage = "已取消转换"
        let proc = job.activeProcess
        let session = job.activeExportSession
        lock.unlock()

        if let proc, proc.isRunning {
            proc.terminate()
        }
        session?.cancelExport()
        return true
    }

    private func isCancelled(_ jobId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return jobs[jobId]?.isCancelled ?? true
    }

    private func updateJob(_ jobId: String, progress: Double? = nil, stage: String? = nil) {
        lock.lock()
        defer { lock.unlock() }
        guard let job = jobs[jobId], !job.isCancelled else { return }
        if let p = progress { job.progress = max(0.0, min(1.0, p)) }
        if let s = stage { job.stage = s }
    }

    private func completeJob(_ jobId: String, outputPath: String, stage: String = "转换完成") {
        lock.lock()
        defer { lock.unlock() }
        guard let job = jobs[jobId], !job.isCancelled else { return }
        job.status = "completed"
        job.progress = 1.0
        job.stage = stage
        job.outputPath = outputPath
        job.activeProcess = nil
        job.activeExportSession = nil
    }

    private func failJob(_ jobId: String, message: String) {
        lock.lock()
        defer { lock.unlock() }
        guard let job = jobs[jobId], !job.isCancelled else { return }
        job.status = "failed"
        job.error = message
        job.stage = "转换失败"
        job.activeProcess = nil
        job.activeExportSession = nil
    }

    private func setActiveProcess(_ jobId: String, process: Process?) {
        lock.lock()
        jobs[jobId]?.activeProcess = process
        lock.unlock()
    }

    private func setActiveExportSession(_ jobId: String, session: AVAssetExportSession?) {
        lock.lock()
        jobs[jobId]?.activeExportSession = session
        lock.unlock()
    }

    // MARK: - Routing

    private func runJob(jobId: String, inputPaths: [String], targetFormat: String) {
        let firstURL = URL(fileURLWithPath: inputPaths[0])
        let ext = firstURL.pathExtension.lowercased()

        if ext == "pdf" {
            convertFromPDF(jobId: jobId, inputURL: firstURL, targetFormat: targetFormat)
        } else if Self.imageExtensions.contains(ext) {
            let urls = inputPaths.map { URL(fileURLWithPath: $0) }
            convertFromImages(jobId: jobId, inputURLs: urls, targetFormat: targetFormat)
        } else if Self.documentExtensions.contains(ext) {
            convertFromDocument(jobId: jobId, inputURL: firstURL, targetFormat: targetFormat)
        } else if Self.videoExtensions.contains(ext) || Self.audioExtensions.contains(ext) {
            convertMedia(jobId: jobId, inputURL: firstURL, targetFormat: targetFormat)
        } else {
            failJob(jobId, message: "暂不支持源格式 .\(ext)")
        }
    }

    // MARK: - Output Destination Helper

    /// Shared output directory resolver across XPC helper engines (FileConverter, Archive, VideoTrim, ImageTools).
    /// Always prefers the source file's parent directory; only falls back to Desktop when the source lives inside
    /// a hidden app container / temporary staging folder or a genuinely read-only volume.
    /// Uses a real atomic probe instead of `FileManager.isWritableFile(atPath:)` because POSIX `access(W_OK)`
    /// falsely returns `false` on macOS TCC-protected folders (e.g. ~/Downloads, ~/Documents) prior to write!
    static func resolveWritableOutputDirectory(near sourceURL: URL) -> URL {
        let fm = FileManager.default
        let desktopDir = fm.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Desktop", isDirectory: true)

        let parent = sourceURL.deletingLastPathComponent().standardizedFileURL
        let path = parent.path
        guard !path.isEmpty, path != "/" else {
            return desktopDir
        }

        // Never hide outputs inside sandbox containers, app internal staging folders, or OS temp dirs
        let isHiddenContainerOrTemp = path.contains("/Library/Containers/")
            || path.contains("/Library/Group Containers/")
            || path.contains("/Library/Application Support/BoringNotch")
            || path.hasPrefix("/var/folders/")
            || path.hasPrefix("/private/var/folders/")
            || path.hasPrefix("/tmp/")
            || path.hasPrefix("/private/tmp/")

        if !isHiddenContainerOrTemp {
            let probe = parent.appendingPathComponent(".lingyu_write_probe_\(UUID().uuidString.prefix(8))")
            do {
                try Data().write(to: probe, options: .atomic)
                try? fm.removeItem(at: probe)
                return parent
            } catch {
                // Directory is genuinely read-only (e.g. mounted DMG / read-only volume) or TCC-denied -> fallback
            }
        }

        return desktopDir
    }

    private func destinationDirectory(near sourceURL: URL) -> URL {
        Self.resolveWritableOutputDirectory(near: sourceURL)
    }

    private func uniqueOutputURL(near sourceURL: URL, stem: String, ext: String) -> URL {
        let dir = destinationDirectory(near: sourceURL)
        let fm = FileManager.default
        let baseName = ext.isEmpty ? stem : "\(stem).\(ext)"
        var candidate = dir.appendingPathComponent(baseName)
        var counter = 1
        while fm.fileExists(atPath: candidate.path) {
            let numbered = ext.isEmpty ? "\(stem) (\(counter))" : "\(stem) (\(counter)).\(ext)"
            candidate = dir.appendingPathComponent(numbered)
            counter += 1
        }
        return candidate
    }

    // MARK: - 1. Image -> Image / PDF

    private func convertFromImages(jobId: String, inputURLs: [URL], targetFormat: String) {
        guard let first = inputURLs.first else {
            failJob(jobId, message: "没有可转换的图片")
            return
        }

        if targetFormat == "pdf" {
            updateJob(jobId, progress: 0.05, stage: "正在生成 PDF…")
            let doc = PDFDocument()
            let total = Double(inputURLs.count)
            var inserted = 0

            for (i, url) in inputURLs.enumerated() {
                if isCancelled(jobId) { return }
                updateJob(jobId, progress: 0.08 + 0.82 * (Double(i) / max(total, 1)), stage: "正在写入第 \(i + 1)/\(inputURLs.count) 张图片…")
                guard let nsImage = NSImage(contentsOf: url),
                      let page = PDFPage(image: nsImage) else {
                    continue
                }
                doc.insert(page, at: inserted)
                inserted += 1
            }

            guard inserted > 0, let data = doc.dataRepresentation() else {
                failJob(jobId, message: "无法将图片写入 PDF")
                return
            }

            let stem = inputURLs.count > 1 ? "\(first.deletingPathExtension().lastPathComponent)_合集" : first.deletingPathExtension().lastPathComponent
            let outURL = uniqueOutputURL(near: first, stem: stem, ext: "pdf")
            do {
                try data.write(to: outURL, options: .atomic)
                completeJob(jobId, outputPath: outURL.path)
            } catch {
                failJob(jobId, message: "保存 PDF 失败：\(error.localizedDescription)")
            }
            return
        }

        // Image -> Image (single or batch)
        guard let (utType, quality, needsOpaque) = imageEncodingConfig(for: targetFormat) else {
            failJob(jobId, message: "不支持的目标图片格式：\(targetFormat.uppercased())")
            return
        }

        let total = Double(inputURLs.count)
        if inputURLs.count == 1 {
            updateJob(jobId, progress: 0.2, stage: "正在转为 \(targetFormat.uppercased())…")
            let outURL = uniqueOutputURL(near: first, stem: first.deletingPathExtension().lastPathComponent, ext: targetFormat)
            guard let data = transcodeImage(url: first, utType: utType, quality: quality, flattenOpaque: needsOpaque) else {
                failJob(jobId, message: "图片解码或编码失败")
                return
            }
            do {
                try data.write(to: outURL, options: .atomic)
                completeJob(jobId, outputPath: outURL.path)
            } catch {
                failJob(jobId, message: "保存图片失败：\(error.localizedDescription)")
            }
        } else {
            let folderURL = uniqueOutputURL(near: first, stem: "\(first.deletingPathExtension().lastPathComponent)_\(targetFormat.uppercased())", ext: "")
            do {
                try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
            } catch {
                failJob(jobId, message: "无法创建输出文件夹：\(error.localizedDescription)")
                return
            }

            var convertedCount = 0
            for (i, url) in inputURLs.enumerated() {
                if isCancelled(jobId) { return }
                updateJob(jobId, progress: 0.05 + 0.9 * (Double(i) / max(total, 1)), stage: "正在转换第 \(i + 1)/\(inputURLs.count) 张…")
                guard let data = transcodeImage(url: url, utType: utType, quality: quality, flattenOpaque: needsOpaque) else { continue }
                let stem = url.deletingPathExtension().lastPathComponent
                var fileOut = folderURL.appendingPathComponent("\(stem).\(targetFormat)")
                var dupIdx = 1
                while FileManager.default.fileExists(atPath: fileOut.path) {
                    fileOut = folderURL.appendingPathComponent("\(stem)_\(dupIdx).\(targetFormat)")
                    dupIdx += 1
                }
                if (try? data.write(to: fileOut, options: .atomic)) != nil {
                    convertedCount += 1
                }
            }

            if convertedCount == 0 {
                failJob(jobId, message: "未能转换任何图片")
            } else {
                completeJob(jobId, outputPath: folderURL.path)
            }
        }
    }

    private func imageEncodingConfig(for format: String) -> (CFString, CGFloat?, Bool)? {
        switch format {
        case "jpg", "jpeg": return (UTType.jpeg.identifier as CFString, 0.86, true)
        case "png": return (UTType.png.identifier as CFString, nil, false)
        case "heic": return (UTType.heic.identifier as CFString, 0.84, false)
        case "tiff": return (UTType.tiff.identifier as CFString, nil, false)
        case "bmp": return (UTType.bmp.identifier as CFString, nil, true)
        case "gif": return (UTType.gif.identifier as CFString, nil, false)
        default: return nil
        }
    }

    private func transcodeImage(url: URL, utType: CFString, quality: CGFloat?, flattenOpaque: Bool) -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              var cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }

        // Apply EXIF Orientation so portrait phone photos never turn sideways/upside-down after conversion
        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let orientRaw = props[kCGImagePropertyOrientation] as? UInt32,
           let orient = CGImagePropertyOrientation(rawValue: orientRaw),
           orient != .up {
            let ci = CIImage(cgImage: cgImage).oriented(orient)
            if let orientedCG = Self.ciContext.createCGImage(ci, from: ci.extent) {
                cgImage = orientedCG
            }
        }

        if flattenOpaque {
            let alpha = cgImage.alphaInfo
            let hasAlpha = !(alpha == .none || alpha == .noneSkipFirst || alpha == .noneSkipLast)
            if hasAlpha {
                let colorSpace = cgImage.colorSpace ?? CGColorSpaceCreateDeviceRGB()
                if let ctx = CGContext(
                    data: nil,
                    width: cgImage.width,
                    height: cgImage.height,
                    bitsPerComponent: 8,
                    bytesPerRow: 0,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                ) {
                    ctx.setFillColor(NSColor.white.cgColor)
                    ctx.fill(CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
                    ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
                    if let flat = ctx.makeImage() {
                        cgImage = flat
                    }
                }
            }
        }

        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, utType, 1, nil) else { return nil }
        var props: [CFString: Any] = [:]
        if let q = quality {
            props[kCGImageDestinationLossyCompressionQuality] = q
        }
        CGImageDestinationAddImage(dest, cgImage, props.isEmpty ? nil : (props as CFDictionary))
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    // MARK: - 2. PDF -> PNG / JPG / TXT / DOCX

    private func convertFromPDF(jobId: String, inputURL: URL, targetFormat: String) {
        updateJob(jobId, progress: 0.05, stage: "正在读取 PDF…")
        guard let doc = PDFDocument(url: inputURL), doc.pageCount > 0 else {
            failJob(jobId, message: "无法打开该 PDF 文件或文件为空")
            return
        }

        let pageCount = doc.pageCount
        let stem = inputURL.deletingPathExtension().lastPathComponent

        if targetFormat == "txt" || targetFormat == "docx" {
            var chunks: [String] = []
            for idx in 0..<pageCount {
                if isCancelled(jobId) { return }
                updateJob(jobId, progress: 0.1 + 0.75 * (Double(idx) / Double(pageCount)), stage: "正在提取第 \(idx + 1)/\(pageCount) 页文字…")
                if let text = doc.page(at: idx)?.string {
                    chunks.append(text)
                }
            }
            let fullText = chunks.joined(separator: "\n\n")
            if targetFormat == "txt" {
                let outURL = uniqueOutputURL(near: inputURL, stem: stem, ext: "txt")
                do {
                    try fullText.write(to: outURL, atomically: true, encoding: .utf8)
                    completeJob(jobId, outputPath: outURL.path)
                } catch {
                    failJob(jobId, message: "写入 TXT 失败：\(error.localizedDescription)")
                }
                return
            } else {
                // PDF -> DOCX via temporary UTF-8 txt + textutil
                updateJob(jobId, progress: 0.88, stage: "正在生成 Word 文档…")
                let tempTxt = FileManager.default.temporaryDirectory.appendingPathComponent("bn_pdf_\(UUID().uuidString).txt")
                let outURL = uniqueOutputURL(near: inputURL, stem: stem, ext: "docx")
                defer { try? FileManager.default.removeItem(at: tempTxt) }
                do {
                    try fullText.write(to: tempTxt, atomically: true, encoding: .utf8)
                    let ok = runSimpleProcess(jobId: jobId, executable: "/usr/bin/textutil", arguments: ["-convert", "docx", tempTxt.path, "-output", outURL.path])
                    if ok && FileManager.default.fileExists(atPath: outURL.path) {
                        completeJob(jobId, outputPath: outURL.path)
                    } else if !isCancelled(jobId) {
                        failJob(jobId, message: "生成 DOCX 失败")
                    }
                } catch {
                    failJob(jobId, message: "写入临时文本失败：\(error.localizedDescription)")
                }
                return
            }
        }

        // PDF -> PNG / JPG
        guard let (utType, quality, _) = imageEncodingConfig(for: targetFormat) else {
            failJob(jobId, message: "PDF 暂不支持转为 .\(targetFormat)")
            return
        }

        let singlePage = (pageCount == 1)
        let outputTargetURL: URL
        if singlePage {
            outputTargetURL = uniqueOutputURL(near: inputURL, stem: stem, ext: targetFormat)
        } else {
            outputTargetURL = uniqueOutputURL(near: inputURL, stem: "\(stem)_\(targetFormat.uppercased())页面", ext: "")
            do {
                try FileManager.default.createDirectory(at: outputTargetURL, withIntermediateDirectories: true)
            } catch {
                failJob(jobId, message: "无法创建页面文件夹：\(error.localizedDescription)")
                return
            }
        }

        let renderScale: CGFloat = 2.0 // Crisp 2x Retina PDF rendering
        for idx in 0..<pageCount {
            if isCancelled(jobId) { return }
            updateJob(jobId, progress: 0.08 + 0.88 * (Double(idx) / Double(pageCount)), stage: "正在渲染第 \(idx + 1)/\(pageCount) 页…")
            guard let page = doc.page(at: idx),
                  let cgImage = renderPDFPage(page, scale: renderScale) else {
                continue
            }

            let data = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(data, utType, 1, nil) else { continue }
            var props: [CFString: Any] = [:]
            if let q = quality {
                props[kCGImageDestinationLossyCompressionQuality] = q
            }
            CGImageDestinationAddImage(dest, cgImage, props.isEmpty ? nil : (props as CFDictionary))
            guard CGImageDestinationFinalize(dest) else { continue }

            let pageFileURL = singlePage
                ? outputTargetURL
                : outputTargetURL.appendingPathComponent(String(format: "page_%03d.%@", idx + 1, targetFormat))
            try? (data as Data).write(to: pageFileURL, options: .atomic)
        }

        completeJob(jobId, outputPath: outputTargetURL.path)
    }

    private func renderPDFPage(_ page: PDFPage, scale: CGFloat) -> CGImage? {
        let bounds = page.bounds(for: .mediaBox)
        let width = max(1, Int(round(bounds.width * scale)))
        let height = max(1, Int(round(bounds.height * scale)))
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            return nil
        }

        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -bounds.origin.x, y: -bounds.origin.y)
        page.draw(with: .mediaBox, to: ctx)
        return ctx.makeImage()
    }

    // MARK: - 3. Documents (DOCX / DOC / RTF / HTML / TXT / MD / ODT) -> PDF / DOCX / HTML / RTF / TXT

    private func convertFromDocument(jobId: String, inputURL: URL, targetFormat: String) {
        let ext = inputURL.pathExtension.lowercased()
        let stem = inputURL.deletingPathExtension().lastPathComponent
        updateJob(jobId, progress: 0.15, stage: "正在解析文档内容…")

        // Pre-convert Markdown to clean styled HTML when source is .md / .markdown
        var effectiveSourceURL = inputURL
        var tempHTMLURL: URL? = nil
        if ext == "md" || ext == "markdown" {
            if let mdText = try? String(contentsOf: inputURL, encoding: .utf8) {
                let html = markdownToStyledHTML(mdText, title: stem)
                let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("bn_md_\(UUID().uuidString).html")
                if (try? html.write(to: tmp, atomically: true, encoding: .utf8)) != nil {
                    effectiveSourceURL = tmp
                    tempHTMLURL = tmp
                }
            }
        }
        defer {
            if let tempHTMLURL {
                try? FileManager.default.removeItem(at: tempHTMLURL)
            }
        }

        if targetFormat == "pdf" {
            updateJob(jobId, progress: 0.45, stage: "正在排版并生成 PDF…")
            let outURL = uniqueOutputURL(near: inputURL, stem: stem, ext: "pdf")
            let result = renderDocumentToPDF(sourceURL: effectiveSourceURL, outputURL: outURL)
            if isCancelled(jobId) { return }
            switch result {
            case .success:
                completeJob(jobId, outputPath: outURL.path)
            case .failure(let err):
                failJob(jobId, message: "文档转 PDF 失败：\(err.localizedDescription)")
            }
            return
        }

        // DOCX / HTML / RTF / TXT / ODT via macOS built-in textutil
        let textutilTargets: Set<String> = ["docx", "doc", "rtf", "html", "txt", "odt"]
        guard textutilTargets.contains(targetFormat) else {
            failJob(jobId, message: "文档暂不支持转为 .\(targetFormat)")
            return
        }

        updateJob(jobId, progress: 0.45, stage: "正在转换为 \(targetFormat.uppercased())…")
        let outURL = uniqueOutputURL(near: inputURL, stem: stem, ext: targetFormat)
        let ok = runSimpleProcess(
            jobId: jobId,
            executable: "/usr/bin/textutil",
            arguments: ["-convert", targetFormat, effectiveSourceURL.path, "-output", outURL.path]
        )

        if isCancelled(jobId) { return }
        if ok && FileManager.default.fileExists(atPath: outURL.path) {
            completeJob(jobId, outputPath: outURL.path)
        } else {
            failJob(jobId, message: "文档转换失败，请确认源文件未加密或损坏")
        }
    }

    private func renderDocumentToPDF(sourceURL: URL, outputURL: URL) -> Result<Void, Error> {
        var outcome: Result<Void, Error> = .failure(NSError(domain: "FileConversionEngine", code: -1, userInfo: [NSLocalizedDescriptionKey: "未知渲染错误"]))

        let work = {
            do {
                let app = NSApplication.shared
                app.setActivationPolicy(.prohibited)

                let attributed: NSAttributedString
                let ext = sourceURL.pathExtension.lowercased()
                if ext == "txt" {
                    let text = try String(contentsOf: sourceURL, encoding: .utf8)
                    let para = NSMutableParagraphStyle()
                    para.lineSpacing = 4
                    attributed = NSAttributedString(
                        string: text,
                        attributes: [
                            .font: NSFont.systemFont(ofSize: 12),
                            .foregroundColor: NSColor.black,
                            .paragraphStyle: para
                        ]
                    )
                } else {
                    attributed = try NSAttributedString(url: sourceURL, options: [:], documentAttributes: nil)
                }

                let printInfo = NSPrintInfo()
                printInfo.paperSize = NSSize(width: 595.2, height: 841.8) // A4
                printInfo.topMargin = 50
                printInfo.bottomMargin = 50
                printInfo.leftMargin = 50
                printInfo.rightMargin = 50
                printInfo.horizontalPagination = .fit
                printInfo.verticalPagination = .automatic
                printInfo.isHorizontallyCentered = false
                printInfo.isVerticallyCentered = false
                printInfo.jobDisposition = .save
                printInfo.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = outputURL

                let printableWidth = printInfo.paperSize.width - printInfo.leftMargin - printInfo.rightMargin
                let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: printableWidth, height: 10))
                textView.isVerticallyResizable = true
                textView.isHorizontallyResizable = false
                textView.textContainer?.widthTracksTextView = true
                textView.textContainer?.containerSize = NSSize(width: printableWidth, height: CGFloat.greatestFiniteMagnitude)
                textView.backgroundColor = .white
                textView.drawsBackground = true
                textView.textStorage?.setAttributedString(attributed)
                if let tc = textView.textContainer {
                    textView.layoutManager?.ensureLayout(for: tc)
                }
                textView.sizeToFit()

                let op = NSPrintOperation(view: textView, printInfo: printInfo)
                op.showsPrintPanel = false
                op.showsProgressPanel = false
                let ok = op.run()
                if ok && FileManager.default.fileExists(atPath: outputURL.path) {
                    outcome = .success(())
                } else {
                    outcome = .failure(NSError(domain: "FileConversionEngine", code: -2, userInfo: [NSLocalizedDescriptionKey: "PDF 渲染未能输出文件"]))
                }
            } catch {
                outcome = .failure(error)
            }
        }

        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.sync(execute: work)
        }
        return outcome
    }

    private func markdownToStyledHTML(_ md: String, title: String) -> String {
        var htmlLines: [String] = []
        var inCodeBlock = false
        for rawLine in md.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                htmlLines.append(inCodeBlock ? "</code></pre>" : "<pre><code>")
                inCodeBlock.toggle()
                continue
            }
            let escaped = rawLine
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
            if inCodeBlock {
                htmlLines.append(escaped)
            } else if escaped.hasPrefix("### ") {
                htmlLines.append("<h3>\(escaped.dropFirst(4))</h3>")
            } else if escaped.hasPrefix("## ") {
                htmlLines.append("<h2>\(escaped.dropFirst(3))</h2>")
            } else if escaped.hasPrefix("# ") {
                htmlLines.append("<h1>\(escaped.dropFirst(2))</h1>")
            } else if escaped.hasPrefix("- ") || escaped.hasPrefix("* ") {
                htmlLines.append("<p>• \(escaped.dropFirst(2))</p>")
            } else if trimmed.isEmpty {
                htmlLines.append("<br/>")
            } else {
                htmlLines.append("<p>\(escaped)</p>")
            }
        }
        if inCodeBlock { htmlLines.append("</code></pre>") }
        return """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <title>\(title)</title>
        <style>
          body { font-family: -apple-system, "PingFang SC", sans-serif; font-size: 13px; line-height: 1.65; color: #111; }
          h1 { font-size: 21px; margin: 12px 0 8px; }
          h2 { font-size: 17px; margin: 10px 0 6px; }
          h3 { font-size: 15px; margin: 8px 0 4px; }
          p { margin: 4px 0; }
          pre { background: #f4f5f7; padding: 8px 10px; border-radius: 6px; font-family: Menlo, monospace; font-size: 11px; white-space: pre-wrap; }
        </style>
        </head>
        <body>\(htmlLines.joined(separator: "\n"))</body>
        </html>
        """
    }

    // MARK: - 4 & 5. Video & Audio Conversion (FFmpeg with Real-Time Progress + AVFoundation Fallback)

    private func convertMedia(jobId: String, inputURL: URL, targetFormat: String) {
        if let ffmpegPath = findFFmpeg() {
            convertMediaWithFFmpeg(jobId: jobId, ffmpegPath: ffmpegPath, inputURL: inputURL, targetFormat: targetFormat)
        } else {
            convertMediaWithAVFoundation(jobId: jobId, inputURL: inputURL, targetFormat: targetFormat)
        }
    }

    private func probeDurationSeconds(inputURL: URL) -> Double {
        if let ffprobe = findFFprobe() {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: ffprobe)
            p.arguments = [
                "-v", "error",
                "-show_entries", "format=duration",
                "-of", "default=noprint_wrappers=1:nokey=1",
                inputURL.path
            ]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = Pipe()
            do {
                try p.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                if let str = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   let val = Double(str), val.isFinite, val > 0 {
                    return val
                }
            } catch {}
        }

        let asset = AVURLAsset(url: inputURL)
        let sec = CMTimeGetSeconds(asset.duration)
        return (sec.isFinite && sec > 0) ? sec : 0
    }

    private func convertMediaWithFFmpeg(jobId: String, ffmpegPath: String, inputURL: URL, targetFormat: String) {
        updateJob(jobId, progress: 0.02, stage: "正在分析音视频信息…")
        let duration = probeDurationSeconds(inputURL: inputURL)
        if isCancelled(jobId) { return }

        let stem = inputURL.deletingPathExtension().lastPathComponent
        let (outExt, outStem, primaryArgs, fallbackArgs) = ffmpegArguments(for: targetFormat, stem: stem)
        guard !primaryArgs.isEmpty else {
            failJob(jobId, message: "暂不支持目标音视频格式：\(targetFormat.uppercased())")
            return
        }

        let outURL = uniqueOutputURL(near: inputURL, stem: outStem, ext: outExt)
        let displayTarget = targetFormat == "mp4_small" ? "MP4(压缩)" : targetFormat.uppercased()

        let primaryOK = runFFmpegWithProgress(
            jobId: jobId,
            ffmpegPath: ffmpegPath,
            inputURL: inputURL,
            outputURL: outURL,
            codecArgs: primaryArgs,
            totalDuration: duration,
            displayTarget: displayTarget
        )

        if isCancelled(jobId) {
            try? FileManager.default.removeItem(at: outURL)
            return
        }

        if primaryOK && FileManager.default.fileExists(atPath: outURL.path) {
            completeJob(jobId, outputPath: outURL.path)
            return
        }

        // If hardware VideoToolbox encoder failed on an unusual source stream, retry cleanly with software libx264
        if let fallbackArgs {
            try? FileManager.default.removeItem(at: outURL)
            updateJob(jobId, progress: 0.05, stage: "切换兼容模式转码 \(displayTarget)…")
            let fallbackOK = runFFmpegWithProgress(
                jobId: jobId,
                ffmpegPath: ffmpegPath,
                inputURL: inputURL,
                outputURL: outURL,
                codecArgs: fallbackArgs,
                totalDuration: duration,
                displayTarget: displayTarget
            )
            if isCancelled(jobId) {
                try? FileManager.default.removeItem(at: outURL)
                return
            }
            if fallbackOK && FileManager.default.fileExists(atPath: outURL.path) {
                completeJob(jobId, outputPath: outURL.path)
                return
            }
        }

        try? FileManager.default.removeItem(at: outURL)
        failJob(jobId, message: "转码 \(displayTarget) 失败，请检查源文件是否完整")
    }

    private func ffmpegArguments(for targetFormat: String, stem: String) -> (ext: String, outStem: String, primary: [String], fallback: [String]?) {
        switch targetFormat {
        case "mp4":
            return (
                "mp4",
                stem,
                ["-vf", "scale=trunc(iw/2)*2:trunc(ih/2)*2", "-c:v", "h264_videotoolbox", "-q:v", "65", "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "192k", "-movflags", "+faststart"],
                ["-vf", "scale=trunc(iw/2)*2:trunc(ih/2)*2", "-c:v", "libx264", "-preset", "fast", "-crf", "22", "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "192k", "-movflags", "+faststart"]
            )
        case "mp4_small":
            return (
                "mp4",
                "\(stem)_压缩",
                ["-vf", "scale='min(1920,iw)':-2", "-c:v", "libx264", "-preset", "fast", "-crf", "28", "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "128k", "-movflags", "+faststart"],
                nil
            )
        case "mov":
            return (
                "mov",
                stem,
                ["-vf", "scale=trunc(iw/2)*2:trunc(ih/2)*2", "-c:v", "h264_videotoolbox", "-q:v", "68", "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "192k"],
                ["-vf", "scale=trunc(iw/2)*2:trunc(ih/2)*2", "-c:v", "libx264", "-preset", "fast", "-crf", "20", "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "192k"]
            )
        case "mkv":
            return (
                "mkv",
                stem,
                ["-vf", "scale=trunc(iw/2)*2:trunc(ih/2)*2", "-c:v", "libx264", "-preset", "fast", "-crf", "22", "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "192k"],
                nil
            )
        case "webm":
            return (
                "webm",
                stem,
                ["-vf", "scale=trunc(iw/2)*2:trunc(ih/2)*2", "-c:v", "libvpx-vp9", "-crf", "32", "-b:v", "0", "-deadline", "realtime", "-cpu-used", "4", "-c:a", "libopus", "-b:a", "128k"],
                nil
            )
        case "avi":
            return (
                "avi",
                stem,
                ["-vf", "scale=trunc(iw/2)*2:trunc(ih/2)*2", "-c:v", "mpeg4", "-q:v", "5", "-c:a", "libmp3lame", "-b:a", "192k"],
                nil
            )
        case "gif":
            return (
                "gif",
                stem,
                ["-vf", "fps=15,scale='min(640,iw)':-1:flags=lanczos,split[s0][s1];[s0]palettegen[p];[s1][p]paletteuse"],
                nil
            )
        case "mp3":
            return ("mp3", stem, ["-vn", "-c:a", "libmp3lame", "-b:a", "192k"], nil)
        case "m4a":
            return ("m4a", stem, ["-vn", "-c:a", "aac", "-b:a", "256k"], nil)
        case "wav":
            return ("wav", stem, ["-vn", "-c:a", "pcm_s16le"], nil)
        case "flac":
            return ("flac", stem, ["-vn", "-c:a", "flac"], nil)
        case "ogg":
            return ("ogg", stem, ["-vn", "-c:a", "libopus", "-b:a", "160k"], nil)
        default:
            return ("", stem, [], nil)
        }
    }

    private func runFFmpegWithProgress(
        jobId: String,
        ffmpegPath: String,
        inputURL: URL,
        outputURL: URL,
        codecArgs: [String],
        totalDuration: Double,
        displayTarget: String
    ) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ffmpegPath)
        var args: [String] = ["-y", "-hide_banner", "-loglevel", "error", "-i", inputURL.path]
        args.append(contentsOf: codecArgs)
        args.append(contentsOf: ["-progress", "pipe:1", "-nostats", outputURL.path])
        proc.arguments = args

        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        setActiveProcess(jobId, process: proc)
        defer { setActiveProcess(jobId, process: nil) }

        let bufLock = NSLock()
        var buffer = ""
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            guard let text = String(data: chunk, encoding: .utf8) else { return }
            bufLock.lock()
            buffer += text
            let lines = buffer.components(separatedBy: .newlines)
            buffer = lines.last ?? ""
            bufLock.unlock()

            for line in lines.dropLast() {
                if line.hasPrefix("out_time_us=") {
                    let raw = String(line.dropFirst("out_time_us=".count)).trimmingCharacters(in: .whitespaces)
                    if let us = Double(raw), us >= 0, totalDuration > 0 {
                        let ratio = min(0.99, max(0.02, (us / 1_000_000.0) / totalDuration))
                        let pct = Int(round(ratio * 100))
                        self?.updateJob(jobId, progress: ratio, stage: "正在转换 \(displayTarget) (\(pct)%)…")
                    }
                } else if line.hasPrefix("out_time_ms=") {
                    let raw = String(line.dropFirst("out_time_ms=".count)).trimmingCharacters(in: .whitespaces)
                    if let us = Double(raw), us >= 0, totalDuration > 0 {
                        let ratio = min(0.99, max(0.02, (us / 1_000_000.0) / totalDuration))
                        let pct = Int(round(ratio * 100))
                        self?.updateJob(jobId, progress: ratio, stage: "正在转换 \(displayTarget) (\(pct)%)…")
                    }
                } else if line == "progress=end" {
                    self?.updateJob(jobId, progress: 0.99, stage: "正在封装文件…")
                }
            }
        }

        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
            return false
        }

        outPipe.fileHandleForReading.readabilityHandler = nil
        return proc.terminationStatus == 0
    }

    private func convertMediaWithAVFoundation(jobId: String, inputURL: URL, targetFormat: String) {
        let presetName: String
        let fileType: AVFileType
        let outExt: String
        switch targetFormat {
        case "mp4", "mp4_small":
            presetName = (targetFormat == "mp4_small") ? AVAssetExportPreset1280x720 : AVAssetExportPresetHighestQuality
            fileType = .mp4
            outExt = "mp4"
        case "mov":
            presetName = AVAssetExportPresetHighestQuality
            fileType = .mov
            outExt = "mov"
        case "m4a":
            presetName = AVAssetExportPresetAppleM4A
            fileType = .m4a
            outExt = "m4a"
        default:
            failJob(jobId, message: "转为 .\(targetFormat) 需要安装 ffmpeg（可通过 brew install ffmpeg 安装）")
            return
        }

        let asset = AVURLAsset(url: inputURL)
        guard let session = AVAssetExportSession(asset: asset, presetName: presetName) else {
            failJob(jobId, message: "系统原生引擎无法导出此媒体文件，建议安装 ffmpeg")
            return
        }

        let outURL = uniqueOutputURL(near: inputURL, stem: inputURL.deletingPathExtension().lastPathComponent, ext: outExt)
        session.outputURL = outURL
        session.outputFileType = fileType
        session.shouldOptimizeForNetworkUse = true

        setActiveExportSession(jobId, session: session)
        defer { setActiveExportSession(jobId, session: nil) }

        let semaphore = DispatchSemaphore(value: 0)
        session.exportAsynchronously {
            semaphore.signal()
        }

        while semaphore.wait(timeout: .now() + 0.15) == .timedOut {
            if isCancelled(jobId) {
                session.cancelExport()
                try? FileManager.default.removeItem(at: outURL)
                return
            }
            let p = Double(session.progress)
            let pct = Int(round(p * 100))
            updateJob(jobId, progress: min(0.99, p), stage: "正在导出 \(outExt.uppercased()) (\(pct)%)…")
        }

        if isCancelled(jobId) {
            try? FileManager.default.removeItem(at: outURL)
            return
        }

        if session.status == .completed && FileManager.default.fileExists(atPath: outURL.path) {
            completeJob(jobId, outputPath: outURL.path)
        } else {
            try? FileManager.default.removeItem(at: outURL)
            failJob(jobId, message: session.error?.localizedDescription ?? "导出失败")
        }
    }

    private func runSimpleProcess(jobId: String, executable: String, arguments: [String]) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        setActiveProcess(jobId, process: proc)
        defer { setActiveProcess(jobId, process: nil) }
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus == 0
        } catch {
            return false
        }
    }
}
