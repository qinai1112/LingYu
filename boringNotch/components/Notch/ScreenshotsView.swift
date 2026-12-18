//
//  ScreenshotsView.swift
//  boringNotch
//
//  Third notch tab for captured screenshots + "sucked into notch" live activity banner.
//

import AppKit
import Defaults
import ImageIO
import QuickLook
import SwiftUI

// MARK: - Third Tab: Screenshots Gallery View

struct ScreenshotsView: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject var manager = ScreenshotManager.shared
    @ObservedObject var pinnedManager = PinnedImageManager.shared
    @ObservedObject var scrollingManager = ScrollingCaptureManager.shared
    @Default(.captureTabSubMode) private var subModeRaw
    @State private var quickLookURL: URL?
    @State private var scrolledScreenshotId: String? = nil

    private var allURLs: [URL] {
        manager.items.map(\.url)
    }

    var body: some View {
        if subModeRaw == "recording" {
            ScreenRecordingPanelView(subMode: $subModeRaw)
        } else {
            screenshotsBody
        }
    }

    private var screenshotsBody: some View {
        VStack(spacing: 8) {
            topBar

            if manager.items.isEmpty {
                emptyState
            } else {
                ScrollView(.horizontal) {
                    HStack(spacing: 10) {
                        ForEach(manager.items) { item in
                            ScreenshotCardView(
                                item: item,
                                onQuickLook: {
                                    quickLookURL = item.url
                                }
                            )
                            .id(item.id)
                            .transition(.asymmetric(
                                insertion: .scale(scale: 0.72, anchor: .top).combined(with: .opacity),
                                removal: .scale(scale: 0.72).combined(with: .opacity)
                            ))
                        }
                    }
                    .scrollTargetLayout()
                    .padding(.horizontal, 2)
                    .padding(.vertical, 2)
                }
                .scrollPosition(id: $scrolledScreenshotId)
                .scrollIndicators(.never)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onChange(of: scrolledScreenshotId) { _, newId in
                    if let newId {
                        NotchInteractionCoordinator.shared.rememberScrollItem(newId, forPage: "screenshots")
                    }
                }
            }
        }
        .padding(.horizontal, 4)
        .padding(.top, 2)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .quickLookPreview($quickLookURL, in: allURLs)
        .onAppear {
            manager.loadSavedScreenshots()
            if scrolledScreenshotId == nil,
               let saved = NotchInteractionCoordinator.shared.rememberedScrollItem(forPage: "screenshots"),
               manager.items.contains(where: { $0.id == saved }) {
                scrolledScreenshotId = saved
            }
        }
    }

    private var topBar: some View {
        HStack(spacing: 6) {
            CaptureSubModePill(subMode: $subModeRaw)

            Button {
                manager.setCaptureEnabled(!manager.isCapturing)
            } label: {
                HStack(spacing: 5) {
                    Circle()
                        .fill(manager.isCapturing ? Color.green : Color.gray.opacity(0.6))
                        .frame(width: 6, height: 6)
                        .shadow(color: manager.isCapturing ? .green.opacity(0.8) : .clear, radius: 3)
                    Text(manager.isCapturing ? "接管中" : "开启接管")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(manager.isCapturing ? .white.opacity(0.9) : .gray)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    Capsule()
                        .fill(Color.white.opacity(manager.isCapturing ? 0.12 : 0.07))
                )
            }
            .buttonStyle(.plain)

            if !manager.items.isEmpty {
                Text("\(manager.items.count) 张")
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(.gray)
            }

            ImageToolStatusPill()

            Spacer()

            Button { MediaCatalog.shared.show() } label: { Image(systemName:"photo.stack").frame(width:20,height:20) }.buttonStyle(.plain).help("素材库 · 对比与最近删除")
            ActionFeedbackHistoryButton()

            if pinnedManager.pinnedCount > 0 {
                Button {
                    pinnedManager.closeAll()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "pin.slash.fill")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text("收起贴图(\(pinnedManager.pinnedCount))")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.orange.opacity(0.15)))
                }
                .buttonStyle(.plain)
                .help("关闭屏幕上所有悬浮置顶贴图")
            }

            if !manager.items.isEmpty {
                Button {
                    let orderedURLs = manager.items.reversed().map(\.url)
                    Task { @MainActor in
                        await ImageToolsManager.shared.exportImagesToPDF(urls: orderedURLs)
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "doc.richtext")
                            .font(.system(size: 9.5, weight: .medium))
                        Text("合 PDF")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(.white.opacity(0.88))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .islandSurface(IslandStyle.raised, radius: 7)
                }
                .buttonStyle(.plain)
                .help("将当前全部截图按时间顺序合并为 1 个 PDF 并保存到桌面")
            }

            Button {
                manager.openScreenshotsFolder()
            } label: {
                Image(systemName: "folder")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.gray)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .islandSurface(IslandStyle.raised, radius: 7)
            }
            .buttonStyle(.plain)
            .help("在访达中打开截图目录")

            if !manager.items.isEmpty {
                Button {
                    MediaCatalog.shared.confirmClear(false)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "trash")
                            .font(.system(size: 10, weight: .medium))
                        Text("清空")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(.red.opacity(0.85))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.red.opacity(0.14)))
                }
                .buttonStyle(.plain)
                .help("清空全部截图")
            }

            // Scrolling Screenshot (长截图) button
            Button {
                scrollingManager.startFlow()
            } label: {
                HStack(spacing: 3.5) {
                    Image(systemName: "arrow.up.and.down.square")
                        .font(.system(size: 10.5, weight: .semibold))
                    Text(scrollingManager.isActive ? "长截中…" : "长截图")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 8.5)
                .padding(.vertical, 3.5)
                .background(Capsule().fill(Color.cyan.opacity(scrollingManager.isActive ? 0.45 : 0.24)))
                .overlay(Capsule().strokeBorder(Color.cyan.opacity(0.45), lineWidth: 0.8))
            }
            .buttonStyle(.plain)
            .disabled(scrollingManager.isActive || manager.isTakingScreenshot)
            .help("框选滚动长截图（支持自动滚动 & 手动接管 · 防吸顶栏重影 · ⌥⇧L）")

            // Primary Start Screenshot button (mirrors 录屏's "开始录制" button)
            Button {
                manager.startInteractiveScreenshot()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "camera.viewfinder")
                        .font(.system(size: 10.5, weight: .semibold))
                    Text(manager.isTakingScreenshot ? "截屏中…" : "开始截屏")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 9)
                .padding(.vertical, 3.5)
                .background(Capsule().fill(Color.effectiveAccent.opacity(manager.isTakingScreenshot ? 0.55 : 0.90)))
            }
            .buttonStyle(.plain)
            .disabled(manager.isTakingScreenshot)
            .help("手动框选截屏（拖选区域 · 按空格截窗口 · 按 Esc 取消 · 自动吸入灵动岛不堆桌面）")
        }
        .frame(height: 22)
    }

    private var emptyState: some View {
        VStack(spacing: 6) {
            Image(systemName: "camera.viewfinder")
                .font(.system(size: 24, weight: .light))
                .foregroundStyle(.white.opacity(0.75))

            Text(manager.isCapturing ? "点击右上角「开始截屏」，或按快捷键截图自动吸入这里" : "点击右上角「开始截屏」，或开启「接管」自动吸入系统截图")
                .font(.system(size: 13, weight: .medium, design: .rounded))
                .foregroundStyle(.white.opacity(0.85))

            Text("支持直接点击截屏或 ⌘⇧3 / ⌘⇧4 / ⌘⇧5 · 不堆桌面 · 直接拖放或一键复制")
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

// MARK: - Individual Screenshot Card

private struct ScreenshotCardView: View {
    let item: ScreenshotItem
    let onQuickLook: () -> Void

    @ObservedObject var manager = ScreenshotManager.shared
    @Default(.notchExpandedSize) private var expandedSize
    @State private var thumbnail: NSImage?
    @State private var isHovering: Bool = false
    @State private var copiedFeedback: Bool = false
    @State private var savedFeedback: Bool = false

    private var cardWidth: CGFloat {
        switch expandedSize {
        case .standard: return 152
        case .large: return 196
        case .extraLarge: return 242
        }
    }

    private var cardHeight: CGFloat {
        switch expandedSize {
        case .standard: return 96
        case .large: return 124
        case .extraLarge: return 154
        }
    }

    var body: some View {
        ZStack {
            // Card surface & thumbnail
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
                        ProgressView()
                            .controlSize(.small)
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

            // Hover overlay controls (delete top-right, copy/save/reveal bottom bar)
            if isHovering || copiedFeedback || savedFeedback {
                VStack {
                    HStack {
                        Spacer()
                        Button {
                            manager.delete(item)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 20, height: 20)
                                .background(Circle().fill(Color.black.opacity(0.72)))
                                .overlay(Circle().strokeBorder(Color.white.opacity(0.25), lineWidth: 0.75))
                        }
                        .buttonStyle(.plain)
                        .help("丢弃此截图")
                    }
                    .padding(6)

                    Spacer()

                    HStack(spacing: 2) {
                        actionPill(
                            icon: "pencil.tip.crop.circle",
                            tint: .green,
                            help: "极简标注 / 打码（矩形、箭头、马赛克、序号）",
                            action: performAnnotate
                        )
                        actionPill(
                            icon: "pin.fill",
                            tint: .orange,
                            help: "钉在屏幕上（贴图置顶）",
                            action: performPinToScreen
                        )
                        actionPill(
                            icon: "doc.text.viewfinder",
                            tint: .cyan,
                            help: "纯文字提取（OCR 复制，不翻译）",
                            action: performExtractText
                        )
                        actionPill(
                            icon: "globe",
                            tint: Color.effectiveAccent,
                            help: "识别图中文字并翻译",
                            action: performOCRTranslate
                        )
                        actionPill(
                            icon: copiedFeedback ? "checkmark" : "doc.on.doc",
                            tint: copiedFeedback ? .green : .white,
                            help: "复制图片",
                            action: performCopy
                        )
                        actionPill(
                            icon: "wand.and.stars",
                            tint: .purple,
                            help: "更多图像工具（一键抠图 / 扫二维码 / 压缩转格式 / 存桌面）",
                            action: presentToolsMenu
                        )
                    }
                    .padding(.horizontal, 5)
                    .padding(.vertical, 4)
                    .background(
                        Capsule()
                            .fill(Color.black.opacity(0.75))
                            .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.75))
                    )
                    .padding(.bottom, 6)
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }

            // Topmost zero-dead-zone AppKit drag + button click dispatcher
            ScreenshotDragInteractionView(
                item: item,
                thumbnail: thumbnail,
                isHoverOverlayVisible: isHovering || copiedFeedback || savedFeedback,
                onTap: onQuickLook,
                onAnnotate: performAnnotate,
                onPin: performPinToScreen,
                onExtractText: performExtractText,
                onRemoveBackground: performRemoveBackground,
                onDetectQR: performDetectQR,
                onCompressJPEG: performCompressJPEG,
                onExportPDF: performExportSinglePDF,
                onTranslate: performOCRTranslate,
                onCopy: performCopy,
                onSaveToDesktop: performSaveToDesktop,
                onPresentToolsMenu: presentToolsMenu,
                onRevealInFinder: { manager.revealInFinder(item) },
                onOpen: { manager.openFile(item) },
                onDelete: { manager.delete(item) }
            )
            .frame(width: cardWidth, height: cardHeight)
        }
        .frame(width: cardWidth, height: cardHeight)
        .animation(.easeOut(duration: 0.14), value: isHovering)
        .preciseHover { hovering in
            isHovering = hovering
        }
        .task(id: "\(item.url.path)#\(manager.thumbnailRevision)") {
            if let cached = manager.thumbnail(for: item) {
                thumbnail = cached
            } else {
                thumbnail = await manager.loadThumbnailIfNeeded(for: item)
            }
        }
    }

    private func actionPill(icon: String, tint: Color, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 20, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func performAnnotate() {
        ScreenshotAnnotationManager.shared.openAnnotator(for: item.url)
    }

    private func performPinToScreen() {
        PinnedImageManager.shared.pin(imageURL: item.url)
    }

    private func performExtractText() {
        Task { @MainActor in
            await ImageToolsManager.shared.extractTextOnly(from: item.url)
        }
    }

    private func performRemoveBackground() {
        Task { @MainActor in
            await ImageToolsManager.shared.removeBackground(from: item.url, addToScreenshots: true)
        }
    }

    private func performDetectQR() {
        Task { @MainActor in
            await ImageToolsManager.shared.detectQRCode(from: item.url)
        }
    }

    private func performCompressJPEG() {
        Task { @MainActor in
            await ImageToolsManager.shared.convertImage(url: item.url, preset: .compressJPEG, saveToDesktop: false, addToScreenshots: true)
        }
    }

    private func performExportSinglePDF() {
        let stem = item.url.deletingPathExtension().lastPathComponent
        Task { @MainActor in
            await ImageToolsManager.shared.exportImagesToPDF(urls: [item.url], suggestedTitle: stem)
        }
    }

    private func presentToolsMenu() {
        ImageToolsManager.shared.presentImageToolsMenu(
            for: item.url,
            isScreenshot: true,
            onTranslate: performOCRTranslate,
            onSaveOriginalToDesktop: performSaveToDesktop,
            onRevealInFinder: { manager.revealInFinder(item) }
        )
    }

    private func performOCRTranslate() {
        withAnimation(.smooth) {
            BoringViewCoordinator.shared.currentView = .translation
        }
        Task { @MainActor in
            await TranslationManager.shared.recognizeAndTranslateScreenshot(item)
        }
    }

    private func performCopy() {
        manager.copyToClipboard(item)
        withAnimation(.easeInOut(duration: 0.15)) {
            copiedFeedback = true
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1100))
            withAnimation(.easeInOut(duration: 0.2)) {
                copiedFeedback = false
            }
        }
    }

    private func performSaveToDesktop() {
        Task { @MainActor in
            let ok = await manager.saveToDesktop(item)
            if ok {
                ImageToolsManager.shared.showToast("已保存原图到桌面")
                withAnimation(.easeInOut(duration: 0.15)) {
                    savedFeedback = true
                }
                try? await Task.sleep(for: .milliseconds(1100))
                withAnimation(.easeInOut(duration: 0.2)) {
                    savedFeedback = false
                }
            }
        }
    }
}

