//
//  SmartPdfToolsView.swift
//  boringNotch
//
//  macOS SwiftUI views for:
//  1. SmartFileProcessorView (Clop-style target-size compression, EXIF strip, batch resize/rename/zip)
//  2. PdfToolboxView (offline PDF merge, visual page manager launcher, compression, blank-page removal, watermark, decrypt)
//  3. PdfPageManagerWindowController (standalone dark thumbnail-grid window for drag-reorder, rotate, delete, range split)
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 1. Smart File Processor View (Clop-style)

struct SmartFileProcessorView: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject var smart = SmartFileManager.shared
    @State private var isDropTargeted: Bool = false
    @State private var showAdvancedDrawer: Bool = false
    let onDropProviders: ([NSItemProvider]) -> Bool

    var body: some View {
        HStack(spacing: 8) {
            leftFilesAndPresetsPane
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            rightOptionsAndResultPane
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onDrop(
            of: DropInfo.lingyuAcceptedDropTypes,
            delegate: LingYuFileDropDelegate(isTargeted: $isDropTargeted, trackConvertSubModePills: true) { providers in
                vm.dropEvent = true
                return onDropProviders(providers)
            }
        )
    }

    private var leftFilesAndPresetsPane: some View {
        VStack(alignment: .leading, spacing: 5) {
            if smart.inputURLs.isEmpty {
                VStack(spacing: 5) {
                    Image(systemName: "wand.and.stars")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(Color.cyan.opacity(0.9))
                    Text("拖入大图片或批量文件")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.92))
                    Text("指定体积压缩 · 保分辨率 · 去EXIF · 批量改名打包")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.gray)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: 12)
                        .fill(isDropTargeted ? Color.cyan.opacity(0.14) : Color.white.opacity(0.05))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12)
                                .strokeBorder(isDropTargeted ? Color.cyan : Color.white.opacity(0.14), style: StrokeStyle(lineWidth: 1.2, dash: [5, 4]))
                        )
                )
                .contentShape(Rectangle())
                .onTapGesture { smart.openPicker() }
            } else {
                // Header: file summary + total size
                HStack(spacing: 6) {
                    Image(systemName: "photo.stack.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.cyan)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(smart.inputURLs.count == 1 ? smart.inputURLs[0].lastPathComponent : "\(smart.inputURLs.count) 个待处理文件")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text("原始总大小：\(smart.formattedTotalSize)")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.gray)
                    }
                    Spacer()
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 9).fill(Color.white.opacity(0.06)))

                // Clop-style target size pills: [1MB] [2MB] [5MB] [自定义] [不限]
                HStack(spacing: 3.5) {
                    ForEach(SmartTargetSizePreset.allCases) { preset in
                        let selected = smart.targetSizePreset == preset
                        Button {
                            smart.targetSizePreset = preset
                        } label: {
                            Text(preset.rawValue)
                                .font(.system(size: 9.5, weight: selected ? .bold : .medium))
                                .foregroundStyle(selected ? .white : .white.opacity(0.72))
                                .padding(.horizontal, 6.5)
                                .padding(.vertical, 3.5)
                                .background(
                                    Capsule().fill(selected ? Color.cyan.opacity(0.42) : Color.white.opacity(0.08))
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }

                if smart.targetSizePreset == .custom {
                    HStack(spacing: 4) {
                        Text("目标上限:")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.gray)
                        TextField("如 1.5 或 500KB", text: $smart.customSizeText)
                            .textFieldStyle(.plain)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2.5)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.1)))
                        Text("MB")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.gray)
                    }
                }

                // Core toggles: Resolution-first / Strip EXIF / Overwrite
                HStack(spacing: 6) {
                    compactToggleChip(title: "保原分辨率优先", isOn: $smart.preferOriginalResolution)
                    compactToggleChip(title: "去EXIF隐私", isOn: $smart.stripExif)
                    compactToggleChip(title: "覆盖原图", isOn: $smart.overwriteOriginal, warnTint: true)
                }

                Spacer(minLength: 0)

                // Start button
                Button {
                    smart.runProcess()
                } label: {
                    HStack(spacing: 5) {
                        if smart.isBusy {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "sparkles")
                                .font(.system(size: 10.5, weight: .bold))
                        }
                        Text(smart.isBusy ? "处理中 \(Int(round(smart.progress * 100)))%" : "开始智能处理")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5.5)
                    .background(
                        RoundedRectangle(cornerRadius: 9)
                            .fill(smart.isBusy ? Color.cyan.opacity(0.28) : Color.cyan.opacity(0.55))
                    )
                }
                .buttonStyle(.plain)
                .disabled(smart.isBusy)
            }
        }
    }

    private var rightOptionsAndResultPane: some View {
        VStack(alignment: .leading, spacing: 5) {
            if case .completed(let outPath, _, let summary) = smart.phase {
                completedCard(outputPath: outPath, summary: summary, dragURL: smart.stagedDragURL) {
                    smart.revealOutput(outPath)
                }
            } else if case .failed(let message) = smart.phase {
                VStack(alignment: .leading, spacing: 4) {
                    Label("处理失败", systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.red)
                    Text(message)
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.8))
                        .lineLimit(3)
                }
                .padding(8)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.red.opacity(0.12)))
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 5) {
                        // Format & ZIP row
                        HStack(spacing: 4) {
                            Text("格式:")
                                .font(.system(size: 9.5))
                                .foregroundStyle(.gray)
                            ForEach(SmartOutputFormat.allCases) { fmt in
                                let active = smart.outputFormat == fmt
                                Button {
                                    smart.outputFormat = fmt
                                } label: {
                                    Text(fmt.label)
                                        .font(.system(size: 9, weight: active ? .bold : .medium))
                                        .foregroundStyle(active ? .white : .white.opacity(0.7))
                                        .padding(.horizontal, 5.5)
                                        .padding(.vertical, 2.5)
                                        .background(Capsule().fill(active ? Color.effectiveAccent.opacity(0.45) : Color.white.opacity(0.08)))
                                }
                                .buttonStyle(.plain)
                            }
                            Spacer(minLength: 0)
                            compactToggleChip(title: "打包ZIP", isOn: $smart.packageAsZip)
                        }

                        // Batch uniform resize row (dark macOS capsule pills replacing raw Aqua Picker)
                        HStack(spacing: 3) {
                            Text("尺寸")
                                .font(.system(size: 9.5))
                                .foregroundStyle(.gray)
                            ForEach(SmartResizeMode.allCases) { m in
                                let active = smart.resizeMode == m
                                let shortLabel: String = {
                                    switch m {
                                    case .keep: return "原尺寸"
                                    case .maxEdge: return "限长边"
                                    case .exactFit: return "适应"
                                    case .exactCrop: return "裁切"
                                    case .percent: return "比例"
                                    }
                                }()
                                Button {
                                    withAnimation(.spring(response: 0.24, dampingFraction: 0.82)) {
                                        smart.resizeMode = m
                                    }
                                } label: {
                                    Text(shortLabel)
                                        .font(.system(size: 8.8, weight: active ? .bold : .medium))
                                        .foregroundStyle(active ? .white : .white.opacity(0.7))
                                        .padding(.horizontal, 5.5)
                                        .padding(.vertical, 2.5)
                                        .background(Capsule().fill(active ? Color.effectiveAccent.opacity(0.45) : Color.white.opacity(0.08)))
                                }
                                .buttonStyle(NotchTactileButtonStyle(pressedScale: 0.94))
                            }
                            Spacer(minLength: 0)
                        }

                        if smart.resizeMode != .keep {
                            HStack(spacing: 4) {
                                if smart.resizeMode == .maxEdge {
                                    Text("长边:").font(.system(size: 9)).foregroundStyle(.gray)
                                    TextField("1920", value: $smart.resizeMaxEdge, format: .number)
                                        .textFieldStyle(.plain)
                                        .font(.system(size: 9.5, design: .monospaced))
                                        .foregroundStyle(.white)
                                        .frame(width: 44)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 2)
                                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.white.opacity(0.1)))
                                    Text("px").font(.system(size: 9)).foregroundStyle(.gray)
                                } else if smart.resizeMode == .exactFit || smart.resizeMode == .exactCrop {
                                    Text("目标:").font(.system(size: 9)).foregroundStyle(.gray)
                                    TextField("W", value: $smart.resizeWidth, format: .number)
                                        .textFieldStyle(.plain)
                                        .font(.system(size: 9.5, design: .monospaced))
                                        .foregroundStyle(.white)
                                        .frame(width: 42)
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 2)
                                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.white.opacity(0.1)))
                                    Text("×").font(.system(size: 9)).foregroundStyle(.gray)
                                    TextField("H", value: $smart.resizeHeight, format: .number)
                                        .textFieldStyle(.plain)
                                        .font(.system(size: 9.5, design: .monospaced))
                                        .foregroundStyle(.white)
                                        .frame(width: 42)
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 2)
                                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.white.opacity(0.1)))
                                    Text("px").font(.system(size: 9)).foregroundStyle(.gray)
                                } else if smart.resizeMode == .percent {
                                    Text("比例:").font(.system(size: 9)).foregroundStyle(.gray)
                                    TextField("75", value: $smart.resizePercent, format: .number)
                                        .textFieldStyle(.plain)
                                        .font(.system(size: 9.5, design: .monospaced))
                                        .foregroundStyle(.white)
                                        .frame(width: 38)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 2)
                                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.white.opacity(0.1)))
                                    Text("%").font(.system(size: 9)).foregroundStyle(.gray)
                                }
                                Spacer(minLength: 0)
                            }
                        }

                        // Batch rename section
                        HStack(spacing: 5) {
                            compactToggleChip(title: "批量重命名", isOn: $smart.renameEnabled)
                            if smart.renameEnabled {
                                TextField("模板如 论文图_{01}（留空用前后缀）", text: $smart.renameTemplate)
                                    .textFieldStyle(.plain)
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2.5)
                                    .background(RoundedRectangle(cornerRadius: 5).fill(Color.white.opacity(0.1)))
                            }
                        }

                        if smart.renameEnabled && smart.renameTemplate.trimmingCharacters(in: .whitespaces).isEmpty {
                            HStack(spacing: 4) {
                                TextField("前缀", text: $smart.renamePrefix)
                                    .textFieldStyle(.plain)
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(RoundedRectangle(cornerRadius: 5).fill(Color.white.opacity(0.1)))
                                TextField("后缀", text: $smart.renameSuffix)
                                    .textFieldStyle(.plain)
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(RoundedRectangle(cornerRadius: 5).fill(Color.white.opacity(0.1)))
                                TextField("查找", text: $smart.renameFind)
                                    .textFieldStyle(.plain)
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(RoundedRectangle(cornerRadius: 5).fill(Color.white.opacity(0.1)))
                                TextField("替换", text: $smart.renameReplace)
                                    .textFieldStyle(.plain)
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(RoundedRectangle(cornerRadius: 5).fill(Color.white.opacity(0.1)))
                            }
                        }

                        if let sample = smart.previewRenameSample() {
                            Text("预览：\(sample)")
                                .font(.system(size: 9))
                                .foregroundStyle(.white.opacity(0.62))
                                .lineLimit(1)
                        }
                    }
                    .padding(7)
                }
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.05)))
            }
        }
    }

    private func compactToggleChip(title: String, isOn: Binding<Bool>, warnTint: Bool = false) -> some View {
        Button {
            isOn.wrappedValue.toggle()
        } label: {
            HStack(spacing: 3) {
                Image(systemName: isOn.wrappedValue ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 9))
                Text(title)
                    .font(.system(size: 9, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(isOn.wrappedValue ? .white : .white.opacity(0.65))
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(
                Capsule().fill(
                    isOn.wrappedValue
                        ? (warnTint ? Color.orange.opacity(0.38) : Color.cyan.opacity(0.32))
                        : Color.white.opacity(0.08)
                )
            )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 2. Offline PDF Toolbox View

struct PdfToolboxView: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject var pdf = PdfToolboxManager.shared
    @State private var isDropTargeted: Bool = false
    @State private var showWatermarkSheet: Bool = false
    @State private var showDecryptInput: Bool = false
    let onDropProviders: ([NSItemProvider]) -> Bool

    var body: some View {
        HStack(spacing: 8) {
            leftPdfPane
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            rightPdfActionsPane
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onDrop(
            of: DropInfo.lingyuAcceptedDropTypes,
            delegate: LingYuFileDropDelegate(isTargeted: $isDropTargeted, trackConvertSubModePills: true) { providers in
                vm.dropEvent = true
                return onDropProviders(providers)
            }
        )
    }

    private var leftPdfPane: some View {
        VStack(alignment: .leading, spacing: 5) {
            if pdf.inputURLs.isEmpty {
                VStack(spacing: 5) {
                    Image(systemName: "doc.richtext.fill")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(Color.orange.opacity(0.9))
                    Text("拖入 1 个或多个 PDF 文档")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.92))
                    Text("纯本地离线：合并 · 页序管理 · 瘦身压缩 · 去空白页 · 水印 · 去密码")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.gray)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: 12)
                        .fill(isDropTargeted ? Color.orange.opacity(0.14) : Color.white.opacity(0.05))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12)
                                .strokeBorder(isDropTargeted ? Color.orange : Color.white.opacity(0.14), style: StrokeStyle(lineWidth: 1.2, dash: [5, 4]))
                        )
                )
                .contentShape(Rectangle())
                .onTapGesture { pdf.openPicker() }
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 4) {
                        ForEach(Array(pdf.inputURLs.enumerated()), id: \.offset) { idx, url in
                            HStack(spacing: 5) {
                                Image(systemName: "doc.richtext")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.orange)
                                Text(url.lastPathComponent)
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                                if idx == 0, let info = pdf.inspectInfo {
                                    Text(info.isUnlocked ? "\(info.pageCount)页" : "🔒加密")
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundStyle(info.isUnlocked ? .orange : .red)
                                }
                                if pdf.inputURLs.count > 1 {
                                    Button { pdf.moveInputFile(from: idx, offset: -1) } label: {
                                        Image(systemName: "chevron.up").font(.system(size: 8.5)).foregroundStyle(.gray)
                                    }.buttonStyle(.plain)
                                    Button { pdf.moveInputFile(from: idx, offset: 1) } label: {
                                        Image(systemName: "chevron.down").font(.system(size: 8.5)).foregroundStyle(.gray)
                                    }.buttonStyle(.plain)
                                }
                                Button { pdf.removeInputFile(at: idx) } label: {
                                    Image(systemName: "xmark").font(.system(size: 8.5)).foregroundStyle(.gray)
                                }.buttonStyle(.plain)
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.06)))
                        }
                    }
                }

                HStack(spacing: 5) {
                    Button {
                        pdf.openPicker(append: true)
                    } label: {
                        Label("追加 PDF", systemImage: "plus")
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.85))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(Color.white.opacity(0.1)))
                    }
                    .buttonStyle(.plain)

                    Button {
                        PdfPageManagerWindowController.shared.showWindow()
                    } label: {
                        Label("可视化页序/拆分弹窗", systemImage: "rectangle.grid.2x2")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(Color.orange.opacity(0.45)))
                    }
                    .buttonStyle(.plain)
                    .disabled(pdf.pages.isEmpty)
                }
            }
        }
    }

    private var rightPdfActionsPane: some View {
        VStack(alignment: .leading, spacing: 5) {
            if case .completed(let outPath, let summary) = pdf.phase {
                completedCard(outputPath: outPath, summary: summary, dragURL: pdf.stagedDragURL) {
                    pdf.revealOutput(outPath)
                }
            } else if case .failed(let message) = pdf.phase {
                VStack(alignment: .leading, spacing: 4) {
                    Label("处理失败", systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.red)
                    Text(message)
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.82))
                        .lineLimit(3)
                }
                .padding(8)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.red.opacity(0.12)))
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 5) {
                        // Compress bar
                        HStack(spacing: 3.5) {
                            ForEach(PdfCompressLevel.allCases) { lvl in
                                let active = pdf.compressLevel == lvl
                                Button {
                                    pdf.compressLevel = lvl
                                } label: {
                                    Text(lvl.title)
                                        .font(.system(size: 9, weight: active ? .bold : .medium))
                                        .foregroundStyle(active ? .white : .white.opacity(0.7))
                                        .padding(.horizontal, 5.5)
                                        .padding(.vertical, 3)
                                        .background(Capsule().fill(active ? Color.orange.opacity(0.45) : Color.white.opacity(0.08)))
                                }
                                .buttonStyle(.plain)
                            }
                            Spacer(minLength: 0)
                            Button {
                                pdf.runCompress()
                            } label: {
                                Text("离线压缩")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3.5)
                                    .background(Capsule().fill(Color.orange.opacity(0.6)))
                            }
                            .buttonStyle(.plain)
                            .disabled(pdf.inputURLs.isEmpty || pdf.isBusy)
                        }

                        // Action buttons grid
                        HStack(spacing: 5) {
                            pdfActionPill(title: "合并 PDF (\(pdf.inputURLs.count))", icon: "doc.on.doc.fill", tint: .blue, disabled: pdf.inputURLs.count < 2 || pdf.isBusy) {
                                pdf.runMerge()
                            }
                            pdfActionPill(title: "一键去空白页", icon: "doc.badge.minus", tint: .teal, disabled: pdf.inputURLs.isEmpty || pdf.isBusy) {
                                pdf.scanBlankPages(autoRemove: true)
                            }
                        }

                        // Watermark row
                        HStack(spacing: 4) {
                            TextField("斜向水印文案", text: $pdf.watermarkText)
                                .textFieldStyle(.plain)
                                .font(.system(size: 9.5))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.09)))
                            Button {
                                pdf.runWatermark()
                            } label: {
                                Text("加水印")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3.5)
                                    .background(Capsule().fill(Color.purple.opacity(0.5)))
                            }
                            .buttonStyle(.plain)
                            .disabled(pdf.inputURLs.isEmpty || pdf.isBusy)
                        }

                        // Decrypt known password row
                        HStack(spacing: 4) {
                            SecureField("已知 PDF 密码（用于解锁/去密码）", text: $pdf.password)
                                .textFieldStyle(.plain)
                                .font(.system(size: 9.5))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.09)))
                            Button {
                                pdf.runDecrypt()
                            } label: {
                                Text("去密码")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3.5)
                                    .background(Capsule().fill(Color.green.opacity(0.48)))
                            }
                            .buttonStyle(.plain)
                            .disabled(pdf.inputURLs.isEmpty || pdf.isBusy)
                        }

                        if !pdf.blankScanMessage.isEmpty {
                            Text(pdf.blankScanMessage)
                                .font(.system(size: 9))
                                .foregroundStyle(.teal)
                                .lineLimit(1)
                        }
                    }
                    .padding(7)
                }
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.05)))
            }
        }
    }

    private func pdfActionPill(title: String, icon: String, tint: Color, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 9.5, weight: .semibold))
                Text(title)
                    .font(.system(size: 9.5, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(.white.opacity(disabled ? 0.45 : 0.95))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4.5)
            .background(RoundedRectangle(cornerRadius: 7).fill(tint.opacity(disabled ? 0.14 : 0.36)))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }
}

