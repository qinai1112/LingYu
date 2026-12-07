//
//  VideoEditorView.swift
//  boringNotch
//
//  Standalone dark demo trim & export editor UI:
//  - Frameless AVPlayerLayer preview with live Metal GPU backdrop & zoom preview
//  - Interactive crop box overlay & click-to-focus zoom crosshair
//  - Filmstrip timeline with dual trim handles, playhead scrubber, and zoom segment pills
//  - Compact 2-row demo styling & export inspector (always saves in source directory)
//

import AppKit
import AVFoundation
import SwiftUI

struct VideoEditorView: View {
    @ObservedObject var vm: VideoEditorViewModel
    let onCloseWindow: () -> Void

    @State private var spaceKeyMonitor: Any?

    private var trimmedDuration: Double {
        max(0.1, vm.editState.trimEnd - vm.editState.trimStart)
    }

    private var selectedZoomBinding: Binding<DemoZoomSegment>? {
        guard let id = vm.selectedZoomID,
              let idx = vm.editState.zoomSegments.firstIndex(where: { $0.id == id }) else {
            return nil
        }
        return Binding(
            get: {
                guard idx < vm.editState.zoomSegments.count else {
                    return DemoZoomSegment(startTime: 0)
                }
                return vm.editState.zoomSegments[idx]
            },
            set: { updated in
                guard idx < vm.editState.zoomSegments.count else { return }
                vm.editState.zoomSegments[idx] = updated
                vm.schedulePreviewCompositionUpdate()
            }
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().background(Color.white.opacity(0.08))

            previewStage
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 8)

            timelineSection
                .padding(.horizontal, 16)
                .padding(.bottom, 10)

            Divider().background(Color.white.opacity(0.08))

            inspectorSection
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

            Divider().background(Color.white.opacity(0.08))

            footerBar
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
        }
        .background(Color(nsColor: NSColor(calibratedWhite: 0.08, alpha: 1.0)))
        .preferredColorScheme(.dark)
        .onAppear {
            installSpaceMonitor()
        }
        .onDisappear {
            removeSpaceMonitor()
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 10) {
            // Leave room for macOS traffic light buttons
            Spacer().frame(width: 66)

            Image(systemName: "film.stack")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.cyan)

            Text(vm.sourceURL.lastPathComponent)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .truncationMode(.middle)

