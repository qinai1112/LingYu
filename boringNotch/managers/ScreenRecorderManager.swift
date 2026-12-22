//
//  ScreenRecorderManager.swift
//  boringNotch
//
//  Lightweight native ScreenCaptureKit recorder supporting up to 144fps (HEVC/H.264 VideoToolbox),
//  full-screen / window / region selection, native system audio & optional mic capture,
//  true pause/resume PTS retiming, optional click-ripple highlight, and zero idle resource usage.
//

import AppKit
import AVFoundation
import Combine
import CoreGraphics
import CoreMedia
import Defaults
import Foundation
import IOKit.pwr_mgt
import QuartzCore
import ScreenCaptureKit
import SwiftUI

// MARK: - Main Manager

@MainActor
final class ScreenRecorderManager: ObservableObject {
    static let shared = ScreenRecorderManager()

    @Published var phase: ScreenRecordingPhase = .idle
    @Published var elapsedSeconds: TimeInterval = 0
    @Published var items: [RecordingItem] = []
    @Published var selectedMode: RecordingTargetMode = .fullScreen
    @Published var statusError: String?
    @Published var latestSavedItem: RecordingItem?
    @Published var isShowingSavedBanner: Bool = false

    var activeSession: CaptureWriterSession?
    private(set) var activeOutputURL: URL?
    var elapsedTimer: Timer?
    var activeStartWallTime: Date?
    var accumulatedActiveDuration: TimeInterval = 0
    var sleepAssertionID: IOPMAssertionID = 0
    var hasSleepAssertion: Bool = false
    var countdownTask: Task<Void, Never>?
    var savedBannerTask: Task<Void, Never>?
    var cachedItemCount: Int { thumbnailCache.count }
    var estimatedCacheBytes: UInt64 { UInt64(thumbnailCache.bytes) }
    func purgeDerivedCache() { thumbnailCache.removeAll() }
    let thumbnailCache = MediaThumbCache(megabytes: 12)

    var regionPicker: RegionSelectionOverlayController?
    var windowPicker: WindowSelectionOverlayController?
    var clickHighlightOverlay: ClickHighlightOverlayController?
    var countdownOverlay: RecordingCountdownOverlayController?
    var maxCountCancellable: AnyCancellable?

    nonisolated static let supportedExtensions: Set<String> = ["mp4", "mov", "gif", "m4v"]

    var isActiveRecording: Bool {
        switch phase {
        case .recording, .paused, .countdown, .finalizing:
            return true
        case .idle, .selectingTarget:
            return false
        }
    }