// MARK: - AppKit NSDraggingSource + Click + Context Menu

private struct ScreenshotDragInteractionView: NSViewRepresentable {
    let item: ScreenshotItem
    let thumbnail: NSImage?
    let isHoverOverlayVisible: Bool
    let onTap: () -> Void
    let onAnnotate: () -> Void
    let onPin: () -> Void
    let onExtractText: () -> Void
    let onRemoveBackground: () -> Void
    let onDetectQR: () -> Void
    let onCompressJPEG: () -> Void
    let onExportPDF: () -> Void
    let onTranslate: () -> Void
    let onCopy: () -> Void
    let onSaveToDesktop: () -> Void
    let onPresentToolsMenu: () -> Void
    let onRevealInFinder: () -> Void
    let onOpen: () -> Void
    let onDelete: () -> Void

    func makeNSView(context: Context) -> DragNSView {
        let view = DragNSView()
        view.autoresizingMask = [.width, .height]
        update(view)
        return view
    }

    func updateNSView(_ nsView: DragNSView, context: Context) {
        update(nsView)
    }

    private func update(_ view: DragNSView) {
        view.item = item
        view.thumbnail = thumbnail
        view.isHoverOverlayVisible = isHoverOverlayVisible
        view.onTap = onTap
        view.onAnnotate = onAnnotate
        view.onPin = onPin
        view.onExtractText = onExtractText
        view.onRemoveBackground = onRemoveBackground
        view.onDetectQR = onDetectQR
        view.onCompressJPEG = onCompressJPEG
        view.onExportPDF = onExportPDF
        view.onTranslate = onTranslate
        view.onCopy = onCopy
        view.onSaveToDesktop = onSaveToDesktop
        view.onPresentToolsMenu = onPresentToolsMenu
        view.onRevealInFinder = onRevealInFinder
        view.onOpen = onOpen
        view.onDelete = onDelete
    }

