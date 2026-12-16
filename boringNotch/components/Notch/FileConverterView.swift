//
//  FileConverterView.swift
//  boringNotch
//
//  Seventh notch tab ("转换"): dual-pane universal file format converter.
//  Left pane: drag & drop (or click to pick) source files.
//  Right pane: context-aware target format buttons + live progress bar & completion actions.
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct FileConverterView: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject var manager = FileConverterManager.shared
    @ObservedObject var archiveManager = ArchiveManager.shared
    @ObservedObject var smartManager = SmartFileManager.shared
    @ObservedObject var pdfManager = PdfToolboxManager.shared
    @State private var isDropTargeted: Bool = false
    @Namespace private var convertModeNamespace

    var body: some View {
        VStack(spacing: 6) {
            topBar

            if manager.activeSubMode == .archive {
                ArchiveContentView { providers in
                    let preferred = manager.preferredModeForDrop() ?? .archive
                    manager.clearDragHoverState()
                    return manager.handleDroppedProviders(providers, preferredMode: preferred)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if manager.activeSubMode == .smart {
                SmartFileProcessorView { providers in
                    let preferred = manager.preferredModeForDrop() ?? .smart
                    manager.clearDragHoverState()
                    return manager.handleDroppedProviders(providers, preferredMode: preferred)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if manager.activeSubMode == .pdf {
                PdfToolboxView { providers in
                    let preferred = manager.preferredModeForDrop() ?? .pdf
                    manager.clearDragHoverState()
                    return manager.handleDroppedProviders(providers, preferredMode: preferred)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 8) {
                    sourceDropPane
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    targetAndProgressPane
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .onDrop(
                            of: DropInfo.lingyuAcceptedDropTypes,
                            delegate: LingYuFileDropDelegate(isTargeted: $isDropTargeted, targetView: .converter, trackConvertSubModePills: true) { providers in
                                vm.dropEvent = true
                                let preferred = manager.preferredModeForDrop()
                                manager.clearDragHoverState()
                                return manager.handleDroppedProviders(providers, preferredMode: preferred)
                            }
                        )
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(.horizontal, 4)
        .padding(.top, 2)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: isDropTargeted) { _, targeted in
            vm.dropZoneTargeting = targeted || (manager.dragHoveredSubMode != nil)
        }
        .onChange(of: manager.dragHoveredSubMode) { _, hovered in
            vm.dropZoneTargeting = isDropTargeted || (hovered != nil)
        }
        .onChange(of: manager.activeSubMode) { _, _ in
            isDropTargeted = false
        }
        .onDisappear {
            manager.clearDragHoverState()
        }
        .onAppear {
            Task {
                await manager.refreshFFmpegAvailability()
                await archiveManager.refreshEngineStatus()
            }
        }
    }

    // MARK: - Top Bar

    private var topBar: some View {
        HStack(spacing: 6) {
            // Four-segment spring-loaded mode pill: [ 格式转换 | 智能处理 | PDF 工具 | 压缩解压 ]
            HStack(spacing: 2) {
                subModePillButton(
                    mode: .convert,
                    icon: "arrow.triangle.2.circlepath",
                    title: "格式转换"
                )
                subModePillButton(
                    mode: .smart,
                    icon: "wand.and.stars",
                    title: "智能处理"
                )
                subModePillButton(
                    mode: .pdf,
                    icon: "doc.richtext",
                    title: "PDF 工具"
                )
                subModePillButton(
                    mode: .archive,
                    icon: "archivebox",
                    title: "压缩解压"
                )
            }
            .padding(2)
            .islandSurface(IslandStyle.raised, radius: 7)

            if manager.activeSubMode == .archive {
                if case .running = archiveManager.phase {
                    HStack(spacing: 4) {
                        ProgressView()
                            .controlSize(.mini)
                        Text("\(Int(round(archiveManager.progress * 100)))%")
                            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(Color.effectiveAccent)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(Capsule().fill(Color.effectiveAccent.opacity(0.16)))
                } else if case .completed(let result) = archiveManager.phase {
                    Text(archiveManager.savedDirectoryLabel(for: result.outputPath))
                        .font(.system(size: 10))
                        .foregroundStyle(.green.opacity(0.9))
                        .lineLimit(1)
                }
            } else {
                if case .converting = manager.phase {
                    HStack(spacing: 4) {
                        ProgressView()
                            .controlSize(.mini)
                        Text("\(Int(round(manager.progress * 100)))%")
                            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(Color.effectiveAccent)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(Capsule().fill(Color.effectiveAccent.opacity(0.16)))
                } else if case .completed(let outPath) = manager.phase {
                    Text(manager.savedDirectoryLabel(for: outPath))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.green.opacity(0.9))
                        .lineLimit(1)
                }
            }

            Spacer()

            if manager.activeSubMode == .smart {
                if smartManager.isBusy {
                    Button {
                        smartManager.cancelJob()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "stop.fill").font(.system(size: 9))
                            Text("取消").font(.system(size: 10.5, weight: .medium))
                        }
                        .foregroundStyle(.red.opacity(0.9))
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(Capsule().fill(Color.red.opacity(0.15)))
                    }
                    .buttonStyle(.plain)
                } else {
                    Button {
                        smartManager.openPicker()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "folder.badge.plus").font(.system(size: 10, weight: .medium))
                            Text("选择文件").font(.system(size: 10.5, weight: .medium))
                        }
                        .foregroundStyle(.white.opacity(0.88))
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .islandSurface(IslandStyle.raised, radius: 7)
                    }
                    .buttonStyle(.plain)
                    if !smartManager.inputURLs.isEmpty {
                        Button { smartManager.clearFiles() } label: {
                            Image(systemName: "xmark.circle.fill").font(.system(size: 12)).foregroundStyle(.gray)
                        }.buttonStyle(.plain)
                    }
                }
            } else if manager.activeSubMode == .pdf {
                Button {
                    pdfManager.openPicker()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "folder.badge.plus").font(.system(size: 10, weight: .medium))
                        Text("选 PDF").font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(.white.opacity(0.88))
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .islandSurface(IslandStyle.raised, radius: 7)
                }
                .buttonStyle(.plain)
                if !pdfManager.inputURLs.isEmpty {
                    Button { pdfManager.clearFiles() } label: {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 12)).foregroundStyle(.gray)
                    }.buttonStyle(.plain)
                }
            } else if manager.activeSubMode == .archive {
                if archiveManager.isBusy {
                    Button {
                        archiveManager.cancelActiveJob()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 9))
                            Text("取消")
                                .font(.system(size: 10.5, weight: .medium))
                        }
                        .foregroundStyle(.red.opacity(0.9))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.red.opacity(0.15)))
                    }
                    .buttonStyle(.plain)
                    .help("取消当前压缩或解压任务并清理临时文件")
                } else {
                    Button {
                        archiveManager.openPicker()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "folder.badge.plus")
                                .font(.system(size: 10, weight: .medium))
                            Text("选择文件")
                                .font(.system(size: 10.5, weight: .medium))
                        }
                        .foregroundStyle(.white.opacity(0.88))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .islandSurface(IslandStyle.raised, radius: 7)
                    }
                    .buttonStyle(.plain)
                    .help("选择要打包的文件/文件夹，或要解压的压缩包")

                    if !archiveManager.inputPaths.isEmpty {
                        Button {
                            archiveManager.clearFiles()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(.gray)
                        }
                        .buttonStyle(.plain)
                        .help("清空当前归档项目")
                    }
                }
            } else {
                if case .converting = manager.phase {
                    Button {
                        manager.cancelConversion()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 9))
                            Text("取消")
                                .font(.system(size: 10.5, weight: .medium))
                        }
                        .foregroundStyle(.red.opacity(0.9))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.red.opacity(0.15)))
                    }
                    .buttonStyle(.plain)
                    .help("取消当前格式转换")
                } else {
                    Button {
                        manager.openFilePicker()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "folder.badge.plus")
                                .font(.system(size: 10, weight: .medium))
                            Text("选择文件")
                                .font(.system(size: 10.5, weight: .medium))
                        }
                        .foregroundStyle(.white.opacity(0.88))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .islandSurface(IslandStyle.raised, radius: 7)
                    }
                    .buttonStyle(.plain)
                    .help("选择文件或文件夹（自动识别格式转换 / 压缩 / 解压）")

                    if !manager.inputURLs.isEmpty {
                        Button {
                            manager.clearFiles()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(.gray)
                        }
                        .buttonStyle(.plain)
                        .help("清空已选文件")
                    }
                }
            }
        }
        .frame(height: 26)
        .zIndex(10)
    }

    private func subModePillButton(mode: ConvertTabSubMode, icon: String, title: String) -> some View {
        let active = manager.activeSubMode == mode
        let dropHot = manager.dragHoveredSubMode == mode
        return Button {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                manager.switchSubMode(to: mode)
            }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 9.0, weight: .semibold))
                    .foregroundStyle((active || dropHot) ? Color.effectiveAccent : .gray)
                Text(title)
                    .font(.system(size: 9.8, weight: (active || dropHot) ? .semibold : .medium))
                    .foregroundStyle((active || dropHot) ? .white : .gray)
            }
            .padding(.horizontal, 7)
            .frame(height: 22)
            .background {
                ZStack {
                    // Never use Color.clear on an interactive macOS drop target — 0.001 opacity keeps full capsule hit-testing!
                    Capsule().fill(Color.white.opacity(0.001))
                    if active && !dropHot {
                        Capsule()
                            .fill(Color.white.opacity(0.16))
                            .matchedGeometryEffect(id: "convertModePill", in: convertModeNamespace)
                    }
                    if dropHot {
                        Capsule()
                            .fill(Color.effectiveAccent.opacity(0.28))
                            .overlay(
                                Capsule()
                                    .strokeBorder(Color.effectiveAccent.opacity(0.9), lineWidth: 1)
                            )
                    }
                }
            }
            .background(
                ScreenAnchorView { view in
                    manager.registerPillView(view, for: mode)
                }
            )
            .contentShape(Capsule())
        }
        .buttonStyle(NotchTactileButtonStyle(pressedScale: 0.95))
        .contentShape(Capsule())
        .onDrop(
            of: DropInfo.lingyuAcceptedDropTypes,
            delegate: ConvertSubModeSpringDropDelegate(
                targetMode: mode,
                vm: vm
            )
        )
    }

    // MARK: - Left Pane: File Drop Zone

    private var sourceDropPane: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isDropTargeted ? IslandStyle.cyan.opacity(0.16) : IslandStyle.card)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(
                            isDropTargeted ? Color.effectiveAccent : Color.white.opacity(manager.inputURLs.isEmpty ? 0.16 : 0.12),
                            style: manager.inputURLs.isEmpty
                                ? StrokeStyle(lineWidth: isDropTargeted ? 1.8 : 1.2, dash: [5])
                                : StrokeStyle(lineWidth: isDropTargeted ? 1.8 : 1)
                        )
                )

            if manager.inputURLs.isEmpty {
                VStack(spacing: 5) {
                    Image(systemName: isDropTargeted ? "arrow.down.doc.fill" : "tray.and.arrow.down")
                        .font(.system(size: 20, weight: .light))
                        .foregroundStyle(isDropTargeted ? Color.effectiveAccent : .white.opacity(0.8))

                    Text(isDropTargeted ? "松手放入文件" : "拖入文件到这里，或点击选择")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.9))

                    Text("图片 · PDF · Word/文档 · 音视频 · 文件夹/压缩包")
                        .font(.system(size: 9.8))
                        .foregroundStyle(.gray)
                        .lineLimit(1)
                }
                .padding(8)
            } else {
                HStack(spacing: 10) {
                    if let icon = manager.fileIconForPrimary() {
                        Image(nsImage: icon)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 44, height: 44)
                    } else {
                        Image(systemName: manager.sourceKind.systemIcon)
                            .font(.system(size: 26))
                            .foregroundStyle(Color.effectiveAccent)
                            .frame(width: 44, height: 44)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text(manager.primaryFileName)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.95))
                            .lineLimit(2)
                            .truncationMode(.middle)

                        HStack(spacing: 5) {
                            Text(manager.primaryExtensionUpper)
                                .font(.system(size: 9.5, weight: .bold, design: .rounded))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Capsule().fill(Color.effectiveAccent.opacity(0.85)))

                            Text(manager.totalSourceSizeLabel)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.gray)
                        }

                        Text("拖入新文件可随时替换")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.gray.opacity(0.7))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onTapGesture {
            if manager.inputURLs.isEmpty {
                manager.openFilePicker()
            }
        }
        .onDrop(
            of: DropInfo.lingyuAcceptedDropTypes,
            delegate: LingYuFileDropDelegate(isTargeted: $isDropTargeted, targetView: .converter, trackConvertSubModePills: true) { providers in
                vm.dropEvent = true
                let preferred = manager.preferredModeForDrop()
                manager.clearDragHoverState()
                return manager.handleDroppedProviders(providers, preferredMode: preferred)
            }
        )
    }

    // MARK: - Right Pane: Target Formats / Live Progress / Result

    private var targetAndProgressPane: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(IslandStyle.card)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(rightBorderColor, lineWidth: 1)
                )

            switch manager.phase {
            case .idle:
                VStack(alignment: .leading, spacing: 5) {
                    Text("右侧将自动显示可转换的目标格式")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.82))
                    Text("• 图片 ↔ PDF / JPG / PNG / HEIC / TIFF\n• PDF → 高清 PNG / JPG / TXT / Word\n• Word / MD / HTML / TXT → PDF 互转\n• 视频 ↔ MP4 / MOV / MKV / WebM / GIF / 音频")
                        .font(.system(size: 10))
                        .foregroundStyle(.gray.opacity(0.85))
                        .lineSpacing(2)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)

            case .ready:
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("选择目标格式（点击立即转换）")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.gray)
                        Spacer()
                        if !manager.ffmpegAvailable && (manager.sourceKind == .video || manager.sourceKind == .audio) {
                            Text("仅基础格式")
                                .font(.system(size: 9.5))
                                .foregroundStyle(.orange)
                        }
                    }

                    ScrollView {
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 74, maximum: 110), spacing: 5)],
                            spacing: 5
                        ) {
                            ForEach(manager.targetOptions) { option in
                                Button {
                                    manager.startConversion(to: option)
                                } label: {
                                    VStack(spacing: 1) {
                                        Text(option.title)
                                            .font(.system(size: 11.5, weight: .semibold))
                                            .foregroundStyle(.white)
                                            .lineLimit(1)
                                        if let sub = option.subtitle {
                                            Text(sub)
                                                .font(.system(size: 8.5))
                                                .foregroundStyle(option.accent ? .white.opacity(0.85) : .gray)
                                                .lineLimit(1)
                                        }
                                    }
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 5)
                                    .padding(.horizontal, 4)
                                    .background(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .fill(option.accent ? Color.effectiveAccent.opacity(0.75) : Color.white.opacity(0.09))
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                    .strokeBorder(option.accent ? Color.white.opacity(0.28) : Color.white.opacity(0.12), lineWidth: 0.7)
                                            )
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .scrollIndicators(.never)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 7)

            case .converting:
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("\(manager.primaryExtensionUpper) → \(manager.activeTargetTitle)")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.white)
                        Spacer()
                        Text("\(Int(round(manager.progress * 100)))%")
                            .font(.system(size: 18, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .contentTransition(.numericText())
                            .foregroundStyle(Color.effectiveAccent)
                    }

                    // Live smooth progress bar
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Color.white.opacity(0.12))
                            Capsule()
                                .fill(
                                    LinearGradient(
                                        colors: [Color.effectiveAccent.opacity(0.85), Color.effectiveAccent],
                                        startPoint: .leading,
                                        endPoint: .trailing
                                    )
                                )
                                .frame(width: max(8, geo.size.width * CGFloat(manager.progress)))
                                .animation(.easeOut(duration: 0.18), value: manager.progress)
                        }
                    }
                    .frame(height: 8)

                    Text(manager.stageText.isEmpty ? "正在转换中…" : manager.stageText)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.gray)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)

            case .completed(let outputPath):
                let summary = manager.outputSummary(for: outputPath)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(.green)
                        Text("转换完成")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.white)
                        Spacer()
                        Text(summary.detail)
                            .font(.system(size: 10))
                            .foregroundStyle(.gray)
                    }

                    Text(summary.name)
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.88))
                        .lineLimit(1)
                        .truncationMode(.middle)

                    HStack(spacing: 6) {
                        Button {
                            manager.revealOutputInFinder(outputPath)
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "folder")
                                    .font(.system(size: 10))
                                Text("访达查看")
                                    .font(.system(size: 10.5, weight: .semibold))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(Color.effectiveAccent))
                        }
                        .buttonStyle(.plain)

                        Button {
                            manager.openOutputFile(outputPath)
                        } label: {
                            Text("打开")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.9))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(Capsule().fill(Color.white.opacity(0.12)))
                        }
                        .buttonStyle(.plain)

                        Spacer()

                        Button {
                            manager.returnToTargetSelection()
                        } label: {
                            Text("再转其他")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(.gray)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4)
                                .islandSurface(IslandStyle.raised, radius: 7)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 9)

            case .failed(let message):
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 5) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.orange)
                        Text("转换未完成")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                    }

                    Text(message)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.orange.opacity(0.95))
                        .lineLimit(2)

                    Button {
                        manager.returnToTargetSelection()
                    } label: {
                        Text("返回重选")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(Color.white.opacity(0.14)))
                    }
                    .buttonStyle(.plain)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .padding(.horizontal, 11)
                .padding(.vertical, 9)
            }
        }
    }

    private var rightBorderColor: Color {
        switch manager.phase {
        case .converting: return Color.effectiveAccent.opacity(0.6)
        case .completed: return Color.green.opacity(0.6)
        case .failed: return Color.orange.opacity(0.55)
        default: return Color.white.opacity(0.12)
        }
    }
}