            Text("\(Int(vm.naturalSize.width))×\(Int(vm.naturalSize.height)) · \(Int(vm.nominalFPS.rounded()))fps · \(ScreenRecorderManager.formatDuration(vm.duration)) · \(ByteCountFormatter.string(fromByteCount: vm.fileSizeBytes, countStyle: .file))")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.gray)
                .lineLimit(1)

            Spacer()

            Button {
                vm.revealSourceInFinder()
            } label: {
                Label("原片目录", systemImage: "folder")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Color.white.opacity(0.08)))
            }
            .buttonStyle(.plain)

            Button {
                vm.openOtherVideoFromPanel()
            } label: {
                Label("打开其他视频", systemImage: "plus.rectangle.on.folder")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Color.white.opacity(0.08)))
            }
            .buttonStyle(.plain)
        }
        .padding(.trailing, 14)
        .frame(height: 38)
    }

    // MARK: - Preview Stage

    private var previewStage: some View {
        GeometryReader { geo in
            let videoAspect = effectivePreviewAspectRatio
            let fitted = fitSize(aspect: videoAspect, in: geo.size)

            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.black.opacity(0.55))

                ZStack {
                    EditorAVPlayerLayerView(player: vm.player)
                        .frame(width: fitted.width, height: fitted.height)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .onTapGesture {
                            if !vm.isEditingCrop && vm.selectedZoomID == nil {
                                vm.togglePlayPause()
                            }
                        }

                    // Crop box interactive overlay
                    if vm.isEditingCrop {
                        CropOverlayView(
                            cropRect: Binding(
                                get: { vm.editState.cropRect },
                                set: { rect in
                                    vm.editState.cropRect = rect
                                    vm.schedulePreviewCompositionUpdate()
                                }
                            )
                        )
                        .frame(width: fitted.width, height: fitted.height)
                    }

                    // Zoom focal-point crosshair overlay (click/drag anywhere to move focus)
                    if let zoomBinding = selectedZoomBinding, !vm.isEditingCrop {
                        ZoomFocusOverlayView(
                            focusX: zoomBinding.focusX,
                            focusY: zoomBinding.focusY,
                            scale: zoomBinding.wrappedValue.scale
                        )
                        .frame(width: fitted.width, height: fitted.height)
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                )
            }
        }
    }

    private var effectivePreviewAspectRatio: CGFloat {
        let baseW = max(1, vm.naturalSize.width)
        let baseH = max(1, vm.naturalSize.height)
        if vm.editState.hasCrop && !vm.isEditingCrop {
            return (baseW * vm.editState.cropRect.width) / max(1, baseH * vm.editState.cropRect.height)
        }
        return baseW / baseH
    }

    private func fitSize(aspect: CGFloat, in container: CGSize) -> CGSize {
        let safeW = max(80, container.width - 12)
        let safeH = max(80, container.height - 12)
        if safeW / safeH > aspect {
            return CGSize(width: safeH * aspect, height: safeH)
        } else {
            return CGSize(width: safeW, height: safeW / max(0.1, aspect))
        }
    }

    // MARK: - Timeline & Trim Bar

    private var timelineSection: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Button {
                    vm.togglePlayPause()
                } label: {
                    Image(systemName: vm.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 28, height: 24)
                        .background(Capsule().fill(Color.white.opacity(0.14)))
                }
                .buttonStyle(.plain)
                .help("播放 / 暂停（空格键）")

                Text("\(formatPreciseTime(vm.currentTime)) / \(formatPreciseTime(vm.duration))")
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.9))

                Text("已选片段 \(formatPreciseTime(trimmedDuration))")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.orange.opacity(0.15)))

                Spacer()

                if !vm.editState.zoomSegments.isEmpty {
                    Text("\(vm.editState.zoomSegments.count) 个缩放点")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.cyan)
                }

                Button {
                    vm.editState.trimStart = 0
                    vm.editState.trimEnd = vm.duration
                    vm.seek(to: 0)
                } label: {
                    Text("重置裁剪区间")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.gray)
                }
                .buttonStyle(.plain)
            }

            TrimFilmstripBar(
                duration: vm.duration,
                thumbnails: vm.thumbnails,
                trimStart: Binding(
                    get: { vm.editState.trimStart },
                    set: { val in
                        vm.editState.trimStart = val
                        if vm.currentTime < val { vm.seek(to: val) }
                    }
                ),
                trimEnd: Binding(
                    get: { vm.editState.trimEnd },
                    set: { val in
                        vm.editState.trimEnd = val
                        if vm.currentTime > val { vm.seek(to: val) }
                    }
                ),
                currentTime: Binding(
                    get: { vm.currentTime },
                    set: { vm.seek(to: $0) }
                ),
                zoomSegments: vm.editState.zoomSegments,
                selectedZoomID: $vm.selectedZoomID,
                onSelectZoom: { seg in
                    vm.isEditingCrop = false
                    vm.seek(to: min(vm.duration, seg.startTime + seg.duration * 0.4))
                }
            )
            .frame(height: 56)
        }
    }

    // MARK: - Demo Styling & Export Inspector

    private var inspectorSection: some View {
        VStack(spacing: 8) {
            // Row 1: Demo effects (Gradient backdrop + Crop + Zoom Keyframes)
            HStack(spacing: 8) {
                toggleChip(
                    title: "圆角渐变背景",
                    icon: "sparkles.rectangle.stack",
                    isOn: vm.editState.enableBackground,
                    tint: .purple
                ) {
                    vm.editState.enableBackground.toggle()
                    vm.schedulePreviewCompositionUpdate()
                }

                if vm.editState.enableBackground {
                    HStack(spacing: 5) {
                        ForEach(DemoBackgroundPreset.allCases) { preset in
                            Button {
                                vm.editState.backgroundPreset = preset
                                vm.schedulePreviewCompositionUpdate()
                            } label: {
                                Circle()
                                    .fill(preset.previewGradient)
                                    .frame(width: 18, height: 18)
                                    .overlay(
                                        Circle().strokeBorder(
                                            vm.editState.backgroundPreset == preset ? Color.white : Color.white.opacity(0.25),
                                            lineWidth: vm.editState.backgroundPreset == preset ? 2 : 0.8
                                        )
                                    )
                            }
                            .buttonStyle(.plain)
                            .help(preset.label)
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.white.opacity(0.06)))
                }

                toggleChip(
                    title: vm.isEditingCrop ? "完成裁剪" : (vm.editState.hasCrop ? "画幅裁剪(已裁)" : "画幅裁剪"),
                    icon: "crop",
                    isOn: vm.isEditingCrop || vm.editState.hasCrop,
                    tint: .orange
                ) {
                    vm.selectedZoomID = nil
                    vm.isEditingCrop.toggle()
                    vm.schedulePreviewCompositionUpdate()
                }

                if vm.editState.hasCrop {
                    Button {
                        vm.resetCrop()
                    } label: {
                        Text("复原")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.orange.opacity(0.9))
                    }
                    .buttonStyle(.plain)
                }

                Spacer()

                Button {
                    vm.addZoomSegmentAtPlayhead()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "plus.magnifyingglass")
                            .font(.system(size: 11, weight: .semibold))
                        Text("添加缩放点")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(.cyan)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Color.cyan.opacity(0.16)))
                    .overlay(Capsule().strokeBorder(Color.cyan.opacity(0.35), lineWidth: 0.8))
                }
                .buttonStyle(.plain)
                .help("在当前时间轴位置添加一个平滑局部放大聚焦点")
            }

            // Conditional micro-strip for editing the selected Zoom Segment
            if let zoomBinding = selectedZoomBinding {
                HStack(spacing: 10) {
                    Image(systemName: "scope")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.cyan)

                    Text("拖动画面准星定焦点")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.78))

                    HStack(spacing: 4) {
                        Text("倍率 \(String(format: "%.1fx", zoomBinding.wrappedValue.scale))")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.9))
                            .frame(width: 64, alignment: .leading)
                        Slider(value: zoomBinding.scale, in: 1.3...2.5, step: 0.1)
                            .frame(width: 90)
                    }

                    HStack(spacing: 4) {
                        Text("时长 \(String(format: "%.1fs", zoomBinding.wrappedValue.duration))")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.9))
                            .frame(width: 64, alignment: .leading)
                        Slider(
                            value: zoomBinding.duration,
                            in: 0.6...max(1.0, min(10.0, vm.duration - zoomBinding.wrappedValue.startTime)),
                            step: 0.2
                        )
                        .frame(width: 90)
                    }

                    Spacer()

                    Button {
                        vm.selectedZoomID = nil
                    } label: {
                        Text("完成")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.85))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.white.opacity(0.12)))
                    }
                    .buttonStyle(.plain)

                    Button {
                        vm.deleteZoomSegment(id: zoomBinding.wrappedValue.id)
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 11))
                            .foregroundStyle(.red.opacity(0.9))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.red.opacity(0.15)))
                    }
                    .buttonStyle(.plain)
                    .help("删除此缩放点")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.cyan.opacity(0.08))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.cyan.opacity(0.22), lineWidth: 0.8)
                        )
                )
            }

            // Row 2: Export Preset + Resolution + FPS + Mute
            HStack(spacing: 10) {
                HStack(spacing: 2) {
                    ForEach(VideoExportPreset.allCases) { preset in
                        let selected = vm.editState.exportPreset == preset
                        Button {
                            vm.editState.exportPreset = preset
                            if preset == .gifHighQuality {
                                if vm.editState.fpsPreset == .original || vm.editState.fpsPreset == .fps60 {
                                    vm.editState.fpsPreset = .fps15
                                }
                                if vm.editState.resolutionPreset == .original {
                                    vm.editState.resolutionPreset = .p720
                                }
                            } else if preset == .mp4Share && (vm.editState.fpsPreset == .fps15 || vm.editState.fpsPreset == .fps20) {
                                vm.editState.fpsPreset = .original
                            }
                        } label: {
                            Text(preset.label)
                                .font(.system(size: 11, weight: selected ? .semibold : .regular))
                                .foregroundStyle(selected ? .white : .gray)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(
                                    Capsule().fill(selected ? Color.white.opacity(0.18) : Color.clear)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(2)
                .background(Capsule().fill(Color.white.opacity(0.06)))

                if vm.editState.exportPreset != .losslessTrim || vm.editState.hasDemoStyling || vm.editState.hasCrop {
                    Picker("", selection: $vm.editState.resolutionPreset) {
                        ForEach(VideoResolutionPreset.allCases) { r in
                            Text(r.label).tag(r)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .frame(width: 76)

                    Picker("", selection: $vm.editState.fpsPreset) {
                        ForEach(availableFPSOptions) { f in
                            Text(f.label).tag(f)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .frame(width: 82)
                }

                Spacer()

                if vm.hasAudioTrack && vm.editState.exportPreset != .gifHighQuality {
                    toggleChip(
                        title: vm.editState.muteAudio ? "已静音" : "保留声音",
                        icon: vm.editState.muteAudio ? "speaker.slash.fill" : "speaker.wave.2.fill",
                        isOn: vm.editState.muteAudio,
                        tint: .red
                    ) {
                        vm.editState.muteAudio.toggle()
                        vm.player.isMuted = vm.editState.muteAudio
                    }
                }
            }
        }
    }

    private var availableFPSOptions: [VideoFPSPreset] {
        if vm.editState.exportPreset == .gifHighQuality {
            return [.fps20, .fps15, .fps30]
        }
        return [.original, .fps60, .fps30]
    }

    private func toggleChip(
        title: String,
        icon: String,
        isOn: Bool,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10.5, weight: .semibold))
                Text(title)
                    .font(.system(size: 11, weight: isOn ? .semibold : .medium))
            }
            .foregroundStyle(isOn ? tint : .white.opacity(0.75))
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Capsule().fill(isOn ? tint.opacity(0.18) : Color.white.opacity(0.07)))
            .overlay(Capsule().strokeBorder(isOn ? tint.opacity(0.38) : Color.clear, lineWidth: 0.8))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack(spacing: 12) {
            switch vm.exportPhase {
            case .idle:
                HStack(spacing: 5) {
                    Image(systemName: "checkmark.shield")
                        .font(.system(size: 11))
                        .foregroundStyle(.green.opacity(0.85))
                    Text("导出至原片同目录（自动命名，绝不覆盖原片）")
                        .font(.system(size: 11))
                        .foregroundStyle(.gray)
                }

            case .exporting(let progress, let stage):
                HStack(spacing: 8) {
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                        .tint(.cyan)
                        .frame(width: 140)
                    Text(stage)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.9))
                        .lineLimit(1)
                }

            case .completed(let outURL):
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text("已保存：\(outURL.lastPathComponent)")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.green)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Button {
                        vm.revealOutputInFinder(outURL)
                    } label: {
                        Text("在访达中显示")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.green.opacity(0.3)))
                    }
                    .buttonStyle(.plain)
                }

            case .failed(let msg):
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(msg)
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                }
            }

            Spacer()

            if case .exporting = vm.exportPhase {
                Button {
                    vm.cancelExport()
                } label: {
                    Text("取消导出")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(Color.white.opacity(0.12)))
                }
                .buttonStyle(.plain)
            } else {
                Button {
                    onCloseWindow()
                } label: {
                    Text("关闭")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.gray)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(Color.white.opacity(0.08)))
                }
                .buttonStyle(.plain)

                Button {
                    vm.startExport()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "square.and.arrow.down.fill")
                            .font(.system(size: 11))
                        Text(exportButtonTitle)
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(Color.effectiveAccent))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var exportButtonTitle: String {
        switch vm.editState.exportPreset {
        case .losslessTrim:
            return (vm.editState.hasDemoStyling || vm.editState.hasCrop) ? "导出 MP4" : "无损秒裁"
        case .mp4Share:
            return "导出 MP4"
        case .mp4Compressed:
            return "压缩导出"
        case .gifHighQuality:
            return "导出 GIF"
        }
    }

    private func formatPreciseTime(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "00:00.0" }
        let mins = Int(seconds) / 60
        let secs = seconds - Double(mins * 60)
        return String(format: "%02d:%04.1f", mins, secs)
    }

    // MARK: - Space Key Play/Pause

    private func installSpaceMonitor() {
        removeSpaceMonitor()
        spaceKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 49, event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty {
                Task { @MainActor in
                    vm.togglePlayPause()
                }
                return nil
            }
            return event
        }
    }

    private func removeSpaceMonitor() {
        if let m = spaceKeyMonitor {
            NSEvent.removeMonitor(m)
            spaceKeyMonitor = nil
        }
    }
}

