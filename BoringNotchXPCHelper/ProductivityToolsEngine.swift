//
//  ProductivityToolsEngine.swift
//  BoringNotchXPCHelper
//
//  Unsandboxed macOS engines for:
//  1. Long-Task CLI Wrapper (~/.zshrc lyrun installer, zero-argument privacy, heartbeat renew)
//  2. Smart File Processing (Clop-style target-size binary-search compression, resolution-first,
//     EXIF strip with upright orientation, batch resize, batch rename, format convert & clean ZIP)
//  3. Full Offline PDF Toolbox (native PDFKit + CoreGraphics: merge, visual page reorder/rotate/
//     delete/split, offline compression, blank-page detector, diagonal text watermark, decrypt)
//  4. Fast Global File Search (unsandboxed Spotlight mdfind, zero background indexing)
//

import AppKit
import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

// MARK: - 1. Long-Task CLI Wrapper Engine (zsh)

enum LongTaskZshWrapperEngine {
    static let startMarker = "# >>> LingYu Long-Task Wrapper >>>"
    static let endMarker = "# <<< LingYu Long-Task Wrapper <<<"

    private static var zshrcURL: URL {
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent(".zshrc")
    }

    static func isInstalled() -> Bool {
        guard let content = try? String(contentsOf: zshrcURL, encoding: .utf8) else { return false }
        return content.contains(startMarker) && content.contains(endMarker)
    }