// MARK: - Shared Result Card (Draggable + Finder + QuickTransfer)

@ViewBuilder
private func completedCard(outputPath: String, summary: String, dragURL: URL?, onReveal: @escaping () -> Void) -> some View {
    let url = dragURL ?? URL(fileURLWithPath: outputPath)
    VStack(alignment: .leading, spacing: 6) {
        HStack(spacing: 6) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 14))
                .foregroundStyle(.green)
            VStack(alignment: .leading, spacing: 1) {
                Text(URL(fileURLWithPath: outputPath).lastPathComponent)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(summary)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.green.opacity(0.92))
                    .lineLimit(1)
            }
            Spacer()
        }

        HStack(spacing: 6) {
            Text("按住此卡片可直接拖进微信 / 浏览器")
                .font(.system(size: 9))
                .foregroundStyle(.white.opacity(0.6))
            Spacer()
            Button(action: onReveal) {
                Label("访达定位", systemImage: "folder")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Color.white.opacity(0.14)))
            }
            .buttonStyle(.plain)
        }
    }
    .padding(9)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    .background(
        RoundedRectangle(cornerRadius: 11)
            .fill(Color.green.opacity(0.12))
            .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(Color.green.opacity(0.45), lineWidth: 0.9))
    )
    .onDrag {
        NSItemProvider(object: url as NSURL)
    }
}

