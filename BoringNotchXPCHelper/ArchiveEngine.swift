//
//  ArchiveEngine.swift
//  BoringNotchXPCHelper
//
//  Unsandboxed dual-layer archive engine for LingYu:
//  - L1 (Zero-download built-in):
//      * Pure Swift streaming ZIP reader/writer (Apple Compression raw deflate + IEEE CRC32)
//        with Bit-11 UTF-8 enforcement, automatic GB18030/Shift-JIS Chinese filename recovery,
//        Zip Slip protection, smart anti-bomb extraction, and macOS junk filtering.
//      * System /usr/bin/bsdtar for TAR / TAR.GZ / TAR.BZ2 / TAR.XZ.
//  - L2 (On-demand official 7-Zip 7zz):
//      * Auto-detects existing Homebrew / user-installed 7zz, or one-click downloads official
//        7-Zip 26.06 arm64 binary with SHA-256 verification and quarantine removal.
//      * Full support for 7z / RAR (incl. multi-volume) / AES-256 encryption / split volumes / ISO / DMG / CAB / ZSTD.
//

import Compression
import CryptoKit
import Foundation

final class ArchiveEngine {
    static let shared = ArchiveEngine()

    // MARK: - Job State

    private final class JobState {
        var status: String = "running" // running, completed, failed, cancelled
        var progress: Double = 0.0
        var stage: String = "准备处理…"
        var outputPath: String = ""
        var outputPaths: [String] = []
        var inputBytes: Int64 = 0
        var outputBytes: Int64 = 0
        var itemCount: Int = 0
        var error: String = ""
        var errorCode: String = "" // "", "needs7zz", "needsPassword", "missingVolume"
        var isCancelled: Bool = false
        var activeProcess: Process?
        var activeSessionTask: URLSessionTask?
        var tempCleanupPaths: [String] = []
    }

    private let lock = NSLock()
    private var jobs: [String: JobState] = [:]
    private let workQueue = DispatchQueue(label: "lingyu.archiveEngine", qos: .userInitiated, attributes: .concurrent)

    // Official 7-Zip arm64 download sources (primary: official GitHub release 26.06 with pinned SHA-256; fallback: 7-zip.org 23.01)
    private static let primary7zzURL = "https://github.com/ip7z/7zip/releases/download/26.06/7z2606-mac.tar.xz"
    private static let primary7zzSHA256 = "b6f17920b4240940461dac8ef4009891881ac44d2a5ead625ede2ec8472185dd"
    private static let fallback7zzURL = "https://www.7-zip.org/a/7z2301-mac.tar.xz"

    private static let junkExactNames: Set<String> = [
        ".DS_Store", "__MACOSX", "Thumbs.db", "desktop.ini", "Desktop.ini", ".Spotlight-V100", ".Trashes"
    ]

    static let singleArchiveExts: Set<String> = [
        "zip", "7z", "rar", "tar", "tgz", "tbz2", "tbz", "txz", "tzst",
        "gz", "bz2", "xz", "zst", "lzma", "lz4", "iso", "dmg", "cab", "wim", "cpio", "zipx"
    ]

    private init() {}

    // MARK: - Managed Tool Paths

