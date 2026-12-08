//
//  VideoTrimExportEngine.swift
//  BoringNotchXPCHelper
//
//  Unsandboxed FFmpeg 9.1 / VideoToolbox trim, compress, and high-quality GIF export engine.
//  Always writes output next to the source video (same directory) with unique naming,
//  never modifying or overwriting original recordings.
//

import AVFoundation
import Foundation

final class VideoTrimExportEngine {
    static let shared = VideoTrimExportEngine()

    struct ExportOptions: Codable {
        /// Original source video path (determines default output directory & base file name).
        let sourcePath: String
        /// Actual video input passed to FFmpeg (either sourcePath or a temporary GPU-composited clip).
        let effectiveInputPath: String
        /// Optional explicit output directory. When nil/empty, outputs to sourcePath's parent directory.
        let outputDirectory: String?
        /// "losslessTrim", "mp4Share", "mp4Compressed", "gifHighQuality"
        let preset: String
        /// Trim start in seconds (already baked in if inputIsPreTrimmed == true).
        let trimStart: Double
        /// Trim end in seconds.
        let trimEnd: Double
        /// True when effectiveInputPath was already trimmed & GPU-styled by AVAssetExportSession.
        let inputIsPreTrimmed: Bool
        /// Normalized crop rect (0...1, top-left origin). Ignored if inputIsPreTrimmed == true.
        let cropX: Double
        let cropY: Double
        let cropW: Double
        let cropH: Double
        /// Target max height in pixels (0 = keep original).
        let targetMaxHeight: Int
        /// Target FPS (0 = keep original).
        let targetFPS: Int
        /// Whether to strip audio tracks.
        let muteAudio: Bool
        /// Suffix appended to stem (e.g. "_精剪", "_压缩", "_演示", "").
        let fileNameSuffix: String
        /// Whether to remove effectiveInputPath after completion (used for temp GPU intermediates).
        let deleteEffectiveInputAfterExport: Bool
    }

    private final class JobState {
        var status: String = "running" // running, completed, failed, cancelled
        var progress: Double = 0.0
        var stage: String = "准备导出…"
        var outputPath: String = ""
        var error: String = ""
        var isCancelled: Bool = false
        var activeProcess: Process?
    }

    private let lock = NSLock()
    private var jobs: [String: JobState] = [:]
    private let workQueue = DispatchQueue(label: "boringNotch.videoTrimExportEngine", qos: .userInitiated, attributes: .concurrent)

    private init() {}

    // MARK: - Tool Discovery

    private func findFFmpeg() -> String? {
        FileConversionEngine.shared.findFFmpeg()
    }

