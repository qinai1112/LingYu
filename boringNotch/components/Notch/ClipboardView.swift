//
//  ClipboardView.swift
//  boringNotch
//
//  Fifth notch tab: horizontal clipboard history cards supporting text, links, images,
//  favorites pinning, one-click copy, send-to-translation, and floating image pinning.
//

import AppKit
import Defaults
import SwiftUI

private enum ClipboardFilter: String, CaseIterable {
    case all = "全部"
    case pinned = "收藏"
    case images = "图片"
}

struct ClipboardView: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject var manager = ClipboardManager.shared
    @ObservedObject var quickNotes = QuickNotesManager.shared
    @State private var filter: ClipboardFilter = .all
    @State private var scrolledClipboardId: UUID? = nil
    @Namespace private var subTabNamespace
    @Namespace private var filterNamespace

    private var filteredItems: [ClipboardItem] {
        switch filter {
        case .all:
            return manager.items
        case .pinned:
            return manager.items.filter(\.isPinned)
        case .images:
            return manager.items.filter { $0.kind == .image }
        }
    }

    private var hasUnpinnedItems: Bool {
        manager.items.contains { !$0.isPinned }
    }

    var body: some View {
        VStack(spacing: 8) {
            topBar

            if quickNotes.activeClipboardSubTab == .notes {
                QuickNotesPanelView()
                    .transition(.opacity)
            } else if filteredItems.isEmpty {
                emptyState
            } else {
                ScrollView(.horizontal) {
                    HStack(spacing: 9) {
                        ForEach(filteredItems) { item in
                            ClipboardCardView(item: item)
                                .id(item.id)
                                .transition(.asymmetric(
                                    insertion: .scale(scale: 0.85).combined(with: .opacity),
                                    removal: .scale(scale: 0.85).combined(with: .opacity)
                                ))
                        }
                    }
                    .scrollTargetLayout()
                    .padding(.horizontal, 2)
                    .padding(.vertical, 2)
                }
                .scrollPosition(id: $scrolledClipboardId)
                .scrollIndicators(.never)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onAppear {
                    if scrolledClipboardId == nil,
                       let saved = NotchInteractionCoordinator.shared.rememberedScrollItem(forPage: "clipboard"),
                       let uuid = UUID(uuidString: saved),
                       filteredItems.contains(where: { $0.id == uuid }) {
                        scrolledClipboardId = uuid
                    }
                }
                .onChange(of: scrolledClipboardId) { _, newId in
                    if let newId {
                        NotchInteractionCoordinator.shared.rememberScrollItem(newId.uuidString, forPage: "clipboard")
                    }
                }
            }
        }
        .padding(.horizontal, 4)
        .padding(.top, 2)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var topBar: some View {
        HStack(spacing: 6) {
            // Phase 4: 2-segment sub-tab switcher (剪贴板 | 便签) with smooth sliding pill
            HStack(spacing: 2) {
                ForEach(ClipboardPanelSubTab.allCases, id: \.self) { tab in
                    let isSelected = quickNotes.activeClipboardSubTab == tab
                    Button {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                            quickNotes.activeClipboardSubTab = tab
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: tab == .history ? "doc.on.clipboard" : "square.and.pencil")
                                .font(.system(size: 9.5, weight: .semibold))
                            Text(tab.rawValue)
                                .font(.system(size: 10.5, weight: isSelected ? .semibold : .regular))
                            if tab == .notes && quickNotes.activeCount > 0 {
                                Text("\(quickNotes.activeCount)")
                                    .font(.system(size: 9, weight: .bold, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundStyle(isSelected ? .black : Color.effectiveAccent)
                                    .padding(.horizontal, 4)
                                    .background(Capsule().fill(isSelected ? Color.effectiveAccent : Color.effectiveAccent.opacity(0.2)))
                            }
                        }
                        .foregroundStyle(isSelected ? .white : .gray)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background {
                            if isSelected {
                                Capsule()
                                    .fill(IslandStyle.selected)
                                    .matchedGeometryEffect(id: "clipSubTab", in: subTabNamespace)
                            }
                        }
                    }
                    .buttonStyle(NotchTactileButtonStyle(pressedScale: 0.95))
                }
            }
            .padding(1)
            .islandSurface(IslandStyle.raised, radius: 7)

            if quickNotes.activeClipboardSubTab == .history {
                // Filter pills with smooth sliding capsule
                HStack(spacing: 2) {
                    ForEach(ClipboardFilter.allCases, id: \.self) { option in
                        let active = filter == option
                        Button {
                            withAnimation(.spring(response: 0.26, dampingFraction: 0.84)) {
                                filter = option
                            }
                        } label: {
                            Text(option.rawValue)
                                .font(.system(size: 10.5, weight: active ? .semibold : .regular))
                                .foregroundStyle(active ? .white : .gray)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background {
                                    if active {
                                        Capsule()
                                            .fill(Color.white.opacity(0.16))
                                            .matchedGeometryEffect(id: "clipFilter", in: filterNamespace)
                                    }
                                }
                        }
                        .buttonStyle(NotchTactileButtonStyle(pressedScale: 0.95))
                    }
                }
                .padding(1)
                .background(Capsule().fill(Color.white.opacity(0.06)))

                if !filteredItems.isEmpty {
                    Text("\(filteredItems.count) 条")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.gray)
                }

                ImageToolStatusPill()

                if !manager.isMonitoring {
                    Button {
                        manager.setEnabled(true)
                    } label: {
                        Text("已暂停 · 点击开启")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.orange.opacity(0.14)))
                    }
                    .buttonStyle(.plain)
                }

                Spacer()

                Button {
                    ImageToolsManager.shared.showQRCodeForCurrentClipboard()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "qrcode")
                            .font(.system(size: 10, weight: .semibold))
                        Text("转二维码")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(.white.opacity(0.88))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .islandSurface(IslandStyle.raised, radius: 7)
                }
                .buttonStyle(.plain)
                .help("将当前剪贴板文字/链接生成二维码，方便手机扫码打开")

                if hasUnpinnedItems {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            manager.clearUnpinned()
                        }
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
                    .help("清空未收藏的剪贴板记录（保留已收藏项）")
                }
            } else {
                QuickNotesInlineComposer()
                    .frame(maxWidth: .infinity)

                if quickNotes.completedCount > 0 {
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            quickNotes.clearCompleted()
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "checkmark.circle")
                                .font(.system(size: 9.5))
                            Text("清理已完成 (\(quickNotes.completedCount))")
                                .font(.system(size: 10, weight: .medium))
                        }
                        .foregroundStyle(.white.opacity(0.82))
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 3)
                        .islandSurface(IslandStyle.raised, radius: 7)
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                }
            }
        }
        .frame(height: 24)
    }

    private var emptyState: some View {
        VStack(spacing: 5) {
            Image(systemName: filter == .pinned ? "star" : (filter == .images ? "photo" : "doc.on.clipboard"))
                .font(.system(size: 22, weight: .light))
                .foregroundStyle(.white.opacity(0.75))

            Text(emptyTitle)
                .font(.system(size: 13, weight: .medium, design: .rounded))
                .foregroundStyle(.white.opacity(0.85))

            Text("自动记录复制的文字、链接与图片 · 点击卡片即刻复制 · 已过滤密码管理器隐私数据")
                .font(.system(size: 10.5))
                .foregroundStyle(.gray)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.white.opacity(0.1), style: StrokeStyle(lineWidth: 1.5, dash: [6]))
        )
    }

    private var emptyTitle: String {
        switch filter {
        case .all: return "剪贴板历史还是空的"
        case .pinned: return "还没有收藏的常用条目"
        case .images: return "还没有复制过图片"
        }
    }
}