// MARK: - Frameless AVPlayerLayer NSViewRepresentable

private struct EditorAVPlayerLayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> PlayerLayerHostView {
        let view = PlayerLayerHostView()
        view.playerLayer.player = player
        return view
    }

    func updateNSView(_ nsView: PlayerLayerHostView, context: Context) {
        if nsView.playerLayer.player !== player {
            nsView.playerLayer.player = player
        }
    }
}

private final class PlayerLayerHostView: NSView {
    let playerLayer = AVPlayerLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        playerLayer.videoGravity = .resizeAspect
        playerLayer.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }
}

// MARK: - Filmstrip Trim & Zoom Timeline

private struct TrimFilmstripBar: View {
    let duration: Double
    let thumbnails: [NSImage]
    @Binding var trimStart: Double
    @Binding var trimEnd: Double
    @Binding var currentTime: Double
    let zoomSegments: [DemoZoomSegment]
    @Binding var selectedZoomID: UUID?
    let onSelectZoom: (DemoZoomSegment) -> Void

    private let handleWidth: CGFloat = 12

    var body: some View {
        GeometryReader { geo in
            let w = max(1, geo.size.width)
            let h = geo.size.height
            let safeDur = max(0.1, duration)
            let startX = CGFloat(trimStart / safeDur) * w
            let endX = CGFloat(trimEnd / safeDur) * w
            let playX = max(0, min(w, CGFloat(currentTime / safeDur) * w))

            ZStack(alignment: .leading) {
                // Filmstrip thumbnails
                HStack(spacing: 0) {
                    if thumbnails.isEmpty {
                        Rectangle().fill(Color.white.opacity(0.07))
                    } else {
                        ForEach(Array(thumbnails.enumerated()), id: \.offset) { _, img in
                            Image(nsImage: img)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .frame(width: w / CGFloat(thumbnails.count), height: h - 14)
                                .clipped()
                        }
                    }
                }
                .frame(width: w, height: h - 14)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .offset(y: -5)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let ratio = max(0, min(1, value.location.x / w))
                            currentTime = Double(ratio) * safeDur
                        }
                )

                // Dimmed excluded regions outside [trimStart, trimEnd]
                HStack(spacing: 0) {
                    Color.black.opacity(0.62)
                        .frame(width: max(0, startX))
                    Spacer(minLength: 0)
                    Color.black.opacity(0.62)
                        .frame(width: max(0, w - endX))
                }
                .frame(width: w, height: h - 14)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .offset(y: -5)
                .allowsHitTesting(false)

                // Active trim border
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(Color.orange, lineWidth: 2)
                    .frame(width: max(handleWidth * 2, endX - startX), height: h - 14)
                    .offset(x: startX, y: -5)
                    .allowsHitTesting(false)

                // Left trim handle
                trimHandle(isLeft: true)
                    .frame(width: handleWidth, height: h - 14)
                    .offset(x: max(0, startX), y: -5)
                    .gesture(
                        DragGesture(minimumDistance: 0, coordinateSpace: .named("trimTrack"))
                            .onChanged { value in
                                let ratio = max(0, min(1, value.location.x / w))
                                let candidate = Double(ratio) * safeDur
                                trimStart = max(0, min(trimEnd - 0.3, candidate))
                            }
                    )

                // Right trim handle
                trimHandle(isLeft: false)
                    .frame(width: handleWidth, height: h - 14)
                    .offset(x: max(handleWidth, endX - handleWidth), y: -5)
                    .gesture(
                        DragGesture(minimumDistance: 0, coordinateSpace: .named("trimTrack"))
                            .onChanged { value in
                                let ratio = max(0, min(1, value.location.x / w))
                                let candidate = Double(ratio) * safeDur
                                trimEnd = min(safeDur, max(trimStart + 0.3, candidate))
                            }
                    )

                // Playhead indicator
                Capsule()
                    .fill(Color.white)
                    .frame(width: 2.5, height: h - 10)
                    .shadow(color: .black.opacity(0.8), radius: 2)
                    .offset(x: max(0, min(w - 2.5, playX - 1.25)), y: -5)
                    .allowsHitTesting(false)

                // Bottom Zoom Segments Track
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.05))
                        .frame(width: w, height: 10)

                    ForEach(zoomSegments) { seg in
                        let sx = CGFloat(seg.startTime / safeDur) * w
                        let sw = max(24, CGFloat(seg.duration / safeDur) * w)
                        let isSelected = selectedZoomID == seg.id

                        Capsule()
                            .fill(isSelected ? Color.cyan : Color.cyan.opacity(0.55))
                            .overlay(
                                Capsule().strokeBorder(isSelected ? Color.white : Color.clear, lineWidth: 1)
                            )
                            .frame(width: min(w - sx, sw), height: 10)
                            .offset(x: max(0, sx))
                            .onTapGesture {
                                selectedZoomID = seg.id
                                onSelectZoom(seg)
                            }
                    }
                }
                .offset(y: (h - 10) / 2)
            }
            .coordinateSpace(name: "trimTrack")
        }
    }

    private func trimHandle(isLeft: Bool) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(Color.orange)
            RoundedRectangle(cornerRadius: 1)
                .fill(Color.black.opacity(0.75))
                .frame(width: 2, height: 14)
        }
        .contentShape(Rectangle())
    }
}

