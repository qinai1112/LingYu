//
//  ScreenshotManager.swift
//  boringNotch
//
//  Captures system screenshots via BoringNotchXPCHelper and pulls them into the notch.
//

import AppKit
import Combine
import Defaults
import Foundation
import ImageIO
import SwiftUI

struct ScreenshotItem: Identifiable, Hashable {
    let id: String
    let url: URL
    let fileName: String
    let createdAt: Date

    var displayName: String {
        url.deletingPathExtension().lastPathComponent
    }
}

enum ScreenshotIngestionPhase: Equatable {
    case idle
    case appearing
    case holding
    case sucking
}

@MainActor
final class ScreenshotManager: ObservableObject {
    static let shared = ScreenshotManager()

    @Published private(set) var items: [ScreenshotItem] = []
    @Published private(set) var thumbnailRevision: Int = 0
    @Published private(set) var isCapturing: Bool = false
    @Published private(set) var isTakingScreenshot: Bool = false
    @Published var latestIngestedItem: ScreenshotItem?
    @Published var latestIngestedThumbnail: NSImage?
    @Published var ingestionPhase: ScreenshotIngestionPhase = .idle

    var cachedItemCount: Int { thumbnailCache.count }
    var estimatedCacheBytes: UInt64 { UInt64(thumbnailCache.bytes) }
    func purgeDerivedCache() { thumbnailCache.removeAll() }
    private let thumbnailCache = MediaThumbCache(megabytes: 18)
    private var pollingTask: Task<Void, Never>?
    private var ingestionTask: Task<Void, Never>?
    private var defaultsCancellable: AnyCancellable?
    private var maxCountCancellable: AnyCancellable?
    private var inFlightFileNames: Set<String> = []
    private var isStarted: Bool = false

