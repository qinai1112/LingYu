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

// MARK: - Models

enum RecordingTargetMode: String, CaseIterable, Identifiable {
    case fullScreen
    case window
    case region

    var id: String { rawValue }

    var label: String {
        switch self {
        case .fullScreen: return "全屏"
        case .window: return "窗口"
        case .region: return "区域"
        }
    }

    var icon: String {
        switch self {
        case .fullScreen: return "display"
        case .window: return "macwindow"
        case .region: return "dashed"
        }
    }
}

enum ScreenRecordingPhase: Equatable {
    case idle
    case selectingTarget
    case countdown(Int)
    case recording
    case paused
    case finalizing
}

struct RecordingItem: Identifiable, Hashable {
    let id: String
    let url: URL
    let fileName: String
    let createdAt: Date
    let duration: Double
    let fileSize: Int64
    let pixelWidth: Int
    let pixelHeight: Int
    let isExported: Bool

    var displayName: String {
        url.deletingPathExtension().lastPathComponent
    }

    var fileExtensionUpper: String {
        url.pathExtension.uppercased()
    }

    var formattedDuration: String {
        ScreenRecorderManager.formatDuration(duration)
    }

    var formattedFileSize: String {
        ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
    }

    var resolutionLabel: String {
        guard pixelWidth > 0 && pixelHeight > 0 else { return "" }
        return "\(pixelWidth)×\(pixelHeight)"
    }
}

// MARK: - Main Manager

@MainActor
final class ScreenRecorderManager: ObservableObject {
    static let shared = ScreenRecorderManager()

    @Published private(set) var phase: ScreenRecordingPhase = .idle
    @Published private(set) var elapsedSeconds: TimeInterval = 0
    @Published private(set) var items: [RecordingItem] = []
    @Published var selectedMode: RecordingTargetMode = .fullScreen
    @Published var statusError: String?
    @Published var latestSavedItem: RecordingItem?
    @Published var isShowingSavedBanner: Bool = false

    private var activeSession: CaptureWriterSession?
    private(set) var activeOutputURL: URL?
    private var elapsedTimer: Timer?
    private var activeStartWallTime: Date?
    private var accumulatedActiveDuration: TimeInterval = 0
    private var sleepAssertionID: IOPMAssertionID = 0
    private var hasSleepAssertion: Bool = false
    private var countdownTask: Task<Void, Never>?
    private var savedBannerTask: Task<Void, Never>?
    var cachedItemCount: Int { thumbnailCache.count }
    var estimatedCacheBytes: UInt64 { UInt64(thumbnailCache.bytes) }
    func purgeDerivedCache() { thumbnailCache.removeAll() }
    private let thumbnailCache = MediaThumbCache(megabytes: 12)

    private var regionPicker: RegionSelectionOverlayController?
    private var windowPicker: WindowSelectionOverlayController?
    private var clickHighlightOverlay: ClickHighlightOverlayController?
    private var countdownOverlay: RecordingCountdownOverlayController?
    private var maxCountCancellable: AnyCancellable?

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

