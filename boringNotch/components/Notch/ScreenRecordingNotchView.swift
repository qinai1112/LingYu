//
//  ScreenRecordingNotchView.swift
//  boringNotch
//
//  Screen recording sub-panel inside the "截录" notch tab, horizontal recordings gallery
//  (drag out, QuickLook, open demo trim editor, save to desktop), plus closed-notch
//  live recording pill and silent-ingestion saved banner.
//

import AppKit
import Defaults
import QuickLook
import SwiftUI

// MARK: - Segmented Mode Switcher ("截图 | 录屏")

struct CaptureSubModePill: View {
    @Binding var subMode: String
    @ObservedObject var recorder = ScreenRecorderManager.shared

    var body: some View {
        HStack(spacing: 1) {
            pillButton(title: "截图", tag: "screenshots", isLiveDot: false)
            pillButton(title: "录屏", tag: "recording", isLiveDot: recorder.isActiveRecording)
        }
        .padding(2)
        .islandSurface(IslandStyle.raised, radius: 7)
    }

    private func pillButton(title: String, tag: String, isLiveDot: Bool) -> some View {
        let selected = subMode == tag
        return Button {
            withAnimation(.easeOut(duration: 0.16)) {
                subMode = tag
            }
        } label: {
            HStack(spacing: 3) {
                if isLiveDot {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 5, height: 5)
                }
                Text(title)
                    .font(.system(size: 10.5, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? .white : .gray)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(
                Capsule()
                    .fill(selected ? Color.white.opacity(0.18) : Color.clear)
            )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Recording Panel Inside Notch ("录屏" Sub-mode)

struct ScreenRecordingPanelView: View {
    @Binding var subMode: String
    @ObservedObject var recorder = ScreenRecorderManager.shared
    @Default(.recordingFPS) private var recordingFPS
    @Default(.recordingCaptureSystemAudio) private var captureSystemAudio
    @Default(.recordingCaptureMicrophone) private var captureMicrophone
    @Default(.recordingClickHighlight) private var clickHighlight
    @State private var quickLookURL: URL?
    @State private var scrolledRecordingId: String? = nil

    private var allURLs: [URL] {
        recorder.items.map(\.url)
    }

    var body: some View {
        VStack(spacing: 7) {
            topControlBar

            if let err = recorder.statusError, !err.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                    Text(err)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                    Spacer()
                    if err.contains("权限") {
                        Button("前往授权") {
                            recorder.openScreenRecordingSettings()
                        }
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.orange.opacity(0.35)))
                        .buttonStyle(.plain)
                    }
                    Button {
                        recorder.statusError = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.gray)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.orange.opacity(0.12)))
            }

            if recorder.items.isEmpty {
                emptyState
            } else {
                ScrollView(.horizontal) {
                    HStack(spacing: 10) {
                        ForEach(recorder.items) { item in
                            RecordingCardView(
                                item: item,
                                onQuickLook: { quickLookURL = item.url },
                                onOpenEditor: { VideoEditorWindowManager.shared.open(url: item.url) }
                            )
                            .id(item.id)
                        }
                    }
                    .scrollTargetLayout()
                    .padding(.horizontal, 2)
                    .padding(.vertical, 2)
                }
                .scrollPosition(id: $scrolledRecordingId)
                .scrollIndicators(.never)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onChange(of: scrolledRecordingId) { _, newId in
                    if let newId {
                        NotchInteractionCoordinator.shared.rememberScrollItem(newId, forPage: "recordings")
                    }
                }
            }
        }
        .padding(.horizontal, 4)
        .padding(.top, 2)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .quickLookPreview($quickLookURL, in: allURLs)
        .onAppear {
            recorder.loadSavedRecordings()
            if scrolledRecordingId == nil,
               let saved = NotchInteractionCoordinator.shared.rememberedScrollItem(forPage: "recordings"),
               recorder.items.contains(where: { $0.id == saved }) {
                scrolledRecordingId = saved
            }
        }
    }

    private var topControlBar: some View {
        HStack(spacing: 5) {
            CaptureSubModePill(subMode: $subMode)

            if recorder.isActiveRecording {
                activeRecordingControls
            } else {
                idleRecordingControls
                Button { MediaCatalog.shared.show() } label: { Image(systemName:"photo.stack").frame(width:20,height:20) }.buttonStyle(.plain).help("素材库 · 对比与最近删除")
            ActionFeedbackHistoryButton(compact: true)
            }
        }
        .frame(height: 22)
    }

    @ViewBuilder
    private var idleRecordingControls: some View {
        // Target mode selector: 全屏 | 窗口 | 区域
        HStack(spacing: 1) {
            ForEach(RecordingTargetMode.allCases) { mode in
                let selected = recorder.selectedMode == mode
                Button {
                    recorder.selectedMode = mode
                } label: {
                    HStack(spacing: 2.5) {
                        Image(systemName: mode.icon)
                            .font(.system(size: 9.5, weight: .medium))
                        Text(mode.label)
                            .font(.system(size: 10, weight: selected ? .semibold : .regular))
                    }
                    .foregroundStyle(selected ? .white : .gray)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2.5)
                    .background(Capsule().fill(selected ? Color.white.opacity(0.16) : Color.clear))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(1.5)
        .background(Capsule().fill(Color.white.opacity(0.06)))

        // Quick FPS cycle: 144 -> 60 -> 30
        Button {
            switch recordingFPS {
            case 144: recordingFPS = 60
            case 60: recordingFPS = 30
            default: recordingFPS = 144
            }
        } label: {
            Text("\(recordingFPS)fps")
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(.cyan)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.cyan.opacity(0.13)))
        }
        .buttonStyle(.plain)
        .help("点击切换帧率（144 / 60 / 30 fps）")

        // Compact audio / click-ring toggles
        miniToggle(icon: captureSystemAudio ? "speaker.wave.2.fill" : "speaker.slash", isOn: captureSystemAudio, tint: .green, help: "内录系统声音") {
            captureSystemAudio.toggle()
        }
        miniToggle(icon: captureMicrophone ? "mic.fill" : "mic.slash", isOn: captureMicrophone, tint: .orange, help: "同时录制麦克风") {
            captureMicrophone.toggle()
        }
        miniToggle(icon: "cursorarrow.click.2", isOn: clickHighlight, tint: .cyan, help: "鼠标点击高亮波纹") {
            clickHighlight.toggle()
        }

        Spacer(minLength: 2)

        Button {
            recorder.openRecordingsFolder()
        } label: {
            Image(systemName: "folder")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.gray)
                .padding(.horizontal, 5)
                .padding(.vertical, 3)
                .islandSurface(IslandStyle.raised, radius: 7)
        }
        .buttonStyle(.plain)
        .help("打开录屏与导出目录")

        // Primary Start Record button
        Button {
            recorder.startRecordingFlow()
        } label: {
            HStack(spacing: 4) {
                Circle()
                    .fill(Color.white)
                    .frame(width: 6, height: 6)
                Text("开始录制")
                    .font(.system(size: 10.5, weight: .semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 9)
            .padding(.vertical, 3.5)
            .background(Capsule().fill(Color.red.opacity(0.88)))
        }
        .buttonStyle(.plain)
        .help("开始录制（快捷键 ⌥⇧R）")
    }

    @ViewBuilder
    private var activeRecordingControls: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(recorder.phase == .paused ? Color.orange : Color.red)
                .frame(width: 7, height: 7)
            Text(activeStatusText)
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(Color.red.opacity(0.18)))

        Spacer()

        if recorder.phase == .recording || recorder.phase == .paused {
            Button {
                recorder.togglePauseResume()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: recorder.phase == .paused ? "play.fill" : "pause.fill")
                        .font(.system(size: 9.5))
                    Text(recorder.phase == .paused ? "继续" : "暂停")
                        .font(.system(size: 10.5, weight: .medium))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.white.opacity(0.14)))
            }
            .buttonStyle(.plain)

            Button {
                recorder.stopRecording()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 9))
                    Text("停止")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 9)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.red.opacity(0.88)))
            }
            .buttonStyle(.plain)
        } else if case .countdown = recorder.phase {
            Button("取消倒计时") {
                recorder.cancelCountdown()
            }
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(Color.white.opacity(0.14)))
            .buttonStyle(.plain)
        }
    }

    private var activeStatusText: String {
        switch recorder.phase {
        case .recording:
            return "录制中 \(ScreenRecorderManager.formatDuration(recorder.elapsedSeconds))"
        case .paused:
            return "已暂停 \(ScreenRecorderManager.formatDuration(recorder.elapsedSeconds))"
        case .countdown(let sec):
            return "倒计时 \(sec)s"
        case .finalizing:
            return "正在封包保存…"
        default:
            return ""
        }
    }

    private func miniToggle(icon: String, isOn: Bool, tint: Color, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(isOn ? tint : .gray)
                .frame(width: 22, height: 20)
                .background(Capsule().fill(isOn ? tint.opacity(0.16) : Color.white.opacity(0.06)))
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private var emptyState: some View {
        VStack(spacing: 5) {
            Image(systemName: "record.circle")
                .font(.system(size: 22, weight: .light))
                .foregroundStyle(.red.opacity(0.85))
            Text("选择范围后点击「开始录制」，或直接按 ⌥⇧R")
                .font(.system(size: 12.5, weight: .medium, design: .rounded))
                .foregroundStyle(.white.opacity(0.88))
            Text("原生 ScreenCaptureKit 最高 144fps · 自动隐藏灵动岛不穿帮 · 录完静默收录可随时精剪")
                .font(.system(size: 10.5))
                .foregroundStyle(.gray)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.white.opacity(0.1), style: StrokeStyle(lineWidth: 1.5, dash: [6]))
        )
    }
}