    private func findFFprobe() -> String? {
        let candidates = [
            "/opt/homebrew/bin/ffprobe",
            "/usr/local/bin/ffprobe",
            "/usr/bin/ffprobe"
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    // MARK: - Public XPC API

    func startJob(jobId: String, optionsJSON: String) -> Bool {
        guard let data = optionsJSON.data(using: .utf8),
              let options = try? JSONDecoder().decode(ExportOptions.self, from: data),
              FileManager.default.fileExists(atPath: options.effectiveInputPath) else {
            return false
        }

        let state = JobState()
        lock.lock()
        jobs[jobId] = state
        lock.unlock()

        workQueue.async { [weak self] in
            self?.runJob(jobId: jobId, options: options)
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
        job.stage = "已取消导出"
        let proc = job.activeProcess
        lock.unlock()

        if let proc, proc.isRunning {
            proc.terminate()
        }
        return true
    }

    func copyFileToDesktop(sourcePath: String, suggestedName: String) -> String? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sourcePath) else { return nil }
        let sourceURL = URL(fileURLWithPath: sourcePath)
        let desktopDir = fm.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Desktop", isDirectory: true)

        let rawName = suggestedName.trimmingCharacters(in: .whitespacesAndNewlines)
        let safeName = rawName.isEmpty ? sourceURL.lastPathComponent : URL(fileURLWithPath: rawName).lastPathComponent
        let baseURL = desktopDir.appendingPathComponent(safeName)
        let stem = baseURL.deletingPathExtension().lastPathComponent
        let ext = baseURL.pathExtension.isEmpty ? sourceURL.pathExtension : baseURL.pathExtension

        let targetURL = uniqueOutputURL(in: desktopDir, stem: stem, ext: ext)
        do {
            try fm.copyItem(at: sourceURL, to: targetURL)
            return targetURL.path
        } catch {
            return nil
        }
    }

    // MARK: - Job Execution

    private func runJob(jobId: String, options: ExportOptions) {
        defer {
            if options.deleteEffectiveInputAfterExport {
                try? FileManager.default.removeItem(atPath: options.effectiveInputPath)
            }
        }

        let sourceURL = URL(fileURLWithPath: options.sourcePath)
        let effectiveURL = URL(fileURLWithPath: options.effectiveInputPath)
        let outputDir: URL = {
            if let explicit = options.outputDirectory, !explicit.isEmpty {
                return URL(fileURLWithPath: explicit, isDirectory: true)
            }
            let parent = sourceURL.deletingLastPathComponent()
            let path = parent.path
            let isHiddenContainerOrTemp = path.contains("/Library/Containers/")
                || path.contains("/Library/Group Containers/")
                || path.hasPrefix("/var/folders/")
                || path.hasPrefix("/private/var/folders/")
                || path.hasPrefix("/tmp/")
                || path.hasPrefix("/private/tmp/")
            if !isHiddenContainerOrTemp && FileManager.default.isWritableFile(atPath: path) {
                return parent
            }
            return FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Desktop", isDirectory: true)
        }()

        let stemBase = sourceURL.deletingPathExtension().lastPathComponent
        let finalStem = stemBase + options.fileNameSuffix
        let outExt = (options.preset == "gifHighQuality") ? "gif" : "mp4"
        let outURL = uniqueOutputURL(in: outputDir, stem: finalStem, ext: outExt)

        let probeInfo = probeVideoInfo(url: effectiveURL)
        let rawTrimStart = options.inputIsPreTrimmed ? 0.0 : max(0.0, options.trimStart)
        let rawTrimEnd = options.inputIsPreTrimmed
            ? probeInfo.duration
            : max(rawTrimStart + 0.1, options.trimEnd > 0 ? options.trimEnd : probeInfo.duration)

        guard let ffmpeg = findFFmpeg() else {
            if outExt == "gif" {
                failJob(jobId, message: "导出 GIF 需要安装 ffmpeg（可通过 brew install ffmpeg 安装）")
                return
            }
            exportTrimWithAVFoundation(jobId: jobId, inputURL: effectiveURL, outputURL: outURL, trimStart: rawTrimStart, trimEnd: rawTrimEnd)
            return
        }
        let expectedDuration = max(0.1, rawTrimEnd - rawTrimStart)

        let hasCrop = !options.inputIsPreTrimmed
            && (options.cropX > 0.002 || options.cropY > 0.002 || options.cropW < 0.998 || options.cropH < 0.998)
            && options.cropW > 0.05 && options.cropH > 0.05

        let audioMixArgs = buildAudioArgs(audioTrackCount: probeInfo.audioTrackCount, muteAudio: options.muteAudio)

        switch options.preset {
        case "losslessTrim":
            updateJob(jobId, progress: 0.1, stage: "正在无损极速裁剪…")
            var args: [String] = ["-y", "-hide_banner", "-loglevel", "error"]
            if rawTrimStart > 0.01 {
                args += ["-ss", formatSeconds(rawTrimStart)]
            }
            args += ["-i", effectiveURL.path]
            if !options.inputIsPreTrimmed && rawTrimEnd < max(0, probeInfo.duration - 0.05) {
                args += ["-t", formatSeconds(expectedDuration)]
            }
            args += ["-c:v", "copy"]
            if options.muteAudio {
                args += ["-an"]
            } else if probeInfo.audioTrackCount > 1 {
                args += audioMixArgs
            } else {
                args += ["-c:a", "copy"]
            }
            args += ["-movflags", "+faststart", "-progress", "pipe:1", "-nostats", outURL.path]

            let ok = runFFmpeg(jobId: jobId, ffmpeg: ffmpeg, args: args, expectedDuration: expectedDuration, stagePrefix: "无损裁剪")
            finalizeResult(jobId: jobId, ok: ok, outURL: outURL, failMsg: "无损裁剪失败，可尝试改用「MP4 高清」导出")

        case "gifHighQuality":
            runTwoPassGIF(
                jobId: jobId,
                ffmpeg: ffmpeg,
                effectiveURL: effectiveURL,
                outURL: outURL,
                trimStart: rawTrimStart,
                duration: expectedDuration,
                inputIsPreTrimmed: options.inputIsPreTrimmed,
                hasCrop: hasCrop,
                options: options,
                probeInfo: probeInfo
            )

        case "mp4Compressed", "mp4Share":
            let isCompressed = (options.preset == "mp4Compressed")
            let label = isCompressed ? "压缩 MP4" : "导出 MP4"
            updateJob(jobId, progress: 0.05, stage: "正在\(label)…")

            var vfParts: [String] = []
            if hasCrop && probeInfo.width > 0 && probeInfo.height > 0 {
                let cw = evenInt(max(16, Int(round(Double(probeInfo.width) * options.cropW))))
                let ch = evenInt(max(16, Int(round(Double(probeInfo.height) * options.cropH))))
                let cx = evenInt(max(0, min(probeInfo.width - cw, Int(round(Double(probeInfo.width) * options.cropX)))))
                let cy = evenInt(max(0, min(probeInfo.height - ch, Int(round(Double(probeInfo.height) * options.cropY)))))
                vfParts.append("crop=\(cw):\(ch):\(cx):\(cy)")
            }

            if options.targetMaxHeight > 0 {
                let maxH = evenInt(options.targetMaxHeight)
                vfParts.append("scale=-2:'min(\(maxH),ih)':flags=lanczos")
            } else {
                vfParts.append("scale=trunc(iw/2)*2:trunc(ih/2)*2")
            }

            if options.targetFPS > 0 {
                vfParts.append("fps=\(options.targetFPS)")
            }

            // Try VideoToolbox hardware encoding first; fallback to libx264 if VideoToolbox fails (e.g. odd profile/fps)
            let hwCodec = (options.targetFPS > 60 || (options.targetFPS == 0 && probeInfo.fps > 65))
                ? "hevc_videotoolbox"
                : "h264_videotoolbox"
            let hwQuality = isCompressed ? "52" : "68"

            let hwArgs = buildMP4Args(
                effectiveURL: effectiveURL,
                outURL: outURL,
                trimStart: rawTrimStart,
                duration: expectedDuration,
                inputIsPreTrimmed: options.inputIsPreTrimmed,
                vfParts: vfParts,
                audioTrackCount: probeInfo.audioTrackCount,
                muteAudio: options.muteAudio,
                videoEncoderArgs: hwCodec == "hevc_videotoolbox"
                    ? ["-c:v", "hevc_videotoolbox", "-q:v", hwQuality, "-tag:v", "hvc1", "-pix_fmt", "yuv420p"]
                    : ["-c:v", "h264_videotoolbox", "-q:v", hwQuality, "-pix_fmt", "yuv420p"]
            )

            var ok = runFFmpeg(jobId: jobId, ffmpeg: ffmpeg, args: hwArgs, expectedDuration: expectedDuration, stagePrefix: label)
            if !ok && !isCancelled(jobId) {
                try? FileManager.default.removeItem(at: outURL)
                updateJob(jobId, progress: 0.08, stage: "正在使用软件编码重试\(label)…")
                let swCRF = isCompressed ? "26" : "20"
                let swArgs = buildMP4Args(
                    effectiveURL: effectiveURL,
                    outURL: outURL,
                    trimStart: rawTrimStart,
                    duration: expectedDuration,
                    inputIsPreTrimmed: options.inputIsPreTrimmed,
                    vfParts: vfParts,
                    audioTrackCount: probeInfo.audioTrackCount,
                    muteAudio: options.muteAudio,
                    videoEncoderArgs: ["-c:v", "libx264", "-preset", "veryfast", "-crf", swCRF, "-pix_fmt", "yuv420p"]
                )
                ok = runFFmpeg(jobId: jobId, ffmpeg: ffmpeg, args: swArgs, expectedDuration: expectedDuration, stagePrefix: label)
            }

            finalizeResult(jobId: jobId, ok: ok, outURL: outURL, failMsg: "\(label)失败")

        default:
            failJob(jobId, message: "不支持的导出预设：\(options.preset)")
        }
    }

    private func buildMP4Args(
        effectiveURL: URL,
        outURL: URL,
        trimStart: Double,
        duration: Double,
        inputIsPreTrimmed: Bool,
        vfParts: [String],
        audioTrackCount: Int,
        muteAudio: Bool,
        videoEncoderArgs: [String]
    ) -> [String] {
        var args: [String] = ["-y", "-hide_banner", "-loglevel", "error"]
        if trimStart > 0.01 {
            args += ["-ss", formatSeconds(trimStart)]
        }
        args += ["-i", effectiveURL.path]
        if !inputIsPreTrimmed && duration > 0 {
            args += ["-t", formatSeconds(duration)]
        }

        if !muteAudio && audioTrackCount > 1 {
            // Use filter_complex when mixing multiple audio tracks along with video filters
            let vfChain = vfParts.isEmpty ? "null" : vfParts.joined(separator: ",")
            let audioInputs = (0..<audioTrackCount).map { "[0:a:\($0)]" }.joined()
            let filterComplex = "[0:v]\(vfChain)[vout];\(audioInputs)amix=inputs=\(audioTrackCount):duration=longest:dropout_transition=0:normalize=0[aout]"
            args += ["-filter_complex", filterComplex, "-map", "[vout]", "-map", "[aout]"]
            args += videoEncoderArgs
            args += ["-c:a", "aac", "-b:a", "192k"]
        } else {
            if !vfParts.isEmpty {
                args += ["-vf", vfParts.joined(separator: ",")]
            }
            args += videoEncoderArgs
            if muteAudio || audioTrackCount == 0 {
                args += ["-an"]
            } else {
                args += ["-c:a", "aac", "-b:a", "192k"]
            }
        }

        args += ["-movflags", "+faststart", "-progress", "pipe:1", "-nostats", outURL.path]
        return args
    }

    private func runTwoPassGIF(
        jobId: String,
        ffmpeg: String,
        effectiveURL: URL,
        outURL: URL,
        trimStart: Double,
        duration: Double,
        inputIsPreTrimmed: Bool,
        hasCrop: Bool,
        options: ExportOptions,
        probeInfo: VideoProbeInfo
    ) {
        let gifFPS = max(8, min(30, options.targetFPS > 0 ? options.targetFPS : 15))
        let maxHeight = options.targetMaxHeight > 0 ? evenInt(options.targetMaxHeight) : 720

        var baseFilters: [String] = []
        if hasCrop && probeInfo.width > 0 && probeInfo.height > 0 {
            let cw = evenInt(max(16, Int(round(Double(probeInfo.width) * options.cropW))))
            let ch = evenInt(max(16, Int(round(Double(probeInfo.height) * options.cropH))))
            let cx = evenInt(max(0, min(probeInfo.width - cw, Int(round(Double(probeInfo.width) * options.cropX)))))
            let cy = evenInt(max(0, min(probeInfo.height - ch, Int(round(Double(probeInfo.height) * options.cropY)))))
            baseFilters.append("crop=\(cw):\(ch):\(cx):\(cy)")
        }
        baseFilters.append("fps=\(gifFPS)")
        baseFilters.append("scale=-2:'min(\(maxHeight),ih)':flags=lanczos")

        let baseChain = baseFilters.joined(separator: ",")
        let palettePath = NSTemporaryDirectory() + "bn_gif_palette_\(jobId).png"
        defer { try? FileManager.default.removeItem(atPath: palettePath) }

        // Pass 1: Generate optimized palette
        updateJob(jobId, progress: 0.08, stage: "GIF 第 1/2 步：分析最佳色彩调色板…")
        var pass1: [String] = ["-y", "-hide_banner", "-loglevel", "error"]
        if trimStart > 0.01 {
            pass1 += ["-ss", formatSeconds(trimStart)]
        }
        pass1 += ["-i", effectiveURL.path]
        if !inputIsPreTrimmed && duration > 0 {
            pass1 += ["-t", formatSeconds(duration)]
        }
        pass1 += ["-vf", "\(baseChain),palettegen=stats_mode=diff", "-update", "1", palettePath]

        let pass1OK = runSimpleFFmpeg(jobId: jobId, ffmpeg: ffmpeg, args: pass1)
        guard pass1OK, !isCancelled(jobId), FileManager.default.fileExists(atPath: palettePath) else {
            if !isCancelled(jobId) {
                failJob(jobId, message: "GIF 调色板生成失败")
            }
            return
        }

        // Pass 2: Render high-quality GIF with Bayer dithering
        updateJob(jobId, progress: 0.35, stage: "GIF 第 2/2 步：渲染高清动图…")
        var pass2: [String] = ["-y", "-hide_banner", "-loglevel", "error"]
        if trimStart > 0.01 {
            pass2 += ["-ss", formatSeconds(trimStart)]
        }
        pass2 += ["-i", effectiveURL.path]
        if !inputIsPreTrimmed && duration > 0 {
            pass2 += ["-t", formatSeconds(duration)]
        }
        pass2 += [
            "-i", palettePath,
            "-lavfi", "\(baseChain) [x]; [x][1:v] paletteuse=dither=bayer:bayer_scale=3:diff_mode=rectangle",
            "-loop", "0",
            "-progress", "pipe:1", "-nostats",
            outURL.path
        ]

        let pass2OK = runFFmpeg(
            jobId: jobId,
            ffmpeg: ffmpeg,
            args: pass2,
            expectedDuration: duration,
            stagePrefix: "渲染 GIF",
            progressBase: 0.35,
            progressSpan: 0.64
        )
        finalizeResult(jobId: jobId, ok: pass2OK, outURL: outURL, failMsg: "高清 GIF 导出失败")
    }

    private func buildAudioArgs(audioTrackCount: Int, muteAudio: Bool) -> [String] {
        if muteAudio || audioTrackCount == 0 {
            return ["-an"]
        }
        if audioTrackCount > 1 {
            let inputs = (0..<audioTrackCount).map { "[0:a:\($0)]" }.joined()
            return [
                "-filter_complex", "\(inputs)amix=inputs=\(audioTrackCount):duration=longest:dropout_transition=0:normalize=0[aout]",
                "-map", "0:v:0",
                "-map", "[aout]",
                "-c:a", "aac", "-b:a", "192k"
            ]
        }
        return ["-c:a", "aac", "-b:a", "192k"]
    }

    // MARK: - Native AVFoundation Fallback (Zero FFmpeg Required for MP4 Trim)

    private func exportTrimWithAVFoundation(jobId: String, inputURL: URL, outputURL: URL, trimStart: Double, trimEnd: Double) {
        let asset = AVURLAsset(url: inputURL)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality) else {
            failJob(jobId, message: "系统原生引擎无法导出此视频，建议安装 ffmpeg")
            return
        }
        session.outputURL = outputURL
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = true
        if trimEnd > trimStart {
            let start = CMTime(seconds: trimStart, preferredTimescale: 600)
            let duration = CMTime(seconds: trimEnd - trimStart, preferredTimescale: 600)
            session.timeRange = CMTimeRange(start: start, duration: duration)
        }
        let sem = DispatchSemaphore(value: 0)
        session.exportAsynchronously { sem.signal() }
        while sem.wait(timeout: .now() + 0.15) == .timedOut {
            if isCancelled(jobId) {
                session.cancelExport()
                try? FileManager.default.removeItem(at: outputURL)
                return
            }
            let p = Double(session.progress)
            updateJob(jobId, progress: min(0.99, p), stage: "正在系统原生导出 MP4 (\(Int(round(p * 100)))%)…")
        }
        finalizeResult(jobId: jobId, ok: session.status == .completed, outURL: outputURL, failMsg: session.error?.localizedDescription ?? "导出失败")
    }

