import Compression
import CryptoKit
import Foundation

extension ArchiveEngine {
    // MARK: - Extract Dispatch

    func runExtractJob(jobId: String, archivePath: String, password: String, toDesktop: Bool) {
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

    struct ZipEntryMeta {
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

    struct ZipInspectResult {
        let entries: [ZipEntryMeta]
        let isEncrypted: Bool
        let needs7zz: Bool
        let hasLegacyEncoding: Bool
        var entryCount: Int { entries.filter { !$0.isDirectory }.count }
    }

    func inspectZipArchive(atPath path: String) -> ZipInspectResult? {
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

    func runNativeZipExtract(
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

    func extractZipEntryPayload(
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

    func runBsdtarExtract(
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

    func probeWith7zz(executable: String, archivePath: String) -> (isEncrypted: Bool, entryCount: Int) {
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

    func run7zzExtract(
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

    func run7zzStreaming(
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

    func finalizeAntiBombExtraction(stageDir: URL, targetParentDir: URL, baseName: String) throws -> URL {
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

}