// MARK: - Individual Recording Card

private struct RecordingCardView: View {
    let item: RecordingItem
    let onQuickLook: () -> Void
    let onOpenEditor: () -> Void

    @ObservedObject var recorder = ScreenRecorderManager.shared
    @Default(.notchExpandedSize) private var expandedSize
    @State private var thumbnail: NSImage?
    @State private var isHovering: Bool = false
    @State private var savedFeedback: Bool = false

    private var cardWidth: CGFloat {
        switch expandedSize {
        case .standard: return 156
        case .large: return 198
        case .extraLarge: return 244
        }
    }

    private var cardHeight: CGFloat {
        switch expandedSize {
        case .standard: return 94
        case .large: return 122
        case .extraLarge: return 152
        }
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(IslandStyle.card)
                .overlay {
                    if let img = thumbnail {
                        Image(nsImage: img)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: cardWidth, height: cardHeight)
                            .clipped()
                    } else {
                        Image(systemName: "film")
                            .font(.system(size: 22))
                            .foregroundStyle(.gray)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(
                            isHovering ? IslandStyle.cyan.opacity(0.75) : IslandStyle.hairline,
                            lineWidth: isHovering ? 1.5 : 1
                        )
                )

            // Persistent subtle duration / badge overlay when not hovering
            if !isHovering && !savedFeedback {
                VStack {
                    HStack {
                        if item.isExported {
                            Text(item.fileExtensionUpper == "GIF" ? "GIF" : "成品")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(Capsule().fill(item.fileExtensionUpper == "GIF" ? Color.purple.opacity(0.82) : Color.cyan.opacity(0.82)))
                        }
                        Spacer()
                    }
                    .padding(6)

                    Spacer()

                    HStack {
                        Text(item.duration > 0 ? item.formattedDuration : item.fileExtensionUpper)
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(Color.black.opacity(0.72)))
                        Spacer()
                        Text(item.formattedFileSize)
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(.white.opacity(0.85))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(Color.black.opacity(0.65)))
                    }
                    .padding(6)
                }
                .allowsHitTesting(false)
            }

            // Hover actions
            if isHovering || savedFeedback {
                VStack {
                    HStack {
                        Spacer()
                        Button {
                            recorder.delete(item)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 20, height: 20)
                                .background(Circle().fill(Color.black.opacity(0.74)))
                                .overlay(Circle().strokeBorder(Color.white.opacity(0.25), lineWidth: 0.75))
                        }
                        .buttonStyle(.plain)
                        .help("删除此文件")
                    }
                    .padding(6)

                    Spacer()

                    HStack(spacing: 3) {
                        if item.fileExtensionUpper != "GIF" {
                            Button(action: onOpenEditor) {
                                HStack(spacing: 2.5) {
                                    Image(systemName: "scissors")
                                        .font(.system(size: 9.5, weight: .semibold))
                                    Text("精剪")
                                        .font(.system(size: 10, weight: .semibold))
                                }
                                .foregroundStyle(.cyan)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2.5)
                                .background(Capsule().fill(Color.cyan.opacity(0.2)))
                            }
                            .buttonStyle(.plain)
                            .help("打开独立演示精剪浮窗（裁剪 / 渐变背景 / 局部缩放 / 导 GIF）")
                        }

                        cardActionPill(
                            icon: savedFeedback ? "checkmark" : "desktopcomputer",
                            tint: savedFeedback ? .green : .white,
                            help: "另存一份到桌面",
                            action: performSaveToDesktop
                        )

                        cardActionPill(
                            icon: "folder",
                            tint: .white.opacity(0.9),
                            help: "在访达中显示",
                            action: { recorder.revealInFinder(item) }
                        )

                        cardActionPill(
                            icon: "play.fill",
                            tint: .white,
                            help: "快速预览",
                            action: onQuickLook
                        )
                    }
                    .padding(.horizontal, 5)
                    .padding(.vertical, 3.5)
                    .background(
                        Capsule()
                            .fill(Color.black.opacity(0.78))
                            .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.75))
                    )
                    .padding(.bottom, 6)
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }

            // Topmost zero-dead-zone AppKit drag + button click dispatcher:
            // Drag >= 5pt from ANY pixel (even over bottom buttons!) always starts file drag;
            // Click < 5pt dispatches accurately to delete / editor / save / reveal / QuickLook.
            RecordingDragInteractionView(
                item: item,
                thumbnail: thumbnail,
                isHoverOverlayVisible: isHovering || savedFeedback,
                onTap: onQuickLook,
                onOpenEditor: onOpenEditor,
                onSaveToDesktop: performSaveToDesktop,
                onRevealInFinder: { recorder.revealInFinder(item) },
                onOpen: { recorder.openFile(item) },
                onDelete: { recorder.delete(item) }
            )
            .frame(width: cardWidth, height: cardHeight)
        }
        .frame(width: cardWidth, height: cardHeight)
        .animation(.easeOut(duration: 0.14), value: isHovering)
        .preciseHover { hovering in
            isHovering = hovering
        }
        .task(id: item.url) {
            if let cached = recorder.thumbnail(for: item) {
                thumbnail = cached
            } else {
                thumbnail = await recorder.loadThumbnailIfNeeded(for: item)
            }
        }
    }

    private func cardActionPill(icon: String, tint: Color, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 21, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func performSaveToDesktop() {
        Task { @MainActor in
            let ok = await recorder.saveToDesktop(item)
            if ok {
                withAnimation { savedFeedback = true }
                try? await Task.sleep(for: .seconds(1.2))
                withAnimation { savedFeedback = false }
            }
        }
    }
}