    private func beginWithCountdownIfNeeded(startAction: @escaping @MainActor () async -> Void) {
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

    private func presentWindowPicker() async {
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

    private func startFullScreenCapture(on screen: NSScreen) async {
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

    private func startRegionCapture(on screen: NSScreen, displayLocalRect: CGRect) async {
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

    private func startWindowCapture(window: SCWindow) async {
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

    private func makeDisplayFilter(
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

    private func prepareClickHighlightIfNeeded(on screen: NSScreen) async -> Set<CGWindowID> {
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

    private func launchCaptureSession(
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

    private func handleStartFailure(_ error: Error) {
        clickHighlightOverlay?.dismiss()
        clickHighlightOverlay = nil
        phase = .idle
        statusError = "录屏启动失败：\(error.localizedDescription)"
    }

    private func cleanupAfterStop() {
        clickHighlightOverlay?.dismiss()
        clickHighlightOverlay = nil
        stopTimerAndAssertion()
        activeSession = nil
        activeOutputURL = nil
        phase = .idle
        elapsedSeconds = 0
    }

    // MARK: - Timer & Sleep Assertion

    private func startTimerAndAssertion() {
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

    private func stopTimerAndAssertion() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        if hasSleepAssertion {
            IOPMAssertionRelease(sleepAssertionID)
            hasSleepAssertion = false
            sleepAssertionID = 0
        }
    }

    // MARK: - Resolution & Geometry Helpers

    private func activeCursorScreen() -> NSScreen {
        let loc = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { $0.frame.contains(loc) }) ?? NSScreen.main ?? NSScreen.screens[0]
    }

    private func screenContainingQuartzRect(_ qRect: CGRect) -> NSScreen? {
        let primaryHeight = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? NSScreen.main?.frame.height ?? 1440
        let centerAppKit = CGPoint(
            x: qRect.midX,
            y: primaryHeight - qRect.midY
        )
        return NSScreen.screens.first(where: { $0.frame.contains(centerAppKit) })
    }

    private func effectiveScaleFactor(for screen: NSScreen, display: SCDisplay) -> CGFloat {
        // Prefer actual native monitor pixel mode so 2K 2560x1440 (1x) records at true 2560x1440
        // and HiDPI 2x modes don't accidentally request 5K@144fps.
        if let mode = CGDisplayCopyDisplayMode(display.displayID), display.width > 0 {
            let nativeRatio = CGFloat(mode.pixelWidth) / CGFloat(display.width)
            return max(1.0, min(2.0, nativeRatio))
        }
        return max(1.0, min(2.0, screen.backingScaleFactor))
    }

    private func applyMaxHeightLimit(width: Int, height: Int) -> (Int, Int) {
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

    private func makeNewRecordingURL() -> URL {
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

    private var scanTask: Task<Void, Never>?
    private var knownFiles = [URL: Date]()
    private var indexedItems = [URL: RecordingItem]()
    private var scanCallbacks: [@MainActor () -> Void] = []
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
    private func applyDisplayLimit(_ sortedItems: [RecordingItem]) -> [RecordingItem] {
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

    private func pruneOldRawRecordingsIfNeeded() {
        // Non-destructive policy: never delete or move older recordings on disk.
        // Display limit is enforced purely on the in-memory UI list via `applyDisplayLimit(_:)`.
        items = applyDisplayLimit(items)
    }

    private func showSavedBanner(for item: RecordingItem) {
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

// MARK: - Capture Writer Session (Dedicated Serial Queue, Zero Main-Thread Contention)

private final class CaptureWriterSession: NSObject, SCStreamOutput, SCStreamDelegate {
    private let outputURL: URL
    private let pixelWidth: Int
    private let pixelHeight: Int
    private let fps: Int
    private let captureSystemAudio: Bool
    private let captureMicrophone: Bool
    private let sourceRect: CGRect?
    private let onUnexpectedStop: (String) -> Void

    private let captureQueue = DispatchQueue(label: "boringNotch.screenCapture.writer", qos: .userInitiated)
    private var stream: SCStream?
    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var systemAudioInput: AVAssetWriterInput?
    private var micAudioInput: AVAssetWriterInput?

    private var isWriting: Bool = false
    private var sessionStarted: Bool = false
    private var firstAdjustedPTS: CMTime = .invalid
    private var isPaused: Bool = false
    private var pauseStartPTS: CMTime?
    private var totalPausedOffset: CMTime = .zero
    private var lastVideoPTS: CMTime = .invalid
    private var hasStopped: Bool = false

    init(
        outputURL: URL,
        pixelWidth: Int,
        pixelHeight: Int,
        fps: Int,
        captureSystemAudio: Bool,
        captureMicrophone: Bool,
        sourceRect: CGRect?,
        onUnexpectedStop: @escaping (String) -> Void
    ) {
        self.outputURL = outputURL
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.fps = fps
        self.captureSystemAudio = captureSystemAudio
        self.captureMicrophone = captureMicrophone
        self.sourceRect = sourceRect
        self.onUnexpectedStop = onUnexpectedStop
        super.init()
    }

    func start(with filter: SCContentFilter) async throws {
        try setupWriter()

        let config = SCStreamConfiguration()
        config.width = pixelWidth
        config.height = pixelHeight
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = true
        config.queueDepth = fps > 60 ? 6 : 4
        if let rect = sourceRect {
            config.sourceRect = rect
        }

        if captureSystemAudio {
            config.capturesAudio = true
            config.excludesCurrentProcessAudio = true
            config.sampleRate = 48_000
            config.channelCount = 2
        }

        if captureMicrophone {
            if #available(macOS 15.0, *) {
                config.captureMicrophone = true
            }
        }

        let scStream = SCStream(filter: filter, configuration: config, delegate: self)
        try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
        if captureSystemAudio {
            try scStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: captureQueue)
        }
        if captureMicrophone {
            if #available(macOS 15.0, *) {
                try scStream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: captureQueue)
            }
        }

        stream = scStream
        try await scStream.startCapture()
        captureQueue.sync {
            self.isWriting = true
        }
    }

    func setPaused(_ paused: Bool) {
        captureQueue.async { [weak self] in
            guard let self, self.isWriting else { return }
            self.isPaused = paused
        }
    }

    func stopAndFinalize() async -> URL? {
        let shouldStop = captureQueue.sync { () -> Bool in
            if hasStopped { return false }
            hasStopped = true
            isWriting = false
            return true
        }
        guard shouldStop else { return nil }

        if let scStream = stream {
            try? await scStream.stopCapture()
            stream = nil
        }

        return await withCheckedContinuation { continuation in
            captureQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: nil)
                    return
                }
                guard let writer = self.assetWriter else {
                    continuation.resume(returning: nil)
                    return
                }

                guard self.sessionStarted, writer.status == .writing else {
                    writer.cancelWriting()
                    try? FileManager.default.removeItem(at: self.outputURL)
                    self.releaseWriter()
                    continuation.resume(returning: nil)
                    return
                }

                self.videoInput?.markAsFinished()
                self.systemAudioInput?.markAsFinished()
                self.micAudioInput?.markAsFinished()

                writer.finishWriting { [weak self] in
                    guard let self else {
                        continuation.resume(returning: nil)
                        return
                    }
                    let ok = writer.status == .completed && FileManager.default.fileExists(atPath: self.outputURL.path)
                    let resultURL = ok ? self.outputURL : nil
                    if !ok {
                        try? FileManager.default.removeItem(at: self.outputURL)
                    }
                    self.releaseWriter()
                    continuation.resume(returning: resultURL)
                }
            }
        }
    }

    func stopSyncForTermination() {
        let sem = DispatchSemaphore(value: 0)
        Task.detached {
            _ = await self.stopAndFinalize()
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 2.0)
    }

    // MARK: - Writer Setup

    private func setupWriter() throws {
        if FileManager.default.fileExists(atPath: outputURL.path) {
            try? FileManager.default.removeItem(at: outputURL)
        }
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true

        // Use HEVC VideoToolbox above 60fps (required for smooth 2K@144fps on Apple M4)
        let useHEVC = fps > 60
        let pixelsPerSec = Double(pixelWidth * pixelHeight) * Double(fps)
        let targetBitrate: Int = useHEVC
            ? min(40_000_000, max(12_000_000, Int(pixelsPerSec * 0.085)))
            : min(24_000_000, max(6_000_000, Int(pixelsPerSec * 0.10)))

        var compressionProps: [String: Any] = [
            AVVideoAverageBitRateKey: targetBitrate,
            AVVideoExpectedSourceFrameRateKey: fps,
            AVVideoMaxKeyFrameIntervalKey: fps * 2,
            AVVideoAllowFrameReorderingKey: false
        ]
        if !useHEVC {
            compressionProps[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
        }

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: useHEVC ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: pixelWidth,
            AVVideoHeightKey: pixelHeight,
            AVVideoCompressionPropertiesKey: compressionProps
        ]

        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vInput.expectsMediaDataInRealTime = true
        guard writer.canAdd(vInput) else {
            throw NSError(domain: "ScreenRecorder", code: -1, userInfo: [NSLocalizedDescriptionKey: "无法初始化视频编码器"])
        }
        writer.add(vInput)

        var stereoLayout = AudioChannelLayout()
        stereoLayout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
        let layoutData = Data(bytes: &stereoLayout, count: MemoryLayout<AudioChannelLayout>.size)

        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 192_000,
            AVChannelLayoutKey: layoutData
        ]

        if captureSystemAudio {
            let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            aInput.expectsMediaDataInRealTime = true
            if writer.canAdd(aInput) {
                writer.add(aInput)
                systemAudioInput = aInput
            }
        }

        if captureMicrophone {
            if #available(macOS 15.0, *) {
                let mInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
                mInput.expectsMediaDataInRealTime = true
                if writer.canAdd(mInput) {
                    writer.add(mInput)
                    micAudioInput = mInput
                }
            }
        }

        guard writer.startWriting() else {
            throw writer.error ?? NSError(domain: "ScreenRecorder", code: -2, userInfo: [NSLocalizedDescriptionKey: "无法开始写入录屏文件"])
        }

        assetWriter = writer
        videoInput = vInput
    }

    private func releaseWriter() {
        assetWriter = nil
        videoInput = nil
        systemAudioInput = nil
        micAudioInput = nil
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard isWriting,
              CMSampleBufferIsValid(sampleBuffer),
              CMSampleBufferDataIsReady(sampleBuffer),
              let writer = assetWriter,
              writer.status == .writing else { return }

        let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard rawPTS.isValid && rawPTS.isNumeric else { return }

        switch type {
        case .screen:
            // Filter out idle/blank/suspended frames
            if let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
               let statusRaw = attachmentsArray.first?[.status] as? Int,
               let status = SCFrameStatus(rawValue: statusRaw),
               status != .complete {
                return
            }
            guard CMSampleBufferGetImageBuffer(sampleBuffer) != nil else { return }

            if isPaused {
                if pauseStartPTS == nil {
                    pauseStartPTS = rawPTS
                }
                return
            }

            if let pStart = pauseStartPTS {
                let delta = CMTimeSubtract(rawPTS, pStart)
                if delta.isValid && delta.seconds > 0 {
                    totalPausedOffset = CMTimeAdd(totalPausedOffset, delta)
                }
                pauseStartPTS = nil
            }

            guard let adjustedBuffer = retimeSampleBuffer(sampleBuffer, offset: totalPausedOffset) else { return }
            let adjustedPTS = CMSampleBufferGetPresentationTimeStamp(adjustedBuffer)

            if lastVideoPTS.isValid && CMTimeCompare(adjustedPTS, lastVideoPTS) <= 0 {
                return
            }

            if !sessionStarted {
                writer.startSession(atSourceTime: adjustedPTS)
                firstAdjustedPTS = adjustedPTS
                sessionStarted = true
            }

            if let vInput = videoInput, vInput.isReadyForMoreMediaData {
                if vInput.append(adjustedBuffer) {
                    lastVideoPTS = adjustedPTS
                }
            }

        case .audio:
            guard sessionStarted, !isPaused, pauseStartPTS == nil,
                  let aInput = systemAudioInput, aInput.isReadyForMoreMediaData else { return }
            guard let adjustedBuffer = retimeSampleBuffer(sampleBuffer, offset: totalPausedOffset) else { return }
            let adjustedPTS = CMSampleBufferGetPresentationTimeStamp(adjustedBuffer)
            if firstAdjustedPTS.isValid && CMTimeCompare(adjustedPTS, firstAdjustedPTS) < 0 { return }
            _ = aInput.append(adjustedBuffer)

        default:
            if #available(macOS 15.0, *), type == .microphone {
                guard sessionStarted, !isPaused, pauseStartPTS == nil,
                      let mInput = micAudioInput, mInput.isReadyForMoreMediaData else { return }
                guard let adjustedBuffer = retimeSampleBuffer(sampleBuffer, offset: totalPausedOffset) else { return }
                let adjustedPTS = CMSampleBufferGetPresentationTimeStamp(adjustedBuffer)
                if firstAdjustedPTS.isValid && CMTimeCompare(adjustedPTS, firstAdjustedPTS) < 0 { return }
                _ = mInput.append(adjustedBuffer)
            }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let wasActive = captureQueue.sync { isWriting && !hasStopped }
        if wasActive {
            onUnexpectedStop("录屏意外中断：\(error.localizedDescription)")
        }
    }

    private func retimeSampleBuffer(_ buffer: CMSampleBuffer, offset: CMTime) -> CMSampleBuffer? {
        if offset == .zero { return buffer }
        var count: CMItemCount = 0
        guard CMSampleBufferGetSampleTimingInfoArray(buffer, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count) == noErr,
              count > 0 else { return nil }
        var timingInfo = Array(repeating: CMSampleTimingInfo(), count: count)
        guard CMSampleBufferGetSampleTimingInfoArray(buffer, entryCount: count, arrayToFill: &timingInfo, entriesNeededOut: &count) == noErr else {
            return nil
        }
        for i in 0..<count {
            if timingInfo[i].presentationTimeStamp.isValid {
                timingInfo[i].presentationTimeStamp = CMTimeSubtract(timingInfo[i].presentationTimeStamp, offset)
            }
            if timingInfo[i].decodeTimeStamp.isValid {
                timingInfo[i].decodeTimeStamp = CMTimeSubtract(timingInfo[i].decodeTimeStamp, offset)
            }
        }
        var outBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: buffer,
            sampleTimingEntryCount: count,
            sampleTimingArray: &timingInfo,
            sampleBufferOut: &outBuffer
        )
        return status == noErr ? outBuffer : nil
    }
}

// MARK: - Interactive Region Selection Overlay

@MainActor
private final class RegionSelectionOverlayController {
    private var panel: KeyableOverlayPanel?
    private let screen: NSScreen
    private let completion: (CGRect?) -> Void
    private var finished = false

    init(screen: NSScreen, completion: @escaping (CGRect?) -> Void) {
        self.screen = screen
        self.completion = completion
    }

    func show() {
        let p = KeyableOverlayPanel(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.level = .screenSaver
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.ignoresMouseEvents = false

        let canvas = RegionSelectionCanvasView(
            frame: NSRect(origin: .zero, size: screen.frame.size),
            backingScale: screen.backingScaleFactor,
            onConfirm: { [weak self] rect in
                self?.finish(rect: rect)
            },
            onCancel: { [weak self] in
                self?.finish(rect: nil)
            }
        )
        p.contentView = canvas
        panel = p
        p.makeKeyAndOrderFront(nil)
        p.makeFirstResponder(canvas)
        NSApp.activate(ignoringOtherApps: true)
    }

    func dismiss() {
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
    }

    private func finish(rect: CGRect?) {
        guard !finished else { return }
        finished = true
        dismiss()
        completion(rect)
    }
}

private final class KeyableOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

private final class RegionSelectionCanvasView: NSView {
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    private let backingScale: CGFloat
    private let onConfirm: (CGRect) -> Void
    private let onCancel: () -> Void

    private var dragOrigin: CGPoint?
    private var selectionRect: CGRect = .zero
    private var isDraggingMove: Bool = false
    private var moveAnchorOffset: CGPoint = .zero
    private var confirmButtonRect: CGRect = .zero
    private var cancelButtonRect: CGRect = .zero

    init(
        frame: NSRect,
        backingScale: CGFloat,
        onConfirm: @escaping (CGRect) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.backingScale = backingScale
        self.onConfirm = onConfirm
        self.onCancel = onCancel
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Esc
            onCancel()
        } else if (event.keyCode == 36 || event.keyCode == 76) && selectionRect.width >= 32 && selectionRect.height >= 32 {
            onConfirm(selectionRect)
        }
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if selectionRect.width >= 32 && selectionRect.height >= 32 {
            if confirmButtonRect.contains(p) {
                onConfirm(selectionRect)
                return
            }
            if cancelButtonRect.contains(p) {
                onCancel()
                return
            }
            if selectionRect.contains(p) {
                isDraggingMove = true
                moveAnchorOffset = CGPoint(x: p.x - selectionRect.origin.x, y: p.y - selectionRect.origin.y)
                return
            }
        }
        isDraggingMove = false
        dragOrigin = p
        selectionRect = CGRect(origin: p, size: .zero)
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if isDraggingMove {
            let nx = max(0, min(bounds.width - selectionRect.width, p.x - moveAnchorOffset.x))
            let ny = max(0, min(bounds.height - selectionRect.height, p.y - moveAnchorOffset.y))
            selectionRect.origin = CGPoint(x: nx, y: ny)
            needsDisplay = true
            return
        }
        guard let origin = dragOrigin else { return }
        let x = min(origin.x, p.x)
        let y = min(origin.y, p.y)
        let w = abs(p.x - origin.x)
        let h = abs(p.y - origin.y)
        selectionRect = CGRect(x: x, y: y, width: w, height: h).intersection(bounds)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        dragOrigin = nil
        isDraggingMove = false
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        // Dim overlay with clear cutout for selection
        ctx.saveGState()
        let fullPath = CGMutablePath()
        fullPath.addRect(bounds)
        if selectionRect.width >= 4 && selectionRect.height >= 4 {
            fullPath.addRect(selectionRect)
            ctx.addPath(fullPath)
            ctx.setFillColor(NSColor.black.withAlphaComponent(0.45).cgColor)
            ctx.fillPath(using: .evenOdd)
        } else {
            ctx.setFillColor(NSColor.black.withAlphaComponent(0.38).cgColor)
            ctx.fill(bounds)
        }
        ctx.restoreGState()

        if selectionRect.width < 16 || selectionRect.height < 16 {
            drawCenterHint("拖拽框选录制区域 · 按 Esc 取消")
            confirmButtonRect = .zero
            cancelButtonRect = .zero
            return
        }

        // Selection frame border + corner handles
        let borderPath = NSBezierPath(rect: selectionRect)
        borderPath.lineWidth = 2
        NSColor.systemRed.withAlphaComponent(0.95).setStroke()
        borderPath.stroke()

        let handles: [CGPoint] = [
            CGPoint(x: selectionRect.minX, y: selectionRect.minY),
            CGPoint(x: selectionRect.maxX, y: selectionRect.minY),
            CGPoint(x: selectionRect.minX, y: selectionRect.maxY),
            CGPoint(x: selectionRect.maxX, y: selectionRect.maxY)
        ]
        NSColor.white.setFill()
        for pt in handles {
            NSBezierPath(ovalIn: CGRect(x: pt.x - 4, y: pt.y - 4, width: 8, height: 8)).fill()
        }

        // Dimensions badge above selection
        let pxW = Int(round(selectionRect.width * backingScale))
        let pxH = Int(round(selectionRect.height * backingScale))
        let dimText = "\(pxW) × \(pxH) px"
        drawPill(text: dimText, at: CGPoint(x: selectionRect.minX, y: max(12, selectionRect.minY - 30)), bg: NSColor.black.withAlphaComponent(0.8))

        // Action bar below selection
        let barY = min(bounds.height - 46, selectionRect.maxY + 10)
        let barX = max(12, min(bounds.width - 208, selectionRect.maxX - 196))
        cancelButtonRect = CGRect(x: barX, y: barY, width: 76, height: 30)
        confirmButtonRect = CGRect(x: barX + 84, y: barY, width: 112, height: 30)

        drawButton(rect: cancelButtonRect, title: "取消", bg: NSColor.black.withAlphaComponent(0.82), fg: .white)
        drawButton(rect: confirmButtonRect, title: "● 开始录制", bg: NSColor.systemRed, fg: .white)
    }

    private func drawCenterHint(_ text: String) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        let pillRect = CGRect(
            x: bounds.midX - size.width / 2 - 18,
            y: bounds.midY - size.height / 2 - 10,
            width: size.width + 36,
            height: size.height + 20
        )
        NSColor.black.withAlphaComponent(0.75).setFill()
        NSBezierPath(roundedRect: pillRect, xRadius: pillRect.height / 2, yRadius: pillRect.height / 2).fill()
        (text as NSString).draw(at: CGPoint(x: pillRect.minX + 18, y: pillRect.minY + 10), withAttributes: attrs)
    }

    private func drawPill(text: String, at origin: CGPoint, bg: NSColor) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        let rect = CGRect(x: origin.x, y: origin.y, width: size.width + 16, height: 22)
        bg.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
        (text as NSString).draw(at: CGPoint(x: rect.minX + 8, y: rect.minY + 3.5), withAttributes: attrs)
    }

