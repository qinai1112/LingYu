//
//  ArchivePreviewWindow.swift
//  boringNotch
//
//  V2 standalone centered dark frosted archive browser (1:1 Windows ArchivePreviewWindow):
//  - Directory breadcrumb navigation + instant live search across all entries
//  - Multi-select checkboxes for selective extraction (to original directory or Desktop)
//  - Single-file direct Drag-Out to Finder / WeChat / Desktop via sandbox-safe XPC on-demand extraction
//  - Inline password unlock & one-click 7-Zip setup if required.
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ArchivePreviewEntry: Identifiable, Equatable {
    let path: String
    let name: String
    let isDir: Bool
    let size: Int64
    let packedSize: Int64
    var id: String { path }

    var parentPath: String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[..<slash])
    }

    var fileExtension: String {
        URL(fileURLWithPath: name).pathExtension.lowercased()
    }
}

@MainActor
final class ArchivePreviewManager {
    static let shared = ArchivePreviewManager()

    private var activeController: ArchivePreviewWindowController?

    private init() {}

    func openPreview(archivePath: String, initialPassword: String = "") {
        activeController?.close()
        activeController = nil

        let controller = ArchivePreviewWindowController(
            archivePath: archivePath,
            initialPassword: initialPassword,
            onClosed: { [weak self] closed in
                if self?.activeController === closed {
                    self?.activeController = nil
                }
            }
        )
        activeController = controller
        controller.show()
    }

    func closeIfOpen() {
        activeController?.close()
        activeController = nil
    }
}

// MARK: - Window Controller

@MainActor
private final class ArchivePreviewWindowController: NSObject, NSWindowDelegate {
    private let window: NSWindow
    private let viewModel: ArchivePreviewViewModel
    private let onClosed: (ArchivePreviewWindowController) -> Void

    init(
        archivePath: String,
        initialPassword: String,
        onClosed: @escaping (ArchivePreviewWindowController) -> Void
    ) {
        self.onClosed = onClosed
        self.viewModel = ArchivePreviewViewModel(archivePath: archivePath, password: initialPassword)

        let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let winW: CGFloat = min(650, max(540, visible.width * 0.44))
        let winH: CGFloat = min(500, max(410, visible.height * 0.54))
        let frame = NSRect(
            x: round(visible.midX - winW / 2),
            y: round(visible.midY - winH / 2),
            width: winW,
            height: winH
        )

        let win = NSWindow(
            contentRect: frame,
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.isMovableByWindowBackground = true
        win.backgroundColor = NSColor(calibratedRed: 0.06, green: 0.07, blue: 0.09, alpha: 0.96)
        win.appearance = NSAppearance(named: .darkAqua)
        win.level = .floating
        win.minSize = NSSize(width: 500, height: 360)
        win.isReleasedWhenClosed = false
        self.window = win

        super.init()
        win.delegate = self

        let rootView = ArchivePreviewRootView(
            vm: viewModel,
            onClose: { [weak self] in self?.close() }
        )
        let hosting = NSHostingController(rootView: rootView)
        win.contentViewController = hosting
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        viewModel.loadEntries()
    }

    func close() {
        window.delegate = nil
        window.orderOut(nil)
        window.close()
        onClosed(self)
    }

    func windowWillClose(_ notification: Notification) {
        onClosed(self)
    }
}

// MARK: - ViewModel

@MainActor
private final class ArchivePreviewViewModel: ObservableObject {
    let archivePath: String
    var archiveName: String { URL(fileURLWithPath: archivePath).lastPathComponent }

    @Published var password: String
    @Published var searchText: String = ""
    @Published var currentFolder: String = ""
    @Published var isLoading: Bool = true
    @Published var errorMessage: String = ""
    @Published var errorCode: String = ""

    @Published var formatTag: String = ""
    @Published var totalFiles: Int = 0
    @Published var totalBytes: Int64 = 0
    @Published var packedBytes: Int64 = 0
    @Published var hasLegacyEncoding: Bool = false
    @Published var truncated: Bool = false

    @Published var allEntries: [ArchivePreviewEntry] = []
    @Published var selectedPaths: Set<String> = []
    @Published var statusBanner: String? = nil

    // Pre-staged single-file cache (entry.path -> sandbox-readable URL in temp dir)
    private var stagedFileCache: [String: URL] = [:]
    private var stagingInFlight: Set<String> = []

    init(archivePath: String, password: String) {
        self.archivePath = archivePath
        self.password = password
    }