    private var managedToolsDir: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("LingYu", isDirectory: true)
            .appendingPathComponent("tools", isDirectory: true)
    }

    private var managed7zzPath: String {
        managedToolsDir.appendingPathComponent("7zz").path
    }

    func find7zz() -> String? {
        let candidates = [
            managed7zzPath,
            "/opt/homebrew/bin/7zz",
            "/usr/local/bin/7zz",
            "/opt/homebrew/bin/7z",
            "/usr/local/bin/7z"
        ]
        let fm = FileManager.default
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }

    // MARK: - Engine Status

    func engineStatusJSON() -> String {
        let path = find7zz()
        var version = ""
        if let p = path {
            version = read7zzVersion(p)
        }
        let payload: [String: Any] = [
            "has7zz": path != nil,
            "sevenZipPath": path ?? "",
            "version": version
        ]
        return Self.encodeJSON(payload) ?? "{}"
    }

    private func read7zzVersion(_ executable: String) -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = ["i"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = Pipe()
        do {
            try proc.run()
            proc.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let text = String(data: data, encoding: .utf8) ?? ""
            for line in text.split(separator: "\n") {
                let s = line.trimmingCharacters(in: .whitespaces)
                if s.hasPrefix("7-Zip") {
                    return s
                }
            }
        } catch {}
        return ""
    }

    // MARK: - Inspect Dropped Paths

    struct VolumeGroupInfo {
        let isVolumeSet: Bool
        let firstVolumePath: String
        let allVolumePaths: [String]
        let missingMessage: String
        let baseArchiveName: String
    }

    func inspectPathsJSON(_ paths: [String]) -> String {
        let fm = FileManager.default
        var validPaths: [String] = []
        var seen = Set<String>()
        for raw in paths {
            let std = URL(fileURLWithPath: raw).standardizedFileURL.path
            if !seen.contains(std), fm.fileExists(atPath: std) {
                seen.insert(std)
                validPaths.append(std)
            }
        }
        guard !validPaths.isEmpty else {
            return Self.encodeJSON(["valid": false]) ?? "{}"
        }

        var hasDirectory = false
        var totalSize: Int64 = 0
        for p in validPaths {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: p, isDirectory: &isDir) {
                if isDir.boolValue {
                    hasDirectory = true
                    totalSize += Self.computeDirectorySize(atPath: p, limitFiles: 8000)
                } else {
                    if let attrs = try? fm.attributesOfItem(atPath: p),
                       let sz = attrs[.size] as? NSNumber {
                        totalSize += sz.int64Value
                    }
                }
            }
        }

        let has7zz = find7zz() != nil
        var isArchive = false
        var primaryPath = validPaths[0]
        var archiveFormat = ""
        var isEncrypted = false
        var requires7zz = false
        var isVolumeSet = false
        var volumeCount = 0
        var missingVolumeMessage = ""
        var hasLegacyEncoding = false
        var entryCount = 0

        if validPaths.count == 1 && !hasDirectory {
            let vol = detectVolumeGroup(for: validPaths[0])
            if vol.isVolumeSet {
                isArchive = true
                isVolumeSet = true
                primaryPath = vol.firstVolumePath
                volumeCount = vol.allVolumePaths.count
                missingVolumeMessage = vol.missingMessage
                archiveFormat = detectArchiveFormatTag(vol.firstVolumePath)
                requires7zz = true
                // Compute total size across all present volumes
                totalSize = vol.allVolumePaths.reduce(0) { sum, vp in
                    let sz = ((try? fm.attributesOfItem(atPath: vp))?[.size] as? NSNumber)?.int64Value ?? 0
                    return sum + sz
                }
            } else if Self.isArchivePath(validPaths[0]) {
                isArchive = true
                primaryPath = validPaths[0]
                archiveFormat = detectArchiveFormatTag(primaryPath)
            }
        } else if validPaths.count > 1 && !hasDirectory {
            // Check if user dragged all parts of the same multi-volume archive
            let vol = detectVolumeGroup(for: validPaths[0])
            if vol.isVolumeSet {
                let volSet = Set(vol.allVolumePaths)
                if validPaths.allSatisfy({ volSet.contains($0) }) {
                    isArchive = true
                    isVolumeSet = true
                    primaryPath = vol.firstVolumePath
                    volumeCount = vol.allVolumePaths.count
                    missingVolumeMessage = vol.missingMessage
                    archiveFormat = detectArchiveFormatTag(vol.firstVolumePath)
                    requires7zz = true
                }
            }
        }

        if isArchive && missingVolumeMessage.isEmpty {
            let lower = primaryPath.lowercased()
            if lower.hasSuffix(".zip") && !isVolumeSet {
                if let zipInfo = inspectZipArchive(atPath: primaryPath) {
                    isEncrypted = zipInfo.isEncrypted
                    hasLegacyEncoding = zipInfo.hasLegacyEncoding
                    entryCount = zipInfo.entryCount
                    requires7zz = zipInfo.isEncrypted || zipInfo.needs7zz
                } else {
                    requires7zz = true
                }
            } else if isTarFamilyPath(lower) && !isVolumeSet {
                requires7zz = false
            } else {
                requires7zz = true
                if let bin7zz = find7zz() {
                    let probe = probeWith7zz(executable: bin7zz, archivePath: primaryPath)
                    isEncrypted = probe.isEncrypted
                    entryCount = probe.entryCount
                }
            }
        }

        let firstName = URL(fileURLWithPath: primaryPath).lastPathComponent
        let payload: [String: Any] = [
            "valid": true,
            "paths": validPaths,
            "primaryPath": primaryPath,
            "primaryName": firstName,
            "count": validPaths.count,
            "hasDirectory": hasDirectory,
            "totalBytes": totalSize,
            "isArchive": isArchive,
            "archiveFormat": archiveFormat,
            "isEncrypted": isEncrypted,
            "requires7zz": requires7zz,
            "has7zz": has7zz,
            "isVolumeSet": isVolumeSet,
            "volumeCount": volumeCount,
            "missingVolumeMessage": missingVolumeMessage,
            "hasLegacyEncoding": hasLegacyEncoding,
            "entryCount": entryCount
        ]
        return Self.encodeJSON(payload) ?? "{}"
    }

    static func isArchivePath(_ path: String) -> Bool {
        let lower = URL(fileURLWithPath: path).lastPathComponent.lowercased()
        let compoundExts = [".tar.gz", ".tar.bz2", ".tar.xz", ".tar.zst", ".tar.lz4", ".part1.rar", ".part01.rar", ".part001.rar"]
        if compoundExts.contains(where: { lower.hasSuffix($0) }) { return true }
        if lower.range(of: #"\.(7z|zip|tar|rar)\.\d{3}$"#, options: .regularExpression) != nil { return true }
        if lower.range(of: #"\.part\d+\.rar$"#, options: .regularExpression) != nil { return true }
        if lower.range(of: #"\.z\d{2}$"#, options: .regularExpression) != nil { return true }
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        return singleArchiveExts.contains(ext)
    }

    private func isTarFamilyPath(_ lowerPath: String) -> Bool {
        let tarSuffixes = [".tar", ".tar.gz", ".tgz", ".tar.bz2", ".tbz2", ".tbz", ".tar.xz", ".txz"]
        return tarSuffixes.contains(where: { lowerPath.hasSuffix($0) })
    }

    private func detectArchiveFormatTag(_ path: String) -> String {
        let lower = URL(fileURLWithPath: path).lastPathComponent.lowercased()
        if lower.hasSuffix(".tar.gz") || lower.hasSuffix(".tgz") { return "TAR.GZ" }
        if lower.hasSuffix(".tar.bz2") || lower.hasSuffix(".tbz2") || lower.hasSuffix(".tbz") { return "TAR.BZ2" }
        if lower.hasSuffix(".tar.xz") || lower.hasSuffix(".txz") { return "TAR.XZ" }
        if lower.hasSuffix(".tar.zst") || lower.hasSuffix(".tzst") { return "TAR.ZST" }
        if lower.range(of: #"\.part\d+\.rar$"#, options: .regularExpression) != nil { return "RAR 分卷" }
        if lower.range(of: #"\.7z\.\d{3}$"#, options: .regularExpression) != nil { return "7Z 分卷" }
        if lower.range(of: #"\.zip\.\d{3}$"#, options: .regularExpression) != nil { return "ZIP 分卷" }
        if lower.range(of: #"\.z\d{2}$"#, options: .regularExpression) != nil { return "ZIP 分卷" }
        let ext = URL(fileURLWithPath: path).pathExtension.uppercased()
        return ext.isEmpty ? "ARCHIVE" : ext
    }

    private func detectVolumeGroup(for path: String) -> VolumeGroupInfo {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let dir = url.deletingLastPathComponent()
        let name = url.lastPathComponent
        let fm = FileManager.default
        let siblings = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []

        // Pattern 1: foo.7z.001 / foo.zip.001 / foo.001
        if let match = name.range(of: #"\.(\d{3})$"#, options: .regularExpression) {
            let prefix = String(name[..<match.lowerBound])
            let lowerPrefix = prefix.lowercased()
            let looksArchive = lowerPrefix.hasSuffix(".7z") || lowerPrefix.hasSuffix(".zip") || lowerPrefix.hasSuffix(".rar") || lowerPrefix.hasSuffix(".tar")
            if looksArchive {
                var partMap: [Int: String] = [:]
                for s in siblings where s.hasPrefix(prefix + ".") {
                    let suffix = String(s.dropFirst(prefix.count + 1))
                    if suffix.count == 3, let num = Int(suffix), num >= 1 {
                        partMap[num] = dir.appendingPathComponent(s).path
                    }
                }
                if !partMap.isEmpty {
                    let maxNum = partMap.keys.max() ?? 1
                    var missing: [String] = []
                    for i in 1...maxNum where partMap[i] == nil {
                        missing.append(String(format: "%@.%03d", prefix, i))
                    }
                    let sortedPaths = partMap.keys.sorted().compactMap { partMap[$0] }
                    let firstPath = partMap[1] ?? sortedPaths[0]
                    let msg = missing.isEmpty ? "" : "缺少分卷 \(missing[0])，请补齐后再解压"
                    let baseName = stripArchiveBaseName(prefix)
                    return VolumeGroupInfo(isVolumeSet: true, firstVolumePath: firstPath, allVolumePaths: sortedPaths, missingMessage: msg, baseArchiveName: baseName)
                }
            }
        }

        // Pattern 2: foo.part1.rar / foo.part01.rar
        if let regex = try? NSRegularExpression(pattern: #"^(.+)\.part(\d+)\.rar$"#, options: [.caseInsensitive]),
           let m = regex.firstMatch(in: name, range: NSRange(location: 0, length: name.utf16.count)),
           let baseRange = Range(m.range(at: 1), in: name),
           let numRange = Range(m.range(at: 2), in: name) {
            let base = String(name[baseRange])
            let digits = name[numRange].count
            var partMap: [Int: String] = [:]
            for s in siblings {
                if let sm = regex.firstMatch(in: s, range: NSRange(location: 0, length: s.utf16.count)),
                   let sbRange = Range(sm.range(at: 1), in: s),
                   let snRange = Range(sm.range(at: 2), in: s),
                   String(s[sbRange]).caseInsensitiveCompare(base) == .orderedSame,
                   let num = Int(s[snRange]), num >= 1 {
                    partMap[num] = dir.appendingPathComponent(s).path
                }
            }
            if !partMap.isEmpty {
                let maxNum = partMap.keys.max() ?? 1
                var missing: [String] = []
                for i in 1...maxNum where partMap[i] == nil {
                    let padded = String(format: "%0\(digits)d", i)
                    missing.append("\(base).part\(padded).rar")
                }
                let sortedPaths = partMap.keys.sorted().compactMap { partMap[$0] }
                let firstPath = partMap[1] ?? sortedPaths[0]
                let msg = missing.isEmpty ? "" : "缺少分卷 \(missing[0])，请补齐后再解压"
                return VolumeGroupInfo(isVolumeSet: true, firstVolumePath: firstPath, allVolumePaths: sortedPaths, missingMessage: msg, baseArchiveName: base)
            }
        }

        // Pattern 3: Split ZIP (.z01, .z02 + .zip)
        if let regex = try? NSRegularExpression(pattern: #"^(.+)\.z(\d{2})$"#, options: [.caseInsensitive]),
           let m = regex.firstMatch(in: name, range: NSRange(location: 0, length: name.utf16.count)),
           let baseRange = Range(m.range(at: 1), in: name) {
            let base = String(name[baseRange])
            return buildSplitZipVolumeGroup(base: base, dir: dir, siblings: siblings)
        }
        if name.lowercased().hasSuffix(".zip") {
            let base = String(name.dropLast(4))
            let hasZ01 = siblings.contains { $0.caseInsensitiveCompare("\(base).z01") == .orderedSame }
            if hasZ01 {
                return buildSplitZipVolumeGroup(base: base, dir: dir, siblings: siblings)
            }
        }

        return VolumeGroupInfo(isVolumeSet: false, firstVolumePath: path, allVolumePaths: [path], missingMessage: "", baseArchiveName: stripArchiveBaseName(name))
    }

    private func buildSplitZipVolumeGroup(base: String, dir: URL, siblings: [String]) -> VolumeGroupInfo {
        guard let regex = try? NSRegularExpression(pattern: #"^(.+)\.z(\d{2})$"#, options: [.caseInsensitive]) else {
            return VolumeGroupInfo(isVolumeSet: false, firstVolumePath: "", allVolumePaths: [], missingMessage: "", baseArchiveName: base)
        }
        var partMap: [Int: String] = [:]
        var mainZip: String?
        for s in siblings {
            if s.caseInsensitiveCompare("\(base).zip") == .orderedSame {
                mainZip = dir.appendingPathComponent(s).path
            } else if let sm = regex.firstMatch(in: s, range: NSRange(location: 0, length: s.utf16.count)),
                      let sbRange = Range(sm.range(at: 1), in: s),
                      let snRange = Range(sm.range(at: 2), in: s),
                      String(s[sbRange]).caseInsensitiveCompare(base) == .orderedSame,
                      let num = Int(s[snRange]), num >= 1 {
                partMap[num] = dir.appendingPathComponent(s).path
            }
        }
        let maxNum = partMap.keys.max() ?? 1
        var missingMsg = ""
        if mainZip == nil {
            missingMsg = "缺少主分卷 \(base).zip，请补齐后再解压"
        } else {
            for i in 1...maxNum where partMap[i] == nil {
                missingMsg = String(format: "缺少分卷 %@.z%02d，请补齐后再解压", base, i)
                break
            }
        }
        var allPaths = partMap.keys.sorted().compactMap { partMap[$0] }
        if let mz = mainZip { allPaths.append(mz) }
        return VolumeGroupInfo(
            isVolumeSet: true,
            firstVolumePath: mainZip ?? (allPaths.first ?? ""),
            allVolumePaths: allPaths,
            missingMessage: missingMsg,
            baseArchiveName: base
        )
    }

    private func stripArchiveBaseName(_ fileName: String) -> String {
        let lower = fileName.lowercased()
        let multiExts = [".tar.gz", ".tar.bz2", ".tar.xz", ".tar.zst", ".tar.lz4"]
        for ext in multiExts where lower.hasSuffix(ext) {
            return String(fileName.dropLast(ext.count))
        }
        let stem = URL(fileURLWithPath: fileName).deletingPathExtension().lastPathComponent
        return stem.isEmpty ? "归档文件" : stem
    }

    // MARK: - Public XPC Job Control

    func startInstall7zz(jobId: String) -> Bool {
        let state = JobState()
        state.stage = "正在连接 7-Zip 官方源…"
        lock.lock()
        jobs[jobId] = state
        lock.unlock()

        workQueue.async { [weak self] in
            self?.runInstall7zz(jobId: jobId)
        }
        return true
    }

    func startCompress(jobId: String, optionsJSON: String) -> Bool {
        guard let data = optionsJSON.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawPaths = dict["inputPaths"] as? [String],
              !rawPaths.isEmpty else {
            return false
        }

        let validPaths = rawPaths
            .map { URL(fileURLWithPath: $0).standardizedFileURL.path }
            .filter { FileManager.default.fileExists(atPath: $0) }
        guard !validPaths.isEmpty else { return false }

        let format = (dict["format"] as? String ?? "zip").lowercased()
        let password = dict["password"] as? String ?? ""
        let encryptNames = dict["encryptFileNames"] as? Bool ?? false
        let splitMB = dict["splitVolumeMB"] as? Int ?? 0
        let cleanMac = dict["cleanMacFiles"] as? Bool ?? true
        let outputDir = dict["outputDir"] as? String ?? ""

        let state = JobState()
        state.stage = "正在扫描待压缩文件…"
        lock.lock()
        jobs[jobId] = state
        lock.unlock()

        workQueue.async { [weak self] in
            self?.runCompressJob(
                jobId: jobId,
                inputPaths: validPaths,
                format: format,
                password: password,
                encryptNames: encryptNames,
                splitMB: splitMB,
                cleanMac: cleanMac,
                explicitOutputDir: outputDir
            )
        }
        return true
    }

    func startExtract(jobId: String, optionsJSON: String) -> Bool {
        guard let data = optionsJSON.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawPath = dict["archivePath"] as? String else {
            return false
        }

        let stdPath = URL(fileURLWithPath: rawPath).standardizedFileURL.path
        guard FileManager.default.fileExists(atPath: stdPath) else { return false }

        let password = dict["password"] as? String ?? ""
        let toDesktop = dict["toDesktop"] as? Bool ?? false

        let state = JobState()
        state.stage = "正在解析压缩包结构…"
        lock.lock()
        jobs[jobId] = state
        lock.unlock()

        workQueue.async { [weak self] in
            self?.runExtractJob(jobId: jobId, archivePath: stdPath, password: password, toDesktop: toDesktop)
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
            "outputPathsJSON": Self.encodeJSON(job.outputPaths) ?? "[]",
            "inputBytes": String(job.inputBytes),
            "outputBytes": String(job.outputBytes),
            "itemCount": String(job.itemCount),
            "error": job.error,
            "errorCode": job.errorCode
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
        job.stage = "已取消操作"
        let proc = job.activeProcess
        let task = job.activeSessionTask
        let cleanups = job.tempCleanupPaths
        job.tempCleanupPaths.removeAll()
        lock.unlock()

        if let proc, proc.isRunning {
            proc.terminate()
        }
        task?.cancel()
        cleanupPaths(cleanups)
        return true
    }

    // MARK: - V2 Archive Preview: List Entries, Single-Entry Drag Extract & Selected Extract

    func listArchiveEntriesJSON(archivePath: String, password: String) -> String {
        let stdPath = URL(fileURLWithPath: archivePath).standardizedFileURL.path
        let fm = FileManager.default
        guard fm.fileExists(atPath: stdPath) else {
            return Self.encodeJSON(["ok": false, "error": "压缩包不存在", "errorCode": ""]) ?? "{}"
        }

        let vol = detectVolumeGroup(for: stdPath)
        if vol.isVolumeSet && !vol.missingMessage.isEmpty {
            return Self.encodeJSON(["ok": false, "error": vol.missingMessage, "errorCode": "missingVolume"]) ?? "{}"
        }

        let effectivePath = vol.isVolumeSet ? vol.firstVolumePath : stdPath
        let lower = URL(fileURLWithPath: effectivePath).lastPathComponent.lowercased()
        let formatTag = detectArchiveFormatTag(effectivePath)
        let archiveFileSize = ((try? fm.attributesOfItem(atPath: effectivePath))?[.size] as? NSNumber)?.int64Value ?? 0

        // L1 Fast Path: ZIP via pure Swift Central Directory (auto GB18030/Shift-JIS recovery, 0 external proc)
        if lower.hasSuffix(".zip") && !vol.isVolumeSet,
           let parsed = inspectZipArchive(atPath: effectivePath) {
            if parsed.isEncrypted && password.isEmpty {
                return Self.encodeJSON([
                    "ok": false,
                    "format": formatTag,
                    "error": "此压缩包受密码保护，请输入密码查看包内目录",
                    "errorCode": "needsPassword"
                ]) ?? "{}"
            }
            if !parsed.needs7zz {
                var items: [[String: Any]] = []
                var totalUncomp: Int64 = 0
                var totalPacked: Int64 = 0
                var fileCount = 0
                for entry in parsed.entries {
                    let norm = entry.decodedName.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    if norm.isEmpty || Self.isIgnoredExtractedPath(entry.decodedName) { continue }
                    let isDir = entry.isDirectory
                    if !isDir {
                        fileCount += 1
                        totalUncomp += Int64(entry.uncompressedSize)
                        totalPacked += Int64(entry.compressedSize)
                    }
                    if items.count < 15000 {
                        let name = URL(fileURLWithPath: norm).lastPathComponent
                        items.append([
                            "path": norm,
                            "name": name,
                            "isDir": isDir,
                            "size": Int64(entry.uncompressedSize),
                            "packedSize": Int64(entry.compressedSize)
                        ])
                    }
                }
                return Self.encodeJSON([
                    "ok": true,
                    "format": formatTag,
                    "archivePath": effectivePath,
                    "archiveBytes": archiveFileSize,
                    "totalFiles": fileCount,
                    "totalBytes": totalUncomp,
                    "packedBytes": totalPacked > 0 ? totalPacked : archiveFileSize,
                    "hasLegacyEncoding": parsed.hasLegacyEncoding,
                    "truncated": parsed.entries.count > 15000,
                    "entries": items
                ]) ?? "{}"
            }
        }

        // L1 Fast Path: TAR family via /usr/bin/tar -tvf
        if isTarFamilyPath(lower) && !vol.isVolumeSet {
            return listTarEntriesJSON(archivePath: effectivePath, formatTag: formatTag, archiveBytes: archiveFileSize)
        }

        // L2 Path: 7zz l -slt
        guard let bin7zz = find7zz() else {
            return Self.encodeJSON([
                "ok": false,
                "format": formatTag,
                "error": "预览 \(formatTag) 需要 7-Zip 完整引擎，点击一键配置即可解锁",
                "errorCode": "needs7zz"
            ]) ?? "{}"
        }
        return list7zzEntriesJSON(executable: bin7zz, archivePath: effectivePath, password: password, formatTag: formatTag, archiveBytes: archiveFileSize)
    }

    private func listTarEntriesJSON(archivePath: String, formatTag: String, archiveBytes: Int64) -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        proc.arguments = ["-tvf", archivePath]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            return Self.encodeJSON(["ok": false, "error": "读取 TAR 清单失败：\(error.localizedDescription)", "errorCode": ""]) ?? "{}"
        }
        guard proc.terminationStatus == 0 else {
            let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            return Self.encodeJSON(["ok": false, "error": "无法读取 TAR：\(err.prefix(100))", "errorCode": ""]) ?? "{}"
        }
        let text = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        var items: [[String: Any]] = []
        var totalBytes: Int64 = 0
        var fileCount = 0

        // Typical bsdtar -tvf line: drwxr-xr-x  0 user group       0 Dec  9 03:00 dir/file.txt
        let regex = try? NSRegularExpression(pattern: #"^([\-dlcbps][rwxstST\-]{9}[+@]?)\s+\d+\s+\S+\s+\S+\s+(\d+)\s+\S+\s+\d+\s+\S+\s+(.+)$"#)
        for rawLine in text.split(separator: "\n") {
            let line = String(rawLine)
            guard let regex,
                  let m = regex.firstMatch(in: line, range: NSRange(location: 0, length: line.utf16.count)),
                  let modeR = Range(m.range(at: 1), in: line),
                  let sizeR = Range(m.range(at: 2), in: line),
                  let pathR = Range(m.range(at: 3), in: line) else { continue }

            let mode = String(line[modeR])
            let isDir = mode.hasPrefix("d")
            let size = Int64(line[sizeR]) ?? 0
            var rawPath = String(line[pathR])
            if let arrow = rawPath.range(of: " -> ") {
                rawPath = String(rawPath[..<arrow.lowerBound])
            }
            var norm = rawPath.replacingOccurrences(of: "\\", with: "/")
            if norm.hasPrefix("./") { norm = String(norm.dropFirst(2)) }
            norm = norm.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if norm.isEmpty || Self.isIgnoredExtractedPath(norm) { continue }

            if !isDir {
                fileCount += 1
                totalBytes += size
            }
            if items.count < 15000 {
                items.append([
                    "path": norm,
                    "name": URL(fileURLWithPath: norm).lastPathComponent,
                    "isDir": isDir,
                    "size": size,
                    "packedSize": Int64(0)
                ])
            }
        }
        return Self.encodeJSON([
            "ok": true,
            "format": formatTag,
            "archivePath": archivePath,
            "archiveBytes": archiveBytes,
            "totalFiles": fileCount,
            "totalBytes": totalBytes,
            "packedBytes": archiveBytes,
            "hasLegacyEncoding": false,
            "truncated": false,
            "entries": items
        ]) ?? "{}"
    }

    private func list7zzEntriesJSON(executable: String, archivePath: String, password: String, formatTag: String, archiveBytes: Int64) -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = ["l", "-slt", "-y", "-p\(password)", archivePath]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            return Self.encodeJSON(["ok": false, "error": "启动 7zz 失败：\(error.localizedDescription)", "errorCode": ""]) ?? "{}"
        }
        let outText = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let combined = outText + "\n" + errText

        if proc.terminationStatus != 0 {
            if combined.localizedCaseInsensitiveContains("Wrong password")
                || combined.localizedCaseInsensitiveContains("Cannot open encrypted archive")
                || combined.localizedCaseInsensitiveContains("encrypted") {
                let msg = password.isEmpty ? "此压缩包受密码保护，请输入密码后预览" : "密码错误，请重新输入"
                return Self.encodeJSON(["ok": false, "format": formatTag, "error": msg, "errorCode": "needsPassword"]) ?? "{}"
            }
            let brief = errText.trimmingCharacters(in: .whitespacesAndNewlines)
            return Self.encodeJSON(["ok": false, "format": formatTag, "error": "无法预览归档：\(brief.prefix(100))", "errorCode": ""]) ?? "{}"
        }

        // Parse 7zz -slt blocks after "----------" separator
        var items: [[String: Any]] = []
        var totalBytes: Int64 = 0
        var totalPacked: Int64 = 0
        var fileCount = 0
        var inEntries = false
        var curPath = ""
        var curSize: Int64 = 0
        var curPacked: Int64 = 0
        var curIsDir = false

        func flushCurrent() {
            guard !curPath.isEmpty else { return }
            let norm = curPath.replacingOccurrences(of: "\\", with: "/").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if !norm.isEmpty && !Self.isIgnoredExtractedPath(norm) {
                if !curIsDir {
                    fileCount += 1
                    totalBytes += curSize
                    totalPacked += curPacked
                }
                if items.count < 15000 {
                    items.append([
                        "path": norm,
                        "name": URL(fileURLWithPath: norm).lastPathComponent,
                        "isDir": curIsDir,
                        "size": curSize,
                        "packedSize": curPacked
                    ])
                }
            }
            curPath = ""
            curSize = 0
            curPacked = 0
            curIsDir = false
        }

        for rawLine in outText.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line == "----------" {
                inEntries = true
                continue
            }
            guard inEntries else { continue }
            if line.isEmpty {
                flushCurrent()
                continue
            }
            if line.hasPrefix("Path = ") {
                curPath = String(line.dropFirst(7))
            } else if line.hasPrefix("Size = ") {
                curSize = Int64(line.dropFirst(7)) ?? 0
            } else if line.hasPrefix("Packed Size = ") {
                curPacked = Int64(line.dropFirst(14)) ?? 0
            } else if line == "Folder = +" {
                curIsDir = true
            } else if line.hasPrefix("Attributes = ") {
                let attrVal = String(line.dropFirst(13))
                if attrVal.hasPrefix("D") { curIsDir = true }
            }
        }
        flushCurrent()

        return Self.encodeJSON([
            "ok": true,
            "format": formatTag,
            "archivePath": archivePath,
            "archiveBytes": archiveBytes,
            "totalFiles": fileCount,
            "totalBytes": totalBytes,
            "packedBytes": totalPacked > 0 ? totalPacked : archiveBytes,
            "hasLegacyEncoding": false,
            "truncated": fileCount > 15000,
            "entries": items
        ]) ?? "{}"
    }

    func extractSingleEntryForDrag(archivePath: String, password: String, entryPath: String, destDir: String) -> String? {
        let stdArchive = URL(fileURLWithPath: archivePath).standardizedFileURL.path
        let normEntry = entryPath.replacingOccurrences(of: "\\", with: "/").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !normEntry.isEmpty, !normEntry.split(separator: "/").contains("..") else { return nil }

        let fm = FileManager.default
        let vol = detectVolumeGroup(for: stdArchive)
        let effectivePath = vol.isVolumeSet ? vol.firstVolumePath : stdArchive
        guard fm.fileExists(atPath: effectivePath) else { return nil }

        let basePreviewDir = URL(fileURLWithPath: destDir, isDirectory: true)
            .standardizedFileURL
            .appendingPathComponent("LingYuArchivePreview", isDirectory: true)

        do {
            try fm.createDirectory(at: basePreviewDir, withIntermediateDirectories: true)
            // Tidy stale preview extractions older than 15 minutes
            if let existing = try? fm.contentsOfDirectory(at: basePreviewDir, includingPropertiesForKeys: [.contentModificationDateKey]) {
                let cutoff = Date().addingTimeInterval(-900)
                for item in existing {
                    if let mod = (try? item.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate, mod < cutoff {
                        try? fm.removeItem(at: item)
                    }
                }
            }
        } catch {
            return nil
        }

        let sessionDir = basePreviewDir.appendingPathComponent(String(UUID().uuidString.prefix(8)), isDirectory: true)
        do {
            try fm.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        } catch {
            return nil
        }

        let fileName = URL(fileURLWithPath: normEntry).lastPathComponent
        guard !fileName.isEmpty, fileName != ".", fileName != ".." else { return nil }
        let outFileURL = sessionDir.appendingPathComponent(fileName)
        let lower = URL(fileURLWithPath: effectivePath).lastPathComponent.lowercased()

        // L1 Fast Path: Direct single-entry seek extract from ZIP (10ms even on multi-GB ZIP!)
        if lower.hasSuffix(".zip") && !vol.isVolumeSet,
           let parsed = inspectZipArchive(atPath: effectivePath),
           !parsed.isEncrypted && !parsed.needs7zz,
           let targetEntry = parsed.entries.first(where: {
               $0.decodedName.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == normEntry && !$0.isDirectory
           }) {
            if extractOneZipEntryToFile(archiveURL: URL(fileURLWithPath: effectivePath), entry: targetEntry, destFileURL: outFileURL) {
                return outFileURL.path
            }
        }

        // L1 Fast Path: TAR single entry
        if isTarFamilyPath(lower) && !vol.isVolumeSet {
            let stageSub = sessionDir.appendingPathComponent("_tar", isDirectory: true)
            try? fm.createDirectory(at: stageSub, withIntermediateDirectories: true)
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            proc.arguments = ["-xf", effectivePath, "-C", stageSub.path, normEntry]
            proc.standardOutput = Pipe()
            proc.standardError = Pipe()
            do {
                try proc.run()
                proc.waitUntilExit()
                let extracted = stageSub.appendingPathComponent(normEntry)
                if proc.terminationStatus == 0 && fm.fileExists(atPath: extracted.path) {
                    try fm.moveItem(at: extracted, to: outFileURL)
                    try? fm.removeItem(at: stageSub)
                    return outFileURL.path
                }
            } catch {}
            try? fm.removeItem(at: stageSub)
        }

        // L2 Path: 7zz flat single-entry extract (`7zz e`)
        guard let bin7zz = find7zz() else { return nil }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin7zz)
        proc.arguments = ["e", "-y", "-p\(password)", "-o\(sessionDir.path)", effectivePath, "--", normEntry]
        proc.standardOutput = Pipe()
        proc.standardError = Pipe()
        do {
            try proc.run()
            proc.waitUntilExit()
            if proc.terminationStatus == 0 {
                if fm.fileExists(atPath: outFileURL.path) {
                    return outFileURL.path
                }
                if let first = (try? fm.contentsOfDirectory(atPath: sessionDir.path))?.first {
                    return sessionDir.appendingPathComponent(first).path
                }
            }
        } catch {}

        try? fm.removeItem(at: sessionDir)
        return nil
    }

    private func extractOneZipEntryToFile(archiveURL: URL, entry: ZipEntryMeta, destFileURL: URL) -> Bool {
        let fm = FileManager.default
        guard let inHandle = try? FileHandle(forReadingFrom: archiveURL) else { return false }
        defer { try? inHandle.close() }
        do {
            try inHandle.seek(toOffset: UInt64(entry.localHeaderOffset))
            guard let lh = try inHandle.read(upToCount: 30), lh.count == 30,
                  lh[0] == 0x50 && lh[1] == 0x4B && lh[2] == 0x03 && lh[3] == 0x04 else {
                return false
            }
            let lhNameLen = UInt64(Self.readUInt16LE(lh, 26))
            let lhExtraLen = UInt64(Self.readUInt16LE(lh, 28))
            try inHandle.seek(toOffset: UInt64(entry.localHeaderOffset) + 30 + lhNameLen + lhExtraLen)

            guard fm.createFile(atPath: destFileURL.path, contents: nil),
                  let outHandle = try? FileHandle(forWritingTo: destFileURL) else {
                return false
            }
            defer { try? outHandle.close() }

            // Use dummy non-cancelled jobId check via dedicated helper
            let chunkSize = 65536
            var remaining = UInt64(entry.compressedSize)
            if entry.method == 0 {
                while remaining > 0 {
                    let toRead = Int(min(UInt64(chunkSize), remaining))
                    guard let chunk = try inHandle.read(upToCount: toRead), !chunk.isEmpty else { break }
                    try outHandle.write(contentsOf: chunk)
                    remaining -= UInt64(chunk.count)
                }
                return true
            }

            var stream = compression_stream(dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!, dst_size: 0, src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!, src_size: 0, state: nil)
            guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else { return false }
            defer { compression_stream_destroy(&stream) }

            let outBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
            defer { outBuf.deallocate() }

            var finished = false
            while !finished {
                let toRead = Int(min(UInt64(chunkSize), remaining))
                let chunk = toRead > 0 ? ((try inHandle.read(upToCount: toRead)) ?? Data()) : Data()
                remaining -= UInt64(chunk.count)
                let flags = (remaining == 0 && chunk.isEmpty) ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
                try chunk.withUnsafeBytes { rawBuf in
                    let base = rawBuf.bindMemory(to: UInt8.self).baseAddress
                    stream.src_ptr = base ?? UnsafePointer<UInt8>(outBuf)
                    stream.src_size = chunk.count
                    while true {
                        stream.dst_ptr = outBuf
                        stream.dst_size = chunkSize
                        let status = compression_stream_process(&stream, flags)
                        let produced = chunkSize - stream.dst_size
                        if produced > 0 {
                            try outHandle.write(contentsOf: Data(bytesNoCopy: outBuf, count: produced, deallocator: .none))
                        }
                        if status == COMPRESSION_STATUS_ERROR {
                            throw NSError(domain: "ArchiveEngine", code: 21)
                        }
                        if status == COMPRESSION_STATUS_END {
                            finished = true
                            break
                        }
                        if stream.src_size == 0 {
                            if remaining == 0 && chunk.isEmpty { finished = true }
                            break
                        }
                    }
                }
            }
            return true
        } catch {
            try? fm.removeItem(at: destFileURL)
            return false
        }
    }

    func startExtractSelected(jobId: String, optionsJSON: String) -> Bool {
        guard let data = optionsJSON.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawArchive = dict["archivePath"] as? String,
              let rawEntries = dict["entryPaths"] as? [String],
              !rawEntries.isEmpty else {
            return false
        }

        let stdPath = URL(fileURLWithPath: rawArchive).standardizedFileURL.path
        guard FileManager.default.fileExists(atPath: stdPath) else { return false }

        let password = dict["password"] as? String ?? ""
        let toDesktop = dict["toDesktop"] as? Bool ?? false
        let cleanEntries = rawEntries
            .map { $0.replacingOccurrences(of: "\\", with: "/").trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
            .filter { !$0.isEmpty && !$0.split(separator: "/").contains("..") }
        guard !cleanEntries.isEmpty else { return false }

        let state = JobState()
        state.stage = "正在准备提取所选的 \(cleanEntries.count) 项…"
        lock.lock()
        jobs[jobId] = state
        lock.unlock()

        workQueue.async { [weak self] in
            self?.runExtractSelectedJob(jobId: jobId, archivePath: stdPath, password: password, entryPaths: cleanEntries, toDesktop: toDesktop)
        }
        return true
    }

    private func runExtractSelectedJob(jobId: String, archivePath: String, password: String, entryPaths: [String], toDesktop: Bool) {
        let vol = detectVolumeGroup(for: archivePath)
        if vol.isVolumeSet && !vol.missingMessage.isEmpty {
            failJob(jobId, message: vol.missingMessage, code: "missingVolume")
            return
        }
        let effectivePath = vol.isVolumeSet ? vol.firstVolumePath : archivePath
        let archiveURL = URL(fileURLWithPath: effectivePath)
        let targetParentDir: URL = toDesktop
            ? (FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first ?? archiveURL.deletingLastPathComponent())
            : FileConversionEngine.resolveWritableOutputDirectory(near: archiveURL)
        let baseName = (vol.isVolumeSet ? vol.baseArchiveName : stripArchiveBaseName(archiveURL.lastPathComponent)) + "_已选"
        let lower = archiveURL.lastPathComponent.lowercased()
        let fm = FileManager.default

        let stageDir = targetParentDir.appendingPathComponent(".lingyu_sel_\(UUID().uuidString.prefix(8))", isDirectory: true)
        addTempCleanup(jobId, path: stageDir.path)
        do {
            try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)
        } catch {
            failJob(jobId, message: "无法创建临时提取目录：\(error.localizedDescription)")
            return
        }

        // L1 Fast Path: ZIP native selective extraction
        if lower.hasSuffix(".zip") && !vol.isVolumeSet,
           let parsed = inspectZipArchive(atPath: effectivePath),
           !parsed.isEncrypted && !parsed.needs7zz {
            let selectedSet = Set(entryPaths)
            let matched = parsed.entries.filter { entry in
                let norm = entry.decodedName.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                if norm.isEmpty || Self.isIgnoredExtractedPath(entry.decodedName) { return false }
                if selectedSet.contains(norm) { return true }
                return entryPaths.contains { prefix in norm.hasPrefix(prefix + "/") }
            }
            guard !matched.isEmpty else {
                failJob(jobId, message: "未在压缩包中找到所选条目")
                return
            }
            let filteredParsed = ZipInspectResult(
                entries: matched,
                isEncrypted: false,
                needs7zz: false,
                hasLegacyEncoding: parsed.hasLegacyEncoding
            )
            // Reuse native ZIP extractor directly into targetParentDir
            cleanupPaths([stageDir.path])
            clearTempCleanupList(jobId)
            runNativeZipExtract(jobId: jobId, archiveURL: archiveURL, targetParentDir: targetParentDir, baseName: baseName, parsed: filteredParsed)
            return
        }

        // L1 TAR selective extraction
        if isTarFamilyPath(lower) && !vol.isVolumeSet {
            updateJob(jobId, progress: 0.25, stage: "正在提取所选 TAR 条目…")
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            proc.arguments = ["-xf", effectivePath, "-C", stageDir.path] + entryPaths
            let errPipe = Pipe()
            proc.standardOutput = Pipe()
            proc.standardError = errPipe
            setActiveProcess(jobId, proc)
            do {
                try proc.run()
                proc.waitUntilExit()
            } catch {
                setActiveProcess(jobId, nil)
                failJob(jobId, message: "启动 tar 失败：\(error.localizedDescription)")
                return
            }
            setActiveProcess(jobId, nil)
            if isCancelled(jobId) { return }
            guard proc.terminationStatus == 0 else {
                let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                failJob(jobId, message: "提取失败：\(err.prefix(100))")
                return
            }
            do {
                let finalURL = try finalizeAntiBombExtraction(stageDir: stageDir, targetParentDir: targetParentDir, baseName: baseName)
                clearTempCleanupList(jobId)
                completeJob(jobId, outputPath: finalURL.path, outputPaths: [finalURL.path], outputBytes: Self.computeDirectorySize(atPath: finalURL.path, limitFiles: 8000), itemCount: entryPaths.count, stage: "已提取所选 \(entryPaths.count) 项")
            } catch {
                failJob(jobId, message: "整理输出失败：\(error.localizedDescription)")
            }
            return
        }

        // L2 7zz selective extraction (write list file to avoid arg-length overflow)
        guard let bin7zz = find7zz() else {
            failJob(jobId, message: "提取此归档需要 7-Zip 完整引擎", code: "needs7zz")
            return
        }

        let listFile = stageDir.deletingLastPathComponent().appendingPathComponent(".lingyu_list_\(UUID().uuidString.prefix(6)).txt")
        addTempCleanup(jobId, path: listFile.path)
        do {
            let listBody = entryPaths.joined(separator: "\n")
            try listBody.write(to: listFile, atomically: true, encoding: .utf8)
        } catch {
            failJob(jobId, message: "写入提取清单失败：\(error.localizedDescription)")
            return
        }

        let args = ["x", "-y", "-bsp1", "-p\(password)", "-o\(stageDir.path)", effectivePath, "@\(listFile.path)"]
        let res = run7zzStreaming(jobId: jobId, executable: bin7zz, arguments: args, actionLabel: "正在提取所选项")
        try? fm.removeItem(at: listFile)
        if isCancelled(jobId) { return }

        guard res.exitCode == 0 else {
            let combined = res.stderr + "\n" + res.stdout
            if combined.localizedCaseInsensitiveContains("Wrong password") || combined.localizedCaseInsensitiveContains("encrypted") {
                failJob(jobId, message: "密码错误，请重新输入", code: "needsPassword")
                return
            }
            failJob(jobId, message: "提取所选项失败：\(res.stderr.prefix(110))")
            return
        }

        do {
            let finalURL = try finalizeAntiBombExtraction(stageDir: stageDir, targetParentDir: targetParentDir, baseName: baseName)
            clearTempCleanupList(jobId)
            completeJob(
                jobId,
                outputPath: finalURL.path,
                outputPaths: [finalURL.path],
                outputBytes: Self.computeDirectorySize(atPath: finalURL.path, limitFiles: 8000),
                itemCount: entryPaths.count,
                stage: "已提取所选 \(entryPaths.count) 项"
            )
        } catch {
            failJob(jobId, message: "保存提取结果失败：\(error.localizedDescription)")
        }
    }

    // MARK: - Sandbox Drag-Out Staging (Hardlink -> Fallback Copy)

    func prepareDragPath(sourcePath: String, destDir: String) -> String? {
        let src = URL(fileURLWithPath: sourcePath).standardizedFileURL
        let dstBase = URL(fileURLWithPath: destDir, isDirectory: true).standardizedFileURL
        let fm = FileManager.default
        guard fm.fileExists(atPath: src.path) else { return nil }

        let dragDir = dstBase.appendingPathComponent("LingYuArchiveDrag", isDirectory: true)
        do {
            try fm.createDirectory(at: dragDir, withIntermediateDirectories: true)
            // Keep drag cache tidy (remove older staged entries > 10 minutes old)
            if let existing = try? fm.contentsOfDirectory(at: dragDir, includingPropertiesForKeys: [.contentModificationDateKey]) {
                let cutoff = Date().addingTimeInterval(-600)
                for item in existing {
                    if let mod = (try? item.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate, mod < cutoff {
                        try? fm.removeItem(at: item)
                    }
                }
            }
            let sessionDir = dragDir.appendingPathComponent(UUID().uuidString.prefix(8).description, isDirectory: true)
            try fm.createDirectory(at: sessionDir, withIntermediateDirectories: true)
            let target = sessionDir.appendingPathComponent(src.lastPathComponent)
            var isDir: ObjCBool = false
            fm.fileExists(atPath: src.path, isDirectory: &isDir)
            if !isDir.boolValue {
                do {
                    try fm.linkItem(at: src, to: target)
                    return target.path
                } catch {
                    try fm.copyItem(at: src, to: target)
                    return target.path
                }
            } else {
                try fm.copyItem(at: src, to: target)
                return target.path
            }
        } catch {
            return nil
        }
    }

    // MARK: - Internal State Mutators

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

    private func addTempCleanup(_ jobId: String, path: String) {
        lock.lock()
        jobs[jobId]?.tempCleanupPaths.append(path)
        lock.unlock()
    }

    private func clearTempCleanupList(_ jobId: String) {
        lock.lock()
        jobs[jobId]?.tempCleanupPaths.removeAll()
        lock.unlock()
    }

    private func setActiveProcess(_ jobId: String, _ proc: Process?) {
        lock.lock()
        jobs[jobId]?.activeProcess = proc
        lock.unlock()
    }

    private func completeJob(
        _ jobId: String,
        outputPath: String,
        outputPaths: [String]? = nil,
        inputBytes: Int64 = 0,
        outputBytes: Int64 = 0,
        itemCount: Int = 0,
        stage: String = "处理完成"
    ) {
        lock.lock()
        defer { lock.unlock() }
        guard let job = jobs[jobId], !job.isCancelled else { return }
        job.status = "completed"
        job.progress = 1.0
        job.stage = stage
        job.outputPath = outputPath
        job.outputPaths = outputPaths ?? [outputPath]
        job.inputBytes = inputBytes
        job.outputBytes = outputBytes
        job.itemCount = itemCount
        job.activeProcess = nil
        job.activeSessionTask = nil
        job.tempCleanupPaths.removeAll()
    }

    private func failJob(_ jobId: String, message: String, code: String = "") {
        var cleanups: [String] = []
        lock.lock()
        if let job = jobs[jobId], !job.isCancelled {
            job.status = "failed"
            job.error = message
            job.errorCode = code
            job.stage = "操作未完成"
            job.activeProcess = nil
            job.activeSessionTask = nil
            cleanups = job.tempCleanupPaths
            job.tempCleanupPaths.removeAll()
        }
        lock.unlock()
        cleanupPaths(cleanups)
    }

    private func cleanupPaths(_ paths: [String]) {
        let fm = FileManager.default
        for p in paths where !p.isEmpty {
            try? fm.removeItem(atPath: p)
        }
    }

    // MARK: - L2 Official 7zz One-Click Installer

    private func runInstall7zz(jobId: String) {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("lingyu_7zz_\(UUID().uuidString)", isDirectory: true)
        addTempCleanup(jobId, path: tempDir.path)

        do {
            try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: managedToolsDir, withIntermediateDirectories: true)
        } catch {
            failJob(jobId, message: "创建工具目录失败：\(error.localizedDescription)")
            return
        }

        let archiveFile = tempDir.appendingPathComponent("7z-mac.tar.xz")
        let sources: [(url: String, expectedSHA256: String?, label: String)] = [
            (Self.primary7zzURL, Self.primary7zzSHA256, "7-Zip 26.06 官方源"),
            (Self.fallback7zzURL, nil, "7-zip.org 备用源")
        ]

        var downloaded = false
        var lastError = "网络连接失败"

        for src in sources {
            if isCancelled(jobId) { return }
            updateJob(jobId, progress: 0.06, stage: "正在从 \(src.label) 下载 7-Zip…")
            let result = downloadFileSync(jobId: jobId, urlString: src.url, destination: archiveFile)
            if isCancelled(jobId) { return }
            if result.ok {
                if let expected = src.expectedSHA256 {
                    updateJob(jobId, progress: 0.78, stage: "正在校验 SHA-256 完整性…")
                    let actual = sha256Hex(of: archiveFile)
                    if actual.lowercased() != expected.lowercased() {
                        lastError = "安装包校验不匹配，已拦截安装"
                        try? fm.removeItem(at: archiveFile)
                        continue
                    }
                }
                downloaded = true
                break
            } else {
                lastError = result.error
            }
        }

        guard downloaded else {
            failJob(jobId, message: "下载 7-Zip 失败：\(lastError)")
            return
        }

        updateJob(jobId, progress: 0.84, stage: "正在提取 7zz 引擎…")
        let extractDir = tempDir.appendingPathComponent("out", isDirectory: true)
        try? fm.createDirectory(at: extractDir, withIntermediateDirectories: true)

        let tarProc = Process()
        tarProc.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tarProc.arguments = ["-xJf", archiveFile.path, "-C", extractDir.path, "7zz"]
        tarProc.standardOutput = Pipe()
        tarProc.standardError = Pipe()
        setActiveProcess(jobId, tarProc)
        do {
            try tarProc.run()
            tarProc.waitUntilExit()
        } catch {
            failJob(jobId, message: "解压 7zz 失败：\(error.localizedDescription)")
            return
        }
        setActiveProcess(jobId, nil)
        if isCancelled(jobId) { return }

        let extractedBin = extractDir.appendingPathComponent("7zz")
        guard tarProc.terminationStatus == 0, fm.fileExists(atPath: extractedBin.path) else {
            failJob(jobId, message: "安装包中未找到 7zz 可执行文件")
            return
        }

        updateJob(jobId, progress: 0.92, stage: "正在配置执行权限与验证…")
        let finalDest = URL(fileURLWithPath: managed7zzPath)
        let stagingDest = managedToolsDir.appendingPathComponent("7zz.new.\(UUID().uuidString.prefix(6))")
        do {
            try fm.copyItem(at: extractedBin, to: stagingDest)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stagingDest.path)
            // Clear quarantine xattr if present so macOS Gatekeeper never blocks execution
            let xattr = Process()
            xattr.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
            xattr.arguments = ["-d", "com.apple.quarantine", stagingDest.path]
            xattr.standardOutput = Pipe()
            xattr.standardError = Pipe()
            try? xattr.run()
            xattr.waitUntilExit()

            if fm.fileExists(atPath: finalDest.path) {
                try fm.removeItem(at: finalDest)
            }
            try fm.moveItem(at: stagingDest, to: finalDest)
        } catch {
            try? fm.removeItem(at: stagingDest)
            failJob(jobId, message: "安装 7zz 失败：\(error.localizedDescription)")
            return
        }

        // Verify executable actually launches cleanly
        let ver = read7zzVersion(finalDest.path)
        cleanupPaths([tempDir.path])
        guard !ver.isEmpty else {
            try? fm.removeItem(at: finalDest)
            failJob(jobId, message: "7zz 引擎试运行失败，请检查系统架构或手动通过 Homebrew 安装")
            return
        }

        completeJob(jobId, outputPath: finalDest.path, stage: "7-Zip 完整引擎已就绪")
    }

    private func downloadFileSync(jobId: String, urlString: String, destination: URL) -> (ok: Bool, error: String) {
        guard let url = URL(string: urlString) else { return (false, "无效链接") }
        let fm = FileManager.default
        try? fm.removeItem(at: destination)

        final class DownloadBridge: NSObject, URLSessionDownloadDelegate {
            let jobId: String
            weak var engine: ArchiveEngine?
            let destination: URL
            let sem = DispatchSemaphore(value: 0)
            var ok = false
            var errorMsg = ""

            init(jobId: String, engine: ArchiveEngine, destination: URL) {
                self.jobId = jobId
                self.engine = engine
                self.destination = destination
            }

            func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
                if totalBytesExpectedToWrite > 0 {
                    let frac = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
                    let p = 0.06 + min(1.0, max(0.0, frac)) * 0.70
                    engine?.updateJob(jobId, progress: p, stage: "正在下载 7-Zip… \(Int(round(frac * 100)))%")
                }
            }

            func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
                if let resp = downloadTask.response as? HTTPURLResponse, !(200...299).contains(resp.statusCode) {
                    errorMsg = "HTTP \(resp.statusCode)"
                    return
                }
                do {
                    try? FileManager.default.removeItem(at: destination)
                    try FileManager.default.moveItem(at: location, to: destination)
                    ok = true
                } catch {
                    errorMsg = error.localizedDescription
                }
            }

            func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
                if let error {
                    ok = false
                    errorMsg = error.localizedDescription
                }
                sem.signal()
            }
        }

        let bridge = DownloadBridge(jobId: jobId, engine: self, destination: destination)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 120
        let session = URLSession(configuration: config, delegate: bridge, delegateQueue: nil)
        var req = URLRequest(url: url)
        req.setValue("LingYu/4.4", forHTTPHeaderField: "User-Agent")
        let task = session.downloadTask(with: req)

        lock.lock()
        jobs[jobId]?.activeSessionTask = task
        lock.unlock()

        task.resume()
        bridge.sem.wait()
        session.invalidateAndCancel()

        lock.lock()
        jobs[jobId]?.activeSessionTask = nil
        lock.unlock()

        return (bridge.ok, bridge.errorMsg)
    }

    private func sha256Hex(of fileURL: URL) -> String {
        guard let data = try? Data(contentsOf: fileURL) else { return "" }
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Compress Dispatch

    private func runCompressJob(
        jobId: String,
        inputPaths: [String],
        format: String,
        password: String,
        encryptNames: Bool,
        splitMB: Int,
        cleanMac: Bool,
        explicitOutputDir: String
    ) {
        let firstURL = URL(fileURLWithPath: inputPaths[0])
        let outDir: URL = {
            if !explicitOutputDir.isEmpty {
                return URL(fileURLWithPath: explicitOutputDir, isDirectory: true)
            }
            return FileConversionEngine.resolveWritableOutputDirectory(near: firstURL)
        }()

        let baseName: String = {
            if inputPaths.count == 1 {
                var isDir: ObjCBool = false
                FileManager.default.fileExists(atPath: inputPaths[0], isDirectory: &isDir)
                if isDir.boolValue {
                    return firstURL.lastPathComponent
                }
                let stem = firstURL.deletingPathExtension().lastPathComponent
                return stem.isEmpty ? firstURL.lastPathComponent : stem
            }
            let stem = firstURL.deletingPathExtension().lastPathComponent
            let label = stem.isEmpty ? firstURL.lastPathComponent : stem
            return "\(label) 等\(inputPaths.count)项"
        }()

        let totalInputBytes = computeTotalSize(paths: inputPaths)
        let wantsEncryption = !password.isEmpty
        let wantsSplit = splitMB > 0

        // L1 Fast Path: Standard ZIP (<3.8GB, no encryption, no split)
        if format == "zip" && !wantsEncryption && !wantsSplit && totalInputBytes < 3_800_000_000 {
            runNativeZipCompress(
                jobId: jobId,
                inputPaths: inputPaths,
                outputDir: outDir,
                baseName: baseName,
                cleanMac: cleanMac
            )
            return
        }

        // L1 Fast Path: TAR.GZ (no encryption, no split)
        if format == "tar.gz" && !wantsEncryption && !wantsSplit {
            runTarGzCompress(
                jobId: jobId,
                inputPaths: inputPaths,
                outputDir: outDir,
                baseName: baseName,
                cleanMac: cleanMac,
                totalInputBytes: totalInputBytes
            )
            return
        }

        // L2 Path: 7zz (7z / encrypted ZIP / split volumes / large >3.8GB ZIP)
        guard let bin7zz = find7zz() else {
            let reason = wantsEncryption ? "密码加密压缩" : (wantsSplit ? "分卷压缩" : "\(format.uppercased()) 格式压缩")
            failJob(jobId, message: "\(reason)需要 7-Zip 完整引擎，点击下方「一键配置 7-Zip」即可自动安装", code: "needs7zz")
            return
        }

        run7zzCompress(
            jobId: jobId,
            bin7zz: bin7zz,
            inputPaths: inputPaths,
            outputDir: outDir,
            baseName: baseName,
            format: format,
            password: password,
            encryptNames: encryptNames,
            splitMB: splitMB,
            cleanMac: cleanMac,
            totalInputBytes: totalInputBytes
        )
    }

    // MARK: - L1 Pure Swift Streaming ZIP Compressor

    private struct ZipSourceItem {
        let sourceURL: URL
        let archiveRelativePath: String
        let isDirectory: Bool
        let fileSize: Int64
        let posixPermissions: UInt16
        let modDate: Date
    }

    private func runNativeZipCompress(
        jobId: String,
        inputPaths: [String],
        outputDir: URL,
        baseName: String,
        cleanMac: Bool
    ) {
        updateJob(jobId, progress: 0.02, stage: "正在收集文件清单…")
        let items = collectFilesForZip(inputPaths: inputPaths, cleanMac: cleanMac)
        if isCancelled(jobId) { return }

        guard !items.isEmpty else {
            failJob(jobId, message: "没有可压缩的有效文件（可能全部为系统隐藏文件）")
            return
        }

        let totalBytes = max(1, items.reduce(Int64(0)) { $0 + $1.fileSize })
        let finalURL = Self.uniqueDestinationURL(in: outputDir, baseName: baseName, ext: "zip")
        let tempURL = outputDir.appendingPathComponent(".\(finalURL.lastPathComponent).lingyu.tmp")
        addTempCleanup(jobId, path: tempURL.path)

        let fm = FileManager.default
        try? fm.removeItem(at: tempURL)
        guard fm.createFile(atPath: tempURL.path, contents: nil),
              let outHandle = try? FileHandle(forWritingTo: tempURL) else {
            failJob(jobId, message: "无法在目标目录创建输出文件，请检查写入权限")
            return
        }

        var centralRecords: [Data] = []
        var offset: UInt64 = 0
        var processedBytes: Int64 = 0
        var lastReportTime = CFAbsoluteTimeGetCurrent()
        var fileCount = 0

        do {
            for (idx, item) in items.enumerated() {
                if isCancelled(jobId) {
                    try? outHandle.close()
                    cleanupPaths([tempURL.path])
                    return
                }

                let relName = item.isDirectory
                    ? (item.archiveRelativePath.hasSuffix("/") ? item.archiveRelativePath : item.archiveRelativePath + "/")
                    : item.archiveRelativePath
                let nameData = Data(relName.utf8)
                let (dosTime, dosDate) = Self.dosDateTime(from: item.modDate)
                let localHeaderOffset = UInt32(offset)

                if item.isDirectory {
                    let localHeader = Self.makeZipLocalHeader(
                        nameData: nameData,
                        method: 0,
                        dosTime: dosTime,
                        dosDate: dosDate,
                        crc32: 0,
                        compSize: 0,
                        uncompSize: 0
                    )
                    try outHandle.write(contentsOf: localHeader)
                    offset += UInt64(localHeader.count)

                    let extAttr = (UInt32(0o040000 | (item.posixPermissions & 0o777)) << 16) | 0x10
                    centralRecords.append(Self.makeZipCentralHeader(
                        nameData: nameData,
                        method: 0,
                        dosTime: dosTime,
                        dosDate: dosDate,
                        crc32: 0,
                        compSize: 0,
                        uncompSize: 0,
                        externalAttr: extAttr,
                        localHeaderOffset: localHeaderOffset
                    ))
                    continue
                }

                fileCount += 1
                let shouldStore = Self.isAlreadyCompressedExtension(item.sourceURL.pathExtension.lowercased()) || item.fileSize < 128

                // Write placeholder local header (30 + nameLen), stream payload, then patch sizes + CRC32
                let placeholder = Self.makeZipLocalHeader(
                    nameData: nameData,
                    method: shouldStore ? 0 : 8,
                    dosTime: dosTime,
                    dosDate: dosDate,
                    crc32: 0,
                    compSize: 0,
                    uncompSize: 0
                )
                try outHandle.write(contentsOf: placeholder)
                let payloadStartOffset = offset + UInt64(placeholder.count)

                let writeResult = try writeZipEntryPayload(
                    jobId: jobId,
                    sourceURL: item.sourceURL,
                    outHandle: outHandle,
                    storeOnly: shouldStore
                ) { chunkRead in
                    processedBytes += chunkRead
                    let now = CFAbsoluteTimeGetCurrent()
                    if now - lastReportTime >= 0.08 {
                        lastReportTime = now
                        let frac = min(0.98, Double(processedBytes) / Double(totalBytes))
                        self.updateJob(jobId, progress: frac, stage: "正在压缩 ZIP · 第 \(idx + 1)/\(items.count) 项")
                    }
                }

                if isCancelled(jobId) {
                    try? outHandle.close()
                    cleanupPaths([tempURL.path])
                    return
                }

                let endOffset = payloadStartOffset + UInt64(writeResult.compSize)
                // Patch local header with real CRC32 & sizes
                try outHandle.seek(toOffset: offset)
                let finalLocalHeader = Self.makeZipLocalHeader(
                    nameData: nameData,
                    method: writeResult.method,
                    dosTime: dosTime,
                    dosDate: dosDate,
                    crc32: writeResult.crc,
                    compSize: writeResult.compSize,
                    uncompSize: writeResult.uncompSize
                )
                try outHandle.write(contentsOf: finalLocalHeader)
                try outHandle.seek(toOffset: endOffset)
                offset = endOffset

                let extAttr = UInt32(0o100000 | (item.posixPermissions & 0o777)) << 16
                centralRecords.append(Self.makeZipCentralHeader(
                    nameData: nameData,
                    method: writeResult.method,
                    dosTime: dosTime,
                    dosDate: dosDate,
                    crc32: writeResult.crc,
                    compSize: writeResult.compSize,
                    uncompSize: writeResult.uncompSize,
                    externalAttr: extAttr,
                    localHeaderOffset: localHeaderOffset
                ))
            }

            let centralDirOffset = UInt32(offset)
            var centralDirSize: UInt32 = 0
            for rec in centralRecords {
                try outHandle.write(contentsOf: rec)
                centralDirSize += UInt32(rec.count)
            }

            let eocd = Self.makeZipEOCD(
                entryCount: UInt16(min(centralRecords.count, Int(UInt16.max))),
                centralDirSize: centralDirSize,
                centralDirOffset: centralDirOffset
            )
            try outHandle.write(contentsOf: eocd)
            try outHandle.close()

            if isCancelled(jobId) {
                cleanupPaths([tempURL.path])
                return
            }

            try fm.moveItem(at: tempURL, to: finalURL)
            clearTempCleanupList(jobId)

            let outSize = ((try? fm.attributesOfItem(atPath: finalURL.path))?[.size] as? NSNumber)?.int64Value ?? 0
            completeJob(
                jobId,
                outputPath: finalURL.path,
                outputPaths: [finalURL.path],
                inputBytes: totalBytes,
                outputBytes: outSize,
                itemCount: fileCount,
                stage: "ZIP 压缩完成"
            )
        } catch {
            try? outHandle.close()
            failJob(jobId, message: "ZIP 压缩失败：\(error.localizedDescription)")
        }
    }

    private func writeZipEntryPayload(
        jobId: String,
        sourceURL: URL,
        outHandle: FileHandle,
        storeOnly: Bool,
        onReadBytes: (Int64) -> Void
    ) throws -> (method: UInt16, crc: UInt32, compSize: UInt32, uncompSize: UInt32) {
        let inHandle = try FileHandle(forReadingFrom: sourceURL)
        defer { try? inHandle.close() }

        let chunkSize = 65536
        var crc: UInt32 = 0xFFFF_FFFF
        var uncompTotal: UInt64 = 0
        var compTotal: UInt64 = 0

        if storeOnly {
            while true {
                if isCancelled(jobId) { break }
                guard let chunk = try inHandle.read(upToCount: chunkSize), !chunk.isEmpty else { break }
                crc = Self.crc32Update(crc, data: chunk)
                try outHandle.write(contentsOf: chunk)
                uncompTotal += UInt64(chunk.count)
                compTotal += UInt64(chunk.count)
                onReadBytes(Int64(chunk.count))
            }
            return (0, crc ^ 0xFFFF_FFFF, UInt32(compTotal), UInt32(uncompTotal))
        }

        // Streaming raw deflate via Apple Compression framework (COMPRESSION_ZLIB = RFC 1951 raw deflate)
        var stream = compression_stream(dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!, dst_size: 0, src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!, src_size: 0, state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_ENCODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw NSError(domain: "ArchiveEngine", code: 1, userInfo: [NSLocalizedDescriptionKey: "初始化压缩流失败"])
        }
        defer { compression_stream_destroy(&stream) }

        let outBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { outBuf.deallocate() }

        var eof = false
        while !eof {
            if isCancelled(jobId) { break }
            let chunk = (try inHandle.read(upToCount: chunkSize)) ?? Data()
            if chunk.isEmpty {
                eof = true
            } else {
                crc = Self.crc32Update(crc, data: chunk)
                uncompTotal += UInt64(chunk.count)
                onReadBytes(Int64(chunk.count))
            }

            let flags = eof ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
            try chunk.withUnsafeBytes { rawBuf in
                let base = rawBuf.bindMemory(to: UInt8.self).baseAddress
                stream.src_ptr = base ?? UnsafePointer<UInt8>(outBuf)
                stream.src_size = chunk.count

                while true {
                    stream.dst_ptr = outBuf
                    stream.dst_size = chunkSize
                    let status = compression_stream_process(&stream, flags)
                    let produced = chunkSize - stream.dst_size
                    if produced > 0 {
                        let outData = Data(bytesNoCopy: outBuf, count: produced, deallocator: .none)
                        try outHandle.write(contentsOf: outData)
                        compTotal += UInt64(produced)
                    }
                    if status == COMPRESSION_STATUS_ERROR {
                        throw NSError(domain: "ArchiveEngine", code: 2, userInfo: [NSLocalizedDescriptionKey: "Deflate 压缩流出错"])
                    }
                    if status == COMPRESSION_STATUS_END { break }
                    if !eof && stream.src_size == 0 { break }
                }
            }
        }

        return (8, crc ^ 0xFFFF_FFFF, UInt32(compTotal), UInt32(uncompTotal))
    }

    private func collectFilesForZip(inputPaths: [String], cleanMac: Bool) -> [ZipSourceItem] {
        let fm = FileManager.default
        var results: [ZipSourceItem] = []
        var usedTopNames = Set<String>()

        for raw in inputPaths {
            let rootURL = URL(fileURLWithPath: raw).standardizedFileURL
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: rootURL.path, isDirectory: &isDir) else { continue }

            // Ensure unique top-level archive entry name when packing files from multiple directories
            var topName = rootURL.lastPathComponent
            if usedTopNames.contains(topName.lowercased()) {
                let stem = rootURL.deletingPathExtension().lastPathComponent
                let ext = rootURL.pathExtension
                var idx = 2
                while true {
                    let candidate = ext.isEmpty ? "\(stem) (\(idx))" : "\(stem) (\(idx)).\(ext)"
                    if !usedTopNames.contains(candidate.lowercased()) {
                        topName = candidate
                        break
                    }
                    idx += 1
                }
            }
            usedTopNames.insert(topName.lowercased())

            if !isDir.boolValue {
                if cleanMac && Self.isJunkName(rootURL.lastPathComponent) { continue }
                let attrs = (try? fm.attributesOfItem(atPath: rootURL.path)) ?? [:]
                let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                let perm = UInt16((attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0o644)
                let mod = (attrs[.modificationDate] as? Date) ?? Date()
                results.append(ZipSourceItem(sourceURL: rootURL, archiveRelativePath: topName, isDirectory: false, fileSize: size, posixPermissions: perm, modDate: mod))
                continue
            }

            // Directory: include directory entry + all non-junk descendants
            let dirAttrs = (try? fm.attributesOfItem(atPath: rootURL.path)) ?? [:]
            let dirPerm = UInt16((dirAttrs[.posixPermissions] as? NSNumber)?.intValue ?? 0o755)
            let dirMod = (dirAttrs[.modificationDate] as? Date) ?? Date()
            results.append(ZipSourceItem(sourceURL: rootURL, archiveRelativePath: topName, isDirectory: true, fileSize: 0, posixPermissions: dirPerm, modDate: dirMod))

            let basePathPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
            if let enumerator = fm.enumerator(
                at: rootURL,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey],
                options: []
            ) {
                for case let childURL as URL in enumerator {
                    let childName = childURL.lastPathComponent
                    if cleanMac && Self.isJunkName(childName) {
                        enumerator.skipDescendants()
                        continue
                    }
                    let vals = try? childURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
                    if vals?.isSymbolicLink == true { continue } // Skip symlinks to avoid cycles / broken links
                    let relSuffix = childURL.path.hasPrefix(basePathPrefix)
                        ? String(childURL.path.dropFirst(basePathPrefix.count))
                        : childName
                    let relPath = "\(topName)/\(relSuffix)"
                    let childIsDir = vals?.isDirectory ?? false
                    let attrs = (try? fm.attributesOfItem(atPath: childURL.path)) ?? [:]
                    let perm = UInt16((attrs[.posixPermissions] as? NSNumber)?.intValue ?? (childIsDir ? 0o755 : 0o644))
                    let size = childIsDir ? 0 : Int64(vals?.fileSize ?? 0)
                    let mod = vals?.contentModificationDate ?? Date()
                    results.append(ZipSourceItem(sourceURL: childURL, archiveRelativePath: relPath, isDirectory: childIsDir, fileSize: size, posixPermissions: perm, modDate: mod))
                }
            }
        }
        return results
    }

    // MARK: - L1 TAR.GZ Compressor (bsdtar)

    private func runTarGzCompress(
        jobId: String,
        inputPaths: [String],
        outputDir: URL,
        baseName: String,
        cleanMac: Bool,
        totalInputBytes: Int64
    ) {
        let finalURL = Self.uniqueDestinationURL(in: outputDir, baseName: baseName, ext: "tar.gz")
        let tempURL = outputDir.appendingPathComponent(".\(finalURL.lastPathComponent).lingyu.tmp")
        addTempCleanup(jobId, path: tempURL.path)

        var args: [String] = ["-czf", tempURL.path]
        if cleanMac {
            args.append(contentsOf: [
                "--exclude=.DS_Store",
                "--exclude=__MACOSX",
                "--exclude=._*",
                "--exclude=Thumbs.db",
                "--exclude=desktop.ini"
            ])
        }
        for p in inputPaths {
            let u = URL(fileURLWithPath: p)
            args.append(contentsOf: ["-C", u.deletingLastPathComponent().path, u.lastPathComponent])
        }

        updateJob(jobId, progress: 0.12, stage: "正在打包 TAR.GZ…")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        proc.arguments = args
        var env = ProcessInfo.processInfo.environment
        if cleanMac {
            env["COPYFILE_DISABLE"] = "1"
        }
        proc.environment = env
        let errPipe = Pipe()
        proc.standardOutput = Pipe()
        proc.standardError = errPipe
        setActiveProcess(jobId, proc)

        // Monitor temp file growth for rough progress feedback
        let timer = DispatchSource.makeTimerSource(queue: workQueue)
        timer.schedule(deadline: .now() + 0.15, repeating: 0.15)
        timer.setEventHandler { [weak self] in
            guard let self, !self.isCancelled(jobId) else { return }
            let cur = ((try? FileManager.default.attributesOfItem(atPath: tempURL.path))?[.size] as? NSNumber)?.int64Value ?? 0
            if totalInputBytes > 0 && cur > 0 {
                let est = min(0.94, max(0.12, Double(cur) / (Double(totalInputBytes) * 0.65)))
                self.updateJob(jobId, progress: est, stage: "正在打包 TAR.GZ… \(Int(round(est * 100)))%")
            }
        }
        timer.resume()

        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            timer.cancel()
            setActiveProcess(jobId, nil)
            failJob(jobId, message: "启动 tar 失败：\(error.localizedDescription)")
            return
        }
        timer.cancel()
        setActiveProcess(jobId, nil)
        if isCancelled(jobId) { return }

        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        guard proc.terminationStatus == 0, FileManager.default.fileExists(atPath: tempURL.path) else {
            let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "未知错误"
            failJob(jobId, message: "TAR.GZ 打包失败：\(errText.prefix(100))")
            return
        }

        do {
            try FileManager.default.moveItem(at: tempURL, to: finalURL)
            clearTempCleanupList(jobId)
            let outSize = ((try? FileManager.default.attributesOfItem(atPath: finalURL.path))?[.size] as? NSNumber)?.int64Value ?? 0
            completeJob(
                jobId,
                outputPath: finalURL.path,
                outputPaths: [finalURL.path],
                inputBytes: totalInputBytes,
                outputBytes: outSize,
                itemCount: inputPaths.count,
                stage: "TAR.GZ 打包完成"
            )
        } catch {
            failJob(jobId, message: "保存 TAR.GZ 失败：\(error.localizedDescription)")
        }
    }

    // MARK: - L2 7zz Compressor

    private func run7zzCompress(
        jobId: String,
        bin7zz: String,
        inputPaths: [String],
        outputDir: URL,
        baseName: String,
        format: String,
        password: String,
        encryptNames: Bool,
        splitMB: Int,
        cleanMac: Bool,
        totalInputBytes: Int64
    ) {
        let fm = FileManager.default
        let ext = format == "7z" ? "7z" : "zip"
        let isSplit = splitMB > 0

        let stageDir = outputDir.appendingPathComponent(".lingyu_pack_\(UUID().uuidString.prefix(8))", isDirectory: true)
        addTempCleanup(jobId, path: stageDir.path)

        do {
            try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)
        } catch {
            failJob(jobId, message: "无法创建临时打包目录：\(error.localizedDescription)")
            return
        }

        let targetArchiveBase = Self.uniqueArchiveBaseName(in: outputDir, baseName: baseName, ext: ext, isSplit: isSplit)
        let stagedArchivePath = stageDir.appendingPathComponent("\(targetArchiveBase).\(ext)").path

        var args: [String] = ["a", "-y", "-bsp1", "-mmt=on", "-t\(ext)"]
        if !password.isEmpty {
            args.append("-p\(password)")
            if ext == "7z" && encryptNames {
                args.append("-mhe=on")
            } else if ext == "zip" {
                args.append("-mem=AES256")
            }
        }
        if isSplit {
            args.append("-v\(splitMB)m")
        }
        if cleanMac {
            args.append(contentsOf: [
                "-xr!.DS_Store",
                "-xr!__MACOSX",
                "-xr!._*",
                "-xr!Thumbs.db",
                "-xr!desktop.ini"
            ])
        }
        args.append(stagedArchivePath)
        args.append(contentsOf: inputPaths)

        updateJob(jobId, progress: 0.04, stage: "正在压缩 \(ext.uppercased())…")
        let res = run7zzStreaming(jobId: jobId, executable: bin7zz, arguments: args, actionLabel: "正在压缩 \(ext.uppercased())")
        if isCancelled(jobId) { return }

        guard res.exitCode == 0 else {
            let msg = res.stderr.isEmpty ? "压缩失败（退出码 \(res.exitCode)）" : String(res.stderr.prefix(120))
            failJob(jobId, message: "7-Zip 压缩失败：\(msg)")
            return
        }

        // Move produced archive(s) out of hidden staging dir into outputDir
        guard let producedNames = try? fm.contentsOfDirectory(atPath: stageDir.path).sorted(), !producedNames.isEmpty else {
            failJob(jobId, message: "未检测到压缩产物")
            return
        }

        var finalPaths: [String] = []
        var totalOutBytes: Int64 = 0
        do {
            for name in producedNames {
                let src = stageDir.appendingPathComponent(name)
                let dst = outputDir.appendingPathComponent(name)
                if fm.fileExists(atPath: dst.path) {
                    try fm.removeItem(at: dst)
                }
                try fm.moveItem(at: src, to: dst)
                finalPaths.append(dst.path)
                totalOutBytes += ((try? fm.attributesOfItem(atPath: dst.path))?[.size] as? NSNumber)?.int64Value ?? 0
            }
            try? fm.removeItem(at: stageDir)
            clearTempCleanupList(jobId)
        } catch {
            failJob(jobId, message: "移动压缩产物失败：\(error.localizedDescription)")
            return
        }

        let primaryOut = finalPaths[0]
        let label = finalPaths.count > 1 ? "\(ext.uppercased()) 分卷完成（共 \(finalPaths.count) 卷）" : "\(ext.uppercased()) 压缩完成"
        completeJob(
            jobId,
            outputPath: primaryOut,
            outputPaths: finalPaths,
            inputBytes: totalInputBytes,
            outputBytes: totalOutBytes,
            itemCount: inputPaths.count,
            stage: label
        )
    }

    // MARK: - Extract Dispatch

    private func runExtractJob(jobId: String, archivePath: String, password: String, toDesktop: Bool) {
        let vol = detectVolumeGroup(for: archivePath)
        if vol.isVolumeSet && !vol.missingMessage.isEmpty {
            failJob(jobId, message: vol.missingMessage, code: "missingVolume")
            return
        }

        let effectivePath = vol.isVolumeSet ? vol.firstVolumePath : archivePath
        let archiveURL = URL(fileURLWithPath: effectivePath)
        let targetParentDir: URL = {
            if toDesktop {
                return FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
                    ?? archiveURL.deletingLastPathComponent()
            }
            return FileConversionEngine.resolveWritableOutputDirectory(near: archiveURL)
        }()

        let lower = archiveURL.lastPathComponent.lowercased()
        let baseName = vol.isVolumeSet ? vol.baseArchiveName : stripArchiveBaseName(archiveURL.lastPathComponent)

        // L1 Fast Path: Pure Swift ZIP with automatic GB18030 / Shift-JIS Chinese recovery
        if lower.hasSuffix(".zip") && !vol.isVolumeSet {
            if let info = inspectZipArchive(atPath: effectivePath), !info.isEncrypted && !info.needs7zz {
                runNativeZipExtract(
                    jobId: jobId,
                    archiveURL: archiveURL,
                    targetParentDir: targetParentDir,
                    baseName: baseName,
                    parsed: info
                )
                return
            }
        }

        // L1 Fast Path: TAR family via /usr/bin/bsdtar
        if isTarFamilyPath(lower) && !vol.isVolumeSet {
            runBsdtarExtract(
                jobId: jobId,
                archiveURL: archiveURL,
                targetParentDir: targetParentDir,
                baseName: baseName
            )
            return
        }

        // L2 Path: 7zz (RAR, 7z, encrypted ZIP, split volumes, ISO, DMG, CAB, ZSTD...)
        guard let bin7zz = find7zz() else {
            let tag = detectArchiveFormatTag(effectivePath)
            failJob(jobId, message: "解压 \(tag) 需要 7-Zip 完整引擎，点击下方「一键配置 7-Zip」即可自动安装", code: "needs7zz")
            return
        }

        run7zzExtract(
            jobId: jobId,
            bin7zz: bin7zz,
            archiveURL: archiveURL,
            targetParentDir: targetParentDir,
            baseName: baseName,
            password: password
        )
    }

    // MARK: - L1 Pure Swift ZIP Reader & Anti-Garbled Extractor

    private struct ZipEntryMeta {
        let rawNameData: Data
        let decodedName: String
        let flags: UInt16
        let method: UInt16
        let crc32: UInt32
        let compressedSize: UInt32
        let uncompressedSize: UInt32
        let localHeaderOffset: UInt32
        let externalAttributes: UInt32
        var isDirectory: Bool {
            decodedName.hasSuffix("/") || ((externalAttributes & 0x10) != 0 && uncompressedSize == 0)
        }
        var isEncrypted: Bool { (flags & 0x0001) != 0 }
        var isUTF8Flag: Bool { (flags & 0x0800) != 0 }
    }

    private struct ZipInspectResult {
        let entries: [ZipEntryMeta]
        let isEncrypted: Bool
        let needs7zz: Bool
        let hasLegacyEncoding: Bool
        var entryCount: Int { entries.filter { !$0.isDirectory }.count }
    }

    private func inspectZipArchive(atPath path: String) -> ZipInspectResult? {
        let url = URL(fileURLWithPath: path)
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let fileSize = (attrs[.size] as? NSNumber)?.int64Value,
              fileSize >= 22 else {
            return nil
        }

        let tailSize = Int(min(Int64(65557), fileSize))
        do {
            try handle.seek(toOffset: UInt64(fileSize - Int64(tailSize)))
            guard let tail = try handle.read(upToCount: tailSize), tail.count >= 22 else { return nil }

            // Find EOCD signature 0x06054b50 from back
            var eocdIdx: Int? = nil
            for i in stride(from: tail.count - 22, through: 0, by: -1) {
                if tail[i] == 0x50 && tail[i + 1] == 0x4B && tail[i + 2] == 0x05 && tail[i + 3] == 0x06 {
                    eocdIdx = i
                    break
                }
            }
            guard let idx = eocdIdx else { return nil }

            let totalEntries = Self.readUInt16LE(tail, idx + 10)
            let cdSize = Self.readUInt32LE(tail, idx + 12)
            let cdOffset = Self.readUInt32LE(tail, idx + 16)

            // ZIP64 archives delegate cleanly to 7zz
            if totalEntries == 0xFFFF || cdSize == 0xFFFF_FFFF || cdOffset == 0xFFFF_FFFF {
                return ZipInspectResult(entries: [], isEncrypted: false, needs7zz: true, hasLegacyEncoding: false)
            }
            guard Int64(cdOffset) + Int64(cdSize) <= fileSize else { return nil }

            try handle.seek(toOffset: UInt64(cdOffset))
            guard let cdData = try handle.read(upToCount: Int(cdSize)) else { return nil }

            struct RawCDRecord {
                let rawName: Data
                let flags: UInt16
                let method: UInt16
                let crc32: UInt32
                let compSize: UInt32
                let uncompSize: UInt32
                let localOffset: UInt32
                let extAttr: UInt32
            }

            var rawRecords: [RawCDRecord] = []
            var cursor = 0
            var anyEncrypted = false
            var anyUnsupportedMethod = false
            var nonUTF8Samples: [Data] = []

            while cursor + 46 <= cdData.count {
                guard cdData[cursor] == 0x50 && cdData[cursor + 1] == 0x4B && cdData[cursor + 2] == 0x01 && cdData[cursor + 3] == 0x02 else {
                    break
                }
                let flags = Self.readUInt16LE(cdData, cursor + 8)
                let method = Self.readUInt16LE(cdData, cursor + 10)
                let crc = Self.readUInt32LE(cdData, cursor + 16)
                let compSize = Self.readUInt32LE(cdData, cursor + 20)
                let uncompSize = Self.readUInt32LE(cdData, cursor + 24)
                let nameLen = Int(Self.readUInt16LE(cdData, cursor + 28))
                let extraLen = Int(Self.readUInt16LE(cdData, cursor + 30))
                let commentLen = Int(Self.readUInt16LE(cdData, cursor + 32))
                let extAttr = Self.readUInt32LE(cdData, cursor + 38)
                let localOffset = Self.readUInt32LE(cdData, cursor + 42)

                let nameStart = cursor + 46
                let nameEnd = nameStart + nameLen
                guard nameEnd <= cdData.count else { break }

                let rawName = cdData.subdata(in: nameStart..<nameEnd)
                if (flags & 0x0001) != 0 { anyEncrypted = true }
                if method != 0 && method != 8 { anyUnsupportedMethod = true }
                if compSize == 0xFFFF_FFFF || uncompSize == 0xFFFF_FFFF || localOffset == 0xFFFF_FFFF {
                    anyUnsupportedMethod = true
                }
                if (flags & 0x0800) == 0 && !Self.isValidUTF8(rawName) {
                    nonUTF8Samples.append(rawName)
                }

                rawRecords.append(RawCDRecord(
                    rawName: rawName, flags: flags, method: method, crc32: crc,
                    compSize: compSize, uncompSize: uncompSize, localOffset: localOffset, extAttr: extAttr
                ))
                cursor = nameEnd + extraLen + commentLen
            }

            let legacyEncoding = Self.detectLegacyStringEncoding(samples: nonUTF8Samples)
            let hasLegacy = !nonUTF8Samples.isEmpty

            var entries: [ZipEntryMeta] = []
            entries.reserveCapacity(rawRecords.count)
            for rec in rawRecords {
                let decoded: String
                if (rec.flags & 0x0800) != 0 || Self.isValidUTF8(rec.rawName) {
                    decoded = String(data: rec.rawName, encoding: .utf8) ?? String(decoding: rec.rawName, as: UTF8.self)
                } else if let enc = legacyEncoding, let s = String(data: rec.rawName, encoding: enc) {
                    decoded = s
                } else {
                    decoded = String(data: rec.rawName, encoding: .isoLatin1) ?? String(decoding: rec.rawName, as: UTF8.self)
                }
                let normalized = decoded.replacingOccurrences(of: "\\", with: "/")
                entries.append(ZipEntryMeta(
                    rawNameData: rec.rawName,
                    decodedName: normalized,
                    flags: rec.flags,
                    method: rec.method,
                    crc32: rec.crc32,
                    compressedSize: rec.compSize,
                    uncompressedSize: rec.uncompSize,
                    localHeaderOffset: rec.localOffset,
                    externalAttributes: rec.extAttr
                ))
            }

            return ZipInspectResult(
                entries: entries,
                isEncrypted: anyEncrypted,
                needs7zz: anyUnsupportedMethod,
                hasLegacyEncoding: hasLegacy
            )
        } catch {
            return nil
        }
    }

    private func runNativeZipExtract(
        jobId: String,
        archiveURL: URL,
        targetParentDir: URL,
        baseName: String,
        parsed: ZipInspectResult
    ) {
        let fm = FileManager.default
        let stageDir = targetParentDir.appendingPathComponent(".lingyu_unzip_\(UUID().uuidString.prefix(8))", isDirectory: true)
        addTempCleanup(jobId, path: stageDir.path)

        do {
            try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)
        } catch {
            failJob(jobId, message: "无法创建解压临时目录：\(error.localizedDescription)")
            return
        }

        // Security check: Zip Slip validation on all entries before writing anything
        let stagePrefix = stageDir.standardizedFileURL.path + "/"
        let activeEntries = parsed.entries.filter { entry in
            !Self.isIgnoredExtractedPath(entry.decodedName)
        }

        for entry in activeEntries {
            let trimmed = entry.decodedName.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if trimmed.isEmpty { continue }
            let dest = stageDir.appendingPathComponent(trimmed).standardizedFileURL
            if !dest.path.hasPrefix(stagePrefix) {
                failJob(jobId, message: "检测到不安全的路径穿越条目（Zip Slip），已拦截解压")
                return
            }
        }

        guard let inHandle = try? FileHandle(forReadingFrom: archiveURL) else {
            failJob(jobId, message: "无法读取压缩包文件")
            return
        }
        defer { try? inHandle.close() }

        let totalBytes = max(1, activeEntries.reduce(Int64(0)) { $0 + Int64($1.uncompressedSize) })
        var writtenTotal: Int64 = 0
        var lastReportTime = CFAbsoluteTimeGetCurrent()
        var extractedFiles = 0

        let statusPrefix = parsed.hasLegacyEncoding ? "已自动修正中文编码 · 正在解压" : "正在解压 ZIP"
        updateJob(jobId, progress: 0.03, stage: "\(statusPrefix)…")

        do {
            for (idx, entry) in activeEntries.enumerated() {
                if isCancelled(jobId) {
                    cleanupPaths([stageDir.path])
                    return
                }
                let trimmed = entry.decodedName.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                if trimmed.isEmpty { continue }
                let destURL = stageDir.appendingPathComponent(trimmed).standardizedFileURL

                if entry.isDirectory {
                    try fm.createDirectory(at: destURL, withIntermediateDirectories: true)
                    continue
                }

                try fm.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)

                // Read Local File Header to locate exact payload offset
                try inHandle.seek(toOffset: UInt64(entry.localHeaderOffset))
                guard let lh = try inHandle.read(upToCount: 30), lh.count == 30,
                      lh[0] == 0x50 && lh[1] == 0x4B && lh[2] == 0x03 && lh[3] == 0x04 else {
                    throw NSError(domain: "ArchiveEngine", code: 10, userInfo: [NSLocalizedDescriptionKey: "ZIP 条目头损坏"])
                }
                let lhNameLen = UInt64(Self.readUInt16LE(lh, 26))
                let lhExtraLen = UInt64(Self.readUInt16LE(lh, 28))
                let payloadOffset = UInt64(entry.localHeaderOffset) + 30 + lhNameLen + lhExtraLen
                try inHandle.seek(toOffset: payloadOffset)

                guard fm.createFile(atPath: destURL.path, contents: nil),
                      let outHandle = try? FileHandle(forWritingTo: destURL) else {
                    throw NSError(domain: "ArchiveEngine", code: 11, userInfo: [NSLocalizedDescriptionKey: "无法写出文件 \(destURL.lastPathComponent)"])
                }

                do {
                    try extractZipEntryPayload(
                        jobId: jobId,
                        inHandle: inHandle,
                        outHandle: outHandle,
                        method: entry.method,
                        compressedSize: UInt64(entry.compressedSize)
                    ) { chunkOut in
                        writtenTotal += chunkOut
                        let now = CFAbsoluteTimeGetCurrent()
                        if now - lastReportTime >= 0.08 {
                            lastReportTime = now
                            let frac = min(0.96, Double(writtenTotal) / Double(totalBytes))
                            self.updateJob(jobId, progress: frac, stage: "\(statusPrefix) · 第 \(idx + 1)/\(activeEntries.count) 项")
                        }
                    }
                    try outHandle.close()
                } catch {
                    try? outHandle.close()
                    throw error
                }

                // Restore executable bit if present in POSIX external attributes
                let unixMode = (entry.externalAttributes >> 16) & 0o777
                if unixMode != 0 {
                    try? fm.setAttributes([.posixPermissions: Int(unixMode)], ofItemAtPath: destURL.path)
                }
                extractedFiles += 1
            }

            if isCancelled(jobId) {
                cleanupPaths([stageDir.path])
                return
            }

            updateJob(jobId, progress: 0.98, stage: "正在整理输出目录…")
            let finalURL = try finalizeAntiBombExtraction(stageDir: stageDir, targetParentDir: targetParentDir, baseName: baseName)
            clearTempCleanupList(jobId)

            let archiveBytes = ((try? fm.attributesOfItem(atPath: archiveURL.path))?[.size] as? NSNumber)?.int64Value ?? 0
            completeJob(
                jobId,
                outputPath: finalURL.path,
                outputPaths: [finalURL.path],
                inputBytes: archiveBytes,
                outputBytes: writtenTotal,
                itemCount: max(1, extractedFiles),
                stage: parsed.hasLegacyEncoding ? "解压完成（已自动修复中文编码）" : "ZIP 解压完成"
            )
        } catch {
            failJob(jobId, message: "ZIP 解压失败：\(error.localizedDescription)")
        }
    }

    private func extractZipEntryPayload(
        jobId: String,
        inHandle: FileHandle,
        outHandle: FileHandle,
        method: UInt16,
        compressedSize: UInt64,
        onWrittenBytes: (Int64) -> Void
    ) throws {
        let chunkSize = 65536
        var remaining = compressedSize

        if method == 0 {
            while remaining > 0 {
                if isCancelled(jobId) { return }
                let toRead = Int(min(UInt64(chunkSize), remaining))
                guard let chunk = try inHandle.read(upToCount: toRead), !chunk.isEmpty else { break }
                try outHandle.write(contentsOf: chunk)
                remaining -= UInt64(chunk.count)
                onWrittenBytes(Int64(chunk.count))
            }
            return
        }

        // Method 8: Streaming raw inflate via Apple Compression framework
        var stream = compression_stream(dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!, dst_size: 0, src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!, src_size: 0, state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw NSError(domain: "ArchiveEngine", code: 12, userInfo: [NSLocalizedDescriptionKey: "初始化解压流失败"])
        }
        defer { compression_stream_destroy(&stream) }

        let outBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { outBuf.deallocate() }

        var finished = false
        while !finished {
            if isCancelled(jobId) { return }
            let toRead = Int(min(UInt64(chunkSize), remaining))
            let chunk: Data
            if toRead > 0 {
                chunk = (try inHandle.read(upToCount: toRead)) ?? Data()
                remaining -= UInt64(chunk.count)
            } else {
                chunk = Data()
            }
            let flags = (remaining == 0 && chunk.isEmpty) ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0

            try chunk.withUnsafeBytes { rawBuf in
                let base = rawBuf.bindMemory(to: UInt8.self).baseAddress
                stream.src_ptr = base ?? UnsafePointer<UInt8>(outBuf)
                stream.src_size = chunk.count

                while true {
                    stream.dst_ptr = outBuf
                    stream.dst_size = chunkSize
                    let status = compression_stream_process(&stream, flags)
                    let produced = chunkSize - stream.dst_size
                    if produced > 0 {
                        let outData = Data(bytesNoCopy: outBuf, count: produced, deallocator: .none)
                        try outHandle.write(contentsOf: outData)
                        onWrittenBytes(Int64(produced))
                    }
                    if status == COMPRESSION_STATUS_ERROR {
                        throw NSError(domain: "ArchiveEngine", code: 13, userInfo: [NSLocalizedDescriptionKey: "ZIP 数据流解压失败"])
                    }
                    if status == COMPRESSION_STATUS_END {
                        finished = true
                        break
                    }
                    if stream.src_size == 0 {
                        if remaining == 0 && chunk.isEmpty { finished = true }
                        break
                    }
                }
            }
        }
    }

    // MARK: - L1 TAR Family Extractor (bsdtar)

    private func runBsdtarExtract(
        jobId: String,
        archiveURL: URL,
        targetParentDir: URL,
        baseName: String
    ) {
        updateJob(jobId, progress: 0.08, stage: "正在校验归档安全性…")

        // List entries first to block Zip Slip path traversal
        let listProc = Process()
        listProc.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        listProc.arguments = ["-tf", archiveURL.path]
        let listOut = Pipe()
        listProc.standardOutput = listOut
        listProc.standardError = Pipe()
        setActiveProcess(jobId, listProc)
        do {
            try listProc.run()
            listProc.waitUntilExit()
        } catch {
            setActiveProcess(jobId, nil)
            failJob(jobId, message: "读取归档清单失败：\(error.localizedDescription)")
            return
        }
        setActiveProcess(jobId, nil)
        if isCancelled(jobId) { return }

        let listText = String(data: listOut.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let entries = listText.split(separator: "\n").map(String.init)
        for line in entries {
            let norm = line.replacingOccurrences(of: "\\", with: "/")
            if norm.hasPrefix("/") || norm.split(separator: "/").contains("..") {
                failJob(jobId, message: "检测到不安全的路径穿越条目（Zip Slip），已拦截解压")
                return
            }
        }

        let fm = FileManager.default
        let stageDir = targetParentDir.appendingPathComponent(".lingyu_untar_\(UUID().uuidString.prefix(8))", isDirectory: true)
        addTempCleanup(jobId, path: stageDir.path)
        do {
            try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)
        } catch {
            failJob(jobId, message: "无法创建解压临时目录：\(error.localizedDescription)")
            return
        }

        updateJob(jobId, progress: 0.25, stage: "正在解压 TAR 归档…")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        proc.arguments = ["-xf", archiveURL.path, "-C", stageDir.path]
        let errPipe = Pipe()
        proc.standardOutput = Pipe()
        proc.standardError = errPipe
        setActiveProcess(jobId, proc)

        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            setActiveProcess(jobId, nil)
            failJob(jobId, message: "启动 tar 解压失败：\(error.localizedDescription)")
            return
        }
        setActiveProcess(jobId, nil)
        if isCancelled(jobId) { return }

        guard proc.terminationStatus == 0 else {
            let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            failJob(jobId, message: "TAR 解压失败：\(errText.prefix(100))")
            return
        }

        do {
            updateJob(jobId, progress: 0.96, stage: "正在整理输出目录…")
            let finalURL = try finalizeAntiBombExtraction(stageDir: stageDir, targetParentDir: targetParentDir, baseName: baseName)
            clearTempCleanupList(jobId)
            let inSize = ((try? fm.attributesOfItem(atPath: archiveURL.path))?[.size] as? NSNumber)?.int64Value ?? 0
            completeJob(
                jobId,
                outputPath: finalURL.path,
                outputPaths: [finalURL.path],
                inputBytes: inSize,
                outputBytes: Self.computeDirectorySize(atPath: finalURL.path, limitFiles: 8000),
                itemCount: max(1, entries.count),
                stage: "归档解压完成"
            )
        } catch {
            failJob(jobId, message: "保存解压结果失败：\(error.localizedDescription)")
        }
    }

    // MARK: - L2 7zz Extractor & Probe

    private func probeWith7zz(executable: String, archivePath: String) -> (isEncrypted: Bool, entryCount: Int) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = ["l", "-slt", "-y", "-p", archivePath]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            return (false, 0)
        }
        let outText = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let combined = outText + "\n" + errText

        var encrypted = combined.contains("Encrypted = +")
            || combined.localizedCaseInsensitiveContains("Wrong password")
            || combined.localizedCaseInsensitiveContains("Cannot open encrypted archive")

        var count = 0
        for line in outText.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("Path = ") { count += 1 }
            if trimmed == "Encrypted = +" { encrypted = true }
        }
        return (encrypted, max(0, count - 1))
    }

    private func run7zzExtract(
        jobId: String,
        bin7zz: String,
        archiveURL: URL,
        targetParentDir: URL,
        baseName: String,
        password: String
    ) {
        let fm = FileManager.default
        let stageDir = targetParentDir.appendingPathComponent(".lingyu_7zx_\(UUID().uuidString.prefix(8))", isDirectory: true)
        addTempCleanup(jobId, path: stageDir.path)

        do {
            try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)
        } catch {
            failJob(jobId, message: "无法创建解压临时目录：\(error.localizedDescription)")
            return
        }

        // Never hang waiting for stdin: always pass -y and -p<password> (empty password fails immediately if encrypted)
        let pwdArg = "-p\(password)"
        let args = ["x", "-y", "-bsp1", pwdArg, "-o\(stageDir.path)", archiveURL.path]

        let tag = detectArchiveFormatTag(archiveURL.path)
        updateJob(jobId, progress: 0.04, stage: "正在解压 \(tag)…")
        let res = run7zzStreaming(jobId: jobId, executable: bin7zz, arguments: args, actionLabel: "正在解压 \(tag)")
        if isCancelled(jobId) { return }

        guard res.exitCode == 0 else {
            let combined = res.stderr + "\n" + res.stdout
            if combined.localizedCaseInsensitiveContains("Wrong password")
                || combined.localizedCaseInsensitiveContains("encrypted")
                || combined.localizedCaseInsensitiveContains("DATA ERROR") && !password.isEmpty {
                let msg = password.isEmpty ? "此压缩包受密码保护，请输入密码后解压" : "密码错误，请重新输入正确密码"
                failJob(jobId, message: msg, code: "needsPassword")
                return
            }
            let brief = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            failJob(jobId, message: "解压失败：\(brief.isEmpty ? "退出码 \(res.exitCode)" : String(brief.prefix(120)))")
            return
        }

        do {
            updateJob(jobId, progress: 0.97, stage: "正在整理输出目录…")
            let finalURL = try finalizeAntiBombExtraction(stageDir: stageDir, targetParentDir: targetParentDir, baseName: baseName)
            clearTempCleanupList(jobId)

            let inSize = ((try? fm.attributesOfItem(atPath: archiveURL.path))?[.size] as? NSNumber)?.int64Value ?? 0
            let outSize = Self.computeDirectorySize(atPath: finalURL.path, limitFiles: 8000)
            completeJob(
                jobId,
                outputPath: finalURL.path,
                outputPaths: [finalURL.path],
                inputBytes: inSize,
                outputBytes: outSize,
                itemCount: Self.countItems(atPath: finalURL.path),
                stage: "\(tag) 解压完成"
            )
        } catch {
            failJob(jobId, message: "整理输出目录失败：\(error.localizedDescription)")
        }
    }

    private func run7zzStreaming(
        jobId: String,
        executable: String,
        arguments: [String],
        actionLabel: String
    ) -> (exitCode: Int32, stdout: String, stderr: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        setActiveProcess(jobId, proc)

        var stdoutAccum = Data()
        var stderrAccum = Data()
        let outLock = NSLock()

        // Read stderr concurrently so pipe buffers never deadlock
        let errHandle = errPipe.fileHandleForReading
        errHandle.readabilityHandler = { handle in
            let chunk = handle.availableData
            if !chunk.isEmpty {
                outLock.lock()
                stderrAccum.append(chunk)
                outLock.unlock()
            }
        }

        // Stream stdout by raw bytes splitting on \r and \n to capture 7zz -bsp1 live percentages
        let outHandle = outPipe.fileHandleForReading
        var lineBuffer = Data()
        var lastPushTime = CFAbsoluteTimeGetCurrent()
        let pctRegex = try? NSRegularExpression(pattern: #"(?:^|\s)(\d{1,3})%"#)

        outHandle.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else { return }
            outLock.lock()
            if stdoutAccum.count < 64_000 {
                stdoutAccum.append(chunk)
            }
            outLock.unlock()

            for b in chunk {
                if b == 0x0D || b == 0x0A { // \r or \n
                    if !lineBuffer.isEmpty, let line = String(data: lineBuffer, encoding: .utf8) {
                        let now = CFAbsoluteTimeGetCurrent()
                        if now - lastPushTime >= 0.08,
                           let regex = pctRegex,
                           let m = regex.firstMatch(in: line, range: NSRange(location: 0, length: line.utf16.count)),
                           let r = Range(m.range(at: 1), in: line),
                           let pct = Int(line[r]) {
                            lastPushTime = now
                            let clamped = min(99, max(1, pct))
                            self?.updateJob(jobId, progress: Double(clamped) / 100.0, stage: "\(actionLabel)… \(clamped)%")
                        }
                    }
                    lineBuffer.removeAll(keepingCapacity: true)
                } else if lineBuffer.count < 512 {
                    lineBuffer.append(b)
                }
            }
        }

        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            outHandle.readabilityHandler = nil
            errHandle.readabilityHandler = nil
            setActiveProcess(jobId, nil)
            return (-1, "", error.localizedDescription)
        }

        outHandle.readabilityHandler = nil
        errHandle.readabilityHandler = nil
        let remainErr = errHandle.readDataToEndOfFile()
        if !remainErr.isEmpty {
            outLock.lock()
            stderrAccum.append(remainErr)
            outLock.unlock()
        }
        setActiveProcess(jobId, nil)

        outLock.lock()
        let outStr = String(data: stdoutAccum, encoding: .utf8) ?? ""
        let errStr = String(data: stderrAccum, encoding: .utf8) ?? ""
        outLock.unlock()

        return (proc.terminationStatus, outStr, errStr)
    }

    // MARK: - Smart Anti-Bomb Extraction Finalizer

    private func finalizeAntiBombExtraction(stageDir: URL, targetParentDir: URL, baseName: String) throws -> URL {
        let fm = FileManager.default
        // Remove AppleDouble / macOS junk at top level of extracted result
        let rawTop = (try? fm.contentsOfDirectory(atPath: stageDir.path)) ?? []
        for item in rawTop where Self.isJunkName(item) {
            try? fm.removeItem(at: stageDir.appendingPathComponent(item))
        }

        let meaningful = ((try? fm.contentsOfDirectory(atPath: stageDir.path)) ?? [])
            .filter { !$0.isEmpty }

        // Single top-level item: move directly to targetParentDir (no redundant wrapper folder!)
        if meaningful.count == 1 {
            let singleSrc = stageDir.appendingPathComponent(meaningful[0])
            var isDir: ObjCBool = false
            fm.fileExists(atPath: singleSrc.path, isDirectory: &isDir)

            let finalURL: URL
            if isDir.boolValue {
                finalURL = Self.uniqueDirectoryURL(in: targetParentDir, baseName: meaningful[0])
            } else {
                let stem = singleSrc.deletingPathExtension().lastPathComponent
                let ext = singleSrc.pathExtension
                finalURL = Self.uniqueDestinationURL(in: targetParentDir, baseName: stem.isEmpty ? meaningful[0] : stem, ext: ext)
            }
            try fm.moveItem(at: singleSrc, to: finalURL)
            try? fm.removeItem(at: stageDir)
            return finalURL
        }

        // Multiple loose top-level items (or empty archive): keep wrapped inside archive-named folder!
        let wrappedDir = Self.uniqueDirectoryURL(in: targetParentDir, baseName: baseName)
        try fm.moveItem(at: stageDir, to: wrappedDir)
        return wrappedDir
    }

    // MARK: - Encoding, CRC32 & ZIP Binary Helpers

    private static let crc32Table: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()

    private static func crc32Update(_ crc: UInt32, data: Data) -> UInt32 {
        var c = crc
        for b in data {
            let idx = Int((c ^ UInt32(b)) & 0xFF)
            c = crc32Table[idx] ^ (c >> 8)
        }
        return c
    }

    private static func isValidUTF8(_ data: Data) -> Bool {
        String(data: data, encoding: .utf8) != nil
    }

    private static func detectLegacyStringEncoding(samples: [Data]) -> String.Encoding? {
        guard !samples.isEmpty else { return nil }
        let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        let shiftJIS = String.Encoding.shiftJIS
        let eucKR = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.EUC_KR.rawValue)))

        for enc in [gb18030, shiftJIS, eucKR] {
            if samples.allSatisfy({ String(data: $0, encoding: enc) != nil }) {
                return enc
            }
        }
        return gb18030
    }

    private static func isJunkName(_ name: String) -> Bool {
        if junkExactNames.contains(name) { return true }
        if name.hasPrefix("._") { return true }
        return false
    }

    private static func isIgnoredExtractedPath(_ path: String) -> Bool {
        let components = path.split(separator: "/").map(String.init)
        if components.isEmpty { return true }
        if components[0] == "__MACOSX" { return true }
        if let last = components.last, isJunkName(last) { return true }
        return false
    }

    private static func isAlreadyCompressedExtension(_ ext: String) -> Bool {
        let set: Set<String> = [
            "jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "avif",
            "mp4", "mov", "mkv", "avi", "webm", "m4v",
            "mp3", "m4a", "aac", "ogg", "opus", "flac",
            "zip", "7z", "rar", "gz", "bz2", "xz", "zst", "dmg", "docx", "xlsx", "pptx", "pdf"
        ]
        return set.contains(ext)
    }

    private static func dosDateTime(from date: Date) -> (UInt16, UInt16) {
        let cal = Calendar(identifier: .gregorian)
        let comps = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = max(1980, min(2107, comps.year ?? 2026))
        let month = max(1, min(12, comps.month ?? 1))
        let day = max(1, min(31, comps.day ?? 1))
        let hour = max(0, min(23, comps.hour ?? 0))
        let minute = max(0, min(59, comps.minute ?? 0))
        let second = max(0, min(59, comps.second ?? 0)) / 2
        let dosTime = UInt16((hour << 11) | (minute << 5) | second)
        let dosDate = UInt16(((year - 1980) << 9) | (month << 5) | day)
        return (dosTime, dosDate)
    }

    private static func appendLE16(_ data: inout Data, _ val: UInt16) {
        var v = val.littleEndian
        withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }

    private static func appendLE32(_ data: inout Data, _ val: UInt32) {
        var v = val.littleEndian
        withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }

    private static func readUInt16LE(_ data: Data, _ offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32LE(_ data: Data, _ offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private static func makeZipLocalHeader(
        nameData: Data,
        method: UInt16,
        dosTime: UInt16,
        dosDate: UInt16,
        crc32: UInt32,
        compSize: UInt32,
        uncompSize: UInt32
    ) -> Data {
        var d = Data(capacity: 30 + nameData.count)
        appendLE32(&d, 0x04034b50) // Local File Header signature
        appendLE16(&d, 20)         // Version needed (2.0)
        appendLE16(&d, 0x0800)     // Bit 11 = UTF-8 filename flag
        appendLE16(&d, method)
        appendLE16(&d, dosTime)
        appendLE16(&d, dosDate)
        appendLE32(&d, crc32)
        appendLE32(&d, compSize)
        appendLE32(&d, uncompSize)
        appendLE16(&d, UInt16(nameData.count))
        appendLE16(&d, 0)          // Extra length
        d.append(nameData)
        return d
    }

    private static func makeZipCentralHeader(
        nameData: Data,
        method: UInt16,
        dosTime: UInt16,
        dosDate: UInt16,
        crc32: UInt32,
        compSize: UInt32,
        uncompSize: UInt32,
        externalAttr: UInt32,
        localHeaderOffset: UInt32
    ) -> Data {
        var d = Data(capacity: 46 + nameData.count)
        appendLE32(&d, 0x02014b50) // Central Directory Header signature
        appendLE16(&d, 0x031E)     // Version made by: Unix (3) + ZIP 3.0
        appendLE16(&d, 20)         // Version needed
        appendLE16(&d, 0x0800)     // Bit 11 = UTF-8
        appendLE16(&d, method)
        appendLE16(&d, dosTime)
        appendLE16(&d, dosDate)
        appendLE32(&d, crc32)
        appendLE32(&d, compSize)
        appendLE32(&d, uncompSize)
        appendLE16(&d, UInt16(nameData.count))
        appendLE16(&d, 0)          // Extra
        appendLE16(&d, 0)          // Comment
        appendLE16(&d, 0)          // Disk start
        appendLE16(&d, 0)          // Internal attrs
        appendLE32(&d, externalAttr)
        appendLE32(&d, localHeaderOffset)
        d.append(nameData)
        return d
    }

    private static func makeZipEOCD(entryCount: UInt16, centralDirSize: UInt32, centralDirOffset: UInt32) -> Data {
        var d = Data(capacity: 22)
        appendLE32(&d, 0x06054b50)
        appendLE16(&d, 0)
        appendLE16(&d, 0)
        appendLE16(&d, entryCount)
        appendLE16(&d, entryCount)
        appendLE32(&d, centralDirSize)
        appendLE32(&d, centralDirOffset)
        appendLE16(&d, 0)
        return d
    }

    // MARK: - Path & Size Utilities

    private static func uniqueDestinationURL(in dir: URL, baseName: String, ext: String) -> URL {
        let fm = FileManager.default
        let suffix = ext.isEmpty ? "" : ".\(ext)"
        var candidate = dir.appendingPathComponent("\(baseName)\(suffix)")
        var idx = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = dir.appendingPathComponent("\(baseName) (\(idx))\(suffix)")
            idx += 1
        }
        return candidate
    }

    private static func uniqueDirectoryURL(in dir: URL, baseName: String) -> URL {
        let fm = FileManager.default
        var candidate = dir.appendingPathComponent(baseName, isDirectory: true)
        var idx = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = dir.appendingPathComponent("\(baseName) (\(idx))", isDirectory: true)
            idx += 1
        }
        return candidate
    }

    private static func uniqueArchiveBaseName(in dir: URL, baseName: String, ext: String, isSplit: Bool) -> String {
        let fm = FileManager.default
        let checkName: (String) -> Bool = { stem in
            let single = dir.appendingPathComponent("\(stem).\(ext)").path
            let vol1 = dir.appendingPathComponent("\(stem).\(ext).001").path
            return fm.fileExists(atPath: single) || (isSplit && fm.fileExists(atPath: vol1))
        }
        if !checkName(baseName) { return baseName }
        var idx = 2
        while checkName("\(baseName) (\(idx))") {
            idx += 1
        }
        return "\(baseName) (\(idx))"
    }

    private func computeTotalSize(paths: [String]) -> Int64 {
        let fm = FileManager.default
        var total: Int64 = 0
        for p in paths {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: p, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                total += Self.computeDirectorySize(atPath: p, limitFiles: 20_000)
            } else {
                total += ((try? fm.attributesOfItem(atPath: p))?[.size] as? NSNumber)?.int64Value ?? 0
            }
        }
        return total
    }

    private static func computeDirectorySize(atPath path: String, limitFiles: Int) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            return ((try? fm.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value ?? 0
        }
        var total: Int64 = 0
        var seen = 0
        if let enumerator = fm.enumerator(at: URL(fileURLWithPath: path), includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) {
            for case let fileURL as URL in enumerator {
                if seen >= limitFiles { break }
                if let vals = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                   vals.isRegularFile == true {
                    total += Int64(vals.fileSize ?? 0)
                    seen += 1
                }
            }
        }
        return total
    }

    private static func countItems(atPath path: String) -> Int {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue { return 1 }
        var count = 0
        if let enumerator = fm.enumerator(atPath: path) {
            while enumerator.nextObject() != nil {
                count += 1
                if count >= 50000 { break }
            }
        }
        return max(1, count)
    }

    private static func encodeJSON(_ obj: Any) -> String? {
        guard JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(withJSONObject: obj),
              let str = String(data: data, encoding: .utf8) else {
            return nil
        }
        return str
    }
}