    static let supportedExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "tiff", "tif", "gif", "webp"]

    var screenshotsDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = appSupport
            .appendingPathComponent("boringNotch", isDirectory: true)
            .appendingPathComponent("Screenshots", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    var screenshotsTrashStagingDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = appSupport
            .appendingPathComponent("boringNotch", isDirectory: true)
            .appendingPathComponent("TrashStaging", isDirectory: true)
            .appendingPathComponent("Screenshots", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    var isShowingIngestion: Bool {
        ingestionPhase != .idle && latestIngestedItem != nil
    }

    private init() {
        loadSavedScreenshots()
        SafeFileUndoManager.shared.retireOrphans(in: screenshotsTrashStagingDirectory)
        maxCountCancellable = Defaults.publisher(.screenshotMaxCount)
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.loadSavedScreenshots()
            }
    }



    // MARK: - Lifecycle

    func start() {
        guard !isStarted else { return }
        isStarted = true

        loadSavedScreenshots()

        defaultsCancellable = Defaults.publisher(.enableScreenshotCapture)
            .removeDuplicates { $0.newValue == $1.newValue }
            .sink { [weak self] change in
                Task { @MainActor in
                    await self?.applyCaptureSetting(change.newValue)
                }
            }

        Task { @MainActor in
            await applyCaptureSetting(Defaults[.enableScreenshotCapture])
        }
    }

    func setCaptureEnabled(_ enabled: Bool) {
        Defaults[.enableScreenshotCapture] = enabled
    }

    /// Triggers macOS native interactive crosshair screenshot (`screencapture -i`),
    /// collapses the notch cleanly first, and ingests the captured PNG directly into the notch
    /// without cluttering the Desktop (works whether system screenshot capture is ON or OFF).
    func startInteractiveScreenshot() {
        guard !isTakingScreenshot else { return }
        isTakingScreenshot = true

        // Collapse notch cleanly before showing crosshair
        NotificationCenter.default.post(name: .closeNotchForRecording, object: nil)

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isTakingScreenshot = false }

            // Allow notch collapse animation to finish so it never covers the top area
            try? await Task.sleep(for: .milliseconds(260))

            guard let data = await XPCHelperClient.shared.captureInteractiveScreenshot(),
                  !data.isEmpty else {
                return
            }

            let df = DateFormatter()
            df.dateFormat = "yyyy-MM-dd HH.mm.ss"
            let fileName = "截屏 \(df.string(from: Date())).png"

            guard let savedURL = self.saveLocally(fileName: fileName, data: data) else {
                return
            }

            let item = ScreenshotItem(
                id: savedURL.lastPathComponent,
                url: savedURL,
                fileName: savedURL.lastPathComponent,
                createdAt: Date()
            )

            let thumb = await self.generateThumbnail(for: savedURL, maxPixelSize: 420)
            if let thumb {
                self.thumbnailCache[savedURL] = thumb
            }

            withAnimation(.spring(response: 0.36, dampingFraction: 0.82)) {
                self.items.removeAll { $0.id == item.id }
                self.items.insert(item, at: 0)
                BoringViewCoordinator.shared.resultReady(.screenshots, mode: "screenshots")
            }

            self.enforceMaxCount()

            if Defaults[.screenshotAutoCopy] {
                self.copyToClipboard(item)
            }

            if Defaults[.screenshotShowIngestionAnimation] {
                self.triggerIngestionAnimation(for: item, thumbnail: thumb)
            }
        }
    }

    /// Saves a freshly generated PNG (e.g. from Scrolling Screenshot) directly into the notch gallery,
    /// copies it to the system clipboard, and triggers the ingestion animation.
    @discardableResult
    func ingestGeneratedPNG(_ data: Data, prefix: String = "长截图", alwaysCopyToClipboard: Bool = true) async -> ScreenshotItem? {
        guard !data.isEmpty else { return nil }
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let fileName = "\(prefix) \(df.string(from: Date())).png"

        guard let savedURL = saveLocally(fileName: fileName, data: data) else {
            return nil
        }

        let item = ScreenshotItem(
            id: savedURL.lastPathComponent,
            url: savedURL,
            fileName: savedURL.lastPathComponent,
            createdAt: Date()
        )

        let thumb = await generateThumbnail(for: savedURL, maxPixelSize: 480)
        if let thumb {
            thumbnailCache[savedURL] = thumb
        }

        withAnimation(.spring(response: 0.36, dampingFraction: 0.82)) {
            items.removeAll { $0.id == item.id }
            items.insert(item, at: 0)
            BoringViewCoordinator.shared.resultReady(.screenshots, mode: "screenshots")
        }

        enforceMaxCount()

        if alwaysCopyToClipboard || Defaults[.screenshotAutoCopy] {
            copyToClipboard(item)
        }

        if Defaults[.screenshotShowIngestionAnimation] {
            triggerIngestionAnimation(for: item, thumbnail: thumb)
        }

        return item
    }

    private func applyCaptureSetting(_ enabled: Bool) async {
        if enabled {
            let ok = await XPCHelperClient.shared.enableScreenshotCapture(true)
            isCapturing = ok
            if ok {
                startPolling()
            } else {
                stopPolling()
            }
        } else {
            stopPolling()
            _ = await XPCHelperClient.shared.enableScreenshotCapture(false)
            isCapturing = false
        }
    }

    func stopAndRestoreSynchronously() {
        pollingTask?.cancel()
        pollingTask = nil
        ingestionTask?.cancel()
        ingestionTask = nil
        if isCapturing || Defaults[.enableScreenshotCapture] {
            XPCHelperClient.shared.restoreScreenshotCaptureSynchronously()
            isCapturing = false
        }
    }

    // MARK: - Polling & Ingestion

    private func startPolling() {
        pollingTask?.cancel()
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                if let self {
                    await self.pollOnce()
                }
                guard !Task.isCancelled else { return }
                let observed = await XPCHelperClient.shared.waitForCaptureChange()
                try? await Task.sleep(for: .milliseconds(observed && self?.pendingRemoval.isEmpty == true ? 240 : 2000))
            }
        }
    }

    private func stopPolling() {
        pollingTask?.cancel()
        pollingTask = nil
    }

    private var pendingRemoval: [String: URL] = [:]

    private func pollOnce() async {
        let pendingNames = await XPCHelperClient.shared.listPendingScreenshots()
        guard !Task.isCancelled, !pendingNames.isEmpty else { return }

        pendingRemoval = pendingRemoval.filter { pendingNames.contains($0.key) }
        for name in pendingNames {
            guard !inFlightFileNames.contains(name) else { continue }
            inFlightFileNames.insert(name)
            defer { inFlightFileNames.remove(name) }

            guard let data = await XPCHelperClient.shared.readPendingScreenshot(name),
                  !data.isEmpty else {
                continue
            }

            if let saved = pendingRemoval[name], (try? Data(contentsOf: saved, options: .mappedIfSafe)) == data {
                if await XPCHelperClient.shared.removePendingScreenshot(name) { pendingRemoval[name] = nil }
                continue
            }
            guard let savedURL = saveLocally(fileName: name, data: data) else {
                continue
            }

            if await XPCHelperClient.shared.removePendingScreenshot(name) {
                pendingRemoval[name] = nil
            } else { pendingRemoval[name] = savedURL }

            let item = ScreenshotItem(
                id: savedURL.lastPathComponent,
                url: savedURL,
                fileName: savedURL.lastPathComponent,
                createdAt: Date()
            )

            let thumb = await generateThumbnail(for: savedURL, maxPixelSize: 420)
            if let thumb {
                thumbnailCache[savedURL] = thumb
            }

            withAnimation(.spring(response: 0.36, dampingFraction: 0.82)) {
                items.removeAll { $0.id == item.id }
                items.insert(item, at: 0)
                BoringViewCoordinator.shared.resultReady(.screenshots, mode: "screenshots")
            }

            enforceMaxCount()

            if Defaults[.screenshotAutoCopy] {
                copyToClipboard(item)
            }

            if Defaults[.screenshotShowIngestionAnimation] {
                triggerIngestionAnimation(for: item, thumbnail: thumb)
            }
        }
    }

    @discardableResult
    func addProcessedImage(data: Data, suggestedFileName: String) async -> ScreenshotItem? {
        guard let savedURL = saveLocally(fileName: suggestedFileName, data: data) else {
            return nil
        }

        let item = ScreenshotItem(
            id: savedURL.lastPathComponent,
            url: savedURL,
            fileName: savedURL.lastPathComponent,
            createdAt: Date()
        )

        let thumb = await generateThumbnail(for: savedURL, maxPixelSize: 420)
        if let thumb {
            thumbnailCache[savedURL] = thumb
        }

        withAnimation(.spring(response: 0.36, dampingFraction: 0.82)) {
            items.removeAll { $0.id == item.id }
            items.insert(item, at: 0)
            BoringViewCoordinator.shared.resultReady(.screenshots, mode: "screenshots")
        }
        enforceMaxCount()
        return item
    }

    private func saveLocally(fileName: String, data: Data) -> URL? {
        let fm = FileManager.default
        let dir = screenshotsDirectory
        let safeName = URL(fileURLWithPath: fileName).lastPathComponent
        let baseURL = dir.appendingPathComponent(safeName)
        let ext = baseURL.pathExtension
        let stem = baseURL.deletingPathExtension().lastPathComponent

        var targetURL = baseURL
        var counter = 1
        while fm.fileExists(atPath: targetURL.path) {
            let candidate = ext.isEmpty ? "\(stem) (\(counter))" : "\(stem) (\(counter)).\(ext)"
            targetURL = dir.appendingPathComponent(candidate)
            counter += 1
        }

        do {
            try data.write(to: targetURL, options: .atomic)
            return targetURL
        } catch {
            NSLog("❌ Failed to save screenshot locally: \(error.localizedDescription)")
            return nil
        }
    }

    /// Display-only cap: keeps all favorited screenshots plus the newest `screenshotMaxCount` items in LingYu's UI
    /// without ever deleting or moving older files on disk.
    private func applyDisplayLimit(_ sortedItems: [ScreenshotItem]) -> [ScreenshotItem] {
        let limit = max(5, Defaults[.screenshotMaxCount])
        guard sortedItems.count > limit else { return sortedItems }
        var kept: [ScreenshotItem] = []
        var nonFavCount = 0
        for item in sortedItems {
            if MediaCatalog.shared.isFavorite(item.url) {
                kept.append(item)
            } else if nonFavCount < limit {
                kept.append(item)
                nonFavCount += 1
            }
        }
        return kept
    }

    private func enforceMaxCount() {
        items = applyDisplayLimit(items)
    }

    func loadSavedScreenshots() {
        let fm = FileManager.default
        let dir = screenshotsDirectory
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey, .creationDateKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        var loaded: [ScreenshotItem] = []
        for url in urls {
            let ext = url.pathExtension.lowercased()
            guard Self.supportedExtensions.contains(ext) else { continue }
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .creationDateKey, .contentModificationDateKey])
            guard values?.isRegularFile == true else { continue }
            let date = values?.creationDate ?? values?.contentModificationDate ?? Date()
            loaded.append(ScreenshotItem(id: url.lastPathComponent, url: url, fileName: url.lastPathComponent, createdAt: date))
        }

        loaded.sort { $0.createdAt > $1.createdAt }
        items = applyDisplayLimit(loaded)
    }

    // MARK: - Ingestion ("Sucked into Notch") Animation

    func triggerIngestionAnimation(for item: ScreenshotItem, thumbnail: NSImage?) {
        ingestionTask?.cancel()
        latestIngestedItem = item
        latestIngestedThumbnail = thumbnail ?? thumbnailCache[item.url] ?? NSImage(contentsOf: item.url)

        withAnimation(.spring(response: 0.34, dampingFraction: 0.78)) {
            ingestionPhase = .appearing
        }

        ingestionTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(220))
            guard let self, !Task.isCancelled else { return }
            withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) {
                self.ingestionPhase = .holding
            }

            try? await Task.sleep(for: .milliseconds(1250))
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.38)) {
                self.ingestionPhase = .sucking
            }

            try? await Task.sleep(for: .milliseconds(420))
            guard !Task.isCancelled else { return }
            withAnimation(.spring(response: 0.38, dampingFraction: 0.9)) {
                self.ingestionPhase = .idle
                self.latestIngestedItem = nil
                self.latestIngestedThumbnail = nil
            }
        }
    }

    func dismissIngestionImmediately() {
        ingestionTask?.cancel()
        ingestionTask = nil
        withAnimation(.smooth(duration: 0.2)) {
            ingestionPhase = .idle
            latestIngestedItem = nil
            latestIngestedThumbnail = nil
        }
    }

    // MARK: - Thumbnails

    func thumbnail(for item: ScreenshotItem) -> NSImage? {
        thumbnailCache[item.url]
    }

    func loadThumbnailIfNeeded(for item: ScreenshotItem) async -> NSImage? {
        if let cached = thumbnailCache[item.url] {
            return cached
        }
        let image = await generateThumbnail(for: item.url, maxPixelSize: 420)
        if let image {
            thumbnailCache[item.url] = image
        }
        return image
    }

    private nonisolated func generateThumbnail(for url: URL, maxPixelSize: Int) async -> NSImage? {
        await Task.detached(priority: .userInitiated) {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
            ]
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                return NSImage(contentsOf: url)
            }
            return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        }.value
    }

    // MARK: - User Actions

    func copyToClipboard(_ item: ScreenshotItem) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()

        let pbItem = NSPasteboardItem()
        if let data = try? Data(contentsOf: item.url) {
            if item.url.pathExtension.lowercased() == "png" {
                pbItem.setData(data, forType: .png)
            } else if let img = NSImage(data: data), let tiff = img.tiffRepresentation,
                      let bitmap = NSBitmapImageRep(data: tiff),
                      let png = bitmap.representation(using: .png, properties: [:]) {
                pbItem.setData(png, forType: .png)
            }
        }
        pbItem.setString(item.url.absoluteString, forType: .fileURL)
        pasteboard.writeObjects([pbItem])
    }

    func saveToDesktop(_ item: ScreenshotItem) async -> Bool {
        let start = ProcessInfo.processInfo.systemUptime
        guard let data = try? Data(contentsOf: item.url) else {
            ActionFeedbackCenter.shared.reportError(
                id: "screenshot.save.\(item.id)",
                title: "保存截图失败：无法读取原文件"
            )
            return false
        }
        let savedPath = await XPCHelperClient.shared.saveScreenshotToDesktop(fileName: item.fileName, data: data)
        let elapsedMs = (ProcessInfo.processInfo.systemUptime - start) * 1000.0
        RuntimeDiagnostics.shared.recordModuleExecution(
            id: "screenshot.save",
            displayName: "截图处理",
            localMs: elapsedMs,
            totalMs: elapsedMs,
            includesExternalWait: true
        )
        if let savedPath {
            let destURL = URL(fileURLWithPath: savedPath)
            ActionFeedbackCenter.shared.reportSuccess(
                id: "screenshot.save.\(item.id)",
                title: "已保存到桌面",
                primaryAction: ActionFeedbackAction(label: "查看", accessibilityLabel: "在访达中查看截图") {
                    NSWorkspace.shared.activateFileViewerSelecting([destURL])
                }
            )
            return true
        } else {
            ActionFeedbackCenter.shared.reportError(
                id: "screenshot.save.\(item.id)",
                title: "保存到桌面失败",
                retryAction: ActionFeedbackAction(label: "重试", accessibilityLabel: "重试保存截图到桌面") { [weak self] in
                    _ = await self?.saveToDesktop(item)
                }
            )
            return false
        }
    }

    func revealInFinder(_ item: ScreenshotItem) {
        NSWorkspace.shared.activateFileViewerSelecting([item.url])
    }

    func openFile(_ item: ScreenshotItem) {
        NSWorkspace.shared.open(item.url)
    }

    func openScreenshotsFolder() {
        NSWorkspace.shared.open(screenshotsDirectory)
    }

    func replaceScreenshotData(at url: URL, pngData: Data, updatedImage: NSImage) {
        let dirPath = screenshotsDirectory.standardizedFileURL.path
        let targetPath = url.standardizedFileURL.path
        guard targetPath.hasPrefix(dirPath) else { return }
        do {
            try pngData.write(to: url, options: .atomic)
            thumbnailCache.removeValue(forKey: url)
            // Regenerate a downsampled image via thumbnailRevision; never cache the full edit.
            thumbnailRevision &+= 1
        } catch {
            NSLog("⚠️ ScreenshotManager: failed to replace annotated screenshot: \(error)")
        }
    }

    func delete(_ item: ScreenshotItem) {
        NotchInteractionCoordinator.shared.requestUndoFocus(NSApp.currentEvent?.window)
        removeMedia([item.url])
    }

    func clearAll() {
        removeMedia(items.map(\.url).filter { !MediaCatalog.shared.isFavorite($0) })
    }

    func removeMedia(_ urls: [URL], silent: Bool = false) {
        guard !urls.isEmpty else { return }
        if silent {
            let removed = SafeFileUndoManager.shared.archiveSilently(urls, in: screenshotsTrashStagingDirectory)
            guard !removed.isEmpty else { return }
            for url in removed { thumbnailCache.removeValue(forKey: url) }
            items.removeAll { removed.contains($0.url) }
            MediaCatalog.shared.reloadTrash()
            return
        }
        guard let op = SafeFileUndoManager.shared.stageDeletions(urls, in: screenshotsTrashStagingDirectory, label: "删除截图") else { return }
        let removed = Set(op.entries.map(\.sourceURL))
        for url in removed { thumbnailCache.removeValue(forKey: url) }
        items.removeAll { removed.contains($0.url) }
        let failed = urls.count - removed.count
        ActionFeedbackCenter.shared.reportUndoable(
            id: "screenshots.delete.\(op.id)",
            title: "已移入最近删除 · \(removed.count) 项" + (failed > 0 ? "，\(failed) 项未移动" : ""),
            operation: op, onAfterUndo: { [weak self] in
                self?.loadSavedScreenshots()
                MediaCatalog.shared.reloadTrash()
            })
        MediaCatalog.shared.reloadTrash()
    }
}