    var recordingsDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = appSupport
            .appendingPathComponent("boringNotch", isDirectory: true)
            .appendingPathComponent("Recordings", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    var recordingsTrashStagingDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = appSupport
            .appendingPathComponent("boringNotch", isDirectory: true)
            .appendingPathComponent("TrashStaging", isDirectory: true)
            .appendingPathComponent("Recordings", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private init() {
        loadSavedRecordings()
        SafeFileUndoManager.shared.retireOrphans(in: recordingsTrashStagingDirectory)
        maxCountCancellable = Defaults.publisher(.recordingMaxCount)
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.loadSavedRecordings()
            }
    }



    nonisolated static func formatDuration(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "00:00" }
        let total = Int(seconds.rounded(.down))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    // MARK: - Public Controls

    func toggleFromShortcut() {
        switch phase {
        case .idle:
            startRecordingFlow(mode: selectedMode)
        case .selectingTarget:
            cancelSelection()
        case .countdown:
            cancelCountdown()
        case .recording, .paused:
            stopRecording()
        case .finalizing:
            break
        }
    }

    func startRecordingFlow(mode: RecordingTargetMode? = nil) {
        guard phase == .idle else { return }
        if let mode { selectedMode = mode }
        statusError = nil

        // Preflight Screen Recording permission cleanly
        if !CGPreflightScreenCaptureAccess() {
            let granted = CGRequestScreenCaptureAccess()
            if !granted {
                statusError = "需要「屏幕与系统音频录制」权限，授权后重试"
                return
            }
        }

        // Collapse notch cleanly before picking or recording
        NotificationCenter.default.post(name: .closeNotchForRecording, object: nil)

        switch selectedMode {
        case .fullScreen:
            let screen = activeCursorScreen()
            beginWithCountdownIfNeeded { [weak self] in
                await self?.startFullScreenCapture(on: screen)
            }

        case .region:
            phase = .selectingTarget
            let screen = activeCursorScreen()
            let picker = RegionSelectionOverlayController(screen: screen) { [weak self] rectInDisplayPoints in
                Task { @MainActor in
                    guard let self else { return }
                    self.regionPicker = nil
                    guard let rect = rectInDisplayPoints else {
                        self.phase = .idle
                        return
                    }
                    self.beginWithCountdownIfNeeded { [weak self] in
                        await self?.startRegionCapture(on: screen, displayLocalRect: rect)
                    }
                }
            }
            regionPicker = picker
            picker.show()

        case .window:
            phase = .selectingTarget
            Task { @MainActor in
                await presentWindowPicker()
            }
        }
    }

    func cancelSelection() {
        regionPicker?.dismiss()
        regionPicker = nil
        windowPicker?.dismiss()
        windowPicker = nil
        if phase == .selectingTarget {
            phase = .idle
        }
    }

    func cancelCountdown() {
        countdownTask?.cancel()
        countdownTask = nil
        countdownOverlay?.dismiss()
        countdownOverlay = nil
        if case .countdown = phase {
            phase = .idle
        }
    }

    func togglePauseResume() {
        guard let session = activeSession else { return }
        switch phase {
        case .recording:
            if let start = activeStartWallTime {
                accumulatedActiveDuration += Date().timeIntervalSince(start)
                activeStartWallTime = nil
            }
            elapsedSeconds = accumulatedActiveDuration
            phase = .paused
            session.setPaused(true)
        case .paused:
            activeStartWallTime = Date()
            phase = .recording
            session.setPaused(false)
        default:
            break
        }
    }

    func stopRecording() {
        guard phase == .recording || phase == .paused else { return }
        guard let session = activeSession else {
            cleanupAfterStop()
            return
        }

        phase = .finalizing
        stopTimerAndAssertion()
        clickHighlightOverlay?.dismiss()
        clickHighlightOverlay = nil

        let outputURL = activeOutputURL
        activeSession = nil
        activeOutputURL = nil

        Task {
            let finalURL = await session.stopAndFinalize()
            await MainActor.run {
                self.phase = .idle
                self.elapsedSeconds = 0
                self.accumulatedActiveDuration = 0
                self.activeStartWallTime = nil

                let resolvedURL = finalURL ?? outputURL
                if let url = resolvedURL, FileManager.default.fileExists(atPath: url.path) {
                    self.loadSavedRecordings { [weak self] in
                    guard let self else { return }
                    if let saved = self.items.first(where: { $0.url == url }) {
                        self.latestSavedItem = saved
                        BoringViewCoordinator.shared.resultReady(.screenshots, mode: "recording")
                        if Defaults[.recordingAutoOpenEditor] {
                            VideoEditorWindowManager.shared.open(url: saved.url)
                        } else {
                            self.showSavedBanner(for: saved)
                        }
                    }
                    }
                } else {
                    self.statusError = "录屏保存失败，请检查屏幕录制权限或磁盘空间"
                }
            }
        }
    }

    func stopSynchronouslyOnTerminate() {
        cancelSelection()
        cancelCountdown()
        clickHighlightOverlay?.dismiss()
        clickHighlightOverlay = nil
        stopTimerAndAssertion()
        if let session = activeSession {
            session.stopSyncForTermination()
            activeSession = nil
        }
        phase = .idle
    }

    func dismissSavedBanner() {
        savedBannerTask?.cancel()
        savedBannerTask = nil
        withAnimation(.smooth) {
            isShowingSavedBanner = false
        }
    }

    func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Countdown & Picker Helpers

    func beginWithCountdownIfNeeded(startAction: @escaping @MainActor () async -> Void) {
        let seconds = max(0, min(5, Defaults[.recordingCountdownSeconds]))
        guard seconds > 0 else {
            Task { @MainActor in
                await startAction()
            }
            return
        }

        phase = .countdown(seconds)
        let screen = activeCursorScreen()
        let overlay = RecordingCountdownOverlayController(screen: screen) { [weak self] in
            Task { @MainActor in
                self?.cancelCountdown()
            }
        }
        countdownOverlay = overlay
        overlay.show(count: seconds)

        countdownTask?.cancel()
        countdownTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for remaining in stride(from: seconds, through: 1, by: -1) {
                guard !Task.isCancelled else { return }
                self.phase = .countdown(remaining)
                self.countdownOverlay?.update(count: remaining)
                try? await Task.sleep(for: .seconds(1))
            }
            guard !Task.isCancelled else { return }
            self.countdownOverlay?.dismiss()
            self.countdownOverlay = nil
            await startAction()
        }
    }