// MARK: - AppKit Drag & Context Menu Wrapper for Recording Cards

private struct RecordingDragInteractionView: NSViewRepresentable {
    let item: RecordingItem
    let thumbnail: NSImage?
    let isHoverOverlayVisible: Bool
    let onTap: () -> Void
    let onOpenEditor: () -> Void
    let onSaveToDesktop: () -> Void
    let onRevealInFinder: () -> Void
    let onOpen: () -> Void
    let onDelete: () -> Void

    func makeNSView(context: Context) -> RecordingDragNSView {
        let view = RecordingDragNSView()
        view.autoresizingMask = [.width, .height]
        update(view)
        return view
    }

    func updateNSView(_ nsView: RecordingDragNSView, context: Context) {
        update(nsView)
    }

    private func update(_ view: RecordingDragNSView) {
        view.item = item
        view.thumbnail = thumbnail
        view.isHoverOverlayVisible = isHoverOverlayVisible
        view.onTap = onTap
        view.onOpenEditor = onOpenEditor
        view.onSaveToDesktop = onSaveToDesktop
        view.onRevealInFinder = onRevealInFinder
        view.onOpen = onOpen
        view.onDelete = onDelete
    }

    final class RecordingDragNSView: NotchDragCardView, NSDraggingSource {
        var item: RecordingItem?
        var thumbnail: NSImage?
        var isHoverOverlayVisible: Bool = false
        var onTap: (() -> Void)?
        var onOpenEditor: (() -> Void)?
        var onSaveToDesktop: (() -> Void)?
        var onRevealInFinder: (() -> Void)?
        var onOpen: (() -> Void)?
        var onDelete: (() -> Void)?

