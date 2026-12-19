import AppKit
import Foundation
import Defaults
import SQLite3

struct FileDownload: Identifiable {
    let id = UUID()
    var url: URL
    var detail: String
    var running = true
    var ready = false
    var owned = false
    var progress: Double?
    var receivedBytes: Int64 = 0
    var expectedBytes: Int64?
    var speedBytesPerSec: Double = 0
    var lastSampleBytes: Int64 = 0
    var lastSampleAt: Date = Date()
    let started = Date()
    var muted = false
    var retry: (() -> Void)?

    var displayName: String {
        let name = url.lastPathComponent
        let ext = url.pathExtension.lowercased()
        if ["crdownload", "part", "download"].contains(ext) {
            let stripped = (name as NSString).deletingPathExtension
            if !stripped.isEmpty { return stripped }
        }
        return name
    }
}

private enum DownloadTelemetry {
    static func formatSpeed(_ bps: Double) -> String {
        if bps >= 1_000_000 { return String(format: "%.1f MB/s", bps / 1_000_000) }
        if bps >= 1_000 { return String(format: "%.0f KB/s", bps / 1_000) }
        if bps >= 1 { return String(format: "%.0f B/s", bps) }
        return "0 B/s"
    }

    static func formatBytes(_ bytes: Int64) -> String {
        let d = Double(max(0, bytes))
        if d >= 1_000_000_000 { return String(format: "%.2f GB", d / 1_000_000_000) }
        if d >= 1_000_000 { return String(format: "%.1f MB", d / 1_000_000) }
        if d >= 1_000 { return String(format: "%.0f KB", d / 1_000) }
        return "\(max(0, bytes)) B"
    }

    static func probeBrowserFile(url: URL, targetURL: URL?) -> (received: Int64, expected: Int64?) {
        let ext = url.pathExtension.lowercased()
        // 1. Safari .download bundle: Info.plist carries exact bytes & total
        if ext == "download" {
            let plistURL = url.appendingPathComponent("Info.plist")
            if let data = try? Data(contentsOf: plistURL),
               let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
                let soFar = (dict["DownloadEntryProgressBytesSoFar"] as? NSNumber)?.int64Value ?? 0
                let total = (dict["DownloadEntryProgressTotalToLoad"] as? NSNumber)?.int64Value
                let validTotal = (total ?? 0) > 0 ? total : nil
                if soFar > 0 || validTotal != nil {
                    return (max(0, soFar), validTotal)
                }
            }
            // Fallback: sum regular files inside .download package
            if let children = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.fileSizeKey]) {
                let totalSize = children.reduce(Int64(0)) { acc, child in
                    guard child.lastPathComponent != "Info.plist" else { return acc }
                    let sz = (try? child.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    return acc + Int64(sz)
                }
                return (totalSize, nil)
            }
            return (0, nil)
        }

        // 2. Regular partial file (.crdownload / .part)
        var diskSize: Int64 = 0
        var st = stat()
        if stat(url.path, &st) == 0 {
            diskSize = Int64(st.st_size)
        }

        // 3. Chromium browsers (.crdownload): lightweight immutable read-only SQLite lookup for exact total_bytes
        if ext == "crdownload" {
            if let (dbReceived, dbTotal) = queryChromiumTotalBytes(currentPath: url.path, targetPath: targetURL?.path) {
                return (max(diskSize, dbReceived), dbTotal > 0 ? dbTotal : nil)
            }
        }
        return (diskSize, nil)
    }

    private static func queryChromiumTotalBytes(currentPath: String, targetPath: String?) -> (Int64, Int64)? {
        let appSupport = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let browserRoots = [
            "Microsoft Edge",
            "Google/Chrome",
            "BraveSoftware/Brave-Browser",
            "Arc/User Data",
            "Vivaldi",
            "Chromium"
        ]
        let profiles = ["Default", "Profile 1", "Profile 2"]

        // Collect existing History DBs sorted by most recently modified so we hit the active browser first
        var candidates: [(URL, Date)] = []
        for root in browserRoots {
            for profile in profiles {
                let dbURL = appSupport.appendingPathComponent("\(root)/\(profile)/History")
                if let vals = try? dbURL.resourceValues(forKeys: [.contentModificationDateKey]),
                   let mdate = vals.contentModificationDate {
                    candidates.append((dbURL, mdate))
                }
            }
        }
        candidates.sort { $0.1 > $1.1 }

        let sql = """
        SELECT received_bytes, total_bytes
        FROM downloads
        WHERE current_path = ?1 OR target_path = ?2
        ORDER BY start_time DESC
        LIMIT 1;
        """

        for (dbURL, _) in candidates.prefix(4) {
            let encodedPath = dbURL.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? dbURL.path
            let uri = "file:\(encodedPath)?mode=ro&immutable=1"
            var db: OpaquePointer?
            guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK,
                  let handle = db else {
                if let db { sqlite3_close(db) }
                continue
            }
            defer { sqlite3_close(handle) }

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let query = stmt else {
                continue
            }
            defer { sqlite3_finalize(query) }

            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            sqlite3_bind_text(query, 1, currentPath, -1, transient)
            sqlite3_bind_text(query, 2, targetPath ?? currentPath, -1, transient)

            if sqlite3_step(query) == SQLITE_ROW {
                let rec = sqlite3_column_int64(query, 0)
                let tot = sqlite3_column_int64(query, 1)
                if tot > 0 || rec > 0 {
                    return (rec, tot)
                }
            }
        }
        return nil
    }
}

