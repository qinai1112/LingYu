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

    final class JobState {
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

    let lock = NSLock()
    var jobs: [String: JobState] = [:]
    let workQueue = DispatchQueue(label: "lingyu.archiveEngine", qos: .userInitiated, attributes: .concurrent)

    // Official 7-Zip arm64 download sources (primary: official GitHub release 26.06 with pinned SHA-256; fallback: 7-zip.org 23.01)
    static let primary7zzURL = "https://github.com/ip7z/7zip/releases/download/26.06/7z2606-mac.tar.xz"
    static let primary7zzSHA256 = "b6f17920b4240940461dac8ef4009891881ac44d2a5ead625ede2ec8472185dd"
    static let fallback7zzURL = "https://www.7-zip.org/a/7z2301-mac.tar.xz"

    static let junkExactNames: Set<String> = [
        ".DS_Store", "__MACOSX", "Thumbs.db", "desktop.ini", "Desktop.ini", ".Spotlight-V100", ".Trashes"
    ]

    static let singleArchiveExts: Set<String> = [
        "zip", "7z", "rar", "tar", "tgz", "tbz2", "tbz", "txz", "tzst",
        "gz", "bz2", "xz", "zst", "lzma", "lz4", "iso", "dmg", "cab", "wim", "cpio", "zipx"
    ]

    private init() {}

    // MARK: - Managed Tool Paths

    var managedToolsDir: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("LingYu", isDirectory: true)
            .appendingPathComponent("tools", isDirectory: true)
    }

    var managed7zzPath: String {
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

    func read7zzVersion(_ executable: String) -> String {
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

    func isTarFamilyPath(_ lowerPath: String) -> Bool {
        let tarSuffixes = [".tar", ".tar.gz", ".tgz", ".tar.bz2", ".tbz2", ".tbz", ".tar.xz", ".txz"]
        return tarSuffixes.contains(where: { lowerPath.hasSuffix($0) })
    }

    func detectArchiveFormatTag(_ path: String) -> String {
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

    func detectVolumeGroup(for path: String) -> VolumeGroupInfo {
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

    func buildSplitZipVolumeGroup(base: String, dir: URL, siblings: [String]) -> VolumeGroupInfo {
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

    func stripArchiveBaseName(_ fileName: String) -> String {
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


    // MARK: - Internal State Mutators

    func isCancelled(_ jobId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return jobs[jobId]?.isCancelled ?? true
    }

    func updateJob(_ jobId: String, progress: Double? = nil, stage: String? = nil) {
        lock.lock()
        defer { lock.unlock() }
        guard let job = jobs[jobId], !job.isCancelled else { return }
        if let p = progress { job.progress = max(0.0, min(1.0, p)) }
        if let s = stage { job.stage = s }
    }

    func addTempCleanup(_ jobId: String, path: String) {
        lock.lock()
        jobs[jobId]?.tempCleanupPaths.append(path)
        lock.unlock()
    }

    func clearTempCleanupList(_ jobId: String) {
        lock.lock()
        jobs[jobId]?.tempCleanupPaths.removeAll()
        lock.unlock()
    }

    func setActiveProcess(_ jobId: String, _ proc: Process?) {
        lock.lock()
        jobs[jobId]?.activeProcess = proc
        lock.unlock()
    }

    func completeJob(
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

    func failJob(_ jobId: String, message: String, code: String = "") {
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

    func cleanupPaths(_ paths: [String]) {
        let fm = FileManager.default
        for p in paths where !p.isEmpty {
            try? fm.removeItem(atPath: p)
        }
    }

}