        private var mouseDownEvent: NSEvent?
        private var didStartDrag: Bool = false


        override func hitTest(_ point: NSPoint) -> NSView? {
            let local = convert(point, from: superview)
            return bounds.contains(local) ? self : nil
        }

        override func mouseDown(with event: NSEvent) {
            mouseDownEvent = event
            didStartDrag = false
        }

        override func mouseDragged(with event: NSEvent) {
            guard !didStartDrag, let down = mouseDownEvent, let item else { return }
            let dist = hypot(
                event.locationInWindow.x - down.locationInWindow.x,
                event.locationInWindow.y - down.locationInWindow.y
            )
            if dist < 5 { return }
            didStartDrag = true

            let pbItem = NSPasteboardItem()
            pbItem.setString(item.url.absoluteString, forType: .fileURL)
            let draggingItem = NSDraggingItem(pasteboardWriter: pbItem)
            let previewImg = makeDragPreviewImage()
            let pt = convert(down.locationInWindow, from: nil)
            draggingItem.setDraggingFrame(
                NSRect(
                    x: pt.x - previewImg.size.width / 2,
                    y: pt.y - previewImg.size.height / 2,
                    width: previewImg.size.width,
                    height: previewImg.size.height
                ),
                contents: previewImg
            )
            SharingStateManager.shared.beginInternalFileDrag(from: .screenshots)
            beginDraggingSession(with: [draggingItem], event: event, source: self)
        }

