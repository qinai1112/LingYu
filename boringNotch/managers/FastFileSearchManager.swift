//
//  FastFileSearchManager.swift
//  boringNotch
//
//  Hotkey-free, zero-idle global file search powered by macOS native Spotlight (via unsandboxed XPC helper).
//  Results support direct drag-out (sandbox-staged on hover/load), one-click Shelf stashing, and Finder reveal.
//

import AppKit
import Combine
import Foundation
import SwiftUI

enum FileSearchCategory: String, CaseIterable, Identifiable {
    case all = "all"
    case doc = "doc"
    case image = "image"
    case video = "video"
    case archive = "archive"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return "全部"
        case .doc: return "文档"
        case .image: return "图片"
        case .video: return "视频"
        case .archive: return "压缩包"
        }
    }
}

struct FastFileSearchResult: Identifiable, Equatable {
    let path: String
    let name: String
    let directory: String
    let sizeBytes: Int64
    let modifiedEpoch: Double
    let ext: String
    let isDirectory: Bool

    var id: String { path }

    var formattedSize: String {
        if isDirectory { return "文件夹" }
        return ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }
}

@MainActor
final class FastFileSearchManager: ObservableObject {
    static let shared = FastFileSearchManager()

    @Published var query: String = "" {
        didSet { scheduleSearch() }
    }
    @Published var category: FileSearchCategory = .all {
        didSet {
            if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                scheduleSearch(immediate: true)
            }
        }
    }
    @Published private(set) var results: [FastFileSearchResult] = []
    @Published private(set) var isSearching: Bool = false
    @Published var focusTrigger: UUID = UUID()
    @Published var isSearchActive: Bool = false
    @Published var wantsKeyboardFocus: Bool = false

    private var searchTask: Task<Void, Never>?
    private var stagedDragMap: [String: URL] = [:]
    private var iconCache: [String: NSImage] = [:]

    func icon(forPath path: String) -> NSImage {
        if let cached = iconCache[path] {
            return cached
        }
        let img = NSWorkspace.shared.icon(forFile: path)
        if iconCache.count > 160 {
            iconCache.removeAll(keepingCapacity: true)
        }
        iconCache[path] = img
        return img
    }

    private init() {}

    /// Invoked from the expanded top-bar 🔍 button — switches to Shelf and focuses search bar with zero hotkeys.
    func activateFromHeader() {
        isSearchActive = true
        withAnimation(.spring(response: 0.30, dampingFraction: 0.85)) {
            BoringViewCoordinator.shared.currentView = .shelf
        }
        activateNotchKeyboardFocus()
        focusTrigger = UUID()
    }

    func activateNotchKeyboardFocus() {
        NSApp.activate(ignoringOtherApps: true)
        for win in NSApp.windows where win.isVisible && win.level.rawValue >= NSWindow.Level.statusBar.rawValue {
            win.makeKey()
            break
        }
    }

    func clearSearch() {
        searchTask?.cancel()
        query = ""
        results = []
        isSearching = false
        isSearchActive = false
        wantsKeyboardFocus = false
    }

    func dragURL(for item: FastFileSearchResult) -> URL {
        if let staged = stagedDragMap[item.path], FileManager.default.fileExists(atPath: staged.path) {
            return staged
        }
        return URL(fileURLWithPath: item.path)
    }

    func prestageForDrag(_ item: FastFileSearchResult) {
        if let existing = stagedDragMap[item.path], FileManager.default.fileExists(atPath: existing.path) {
            return
        }
        let destDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LingYuSearchDrag", isDirectory: true)
        try? FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
        let path = item.path
        Task {
            if let staged = await XPCHelperClient.shared.prepareArchiveDragPath(sourcePath: path, destDir: destDir.path) {
                stagedDragMap[path] = URL(fileURLWithPath: staged)
            }
        }
    }

    func revealInFinder(_ item: FastFileSearchResult) {
        Task { _ = await XPCHelperClient.shared.lanTransferOpenPath(item.path, revealInFinder: true) }
    }

    func openItem(_ item: FastFileSearchResult) {
        Task { _ = await XPCHelperClient.shared.lanTransferOpenPath(item.path, revealInFinder: false) }
    }

    func addToShelf(_ item: FastFileSearchResult) {
        let url = dragURL(for: item)
        let provider = NSItemProvider(object: url as NSURL)
        ShelfStateViewModel.shared.load([provider])
    }

    private func scheduleSearch(immediate: Bool = false) {
        searchTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            results = []
            isSearching = false
            return
        }

        isSearching = true
        let cat = category.rawValue
        searchTask = Task { [weak self] in
            if !immediate {
                try? await Task.sleep(for: .milliseconds(140))
            }
            guard !Task.isCancelled, let self else { return }
            guard let json = await XPCHelperClient.shared.searchSpotlightFiles(query: trimmed, category: cat, limit: 28),
                  !Task.isCancelled
            else {
                self.isSearching = false
                return
            }

            guard let data = json.data(using: .utf8),
                  let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
            else {
                self.results = []
                self.isSearching = false
                return
            }

            let parsed: [FastFileSearchResult] = arr.compactMap { obj in
                guard let path = obj["path"] as? String, let name = obj["name"] as? String else { return nil }
                return FastFileSearchResult(
                    path: path,
                    name: name,
                    directory: (obj["directory"] as? String) ?? "",
                    sizeBytes: (obj["sizeBytes"] as? NSNumber)?.int64Value ?? 0,
                    modifiedEpoch: (obj["modifiedEpoch"] as? NSNumber)?.doubleValue ?? 0,
                    ext: (obj["ext"] as? String) ?? "",
                    isDirectory: (obj["isDirectory"] as? Bool) ?? false
                )
            }
            self.results = parsed
            self.isSearching = false

            // Pre-stage top 6 items for instant sandbox-safe drag-out
            for item in parsed.prefix(6) {
                self.prestageForDrag(item)
            }
        }
    }
}