// MARK: - Closed-Notch Live Conversion Progress Pill

struct ConverterProgressBanner: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject var manager = FileConverterManager.shared

    private var pillHeight: CGFloat {
        max(vm.effectiveClosedNotchHeight, 32)
    }

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.effectiveAccent)
                Text("转 \(manager.activeTargetTitle)")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.16))
                    Capsule()
                        .fill(Color.effectiveAccent)
                        .frame(width: max(6, geo.size.width * CGFloat(manager.progress)))
                }
            }
            .frame(width: 96, height: 5.5)

            Text("\(Int(round(manager.progress * 100)))%")
                .font(.system(size: 11, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white)
                .frame(width: 34, alignment: .trailing)
        }
        .padding(.horizontal, 10)
        .frame(height: pillHeight, alignment: .center)
    }
}

private struct ConvertSubModeSpringDropDelegate: DropDelegate {
    let targetMode: ConvertTabSubMode
    let vm: BoringViewModel

    func validateDrop(info: DropInfo) -> Bool {
        true
    }

    private func activateSpringHover() {
        Task { @MainActor in
            vm.dropZoneTargeting = true
            let mgr = FileConverterManager.shared
            if mgr.dragHoveredSubMode != targetMode {
                mgr.dragHoveredSubMode = targetMode
            }
            if mgr.activeSubMode != targetMode {
                withAnimation(.easeInOut(duration: 0.15)) {
                    mgr.switchSubMode(to: targetMode, carryExistingFiles: false)
                }
            }
        }
    }

    func dropEntered(info: DropInfo) {
        activateSpringHover()
    }

    func dropExited(info: DropInfo) {
        Task { @MainActor in
            let mgr = FileConverterManager.shared
            if mgr.dragHoveredSubMode == targetMode {
                mgr.dragHoveredSubMode = nil
            }
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        activateSpringHover()
        return DropProposal(operation: .copy)
    }

    func performDrop(info: DropInfo) -> Bool {
        let providers = info.lingyuPreferredItemProviders()
        guard !providers.isEmpty else { return false }
        if SharingStateManager.isInternalFileDragActive {
            SharingStateManager.internalDropConsumedInternally = true
        }
        Task { @MainActor in
            let mgr = FileConverterManager.shared
            mgr.clearDragHoverState()
            vm.dropZoneTargeting = false
            vm.dropEvent = true
            _ = mgr.handleDroppedProviders(providers, preferredMode: targetMode)
        }
        return true
    }
}