        private func makeDragPreviewImage() -> NSImage {
            let targetSize = NSSize(width: 120, height: 74)
            let source = thumbnail ?? item.map { NSWorkspace.shared.icon(forFile: $0.url.path) } ?? NSImage()
            let result = NSImage(size: targetSize)
            result.lockFocus()
            let rect = NSRect(origin: .zero, size: targetSize)
            let path = NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10)
            path.addClip()

            NSColor(white: 0.08, alpha: 1.0).setFill()
            path.fill()

            let imgSize = source.size
            if imgSize.width > 0 && imgSize.height > 0 {
                let scale = max(targetSize.width / imgSize.width, targetSize.height / imgSize.height)
                let drawSize = NSSize(width: imgSize.width * scale, height: imgSize.height * scale)
                let drawOrigin = NSPoint(
                    x: (targetSize.width - drawSize.width) / 2,
                    y: (targetSize.height - drawSize.height) / 2
                )
                source.draw(in: NSRect(origin: drawOrigin, size: drawSize))
            }

            NSColor.white.withAlphaComponent(0.45).setStroke()
            path.lineWidth = 1.4
            path.stroke()
            result.unlockFocus()
            return result
        }

        override func mouseUp(with event: NSEvent) {
            defer {
                mouseDownEvent = nil
                didStartDrag = false
            }
            guard !didStartDrag, mouseDownEvent != nil else { return }
            let local = convert(event.locationInWindow, from: nil)
            guard bounds.contains(local) else { return }

            if isHoverOverlayVisible {
                // Top-right delete circle (`×`)
                if local.x >= bounds.width - 30 && local.y >= bounds.height - 30 {
                    onDelete?()
                    return
                }
                // Bottom action capsule (`精剪 | 桌面 | 访达 | ▶` or GIF `桌面 | 访达 | ▶`)
                if local.y <= 34 {
                    let isGif = item?.fileExtensionUpper == "GIF"
                    if isGif {
                        if local.x >= 36 && local.x <= bounds.width - 36 {
                            if local.x < 66 {
                                onSaveToDesktop?()
                            } else if local.x < 90 {
                                onRevealInFinder?()
                            } else {
                                onTap?()
                            }
                            return
                        }
                    } else if local.x >= 12 && local.x <= bounds.width - 12 {
                        if local.x < 66 {
                            onOpenEditor?()
                        } else if local.x < 90 {
                            onSaveToDesktop?()
                        } else if local.x < 115 {
                            onRevealInFinder?()
                        } else {
                            onTap?()
                        }
                        return
                    }
                }
            }
            onTap?()
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            let menu = NSMenu()
            if item?.fileExtensionUpper != "GIF" {
                let editItem = NSMenuItem(title: "在演示精剪浮窗中编辑…", action: #selector(actEdit), keyEquivalent: "")
                editItem.target = self
                menu.addItem(editItem)
                menu.addItem(.separator())
            }
            let saveItem = NSMenuItem(title: "另存一份到桌面", action: #selector(actSave), keyEquivalent: "")
            saveItem.target = self
            menu.addItem(saveItem)

            let revealItem = NSMenuItem(title: "在访达中显示", action: #selector(actReveal), keyEquivalent: "")
            revealItem.target = self
            menu.addItem(revealItem)

            let openItem = NSMenuItem(title: "使用默认播放器打开", action: #selector(actOpen), keyEquivalent: "")
            openItem.target = self
            menu.addItem(openItem)

            menu.addItem(.separator())

            let delItem = NSMenuItem(title: "删除文件", action: #selector(actDelete), keyEquivalent: "")
            delItem.target = self
            menu.addItem(delItem)
            return menu
        }

        @objc private func actEdit() { onOpenEditor?() }
        @objc private func actSave() { onSaveToDesktop?() }
        @objc private func actReveal() { onRevealInFinder?() }
        @objc private func actOpen() { onOpen?() }
        @objc private func actDelete() { onDelete?() }

        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            context == .outsideApplication ? [.copy, .move] : [.copy]
        }

        func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
            // Internal drag session already started synchronously before beginDraggingSession
        }

        func draggingSession(_ session: NSDraggingSession, movedTo screenPoint: NSPoint) {
            let cursor = NSEvent.mouseLocation
            Task { @MainActor in
                TabDragSpringRouter.shared.handleDragMoved(to: cursor)
            }
        }

        func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            mouseDownEvent = nil
            didStartDrag = false
            Task { @MainActor in SharingStateManager.shared.endInternalFileDrag() }
        }
    }
}

// MARK: - Closed-Notch Live Recording Pill

struct RecordingLiveBanner: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject var recorder = ScreenRecorderManager.shared
    var onButtonHoverChanged: (Bool) -> Void = { _ in }
    var onButtonClicked: () -> Void = {}
    @State private var pulse = false