// MARK: - 3. Standalone Visual PDF Page Manager Window

@MainActor
final class PdfPageManagerWindowController {
    static let shared = PdfPageManagerWindowController()
    private var window: NSWindow?

    func showWindow() {
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let host = NSHostingView(rootView: PdfPageManagerWindowContent { [weak self] in
            self?.window?.close()
            self?.window = nil
        })
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 520),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "灵屿离线 PDF 页面管理（排序 · 旋转 · 删页 · 范围拆分）"
        win.titlebarAppearsTransparent = true
        win.backgroundColor = NSColor(calibratedRed: 0.08, green: 0.09, blue: 0.11, alpha: 1.0)
        win.appearance = NSAppearance(named: .darkAqua)
        win.contentView = host
        win.center()
        win.isReleasedWhenClosed = false
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.window = win
    }
}

private struct PdfPageManagerWindowContent: View {
    @ObservedObject var pdf = PdfToolboxManager.shared
    @State private var rangeSpec: String = ""
    @State private var thumbCache: [String: NSImage] = [:]
    let onClose: () -> Void

    private func cachedThumbnail(for path: String) -> NSImage? {
        guard !path.isEmpty else { return nil }
        return thumbCache[path]
    }

    private let columns = [GridItem(.adaptive(minimum: 112, maximum: 140), spacing: 12)]

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Text(pdf.inspectInfo?.fileName ?? "PDF 页面管理")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text("共 \(pdf.pages.count) 页")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                Spacer()

