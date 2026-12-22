import AppKit
import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

// MARK: - 2. Smart File Processing Engine (Clop-style)

struct SmartFileProcessOptions: Decodable {
    let inputPaths: [String]
    let targetMaxBytes: Int?
    let preferOriginalResolution: Bool
    let stripExif: Bool
    let resizeMode: String        // keep | maxEdge | exactFit | exactCrop | percent
    let resizeMaxEdge: Int
    let resizeWidth: Int
    let resizeHeight: Int
    let resizePercent: Int
    let renameEnabled: Bool
    let renamePrefix: String
    let renameSuffix: String
    let renameFind: String
    let renameReplace: String
    let renameTemplate: String    // optional e.g. "论文图_{01}"
    let outputFormat: String      // keep | jpg | png | webp | heic
    let packageAsZip: Bool
    let overwriteOriginal: Bool
}

final class SmartFileProcessEngine {
    static let shared = SmartFileProcessEngine()

    private struct JobState {
        var state: String
        var progress: Double
        var stage: String
        var outputPath: String
        var outputPathsJSON: String
        var summary: String
        var inputBytes: Int64
        var outputBytes: Int64
        var error: String
        var committing = false
        var cancelled: Bool
    }

    private let lock = NSLock()
    private var jobs: [String: JobState] = [:]
    private let workerQueue = DispatchQueue(label: "com.lingyu.smartfile.worker", qos: .userInitiated, attributes: .concurrent)

    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "heic", "heif", "webp", "tiff", "tif", "bmp", "gif", "avif"
    ]

    private init() {}

    func startJob(jobId: String, optionsJSON: String) -> Bool {
        guard let data = optionsJSON.data(using: .utf8),
              let options = try? JSONDecoder().decode(SmartFileProcessOptions.self, from: data),
              !options.inputPaths.isEmpty
        else {
            return false
        }

        lock.lock()
        guard jobs[jobId] == nil else { lock.unlock(); return false }
        jobs[jobId] = JobState(
            state: "running",
            progress: 0.02,
            stage: "准备处理 \(options.inputPaths.count) 个文件…",
            outputPath: "",
            outputPathsJSON: "[]",
            summary: "",
            inputBytes: 0,
            outputBytes: 0,
            error: "",
            cancelled: false
        )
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
            "outputPathsJSON": job.outputPathsJSON,
            "summary": job.summary,
            "inputBytes": String(job.inputBytes),
            "outputBytes": String(job.outputBytes),
            "error": job.error
        ]
    }

    func cancelJob(jobId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard var job = jobs[jobId], job.state == "running", !job.committing else { return false }
        job.cancelled = true
        job.state = "cancelled"
        job.stage = "已取消"
        jobs[jobId] = job
        return true
    }

    private func isCancelled(_ jobId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return jobs[jobId]?.cancelled ?? true
    }

    private func updateJob(_ jobId: String, _ mutate: (inout JobState) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard var job = jobs[jobId], !job.cancelled else { return }
        mutate(&job)
        jobs[jobId] = job
    }

    private func executeJob(jobId: String, options: SmartFileProcessOptions) {
        let fm = FileManager.default
        let total = options.inputPaths.count
        var totalInputBytes: Int64 = 0
        var totalOutputBytes: Int64 = 0
        var generatedPaths: [String] = []
        var pending: [(temp: URL, target: URL, original: [FileAttributeKey: Any]?)] = []
        var reserved = Set<String>()
        var sources = Set<String>()
        defer { for file in pending { try? fm.removeItem(at: file.temp) } }

        func reserve(_ target: URL) -> URL {
            var dest = target
            var n = 0
            while fm.fileExists(atPath: dest.path) || reserved.contains(dest.path.lowercased()) {
                n += 1
                let suffix = target.pathExtension.isEmpty ? "" : "." + target.pathExtension
                dest = target.deletingLastPathComponent().appendingPathComponent(target.deletingPathExtension().lastPathComponent + "_\(n)" + suffix)
            }
            reserved.insert(dest.path.lowercased())
            return dest
        }
        func temporary(_ target: URL) -> URL {
            target.deletingLastPathComponent().appendingPathComponent(".lingyu-\(UUID().uuidString).tmp")
        }

        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyyMMdd"
        let todayStr = dateFormatter.string(from: Date())

        // If packaging as ZIP, stage processed files into a clean temporary folder first
        let stagingDir: URL? = options.packageAsZip
            ? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("LingYuSmartZip_\(UUID().uuidString)", isDirectory: true)
            : nil
        if let dir = stagingDir {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        defer {
            if let dir = stagingDir {
                try? fm.removeItem(at: dir)
            }
        }

        for (index, rawPath) in options.inputPaths.enumerated() {
            if isCancelled(jobId) { return }
            let srcURL = URL(fileURLWithPath: rawPath)
            guard let attrs = try? fm.attributesOfItem(atPath: srcURL.path),
                  attrs[.type] as? FileAttributeType == .typeRegular,
                  sources.insert(srcURL.standardizedFileURL.path).inserted else {
                updateJob(jobId) { $0.state = "failed"; $0.error = "输入重复、不可读或不是普通文件：\(srcURL.lastPathComponent)" }
                return
            }

            let srcSize = (try? fm.attributesOfItem(atPath: srcURL.path)[.size] as? NSNumber)?.int64Value ?? 0
            totalInputBytes += srcSize

            updateJob(jobId) {
                $0.progress = Double(index) / Double(max(1, total)) * (options.packageAsZip ? 0.86 : 0.96)
                $0.stage = "正在处理 (\(index + 1)/\(total))：\(srcURL.lastPathComponent)"
            }

            let srcExt = srcURL.pathExtension.lowercased()
            let isImage = Self.imageExtensions.contains(srcExt)
            let targetExt = isImage ? resolveOutputExtension(srcExt: srcExt, requestedFormat: options.outputFormat) : srcURL.pathExtension
            let newBaseName = computeOutputBaseName(
                originalBase: srcURL.deletingPathExtension().lastPathComponent,
                index: index + 1,
                today: todayStr,
                options: options
            )

            let destDir: URL = {
                if let stage = stagingDir { return stage }
                let parent = srcURL.deletingLastPathComponent()
                if fm.isWritableFile(atPath: parent.path) { return parent }
                return fm.urls(for: .desktopDirectory, in: .userDomainMask).first ?? parent
            }()

            let replace = isImage && options.overwriteOriginal && stagingDir == nil && targetExt == srcExt && !options.renameEnabled
            let suffix = targetExt.isEmpty ? "" : "." + targetExt
            let desiredURL = replace ? srcURL : reserve(destDir.appendingPathComponent(newBaseName + suffix))
            let temp = stagingDir == nil ? temporary(desiredURL) : desiredURL
            if stagingDir == nil { pending.append((temp, desiredURL, replace ? attrs : nil)) }
            do {
                if isImage {
                    let data = try processImage(at: srcURL, targetExt: targetExt, options: options, jobId: jobId)
                    if isCancelled(jobId) { return }
                    if let limit = options.targetMaxBytes, data.count > limit {
                        throw toolError("结果为 \(data.count) 字节，超过目标 \(limit) 字节。请减小尺寸或更换格式")
                    }
                    guard let check = CGImageSourceCreateWithData(data as CFData, nil),
                          CGImageSourceGetStatus(check) == .statusComplete,
                          let type = CGImageSourceGetType(check) as String?,
                          let actual = UTType(type),
                          actual == UTType(filenameExtension: targetExt) || (targetExt == "heif" && actual == .heic)
                    else { throw toolError("输出格式校验失败，请更换格式") }
                    try data.write(to: temp, options: .withoutOverwriting)
                    totalOutputBytes += Int64(data.count)
                } else {
                    try fm.copyItem(at: srcURL, to: temp)
                    totalOutputBytes += srcSize
                }
                generatedPaths.append(desiredURL.path)
            } catch {
                updateJob(jobId) { $0.state = "failed"; $0.error = "处理 \(srcURL.lastPathComponent) 失败：\(error.localizedDescription)" }
                return
            }
        }

        if isCancelled(jobId) { return }

        guard !generatedPaths.isEmpty else {
            updateJob(jobId) {
                $0.state = "failed"
                $0.error = "没有可处理的有效文件"
            }
            return
        }

        var finalPrimaryPath = generatedPaths[0]
        var finalPaths = generatedPaths
        var finalOutputBytes = totalOutputBytes

        if options.packageAsZip, let firstSrc = options.inputPaths.first {
            updateJob(jobId) {
                $0.progress = 0.90
                $0.stage = "正在打包为干净 ZIP…"
            }
            let firstURL = URL(fileURLWithPath: firstSrc)
            let parent = firstURL.deletingLastPathComponent()
            let outDir = fm.isWritableFile(atPath: parent.path)
                ? parent
                : (fm.urls(for: .desktopDirectory, in: .userDomainMask).first ?? parent)
            let zipBase = total == 1
                ? "\(firstURL.deletingPathExtension().lastPathComponent)_处理结果"
                : "灵屿批处理_\(total)个文件_\(todayStr)"
            let zipURL = uniqueURL(for: outDir.appendingPathComponent("\(zipBase).zip"))

            let zipTemp = temporary(zipURL).appendingPathExtension("zip")
            pending.append((zipTemp, zipURL, nil))
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            proc.arguments = ["-j", "-q", "-X", zipTemp.path] + generatedPaths
            do {
                try proc.run()
                proc.waitUntilExit()
                if proc.terminationStatus == 0 && fm.fileExists(atPath: zipTemp.path) {
                    finalPrimaryPath = zipURL.path
                    finalPaths = [zipURL.path]
                    finalOutputBytes = (try? fm.attributesOfItem(atPath: zipTemp.path)[.size] as? NSNumber)?.int64Value ?? totalOutputBytes
                } else {
                    updateJob(jobId) {
                        $0.state = "failed"
                        $0.error = "ZIP 打包失败（退出码 \(proc.terminationStatus)）"
                    }
                    return
                }
            } catch {
                updateJob(jobId) {
                    $0.state = "failed"
                    $0.error = "无法启动系统 zip 工具：\(error.localizedDescription)"
                }
                return
            }
        }

        // The same lock arbitrates cancellation and the transition to committing.
        updateJob(jobId) { $0.committing = true; $0.stage = "正在保存…" }
        if isCancelled(jobId) { return }
        var written = 0
        do {
            for file in pending {
                if let original = file.original {
                    let now = try fm.attributesOfItem(atPath: file.target.path)
                    for field in [FileAttributeKey.systemFileNumber, .systemNumber, .modificationDate, .size] {
                        guard let before = original[field] as? NSObject, before.isEqual(now[field]) else {
                            throw toolError("原文件已变化，请重新选择")
                        }
                    }
                    if let mode = now[.posixPermissions] { try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: file.temp.path) }
                }
                let flags = file.original == nil ? UInt32(RENAME_EXCL) : 0
                guard renamex_np(file.temp.path, file.target.path, flags) == 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                written += 1
            }
        } catch {
            updateJob(jobId) { $0.state = "failed"; $0.error = "已保存 \(written) 项，后续保存失败：\(error.localizedDescription)" }
            return
        }

        let summary = formatSavingsSummary(inputBytes: totalInputBytes, outputBytes: finalOutputBytes, count: total, zipped: options.packageAsZip)
        let pathsJSON = (try? String(data: JSONEncoder().encode(finalPaths), encoding: .utf8)) ?? "[]"

        updateJob(jobId) {
            $0.state = "completed"
            $0.progress = 1.0
            $0.stage = "处理完成"
            $0.outputPath = finalPrimaryPath
            $0.outputPathsJSON = pathsJSON
            $0.summary = summary
            $0.inputBytes = totalInputBytes
            $0.outputBytes = finalOutputBytes
        }
    }

    // MARK: - Core Clop-Style Resolution-First Binary-Search Image Processor

    private func toolError(_ message: String) -> NSError {
        NSError(domain: "SmartFile", code: 5, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private func processImage(at url: URL, targetExt: String, options: SmartFileProcessOptions, jobId: String) throws -> Data {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw NSError(domain: "SmartFile", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法解码图片"])
        }

        guard CGImageSourceGetCount(source) == 1 else { throw toolError("暂不支持多帧图片，请先拆分") }
        guard ["jpg", "jpeg", "png", "heic", "heif", "webp", "tiff", "tif", "bmp", "gif"].contains(targetExt)
        else { throw toolError("无法保留该格式，请选择 PNG 或 JPEG") }

        // Load upright pixel-normalized CGImage (automatically applies EXIF orientation so rotated photos stay upright!)
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let rawW = (props?[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let rawH = (props?[kCGImagePropertyPixelHeight] as? Int) ?? 0
        let maxDim = max(rawW, rawH)
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxDim > 0 ? maxDim : 16384)
        ]
        guard let uprightImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary)
            ?? CGImageSourceCreateImageAtIndex(source, 0, nil)
        else {
            throw NSError(domain: "SmartFile", code: 2, userInfo: [NSLocalizedDescriptionKey: "无法生成图像帧"])
        }

        let preservedMetadata: [CFString: Any]? = options.stripExif ? nil : filteredNonOrientationMetadata(from: props)

        // Apply explicit batch resize if requested
        var workingImage = applyRequestedResize(to: uprightImage, options: options)

        // Decide encoding format: if targetMaxBytes is set on a lossless PNG, allow JPEG/HEIC/WebP or PNG quantization/scaling
        let effectiveExt = targetExt.lowercased()
        let isLossy = (effectiveExt == "jpg" || effectiveExt == "jpeg" || effectiveExt == "heic" || effectiveExt == "webp")

        guard let targetMax = options.targetMaxBytes, targetMax > 8192 else {
            return try encodeImage(workingImage, ext: effectiveExt, quality: 0.88, metadata: preservedMetadata)
        }

        // Phase 1: Resolution-First Binary Search on Quality (only if format is lossy)
        if isLossy {
            let maxQualityData = try encodeImage(workingImage, ext: effectiveExt, quality: 0.92, metadata: preservedMetadata)
            if maxQualityData.count <= targetMax {
                return maxQualityData
            }

            let minQualityFloor: Double = options.preferOriginalResolution ? 0.44 : 0.62
            let floorData = try encodeImage(workingImage, ext: effectiveExt, quality: minQualityFloor, metadata: preservedMetadata)
            if floorData.count <= targetMax {
                var lo = minQualityFloor
                var hi = 0.92
                var best = floorData
                for _ in 0..<7 {
                    if isCancelled(jobId) { throw CancellationError() }
                    let mid = (lo + hi) * 0.5
                    let candidate = try encodeImage(workingImage, ext: effectiveExt, quality: mid, metadata: preservedMetadata)
                    if candidate.count <= targetMax {
                        best = candidate
                        lo = mid
                    } else {
                        hi = mid
                    }
                }
                return best
            }

            // Phase 2: Floor quality still exceeds target -> gently downscale dimensions while keeping quality readable
            var scale = 0.86
            var bestData = floorData
            for _ in 0..<9 {
                if isCancelled(jobId) { throw CancellationError() }
                let nextW = max(1, Int(round(Double(workingImage.width) * scale)))
                let nextH = max(1, Int(round(Double(workingImage.height) * scale)))
                if let scaled = resizeCGImage(workingImage, targetWidth: nextW, targetHeight: nextH, cropToFill: false) {
                    let qTry = options.preferOriginalResolution ? 0.58 : 0.72
                    let candidate = try encodeImage(scaled, ext: effectiveExt, quality: qTry, metadata: preservedMetadata)
                    bestData = candidate
                    if candidate.count <= targetMax {
                        // Try nudging quality up slightly within target budget
                        if let higher = try? encodeImage(scaled, ext: effectiveExt, quality: min(0.86, qTry + 0.16), metadata: preservedMetadata),
                           higher.count <= targetMax {
                            return higher
                        }
                        return candidate
                    }
                    workingImage = scaled
                }
                scale = 0.84
            }
            return bestData
        } else {
            // Lossless PNG with targetMaxBytes: if outputFormat was "keep", check PNG first; if still huge, scale gently
            let directPng = try encodeImage(workingImage, ext: effectiveExt, quality: 0.9, metadata: preservedMetadata)
            if directPng.count <= targetMax {
                return directPng
            }
            // Preserve aspect ratio while reducing lossless output.
            var current = workingImage
            var best = directPng
            for _ in 0..<20 {
                if isCancelled(jobId) { throw CancellationError() }
                let nextW = max(1, Int(round(Double(current.width) * 0.82)))
                let nextH = max(1, Int(round(Double(current.height) * 0.82)))
                guard let scaled = resizeCGImage(current, targetWidth: nextW, targetHeight: nextH, cropToFill: false) else { break }
                let candidate = try encodeImage(scaled, ext: effectiveExt, quality: 0.9, metadata: preservedMetadata)
                best = candidate
                if candidate.count <= targetMax { return candidate }
                current = scaled
            }
            return best
        }
    }

    private func applyRequestedResize(to image: CGImage, options: SmartFileProcessOptions) -> CGImage {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0 else { return image }

        switch options.resizeMode {
        case "maxEdge":
            let limit = max(64, options.resizeMaxEdge)
            let curMax = max(w, h)
            guard curMax > limit else { return image }
            let ratio = Double(limit) / Double(curMax)
            return resizeCGImage(image, targetWidth: max(1, Int(round(Double(w) * ratio))), targetHeight: max(1, Int(round(Double(h) * ratio))), cropToFill: false) ?? image
        case "exactFit":
            let tw = max(64, options.resizeWidth)
            let th = max(64, options.resizeHeight)
            let ratio = min(Double(tw) / Double(w), Double(th) / Double(h))
            return resizeCGImage(image, targetWidth: max(1, Int(round(Double(w) * ratio))), targetHeight: max(1, Int(round(Double(h) * ratio))), cropToFill: false) ?? image
        case "exactCrop":
            let tw = max(64, options.resizeWidth)
            let th = max(64, options.resizeHeight)
            return resizeCGImage(image, targetWidth: tw, targetHeight: th, cropToFill: true) ?? image
        case "percent":
            let pct = max(10, min(200, options.resizePercent))
            guard pct != 100 else { return image }
            let ratio = Double(pct) / 100.0
            return resizeCGImage(image, targetWidth: max(1, Int(round(Double(w) * ratio))), targetHeight: max(1, Int(round(Double(h) * ratio))), cropToFill: false) ?? image
        default:
            return image
        }
    }

    private func resizeCGImage(_ image: CGImage, targetWidth: Int, targetHeight: Int, cropToFill: Bool) -> CGImage? {
        let colorSpace = image.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: targetWidth,
            height: targetHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace.model == .rgb ? colorSpace : CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }
        ctx.interpolationQuality = .high

        if cropToFill {
            let scaleX = Double(targetWidth) / Double(image.width)
            let scaleY = Double(targetHeight) / Double(image.height)
            let scale = max(scaleX, scaleY)
            let drawW = Double(image.width) * scale
            let drawH = Double(image.height) * scale
            let drawX = (Double(targetWidth) - drawW) * 0.5
            let drawY = (Double(targetHeight) - drawH) * 0.5
            ctx.draw(image, in: CGRect(x: drawX, y: drawY, width: drawW, height: drawH))
        } else {
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        }
        return ctx.makeImage()
    }

    private func encodeImage(_ image: CGImage, ext: String, quality: Double, metadata: [CFString: Any]?) throws -> Data {
        let lower = ext.lowercased()
        if lower == "webp" {
            return try encodeWebP(image, quality: quality, metadata: metadata)
        }
        let uti: CFString = {
            switch lower {
            case "png": return UTType.png.identifier as CFString
            case "tiff", "tif": return UTType.tiff.identifier as CFString
            case "gif": return UTType.gif.identifier as CFString
            case "bmp": return UTType.bmp.identifier as CFString
            case "heic", "heif": return UTType.heic.identifier as CFString
            default: return UTType.jpeg.identifier as CFString
            }
        }()

        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, uti, 1, nil) else {
            throw NSError(domain: "SmartFile", code: 3, userInfo: [NSLocalizedDescriptionKey: "不支持的目标图像格式：\(ext)"])
        }
        var props: [CFString: Any] = metadata ?? [:]
        props[kCGImageDestinationLossyCompressionQuality] = quality
        props[kCGImagePropertyOrientation] = 1
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "SmartFile", code: 4, userInfo: [NSLocalizedDescriptionKey: "编码输出失败"])
        }
        return out as Data
    }

    private func encodeWebP(_ image: CGImage, quality: Double, metadata: [CFString: Any]?) throws -> Data {
        // Check if system ImageIO supports WebP destination directly
        let supported = (CGImageDestinationCopyTypeIdentifiers() as? [String]) ?? []
        if supported.contains(UTType.webP.identifier) {
            let out = NSMutableData()
            if let dest = CGImageDestinationCreateWithData(out, UTType.webP.identifier as CFString, 1, nil) {
                var props: [CFString: Any] = metadata ?? [:]
                props[kCGImageDestinationLossyCompressionQuality] = quality
                props[kCGImagePropertyOrientation] = 1
                CGImageDestinationAddImage(dest, image, props as CFDictionary)
                if CGImageDestinationFinalize(dest) {
                    return out as Data
                }
            }
        }

        // Fallback via local FFmpeg (cwebp/libwebp) if available
        let ffmpegCandidates = [
            "/opt/homebrew/bin/ffmpeg",
            "/usr/local/bin/ffmpeg",
            "/usr/bin/ffmpeg",
            "\(NSHomeDirectory())/Library/Application Support/LingYu/bin/ffmpeg"
        ]
        if let ffmpeg = ffmpegCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            let tmpIn = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ly_webp_in_\(UUID().uuidString).png")
            let tmpOut = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ly_webp_out_\(UUID().uuidString).webp")
            defer {
                try? FileManager.default.removeItem(at: tmpIn)
                try? FileManager.default.removeItem(at: tmpOut)
            }
            let pngData = try encodeImage(image, ext: "png", quality: 1.0, metadata: nil)
            try pngData.write(to: tmpIn)
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: ffmpeg)
            let qInt = max(10, min(100, Int(round(quality * 100))))
            proc.arguments = ["-y", "-i", tmpIn.path, "-c:v", "libwebp", "-quality", "\(qInt)", tmpOut.path]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try proc.run()
            proc.waitUntilExit()
            if proc.terminationStatus == 0, let data = try? Data(contentsOf: tmpOut), !data.isEmpty {
                return data
            }
        }

        throw toolError("无法编码 WebP，请安装支持 WebP 的 FFmpeg 或更换格式")
    }

    private func filteredNonOrientationMetadata(from raw: [CFString: Any]?) -> [CFString: Any]? {
        guard var dict = raw else { return nil }
        dict.removeValue(forKey: kCGImagePropertyOrientation)
        if var tiff = dict[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff.removeValue(forKey: kCGImagePropertyTIFFOrientation)
            dict[kCGImagePropertyTIFFDictionary] = tiff
        }
        return dict
    }

    private func resolveOutputExtension(srcExt: String, requestedFormat: String) -> String {
        switch requestedFormat.lowercased() {
        case "jpg", "jpeg": return "jpg"
        case "png": return "png"
        case "webp": return "webp"
        case "heic": return "heic"
        default:
            // When compressing a PNG to a strict target size while outputFormat == "keep",
            // keep the extension (user explicitly chooses JPG/WebP if they want format change).
            return srcExt.isEmpty ? "jpg" : srcExt
        }
    }

    private func computeOutputBaseName(originalBase: String, index: Int, today: String, options: SmartFileProcessOptions) -> String {
        if options.renameEnabled {
            let tpl = options.renameTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
            if !tpl.isEmpty {
                var result = tpl
                    .replacingOccurrences(of: "{name}", with: originalBase)
                    .replacingOccurrences(of: "{date}", with: today)
                    .replacingOccurrences(of: "{001}", with: String(format: "%03d", index))
                    .replacingOccurrences(of: "{01}", with: String(format: "%02d", index))
                    .replacingOccurrences(of: "{n}", with: "\(index)")
                if !options.renameFind.isEmpty {
                    result = result.replacingOccurrences(of: options.renameFind, with: options.renameReplace)
                }
                return sanitizeFilename(result, fallback: "\(originalBase)_opt")
            }
            var base = originalBase
            if !options.renameFind.isEmpty {
                base = base.replacingOccurrences(of: options.renameFind, with: options.renameReplace)
            }
            let combined = "\(options.renamePrefix)\(base)\(options.renameSuffix)"
            return sanitizeFilename(combined, fallback: "\(originalBase)_opt")
        }
        return options.overwriteOriginal ? originalBase : "\(originalBase)_opt"
    }

    private func sanitizeFilename(_ name: String, fallback: String) -> String {
        let cleaned = name
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? fallback : cleaned
    }

    private func uniqueURL(for url: URL) -> URL {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) { return url }
        let dir = url.deletingLastPathComponent()
        let base = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        for i in 1...999 {
            let candidate = dir.appendingPathComponent("\(base)_\(i).\(ext)")
            if !fm.fileExists(atPath: candidate.path) { return candidate }
        }
        return dir.appendingPathComponent("\(base)_\(Int(Date().timeIntervalSince1970)).\(ext)")
    }

    private func formatSavingsSummary(inputBytes: Int64, outputBytes: Int64, count: Int, zipped: Bool) -> String {
        let inStr = ByteCountFormatter.string(fromByteCount: inputBytes, countStyle: .file)
        let outStr = ByteCountFormatter.string(fromByteCount: outputBytes, countStyle: .file)
        let deltaPct: Int = inputBytes > 0 ? Int(round(Double(outputBytes - inputBytes) / Double(inputBytes) * 100.0)) : 0
        let pctLabel = deltaPct <= 0 ? "\(deltaPct)%" : "+\(deltaPct)%"
        let prefix = zipped ? "已打包 " : (count > 1 ? "\(count) 个文件 " : "")
        return "\(prefix)\(inStr) → \(outStr) (\(pctLabel))"
    }
}