    static func wrapperBlock() -> String {
        return """
        \(startMarker)
        # 灵屿长任务完成提醒包装命令（隐私安全：仅上报自定义名称、起止时间与退出码，绝不采集任何命令参数或输出）
        lyrun() {
          local _name=""
          local _force=0
          local _sound=1
          while [ $# -gt 0 ]; do
            case "$1" in
              -n|--name)
                shift; _name="$1"; shift ;;
              -f|--force)
                _force=1; shift ;;
              --no-sound)
                _sound=0; shift ;;
              --)
                shift; break ;;
              *)
                break ;;
            esac
          done
          if [ $# -eq 0 ]; then
            echo "用法: lyrun [\\"任务名称\\"] <命令...>  (选项: -n 名称 | -f 强制短任务也提醒 | --no-sound)" >&2
            return 2
          fi
          if [ -z "$_name" ] && [ $# -ge 2 ] && ! command -v "$1" >/dev/null 2>&1; then
            _name="$1"
            shift
          fi
          if [ -z "$_name" ]; then
            _name="${1:t}"
          fi

          local _cfg="$HOME/.lingyu/api.json"
          if [ ! -f "$_cfg" ]; then
            "$@"
            return $?
          fi
          local _port _tok
          _port=$(sed -n 's/.*"port"[[:space:]]*:[[:space:]]*\\([0-9]*\\).*/\\1/p' "$_cfg" | head -n 1)
          _tok=$(sed -n 's/.*"token"[[:space:]]*:[[:space:]]*"\\([^"]*\\)".*/\\1/p' "$_cfg" | head -n 1)
          if [ -z "$_port" ] || [ -z "$_tok" ]; then
            "$@"
            return $?
          fi

          local _id="longtask.$$.$RANDOM"
          local _start=$(date +%s)
          local _safe_name="${_name//\\\\/}"
          _safe_name="${_safe_name//\\"/}"
          _safe_name="${_safe_name//$'\n'/ }"
          local _term="${__CFBundleIdentifier:-}"
          if [ -z "$_term" ]; then
            case "${TERM_PROGRAM:-}" in
              Apple_Terminal) _term="com.apple.Terminal" ;;
              iTerm.app) _term="com.googlecode.iterm2" ;;
              WarpTerminal) _term="dev.warp.Warp-Stable" ;;
              vscode) _term="com.microsoft.VSCode" ;;
              *) _term="com.apple.Terminal" ;;
            esac
          fi

          local _base="http://127.0.0.1:${_port}"
          local _act_json="\\"actions\\":[{\\"label\\":\\"切回终端\\",\\"type\\":\\"focus_app\\",\\"appIdentifier\\":\\"${_term}\\"}]"
          curl -fsS --max-time 1 -X POST "${_base}/v1/activities" \
            -H "Authorization: Bearer ${_tok}" -H "Content-Type: application/json" \
            -d "{\\"id\\":\\"${_id}\\",\\"title\\":\\"${_safe_name}\\",\\"compactText\\":\\"运行中\\",\\"status\\":\\"running\\",\\"priority\\":66,\\"icon\\":\\"terminal\\",\\"accentHex\\":\\"#38BDF8\\",\\"startedAt\\":${_start},\\"ttlSeconds\\":90,${_act_json}}" \
            >/dev/null 2>&1

          (
            while sleep 30; do
              curl -fsS --max-time 1 -X POST "${_base}/v1/activities/${_id}/renew" \
                -H "Authorization: Bearer ${_tok}" -H "Content-Type: application/json" \
                -d '{"ttlSeconds":90}' >/dev/null 2>&1 || true
            done
          ) >/dev/null 2>&1 &
          local _hb_pid=$!

          local _cleaned=0
          _lyrun_stop_hb() {
            if [ "$_cleaned" -eq 0 ]; then
              _cleaned=1
              kill "$_hb_pid" >/dev/null 2>&1 || true
              wait "$_hb_pid" >/dev/null 2>&1 || true
            fi
          }
          trap '_lyrun_stop_hb' EXIT INT TERM

          "$@"
          local _rc=$?
          _lyrun_stop_hb
          trap - EXIT INT TERM

          local _end=$(date +%s)
          local _dur=$((_end - _start))
          local _m=$((_dur / 60))
          local _s=$((_dur % 60))
          local _fmt=$(printf "%02d:%02d" "$_m" "$_s")

          if [ "$_rc" -eq 0 ] && [ "$_dur" -lt 3 ] && [ "$_force" -eq 0 ]; then
            curl -fsS --max-time 1 -X DELETE "${_base}/v1/activities/${_id}" \
              -H "Authorization: Bearer ${_tok}" >/dev/null 2>&1 || true
            return 0
          fi

          local _snd="false"
          [ "$_sound" -eq 1 ] && _snd="true"
          if [ "$_rc" -eq 0 ]; then
            curl -fsS --max-time 1 -X POST "${_base}/v1/activities" \
              -H "Authorization: Bearer ${_tok}" -H "Content-Type: application/json" \
              -d "{\\"id\\":\\"${_id}\\",\\"title\\":\\"✓ ${_safe_name}\\",\\"compactText\\":\\"${_fmt}\\",\\"status\\":\\"success\\",\\"priority\\":84,\\"icon\\":\\"check\\",\\"accentHex\\":\\"#22C55E\\",\\"ttlSeconds\\":15,\\"playSound\\":${_snd},${_act_json}}" \
              >/dev/null 2>&1 || true
          else
            curl -fsS --max-time 1 -X POST "${_base}/v1/activities" \
              -H "Authorization: Bearer ${_tok}" -H "Content-Type: application/json" \
              -d "{\\"id\\":\\"${_id}\\",\\"title\\":\\"✕ ${_safe_name} (退出码 ${_rc})\\",\\"compactText\\":\\"${_fmt}\\",\\"status\\":\\"error\\",\\"priority\\":90,\\"icon\\":\\"warning\\",\\"accentHex\\":\\"#EF4444\\",\\"ttlSeconds\\":25,\\"playSound\\":${_snd},${_act_json}}" \
              >/dev/null 2>&1 || true
          fi
          return $_rc
        }
        alias lingyu-run='lyrun'
        \(endMarker)
        """
    }

    private static let editLock = NSLock()

    static func install() -> String? {
        do { try updateProfile(install: true); return nil }
        catch { return "未能更新 ~/.zshrc：\(error.localizedDescription)" }
    }

    static func uninstall() -> Bool {
        do { try updateProfile(install: false); return true }
        catch { return false }
    }