enum DownloadMatch {
    // Directory records already include inode and file type. Avoid hundreds of per-file stat
    // calls on every rename, and normalize Safari .download bundles to a file-shaped key.
    static func entries(in root: URL) -> [URL: UInt64]? {
        guard let handle = opendir(root.path) else { return nil }
        defer { closedir(handle) }
        var result = [URL: UInt64]()
        while true {
            errno = 0
            guard let p = readdir(handle) else { return errno == 0 ? result : nil }
            let entry = p.pointee
            guard entry.d_type == DT_REG || entry.d_type == DT_DIR || entry.d_type == DT_UNKNOWN else { continue }
            let name = withUnsafePointer(to:&p.pointee.d_name) {
                $0.withMemoryRebound(to:CChar.self, capacity:Int(entry.d_namlen) + 1) { String(validatingUTF8:$0) }
            }
            guard let name, !name.hasPrefix(".") else { continue }
            let safari = name.lowercased().hasSuffix(".download")
            if entry.d_type == DT_DIR && !safari { continue }
            let url = root.appendingPathComponent(name,isDirectory:false)
            if entry.d_type == DT_UNKNOWN {
                guard let v = try? url.resourceValues(forKeys:[.isRegularFileKey,.isDirectoryKey,.isSymbolicLinkKey]),
                      v.isSymbolicLink != true, v.isRegularFile == true || (safari && v.isDirectory == true) else { continue }
            }
            result[url] = entry.d_ino
        }
    }

    static func target(_ url: URL) -> URL? {
        let ext = url.pathExtension.lowercased()
        guard ["crdownload","part","download"].contains(ext),
              !url.lastPathComponent.hasPrefix(".") else { return nil }
        return url.deletingLastPathComponent().appendingPathComponent((url.lastPathComponent as NSString).deletingPathExtension, isDirectory:false)
    }

    static func finished(_ temporary: URL, identity: UInt64, added: [URL: UInt64]) -> URL? {
        guard let target = target(temporary) else { return nil }
        let candidates = added.filter {
            self.target($0.key) == nil && !["tmp","partial"].contains($0.key.pathExtension.lowercased())
        }
        if candidates[target] != nil { return target }
        guard identity > 0 else { return nil }
        let matches = candidates.filter { $0.value == identity }
        return matches.count == 1 ? matches.first?.key : nil
    }
}

