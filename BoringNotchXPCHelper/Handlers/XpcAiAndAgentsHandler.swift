import Foundation
import Darwin
import CoreServices
import ApplicationServices
import IOKit
import CoreGraphics
import SQLite3

extension BoringNotchXPCHelper {
    // MARK: - Self-Contained AI Quota Collector

    @objc func fetchAiQuotas(_ requestJSON: String, with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let response = AiQuotaEngine.shared.fetchQuotas(requestJSON: requestJSON)
            reply(response)
        }
    }

    @objc func startAntigravityOAuthLogin(with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let response = AiQuotaEngine.shared.startAntigravityOAuthLogin()
            reply(response)
        }
    }

    @objc func importCodexBarAntigravityAccounts(with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let response = AiQuotaEngine.shared.importCodexBarAntigravityAccounts()
            reply(response)
        }
    }

    @objc func startProviderOAuthLogin(_ providerId: String, with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let response = AiQuotaEngine.shared.startProviderOAuthLogin(providerId: providerId)
            reply(response)
        }
    }

    @objc func exchangeProviderOAuthCode(_ providerId: String, code: String, verifier: String, state: String, with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let response = AiQuotaEngine.shared.exchangeProviderOAuthCode(providerId: providerId, code: code, verifier: verifier, state: state)
            reply(response)
        }
    }

    @objc func importLocalProviderAccount(_ providerId: String, with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let response = AiQuotaEngine.shared.importLocalProviderAccount(providerId: providerId)
            reply(response)
        }
    }

    @objc func fetchAiBillingSummary(_ forceRescan: Bool, with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            let response = AiQuotaEngine.shared.fetchBillingSummary(forceRescan: forceRescan)
            reply(response)
        }
    }

    // MARK: - Live Activity Phase 2 Helpers (Unsandboxed)

    func realUserHomeDirectoryURL() -> URL {
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: dir), isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    @objc func writeLiveActivityDiscoveryFile(_ jsonContent: String, with reply: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            do {
                let dir = self.realUserHomeDirectoryURL().appendingPathComponent(".lingyu", isDirectory: true)
                try FileManager.default.createDirectory(
                    at: dir,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
                let fileURL = dir.appendingPathComponent("api.json")
                guard let data = jsonContent.data(using: .utf8) else {
                    reply(false)
                    return
                }
                try data.write(to: fileURL, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
                reply(true)
            } catch {
                reply(false)
            }
        }
    }

    @objc func removeLiveActivityDiscoveryFile(with reply: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            let fileURL = self.realUserHomeDirectoryURL()
                .appendingPathComponent(".lingyu", isDirectory: true)
                .appendingPathComponent("api.json")
            try? FileManager.default.removeItem(at: fileURL)
            reply(true)
        }
    }

    func runHelperSubprocess(
        executablePath: String,
        arguments: [String],
        stdinText: String? = nil,
        timeout: TimeInterval = 4.5
    ) -> String? {
        guard FileManager.default.isExecutableFile(atPath: executablePath) else { return nil }
        let realHome = self.realUserHomeDirectoryURL().path
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executablePath)
        proc.arguments = arguments

        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        env["HOME"] = realHome
        env["GH_CONFIG_DIR"] = (realHome as NSString).appendingPathComponent(".config/gh")
        if let pw = getpwuid(getuid()), let name = pw.pointee.pw_name {
            env["USER"] = String(cString: name)
            env["LOGNAME"] = String(cString: name)
        }
        proc.environment = env

        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in exited.signal() }

        var inPipe: Pipe? = nil
        if stdinText != nil {
            let p = Pipe()
            proc.standardInput = p
            inPipe = p
        }

        do {
            try proc.run()
        } catch {
            return nil
        }

        // Drain concurrently. A process list can exceed the pipe capacity before ps exits.
        let deadline = DispatchTime.now() + timeout
        let output = NSMutableData()
        let reader = DispatchGroup()
        DispatchQueue.global(qos: .utility).async(group: reader) {
            output.append(outPipe.fileHandleForReading.readDataToEndOfFile())
        }
        if let stdinText, let inPipe {
            if let data = stdinText.data(using: .utf8) {
                inPipe.fileHandleForWriting.write(data)
            }
            try? inPipe.fileHandleForWriting.close()
        }

        guard exited.wait(timeout: deadline) == .success else {
            if proc.isRunning { proc.terminate() }
            return nil
        }
        guard proc.terminationStatus == 0, reader.wait(timeout: deadline) == .success else { return nil }
        let raw = String(data: output as Data, encoding: .utf8) ?? ""
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    @objc func readGitHubCliToken(with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            let realHome = self.realUserHomeDirectoryURL().path

            // Tier 1: Direct `gh auth token` (now inside interactive Aqua session via JoinExistingSession=true)
            let ghCandidates = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh", "/usr/bin/gh"]
            if let ghPath = ghCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }),
               let tok = self.runHelperSubprocess(executablePath: ghPath, arguments: ["auth", "token"], timeout: 4.5) {
                reply(tok)
                return
            }

            // Tier 2: Plaintext `oauth_token:` in ~/.config/gh/hosts.yml (when user logged in with --insecure-storage)
            let hostsPath = (realHome as NSString).appendingPathComponent(".config/gh/hosts.yml")
            if let yaml = try? String(contentsOfFile: hostsPath, encoding: .utf8) {
                for line in yaml.components(separatedBy: .newlines) {
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    if trimmed.hasPrefix("oauth_token:") {
                        let val = trimmed.dropFirst("oauth_token:".count)
                            .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\"'")))
                        if !val.isEmpty {
                            reply(val)
                            return
                        }
                    }
                }
            }

            // Tier 3: Apple-signed /usr/bin/security directly reading gh:github.com (decodes go-keyring-base64:)
            let loginKeychain = (realHome as NSString).appendingPathComponent("Library/Keychains/login.keychain-db")
            if let rawSec = self.runHelperSubprocess(
                executablePath: "/usr/bin/security",
                arguments: ["find-generic-password", "-s", "gh:github.com", "-w", loginKeychain],
                timeout: 4.0
            ) {
                if rawSec.hasPrefix("go-keyring-base64:") {
                    let b64 = String(rawSec.dropFirst("go-keyring-base64:".count))
                    if let data = Data(base64Encoded: b64),
                       let decoded = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !decoded.isEmpty {
                        reply(decoded)
                        return
                    }
                } else {
                    reply(rawSec)
                    return
                }
            }

            // Tier 4: macOS git-credential-osxkeychain for github.com
            if let credOut = self.runHelperSubprocess(
                executablePath: "/usr/bin/git",
                arguments: ["credential-osxkeychain", "get"],
                stdinText: "protocol=https\nhost=github.com\n\n",
                timeout: 4.0
            ) {
                for line in credOut.components(separatedBy: .newlines) where line.hasPrefix("password=") {
                    let pw = String(line.dropFirst("password=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !pw.isEmpty {
                        reply(pw)
                        return
                    }
                }
            }

            reply(nil)
        }
    }

    // MARK: - AI Coding Agent Phase 3 Helpers (Unsandboxed Tail Probe & Claude Code Hooks)

    func readTailLines(at path: String, maxBytes: Int = 6144) -> [String] {
        guard let fh = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? fh.close() }
        let fileSize = (try? fh.seekToEnd()) ?? 0
        let start = fileSize > UInt64(maxBytes) ? fileSize - UInt64(maxBytes) : 0
        try? fh.seek(toOffset: start)
        let data = fh.readDataToEndOfFile()
        let text = String(decoding: data, as: UTF8.self)
        var lines = text.components(separatedBy: .newlines)
        // If we sought into the middle of the file, drop the potentially truncated first line
        if start > 0 && !lines.isEmpty {
            lines.removeFirst()
        }
        return lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    func mapCodingToolAction(_ rawName: String) -> String {
        let lower = rawName.lowercased()
        if lower.contains("run_command") || lower.contains("bash") || lower.contains("exec") || lower.contains("shell") {
            return "执行终端命令"
        }
        if lower.contains("edit") || lower.contains("write") || lower.contains("patch") || lower.contains("replace") {
            return "编辑代码中"
        }
        if lower.contains("read") || lower.contains("grep") || lower.contains("find") || lower.contains("list") {
            return "检索代码库"
        }
        if lower.contains("search_web") || lower.contains("browser") || lower.contains("fetch") {
            return "检索资料中"
        }
        return "思考处理中"
    }


    final class SessionIndex {
        final class Changes {
            var paths = Set<String>()
            var rebuild = true
        }
        let changes = Changes()
        var stream: FSEventStreamRef?
        var newest: (url: URL, mtime: Date)?
        var recent: [String: Date] = [:]
        var scanned = Date.distantPast

        // Reuse only the small display payload per path until a write, status deadline, or host-liveness change.
        private var cachedByPath: [String: (date: Date, phase: Int, hostAlive: Bool, item: [String: Any]?)] = [:]

        func activity(for file: (url: URL, mtime: Date), age: TimeInterval, hostAlive: Bool = false,
                      parse: () -> [String: Any]?) -> [String: Any]? {
            let maxAge: TimeInterval = hostAlive ? 1800 : 130
            guard age <= maxAge else {
                cachedByPath.removeValue(forKey: file.url.path)
                return nil
            }
            let phase = age < 4 ? 0 : age <= 12 ? 1 : age <= 30 ? 2 : age <= 120 ? 3 : 4
            if let cached = cachedByPath[file.url.path],
               cached.date == file.mtime,
               cached.phase == phase,
               cached.hostAlive == hostAlive {
                return cached.item
            }
            let item = parse()
            cachedByPath[file.url.path] = (file.mtime, phase, hostAlive, item)
            if cachedByPath.count > 24 {
                let keepPaths = Set(recent.keys)
                cachedByPath = cachedByPath.filter { keepPaths.contains($0.key) || $0.key == file.url.path }
            }
            return item
        }

        init(root: URL, queue: DispatchQueue) {
            var context = FSEventStreamContext(
                version: 0, info: Unmanaged.passUnretained(changes).toOpaque(),
                retain: { UnsafeRawPointer(Unmanaged<Changes>.fromOpaque($0!).retain().toOpaque()) },
                release: { Unmanaged<Changes>.fromOpaque($0!).release() }, copyDescription: nil)
            let flags = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes
            guard let stream = FSEventStreamCreate(nil, { _, info, count, paths, flags, _ in
                guard let info else { return }
                let changes = Unmanaged<Changes>.fromOpaque(info).takeUnretainedValue()
                let names = unsafeBitCast(paths, to: NSArray.self)
                for i in 0..<count {
                    let flag = Int(flags[i])
                    if flag & (kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped |
                               kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagEventIdsWrapped) != 0 ||
                       (flag & kFSEventStreamEventFlagItemIsDir != 0 &&
                        flag & (kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed) != 0) ||
                       changes.paths.count >= 256 {
                        changes.rebuild = true
                        break
                    }
                    if let name = names[i] as? String { changes.paths.insert(name) }
                }
            }, &context, [root.path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
               0.25, FSEventStreamCreateFlags(flags)) else { return }
            FSEventStreamSetDispatchQueue(stream, queue)
            guard FSEventStreamStart(stream) else {
                FSEventStreamInvalidate(stream)
                FSEventStreamRelease(stream)
                return
            }
            self.stream = stream
        }

        deinit {
            if let stream {
                FSEventStreamStop(stream)
                FSEventStreamInvalidate(stream)
                FSEventStreamRelease(stream)
            }
        }
    }

    func findRecentFiles(
        under root: URL,
        matchingFileName exactName: String?,
        pathExtension ext: String?,
        maxDepth: Int = 4,
        maxCount: Int = 4,
        maxAge: TimeInterval = 1800
    ) -> [(url: URL, mtime: Date)] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else {
            sessionIndexes[root] = nil
            return []
        }
        let index = sessionIndexes[root] ?? SessionIndex(root: root, queue: probeQueue)
        sessionIndexes[root] = index
        let changes = index.changes
        defer { changes.paths.removeAll(keepingCapacity: true) }
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]
        let now = Date()
        func modified(_ url: URL) -> Date? {
            if let exactName, url.lastPathComponent != exactName { return nil }
            if let ext, url.pathExtension.lowercased() != ext { return nil }
            guard let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true, values.isSymbolicLink == false else { return nil }
            return values.contentModificationDate
        }
        func consider(_ url: URL) {
            if let date = modified(url) {
                if date > (index.newest?.mtime ?? .distantPast) {
                    index.newest = (url, date)
                }
                if now.timeIntervalSince(date) <= maxAge {
                    index.recent[url.path] = date
                }
            }
        }
        // Refresh tracked active files even when their latest write is still being coalesced.
        var removedTracked = false
        for (path, _) in index.recent {
            let url = URL(fileURLWithPath: path)
            if let date = modified(url) {
                if now.timeIntervalSince(date) <= maxAge {
                    index.recent[path] = date
                } else {
                    index.recent.removeValue(forKey: path)
                }
                if date > (index.newest?.mtime ?? .distantPast) || index.newest?.url.path == path {
                    index.newest = (url, date)
                }
            } else {
                index.recent.removeValue(forKey: path)
                if index.newest?.url.path == path {
                    removedTracked = true
                }
            }
        }
        if let last = index.newest, index.recent[last.url.path] == nil {
            let url = URL(fileURLWithPath: last.url.path)
            if let date = modified(url), date >= last.mtime {
                index.newest = (url, date)
                if now.timeIntervalSince(date) <= maxAge {
                    index.recent[url.path] = date
                }
            } else {
                removedTracked = true
            }
        }
        if removedTracked {
            changes.rebuild = true
        }
        if changes.rebuild || index.stream == nil || now.timeIntervalSince(index.scanned) >= 300 {
            guard let files = fm.enumerator(at: root, includingPropertiesForKeys: Array(keys),
                                            options: [.skipsPackageDescendants]) else { return [] }
            index.newest = nil
            index.recent.removeAll(keepingCapacity: true)
            for case let url as URL in files {
                if files.level >= maxDepth { files.skipDescendants() }
                if files.level <= maxDepth { consider(url) }
            }
            index.scanned = now
            changes.rebuild = false
        } else if !changes.paths.isEmpty {
            let prefix = root.path + "/"
            let resolvedPrefix = root.resolvingSymlinksInPath().path + "/"
            for path in changes.paths where path.hasPrefix(prefix) {
                guard path.dropFirst(prefix.count).split(separator: "/").count <= maxDepth else { continue }
                let url = URL(fileURLWithPath: path)
                guard url.resolvingSymlinksInPath().path == resolvedPrefix + path.dropFirst(prefix.count) else { continue }
                consider(url)
            }
        }
        // Keep only the top recent candidates to bound memory and stat work.
        let sortedRecent = index.recent
            .filter { now.timeIntervalSince($0.value) <= maxAge }
            .sorted { $0.value > $1.value }
        let kept = Array(sortedRecent.prefix(max(maxCount, 12)))
        index.recent = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        if let top = kept.first, (index.newest == nil || top.value >= index.newest!.mtime) {
            index.newest = (URL(fileURLWithPath: top.key), top.value)
        }
        return kept.prefix(maxCount).map { (URL(fileURLWithPath: $0.key), $0.value) }
    }

    func findNewestFile(under root: URL, matchingFileName exactName: String?, pathExtension ext: String?, maxDepth: Int = 4) -> (url: URL, mtime: Date)? {
        _ = findRecentFiles(under: root, matchingFileName: exactName, pathExtension: ext, maxDepth: maxDepth, maxCount: 4, maxAge: 1800)
        return sessionIndexes[root]?.newest
    }

    func parseISO8601Date(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        let frac = ISO8601DateFormatter()
        frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = frac.date(from: raw) { return d }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: raw)
    }

    func isAnyProcessRunning(matching keywords: [String], now: Date) -> Bool {
        let names: [String]
        if let cached = cachedProcessNames, now.timeIntervalSince(cached.at) < 6 {
            names = cached.names
        } else {
            var collected: [String] = []
            let count = proc_listallpids(nil, 0)
            if count > 0 {
                var pids = [pid_t](repeating: 0, count: Int(count) + 32)
                let bytes = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
                let actual = max(0, Int(bytes) / MemoryLayout<pid_t>.stride)
                var nameBuf = [CChar](repeating: 0, count: 128)
                for i in 0..<actual {
                    let pid = pids[i]
                    guard pid > 0 else { continue }
                    let len = proc_name(pid, &nameBuf, UInt32(nameBuf.count))
                    if len > 0 {
                        collected.append(String(cString: nameBuf).lowercased())
                    }
                }
            }
            cachedProcessNames = (now, collected)
            names = collected
        }
        for kw in keywords {
            let lower = kw.lowercased()
            if names.contains(where: { $0.contains(lower) }) {
                return true
            }
        }
        return false
    }

    func sanitizedSessionToken(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let s = String(cleaned)
        return s.isEmpty ? "default" : String(s.prefix(40))
    }

    @objc func probeCodingAgentSessions(with reply: @escaping (String?) -> Void) {
        probeQueue.async {
            let realHome = self.realUserHomeDirectoryURL()
            let now = Date()
            self.lastProbe = now
            self.probeQueue.asyncAfter(deadline: .now() + 12) { [weak self] in
                guard let self, Date().timeIntervalSince(self.lastProbe) >= 11 else { return }
                self.sessionIndexes.removeAll()
                self.cachedProcessNames = nil
            }
            var detected: [[String: Any]] = []

            // 1. Antigravity (~/.gemini/antigravity/brain/*/.system_generated/logs/transcript.jsonl) — multi-session
            let agRoot = realHome.appendingPathComponent(".gemini/antigravity/brain", isDirectory: true)
            let agFiles = self.findRecentFiles(under: agRoot, matchingFileName: "transcript.jsonl", pathExtension: nil, maxDepth: 4, maxCount: 4, maxAge: 1800)
            var agHostAliveCache: Bool? = nil
            for agFile in agFiles {
                let age = now.timeIntervalSince(agFile.mtime)
                let hostAlive: Bool = {
                    guard age > 120 else { return false }
                    if let cached = agHostAliveCache { return cached }
                    let alive = self.isAnyProcessRunning(matching: ["antigravity", "language_server"], now: now)
                    agHostAliveCache = alive
                    return alive
                }()
                if let item = self.sessionIndexes[agRoot]?.activity(for: agFile, age: age, hostAlive: hostAlive, parse: {
                    let lines = self.readTailLines(at: agFile.url.path, maxBytes: 131_072)
                    var status = "running"
                    var action = "思考处理中"
                    var summary = ""
                    var taskStartedAt: Double = 0
                    var lastToolAction: String? = nil
                    var explicitFallback: Double?

                    // Walk backwards to anchor the overall turn start (most recent USER_INPUT) and latest tool call
                    for rawLine in lines.reversed() {
                        guard let data = rawLine.data(using: .utf8),
                              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                        else { continue }

                        let t = (obj["type"] as? String) ?? ""
                        let src = (obj["source"] as? String) ?? ""
                        if lastToolAction == nil,
                           let tc = obj["tool_calls"] as? [[String: Any]],
                           let first = tc.first,
                           let name = first["name"] as? String {
                            lastToolAction = self.mapCodingToolAction(name)
                        }
                        // Tool approvals can also carry USER_EXPLICIT. Prefer a real user turn.
                        if t.isEmpty && src == "USER_EXPLICIT" && explicitFallback == nil {
                            explicitFallback = self.parseISO8601Date(obj["created_at"] as? String)?.timeIntervalSince1970
                        }
                        if t == "USER_INPUT" {
                            if let ts = self.parseISO8601Date(obj["created_at"] as? String) {
                                taskStartedAt = ts.timeIntervalSince1970
                            }
                            break
                        }
                    }

                    if taskStartedAt == 0 { taskStartedAt = explicitFallback ?? 0 }

                    if let last = lines.last,
                       let data = last.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        let typeStr = (obj["type"] as? String) ?? ""
                        let stepStatus = (obj["status"] as? String) ?? ""
                        let toolCalls = obj["tool_calls"] as? [Any]
                        let content = (obj["content"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

                        if let toolCalls, !toolCalls.isEmpty {
                            if age <= 30 || stepStatus.uppercased() == "RUNNING" {
                                status = "running"
                            } else if age <= 120 {
                                status = "quiet"
                            } else {
                                status = "unknown"
                            }
                            if let first = toolCalls.first as? [String: Any], let name = first["name"] as? String {
                                action = self.mapCodingToolAction(name)
                            } else {
                                action = "调用工具中"
                            }
                        } else if stepStatus.uppercased() == "FAILED" || stepStatus.uppercased() == "ERROR" {
                            status = "error"
                            action = "执行失败"
                            let cleaned = content.replacingOccurrences(of: "\n", with: " ")
                            summary = String(cleaned.prefix(24))
                        } else if typeStr == "PLANNER_RESPONSE" && stepStatus.uppercased() != "RUNNING" && !content.isEmpty && age >= 4 {
                            status = "success"
                            action = "已完成回复"
                            let cleaned = content.replacingOccurrences(of: "\n", with: " ")
                            summary = String(cleaned.prefix(24))
                        } else if stepStatus.uppercased() == "RUNNING" || age <= 30 {
                            status = "running"
                            action = lastToolAction ?? (typeStr.isEmpty ? "处理任务中" : self.mapCodingToolAction(typeStr))
                        } else if age <= 120 {
                            status = "quiet"
                            action = lastToolAction ?? "暂无新输出"
                        } else {
                            status = "unknown"
                            action = "状态未知"
                        }
                    }

                    let sessionKey = agFile.url
                        .deletingLastPathComponent()
                        .deletingLastPathComponent()
                        .deletingLastPathComponent()
                        .lastPathComponent
                    let safeToken = self.sanitizedSessionToken(sessionKey)

                    if status == "running" || status == "quiet" || status == "unknown" || ((status == "success" || status == "error") && age <= 15) {
                        return [
                            "id": "agent.antigravity.\(safeToken)",
                            "agent": "antigravity",
                            "label": "Antigravity",
                            "status": status,
                            "action": action,
                            "summary": summary,
                            "sessionKey": sessionKey,
                            "taskStartedAt": taskStartedAt,
                            "updatedAt": agFile.mtime.timeIntervalSince1970,
                            "appIdentifier": "Antigravity"
                        ]
                    }
                    return nil
                }) {
                    detected.append(item)
                }
            }

            // 2. Codex CLI (~/.codex/sessions/**/*.jsonl) — multi-session
            let codexRoot = realHome.appendingPathComponent(".codex/sessions", isDirectory: true)
            let cxFiles = self.findRecentFiles(under: codexRoot, matchingFileName: nil, pathExtension: "jsonl", maxDepth: 5, maxCount: 4, maxAge: 1800)
            var cxHostAliveCache: Bool? = nil
            for cxFile in cxFiles {
                let age = now.timeIntervalSince(cxFile.mtime)
                let hostAlive: Bool = {
                    guard age > 120 else { return false }
                    if let cached = cxHostAliveCache { return cached }
                    let alive = self.isAnyProcessRunning(matching: ["codex"], now: now)
                    cxHostAliveCache = alive
                    return alive
                }()
                if let item = self.sessionIndexes[codexRoot]?.activity(for: cxFile, age: age, hostAlive: hostAlive, parse: {
                    let lines = self.readTailLines(at: cxFile.url.path, maxBytes: 131_072)
                    var status = "running"
                    var action = "执行任务中"
                    var summary = ""
                    var taskStartedAt: Double = 0
                    var latestActionHint: String? = nil

                    // Walk backwards to anchor overall Codex task_started timestamp (never reset on intermediate sub-commands!)
                    for rawLine in lines.reversed() {
                        guard let data = rawLine.data(using: .utf8),
                              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                        else { continue }
                        let payload = obj["payload"] as? [String: Any]
                        let topType = (obj["type"] as? String ?? "").lowercased()
                        let pType = ((payload?["type"] as? String) ?? topType).lowercased()

                        if latestActionHint == nil {
                            if let fnName = payload?["name"] as? String, !fnName.isEmpty {
                                latestActionHint = self.mapCodingToolAction(fnName)
                            } else if pType.contains("exec") || pType.contains("shell") || pType.contains("command") || pType.contains("patch") || pType.contains("edit") {
                                latestActionHint = self.mapCodingToolAction(pType)
                            }
                        }

                        if pType == "task_started" || pType == "user_message" || topType == "turn_context" {
                            if let ts = self.parseISO8601Date(obj["timestamp"] as? String) {
                                taskStartedAt = ts.timeIntervalSince1970
                            }
                            if pType == "task_started" || pType == "user_message" {
                                break
                            }
                        }
                    }

                    if let last = lines.last,
                       let data = last.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        let payload = obj["payload"] as? [String: Any]
                        let pType = ((payload?["type"] as? String) ?? (obj["type"] as? String) ?? "").lowercased()
                        let msg = (payload?["last_agent_message"] as? String) ?? (payload?["message"] as? String) ?? ""

                        // Distinguish explicit success vs explicit error/abort vs quiet (>30s) vs unknown (>120s)
                        if pType == "turn_aborted" || pType == "task_failed" || pType == "error" {
                            status = "error"
                            action = "任务已中断"
                            let cleaned = msg.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
                            summary = String(cleaned.prefix(24))
                        } else if pType == "task_complete" || pType == "turn_complete" {
                            status = "success"
                            action = "任务已完成"
                            let cleaned = msg.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
                            summary = String(cleaned.prefix(24))
                        } else if age <= 30 {
                            status = "running"
                            action = latestActionHint ?? self.mapCodingToolAction(pType)
                        } else if age <= 120 {
                            status = "quiet"
                            action = latestActionHint ?? "暂无新输出"
                        } else {
                            status = "unknown"
                            action = "状态未知"
                        }
                    }

                    let stem = cxFile.url.deletingPathExtension().lastPathComponent
                    let safeToken = self.sanitizedSessionToken(stem)

                    if status == "running" || status == "quiet" || status == "unknown" || ((status == "success" || status == "error") && age <= 15) {
                        return [
                            "id": "agent.codex.\(safeToken)",
                            "agent": "codex",
                            "label": "Codex",
                            "status": status,
                            "action": action,
                            "summary": summary,
                            "sessionKey": cxFile.url.lastPathComponent,
                            "taskStartedAt": taskStartedAt,
                            "updatedAt": cxFile.mtime.timeIntervalSince1970,
                            "appIdentifier": "com.apple.Terminal"
                        ]
                    }
                    return nil
                }) {
                    detected.append(item)
                }
            }

            if let data = try? JSONSerialization.data(withJSONObject: detected, options: []),
               let json = String(data: data, encoding: .utf8) {
                reply(json)
            } else {
                reply("[]")
            }
        }
    }

    @objc func getClaudeCodeHooksStatus(with reply: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            let settingsURL = self.realUserHomeDirectoryURL()
                .appendingPathComponent(".claude/settings.json")
            guard let text = try? String(contentsOf: settingsURL, encoding: .utf8) else {
                reply(false)
                return
            }
            reply(text.contains("claude-hook.sh"))
        }
    }

    @objc func installClaudeCodeHooks(_ includePermissionHook: Bool, with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            let realHome = self.realUserHomeDirectoryURL()
            let lingyuDir = realHome.appendingPathComponent(".lingyu", isDirectory: true)
            let hookScriptURL = lingyuDir.appendingPathComponent("claude-hook.sh")
            let claudeDir = realHome.appendingPathComponent(".claude", isDirectory: true)
            let settingsURL = claudeDir.appendingPathComponent("settings.json")

            do {
                try fm.createDirectory(at: lingyuDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try fm.createDirectory(at: claudeDir, withIntermediateDirectories: true)

                let scriptContent = """
                #!/usr/bin/env bash
                # LingYu Live Activity Hook for Claude Code (managed by LingYu)
                set -u
                EVENT="${1:-PreToolUse}"
                CFG="$HOME/.lingyu/api.json"
                [ -f "$CFG" ] || exit 0
                python3 - "$EVENT" "$CFG" 3<&0 <<'PYEOF'
                import json, os, sys, time, urllib.request

                event, cfg_path = sys.argv[1:3]
                try:
                    cfg = json.load(open(cfg_path))
                    port, tok = cfg["port"], cfg["token"]
                except Exception:
                    sys.exit(0)

                try:
                    with os.fdopen(3, encoding="utf-8") as stream:
                        data = json.load(stream)
                except Exception:
                    data = {}

                tool = str(data.get("tool_name") or data.get("tool") or "")
                session = str(data.get("session_id") or "default")[:64]
                act_id = f"agent.claude.{session}"

                def post(path, body, timeout=2.5):
                    req = urllib.request.Request(
                        f"http://127.0.0.1:{port}{path}",
                        data=json.dumps(body).encode("utf-8"),
                        headers={"Authorization": f"Bearer {tok}", "Content-Type": "application/json"},
                        method="POST",
                    )
                    with urllib.request.urlopen(req, timeout=timeout) as r:
                        return json.loads(r.read().decode("utf-8", errors="ignore") or "{}")

                try:
                    if event == "PermissionRequest":
                        title = f"Claude 待确认：{tool or '执行操作'}"
                        res = post("/v1/approvals", {
                            "id": f"approval.claude.{session}",
                            "title": title,
                            "compactText": "待审批",
                            "timeoutSeconds": 55,
                        }, timeout=58)
                        dec = res.get("decision")
                        if dec in ("allow", "deny"):
                            print(json.dumps({
                                "hookSpecificOutput": {
                                    "hookEventName": "PermissionRequest",
                                    "decision": {"behavior": dec}
                                }
                            }))
                    elif event == "Stop":
                        msg = str(data.get("message") or data.get("last_assistant_message") or "本轮任务已完成").replace("\\n", " ")[:18]
                        post("/v1/activities", {
                            "id": act_id, "source": "ai_agent", "priority": 64, "status": "success",
                            "title": f"Claude 完成 · {msg}", "compactText": "✓",
                            "icon": "claude", "accentHex": "#22C55E", "ttlSeconds": 6, "dismissible": True
                        })
                    elif event == "Notification":
                        msg = str(data.get("message") or "需要你的注意").replace("\\n", " ")[:24]
                        post("/v1/activities", {
                            "id": act_id, "source": "ai_agent", "priority": 96, "status": "waiting",
                            "title": f"Claude · {msg}", "compactText": "待确认",
                            "icon": "claude", "accentHex": "#F59E0B", "ttlSeconds": 45, "dismissible": True
                        })
                    else:
                        label = f"使用 {tool}" if tool else "处理任务中"
                        post("/v1/activities", {
                            "id": act_id, "source": "ai_agent", "priority": 60, "status": "running",
                            "isIndeterminate": True, **({"startedAt": time.time()} if event == "UserPromptSubmit" else {}),
                            "title": f"Claude · {label}", "compactText": tool[:10] if tool else "运行中",
                            "icon": "claude", "accentHex": "#A855F7", "ttlSeconds": 90, "dismissible": True
                        })
                except Exception:
                    pass
                PYEOF
                """
                var rootObj: [String: Any] = [:]
                if fm.fileExists(atPath: settingsURL.path) {
                    let data = try Data(contentsOf: settingsURL)
                    guard let parsed = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                          parsed["hooks"] == nil || parsed["hooks"] is [String: Any] else {
                        reply("Claude 配置无法解析，已保留原文件")
                        return
                    }
                    rootObj = parsed
                }

                var hooksObj = (rootObj["hooks"] as? [String: Any]) ?? [:]
                let events = includePermissionHook
                    ? ["UserPromptSubmit", "PreToolUse", "PostToolUse", "Notification", "Stop", "PermissionRequest"]
                    : ["UserPromptSubmit", "PreToolUse", "PostToolUse", "Notification", "Stop"]

                // Remove any prior LingYu hooks cleanly first
                for evName in ["UserPromptSubmit", "PreToolUse", "PostToolUse", "Notification", "Stop", "PermissionRequest"] {
                    if let arr = hooksObj[evName] as? [[String: Any]] {
                        let filtered = arr.filter { entry in
                            guard let data = try? JSONSerialization.data(withJSONObject: entry),
                                  let str = String(data: data, encoding: .utf8) else { return true }
                            return !str.contains("claude-hook.sh")
                        }
                        hooksObj[evName] = filtered
                    }
                }

                for evName in events {
                    guard hooksObj[evName] == nil || hooksObj[evName] is [[String: Any]] else {
                        reply("Claude Hooks 配置格式异常，已保留原文件")
                        return
                    }
                    var arr = (hooksObj[evName] as? [[String: Any]]) ?? []
                    let hookEntry: [String: Any] = [
                        "matcher": "",
                        "hooks": [
                            [
                                "type": "command",
                                "command": "\"\(hookScriptURL.path)\" \(evName)"
                            ]
                        ]
                    ]
                    arr.append(hookEntry)
                    hooksObj[evName] = arr
                }

                rootObj["hooks"] = hooksObj
                let outData = try JSONSerialization.data(withJSONObject: rootObj, options: [.prettyPrinted, .sortedKeys])
                try scriptContent.write(to: hookScriptURL, atomically: true, encoding: .utf8)
                try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hookScriptURL.path)

                try outData.write(to: settingsURL, options: .atomic)
                reply(nil)
            } catch {
                reply("安装失败：\(error.localizedDescription)")
            }
        }
    }

    @objc func uninstallClaudeCodeHooks(with reply: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            let realHome = self.realUserHomeDirectoryURL()
            let hookScriptURL = realHome.appendingPathComponent(".lingyu/claude-hook.sh")
            let settingsURL = realHome.appendingPathComponent(".claude/settings.json")

            try? fm.removeItem(at: hookScriptURL)

            if let existingData = try? Data(contentsOf: settingsURL),
               var rootObj = (try? JSONSerialization.jsonObject(with: existingData)) as? [String: Any],
               var hooksObj = rootObj["hooks"] as? [String: Any] {
                for evName in Array(hooksObj.keys) {
                    if let arr = hooksObj[evName] as? [[String: Any]] {
                        let filtered = arr.filter { entry in
                            guard let data = try? JSONSerialization.data(withJSONObject: entry),
                                  let str = String(data: data, encoding: .utf8) else { return true }
                            return !str.contains("claude-hook.sh")
                        }
                        if filtered.isEmpty {
                            hooksObj.removeValue(forKey: evName)
                        } else {
                            hooksObj[evName] = filtered
                        }
                    }
                }
                if hooksObj.isEmpty {
                    rootObj.removeValue(forKey: "hooks")
                } else {
                    rootObj["hooks"] = hooksObj
                }
                if let outData = try? JSONSerialization.data(withJSONObject: rootObj, options: [.prettyPrinted, .sortedKeys]) {
                    try? outData.write(to: settingsURL, options: .atomic)
                }
            }
            reply(true)
        }
    }

}