    private static func updateProfile(install: Bool) throws {
        editLock.lock()
        defer { editLock.unlock() }
        let url = zshrcURL
        let fm = FileManager.default
        let attrs: [FileAttributeKey: Any]?
        do { attrs = try fm.attributesOfItem(atPath: url.path) }
        catch CocoaError.fileReadNoSuchFile { attrs = nil }
        catch CocoaError.fileNoSuchFile { attrs = nil }
        if let attrs {
            guard attrs[.type] as? FileAttributeType == .typeRegular, fm.isWritableFile(atPath: url.path)
            else { throw CocoaError(.fileWriteNoPermission) }
        } else if !install { return }

        let data = attrs == nil ? Data() : try Data(contentsOf: url)
        let bom = Data([0xEF, 0xBB, 0xBF])
        let prefix = data.starts(with: bom) ? bom : Data()
        guard var text = String(data: data.dropFirst(prefix.count), encoding: .utf8), !text.contains("\0") else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        let insertedNewline = "# LingYu: inserted newline"
        if text.contains(startMarker) || text.contains(endMarker) {
            guard text.components(separatedBy: startMarker).count == 2,
                  text.components(separatedBy: endMarker).count == 2,
                  let start = text.range(of: startMarker),
                  let end = text.range(of: endMarker, range: start.upperBound..<text.endIndex)
            else { throw CocoaError(.fileReadCorruptFile) }
            var lower = start.lowerBound
            if text[start.upperBound...].hasPrefix("\n" + insertedNewline + "\n"),
               lower > text.startIndex, text[text.index(before: lower)] == "\n" {
                lower = text.index(before: lower)
            }
            var upper = end.upperBound
            if upper < text.endIndex, text[upper].isNewline { upper = text.index(after: upper) }
            text.removeSubrange(lower..<upper)
        }
        if install {
            var block = wrapperBlock()
            if !text.isEmpty && text.last?.isNewline != true {
                text += "\n"
                block = block.replacingOccurrences(of: startMarker, with: startMarker + "\n" + insertedNewline)
            }
            text += block + "\n"
        }
        let updated = prefix + Data(text.utf8)
        guard updated != data else { return }
        if let attrs {
            let backup = url.appendingPathExtension("lingyu-\(UUID().uuidString).bak")
            try fm.copyItem(at: url, to: backup)
            let temp = url.appendingPathExtension("lingyu-\(UUID().uuidString).tmp")
            defer { try? fm.removeItem(at: temp) }
            try updated.write(to: temp, options: .withoutOverwriting)
            try fm.setAttributes([.posixPermissions: attrs[.posixPermissions] ?? 0o600], ofItemAtPath: temp.path)
            guard try Data(contentsOf: url) == data else { throw CocoaError(.fileWriteUnknown) }
            _ = try fm.replaceItemAt(url, withItemAt: temp)
        } else {
            try updated.write(to: url, options: .withoutOverwriting)
        }
    }
}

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

// MARK: - 4. Fast Global File Search Engine (Spotlight mdfind, Zero Background Index)

enum FastSpotlightSearchEngine {
    private static let excludedPathFragments: [String] = [
        "/Library/Caches/",
        "/Library/Application Support/",
        "/Library/Containers/",
        "/Library/Group Containers/",
        "/Library/Logs/",
        "/.Trash/",
        "/node_modules/",
        "/.git/",
        "/DerivedData/",
        "/.build/",
        "/__pycache__/"
    ]

    static func search(query rawQuery: String, category: String, limit: Int) -> String? {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return "[]" }

        let escaped = query
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
            .replacingOccurrences(of: "\"", with: "\\\"")

        var expr = "kMDItemFSName == '*\(escaped)*'cdw"
        switch category.lowercased() {
        case "doc":
            expr += " && (kMDItemContentTypeTree == 'public.content' || kMDItemContentTypeTree == 'com.adobe.pdf' || kMDItemContentTypeTree == 'org.openxmlformats.wordprocessingml.document' || kMDItemContentTypeTree == 'public.text')"
        case "image":
            expr += " && kMDItemContentTypeTree == 'public.image'"
        case "video":
            expr += " && (kMDItemContentTypeTree == 'public.movie' || kMDItemContentTypeTree == 'public.video')"
        case "archive":
            expr += " && kMDItemContentTypeTree == 'public.archive'"
        default:
            break
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        proc.arguments = [expr]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            return "[]"
        }

        let outData = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()