// MARK: - Interactive Crop Box Overlay

private struct CropOverlayView: View {
    @Binding var cropRect: CGRect
    @State private var dragStartRect: CGRect?

    var body: some View {
        GeometryReader { geo in
            let w = max(1, geo.size.width)
            let h = max(1, geo.size.height)
            let rect = CGRect(
                x: cropRect.origin.x * w,
                y: cropRect.origin.y * h,
                width: cropRect.size.width * w,
                height: cropRect.size.height * h
            )

            ZStack(alignment: .topLeading) {
                // Dark mask outside crop box
                Path { path in
                    path.addRect(CGRect(origin: .zero, size: geo.size))
                    path.addRect(rect)
                }
                .fill(Color.black.opacity(0.55), style: FillStyle(eoFill: true))
                .allowsHitTesting(false)

                // Draggable interior (anchored to initial rect so no drift/acceleration)
                Rectangle()
                    .fill(Color.white.opacity(0.001))
                    .overlay(
                        Rectangle()
                            .strokeBorder(Color.orange, lineWidth: 2)
                    )
                    .frame(width: rect.width, height: rect.height)
                    .offset(x: rect.origin.x, y: rect.origin.y)
                    .gesture(
                        DragGesture(coordinateSpace: .named("cropCanvas"))
                            .onChanged { val in
                                if dragStartRect == nil { dragStartRect = cropRect }
                                guard let base = dragStartRect else { return }
                                let dx = val.translation.width / w
                                let dy = val.translation.height / h
                                let nx = max(0, min(1 - base.width, base.origin.x + dx))
                                let ny = max(0, min(1 - base.height, base.origin.y + dy))
                                cropRect = CGRect(x: nx, y: ny, width: base.width, height: base.height)
                            }
                            .onEnded { _ in
                                dragStartRect = nil
                            }
                    )

                // Corner handles (TL, TR, BL, BR)
                cornerHandle(at: CGPoint(x: rect.minX, y: rect.minY)) { loc in
                    let nx = max(0, min(cropRect.maxX - 0.12, loc.x / w))
                    let ny = max(0, min(cropRect.maxY - 0.12, loc.y / h))
                    cropRect = CGRect(x: nx, y: ny, width: cropRect.maxX - nx, height: cropRect.maxY - ny)
                }
                cornerHandle(at: CGPoint(x: rect.maxX, y: rect.minY)) { loc in
                    let mx = min(1, max(cropRect.minX + 0.12, loc.x / w))
                    let ny = max(0, min(cropRect.maxY - 0.12, loc.y / h))
                    cropRect = CGRect(x: cropRect.minX, y: ny, width: mx - cropRect.minX, height: cropRect.maxY - ny)
                }
                cornerHandle(at: CGPoint(x: rect.minX, y: rect.maxY)) { loc in
                    let nx = max(0, min(cropRect.maxX - 0.12, loc.x / w))
                    let my = min(1, max(cropRect.minY + 0.12, loc.y / h))
                    cropRect = CGRect(x: nx, y: cropRect.minY, width: cropRect.maxX - nx, height: my - cropRect.minY)
                }
                cornerHandle(at: CGPoint(x: rect.maxX, y: rect.maxY)) { loc in
                    let mx = min(1, max(cropRect.minX + 0.12, loc.x / w))
                    let my = min(1, max(cropRect.minY + 0.12, loc.y / h))
                    cropRect = CGRect(x: cropRect.minX, y: cropRect.minY, width: mx - cropRect.minX, height: my - cropRect.minY)
                }
            }
            .coordinateSpace(name: "cropCanvas")
        }
    }