    var breadcrumbs: [(title: String, folderPath: String)] {
        var list: [(String, String)] = [("根目录", "")]
        if currentFolder.isEmpty { return list }
        let parts = currentFolder.split(separator: "/").map(String.init)
        var acc = ""
        for p in parts {
            acc = acc.isEmpty ? p : "\(acc)/\(p)"
            list.append((p, acc))
        }
        return list
    }

    /// Synthesizes implicit folders if an archive omits explicit directory records.
    var visibleEntries: [ArchivePreviewEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !query.isEmpty {
            return allEntries
                .filter { $0.name.lowercased().contains(query) || $0.path.lowercased().contains(query) }
                .sorted { lhs, rhs in
                    if lhs.isDir != rhs.isDir { return lhs.isDir }
                    return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
                }
        }

        let prefix = currentFolder.isEmpty ? "" : "\(currentFolder)/"
        var folderMap: [String: (count: Int, bytes: Int64)] = [:]
        var directFiles: [ArchivePreviewEntry] = []

        for entry in allEntries {
            if !prefix.isEmpty && !entry.path.hasPrefix(prefix) { continue }
            let remainder = prefix.isEmpty ? entry.path : String(entry.path.dropFirst(prefix.count))
            guard !remainder.isEmpty else { continue }

            if let slashIdx = remainder.firstIndex(of: "/") {
                let childFolderName = String(remainder[..<slashIdx])
                let childFolderPath = prefix + childFolderName
                var stat = folderMap[childFolderPath] ?? (0, 0)
                if !entry.isDir {
                    stat.count += 1
                    stat.bytes += entry.size
                }
                folderMap[childFolderPath] = stat
            } else if entry.isDir {
                if folderMap[entry.path] == nil {
                    folderMap[entry.path] = (0, 0)
                }
            } else {
                directFiles.append(entry)
            }
        }

        var folderItems: [ArchivePreviewEntry] = folderMap.map { path, stat in
            ArchivePreviewEntry(
                path: path,
                name: URL(fileURLWithPath: path).lastPathComponent,
                isDir: true,
                size: stat.bytes,
                packedSize: Int64(stat.count)
            )
        }
        folderItems.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        directFiles.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return folderItems + directFiles
    }

    var selectedBytesLabel: String {
        var total: Int64 = 0
        for sel in selectedPaths {
            if let direct = allEntries.first(where: { $0.path == sel && !$0.isDir }) {
                total += direct.size
            } else {
                let pref = sel + "/"
                total += allEntries.filter { !$0.isDir && $0.path.hasPrefix(pref) }.reduce(0) { $0 + $1.size }
            }
        }
        return ArchiveManager.formatBytes(total)
    }

    func loadEntries() {
        isLoading = true
        errorMessage = ""
        errorCode = ""

        let path = archivePath
        let pwd = password
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let json = await XPCHelperClient.shared.listArchiveEntries(archivePath: path, password: pwd),
                  let data = json.data(using: .utf8),
                  let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                self.isLoading = false
                self.errorMessage = "无法连接到归档预览服务，请重试"
                return
            }

            guard (dict["ok"] as? Bool) == true else {
                self.isLoading = false
                self.formatTag = dict["format"] as? String ?? ""
                self.errorMessage = dict["error"] as? String ?? "读取压缩包内容失败"
                self.errorCode = dict["errorCode"] as? String ?? ""
                return
            }

            self.formatTag = dict["format"] as? String ?? ""
            self.totalFiles = dict["totalFiles"] as? Int ?? 0
            self.totalBytes = (dict["totalBytes"] as? NSNumber)?.int64Value ?? 0
            self.packedBytes = (dict["packedBytes"] as? NSNumber)?.int64Value ?? 0
            self.hasLegacyEncoding = dict["hasLegacyEncoding"] as? Bool ?? false
            self.truncated = dict["truncated"] as? Bool ?? false

