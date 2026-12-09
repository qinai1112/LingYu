//
//  ArchiveView.swift
//  boringNotch
//
//  Dual-pane archive compression & extraction sub-view mounted inside the Convert tab ("转换").
//  Also hosts ArchiveProgressBanner for closed-notch live progress & completion toast.
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ArchiveContentView: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject var manager = ArchiveManager.shared
    @State private var isDropTargeted: Bool = false

    let onDropProviders: ([NSItemProvider]) -> Bool

    var body: some View {
        HStack(spacing: 8) {
            sourceDropPane
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            rightActionPane
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onDrop(
                    of: DropInfo.lingyuAcceptedDropTypes,
                    delegate: LingYuFileDropDelegate(isTargeted: $isDropTargeted, trackConvertSubModePills: true) { providers in
                        vm.dropEvent = true
                        return onDropProviders(providers)
                    }
                )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: isDropTargeted) { _, targeted in
            vm.dropZoneTargeting = targeted
        }
        .onAppear {
            Task {
                await manager.refreshEngineStatus()
            }
        }
    }

    // MARK: - Left Pane

    private var sourceDropPane: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isDropTargeted ? Color.effectiveAccent.opacity(0.16) : Color.white.opacity(0.06))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(
                            isDropTargeted ? Color.effectiveAccent : Color.white.opacity(manager.inputPaths.isEmpty ? 0.16 : 0.12),
                            style: manager.inputPaths.isEmpty
                                ? StrokeStyle(lineWidth: isDropTargeted ? 1.8 : 1.2, dash: [5])
                                : StrokeStyle(lineWidth: isDropTargeted ? 1.8 : 1)
                        )
                )

            if manager.inputPaths.isEmpty {
                VStack(spacing: 5) {
                    Image(systemName: isDropTargeted ? "archivebox.fill" : "archivebox")
                        .font(.system(size: 20, weight: .light))
                        .foregroundStyle(isDropTargeted ? Color.effectiveAccent : .white.opacity(0.82))

                    Text(isDropTargeted ? "松手识别压缩 / 解压" : "拖入文件、文件夹或压缩包")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.9))

                    Text("ZIP · 7Z · RAR · TAR · 加密分卷 · 自动防乱码")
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
                            .frame(width: 42, height: 42)
                    } else {
                        Image(systemName: manager.hasDirectory ? "folder.fill" : "archivebox.fill")
                            .font(.system(size: 25))
                            .foregroundStyle(Color.effectiveAccent)
                            .frame(width: 42, height: 42)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text(manager.primaryDisplayName)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.95))
                            .lineLimit(2)
                            .truncationMode(.middle)

                        HStack(spacing: 5) {
                            Text(manager.primaryBadgeText)
                                .font(.system(size: 9.2, weight: .bold, design: .rounded))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Capsule().fill(Color.effectiveAccent.opacity(0.85)))

                            Text(manager.totalSizeLabel)
                                .font(.system(size: 10))
                                .foregroundStyle(.gray)

                            if manager.isEncrypted {
                                Image(systemName: "lock.fill")
                                    .font(.system(size: 9))
                                    .foregroundStyle(.orange)
                            }
                        }

                        Text(leftSubHint)
                            .font(.system(size: 9.2))
                            .foregroundStyle(manager.hasLegacyEncoding ? .cyan.opacity(0.9) : .gray.opacity(0.75))
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onTapGesture {
            if manager.inputPaths.isEmpty {
                manager.openPicker()
            }
        }
        .onDrop(
            of: DropInfo.lingyuAcceptedDropTypes,
            delegate: LingYuFileDropDelegate(isTargeted: $isDropTargeted, trackConvertSubModePills: true) { providers in
                vm.dropEvent = true
                return onDropProviders(providers)
            }
        )
    }

    private var leftSubHint: String {
        if manager.hasLegacyEncoding {
            return "检测到旧版中文 ZIP，解压时自动修乱码"
        }
        if manager.isVolumeSet {
            return "已自动归组 \(manager.volumeCount) 个分卷并定位首卷"
        }
        return "拖入新文件或文件夹可随时替换"
    }

    // MARK: - Right Pane

    private var rightActionPane: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.white.opacity(0.08))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(rightBorderColor, lineWidth: 1)
                )

            switch manager.phase {
            case .idle:
                idleGuidePane

            case .readyCompress:
                if manager.isPasswordEditorOpen {
                    compressPasswordPane
                } else {
                    readyCompressPane
                }

            case .readyExtract:
                readyExtractPane

            case .running:
                runningProgressPane

            case .completed(let result):
                completedPane(result)

            case .failed(let message, let code):
                failedPane(message: message, code: code)
            }
        }
    }

    // MARK: - Right States

    private var idleGuidePane: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("智能压缩 / 解压")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                Spacer()
                if manager.has7zz {
                    Text("7-Zip 就绪")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.green.opacity(0.92))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.green.opacity(0.15)))
                } else {
                    Button {
                        manager.install7zzOneClick()
                    } label: {
                        Text("配置 7-Zip")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.orange.opacity(0.18)))
                    }
                    .buttonStyle(.plain)
                    .help("一键安装官方 7-Zip 引擎，解锁 7z / RAR / AES-256 加密与分卷")
                }
            }

            Text("• 拖入文件/文件夹 → 干净打包 ZIP / 7Z / TAR.GZ\n• 拖入压缩包/分卷 → 自动防乱码 + 防解压炸弹\n• 支持 AES-256 加密、微信 95MB 分卷与一键快传")
                .font(.system(size: 9.8))
                .foregroundStyle(.gray.opacity(0.9))
                .lineSpacing(2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private var readyCompressPane: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("选择打包格式（点击立即压缩）")
                    .font(.system(size: 9.8, weight: .medium))
                    .foregroundStyle(.gray)
                Spacer()
                if !manager.has7zz {
                    Button {
                        manager.install7zzOneClick()
                    } label: {
                        Text("配置 7-Zip")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(Color.orange.opacity(0.18)))
                    }
                    .buttonStyle(.plain)
                }
            }

            // Row 1: Primary format buttons
            HStack(spacing: 6) {
                compressFormatButton(title: "压缩 ZIP", subtitle: manager.encryptEnabled ? "AES-256" : "通用开箱", format: "zip", accent: true)
                compressFormatButton(title: "压缩 7Z", subtitle: "极限省空间", format: "7z", accent: false)
                compressFormatButton(title: "TAR.GZ", subtitle: "开发归档", format: "tar.gz", accent: false)
            }

            // Row 2: Compact options strip (Encrypt / Split / Clean Mac Junk)
            HStack(spacing: 5) {
                Button {
                    manager.isPasswordEditorOpen = true
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: manager.encryptEnabled && !manager.compressPassword.isEmpty ? "lock.fill" : "lock.open")
                            .font(.system(size: 9))
                        Text(manager.encryptEnabled && !manager.compressPassword.isEmpty ? "已设密码" : "加密")
                            .font(.system(size: 9.8, weight: .medium))
                    }
                    .foregroundStyle(manager.encryptEnabled && !manager.compressPassword.isEmpty ? .green : .white.opacity(0.85))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3.5)
                    .background(
                        Capsule().fill(
                            manager.encryptEnabled && !manager.compressPassword.isEmpty
                                ? Color.green.opacity(0.18)
                                : Color.white.opacity(0.09)
                        )
                    )
                }
                .buttonStyle(.plain)
                .help("设置 AES-256 压缩密码")

                Menu {
                    ForEach(ArchiveSplitPreset.allCases) { preset in
                        Button {
                            manager.splitPreset = preset
                        } label: {
                            HStack {
                                Text(preset.menuTitle)
                                if manager.splitPreset == preset {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "scissors")
                            .font(.system(size: 9))
                        Text(manager.splitPreset == .none ? "分卷" : manager.splitPreset.shortTitle)
                            .font(.system(size: 9.8, weight: .medium))
                    }
                    .foregroundStyle(manager.splitPreset != .none ? .orange : .white.opacity(0.85))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3.5)
                    .background(
                        Capsule().fill(manager.splitPreset != .none ? Color.orange.opacity(0.18) : Color.white.opacity(0.09))
                    )
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("设置大文件分卷大小（微信 95MB / 邮件 25MB / 500MB / 4GB）")

                Button {
                    manager.cleanMacFiles.toggle()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: manager.cleanMacFiles ? "sparkles" : "doc")
                            .font(.system(size: 9))
                        Text("干净打包")
                            .font(.system(size: 9.8, weight: .medium))
                    }
                    .foregroundStyle(manager.cleanMacFiles ? .cyan : .gray)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3.5)
                    .background(
                        Capsule().fill(manager.cleanMacFiles ? Color.cyan.opacity(0.16) : Color.white.opacity(0.07))
                    )
                }
                .buttonStyle(.plain)
                .help("自动剔除 .DS_Store / __MACOSX / ._* 等隐藏文件，发给 Windows 更干净")

                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 8)
    }

    private func compressFormatButton(title: String, subtitle: String, format: String, accent: Bool) -> some View {
        Button {
            manager.startCompress(format: format)
        } label: {
            VStack(spacing: 1.5) {
                Text(title)
                    .font(.system(size: 11.2, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 8.5))
                    .foregroundStyle(accent ? .white.opacity(0.85) : .gray)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6.5)
            .padding(.horizontal, 4)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(accent ? Color.effectiveAccent.opacity(0.8) : Color.white.opacity(0.1))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(accent ? Color.white.opacity(0.28) : Color.white.opacity(0.13), lineWidth: 0.7)
                    )
            )
        }
        .buttonStyle(.plain)
    }

    private var compressPasswordPane: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color.effectiveAccent)
                Text("设置 AES-256 加密密码")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer()
                Button {
                    manager.showPasswordText.toggle()
                } label: {
                    Image(systemName: manager.showPasswordText ? "eye.slash" : "eye")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.gray)
                }
                .buttonStyle(.plain)
            }

            FocusableArchivePasswordField(
                text: $manager.compressPassword,
                placeholder: "输入密码（留空则取消加密）",
                isSecure: !manager.showPasswordText,
                onFocusChange: { focused in
                    if manager.wantsKeyboardFocus != focused {
                        manager.wantsKeyboardFocus = focused
                    }
                },
                onSubmit: {
                    manager.encryptEnabled = !manager.compressPassword.isEmpty
                    manager.isPasswordEditorOpen = false
                    manager.releaseKeyboardFocus()
                },
                onEscape: {
                    manager.isPasswordEditorOpen = false
                    manager.releaseKeyboardFocus()
                }
            )
            .frame(height: 24)

            HStack(spacing: 6) {
                Button {
                    manager.encryptFileNames.toggle()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: manager.encryptFileNames ? "checkmark.square.fill" : "square")
                            .font(.system(size: 10))
                            .foregroundStyle(manager.encryptFileNames ? Color.effectiveAccent : .gray)
                        Text("7z 隐藏文件名")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.white.opacity(0.85))
                    }
                }
                .buttonStyle(.plain)

                Spacer()

                Button {
                    manager.compressPassword = ""
                    manager.encryptEnabled = false
                    manager.isPasswordEditorOpen = false
                    manager.releaseKeyboardFocus()
                } label: {
                    Text("取消加密")
                        .font(.system(size: 10))
                        .foregroundStyle(.gray)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.white.opacity(0.08)))
                }
                .buttonStyle(.plain)

                Button {
                    manager.encryptEnabled = !manager.compressPassword.isEmpty
                    manager.isPasswordEditorOpen = false
                    manager.releaseKeyboardFocus()
                } label: {
                    Text("确定")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.effectiveAccent))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private var readyExtractPane: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Text(manager.isEncrypted ? "受密码保护的压缩包" : "已就绪 · 自动防炸弹/防乱码")
                    .font(.system(size: 10.2, weight: .medium))
                    .foregroundStyle(manager.isEncrypted ? .orange : .white.opacity(0.85))
                    .lineLimit(1)
                Spacer()
                if manager.requires7zz && !manager.has7zz {
                    Button {
                        manager.install7zzOneClick()
                    } label: {
                        Text("一键配置 7-Zip")
                            .font(.system(size: 9.2, weight: .semibold))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.orange.opacity(0.2)))
                    }
                    .buttonStyle(.plain)
                } else if !manager.isEncrypted {
                    Button {
                        manager.isPasswordEditorOpen.toggle()
                        if !manager.isPasswordEditorOpen {
                            manager.releaseKeyboardFocus()
                        }
                    } label: {
                        HStack(spacing: 2.5) {
                            Image(systemName: "key")
                                .font(.system(size: 8.5))
                            Text("密码")
                                .font(.system(size: 9.2))
                        }
                        .foregroundStyle(.gray)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.white.opacity(0.08)))
                    }
                    .buttonStyle(.plain)
                }
            }

            if manager.isEncrypted || manager.isPasswordEditorOpen {
                HStack(spacing: 5) {
                    FocusableArchivePasswordField(
                        text: $manager.extractPassword,
                        placeholder: "输入解压密码，回车立即解压",
                        isSecure: !manager.showPasswordText,
                        onFocusChange: { focused in
                            if manager.wantsKeyboardFocus != focused {
                                manager.wantsKeyboardFocus = focused
                            }
                        },
                        onSubmit: {
                            manager.startExtract(toDesktop: false)
                        },
                        onEscape: {
                            manager.releaseKeyboardFocus()
                        }
                    )
                    .frame(height: 24)

                    Button {
                        manager.showPasswordText.toggle()
                    } label: {
                        Image(systemName: manager.showPasswordText ? "eye.slash" : "eye")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.gray)
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(.plain)
                }
            } else {
                Text("单根目录直出不套娃，散装文件自动建同名文件夹，绝不覆盖已有内容")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.gray.opacity(0.85))
                    .lineLimit(2)
            }

            HStack(spacing: 5) {
                Button {
                    manager.startExtract(toDesktop: false)
                } label: {
                    HStack(spacing: 3.5) {
                        Image(systemName: manager.isEncrypted ? "lock.open.fill" : "arrow.up.bin.fill")
                            .font(.system(size: 9.5))
                        Text(manager.isEncrypted ? "解锁解压" : "智能解压")
                            .font(.system(size: 10.6, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(Color.effectiveAccent))
                }
                .buttonStyle(.plain)

                Button {
                    manager.openPreviewWindow()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "list.bullet.indent")
                            .font(.system(size: 9.5))
                        Text("预览包内")
                            .font(.system(size: 10.2, weight: .medium))
                    }
                    .foregroundStyle(.white.opacity(0.92))
                    .padding(.horizontal, 8.5)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(Color.white.opacity(0.12)))
                }
                .buttonStyle(.plain)
                .help("在独立浮窗浏览包内目录、搜索文件、勾选提取或直接拖出单个文件")

                Button {
                    manager.startExtract(toDesktop: true)
                } label: {
                    Text("到桌面")
                        .font(.system(size: 10.2, weight: .medium))
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(.horizontal, 8.5)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(Color.white.opacity(0.09)))
                }
                .buttonStyle(.plain)
                .help("智能解压并保存到桌面")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private var runningProgressPane: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(manager.activeActionTitle.isEmpty ? "正在处理" : manager.activeActionTitle)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer()
                Text("\(Int(round(manager.progress * 100)))%")
                    .font(.system(size: 18, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(Color.effectiveAccent)
            }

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
                }
            }
            .frame(height: 8)

            Text(manager.stageText.isEmpty ? "正在处理中…" : manager.stageText)
                .font(.system(size: 10.2))
                .foregroundStyle(.gray)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private func completedPane(_ result: ArchiveCompletionResult) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.green)
                Text(result.isExtract ? "解压完成" : "压缩完成")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer()
                Text(result.detailLabel)
                    .font(.system(size: 9.8))
                    .foregroundStyle(.gray)
                    .lineLimit(1)
            }

            Text(result.primaryName)
                .font(.system(size: 10.8))
                .foregroundStyle(.white.opacity(0.9))
                .lineLimit(1)
                .truncationMode(.middle)

            HStack(spacing: 5) {
                Button {
                    manager.revealOutputInFinder(result.outputPath)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "folder")
                            .font(.system(size: 9.5))
                        Text("查看")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Color.effectiveAccent))
                }
                .buttonStyle(.plain)

                Button {
                    manager.openOutputFile(result.outputPath)
                } label: {
                    Text("打开")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(Color.white.opacity(0.12)))
                }
                .buttonStyle(.plain)

                if !result.isExtract {
                    Button {
                        manager.sendResultToQuickTransfer(result)
                    } label: {
                        HStack(spacing: 2.5) {
                            Image(systemName: "bolt.fill")
                                .font(.system(size: 8.5))
                            Text("快传")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(.cyan)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(Color.cyan.opacity(0.18)))
                    }
                    .buttonStyle(.plain)
                    .help("一键通过局域网快传发送压缩包（含全部分卷）")
                }

                // Direct drag-out pill (uses sandbox-safe hardlinked staging URL)
                HStack(spacing: 2.5) {
                    Image(systemName: "hand.draw")
                        .font(.system(size: 9))
                    Text("拖走")
                        .font(.system(size: 10, weight: .medium))
                }
                .foregroundStyle(.white.opacity(0.9))
                .padding(.horizontal, 7.5)
                .padding(.vertical, 4)
                .background(
                    Capsule()
                        .fill(Color.white.opacity(0.1))
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.2), lineWidth: 0.6))
                )
                .onDrag {
                    manager.dragItemProvider(for: result)
                }
                .help("按住直接拖进微信、浏览器或任意文件夹")

                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private func failedPane(message: String, code: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: code == "needsPassword" ? "lock.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.orange)
                Text(code == "needsPassword" ? "需要密码" : "操作未完成")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white)
            }

            Text(message)
                .font(.system(size: 10))
                .foregroundStyle(.orange.opacity(0.95))
                .lineLimit(2)

            if code == "needsPassword" {
                HStack(spacing: 5) {
                    FocusableArchivePasswordField(
                        text: $manager.extractPassword,
                        placeholder: "输入密码后回车重试",
                        isSecure: !manager.showPasswordText,
                        onFocusChange: { focused in
                            if manager.wantsKeyboardFocus != focused {
                                manager.wantsKeyboardFocus = focused
                            }
                        },
                        onSubmit: {
                            manager.startExtract(toDesktop: false)
                        },
                        onEscape: {
                            manager.releaseKeyboardFocus()
                        }
                    )
                    .frame(height: 23)

                    Button {
                        manager.startExtract(toDesktop: false)
                    } label: {
                        Text("解压")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(Color.effectiveAccent))
                    }
                    .buttonStyle(.plain)
                }
            } else {
                HStack(spacing: 6) {
                    if code == "needs7zz" && !manager.has7zz {
                        Button {
                            manager.install7zzOneClick()
                        } label: {
                            Text("一键配置 7-Zip")
                                .font(.system(size: 10.2, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(Capsule().fill(Color.effectiveAccent))
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        manager.returnToReadyState()
                    } label: {
                        Text("返回重选")
                            .font(.system(size: 10.2, weight: .medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(Color.white.opacity(0.14)))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private var rightBorderColor: Color {
        switch manager.phase {
        case .running: return Color.effectiveAccent.opacity(0.6)
        case .completed: return Color.green.opacity(0.6)
        case .failed: return Color.orange.opacity(0.55)
        default: return Color.white.opacity(0.12)
        }
    }
}

// MARK: - Closed-Notch Live Archive Progress & Done Banner

struct ArchiveProgressBanner: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject var manager = ArchiveManager.shared

    private var pillHeight: CGFloat {
        max(vm.effectiveClosedNotchHeight, 32)
    }

    var body: some View {
        HStack(spacing: 8) {
            if manager.isBusy {
                HStack(spacing: 4) {
                    Image(systemName: "archivebox.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color.effectiveAccent)
                    Text(manager.activeActionTitle.isEmpty ? "归档中" : manager.activeActionTitle)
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
                .frame(width: 92, height: 5.5)

                Text("\(Int(round(manager.progress * 100)))%")
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .frame(width: 34, alignment: .trailing)
            } else if let done = manager.closedDoneBanner {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.green)
                Text(done)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: pillHeight, alignment: .center)
    }
}

// MARK: - Focusable Password Field for Non-Activating Notch Window

struct FocusableArchivePasswordField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let isSecure: Bool
    let onFocusChange: (Bool) -> Void
    let onSubmit: () -> Void
    let onEscape: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        container.wantsLayer = true
        container.layer?.cornerRadius = 7
        container.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.35).cgColor
        container.layer?.borderWidth = 0.7
        container.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        context.coordinator.installField(in: container, secure: isSecure)
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.parent = self
        if context.coordinator.currentIsSecure != isSecure {
            context.coordinator.installField(in: nsView, secure: isSecure)
        }
        if let field = context.coordinator.activeField {
            if field.stringValue != text {
                field.stringValue = text
            }
            field.placeholderString = placeholder
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: FocusableArchivePasswordField
        var currentIsSecure: Bool = true
        weak var activeField: NSTextField?

        init(_ parent: FocusableArchivePasswordField) {
            self.parent = parent
        }

        func installField(in container: NSView, secure: Bool) {
            container.subviews.forEach { $0.removeFromSuperview() }
            currentIsSecure = secure

            let field: NSTextField
            if secure {
                let sf = ClickFocusSecureTextField()
                sf.onFocusRequest = { [weak self] in self?.parent.onFocusChange(true) }
                field = sf
            } else {
                let tf = ClickFocusTextField()
                tf.onFocusRequest = { [weak self] in self?.parent.onFocusChange(true) }
                field = tf
            }

            field.isBordered = false
            field.isBezeled = false
            field.drawsBackground = false
            field.focusRingType = .none
            field.font = NSFont.systemFont(ofSize: 11)
            field.textColor = .white
            field.placeholderString = parent.placeholder
            field.stringValue = parent.text
            field.delegate = self
            field.translatesAutoresizingMaskIntoConstraints = false

            container.addSubview(field)
            NSLayoutConstraint.activate([
                field.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 7),
                field.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -7),
                field.centerYAnchor.constraint(equalTo: container.centerYAnchor)
            ])
            activeField = field
        }

        func controlTextDidBeginEditing(_ obj: Notification) {
            parent.onFocusChange(true)
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            parent.onFocusChange(false)
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let tf = obj.object as? NSTextField else { return }
            if parent.text != tf.stringValue {
                parent.text = tf.stringValue
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                parent.onSubmit()
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                control.window?.makeFirstResponder(nil)
                parent.onEscape()
                return true
            }
            return false
        }
    }

    final class ClickFocusTextField: NSTextField {
        var onFocusRequest: (() -> Void)?
        override func mouseDown(with event: NSEvent) {
            onFocusRequest?()
            NSApp.activate(ignoringOtherApps: true)
            window?.makeKey()
            window?.makeFirstResponder(self)
            super.mouseDown(with: event)
        }
    }

    final class ClickFocusSecureTextField: NSSecureTextField {
        var onFocusRequest: (() -> Void)?
        override func mouseDown(with event: NSEvent) {
            onFocusRequest?()
            NSApp.activate(ignoringOtherApps: true)
            window?.makeKey()
            window?.makeFirstResponder(self)
            super.mouseDown(with: event)
        }
    }
}
