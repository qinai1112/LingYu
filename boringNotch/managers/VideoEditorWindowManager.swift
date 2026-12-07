//
//  VideoEditorWindowManager.swift
//  boringNotch
//
//  Standalone dark macOS window manager + ViewModel for the demo trim & export editor.
//  Created on demand and fully destroyed on close for zero idle memory/CPU usage.
//  Always exports to the source video's parent directory (never overwriting original files).
//

import AppKit
import AVFoundation
import Combine
import Foundation
import SwiftUI

// MARK: - Window Manager (Zero Idle Overhead)

@MainActor
final class VideoEditorWindowManager: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = VideoEditorWindowManager()

    private var windowController: NSWindowController?
    private var viewModel: VideoEditorViewModel?

    private override init() {
        super.init()
    }

    func open(url: URL) {
        // Reuse/replace if already open so we never leak duplicate players
        if let existingVM = viewModel, let existingWC = windowController {
            existingVM.loadVideo(url: url)
            existingWC.window?.title = "演示精剪 · \(url.lastPathComponent)"
            NSApp.activate(ignoringOtherApps: true)
            existingWC.window?.makeKeyAndOrderFront(nil)
            return
        }

        let vm = VideoEditorViewModel(url: url)
        self.viewModel = vm

        let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let winSize = NSSize(width: min(860, visible.width * 0.82), height: min(580, visible.height * 0.82))
        let origin = NSPoint(
            x: round(visible.midX - winSize.width / 2),
            y: round(visible.midY - winSize.height / 2)
        )

        let window = NSWindow(
            contentRect: NSRect(origin: origin, size: winSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "演示精剪 · \(url.lastPathComponent)"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.minSize = NSSize(width: 720, height: 500)
        window.backgroundColor = NSColor(calibratedWhite: 0.08, alpha: 1.0)
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.delegate = self

        let hosting = NSHostingView(
            rootView: VideoEditorView(
                vm: vm,
                onCloseWindow: { [weak window] in
                    window?.close()
                }
            )
        )
        window.contentView = hosting

        let wc = NSWindowController(window: window)
        windowController = wc

        NSApp.activate(ignoringOtherApps: true)
        wc.showWindow(nil)
        window.makeKeyAndOrderFront(nil)
    }

    func closeIfOpen() {
        windowController?.window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        viewModel?.teardown()
        viewModel = nil
        windowController?.window?.contentView = nil
        windowController = nil
    }
}

// MARK: - Editor ViewModel

enum VideoExportPhase: Equatable {
    case idle
    case exporting(progress: Double, stage: String)
    case completed(outputURL: URL)
    case failed(message: String)
}

@MainActor
final class VideoEditorViewModel: ObservableObject {
    @Published var sourceURL: URL
    @Published var editState = VideoDemoEditState()
    @Published private(set) var duration: Double = 0
    @Published private(set) var naturalSize: CGSize = CGSize(width: 1920, height: 1080)
    @Published private(set) var nominalFPS: Double = 60
    @Published private(set) var fileSizeBytes: Int64 = 0
    @Published private(set) var hasAudioTrack: Bool = false

    @Published var currentTime: Double = 0
    @Published var isPlaying: Bool = false
    @Published var thumbnails: [NSImage] = []
    @Published var isEditingCrop: Bool = false
    @Published var selectedZoomID: UUID?
    @Published var exportPhase: VideoExportPhase = .idle

    let player = AVPlayer()

    private var asset: AVURLAsset?
    private var timeObserverToken: Any?
    private var endObserver: Any?
    private var compositionRebuildTask: Task<Void, Never>?
    private var thumbnailTask: Task<Void, Never>?
    private var exportTask: Task<Void, Never>?
    private var activeXPCJobID: String?
    private var activeExportSession: AVAssetExportSession?

    init(url: URL) {
        self.sourceURL = url
        loadVideo(url: url)
    }

    // MARK: - Loading & Lifecycle

    func loadVideo(url: URL) {
        cancelExport()
        pause()
        removePlayerObservers()
        thumbnailTask?.cancel()
        compositionRebuildTask?.cancel()

        sourceURL = url
        exportPhase = .idle
        isEditingCrop = false
        selectedZoomID = nil
        thumbnails = []

        let newAsset = AVURLAsset(url: url)
        self.asset = newAsset

        let dur = CMTimeGetSeconds(newAsset.duration)
        let safeDur = (dur.isFinite && dur > 0) ? dur : 0.1
        duration = safeDur

        if let vTrack = newAsset.tracks(withMediaType: .video).first {
            let transformed = vTrack.naturalSize.applying(vTrack.preferredTransform)
            naturalSize = CGSize(width: max(2, abs(transformed.width)), height: max(2, abs(transformed.height)))
            let rate = Double(vTrack.nominalFrameRate)
            nominalFPS = rate > 1 ? rate : 60
        } else {
            naturalSize = CGSize(width: 1920, height: 1080)
            nominalFPS = 60
        }
        hasAudioTrack = !newAsset.tracks(withMediaType: .audio).isEmpty
        fileSizeBytes = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)

        var freshState = VideoDemoEditState()
        freshState.trimStart = 0
        freshState.trimEnd = safeDur
        editState = freshState
        currentTime = 0

        let item = AVPlayerItem(asset: newAsset)
        player.replaceCurrentItem(with: item)
        player.isMuted = editState.muteAudio
        installPlayerObservers()
        generateFilmstripThumbnails(for: newAsset, totalDuration: safeDur)
    }

    func teardown() {
        cancelExport()
        pause()
        removePlayerObservers()
        compositionRebuildTask?.cancel()
        compositionRebuildTask = nil
        thumbnailTask?.cancel()
        thumbnailTask = nil
        player.replaceCurrentItem(with: nil)
        thumbnails = []
        asset = nil
    }

    // MARK: - Playback Controls

    func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    func play() {
        if currentTime < editState.trimStart || currentTime >= editState.trimEnd - 0.05 {
            seek(to: editState.trimStart)
        }
        player.isMuted = editState.muteAudio
        player.play()
        isPlaying = true
    }

    func pause() {
        player.pause()
        isPlaying = false
    }

    func seek(to seconds: Double) {
        let clamped = max(0, min(duration, seconds))
        currentTime = clamped
        let cm = CMTime(seconds: clamped, preferredTimescale: 600)
        player.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    // MARK: - Edit Mutations & Live GPU Composition Sync

    func schedulePreviewCompositionUpdate() {
        player.isMuted = editState.muteAudio
        compositionRebuildTask?.cancel()
        compositionRebuildTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(55))
            guard !Task.isCancelled, let self else { return }
            self.applyPreviewCompositionNow()
        }
    }

    private func applyPreviewCompositionNow() {
        guard let asset, let item = player.currentItem else { return }
        var previewState = editState
        if isEditingCrop {
            // While dragging crop handles, show full uncropped frame underneath the interactive crop box
            previewState.cropRect = CGRect(x: 0, y: 0, width: 1, height: 1)
            previewState.enableBackground = false
            previewState.zoomSegments = []
        }
        if previewState.requiresPreviewComposition {
            // Keep preview crisp and responsive at up to 1080p on GPU
            let previewMaxH = min(1080, Int(naturalSize.height))
            let comp = VideoDemoCompositionBuilder.build(
                for: asset,
                state: previewState,
                compositionTimeOffset: 0,
                targetMaxHeight: previewMaxH,
                renderFPS: min(60, max(30, Int(nominalFPS.rounded())))
            )
            item.videoComposition = comp
        } else {
            item.videoComposition = nil
        }
        // Refresh current paused frame immediately so visual tweaks reflect right away
        if !isPlaying {
            let cm = CMTime(seconds: currentTime, preferredTimescale: 600)
            player.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero)
        }
    }

    func resetCrop() {
        editState.cropRect = CGRect(x: 0, y: 0, width: 1, height: 1)
        schedulePreviewCompositionUpdate()
    }

    func addZoomSegmentAtPlayhead() {
        let trimmedLen = max(0.5, editState.trimEnd - editState.trimStart)
        let defaultDur = min(2.4, max(0.8, trimmedLen * 0.35))
        let start = max(editState.trimStart, min(editState.trimEnd - defaultDur, currentTime))
        let seg = DemoZoomSegment(
            startTime: start,
            duration: defaultDur,
            scale: 1.8,
            focusX: 0.5,
            focusY: 0.5
        )
        editState.zoomSegments.append(seg)
        editState.zoomSegments.sort { $0.startTime < $1.startTime }
        selectedZoomID = seg.id
        isEditingCrop = false
        // Seek into middle of the newly added zoom segment so user sees zoomed preview immediately
        seek(to: min(editState.trimEnd, seg.startTime + seg.duration * 0.4))
        schedulePreviewCompositionUpdate()
    }

    func updateSelectedZoom(_ transform: (inout DemoZoomSegment) -> Void) {
        guard let id = selectedZoomID,
              let idx = editState.zoomSegments.firstIndex(where: { $0.id == id }) else { return }
        transform(&editState.zoomSegments[idx])
        // Clamp bounds inside duration
        editState.zoomSegments[idx].duration = max(0.4, min(duration - editState.zoomSegments[idx].startTime, editState.zoomSegments[idx].duration))
        editState.zoomSegments[idx].scale = max(1.2, min(2.5, editState.zoomSegments[idx].scale))
        editState.zoomSegments[idx].focusX = max(0.0, min(1.0, editState.zoomSegments[idx].focusX))
        editState.zoomSegments[idx].focusY = max(0.0, min(1.0, editState.zoomSegments[idx].focusY))
        schedulePreviewCompositionUpdate()
    }

    func deleteZoomSegment(id: UUID) {
        editState.zoomSegments.removeAll { $0.id == id }
        if selectedZoomID == id {
            selectedZoomID = editState.zoomSegments.first?.id
        }
        schedulePreviewCompositionUpdate()
    }

    // MARK: - Smart Export (Always Same Directory as Source Video)

    func startExport() {
        guard case .exporting = exportPhase else {
            pause()
            exportTask?.cancel()
            exportPhase = .exporting(progress: 0.02, stage: "正在准备导出…")

            let snapshotState = editState
            let srcURL = sourceURL
            let srcAsset = asset

            exportTask = Task { @MainActor [weak self] in
                guard let self else { return }
                await self.executeExportPipeline(sourceURL: srcURL, asset: srcAsset, state: snapshotState)
            }
            return
        }
    }

    func cancelExport() {
        exportTask?.cancel()
        exportTask = nil
        activeExportSession?.cancelExport()
        activeExportSession = nil
        if let jobId = activeXPCJobID {
            activeXPCJobID = nil
            Task.detached {
                _ = await XPCHelperClient.shared.cancelVideoTrimExport(jobId: jobId)
            }
        }
        if case .exporting = exportPhase {
            exportPhase = .idle
        }
    }

    func openOtherVideoFromPanel() {
        let panel = NSOpenPanel()
        panel.title = "选择要精剪的视频"
        panel.allowedContentTypes = [.mpeg4Movie, .quickTimeMovie, .movie]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            loadVideo(url: url)
        }
    }

    func revealSourceInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([sourceURL])
    }

    func revealOutputInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    // MARK: - Export Pipeline

    private func executeExportPipeline(sourceURL: URL, asset: AVURLAsset?, state: VideoDemoEditState) async {
        // Resolve effective preset: if user selected losslessTrim but enabled crop or demo styling, automatically render MP4
        let effectivePreset: VideoExportPreset = {
            if state.exportPreset == .losslessTrim && (state.hasDemoStyling || state.hasCrop || state.resolutionPreset != .original || state.fpsPreset != .original) {
                return .mp4Share
            }
            return state.exportPreset
        }()

        let fileSuffix: String = {
            if state.hasDemoStyling && effectivePreset != .gifHighQuality {
                return effectivePreset == .mp4Compressed ? "_演示压缩" : "_演示"
            }
            return effectivePreset.fileSuffix
        }()

        // Route A: Demo styling (gradient backdrop / smooth Metal zoom) requires GPU AVAssetExportSession first
        if state.hasDemoStyling, let asset {
            let needsFFmpegPostPass = (effectivePreset == .gifHighQuality)
                || (effectivePreset == .mp4Compressed)
                || (state.fpsPreset != .original)
                || !isInsideWritableContainer(sourceURL.deletingLastPathComponent())

            let targetOutputURL: URL
            if needsFFmpegPostPass {
                targetOutputURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("bn_demo_stage_\(UUID().uuidString).mp4")
            } else {
                targetOutputURL = uniqueOutputURL(
                    in: sourceURL.deletingLastPathComponent(),
                    stem: sourceURL.deletingPathExtension().lastPathComponent + fileSuffix,
                    ext: "mp4"
                )
            }

            let progressSpan = needsFFmpegPostPass ? 0.55 : 0.98
            let gpuResult = await renderGPUStyledClip(
                asset: asset,
                state: state,
                outputURL: targetOutputURL,
                progressScale: progressSpan
            )

            guard !Task.isCancelled else {
                try? FileManager.default.removeItem(at: targetOutputURL)
                return
            }

            guard gpuResult.success, FileManager.default.fileExists(atPath: targetOutputURL.path) else {
                try? FileManager.default.removeItem(at: targetOutputURL)
                exportPhase = .failed(message: gpuResult.error ?? "演示特效 GPU 渲染失败")
                return
            }

            if !needsFFmpegPostPass {
                finishExportSuccess(outputURL: targetOutputURL)
                return
            }

            // Stage 2: Hand off pre-trimmed GPU-styled temp video to unsandboxed XPC FFmpeg engine
            // (writes directly into sourceURL's exact parent directory and deletes temp file afterwards!)
            let xpcPreset: String = {
                switch effectivePreset {
                case .gifHighQuality: return "gifHighQuality"
                case .mp4Compressed: return "mp4Compressed"
                case .mp4Share, .losslessTrim:
                    return (state.fpsPreset == .original) ? "losslessTrim" : "mp4Share"
                }
            }()

            await runXPCExport(
                sourcePath: sourceURL.path,
                effectiveInputPath: targetOutputURL.path,
                preset: xpcPreset,
                state: state,
                inputIsPreTrimmed: true,
                fileSuffix: fileSuffix,
                deleteInputAfter: true,
                progressBase: 0.55,
                progressSpan: 0.45
            )
            return
        }

        // Route B: Direct XPC FFmpeg 9.1 / VideoToolbox export (fast lossless trim / crop / MP4 / two-pass GIF)
        await runXPCExport(
            sourcePath: sourceURL.path,
            effectiveInputPath: sourceURL.path,
            preset: effectivePreset.rawValue,
            state: state,
            inputIsPreTrimmed: false,
            fileSuffix: fileSuffix,
            deleteInputAfter: false,
            progressBase: 0.0,
            progressSpan: 1.0
        )
    }

    private func renderGPUStyledClip(
        asset: AVURLAsset,
        state: VideoDemoEditState,
        outputURL: URL,
        progressScale: Double
    ) async -> (success: Bool, error: String?) {
        let composition = AVMutableComposition()
        let startCM = CMTime(seconds: max(0, state.trimStart), preferredTimescale: 600)
        let durCM = CMTime(seconds: max(0.1, state.trimEnd - state.trimStart), preferredTimescale: 600)
        let timeRange = CMTimeRange(start: startCM, duration: durCM)

        guard let srcVideo = asset.tracks(withMediaType: .video).first,
              let compVideo = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            return (false, "无法读取视频轨道")
        }

        do {
            try compVideo.insertTimeRange(timeRange, of: srcVideo, at: .zero)
            compVideo.preferredTransform = srcVideo.preferredTransform
            if !state.muteAudio {
                for srcAudio in asset.tracks(withMediaType: .audio) {
                    if let compAudio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
                        try? compAudio.insertTimeRange(timeRange, of: srcAudio, at: .zero)
                    }
                }
            }
        } catch {
            return (false, "组装剪辑轨道失败：\(error.localizedDescription)")
        }

        let targetFPS: Int = {
            if state.fpsPreset != .original { return state.fpsPreset.rawValue }
            return min(60, max(30, Int(nominalFPS.rounded())))
        }()

        guard let videoComp = VideoDemoCompositionBuilder.build(
            for: composition,
            state: state,
            compositionTimeOffset: state.trimStart,
            targetMaxHeight: state.resolutionPreset.rawValue,
            renderFPS: targetFPS
        ) else {
            return (false, "无法构建 GPU 渲染管线")
        }

        try? FileManager.default.removeItem(at: outputURL)

        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
            return (false, "无法创建系统导出会话")
        }
        session.outputURL = outputURL
        session.outputFileType = .mp4
        session.videoComposition = videoComp
        session.shouldOptimizeForNetworkUse = true
        activeExportSession = session

        let exportFinished: Void = await withCheckedContinuation { continuation in
            session.exportAsynchronously {
                continuation.resume(returning: ())
            }

            Task { @MainActor [weak self, weak session] in
                while let session, session.status == .waiting || session.status == .exporting {
                    let p = Double(session.progress) * progressScale
                    let pct = Int(round(p * 100))
                    self?.exportPhase = .exporting(progress: max(0.03, p), stage: "Metal GPU 渲染特效 (\(pct)%)…")
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
        }
        _ = exportFinished
        activeExportSession = nil

        if session.status == .completed {
            return (true, nil)
        }
        return (false, session.error?.localizedDescription ?? "渲染中止")
    }

    private func runXPCExport(
        sourcePath: String,
        effectiveInputPath: String,
        preset: String,
        state: VideoDemoEditState,
        inputIsPreTrimmed: Bool,
        fileSuffix: String,
        deleteInputAfter: Bool,
        progressBase: Double,
        progressSpan: Double
    ) async {
        struct WireOptions: Encodable {
            let sourcePath: String
            let effectiveInputPath: String
            let outputDirectory: String?
            let preset: String
            let trimStart: Double
            let trimEnd: Double
            let inputIsPreTrimmed: Bool
            let cropX: Double
            let cropY: Double
            let cropW: Double
            let cropH: Double
            let targetMaxHeight: Int
            let targetFPS: Int
            let muteAudio: Bool
            let fileNameSuffix: String
            let deleteEffectiveInputAfterExport: Bool
        }

        let targetFPS: Int = {
            if preset == "gifHighQuality" && state.fpsPreset == .original {
                return 15
            }
            return state.fpsPreset.rawValue
        }()

        let targetMaxH: Int = {
            if preset == "gifHighQuality" && state.resolutionPreset == .original {
                return 720
            }
            return state.resolutionPreset.rawValue
        }()

        let payload = WireOptions(
            sourcePath: sourcePath,
            effectiveInputPath: effectiveInputPath,
            outputDirectory: nil, // Nil => always sourcePath's parent directory!
            preset: preset,
            trimStart: state.trimStart,
            trimEnd: state.trimEnd,
            inputIsPreTrimmed: inputIsPreTrimmed,
            cropX: Double(state.cropRect.origin.x),
            cropY: Double(state.cropRect.origin.y),
            cropW: Double(state.cropRect.size.width),
            cropH: Double(state.cropRect.size.height),
            targetMaxHeight: targetMaxH,
            targetFPS: targetFPS,
            muteAudio: state.muteAudio,
            fileNameSuffix: fileSuffix,
            deleteEffectiveInputAfterExport: deleteInputAfter
        )

        guard let jsonData = try? JSONEncoder().encode(payload),
              let jsonStr = String(data: jsonData, encoding: .utf8) else {
            exportPhase = .failed(message: "导出参数序列化失败")
            return
        }

        let jobId = UUID().uuidString
        activeXPCJobID = jobId
        let started = await XPCHelperClient.shared.startVideoTrimExport(jobId: jobId, optionsJSON: jsonStr)
        guard started else {
            activeXPCJobID = nil
            exportPhase = .failed(message: "无法启动 XPC 导出服务")
            return
        }

        while !Task.isCancelled {
            guard let snap = await XPCHelperClient.shared.getVideoTrimExportStatus(jobId: jobId) else {
                activeXPCJobID = nil
                exportPhase = .failed(message: "导出进程连接中断")
                return
            }

            let status = snap["status"] ?? "running"
            let rawProg = Double(snap["progress"] ?? "0") ?? 0
            let stage = snap["stage"] ?? "正在导出…"

            switch status {
            case "running":
                let combined = min(0.99, progressBase + rawProg * progressSpan)
                exportPhase = .exporting(progress: combined, stage: stage)
                try? await Task.sleep(for: .milliseconds(160))

            case "completed":
                activeXPCJobID = nil
                if let outPath = snap["outputPath"], !outPath.isEmpty {
                    finishExportSuccess(outputURL: URL(fileURLWithPath: outPath))
                } else {
                    exportPhase = .failed(message: "未获取到导出文件路径")
                }
                return

            case "cancelled":
                activeXPCJobID = nil
                exportPhase = .idle
                return

            default:
                activeXPCJobID = nil
                exportPhase = .failed(message: snap["error"]?.isEmpty == false ? snap["error"]! : "导出失败")
                return
            }
        }
    }

    private func finishExportSuccess(outputURL: URL) {
        exportPhase = .completed(outputURL: outputURL)
        ScreenRecorderManager.shared.loadSavedRecordings()
    }

    // MARK: - Observers & Thumbnails

    private func installPlayerObservers() {
        let interval = CMTime(seconds: 0.04, preferredTimescale: 600)
        timeObserverToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let sec = time.seconds
                guard sec.isFinite else { return }
                self.currentTime = sec
                if self.isPlaying && sec >= self.editState.trimEnd {
                    self.seek(to: self.editState.trimStart)
                    self.player.play()
                }
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: player.currentItem,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.seek(to: self.editState.trimStart)
                if self.isPlaying {
                    self.player.play()
                }
            }
        }
    }

    private func removePlayerObservers() {
        if let token = timeObserverToken {
            player.removeTimeObserver(token)
            timeObserverToken = nil
        }
        if let obs = endObserver {
            NotificationCenter.default.removeObserver(obs)
            endObserver = nil
        }
    }

    private func generateFilmstripThumbnails(for asset: AVURLAsset, totalDuration: Double) {
        let count = 12
        thumbnailTask = Task.detached(priority: .utility) {
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 180, height: 110)
            gen.requestedTimeToleranceBefore = CMTime(seconds: 0.2, preferredTimescale: 600)
            gen.requestedTimeToleranceAfter = CMTime(seconds: 0.2, preferredTimescale: 600)

            var images: [NSImage] = []
            for i in 0..<count {
                if Task.isCancelled { return }
                let fraction = (Double(i) + 0.5) / Double(count)
                let t = CMTime(seconds: max(0, totalDuration * fraction), preferredTimescale: 600)
                if let cg = try? gen.copyCGImage(at: t, actualTime: nil) {
                    images.append(NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)))
                }
            }
            let result = images
            await MainActor.run { [weak self] in
                self?.thumbnails = result
            }
        }
    }

    private func isInsideWritableContainer(_ dir: URL) -> Bool {
        let recDir = ScreenRecorderManager.shared.recordingsDirectory.standardizedFileURL.path
        let candidate = dir.standardizedFileURL.path
        return candidate == recDir || candidate.hasPrefix(recDir + "/")
    }

    private func uniqueOutputURL(in dir: URL, stem: String, ext: String) -> URL {
        let fm = FileManager.default
        let cleanStem = stem.isEmpty ? "录屏导出" : stem
        var candidate = dir.appendingPathComponent("\(cleanStem).\(ext)")
        var idx = 1
        while fm.fileExists(atPath: candidate.path) {
            candidate = dir.appendingPathComponent("\(cleanStem) (\(idx)).\(ext)")
            idx += 1
        }
        return candidate
    }
}