            var parsed: [ArchivePreviewEntry] = []
            if let rawEntries = dict["entries"] as? [[String: Any]] {
                parsed.reserveCapacity(rawEntries.count)
                for item in rawEntries {
                    guard let p = item["path"] as? String, let n = item["name"] as? String else { continue }
                    let isDir = item["isDir"] as? Bool ?? false
                    let sz = (item["size"] as? NSNumber)?.int64Value ?? 0
                    let pk = (item["packedSize"] as? NSNumber)?.int64Value ?? 0
                    parsed.append(ArchivePreviewEntry(path: p, name: n, isDir: isDir, size: sz, packedSize: pk))
                }
            }
            self.allEntries = parsed
            self.isLoading = false
        }
    }

    func toggleSelection(_ path: String) {
        if selectedPaths.contains(path) {
            selectedPaths.remove(path)
        } else {
            selectedPaths.insert(path)
        }
    }

    func toggleSelectAllVisible() {
        let vis = visibleEntries.map(\.path)
        if !vis.isEmpty && vis.allSatisfy({ selectedPaths.contains($0) }) {
            vis.forEach { selectedPaths.remove($0) }
        } else {
            vis.forEach { selectedPaths.insert($0) }
        }
    }

    func prestageSingleFileIfSmall(_ entry: ArchivePreviewEntry) {
        guard !entry.isDir, entry.size <= 30_000_000 else { return }
        if stagedFileCache[entry.path] != nil || stagingInFlight.contains(entry.path) { return }
        stagingInFlight.insert(entry.path)

        let arch = archivePath
        let pwd = password
        let dest = FileManager.default.temporaryDirectory.path
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let extracted = await XPCHelperClient.shared.extractSingleArchiveEntry(
                archivePath: arch,
                password: pwd,
                entryPath: entry.path,
                destDir: dest
            ) {
                self.stagedFileCache[entry.path] = URL(fileURLWithPath: extracted)
            }
            self.stagingInFlight.remove(entry.path)
        }
    }

    func dragItemProvider(for entry: ArchivePreviewEntry) -> NSItemProvider {
        if let cached = stagedFileCache[entry.path], FileManager.default.fileExists(atPath: cached.path) {
            return NSItemProvider(object: cached as NSURL)
        }

        // On-demand fallback extraction when user drags immediately before hover pre-staging finishes
        let provider = NSItemProvider()
        provider.suggestedName = entry.name
        let arch = archivePath
        let pwd = password
        let entryPath = entry.path
        let dest = FileManager.default.temporaryDirectory.path
        let typeId = UTType(filenameExtension: entry.fileExtension)?.identifier ?? UTType.data.identifier

        provider.registerFileRepresentation(forTypeIdentifier: typeId, fileOptions: [], visibility: .all) { completion in
            Task {
                if let extracted = await XPCHelperClient.shared.extractSingleArchiveEntry(
                    archivePath: arch,
                    password: pwd,
                    entryPath: entryPath,
                    destDir: dest
                ) {
                    let fileURL = URL(fileURLWithPath: extracted)
                    await MainActor.run { [weak self] in
                        self?.stagedFileCache[entryPath] = fileURL
                    }
                    completion(fileURL, false, nil)
                } else {
                    completion(nil, false, NSError(domain: "ArchivePreview", code: 1))
                }
            }
            return nil
        }
        return provider
    }

    func extractSingleAndReveal(_ entry: ArchivePreviewEntry) {
        ArchiveManager.shared.extractPassword = password
        ArchiveManager.shared.startExtractSelected(
            archivePath: archivePath,
            entryPaths: [entry.path],
            password: password,
            toDesktop: false
        )
        showStatus("正在提取「\(entry.name)」到原目录…")
    }

    func extractSelected(toDesktop: Bool, onStarted: () -> Void) {
        let list = Array(selectedPaths)
        guard !list.isEmpty else { return }
        ArchiveManager.shared.extractPassword = password
        ArchiveManager.shared.startExtractSelected(
            archivePath: archivePath,
            entryPaths: list,
            password: password,
            toDesktop: toDesktop
        )
        onStarted()
    }

    private func showStatus(_ text: String) {
        statusBanner = text
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(2500))
            if self?.statusBanner == text {
                self?.statusBanner = nil
            }
        }
    }
}

// MARK: - SwiftUI Root View

private struct ArchivePreviewRootView: View {
    @ObservedObject var vm: ArchivePreviewViewModel
    @ObservedObject var archiveManager = ArchiveManager.shared
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().background(Color.white.opacity(0.08))

            if vm.isLoading {
                loadingState
            } else if !vm.errorMessage.isEmpty {
                errorState
            } else {
                breadcrumbBar
                entryListView
            }