// MARK: - Individual Clipboard Card

private struct ClipboardCardView: View {
    let item: ClipboardItem

    @ObservedObject var manager = ClipboardManager.shared
    @Default(.notchExpandedSize) private var expandedSize
    @State private var thumbnail: NSImage?
    @State private var isHovering: Bool = false
    @State private var copiedFeedback: Bool = false

    private var cardWidth: CGFloat {
        switch expandedSize {
        case .standard: return 166
        case .large: return 202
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
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isHovering ? IslandStyle.raised : IslandStyle.card)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(
                            copiedFeedback
                                ? Color.green.opacity(0.85)
                                : (item.isPinned ? Color.yellow.opacity(0.45) : (isHovering ? IslandStyle.cyan.opacity(0.72) : IslandStyle.hairline)),
                            lineWidth: (copiedFeedback || isHovering) ? 1.35 : 1
                        )
                )

            if item.kind == .image {
                imageContent
            } else {
                textContent
            }

            // Copied feedback badge
            if copiedFeedback {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 11, weight: .semibold))
                    Text("已复制")
                        .font(.system(size: 11, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Capsule().fill(Color.green.opacity(0.88)))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(.scale(scale: 0.85).combined(with: .opacity))
            }

            // Hover quick action bar
            if isHovering && !copiedFeedback {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        HStack(spacing: 3) {
                            cardActionButton(
                                icon: item.isPinned ? "star.fill" : "star",
                                tint: item.isPinned ? .yellow : .white,
                                help: item.isPinned ? "取消收藏" : "置顶收藏",
                                action: {
                                    withAnimation(.easeInOut(duration: 0.15)) {
                                        manager.togglePin(item)
                                    }
                                }
                            )

                            if item.kind == .image {
                                cardActionButton(
                                    icon: "pin.fill",
                                    tint: .orange,
                                    help: "钉在屏幕上（贴图）",
                                    action: pinImageToScreen
                                )
                                cardActionButton(
                                    icon: "doc.text.viewfinder",
                                    tint: .cyan,
                                    help: "提取文字（OCR 复制）",
                                    action: extractImageText
                                )
                                cardActionButton(
                                    icon: "wand.and.stars",
                                    tint: .purple,
                                    help: "更多图像工具（抠图 / 二维码 / 翻译 / 压缩）",
                                    action: presentImageToolsMenu
                                )
                            } else {
                                cardActionButton(
                                    icon: "note.text.badge.plus",
                                    tint: .mint,
                                    help: "一键转存为速记便签",
                                    action: {
                                        if let txt = item.text, !txt.isEmpty {
                                            QuickNotesManager.shared.addFromClipboard(txt)
                                            QuickNotesManager.shared.activeClipboardSubTab = .notes
                                        }
                                    }
                                )
                                cardActionButton(
                                    icon: "qrcode",
                                    tint: .cyan,
                                    help: "生成二维码（手机扫码）",
                                    action: generateQRCode
                                )
                                cardActionButton(
                                    icon: "globe",
                                    tint: Color.effectiveAccent,
                                    help: "发送到翻译",
                                    action: sendTextToTranslation
                                )
                            }

                            cardActionButton(
                                icon: "xmark",
                                tint: .white.opacity(0.85),
                                help: "删除记录",
                                action: {
                                    withAnimation(.easeInOut(duration: 0.15)) {
                                        manager.delete(item)
                                    }
                                }
                            )
                        }
                        .padding(.horizontal, 5)
                        .padding(.vertical, 3)
                        .background(
                            Capsule()
                                .fill(Color.black.opacity(0.8))
                                .overlay(Capsule().strokeBorder(Color.white.opacity(0.2), lineWidth: 0.7))
                        )
                    }
                    .padding(5)
                }
                .transition(.opacity)
            }
        }
        .frame(width: cardWidth, height: cardHeight)
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onTapGesture {
            performCopy()
        }
        .preciseHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovering = hovering
            }
        }
        .contextMenu {
            Button("复制") { performCopy() }
            Button(item.isPinned ? "取消收藏" : "置顶收藏") { manager.togglePin(item) }
            if item.kind == .image {
                Button("钉在屏幕上（贴图）") { pinImageToScreen() }
                Button("提取文字（OCR 复制）") { extractImageText() }
                Button("识图翻译") { translateImage() }
                Divider()
                Button("一键抠图（去背景）") { removeImageBackground() }
                Button("识别二维码") { detectImageQRCode() }
                Button("压缩为 JPG 并存至桌面") { compressImageToDesktop() }
                Button("导出单页 PDF 到桌面") { exportImageToPDF() }
            } else {
                Button("生成二维码（手机扫码）") { generateQRCode() }
                Button("发送到翻译") { sendTextToTranslation() }
                if item.kind == .link, let text = item.text, let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                    Button("在浏览器中打开链接") { NSWorkspace.shared.open(url) }
                }
            }
            Divider()
            Button("删除", role: .destructive) { manager.delete(item) }
        }
        .task(id: item.imageFileName) {
            guard item.kind == .image else { return }
            if let cached = manager.cachedThumbnail(for: item) {
                thumbnail = cached
            } else {
                thumbnail = await manager.loadThumbnailIfNeeded(for: item)
            }
        }
    }

    private var textContent: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Image(systemName: item.kind == .link ? "link" : "text.alignleft")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(item.kind == .link ? Color.cyan : Color.white.opacity(0.65))

                Text(item.shortRelativeTime)
                    .font(.system(size: 9.5))
                    .foregroundStyle(.gray)

                Spacer()

                if item.isPinned {
                    Image(systemName: "star.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(.yellow)
                }
            }

            Text(item.previewText)
                .font(.system(size: expandedSize == .standard ? 11.5 : (expandedSize == .large ? 12.5 : 13.5)))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(expandedSize == .standard ? 3 : (expandedSize == .large ? 5 : 6))
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 8)
    }

    private var imageContent: some View {
        ZStack(alignment: .topLeading) {
            if let img = thumbnail {
                Image(nsImage: img)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: cardWidth, height: cardHeight)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            HStack(spacing: 4) {
                if let w = item.pixelWidth, let h = item.pixelHeight {
                    Text("\(w)×\(h)")
                        .font(.system(size: 9, weight: .medium, design: .rounded))
                        .foregroundStyle(.white.opacity(0.92))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.black.opacity(0.62)))
                }
                Spacer()
                if item.isPinned {
                    Image(systemName: "star.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(.yellow)
                        .padding(4)
                        .background(Circle().fill(Color.black.opacity(0.62)))
                }
            }
            .padding(6)
        }
    }

    private func cardActionButton(icon: String, tint: Color, help: String, action: @escaping () -> Void) -> some View {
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

    private func performCopy() {
        manager.copyItem(item)
        withAnimation(.easeInOut(duration: 0.14)) {
            copiedFeedback = true
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(950))
            withAnimation(.easeInOut(duration: 0.18)) {
                copiedFeedback = false
            }
        }
    }

    private func generateQRCode() {
        guard let text = item.text else { return }
        ImageToolsManager.shared.showQRCodePopup(for: text)
    }

    private func sendTextToTranslation() {
        guard let text = item.text else { return }
        withAnimation(.smooth) {
            BoringViewCoordinator.shared.currentView = .translation
        }
        TranslationManager.shared.translateText(text, originHint: "剪贴板历史")
    }

    private func pinImageToScreen() {
        guard let url = manager.imageURL(for: item) else { return }
        PinnedImageManager.shared.pin(imageURL: url)
    }

    private func extractImageText() {
        guard let url = manager.imageURL(for: item) else { return }
        Task { @MainActor in
            await ImageToolsManager.shared.extractTextOnly(from: url)
        }
    }

    private func removeImageBackground() {
        guard let url = manager.imageURL(for: item) else { return }
        Task { @MainActor in
            await ImageToolsManager.shared.removeBackground(from: url, addToScreenshots: true)
        }
    }

    private func detectImageQRCode() {
        guard let url = manager.imageURL(for: item) else { return }
        Task { @MainActor in
            await ImageToolsManager.shared.detectQRCode(from: url)
        }
    }

    private func compressImageToDesktop() {
        guard let url = manager.imageURL(for: item) else { return }
        Task { @MainActor in
            await ImageToolsManager.shared.convertImage(url: url, preset: .compressJPEG, saveToDesktop: true, addToScreenshots: false)
        }
    }

    private func exportImageToPDF() {
        guard let url = manager.imageURL(for: item) else { return }
        Task { @MainActor in
            await ImageToolsManager.shared.exportImagesToPDF(urls: [url], suggestedTitle: "剪贴板图片")
        }
    }

    private func presentImageToolsMenu() {
        guard let url = manager.imageURL(for: item) else { return }
        ImageToolsManager.shared.presentImageToolsMenu(
            for: url,
            isScreenshot: false,
            onTranslate: translateImage
        )
    }

    private func translateImage() {
        guard let url = manager.imageURL(for: item) else { return }
        withAnimation(.smooth) {
            BoringViewCoordinator.shared.currentView = .translation
        }
        Task { @MainActor in
            await TranslationManager.shared.recognizeAndTranslateImage(url: url)
        }
    }
}