private final class ArtifactProgress: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let update: @Sendable (Int64, Int64) -> Void
    init(update: @escaping @Sendable (Int64, Int64) -> Void) { self.update = update }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        update(totalBytesWritten, totalBytesExpectedToWrite)
    }
}

@MainActor
final class DownloadCenter: ObservableObject {
    static let shared = DownloadCenter()
    @Published private(set) var items = [FileDownload]()
    @Published private(set) var status = "未开启"
    @Published var enabled = UserDefaults.standard.object(forKey: "lyWatchDownloads") as? Bool ?? true {
        didSet { UserDefaults.standard.set(enabled, forKey: "lyWatchDownloads"); restart() }
    }
    @Published var notify = UserDefaults.standard.object(forKey: "lyDownloadAlerts") as? Bool ?? true {
        didSet { UserDefaults.standard.set(notify, forKey: "lyDownloadAlerts"); publish() }
    }
    private var directory: URL?
    private var source: DispatchSourceFileSystemObject?
    private var snapshot: [URL: UInt64]?
    private var pending: Task<Void, Never>?
    private var refresh: Task<Void, Never>?
    private var jobs = [UUID: Task<Void, Never>]()
    private var scoped: URL?
    private var generation = 0
    private var dirty = false
    private let hubID = "local.downloads"

    func start() {
        LiveActivityHub.shared.registerCallbackHandler(prefix: "downloads:") { _,_ in FileWorkspace.show() }
        // Migrate the old default once. Users who opted out of monitoring stay opted out.
        if UserDefaults.standard.object(forKey: "lyWatchDownloads") == nil {
            let old = Bundle.main.bundleIdentifier.flatMap { UserDefaults.standard.persistentDomain(forName:$0) }
            enabled = old?["anomalyNetMonitorEnabled"] as? Bool ?? true
            Defaults[.anomalyNetMonitorEnabled] = false
        } else { restart() }
    }

    func choose(_ reset: Bool = false) {
        if reset { UserDefaults.standard.removeObject(forKey: "lyWatchFolder") }
        else {
            let picker = NSOpenPanel()
            picker.canChooseFiles = false; picker.canChooseDirectories = true
            guard picker.runModal() == .OK, let url = picker.url,
                  let bookmark = try? Bookmark(url: url) else { return }
            UserDefaults.standard.set(bookmark.data, forKey: "lyWatchFolder")
        }
        enabled = true
    }