            Divider().background(Color.white.opacity(0.08))
            footerBar
        }
        .background(Color(nsColor: NSColor(calibratedRed: 0.07, green: 0.08, blue: 0.10, alpha: 0.98)))
        .preferredColorScheme(.dark)
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "archivebox.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.effectiveAccent)

                VStack(alignment: .leading, spacing: 1.5) {
                    Text(vm.archiveName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    HStack(spacing: 6) {
                        if !vm.formatTag.isEmpty {
                            Text(vm.formatTag)
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.effectiveAccent.opacity(0.65)))
                        }
                        if !vm.isLoading && vm.errorMessage.isEmpty {
                            Text("共 \(vm.totalFiles) 个文件 · \(ArchiveManager.formatBytes(vm.totalBytes))")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.gray)
                        }
                        if vm.hasLegacyEncoding {
                            Text("已自动修中文编码")
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(.cyan)
                        }
                    }
                }
            }
            .padding(.leading, 60) // Clear macOS traffic lights cleanly

            Spacer(minLength: 8)

            // Search box
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(.gray)
                TextField("搜索包内文件名…", text: $vm.searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.white)
                if !vm.searchText.isEmpty {
                    Button {
                        vm.searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.gray)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(width: 185)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.white.opacity(0.08))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.12), lineWidth: 0.7))
            )
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var breadcrumbBar: some View {
        HStack(spacing: 4) {
            if !vm.searchText.trimmingCharacters(in: .whitespaces).isEmpty {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 10))
                    .foregroundStyle(Color.effectiveAccent)
                Text("搜索结果：匹配 \(vm.visibleEntries.count) 项")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(Array(vm.breadcrumbs.enumerated()), id: \.offset) { idx, crumb in
                            if idx > 0 {
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(.gray.opacity(0.7))
                            }
                            Button {
                                vm.currentFolder = crumb.folderPath
                            } label: {
                                Text(crumb.title)
                                    .font(.system(size: 11, weight: idx == vm.breadcrumbs.count - 1 ? .semibold : .regular))
                                    .foregroundStyle(idx == vm.breadcrumbs.count - 1 ? .white : .gray)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(
                                        RoundedRectangle(cornerRadius: 5)
                                            .fill(idx == vm.breadcrumbs.count - 1 ? Color.white.opacity(0.1) : Color.clear)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            Spacer()

            if let status = vm.statusBanner {
                Text(status)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.green)
                    .lineLimit(1)
            } else {
                Text("提示：直接按住任意文件可拖到微信 / 桌面")
                    .font(.system(size: 10))
                    .foregroundStyle(.gray.opacity(0.85))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(Color.white.opacity(0.03))
    }

    private var entryListView: some View {
        let items = vm.visibleEntries
        return Group {
            if items.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "tray")
                        .font(.system(size: 26, weight: .light))
                        .foregroundStyle(.gray)
                    Text(vm.searchText.isEmpty ? "此目录为空" : "没有找到匹配的文件")
                        .font(.system(size: 12))
                        .foregroundStyle(.gray)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(items) { entry in
                            entryRow(entry)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func entryRow(_ entry: ArchivePreviewEntry) -> some View {
        let isSelected = vm.selectedPaths.contains(entry.path)
        let isSearching = !vm.searchText.trimmingCharacters(in: .whitespaces).isEmpty

        return HStack(spacing: 8) {
            Button {
                vm.toggleSelection(entry.path)
            } label: {
                Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                    .font(.system(size: 13))
                    .foregroundStyle(isSelected ? Color.effectiveAccent : .gray.opacity(0.75))
            }
            .buttonStyle(.plain)

            Image(systemName: entry.isDir ? "folder.fill" : iconNameForExtension(entry.fileExtension))
                .font(.system(size: 13))
                .foregroundStyle(entry.isDir ? Color(nsColor: .systemBlue) : .white.opacity(0.82))
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 1) {
                Text(entry.name)
                    .font(.system(size: 12, weight: entry.isDir ? .medium : .regular))
                    .foregroundStyle(.white.opacity(0.95))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if isSearching && !entry.parentPath.isEmpty {
                    Text(entry.parentPath)
                        .font(.system(size: 9.5))
                        .foregroundStyle(.gray.opacity(0.8))
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            }

            Spacer(minLength: 8)

            Text(entry.isDir ? "\(entry.packedSize) 项 · \(ArchiveManager.formatBytes(entry.size))" : ArchiveManager.formatBytes(entry.size))
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.gray)

            if entry.isDir {
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.gray.opacity(0.65))
                    .frame(width: 46, alignment: .trailing)
            } else {
                HStack(spacing: 3) {
                    Image(systemName: "hand.draw")
                        .font(.system(size: 9))
                    Text("拖出")
                        .font(.system(size: 10, weight: .medium))
                }
                .foregroundStyle(.white.opacity(0.88))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    Capsule()
                        .fill(Color.white.opacity(0.09))
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.6))
                )
                .onDrag {
                    vm.dragItemProvider(for: entry)
                }
                .help("按住直接将此单个文件拖到微信、桌面或任意文件夹")
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5.5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isSelected ? Color.effectiveAccent.opacity(0.15) : Color.white.opacity(0.02))
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering && !entry.isDir {
                vm.prestageSingleFileIfSmall(entry)
            }
        }
        .onTapGesture(count: 2) {
            if entry.isDir {
                vm.searchText = ""
                vm.currentFolder = entry.path
            } else {
                vm.extractSingleAndReveal(entry)
            }
        }
        .onTapGesture(count: 1) {
            vm.toggleSelection(entry.path)
        }
        .conditionalModifier(!entry.isDir) { view in
            view.onDrag {
                vm.dragItemProvider(for: entry)
            }
        }
    }

    private var loadingState: some View {
        VStack(spacing: 10) {
            ProgressView()
                .controlSize(.regular)
            Text("正在读取压缩包内部目录…")
                .font(.system(size: 12))
                .foregroundStyle(.gray)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var errorState: some View {
        VStack(spacing: 12) {
            Image(systemName: vm.errorCode == "needsPassword" ? "lock.shield.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 28))
                .foregroundStyle(.orange)

            Text(vm.errorMessage)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 36)

            if vm.errorCode == "needsPassword" {
                HStack(spacing: 8) {
                    SecureField("输入压缩包密码并回车", text: $vm.password)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 220)
                        .onSubmit { vm.loadEntries() }

                    Button("解锁预览") {
                        vm.loadEntries()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color.effectiveAccent)
                }
            } else if vm.errorCode == "needs7zz" {
                Button("一键配置 7-Zip 完整引擎") {
                    onClose()
                    archiveManager.install7zzOneClick()
                }
                .buttonStyle(.borderedProminent)
                .tint(Color.effectiveAccent)
            } else {
                Button("重新加载") {
                    vm.loadEntries()
                }
                .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footerBar: some View {
        HStack(spacing: 8) {
            Button {
                vm.toggleSelectAllVisible()
            } label: {
                Text("全选当前")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.88))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Color.white.opacity(0.09)))
            }
            .buttonStyle(.plain)
            .disabled(vm.visibleEntries.isEmpty)

            if !vm.selectedPaths.isEmpty {
                Text("已勾选 \(vm.selectedPaths.count) 项 · \(vm.selectedBytesLabel)")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.effectiveAccent)
            }

            Spacer()

            Button {
                vm.extractSelected(toDesktop: true) {
                    onClose()
                }
            } label: {
                Text("提取所选到桌面")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Color.white.opacity(0.11)))
            }
            .buttonStyle(.plain)
            .disabled(vm.selectedPaths.isEmpty)

            Button {
                vm.extractSelected(toDesktop: false) {
                    onClose()
                }
            } label: {
                Text("提取所选到原目录")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(vm.selectedPaths.isEmpty ? Color.white.opacity(0.12) : Color.effectiveAccent))
            }
            .buttonStyle(.plain)
            .disabled(vm.selectedPaths.isEmpty)

            Button {
                onClose()
            } label: {
                Text("关闭")
                    .font(.system(size: 11))
                    .foregroundStyle(.gray)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Color.white.opacity(0.06)))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func iconNameForExtension(_ ext: String) -> String {
        switch ext {
        case "png", "jpg", "jpeg", "heic", "webp", "gif", "svg", "bmp", "tiff": return "photo"
        case "pdf": return "doc.richtext"
        case "doc", "docx", "rtf", "txt", "md": return "doc.text"
        case "xls", "xlsx", "csv": return "tablecells"
        case "ppt", "pptx": return "rectangle.on.rectangle"
        case "mp4", "mov", "mkv", "avi", "webm": return "film"
        case "mp3", "m4a", "wav", "flac", "ogg": return "waveform"
        case "zip", "7z", "rar", "tar", "gz", "xz": return "archivebox"
        case "swift", "cs", "py", "js", "ts", "json", "xml", "html", "css", "sh": return "chevron.left.forwardslash.chevron.right"
        default: return "doc"
        }
    }
}
