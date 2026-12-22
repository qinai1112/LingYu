import AppKit
import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

// MARK: - 3. Offline PDF Toolbox Engine (PDFKit + CoreGraphics)

struct PdfPageOpDTO: Decodable {
    let index: Int
    let rotation: Int
}

struct PdfToolboxOptions: Decodable {
    let action: String            // merge | applyPages | compress | watermark | decrypt
    let inputPaths: [String]
    let password: String?
    let previewVersion: String?
    let pageOps: [PdfPageOpDTO]?
    let compressLevel: String?    // light | balanced | extreme
    let targetMaxBytes: Int?
    let watermarkText: String?
    let watermarkOpacity: Double?
}

final class PdfToolboxEngine {
    static let shared = PdfToolboxEngine()

    private struct JobState {
        var state: String
        var progress: Double
        var stage: String
        var outputPath: String
        var summary: String
        var error: String
    }

    private let lock = NSLock()
    private var jobs: [String: JobState] = [:]
    private let workerQueue = DispatchQueue(label: "com.lingyu.pdftoolbox.worker", qos: .userInitiated, attributes: .concurrent)

    private init() {}

    private func version(of url: URL) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let inode = attrs[.systemFileNumber] as? NSNumber,
              let size = attrs[.size] as? NSNumber,
              let date = attrs[.modificationDate] as? Date else { return nil }
        return "\(inode)-\(size)-\(date.timeIntervalSince1970)"
    }

    func inspectDocument(path: String, password: String) -> String? {
        let url = URL(fileURLWithPath: path)
        guard let stamp = version(of: url) else { return nil }
        guard let doc = PDFDocument(url: url) else { return nil }
        let wasEncrypted = doc.isEncrypted
        var unlocked = !doc.isLocked
        if doc.isLocked && !password.isEmpty {
            unlocked = doc.unlock(withPassword: password)
        }
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value ?? 0

        var pages: [[String: Any]] = []
        if unlocked {
            let maxThumbPages = min(doc.pageCount, 80)
            for i in 0..<doc.pageCount {
                guard let page = doc.page(at: i) else { continue }
                let bounds = page.bounds(for: .mediaBox)
                let thumbnail = i < maxThumbPages ? renderPageThumbnailJPEG(page: page, maxDimension: 180) : nil
                pages.append([
                    "index": i,
                    "rotation": page.rotation,
                    "width": Int(bounds.width),
                    "height": Int(bounds.height),
                    "thumbnail": thumbnail?.base64EncodedString() ?? ""
                ])
            }
        }

        guard stamp == version(of: url) else { return nil }
        let payload: [String: Any] = [
            "previewVersion": stamp,
            "path": path,
            "fileName": url.lastPathComponent,
            "fileSize": fileSize,
            "isEncrypted": wasEncrypted,
            "isUnlocked": unlocked,
            "pageCount": unlocked ? doc.pageCount : 0,
            "pages": pages
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func detectBlankPages(path: String, password: String) -> String? {
        guard let doc = PDFDocument(url: URL(fileURLWithPath: path)) else { return nil }
        if doc.isLocked && !password.isEmpty {
            _ = doc.unlock(withPassword: password)
        }
        guard !doc.isLocked else { return nil }

        var blanks: [Int] = []
        for i in 0..<doc.pageCount {
            guard let page = doc.page(at: i) else { continue }
            if isPageVisuallyBlank(page) {
                blanks.append(i)
            }
        }
        let payload: [String: Any] = [
            "totalPages": doc.pageCount,
            "blankIndices": blanks
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func startJob(jobId: String, optionsJSON: String) -> Bool {
        guard let data = optionsJSON.data(using: .utf8),
              let options = try? JSONDecoder().decode(PdfToolboxOptions.self, from: data),
              !options.inputPaths.isEmpty
        else { return false }

        lock.lock()
        guard jobs[jobId] == nil else { lock.unlock(); return false }
        jobs[jobId] = JobState(state: "running", progress: 0.05, stage: "正在处理 PDF…", outputPath: "", summary: "", error: "")
        lock.unlock()

        workerQueue.async { [weak self] in
            self?.executeJob(jobId: jobId, options: options)
            self?.workerQueue.asyncAfter(deadline: .now() + 300) { [weak self] in
                guard let self else { return }
                self.lock.lock()
                self.jobs.removeValue(forKey: jobId)
                self.lock.unlock()
            }
        }
        return true
    }

    func getStatus(jobId: String) -> [String: String]? {
        lock.lock()
        defer { lock.unlock() }
        guard let job = jobs[jobId] else { return nil }
        return [
            "state": job.state,
            "progress": String(format: "%.3f", job.progress),
            "stage": job.stage,
            "outputPath": job.outputPath,
            "summary": job.summary,
            "error": job.error
        ]
    }

    private func updateJob(_ jobId: String, _ mutate: (inout JobState) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard var job = jobs[jobId] else { return }
        mutate(&job)
        jobs[jobId] = job
    }

    private func executeJob(jobId: String, options: PdfToolboxOptions) {
        let firstURL = URL(fileURLWithPath: options.inputPaths[0])
        let outDir = writableOutputDir(near: firstURL)
        let baseName = firstURL.deletingPathExtension().lastPathComponent
        let pwd = options.password ?? ""

        switch options.action {
        case "merge":
            let merged = PDFDocument()
            var outIndex = 0
            for (idx, p) in options.inputPaths.enumerated() {
                updateJob(jobId) {
                    $0.progress = Double(idx) / Double(max(1, options.inputPaths.count)) * 0.9
                    $0.stage = "合并第 \(idx + 1)/\(options.inputPaths.count) 个文档…"
                }
                guard let doc = PDFDocument(url: URL(fileURLWithPath: p)) else {
                    updateJob(jobId) { $0.state = "failed"; $0.error = "无法打开第 \(idx + 1) 个文档，已停止合并" }
                    return
                }
                if doc.isLocked && !pwd.isEmpty { _ = doc.unlock(withPassword: pwd) }
                guard !doc.isLocked, doc.pageCount > 0 else {
                    updateJob(jobId) { $0.state = "failed"; $0.error = "第 \(idx + 1) 个文档未解锁或没有页面" }
                    return
                }
                for pi in 0..<doc.pageCount {
                    if let page = doc.page(at: pi)?.copy() as? PDFPage {
                        merged.insert(page, at: outIndex)
                        outIndex += 1
                    } else {
                        updateJob(jobId) { $0.state = "failed"; $0.error = "第 \(idx + 1) 个文档第 \(pi + 1) 页读取失败" }
                        return
                    }
                }
            }
            guard outIndex > 0 else {
                updateJob(jobId) { $0.state = "failed"; $0.error = "未能读取有效 PDF 页面" }
                return
            }
            let outURL = uniquePdfURL(dir: outDir, base: "\(baseName)_合并")
            if let data = merged.dataRepresentation(), PDFDocument(data: data)?.pageCount == outIndex,
               (try? data.write(to: outURL, options: .withoutOverwriting)) != nil {
                updateJob(jobId) {
                    $0.state = "completed"; $0.progress = 1.0; $0.outputPath = outURL.path
                    $0.summary = "已合并 \(options.inputPaths.count) 个文档（共 \(outIndex) 页）"
                }
            } else {
                updateJob(jobId) { $0.state = "failed"; $0.error = "写出合并 PDF 失败" }
            }

        case "applyPages":
            guard let stamp = options.previewVersion, stamp == version(of: firstURL) else {
                updateJob(jobId) { $0.state = "failed"; $0.error = "原文档已变化，请重新载入后编辑" }
                return
            }
            guard let srcDoc = PDFDocument(url: firstURL) else {
                updateJob(jobId) { $0.state = "failed"; $0.error = "无法打开源 PDF" }
                return
            }
            if srcDoc.isLocked && !pwd.isEmpty { _ = srcDoc.unlock(withPassword: pwd) }
            guard !srcDoc.isLocked else {
                updateJob(jobId) { $0.state = "failed"; $0.error = "PDF 已加密，请先输入正确密码" }
                return
            }
            let ops = options.pageOps ?? []
            guard !ops.isEmpty else {
                updateJob(jobId) { $0.state = "failed"; $0.error = "至少保留 1 页" }
                return
            }
            let outDoc = PDFDocument()
            var outIdx = 0
            for (i, op) in ops.enumerated() {
                updateJob(jobId) { $0.progress = Double(i) / Double(ops.count) * 0.9 }
                guard op.index >= 0, op.index < srcDoc.pageCount,
                      let copied = srcDoc.page(at: op.index)?.copy() as? PDFPage
                else {
                    updateJob(jobId) { $0.state = "failed"; $0.error = "页面已更改，请重新载入 PDF" }
                    return
                }
                copied.rotation = ((op.rotation % 360) + 360) % 360
                outDoc.insert(copied, at: outIdx)
                outIdx += 1
            }
            let outURL = uniquePdfURL(dir: outDir, base: "\(baseName)_整理")
            if stamp == version(of: firstURL), let data = outDoc.dataRepresentation(), PDFDocument(data: data)?.pageCount == ops.count,
               (try? data.write(to: outURL, options: .withoutOverwriting)) != nil {
                updateJob(jobId) {
                    $0.state = "completed"; $0.progress = 1.0; $0.outputPath = outURL.path
                    $0.summary = "已导出 \(outIdx) 页（原 \(srcDoc.pageCount) 页）"
                }
            } else {
                updateJob(jobId) { $0.state = "failed"; $0.error = "写出整理后 PDF 失败" }
            }

        case "compress":
            guard let srcDoc = PDFDocument(url: firstURL) else {
                updateJob(jobId) { $0.state = "failed"; $0.error = "无法打开源 PDF" }
                return
            }
            if srcDoc.isLocked && !pwd.isEmpty { _ = srcDoc.unlock(withPassword: pwd) }
            guard !srcDoc.isLocked else {
                updateJob(jobId) { $0.state = "failed"; $0.error = "PDF 已加密，请先输入密码" }
                return
            }
            let inBytes = (try? FileManager.default.attributesOfItem(atPath: firstURL.path)[.size] as? NSNumber)?.int64Value ?? 0
            let level = options.compressLevel ?? "balanced"
            let (dpi, quality): (CGFloat, Double) = {
                switch level {
                case "light": return (180, 0.80)
                case "extreme": return (108, 0.48)
                default: return (144, 0.65)
                }
            }()
            let outURL = uniquePdfURL(dir: outDir, base: "\(baseName)_压缩")
            let temp = outDir.appendingPathComponent(".lingyu-\(UUID().uuidString).pdf")
            defer { try? FileManager.default.removeItem(at: temp) }
            let hasText = !(srcDoc.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let ok: Bool
            if hasText {
                ok = srcDoc.write(to: temp, withOptions: [.saveImagesAsJPEGOption: true, .optimizeImagesForScreenOption: level != "light"])
            } else {
                ok = writeCompressedPdf(srcDoc: srcDoc, to: temp, dpi: dpi, quality: quality, targetMaxBytes: options.targetMaxBytes, jobId: jobId)
            }
            if ok {
                let outBytes = (try? FileManager.default.attributesOfItem(atPath: temp.path)[.size] as? NSNumber)?.int64Value ?? 0
                guard outBytes > 0, outBytes < inBytes, outBytes <= Int64(options.targetMaxBytes ?? Int.max),
                      let result = PDFDocument(url: temp), result.pageCount == srcDoc.pageCount,
                      !hasText || result.string == srcDoc.string,
                      renamex_np(temp.path, outURL.path, UInt32(RENAME_EXCL)) == 0 else {
                    updateJob(jobId) { $0.state = "failed"; $0.error = "无法在保留页面及文字的前提下减小到目标体积，已保留原稿" }
                    return
                }
                let inStr = ByteCountFormatter.string(fromByteCount: inBytes, countStyle: .file)
                let outStr = ByteCountFormatter.string(fromByteCount: outBytes, countStyle: .file)
                let pct = inBytes > 0 ? Int(round(Double(outBytes - inBytes) / Double(inBytes) * 100.0)) : 0
                updateJob(jobId) {
                    $0.state = "completed"; $0.progress = 1.0; $0.outputPath = outURL.path
                    $0.summary = "\(inStr) → \(outStr) (\(pct <= 0 ? "\(pct)%" : "+\(pct)%"))"
                }
            } else {
                updateJob(jobId) { $0.state = "failed"; $0.error = "PDF 压缩失败" }
            }

        case "watermark":
            guard let srcDoc = PDFDocument(url: firstURL) else {
                updateJob(jobId) { $0.state = "failed"; $0.error = "无法打开源 PDF" }
                return
            }
            if srcDoc.isLocked && !pwd.isEmpty { _ = srcDoc.unlock(withPassword: pwd) }
            guard !srcDoc.isLocked else {
                updateJob(jobId) { $0.state = "failed"; $0.error = "PDF 已加密，请先输入密码" }
                return
            }
            let text = (options.watermarkText ?? "内部资料 仅供查阅").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else {
                updateJob(jobId) { $0.state = "failed"; $0.error = "水印文案不能为空" }
                return
            }
            let opacity = max(0.05, min(0.85, options.watermarkOpacity ?? 0.22))
            let outURL = uniquePdfURL(dir: outDir, base: "\(baseName)_水印")
            if writeWatermarkedPdf(srcDoc: srcDoc, to: outURL, text: text, opacity: opacity, jobId: jobId) {
                updateJob(jobId) {
                    $0.state = "completed"; $0.progress = 1.0; $0.outputPath = outURL.path
                    $0.summary = "已为 \(srcDoc.pageCount) 页添加斜向文字水印"
                }
            } else {
                updateJob(jobId) { $0.state = "failed"; $0.error = "添加水印失败" }
            }

        case "decrypt":
            guard let srcDoc = PDFDocument(url: firstURL) else {
                updateJob(jobId) { $0.state = "failed"; $0.error = "无法打开源 PDF" }
                return
            }
            if srcDoc.isLocked {
                guard !pwd.isEmpty, srcDoc.unlock(withPassword: pwd) else {
                    updateJob(jobId) { $0.state = "failed"; $0.error = "密码不正确，无法解锁此 PDF" }
                    return
                }
            }
            let outURL = uniquePdfURL(dir: outDir, base: "\(baseName)_无密码")
            // Writing without encryption options strips password protection cleanly
            if srcDoc.write(to: outURL, withOptions: [:]) {
                updateJob(jobId) {
                    $0.state = "completed"; $0.progress = 1.0; $0.outputPath = outURL.path
                    $0.summary = "已移除密码保护（共 \(srcDoc.pageCount) 页）"
                }
            } else {
                updateJob(jobId) { $0.state = "failed"; $0.error = "导出无加密 PDF 失败" }
            }

        default:
            updateJob(jobId) { $0.state = "failed"; $0.error = "未知 PDF 操作：\(options.action)" }
        }
    }

    private func writeCompressedPdf(srcDoc: PDFDocument, to outURL: URL, dpi: CGFloat, quality: Double, targetMaxBytes: Int?, jobId: String) -> Bool {
        func renderPass(curDpi: CGFloat, curQ: Double) -> Bool {
            var defaultRect = CGRect(x: 0, y: 0, width: 595, height: 842)
            guard let consumer = CGDataConsumer(url: outURL as CFURL),
                  let ctx = CGContext(consumer: consumer, mediaBox: &defaultRect, nil)
            else { return false }

            let scale = curDpi / 72.0
            let total = max(1, srcDoc.pageCount)
            for i in 0..<srcDoc.pageCount {
                updateJob(jobId) {
                    $0.progress = Double(i) / Double(total) * 0.92
                    $0.stage = "离线压缩第 \(i + 1)/\(total) 页…"
                }
                guard let page = srcDoc.page(at: i) else { return false }
                var box = page.bounds(for: .mediaBox)
                let pxW = max(120, Int(round(box.width * scale)))
                let pxH = max(120, Int(round(box.height * scale)))

                guard let bitmapCtx = CGContext(
                    data: nil,
                    width: pxW,
                    height: pxH,
                    bitsPerComponent: 8,
                    bytesPerRow: 0,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                ) else { return false }

                bitmapCtx.setFillColor(NSColor.white.cgColor)
                bitmapCtx.fill(CGRect(x: 0, y: 0, width: pxW, height: pxH))
                bitmapCtx.scaleBy(x: scale, y: scale)
                page.draw(with: .mediaBox, to: bitmapCtx)

                guard let rawImg = bitmapCtx.makeImage(),
                      let jpegData = jpegEncode(rawImg, quality: curQ),
                      let jpegProvider = CGDataProvider(data: jpegData as CFData),
                      let jpegImg = CGImage(jpegDataProviderSource: jpegProvider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
                else { return false }

                let pageInfo: [CFString: Any] = [kCGPDFContextMediaBox: Data(bytes: &box, count: MemoryLayout<CGRect>.size)]
                ctx.beginPDFPage(pageInfo as CFDictionary)
                ctx.draw(jpegImg, in: CGRect(origin: .zero, size: box.size))
                ctx.endPDFPage()
            }
            ctx.closePDF()
            return true
        }

        guard renderPass(curDpi: dpi, curQ: quality) else { return false }
        if let limit = targetMaxBytes, limit > 50_000 {
            let size1 = (try? FileManager.default.attributesOfItem(atPath: outURL.path)[.size] as? NSNumber)?.int64Value ?? 0
            if size1 > Int64(limit) {
                let ratio = sqrt(Double(limit) / Double(max(1, size1)))
                let nextDpi = max(72.0, min(dpi * 0.85, dpi * CGFloat(ratio) * 0.92))
                let nextQ = max(0.35, quality * 0.78)
                return renderPass(curDpi: nextDpi, curQ: nextQ)
            }
        }
        return true
    }

    private func writeWatermarkedPdf(srcDoc: PDFDocument, to outURL: URL, text: String, opacity: Double, jobId: String) -> Bool {
        var defaultRect = CGRect(x: 0, y: 0, width: 595, height: 842)
        guard let consumer = CGDataConsumer(url: outURL as CFURL),
              let ctx = CGContext(consumer: consumer, mediaBox: &defaultRect, nil)
        else { return false }

        let total = max(1, srcDoc.pageCount)
        for i in 0..<srcDoc.pageCount {
            updateJob(jobId) {
                $0.progress = Double(i) / Double(total) * 0.92
                $0.stage = "添加水印第 \(i + 1)/\(total) 页…"
            }
            guard let page = srcDoc.page(at: i) else { continue }
            var box = page.bounds(for: .mediaBox)
            let pageInfo: [CFString: Any] = [kCGPDFContextMediaBox: Data(bytes: &box, count: MemoryLayout<CGRect>.size)]
            ctx.beginPDFPage(pageInfo as CFDictionary)

            // Draw original vector PDF page intact
            page.draw(with: .mediaBox, to: ctx)

            // Overlay diagonal tiled text watermark
            ctx.saveGState()
            let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = nsCtx

            let fontSize = max(18.0, min(36.0, box.width * 0.042))
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold),
                .foregroundColor: NSColor.gray.withAlphaComponent(opacity)
            ]
            let attrStr = NSAttributedString(string: text, attributes: attrs)
            let strSize = attrStr.size()
            let stepX = max(strSize.width + 90, 220)
            let stepY = max(strSize.height + 110, 170)

            ctx.translateBy(x: box.width * 0.5, y: box.height * 0.5)
            ctx.rotate(by: CGFloat.pi / 6.0)
            let span = hypot(box.width, box.height)
            var y = -span * 0.6
            while y < span * 0.6 {
                var x = -span * 0.6
                while x < span * 0.6 {
                    attrStr.draw(at: NSPoint(x: x, y: y))
                    x += stepX
                }
                y += stepY
            }
            NSGraphicsContext.restoreGraphicsState()
            ctx.restoreGState()
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return true
    }

    private func renderPageThumbnailJPEG(page: PDFPage, maxDimension: CGFloat) -> Data? {
        let box = page.bounds(for: .mediaBox)
        let maxSide = max(box.width, box.height, 1)
        let scale = maxDimension / maxSide
        let w = max(24, Int(round(box.width * scale)))
        let h = max(24, Int(round(box.height * scale)))
        guard let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.scaleBy(x: scale, y: scale)
        page.draw(with: .mediaBox, to: ctx)
        guard let img = ctx.makeImage() else { return nil }
        return jpegEncode(img, quality: 0.72)
    }

    private func isPageVisuallyBlank(_ page: PDFPage) -> Bool {
        // Fast check: if page has readable non-whitespace text, it is not blank
        if let txt = page.string, !txt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return false
        }
        let w = 72
        let h = 96
        var pixels = [UInt8](repeating: 255, count: w * h)
        guard let ctx = CGContext(
            data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return false }
        ctx.setFillColor(gray: 1.0, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let box = page.bounds(for: .mediaBox)
        ctx.scaleBy(x: CGFloat(w) / max(1, box.width), y: CGFloat(h) / max(1, box.height))
        page.draw(with: .mediaBox, to: ctx)
        var nonWhite = 0
        for px in pixels where px < 245 {
            nonWhite += 1
        }
        return Double(nonWhite) / Double(pixels.count) < 0.002
    }

    private func jpegEncode(_ image: CGImage, quality: Double) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? (out as Data) : nil
    }

    private func writableOutputDir(near url: URL) -> URL {
        let parent = url.deletingLastPathComponent()
        if FileManager.default.isWritableFile(atPath: parent.path) { return parent }
        return FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first ?? parent
    }

    private func uniquePdfURL(dir: URL, base: String) -> URL {
        let fm = FileManager.default
        let first = dir.appendingPathComponent("\(base).pdf")
        if !fm.fileExists(atPath: first.path) { return first }
        for i in 1...999 {
            let candidate = dir.appendingPathComponent("\(base)_\(i).pdf")
            if !fm.fileExists(atPath: candidate.path) { return candidate }
        }
        return dir.appendingPathComponent("\(base)_\(Int(Date().timeIntervalSince1970)).pdf")
    }
}