    private func cornerHandle(at pt: CGPoint, onDrag: @escaping (CGPoint) -> Void) -> some View {
        Circle()
            .fill(Color.white)
            .overlay(Circle().strokeBorder(Color.orange, lineWidth: 2))
            .frame(width: 14, height: 14)
            .position(pt)
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .named("cropCanvas"))
                    .onChanged { val in
                        onDrag(val.location)
                    }
            )
    }
}

// MARK: - Interactive Zoom Focus Crosshair Overlay

private struct ZoomFocusOverlayView: View {
    @Binding var focusX: CGFloat
    @Binding var focusY: CGFloat
    let scale: CGFloat

    var body: some View {
        GeometryReader { geo in
            let px = focusX * geo.size.width
            let py = focusY * geo.size.height

            ZStack {
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { val in
                                focusX = max(0, min(1, val.location.x / max(1, geo.size.width)))
                                focusY = max(0, min(1, val.location.y / max(1, geo.size.height)))
                            }
                    )

                VStack(spacing: 2) {
                    ZStack {
                        Circle()
                            .strokeBorder(Color.cyan, lineWidth: 2)
                            .background(Circle().fill(Color.cyan.opacity(0.22)))
                            .frame(width: 30, height: 30)
                        Circle()
                            .fill(Color.white)
                            .frame(width: 6, height: 6)
                    }
                    Text(String(format: "%.1fx", scale))
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.black.opacity(0.75)))
                }
                .position(x: px, y: py)
                .allowsHitTesting(false)
            }
        }
    }
}