    final class DragNSView: NotchDragCardView, NSDraggingSource {
        var item: ScreenshotItem!
        var thumbnail: NSImage?
        var isHoverOverlayVisible: Bool = false
        var onTap: (() -> Void)?
        var onAnnotate: (() -> Void)?
        var onPin: (() -> Void)?
        var onExtractText: (() -> Void)?
        var onRemoveBackground: (() -> Void)?
        var onDetectQR: (() -> Void)?
        var onCompressJPEG: (() -> Void)?
        var onExportPDF: (() -> Void)?
        var onTranslate: (() -> Void)?
        var onCopy: (() -> Void)?
        var onSaveToDesktop: (() -> Void)?
        var onPresentToolsMenu: (() -> Void)?
        var onRevealInFinder: (() -> Void)?
        var onOpen: (() -> Void)?
        var onDelete: (() -> Void)?

        private var mouseDownEvent: NSEvent?
        private var didStartDrag: Bool = false
        private let dragThreshold: CGFloat = 4.0


        override func hitTest(_ point: NSPoint) -> NSView? {
            let local = convert(point, from: superview)
            return bounds.contains(local) ? self : nil
        }

        override func mouseDown(with event: NSEvent) {
            mouseDownEvent = event
            didStartDrag = false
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
                if local.x >= bounds.width - 30 && local.y >= bounds.height - 30 {
                    onDelete?()
                    return
                }
                if local.y <= 34 && local.x >= 8 && local.x <= bounds.width - 8 {
                    let slot = max(0, min(5, Int((local.x - 10) / 22)))
                    switch slot {
                    case 0: onAnnotate?()
                    case 1: onPin?()
                    case 2: onExtractText?()
                    case 3: onTranslate?()
                    case 4: onCopy?()
                    default: onPresentToolsMenu?()
                    }
                    return
                }
            }
            onTap?()
        }