    private var hasHardwareNotch: Bool {
        (NSScreen.screen(withUUID: BoringViewCoordinator.shared.selectedScreenUUID)?.safeAreaInsets.top ?? 0) > 0
    }

    private var pillHeight: CGFloat {
        max(vm.effectiveClosedNotchHeight, 32)
    }

    var body: some View {
        HStack(spacing: hasHardwareNotch ? 0 : 12) {
            // Left wing: pulsing dot + live elapsed timer
            HStack(spacing: 6) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 8, height: 8)
                    .scaleEffect(pulse && recorder.phase == .recording ? 1.18 : 0.85)
                    .opacity(pulse && recorder.phase == .recording ? 1.0 : 0.65)
                    .animation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true), value: pulse)

                Text(statusLabel)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            .frame(minWidth: 74, alignment: .leading)

            if hasHardwareNotch {
                Rectangle()
                    .fill(.black)
                    .frame(width: max(80, vm.closedNotchSize.width - 10))
            }

            // Right wing: direct Pause/Resume + Stop controls
            HStack(spacing: 5) {
                if recorder.phase == .recording || recorder.phase == .paused {
                    Button {
                        onButtonClicked()
                        recorder.togglePauseResume()
                    } label: {
                        Image(systemName: recorder.phase == .paused ? "play.fill" : "pause.fill")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 22, height: 20)
                            .background(Capsule().fill(Color.white.opacity(0.18)))
                    }
                    .buttonStyle(.plain)
                    .help(recorder.phase == .paused ? "继续录制" : "暂停录制")

                    Button {
                        onButtonClicked()
                        recorder.stopRecording()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 8.5, weight: .bold))
                            Text("停止")
                                .font(.system(size: 10.5, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .frame(height: 20)
                        .background(Capsule().fill(Color.red.opacity(0.9)))
                    }
                    .buttonStyle(.plain)
                    .help("停止录制并静默收录")
                } else if case .countdown = recorder.phase {
                    Button("取消") {
                        onButtonClicked()
                        recorder.cancelCountdown()
                    }
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .frame(height: 20)
                    .background(Capsule().fill(Color.white.opacity(0.18)))
                    .buttonStyle(.plain)
                } else {
                    ProgressView()
                        .controlSize(.mini)
                }
            }
            .frame(minWidth: 76, alignment: .trailing)
            .padding(.horizontal, 3)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
            .onHover { hovering in
                onButtonHoverChanged(hovering)
            }
        }
        .padding(.horizontal, 6)
        .frame(height: pillHeight, alignment: .center)
        .onAppear {
            pulse = true
        }
    }

    private var dotColor: Color {
        switch recorder.phase {
        case .recording: return .red
        case .paused: return .orange
        case .countdown: return .yellow
        case .finalizing: return .cyan
        default: return .gray
        }
    }

    private var statusLabel: String {
        switch recorder.phase {
        case .recording:
            return ScreenRecorderManager.formatDuration(recorder.elapsedSeconds)
        case .paused:
            return "暂停 " + ScreenRecorderManager.formatDuration(recorder.elapsedSeconds)
        case .countdown(let sec):
            return "倒计时 \(sec)s"
        case .finalizing:
            return "保存中…"
        default:
            return "00:00"
        }
    }
}

// MARK: - Closed-Notch Silent Saved Banner

struct RecordingSavedBanner: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject var recorder = ScreenRecorderManager.shared

    private var hasHardwareNotch: Bool {
        (NSScreen.screen(withUUID: BoringViewCoordinator.shared.selectedScreenUUID)?.safeAreaInsets.top ?? 0) > 0
    }

    private var pillHeight: CGFloat {
        max(vm.effectiveClosedNotchHeight, 32)
    }

    var body: some View {
        HStack(spacing: hasHardwareNotch ? 0 : 12) {
            HStack(spacing: 5) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.green)
                Text("录屏已收录")
                    .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
            }

            if hasHardwareNotch {
                Rectangle()
                    .fill(.black)
                    .frame(width: max(80, vm.closedNotchSize.width - 10))
            }

            if let item = recorder.latestSavedItem {
                Text("\(item.formattedDuration) · 点此精剪")
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundStyle(.cyan)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: pillHeight, alignment: .center)
    }
}