                TextField("拆分范围如 1-3, 5", text: $rangeSpec)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 140)
                Button("按范围提取") {
                    pdf.extractPageRange(rangeSpec)
                    onClose()
                }
                .disabled(rangeSpec.trimmingCharacters(in: .whitespaces).isEmpty)

                Button("检测空白页") {
                    pdf.scanBlankPages(autoRemove: false)
                }

                Button("导出整理后 PDF") {
                    pdf.runApplyPages(pdf.pages)
                    onClose()
                }
                .buttonStyle(.borderedProminent)
                .disabled(pdf.pages.isEmpty)
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)

            if !pdf.blankScanMessage.isEmpty {
                HStack {
                    Text(pdf.blankScanMessage)
                        .font(.system(size: 11))
                        .foregroundStyle(.teal)
                    if !pdf.blankPageIndices.isEmpty {
                        Button("一键移除空白页") {
                            pdf.pages.removeAll { $0.isBlank }
                        }
                        .controlSize(.small)
                    }
                    Spacer()
                }
                .padding(.horizontal, 14)
            }

            ScrollView {
                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(Array(pdf.pages.enumerated()), id: \.element.id) { idx, entry in
                        VStack(spacing: 5) {
                            ZStack(alignment: .topTrailing) {
                                Group {
                                    if let nsImg = cachedThumbnail(for: entry.thumbPath) {
                                        Image(nsImage: nsImg)
                                            .resizable()
                                            .aspectRatio(contentMode: .fit)
                                            .rotationEffect(.degrees(Double(entry.rotation)))
                                            .animation(.spring(response: 0.25, dampingFraction: 0.8), value: entry.rotation)
                                    } else {
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .fill(Color.white.opacity(0.08))
                                            .overlay(Text("P\(entry.originalIndex + 1)").foregroundStyle(.gray))
                                            .task(id: entry.thumbPath) {
                                                let path = entry.thumbPath
                                                guard !path.isEmpty, thumbCache[path] == nil else { return }
                                                let loaded = await Task.detached(priority: .userInitiated) {
                                                    NSImage(contentsOfFile: path)
                                                }.value
                                                if let loaded {
                                                    thumbCache[path] = loaded
                                                }
                                            }
                                    }
                                }
                                .frame(width: 96, height: 124)
                                .background(Color.white.opacity(0.06))
                                .clipShape(RoundedRectangle(cornerRadius: 6))

                                if entry.isBlank {
                                    Text("空白")
                                        .font(.system(size: 8.5, weight: .bold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 2)
                                        .background(Capsule().fill(Color.red.opacity(0.85)))
                                        .padding(4)
                                }
                            }

                            HStack(spacing: 4) {
                                Text("#\(idx + 1)")
                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.white.opacity(0.85))
                                Spacer()
                                Button {
                                    if idx > 0 { pdf.pages.swapAt(idx, idx - 1) }
                                } label: { Image(systemName: "arrow.left").font(.system(size: 9.5)) }
                                .buttonStyle(.plain)
                                .disabled(idx == 0)

                                Button {
                                    if idx + 1 < pdf.pages.count { pdf.pages.swapAt(idx, idx + 1) }
                                } label: { Image(systemName: "arrow.right").font(.system(size: 9.5)) }
                                .buttonStyle(.plain)
                                .disabled(idx + 1 >= pdf.pages.count)

                                Button {
                                    pdf.pages[idx].rotation = (pdf.pages[idx].rotation + 90) % 360
                                } label: { Image(systemName: "rotate.right").font(.system(size: 9.5)) }
                                .buttonStyle(.plain)

                                Button {
                                    if pdf.pages.count > 1 { pdf.pages.remove(at: idx) }
                                } label: { Image(systemName: "trash").font(.system(size: 9.5)).foregroundStyle(.red.opacity(0.85)) }
                                .buttonStyle(.plain)
                            }
                            .foregroundStyle(.white.opacity(0.78))
                            .padding(.horizontal, 4)
                        }
                        .padding(7)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.06)))
                    }
                }
                .padding(14)
            }
        }
        .frame(minWidth: 640, minHeight: 460)
    }
}