        override func mouseDragged(with event: NSEvent) {
            guard let down = mouseDownEvent, !didStartDrag else {
                super.mouseDragged(with: event)
                return
            }

            let dist = hypot(
                event.locationInWindow.x - down.locationInWindow.x,
                event.locationInWindow.y - down.locationInWindow.y
            )
            if dist >= dragThreshold {
                didStartDrag = true
                startDrag(with: event)
            }
        }

        override func rightMouseDown(with event: NSEvent) {
            let menu = NSMenu()
            menu.addItem(makeItem(title: "标注 / 打码", action: #selector(handleAnnotate)))
            menu.addItem(makeItem(title: "钉在屏幕上（贴图）", action: #selector(handlePin)))
            menu.addItem(makeItem(title: "提取文字（OCR 复制）", action: #selector(handleExtractText)))
            menu.addItem(makeItem(title: "识图翻译", action: #selector(handleTranslate)))
            menu.addItem(NSMenuItem.separator())
            menu.addItem(makeItem(title: "一键抠图（去背景）", action: #selector(handleRemoveBackground)))
            menu.addItem(makeItem(title: "识别二维码", action: #selector(handleDetectQR)))
            menu.addItem(makeItem(title: "文件操作链…", action: #selector(handleChain)))
            menu.addItem(makeItem(title: "智能压缩为 JPG", action: #selector(handleCompressJPEG)))
            menu.addItem(makeItem(title: "导出单页 PDF 到桌面", action: #selector(handleExportPDF)))
            menu.addItem(NSMenuItem.separator())
            menu.addItem(makeItem(title: "快速预览", action: #selector(handleQuickLook)))
            menu.addItem(makeItem(title: "复制图片", action: #selector(handleCopy)))
            menu.addItem(makeItem(title: "保存到桌面", action: #selector(handleSaveToDesktop)))
            menu.addItem(NSMenuItem.separator())
            menu.addItem(makeItem(title: "在访达中显示", action: #selector(handleReveal)))
            menu.addItem(makeItem(title: "打开原图", action: #selector(handleOpen)))
            menu.addItem(NSMenuItem.separator())
            menu.addItem(makeItem(title: "丢弃此截图", action: #selector(handleDelete)))

            Task { @MainActor in
                SharingStateManager.shared.beginInteraction()
            }
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            Task { @MainActor in
                SharingStateManager.shared.endInteraction()
            }
        }

        private func makeItem(title: String, action: Selector) -> NSMenuItem {
            let menuItem = NSMenuItem(title: title, action: action, keyEquivalent: "")
            menuItem.target = self
            return menuItem
        }

        @objc private func handleChain() { if let item { FileWorkspace.show([item.url]) } }
        @objc private func handleAnnotate() { onAnnotate?() }
        @objc private func handlePin() { onPin?() }
        @objc private func handleExtractText() { onExtractText?() }
        @objc private func handleRemoveBackground() { onRemoveBackground?() }
        @objc private func handleDetectQR() { onDetectQR?() }
        @objc private func handleCompressJPEG() { onCompressJPEG?() }
        @objc private func handleExportPDF() { onExportPDF?() }
        @objc private func handleTranslate() { onTranslate?() }
        @objc private func handleQuickLook() { onTap?() }
        @objc private func handleCopy() { onCopy?() }
        @objc private func handleSaveToDesktop() { onSaveToDesktop?() }
        @objc private func handleReveal() { onRevealInFinder?() }
        @objc private func handleOpen() { onOpen?() }
        @objc private func handleDelete() { onDelete?() }

        private var activePasteboardProvider: LazyScreenshotPasteboardDataProvider?

        private func startDrag(with event: NSEvent) {
            guard let item else { return }

            let pbItem = NSPasteboardItem()
            pbItem.setString(item.url.absoluteString, forType: .fileURL)

            // Provide PNG lazily on demand ONLY if the drop target requests raw image bytes
            // (eliminates main-thread full-image disk I/O at drag start).
            if item.url.pathExtension.lowercased() == "png" {
                let provider = LazyScreenshotPasteboardDataProvider(url: item.url)
                activePasteboardProvider = provider
                pbItem.setDataProvider(provider, forTypes: [.png])
            } else {
                activePasteboardProvider = nil
            }

            let draggingItem = NSDraggingItem(pasteboardWriter: pbItem)
            let previewImage = makeDragPreviewImage()
            let frame = NSRect(
                x: max(0, (bounds.width - previewImage.size.width) / 2),
                y: max(0, (bounds.height - previewImage.size.height) / 2),
                width: previewImage.size.width,
                height: previewImage.size.height
            )
            draggingItem.setDraggingFrame(frame, contents: previewImage)

            SharingStateManager.shared.beginInternalFileDrag(from: .screenshots)
            NotchInteractionCoordinator.shared.setLock(.fileDrag, active: true)
            beginDraggingSession(with: [draggingItem], event: event, source: self)
        }

        private func makeDragPreviewImage() -> NSImage {
            let targetSize = NSSize(width: 120, height: 84)
            let source: NSImage = {
                if let thumb = thumbnail { return thumb }
                if let item, let quickThumb = Self.fastThumbnailImage(for: item.url, maxPixelSize: 240) {
                    return quickThumb
                }
                return NSImage(systemSymbolName: "photo", accessibilityDescription: nil) ?? NSImage()
            }()
            let result = NSImage(size: targetSize)
            result.lockFocus()
            let rect = NSRect(origin: .zero, size: targetSize)
            let path = NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10)
            path.addClip()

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

            NSColor.white.withAlphaComponent(0.4).setStroke()
            path.lineWidth = 1.5
            path.stroke()
            result.unlockFocus()
            return result
        }

        private static func fastThumbnailImage(for url: URL, maxPixelSize: Int) -> NSImage? {
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                kCGImageSourceShouldCacheImmediately: false
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
            return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }

        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            context == .outsideApplication ? [.copy, .move] : [.copy]
        }

        func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
            // Internal drag already started synchronously before beginDraggingSession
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
            // Retain the on-demand PNG provider briefly after drop end so slower drop targets
            // (e.g., chat apps / image editors) can finish reading promised PNG bytes cleanly.
            let retainedProvider = activePasteboardProvider
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                if let self, self.activePasteboardProvider === retainedProvider {
                    self.activePasteboardProvider = nil
                }
            }
            let draggedItem = item
            let consumedInternally = SharingStateManager.internalDropConsumedInternally
            Task { @MainActor in
                NotchInteractionCoordinator.shared.setLock(.fileDrag, active: false)
                SharingStateManager.shared.endInternalFileDrag()
                if Defaults[.screenshotRemoveAfterDrag], !operation.isEmpty, !consumedInternally, let draggedItem {
                    ScreenshotManager.shared.delete(draggedItem)
                }
            }
        }

        func ignoreModifierKeys(for session: NSDraggingSession) -> Bool {
            false
        }
    }
}

/// On-demand PNG data provider retained for the lifetime of a screenshot drag session.
/// Avoids blocking the main thread with full-resolution image reads unless the receiver requests PNG data.
private final class LazyScreenshotPasteboardDataProvider: NSObject, NSPasteboardItemDataProvider {
    private let fileURL: URL

    init(url: URL) {
        self.fileURL = url
        super.init()
    }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        guard type == .png else { return }
        guard FileManager.default.isReadableFile(atPath: fileURL.path) else { return }
        if let data = try? Data(contentsOf: fileURL, options: [.mappedIfSafe]) {
            item.setData(data, forType: .png)
        }
    }
}

// MARK: - Closed-Notch "Sucked Into Island" Ingestion Banner

struct ScreenshotIngestionBanner: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject var manager = ScreenshotManager.shared

    private var thumbScale: CGFloat {
        switch manager.ingestionPhase {
        case .appearing: return 1.25
        case .holding: return 1.0
        case .sucking: return 0.22
        case .idle: return 0.1
        }
    }

    private var thumbOffsetY: CGFloat {
        switch manager.ingestionPhase {
        case .appearing: return 12
        case .holding: return 0
        case .sucking: return -14
        case .idle: return -16
        }
    }

    private var thumbOpacity: Double {
        switch manager.ingestionPhase {
        case .appearing: return 0.85
        case .holding: return 1.0
        case .sucking: return 0.0
        case .idle: return 0.0
        }
    }

    private var labelScale: CGFloat {
        manager.ingestionPhase == .sucking ? 0.72 : 1.0
    }

    private var labelOpacity: Double {
        manager.ingestionPhase == .sucking ? 0.0 : 1.0
    }

    private var pillHeight: CGFloat {
        max(vm.effectiveClosedNotchHeight, 34)
    }

    var body: some View {
        HStack(spacing: 0) {
            // Left wing: captured screenshot thumbnail getting pulled up into the notch
            HStack(spacing: 6) {
                if let img = manager.latestIngestedThumbnail {
                    Image(nsImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 28, height: 20)
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.6), lineWidth: 0.8)
                        )
                        .scaleEffect(thumbScale)
                        .offset(y: thumbOffsetY)
                        .opacity(thumbOpacity)
                } else {
                    Image(systemName: "photo.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.white)
                        .scaleEffect(thumbScale)
                        .offset(y: thumbOffsetY)
                        .opacity(thumbOpacity)
                }
            }
            .frame(width: 44, alignment: .leading)

            Rectangle()
                .fill(.black)
                .frame(width: max(80, vm.closedNotchSize.width - 10))

            // Right wing: suction indicator badge
            HStack(spacing: 5) {
                Image(systemName: manager.ingestionPhase == .sucking ? "arrow.up.circle.fill" : "camera.viewfinder")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.green)
                Text("已吸入")
                    .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            .scaleEffect(labelScale)
            .opacity(labelOpacity)
            .frame(width: 72, alignment: .trailing)
        }
        .frame(height: pillHeight, alignment: .center)
    }
}