        let text = String(decoding: outData, as: UTF8.self)
        let home = NSHomeDirectory()
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)

        struct Candidate {
            let path: String
            let name: String
            let directory: String
            let sizeBytes: Int64
            let modifiedEpoch: Double
            let ext: String
            let isDirectory: Bool
        }

        var candidates: [Candidate] = []
        candidates.reserveCapacity(min(lines.count, 160))

        for rawLine in lines {
            let path = String(rawLine)
            // Keep user files (Home & external /Volumes) and skip noisy system/build paths
            let inUserScope = path.hasPrefix(home) || path.hasPrefix("/Volumes/")
            guard inUserScope else { continue }
            if path.hasPrefix("/System/") || path.hasPrefix("/Applications/") || path.hasPrefix("/usr/") { continue }
            if excludedPathFragments.contains(where: { path.contains($0) }) { continue }

            let url = URL(fileURLWithPath: path)
            let name = url.lastPathComponent
            if name.hasPrefix(".") { continue }

            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isDirectoryKey]) else {
                continue
            }
            let isDir = values.isDirectory ?? false
            // Filter out .app bundles unless explicitly searched
            if isDir && url.pathExtension.lowercased() == "app" { continue }

            let modEpoch = values.contentModificationDate?.timeIntervalSince1970 ?? 0
            let sizeBytes = Int64(values.fileSize ?? 0)
            let dirDisplay = url.deletingLastPathComponent().path.replacingOccurrences(of: home, with: "~")

            candidates.append(Candidate(
                path: path,
                name: name,
                directory: dirDisplay,
                sizeBytes: sizeBytes,
                modifiedEpoch: modEpoch,
                ext: url.pathExtension.lowercased(),
                isDirectory: isDir
            ))
            if candidates.count >= 240 { break }
        }

        // Prioritize exact prefix matches + most recently modified files
        let lowerQuery = query.lowercased()
        candidates.sort { a, b in
            let aPrefix = a.name.lowercased().hasPrefix(lowerQuery)
            let bPrefix = b.name.lowercased().hasPrefix(lowerQuery)
            if aPrefix != bPrefix { return aPrefix }
            return a.modifiedEpoch > b.modifiedEpoch
        }

        let capped = candidates.prefix(max(1, min(60, limit)))
        let jsonArray: [[String: Any]] = capped.map { item in
            [
                "path": item.path,
                "name": item.name,
                "directory": item.directory,
                "sizeBytes": item.sizeBytes,
                "modifiedEpoch": item.modifiedEpoch,
                "ext": item.ext,
                "isDirectory": item.isDirectory
            ]
        }

        guard let data = try? JSONSerialization.data(withJSONObject: jsonArray) else { return "[]" }
        return String(data: data, encoding: .utf8)
    }
}

// MARK: - BoringNotchXPCHelper Protocol Conformance

extension BoringNotchXPCHelper {
    @objc func getLongTaskWrapperStatus(with reply: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            reply(LongTaskZshWrapperEngine.isInstalled())
        }
    }

    @objc func installLongTaskWrapper(with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            reply(LongTaskZshWrapperEngine.install())
        }
    }

    @objc func uninstallLongTaskWrapper(with reply: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            reply(LongTaskZshWrapperEngine.uninstall())
        }
    }

    @objc func startSmartFileProcess(_ jobId: String, optionsJSON: String, with reply: @escaping (Bool) -> Void) {
        reply(SmartFileProcessEngine.shared.startJob(jobId: jobId, optionsJSON: optionsJSON))
    }

    @objc func getSmartFileProcessStatus(_ jobId: String, with reply: @escaping ([String: String]?) -> Void) {
        reply(SmartFileProcessEngine.shared.getStatus(jobId: jobId))
    }

    @objc func cancelSmartFileProcess(_ jobId: String, with reply: @escaping (Bool) -> Void) {
        reply(SmartFileProcessEngine.shared.cancelJob(jobId: jobId))
    }

    @objc func inspectPdfDocument(_ path: String, password: String, with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            reply(PdfToolboxEngine.shared.inspectDocument(path: path, password: password))
        }
    }

    @objc func detectBlankPdfPages(_ path: String, password: String, with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            reply(PdfToolboxEngine.shared.detectBlankPages(path: path, password: password))
        }
    }

    @objc func startPdfToolboxJob(_ jobId: String, optionsJSON: String, with reply: @escaping (Bool) -> Void) {
        reply(PdfToolboxEngine.shared.startJob(jobId: jobId, optionsJSON: optionsJSON))
    }

    @objc func getPdfToolboxStatus(_ jobId: String, with reply: @escaping ([String: String]?) -> Void) {
        reply(PdfToolboxEngine.shared.getStatus(jobId: jobId))
    }

    @objc func searchSpotlightFiles(_ query: String, category: String, limit: Int, with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            reply(FastSpotlightSearchEngine.search(query: query, category: category, limit: limit))
        }
    }
}