    func presentWindowPicker() async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let myBundleID = Bundle.main.bundleIdentifier
            let candidates = content.windows.filter { win in
                guard win.isOnScreen,
                      win.frame.width >= 120,
                      win.frame.height >= 90,
                      win.windowLayer == 0 else { return false }
                if let bid = win.owningApplication?.bundleIdentifier {
                    if bid == myBundleID { return false }
                    if bid == "com.apple.dock" || bid == "com.apple.WindowManager" || bid == "com.apple.controlcenter" {
                        return false
                    }
                }
                return true
            }

            guard !candidates.isEmpty else {
                phase = .idle
                statusError = "当前未找到可录制的应用窗口"
                return
            }

            let picker = WindowSelectionOverlayController(windows: candidates) { [weak self] chosen in
                Task { @MainActor in
                    guard let self else { return }
                    self.windowPicker = nil
                    guard let chosen else {
                        self.phase = .idle
                        return
                    }
                    self.beginWithCountdownIfNeeded { [weak self] in
                        await self?.startWindowCapture(window: chosen)
                    }
                }
            }
            windowPicker = picker
            picker.show()
        } catch {
            phase = .idle
            statusError = "无法获取窗口列表：\(error.localizedDescription)"
        }
    }

    // MARK: - Capture Starters

    func startFullScreenCapture(on screen: NSScreen) async {
        do {
            let overlayWindows = await prepareClickHighlightIfNeeded(on: screen)
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let targetDisplayID = screen.displayIDNumber
            guard let display = content.displays.first(where: { $0.displayID == targetDisplayID }) ?? content.displays.first else {
                clickHighlightOverlay?.dismiss()
                clickHighlightOverlay = nil
                phase = .idle
                statusError = "未找到可用的显示器"
                return
            }

            let scale = effectiveScaleFactor(for: screen, display: display)
            let rawPixelW = Int(round(CGFloat(display.width) * scale))
            let rawPixelH = Int(round(CGFloat(display.height) * scale))
            let (outW, outH) = applyMaxHeightLimit(width: rawPixelW, height: rawPixelH)

            let filter = makeDisplayFilter(content: content, display: display, includeOverlayWindowIDs: overlayWindows)

            try await launchCaptureSession(
                filter: filter,
                pixelWidth: outW,
                pixelHeight: outH,
                sourceRect: nil
            )
        } catch {
            handleStartFailure(error)
        }
    }

    func startRegionCapture(on screen: NSScreen, displayLocalRect: CGRect) async {
        do {
            let overlayWindows = await prepareClickHighlightIfNeeded(on: screen)
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let targetDisplayID = screen.displayIDNumber
            guard let display = content.displays.first(where: { $0.displayID == targetDisplayID }) ?? content.displays.first else {
                clickHighlightOverlay?.dismiss()
                clickHighlightOverlay = nil
                phase = .idle
                statusError = "未找到可用的显示器"
                return
            }

            let clampedRect = CGRect(
                x: max(0, min(CGFloat(display.width) - 32, displayLocalRect.origin.x)),
                y: max(0, min(CGFloat(display.height) - 32, displayLocalRect.origin.y)),
                width: max(32, min(CGFloat(display.width) - displayLocalRect.origin.x, displayLocalRect.width)),
                height: max(32, min(CGFloat(display.height) - displayLocalRect.origin.y, displayLocalRect.height))
            )

            let scale = effectiveScaleFactor(for: screen, display: display)
            let rawPixelW = Int(round(clampedRect.width * scale))
            let rawPixelH = Int(round(clampedRect.height * scale))
            let (outW, outH) = applyMaxHeightLimit(width: rawPixelW, height: rawPixelH)

            let filter = makeDisplayFilter(content: content, display: display, includeOverlayWindowIDs: overlayWindows)

            try await launchCaptureSession(
                filter: filter,
                pixelWidth: outW,
                pixelHeight: outH,
                sourceRect: clampedRect
            )
        } catch {
            handleStartFailure(error)
        }
    }

    func startWindowCapture(window: SCWindow) async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let freshWindow = content.windows.first(where: { $0.windowID == window.windowID }) ?? window
            let screen = screenContainingQuartzRect(freshWindow.frame) ?? activeCursorScreen()
            let scale = screen.backingScaleFactor
            let rawPixelW = Int(round(freshWindow.frame.width * scale))
            let rawPixelH = Int(round(freshWindow.frame.height * scale))
            let (outW, outH) = applyMaxHeightLimit(width: rawPixelW, height: rawPixelH)

            // Note: desktopIndependentWindow captures only that window cleanly (no notch overlap ever!)
            let filter = SCContentFilter(desktopIndependentWindow: freshWindow)
            try await launchCaptureSession(
                filter: filter,
                pixelWidth: outW,
                pixelHeight: outH,
                sourceRect: nil
            )
        } catch {
            handleStartFailure(error)
        }
    }

    func makeDisplayFilter(
        content: SCShareableContent,
        display: SCDisplay,
        includeOverlayWindowIDs: Set<CGWindowID>
    ) -> SCContentFilter {
        if Defaults[.hideFromScreenRecording] {
            let myBundleID = Bundle.main.bundleIdentifier
            let excludedApps = content.applications.filter { $0.bundleIdentifier == myBundleID }
            let exceptedWindows = content.windows.filter { includeOverlayWindowIDs.contains($0.windowID) }
            return SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: exceptedWindows)
        } else {
            // Respect user preference: keep LingYu visible in recordings when hideFromScreenRecording is off
            return SCContentFilter(display: display, excludingWindows: [])
        }
    }

    func prepareClickHighlightIfNeeded(on screen: NSScreen) async -> Set<CGWindowID> {
        guard Defaults[.recordingClickHighlight] else { return [] }
        let overlay = ClickHighlightOverlayController(screen: screen)
        overlay.show()
        clickHighlightOverlay = overlay
        // Give WindowServer a tiny beat to register the overlay window ID in SCShareableContent
        try? await Task.sleep(for: .milliseconds(60))
        if let wid = overlay.windowID {
            return [wid]
        }
        return []
    }

    func launchCaptureSession(
        filter: SCContentFilter,
        pixelWidth: Int,
        pixelHeight: Int,
        sourceRect: CGRect?
    ) async throws {
        let fps = max(15, min(144, Defaults[.recordingFPS]))
        let captureAudio = Defaults[.recordingCaptureSystemAudio]
        var captureMic = Defaults[.recordingCaptureMicrophone]

        if captureMic {
            let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
            if micStatus == .notDetermined {
                let allowed = await AVCaptureDevice.requestAccess(for: .audio)
                if !allowed { captureMic = false }
            } else if micStatus != .authorized {
                captureMic = false
            }
        }

        let outputURL = makeNewRecordingURL()
        let session = CaptureWriterSession(
            outputURL: outputURL,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            fps: fps,
            captureSystemAudio: captureAudio,
            captureMicrophone: captureMic,
            sourceRect: sourceRect,
            onUnexpectedStop: { [weak self] errMsg in
                Task { @MainActor in
                    self?.statusError = errMsg
                    self?.stopRecording()
                }
            }
        )

        try await session.start(with: filter)

        activeSession = session
        activeOutputURL = outputURL
        accumulatedActiveDuration = 0
        activeStartWallTime = Date()
        elapsedSeconds = 0
        phase = .recording
        startTimerAndAssertion()
    }

    func handleStartFailure(_ error: Error) {
        clickHighlightOverlay?.dismiss()
        clickHighlightOverlay = nil
        phase = .idle
        statusError = "录屏启动失败：\(error.localizedDescription)"
    }

    func cleanupAfterStop() {
        clickHighlightOverlay?.dismiss()
        clickHighlightOverlay = nil
        stopTimerAndAssertion()
        activeSession = nil
        activeOutputURL = nil
        phase = .idle
        elapsedSeconds = 0
    }

    // MARK: - Timer & Sleep Assertion

    func startTimerAndAssertion() {
        stopTimerAndAssertion()

        var assertionID: IOPMAssertionID = 0
        let reason = "灵屿屏幕录制中" as CFString
        if IOPMAssertionCreateWithName(
            kIOPMAssertionTypeNoDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason,
            &assertionID
        ) == kIOReturnSuccess {
            sleepAssertionID = assertionID
            hasSleepAssertion = true
        }

        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.phase == .recording, let start = self.activeStartWallTime else { return }
                self.elapsedSeconds = self.accumulatedActiveDuration + Date().timeIntervalSince(start)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        elapsedTimer = timer
    }

    func stopTimerAndAssertion() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        if hasSleepAssertion {
            IOPMAssertionRelease(sleepAssertionID)
            hasSleepAssertion = false
            sleepAssertionID = 0
        }
    }

    // MARK: - Resolution & Geometry Helpers

    func activeCursorScreen() -> NSScreen {
        let loc = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { $0.frame.contains(loc) }) ?? NSScreen.main ?? NSScreen.screens[0]
    }

    func screenContainingQuartzRect(_ qRect: CGRect) -> NSScreen? {
        let primaryHeight = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? NSScreen.main?.frame.height ?? 1440
        let centerAppKit = CGPoint(
            x: qRect.midX,
            y: primaryHeight - qRect.midY
        )
        return NSScreen.screens.first(where: { $0.frame.contains(centerAppKit) })
    }

    func effectiveScaleFactor(for screen: NSScreen, display: SCDisplay) -> CGFloat {
        // Prefer actual native monitor pixel mode so 2K 2560x1440 (1x) records at true 2560x1440
        // and HiDPI 2x modes don't accidentally request 5K@144fps.
        if let mode = CGDisplayCopyDisplayMode(display.displayID), display.width > 0 {
            let nativeRatio = CGFloat(mode.pixelWidth) / CGFloat(display.width)
            return max(1.0, min(2.0, nativeRatio))
        }
        return max(1.0, min(2.0, screen.backingScaleFactor))
    }

    func applyMaxHeightLimit(width: Int, height: Int) -> (Int, Int) {
        var w = max(64, width)
        var h = max(64, height)

        let userMaxH = Defaults[.recordingResolutionMaxHeight]
        let capH = userMaxH > 0 ? userMaxH : 2160
        if h > capH {
            let scale = Double(capH) / Double(h)
            w = Int(round(Double(w) * scale))
            h = capH
        }
        return (max(64, (w / 2) * 2), max(64, (h / 2) * 2))
    }

    func makeNewRecordingURL() -> URL {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyyMMdd_HHmmss"
        let baseName = "录屏_\(fmt.string(from: Date()))"
        var candidate = recordingsDirectory.appendingPathComponent("\(baseName).mp4")
        var idx = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = recordingsDirectory.appendingPathComponent("\(baseName)_\(idx).mp4")
            idx += 1
        }
        return candidate
    }

    // MARK: - Saved Recordings Gallery & Actions

    var scanTask: Task<Void, Never>?
    var knownFiles = [URL: Date]()
    var indexedItems = [URL: RecordingItem]()
    var scanCallbacks: [@MainActor () -> Void] = []
    func loadSavedRecordings(onLoaded: (@MainActor () -> Void)? = nil) {
        if let onLoaded { scanCallbacks.append(onLoaded) }
        scanTask?.cancel()
        let old = indexedItems
        let dates = knownFiles
        let dir = recordingsDirectory
        let omit = activeOutputURL
        scanTask = Task { [weak self] in
            let work = Task.detached(priority: .utility) {
                await Self.scan(dir, old: old, dates: dates, omit: omit)
            }
            let result = await withTaskCancellationHandler(operation: { await work.value }, onCancel: { work.cancel() })
            guard let self, !Task.isCancelled else { return }
            let existing = result.0.filter { FileManager.default.fileExists(atPath: $0.url.path) }
            self.indexedItems = Dictionary(existing.map { ($0.url, $0) }, uniquingKeysWith: { a,_ in a })
            self.items = self.applyDisplayLimit(existing)
            self.knownFiles = result.1
            let callbacks = self.scanCallbacks
            self.scanCallbacks.removeAll()
            callbacks.forEach { $0() }
        }
    }

    /// Display-only cap: keeps all favorited recordings plus the newest `recordingMaxCount` items in LingYu's UI
    /// without ever deleting or moving older files on disk.
    func applyDisplayLimit(_ sortedItems: [RecordingItem]) -> [RecordingItem] {
        let limit = max(3, Defaults[.recordingMaxCount])
        guard sortedItems.count > limit else { return sortedItems }
        var kept: [RecordingItem] = []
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

    private nonisolated static func scan(_ dir: URL, old: [URL: RecordingItem], dates: [URL: Date], omit: URL?) async -> ([RecordingItem], [URL: Date]) {
        var versions = [URL: Date]()
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return ([], [:])
        }

        let validURLs = urls.filter { Self.supportedExtensions.contains($0.pathExtension.lowercased()) }
        var loaded: [RecordingItem] = []

        for url in validURLs {
            if Task.isCancelled { break }
            if url == omit { continue }
            let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey, .fileSizeKey])
            let created = values?.creationDate ?? values?.contentModificationDate ?? Date()
            let size = Int64(values?.fileSize ?? 0)
            guard size > 0 else { continue }
            if let stamp = values?.contentModificationDate {
                versions[url] = stamp
                if dates[url] == stamp, let prior = old[url], prior.fileSize == size {
                    loaded.append(prior)
                    continue
                }
            }

            let name = url.lastPathComponent
            let isExported = name.contains("_精剪") || name.contains("_压缩") || name.contains("_演示") || url.pathExtension.lowercased() == "gif"

            var dur: Double = 0
            var pw = 0
            var ph = 0
            if url.pathExtension.lowercased() != "gif" {
                let asset = AVURLAsset(url: url)
                let d = (try? await asset.load(.duration).seconds) ?? 0
                if d.isFinite && d > 0 { dur = d }
                if let track = try? await asset.loadTracks(withMediaType: .video).first,
                   let natural = try? await track.load(.naturalSize), let transform = try? await track.load(.preferredTransform) {
                    let sz = natural.applying(transform)
                    pw = Int(abs(sz.width).rounded())
                    ph = Int(abs(sz.height).rounded())
                }
            }

            loaded.append(
                RecordingItem(
                    id: url.path,
                    url: url,
                    fileName: name,
                    createdAt: created,
                    duration: dur,
                    fileSize: size,
                    pixelWidth: pw,
                    pixelHeight: ph,
                    isExported: isExported
                )
            )
        }

        loaded.sort { $0.createdAt > $1.createdAt }
        return (loaded, versions)
    }

    func thumbnail(for item: RecordingItem) -> NSImage? {
        thumbnailCache[item.url]
    }

    func loadThumbnailIfNeeded(for item: RecordingItem) async -> NSImage? {
        if let cached = thumbnailCache[item.url] {
            return cached
        }
        let url = item.url
        let image: NSImage? = await Task.detached(priority: .utility) {
            if url.pathExtension.lowercased() == "gif" {
                return MediaThumbCache.preview(url, size: 360)
            }
            let asset = AVURLAsset(url: url)
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 360, height: 240)
            let time = CMTime.zero
            if let cg = try? gen.copyCGImage(at: time, actualTime: nil) {
                return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }
            return nil
        }.value

        if let image {
            thumbnailCache[item.url] = image
        }
        return image
    }

    func openRecordingsFolder() {
        NSWorkspace.shared.open(recordingsDirectory)
    }

    func revealInFinder(_ item: RecordingItem) {
        NSWorkspace.shared.activateFileViewerSelecting([item.url])
    }

    func openFile(_ item: RecordingItem) {
        NSWorkspace.shared.open(item.url)
    }

    func saveToDesktop(_ item: RecordingItem) async -> Bool {
        let savedPath = await XPCHelperClient.shared.saveRecordingToDesktop(
            sourcePath: item.url.path,
            suggestedName: item.fileName
        )
        if let savedPath {
            let destURL = URL(fileURLWithPath: savedPath)
            ActionFeedbackCenter.shared.reportSuccess(
                id: "recording.save.\(item.id)",
                title: "录屏已保存到桌面",
                primaryAction: ActionFeedbackAction(label: "查看", accessibilityLabel: "在访达中查看录屏") {
                    NSWorkspace.shared.activateFileViewerSelecting([destURL])
                }
            )
            return true
        } else {
            ActionFeedbackCenter.shared.reportError(
                id: "recording.save.\(item.id)",
                title: "录屏保存失败",
                retryAction: ActionFeedbackAction(label: "重试", accessibilityLabel: "重试保存录屏") { [weak self] in
                    _ = await self?.saveToDesktop(item)
                }
            )
            return false
        }
    }

    func delete(_ item: RecordingItem) {
        NotchInteractionCoordinator.shared.requestUndoFocus(NSApp.currentEvent?.window)
        removeMedia([item.url])
    }

    func clearAll() {
        removeMedia(items.map(\.url).filter { !MediaCatalog.shared.isFavorite($0) })
    }

    func removeMedia(_ urls: [URL], silent: Bool = false) {
        guard !urls.isEmpty else { return }
        if silent {
            let removed = SafeFileUndoManager.shared.archiveSilently(urls, in: recordingsTrashStagingDirectory)
            guard !removed.isEmpty else { return }
            for url in removed { thumbnailCache.removeValue(forKey: url) }
            items.removeAll { removed.contains($0.url) }
            MediaCatalog.shared.reloadTrash()
            return
        }
        guard let op = SafeFileUndoManager.shared.stageDeletions(urls, in: recordingsTrashStagingDirectory, label: "删除录屏") else { return }
        let removed = Set(op.entries.map(\.sourceURL))
        for url in removed { thumbnailCache.removeValue(forKey: url) }
        items.removeAll { removed.contains($0.url) }
        let failed = urls.count - removed.count
        ActionFeedbackCenter.shared.reportUndoable(
            id: "recordings.delete.\(op.id)",
            title: "已移入最近删除 · \(removed.count) 项" + (failed > 0 ? "，\(failed) 项未移动" : ""),
            operation: op, onAfterUndo: { [weak self] in
                self?.loadSavedRecordings()
                MediaCatalog.shared.reloadTrash()
            })
        MediaCatalog.shared.reloadTrash()
    }

    func pruneOldRawRecordingsIfNeeded() {
        // Non-destructive policy: never delete or move older recordings on disk.
        // Display limit is enforced purely on the in-memory UI list via `applyDisplayLimit(_:)`.
        items = applyDisplayLimit(items)
    }

    func showSavedBanner(for item: RecordingItem) {
        savedBannerTask?.cancel()
        withAnimation(.smooth) {
            isShowingSavedBanner = true
        }
        savedBannerTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.8))
            guard !Task.isCancelled else { return }
            withAnimation(.smooth) {
                self?.isShowingSavedBanner = false
            }
        }
    }
}

extension Notification.Name {
    static let closeNotchForRecording = Notification.Name("CloseNotchForRecording")
}
