import Compression
import CryptoKit
import Foundation

extension ArchiveEngine {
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

    func listTarEntriesJSON(archivePath: String, formatTag: String, archiveBytes: Int64) -> String {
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

    func list7zzEntriesJSON(executable: String, archivePath: String, password: String, formatTag: String, archiveBytes: Int64) -> String {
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

    func extractOneZipEntryToFile(archiveURL: URL, entry: ZipEntryMeta, destFileURL: URL) -> Bool {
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

    func runExtractSelectedJob(jobId: String, archivePath: String, password: String, entryPaths: [String], toDesktop: Bool) {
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

}