    private func restart() {
        generation += 1
        source?.cancel(); source = nil
        pending?.cancel(); pending = nil; dirty = false; snapshot = nil
        scoped?.stopAccessingSecurityScopedResource(); scoped = nil
        items.removeAll { !$0.owned }; publish()
        guard enabled else { status = "已关闭"; return }
        if let data = UserDefaults.standard.data(forKey: "lyWatchFolder") {
            guard let folder = Bookmark(data: data).resolveURL() else { status = "请重新选择目录"; return }
            if folder.startAccessingSecurityScopedResource() { scoped = folder }
            directory = folder
        } else { directory = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first }
        guard let dir = directory else { status = "下载目录不可用"; return }
        let fd = open(dir.path, O_EVTONLY)
        guard fd >= 0 else { status = "请重新选择可访问的目录"; return }
        let watcher = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write,.rename,.delete,.revoke], queue: .main)
        watcher.setCancelHandler { close(fd) }
        let epoch = generation
        watcher.setEventHandler { [weak self] in
            guard let self, self.generation == epoch else { return }
            if let flags = self.source?.data, !flags.intersection([.rename,.delete,.revoke]).isEmpty {
                self.enabled = false
                self.status = "目录已移动，请重新选择"
            } else { self.scan() }
        }
        source = watcher; watcher.resume()
        scan()
    }

    // Only enumerate on changes to the selected directory. Coalesce bursts without losing the final event.
    private func scan() {
        guard let dir = directory else { return }
        guard pending == nil else { dirty = true; return }
        pending = Task {
            repeat {
                dirty = false
                if snapshot != nil { try? await Task.sleep(for: .milliseconds(180)) }
                guard !Task.isCancelled else { return }
                let files = await Task.detached(priority: .utility) { () -> [URL: UInt64]? in
                    DownloadMatch.entries(in: dir)
                }.value
                guard !Task.isCancelled else { return }
                if let files {
                    status = "监听中 · " + dir.lastPathComponent
                    reconcile(files)
                } else { status = "读取失败，请重新选择目录" }
            } while dirty
            pending = nil
        }
    }

    private func reconcile(_ files: [URL: UInt64]) {
        defer { snapshot = files }
        guard let old = snapshot else { return }
        let added = files.filter { old[$0.key] != $0.value }
        var completed = false
        for (url, num) in old where files[url] != num {
            guard let i = items.firstIndex(where: { !$0.owned && $0.url == url && $0.running }) else { continue }
            if let target = DownloadMatch.finished(url, identity: num, added: added) {
                items.removeAll { $0.ready && $0.url == target }
                guard let pos = items.firstIndex(where: { $0.url == url && $0.running }) else { continue }
                items[pos].url = target; items[pos].running = false; items[pos].ready = true
                items[pos].detail = "下载完成"
                let shouldNotify = !items[pos].muted && Date().timeIntervalSince(items[pos].started) >= 3
                completed = completed || shouldNotify
                if shouldNotify {
                    let doneId = items[pos].id.uuidString
                    let displayName = target.lastPathComponent
                    ActionFeedbackCenter.shared.reportSuccess(
                        id: "download.\(doneId)",
                        title: "下载完成 · \(displayName)",
                        primaryAction: ActionFeedbackAction(label: "查看", accessibilityLabel: "在访达中查看已下载文件") {
                            NSWorkspace.shared.activateFileViewerSelecting([target])
                        },
                        mirrorToClosedNotch: false
                    )
                }
            } else { items.remove(at: i) }
        }
        for url in added.keys where DownloadMatch.target(url) != nil {
            items.insert(FileDownload(url: url, detail: "正在准备下载…"), at: 0)
        }
        prune(); publish(completed)
    }

    func prune(clear: Bool = false) {
        var count = 0
        items.removeAll {
            if $0.running { return false }
            count += 1
            return clear || count > 50 || Date().timeIntervalSince($0.started) > 86400
        }
    }

    func mute() {
        for i in items.indices where items[i].running { items[i].muted = true }
        publish()
    }
    func cancel(_ id: UUID) { jobs[id]?.cancel() }

    private func sampleActiveBrowserDownloads() async {
        let start = ProcessInfo.processInfo.systemUptime
        RuntimeDiagnostics.shared.recordTimerCallback()
        let targets: [(UUID, URL, URL?)] = items
            .filter { $0.running && !$0.owned && !$0.muted }
            .map { ($0.id, $0.url, DownloadMatch.target($0.url)) }
        guard !targets.isEmpty else { return }

        let results = await Task.detached(priority: .utility) { () -> [(UUID, Int64, Int64?)] in
            targets.map { id, url, target in
                let probed = DownloadTelemetry.probeBrowserFile(url: url, targetURL: target)
                return (id, probed.received, probed.expected)
            }
        }.value

        let now = Date()
        for (id, received, expected) in results {
            guard let i = items.firstIndex(where: { $0.id == id && $0.running && !$0.owned }) else { continue }
            let dt = max(0.25, now.timeIntervalSince(items[i].lastSampleAt))
            let delta = max(Int64(0), received - items[i].lastSampleBytes)
            let instantRate = Double(delta) / dt
            if items[i].lastSampleBytes == 0 && received > 0 && items[i].speedBytesPerSec == 0 {
                // First sample after detecting an already-in-progress file: seed baseline without fake spike
                items[i].speedBytesPerSec = 0
            } else if instantRate > 0 {
                items[i].speedBytesPerSec = items[i].speedBytesPerSec > 0
                    ? (items[i].speedBytesPerSec * 0.45 + instantRate * 0.55)
                    : instantRate
            } else {
                // Decay smoothly to 0 B/s when stalled
                items[i].speedBytesPerSec = items[i].speedBytesPerSec < 8_000 ? 0 : items[i].speedBytesPerSec * 0.35
            }
            items[i].lastSampleBytes = received
            items[i].lastSampleAt = now
            items[i].receivedBytes = received
            if let exp = expected, exp > 0 {
                items[i].expectedBytes = exp
                items[i].progress = min(1.0, max(0.0, Double(received) / Double(exp)))
            } else if let prevExp = items[i].expectedBytes, prevExp > 0 {
                items[i].progress = min(1.0, max(0.0, Double(received) / Double(prevExp)))
            }

            let speedStr = DownloadTelemetry.formatSpeed(items[i].speedBytesPerSec)
            if let exp = items[i].expectedBytes, exp > 0 {
                let pct = Int(round((items[i].progress ?? 0) * 100))
                items[i].detail = "\(pct)% · \(DownloadTelemetry.formatBytes(received)) / \(DownloadTelemetry.formatBytes(exp)) · \(speedStr)"
            } else if received > 0 {
                items[i].detail = "\(DownloadTelemetry.formatBytes(received)) · \(speedStr)"
            } else {
                items[i].detail = "正在下载 · \(speedStr)"
            }
        }
        let elapsedMs = (ProcessInfo.processInfo.systemUptime - start) * 1000.0
        RuntimeDiagnostics.shared.recordModuleExecution(
            id: "download.probe",
            displayName: "下载检测",
            localMs: elapsedMs,
            totalMs: elapsedMs,
            includesExternalWait: false
        )
    }

    private func publish(_ completed: Bool = false) {
        if completed { BoringViewCoordinator.shared.resultReady(.shelf) }
        let active = items.filter { $0.running && !$0.muted }
        if notify && !active.isEmpty {
            if refresh == nil {
                refresh = Task { [weak self] in
                    defer { self?.refresh = nil }
                    while let self, self.notify, self.items.contains(where: { $0.running && !$0.muted }) {
                        await self.sampleActiveBrowserDownloads()
                        self.publish()
                        try? await Task.sleep(for: .seconds(1))
                    }
                }
            }
        }
        let visible = active.filter { $0.owned || $0.receivedBytes > 512_000 || Date().timeIntervalSince($0.started) >= 1.5 }
        guard notify, completed || !visible.isEmpty else { LiveActivityHub.shared.removeExternal(id: hubID); return }
        let done = visible.isEmpty
        let primary = visible.first
        let ratio = visible.count == 1 ? primary?.progress : nil

        let titleText: String
        let compactLabel: String
        if done {
            titleText = "文件下载完成"
            compactLabel = "已完成"
        } else if let first = primary {
            let name = first.displayName
            titleText = visible.count > 1 ? "\(visible.count) 项 · \(name)" : name
            let speedStr = DownloadTelemetry.formatSpeed(first.speedBytesPerSec)
            if let r = ratio {
                let pct = Int(round(min(1.0, max(0.0, r)) * 100))
                compactLabel = "\(pct)% · \(speedStr)"
            } else if first.receivedBytes > 0 {
                compactLabel = "\(DownloadTelemetry.formatBytes(first.receivedBytes)) · \(speedStr)"
            } else {
                compactLabel = speedStr
            }
        } else {
            titleText = "正在下载"
            compactLabel = "↓ \(visible.count)"
        }

        LiveActivityHub.shared.upsertExternal(LiveActivityItem(
            id: hubID, source: .localApi, priority: 49, status: done ? .success : .running,
            progress: ratio, isIndeterminate: !done && ratio == nil,
            title: titleText,
            compactText: compactLabel,
            icon: "download",
            accentHex: done ? "#22C55E" : "#38BDF8",
            actions: [LiveActivityAction(label: "下载中心", type: .callback, callbackId: "downloads:open", decision: "open")],
            expiresAt: Date().addingTimeInterval(done ? 5 : 10), dismissible: true))
    }

    func download(_ request: URLRequest, to dest: URL) {
        guard !items.contains(where: { $0.url == dest && $0.running }) else { return }
        let entry = FileDownload(url: dest, detail: "GitHub · 正在连接", owned: true)
        let id = entry.id
        items.insert(entry, at: 0); publish()
        jobs[id] = Task {
            defer { jobs[id] = nil; prune() }
            let began = Date()
            var done = false
            do {
                var lastUpdate = Date.distantPast
                let delegate = ArtifactProgress { written, expected in
                    Task { @MainActor [weak self] in
                        guard let self, let i = self.items.firstIndex(where: { $0.id == id && $0.running }),
                              Date().timeIntervalSince(lastUpdate) >= 0.5 else { return }
                        lastUpdate = Date()
                        let seconds = max(0.1, Date().timeIntervalSince(began))
                        let rate = Double(written)/seconds
                        self.items[i].receivedBytes = written
                        self.items[i].speedBytesPerSec = rate
                        var text = String(format: "GitHub · %.1f MB · %@", Double(written)/1e6, DownloadTelemetry.formatSpeed(rate))
                        if expected > 0 && written <= expected {
                            self.items[i].expectedBytes = expected
                            self.items[i].progress = Double(written)/Double(expected)
                            if seconds >= 2 && rate > 0 { text += String(format:" · 约 %.0f 秒",Double(expected-written)/rate) }
                        }
                        self.items[i].detail = text
                    }
                }
                let (tmp, response) = try await URLSession.shared.download(for: request, delegate: delegate)
                try Task.checkCancellation()
                guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else { throw URLError(.badServerResponse) }
                var output = dest, suffix = 1
                while FileManager.default.fileExists(atPath: output.path) {
                    output = dest.deletingPathExtension().appendingPathExtension("\(suffix).zip"); suffix += 1
                }
                try FileManager.default.moveItem(at: tmp, to: output)
                if let i = items.firstIndex(where: { $0.id == id }) {
                    items[i].url = output; items[i].detail = "GitHub · 已完成"
                    items[i].ready = true; done = !items[i].muted
                    if done {
                        ActionFeedbackCenter.shared.reportSuccess(
                            id: "download.\(id.uuidString)",
                            title: "下载完成 · \(output.lastPathComponent)",
                            primaryAction: ActionFeedbackAction(label: "查看", accessibilityLabel: "在访达中查看下载文件") {
                                NSWorkspace.shared.activateFileViewerSelecting([output])
                            },
                            mirrorToClosedNotch: false
                        )
                    }
                }
            } catch {
                if let i = items.firstIndex(where: { $0.id == id }) {
                    let isCancel = Task.isCancelled
                    items[i].detail = isCancel ? "已取消" : "拉包失败 · \(error.localizedDescription)"
                    items[i].retry = { [weak self] in
                        self?.items.removeAll { $0.id == id }
                        self?.download(request, to: dest)
                    }
                    if !isCancel {
                        ActionFeedbackCenter.shared.reportError(
                            id: "download.\(id.uuidString)",
                            title: "下载失败 · \(dest.lastPathComponent)",
                            detail: error.localizedDescription,
                            retryAction: ActionFeedbackAction(label: "重试", accessibilityLabel: "重试下载任务") { [weak self] in
                                self?.items.removeAll { $0.id == id }
                                self?.download(request, to: dest)
                            }
                        )
                    }
                }
            }
            if let i = items.firstIndex(where: { $0.id == id }) { items[i].running = false; items[i].progress = nil }
            publish(done)
        }
    }
}