    private func drawButton(rect: CGRect, title: String, bg: NSColor, fg: NSColor) {
        bg.setFill()
        let path = NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2)
        path.fill()
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .semibold),
            .foregroundColor: fg
        ]
        let size = (title as NSString).size(withAttributes: attrs)
        (title as NSString).draw(
            at: CGPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2),
            withAttributes: attrs
        )
    }
}

// MARK: - Interactive Window Picker Overlay

@MainActor
private final class WindowSelectionOverlayController {
    private var panels: [KeyableOverlayPanel] = []
    private let windows: [SCWindow]
    private let completion: (SCWindow?) -> Void
    private var finished = false

    init(windows: [SCWindow], completion: @escaping (SCWindow?) -> Void) {
        self.windows = windows
        self.completion = completion
    }

    func show() {
        let primaryHeight = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? NSScreen.main?.frame.height ?? 1440

        for screen in NSScreen.screens {
            let p = KeyableOverlayPanel(
                contentRect: screen.frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.level = .screenSaver
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

            let view = WindowSelectionCanvasView(
                frame: NSRect(origin: .zero, size: screen.frame.size),
                screenFrameAppKit: screen.frame,
                primaryScreenHeight: primaryHeight,
                windows: windows,
                onSelect: { [weak self] win in self?.finish(win) },
                onCancel: { [weak self] in self?.finish(nil) }
            )
            p.contentView = view
            panels.append(p)
            p.makeKeyAndOrderFront(nil)
            p.makeFirstResponder(view)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    func dismiss() {
        for p in panels {
            p.orderOut(nil)
            p.close()
        }
        panels.removeAll()
    }

    private func finish(_ window: SCWindow?) {
        guard !finished else { return }
        finished = true
        dismiss()
        completion(window)
    }
}

private final class WindowSelectionCanvasView: NSView {
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    private let screenFrameAppKit: CGRect
    private let primaryScreenHeight: CGFloat
    private let windows: [SCWindow]
    private let onSelect: (SCWindow) -> Void
    private let onCancel: () -> Void
    private var hoveredWindow: SCWindow?
    private var trackingAreaRef: NSTrackingArea?

    init(
        frame: NSRect,
        screenFrameAppKit: CGRect,
        primaryScreenHeight: CGFloat,
        windows: [SCWindow],
        onSelect: @escaping (SCWindow) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.screenFrameAppKit = screenFrameAppKit
        self.primaryScreenHeight = primaryScreenHeight
        self.windows = windows
        self.onSelect = onSelect
        self.onCancel = onCancel
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onCancel() }
    }

    override func mouseMoved(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let globalQuartz = localToQuartzGlobal(local)
        hoveredWindow = windows.first { $0.frame.contains(globalQuartz) }
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let globalQuartz = localToQuartzGlobal(local)
        if let target = windows.first(where: { $0.frame.contains(globalQuartz) }) {
            onSelect(target)
        } else {
            onCancel()
        }
    }

    private func localToQuartzGlobal(_ localFlipped: CGPoint) -> CGPoint {
        let appKitX = screenFrameAppKit.origin.x + localFlipped.x
        let appKitY = screenFrameAppKit.maxY - localFlipped.y
        return CGPoint(x: appKitX, y: primaryScreenHeight - appKitY)
    }

    private func quartzRectToLocal(_ qRect: CGRect) -> CGRect {
        let appKitY = primaryScreenHeight - (qRect.origin.y + qRect.height)
        let localX = qRect.origin.x - screenFrameAppKit.origin.x
        let localY = screenFrameAppKit.maxY - (appKitY + qRect.height)
        return CGRect(x: localX, y: localY, width: qRect.width, height: qRect.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.26).setFill()
        bounds.fill()

        if let win = hoveredWindow {
            let rect = quartzRectToLocal(win.frame).intersection(bounds)
            if rect.width > 10 && rect.height > 10 {
                NSColor.systemCyan.withAlphaComponent(0.16).setFill()
                let path = NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10)
                path.fill()
                path.lineWidth = 3
                NSColor.systemCyan.withAlphaComponent(0.95).setStroke()
                path.stroke()

                let appName = win.owningApplication?.applicationName ?? "应用窗口"
                let title = (win.title?.isEmpty == false) ? "\(appName) · \(win.title!)" : appName
                let label = "单击录制：\(title)（Esc 取消）"
                drawBanner(label, centeredIn: rect)
            }
        } else {
            drawBanner("移动鼠标悬停到目标窗口并单击录制 · 按 Esc 取消", centeredIn: bounds)
        }
    }

    private func drawBanner(_ text: String, centeredIn rect: CGRect) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13.5, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let clampedText = text.count > 48 ? String(text.prefix(48)) + "…" : text
        let size = (clampedText as NSString).size(withAttributes: attrs)
        let pill = CGRect(
            x: max(16, min(bounds.width - size.width - 48, rect.midX - size.width / 2 - 16)),
            y: max(16, min(bounds.height - 50, rect.midY - size.height / 2 - 9)),
            width: size.width + 32,
            height: size.height + 18
        )
        NSColor.black.withAlphaComponent(0.82).setFill()
        NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2).fill()
        (clampedText as NSString).draw(at: CGPoint(x: pill.minX + 16, y: pill.minY + 9), withAttributes: attrs)
    }
}

