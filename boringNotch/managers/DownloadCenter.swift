import AppKit
import Foundation
import Defaults

struct FileDownload: Identifiable {
    let id = UUID()
    var url: URL
    var detail: String
    var running = true
    var ready = false
    var owned = false
    var progress: Double?
    let started = Date()
    var muted = false
    var retry: (() -> Void)?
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
                completed = completed || (!items[pos].muted && Date().timeIntervalSince(items[pos].started) >= 3)
            } else { items.remove(at: i) }
        }
        for url in added.keys where DownloadMatch.target(url) != nil {
            items.insert(FileDownload(url: url, detail: "浏览器临时文件 · 等待完成"), at: 0)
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

    private func publish(_ completed: Bool = false) {
        let active = items.filter { $0.running && !$0.muted }
        if notify && !active.isEmpty {
            if refresh == nil {
                refresh = Task {
                    defer { refresh = nil }
                    while notify && items.contains(where: { $0.running && !$0.muted }) {
                        try? await Task.sleep(for: .seconds(3))
                        publish()
                    }
                }
            }
        }
        let visible = active.filter { $0.owned || Date().timeIntervalSince($0.started) >= 3 }
        guard notify, completed || !visible.isEmpty else { LiveActivityHub.shared.removeExternal(id: hubID); return }
        let done = visible.isEmpty
        let ratio = visible.count == 1 ? visible.first?.progress : nil
        LiveActivityHub.shared.upsertExternal(LiveActivityItem(
            id: hubID, source: .localApi, priority: 49, status: done ? .success : .running,
            progress: ratio, isIndeterminate: !done && ratio == nil,
            title: done ? "文件下载完成" : "\(visible.count) 项下载 · \(visible.first?.detail ?? "")",
            compactText: done ? "已下载" : ratio.map { "↓ \(Int($0*100))%" } ?? "↓ \(visible.count)",
            icon: "download", actions: [LiveActivityAction(label:"下载中心",type:.callback,callbackId:"downloads:open",decision:"open")],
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
                        var text = String(format: "GitHub · %.1f MB · %.1f MB/s", Double(written)/1e6, rate/1e6)
                        if expected > 0 && written <= expected {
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
                }
            } catch {
                if let i = items.firstIndex(where: { $0.id == id }) {
                    items[i].detail = Task.isCancelled ? "已取消" : "拉包失败 · \(error.localizedDescription)"
                    items[i].retry = { [weak self] in
                        self?.items.removeAll { $0.id == id }
                        self?.download(request, to: dest)
                    }
                }
            }
            if let i = items.firstIndex(where: { $0.id == id }) { items[i].running = false; items[i].progress = nil }
            publish(done)
        }
    }
}
