import Compression
import CryptoKit
import Foundation

extension ArchiveEngine {
    // MARK: - Compress Dispatch

    func runCompressJob(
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

    struct ZipSourceItem {
        let sourceURL: URL
        let archiveRelativePath: String
        let isDirectory: Bool
        let fileSize: Int64
        let posixPermissions: UInt16
        let modDate: Date
    }

    func runNativeZipCompress(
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

    func writeZipEntryPayload(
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

    func collectFilesForZip(inputPaths: [String], cleanMac: Bool) -> [ZipSourceItem] {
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

    func runTarGzCompress(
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

    func run7zzCompress(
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

}