// MARK: - Click Highlight Ripple Overlay (Zero Idle Cost)

@MainActor
private final class ClickHighlightOverlayController {
    private var panel: NSPanel?
    private var canvas: ClickRippleCanvasView?
    private var mouseMonitor: Any?
    private let screen: NSScreen

    var windowID: CGWindowID? {
        guard let num = panel?.windowNumber, num > 0 else { return nil }
        return CGWindowID(num)
    }

    init(screen: NSScreen) {
        self.screen = screen
    }

    func show() {
        let p = NSPanel(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.level = .screenSaver
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let view = ClickRippleCanvasView(frame: NSRect(origin: .zero, size: screen.frame.size))
        view.wantsLayer = true
        p.contentView = view
        p.orderFrontRegardless()
        panel = p
        canvas = view

        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let globalPt = NSEvent.mouseLocation
                guard self.screen.frame.contains(globalPt) else { return }
                let localPt = CGPoint(
                    x: globalPt.x - self.screen.frame.origin.x,
                    y: globalPt.y - self.screen.frame.origin.y
                )
                let color: NSColor = (event.type == .rightMouseDown) ? .systemOrange : .systemCyan
                self.canvas?.spawnRipple(at: localPt, color: color)
            }
        }
    }

    func dismiss() {
        if let monitor = mouseMonitor {
            NSEvent.removeMonitor(monitor)
            mouseMonitor = nil
        }
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
        canvas = nil
    }
}

