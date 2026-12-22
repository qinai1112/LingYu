import Compression
import CryptoKit
import Foundation

extension ArchiveEngine {
    // MARK: - L2 Official 7zz One-Click Installer

    func runInstall7zz(jobId: String) {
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

    func downloadFileSync(jobId: String, urlString: String, destination: URL) -> (ok: Bool, error: String) {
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

    func sha256Hex(of fileURL: URL) -> String {
        guard let data = try? Data(contentsOf: fileURL) else { return "" }
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

}