    // MARK: - Process Runners

    private func runSimpleFFmpeg(jobId: String, ffmpeg: String, args: [String]) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ffmpeg)
        proc.arguments = args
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

    private func runFFmpeg(
        jobId: String,
        ffmpeg: String,
        args: [String],
        expectedDuration: Double,
        stagePrefix: String,
        progressBase: Double = 0.02,
        progressSpan: Double = 0.96
    ) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ffmpeg)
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
                if line.hasPrefix("out_time_us=") || line.hasPrefix("out_time_ms=") {
                    let prefixLen = "out_time_us=".count
                    let raw = String(line.dropFirst(prefixLen)).trimmingCharacters(in: .whitespaces)
                    if let us = Double(raw), us >= 0, expectedDuration > 0 {
                        let frac = min(1.0, max(0.0, (us / 1_000_000.0) / expectedDuration))
                        let ratio = min(0.99, progressBase + frac * progressSpan)
                        let pct = Int(round(ratio * 100))
                        self?.updateJob(jobId, progress: ratio, stage: "正在\(stagePrefix) (\(pct)%)…")
                    }
                } else if line == "progress=end" {
                    self?.updateJob(jobId, progress: 0.99, stage: "正在封装成品文件…")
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

    private func finalizeResult(jobId: String, ok: Bool, outURL: URL, failMsg: String) {
        if isCancelled(jobId) {
            try? FileManager.default.removeItem(at: outURL)
            return
        }
        if ok && FileManager.default.fileExists(atPath: outURL.path) {
            completeJob(jobId, outputPath: outURL.path)
        } else {
            try? FileManager.default.removeItem(at: outURL)
            failJob(jobId, message: failMsg)
        }
    }

    // MARK: - Probe & Helpers

    private struct VideoProbeInfo {
        var duration: Double = 0
        var width: Int = 0
        var height: Int = 0
        var fps: Double = 60
        var audioTrackCount: Int = 0
    }

    private func probeVideoInfo(url: URL) -> VideoProbeInfo {
        var info = VideoProbeInfo()
        let asset = AVURLAsset(url: url)
        let dur = CMTimeGetSeconds(asset.duration)
        if dur.isFinite && dur > 0 {
            info.duration = dur
        }
        if let vTrack = asset.tracks(withMediaType: .video).first {
            let transformed = vTrack.naturalSize.applying(vTrack.preferredTransform)
            info.width = Int(abs(transformed.width).rounded())
            info.height = Int(abs(transformed.height).rounded())
            let rate = Double(vTrack.nominalFrameRate)
            if rate > 1 { info.fps = rate }
        }
        info.audioTrackCount = asset.tracks(withMediaType: .audio).count

        if info.duration <= 0, let ffprobe = findFFprobe() {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: ffprobe)
            proc.arguments = ["-v", "error", "-show_entries", "format=duration", "-of", "default=noprint_wrappers=1:nokey=1", url.path]
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = FileHandle.nullDevice
            if (try? proc.run()) != nil {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                if let str = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   let val = Double(str), val.isFinite, val > 0 {
                    info.duration = val
                }
            }
        }
        return info
    }

    private func uniqueOutputURL(in dir: URL, stem: String, ext: String) -> URL {
        let fm = FileManager.default
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let cleanStem = stem.isEmpty ? "录屏导出" : stem
        var candidate = dir.appendingPathComponent(ext.isEmpty ? cleanStem : "\(cleanStem).\(ext)")
        var index = 1
        while fm.fileExists(atPath: candidate.path) {
            let name = ext.isEmpty ? "\(cleanStem) (\(index))" : "\(cleanStem) (\(index)).\(ext)"
            candidate = dir.appendingPathComponent(name)
            index += 1
        }
        return candidate
    }

    private func evenInt(_ value: Int) -> Int {
        max(2, (value / 2) * 2)
    }

    private func formatSeconds(_ sec: Double) -> String {
        String(format: "%.3f", max(0.0, sec))
    }

    private func isCancelled(_ jobId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return jobs[jobId]?.isCancelled ?? true
    }

    private func setActiveProcess(_ jobId: String, process: Process?) {
        lock.lock()
        defer { lock.unlock() }
        jobs[jobId]?.activeProcess = process
    }

    private func updateJob(_ jobId: String, progress: Double? = nil, stage: String? = nil) {
        lock.lock()
        defer { lock.unlock() }
        guard let job = jobs[jobId], !job.isCancelled else { return }
        if let p = progress { job.progress = max(0.0, min(1.0, p)) }
        if let s = stage { job.stage = s }
    }

    private func completeJob(_ jobId: String, outputPath: String) {
        lock.lock()
        defer { lock.unlock() }
        guard let job = jobs[jobId], !job.isCancelled else { return }
        job.status = "completed"
        job.progress = 1.0
        job.stage = "导出完成"
        job.outputPath = outputPath
        job.activeProcess = nil
    }

    private func failJob(_ jobId: String, message: String) {
        lock.lock()
        defer { lock.unlock() }
        guard let job = jobs[jobId], !job.isCancelled else { return }
        job.status = "failed"
        job.error = message
        job.stage = "导出失败"
        job.activeProcess = nil
    }
}