private final class ClickRippleCanvasView: NSView {
    func spawnRipple(at point: CGPoint, color: NSColor) {
        guard let rootLayer = layer else { return }
        let ring = CAShapeLayer()
        let baseDiameter: CGFloat = 14
        ring.bounds = CGRect(x: 0, y: 0, width: baseDiameter, height: baseDiameter)
        ring.position = point
        ring.path = CGPath(ellipseIn: ring.bounds, transform: nil)
        ring.fillColor = color.withAlphaComponent(0.24).cgColor
        ring.strokeColor = color.withAlphaComponent(0.95).cgColor
        ring.lineWidth = 2.5
        rootLayer.addSublayer(ring)

        let scaleAnim = CABasicAnimation(keyPath: "transform.scale")
        scaleAnim.fromValue = 0.6
        scaleAnim.toValue = 3.4

        let opacityAnim = CABasicAnimation(keyPath: "opacity")
        opacityAnim.fromValue = 1.0
        opacityAnim.toValue = 0.0

        let group = CAAnimationGroup()
        group.animations = [scaleAnim, opacityAnim]
        group.duration = 0.36
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.isRemovedOnCompletion = false
        group.fillMode = .forwards

        CATransaction.begin()
        CATransaction.setCompletionBlock {
            ring.removeFromSuperlayer()
        }
        ring.add(group, forKey: "ripple")
        CATransaction.commit()
    }
}

// MARK: - Countdown Overlay

@MainActor
private final class RecordingCountdownOverlayController {
    private var panel: KeyableOverlayPanel?
    private let screen: NSScreen
    private let onCancel: () -> Void
    private var label: NSTextField?

    init(screen: NSScreen, onCancel: @escaping () -> Void) {
        self.screen = screen
        self.onCancel = onCancel
    }

    func show(count: Int) {
        let size = NSSize(width: 150, height: 150)
        let origin = NSPoint(x: screen.frame.midX - size.width / 2, y: screen.frame.midY - size.height / 2)
        let p = KeyableOverlayPanel(
            contentRect: NSRect(origin: origin, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.level = .screenSaver
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let container = CountdownContainerView(frame: NSRect(origin: .zero, size: size), onCancel: onCancel)
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.78).cgColor
        container.layer?.cornerRadius = 75
        container.layer?.borderWidth = 2
        container.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor

        let tf = NSTextField(labelWithString: "\(count)")
        tf.font = NSFont.monospacedDigitSystemFont(ofSize: 64, weight: .bold)
        tf.textColor = .white
        tf.alignment = .center
        tf.frame = NSRect(x: 0, y: 40, width: 150, height: 76)
        container.addSubview(tf)

        let hint = NSTextField(labelWithString: "Esc 取消")
        hint.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        hint.textColor = NSColor.white.withAlphaComponent(0.65)
        hint.alignment = .center
        hint.frame = NSRect(x: 0, y: 18, width: 150, height: 18)
        container.addSubview(hint)

        p.contentView = container
        panel = p
        label = tf
        p.makeKeyAndOrderFront(nil)
        p.makeFirstResponder(container)
    }

    func update(count: Int) {
        label?.stringValue = "\(count)"
    }

    func dismiss() {
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
        label = nil
    }
}

private final class CountdownContainerView: NSView {
    override var acceptsFirstResponder: Bool { true }
    private let onCancel: () -> Void
    init(frame: NSRect, onCancel: @escaping () -> Void) {
        self.onCancel = onCancel
        super.init(frame: frame)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onCancel() }
    }
}

// MARK: - NSScreen Display ID Helper

private extension NSScreen {
    var displayIDNumber: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map { CGDirectDisplayID($0.uint32Value) } ?? CGMainDisplayID()
    }
}

extension Notification.Name {
    static let closeNotchForRecording = Notification.Name("CloseNotchForRecording")
}
