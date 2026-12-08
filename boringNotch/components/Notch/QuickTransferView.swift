//
//  QuickTransferView.swift
//  boringNotch
//
//  Eighth notch tab ("快传"): zero-install LAN cross-device file & text transfer.
//  Left pane: server ON/OFF toggle, scannable QR code (click to enlarge), Mac -> Phone drop zone,
//             and optional inline text composer.
//  Right pane: live upload/download progress bar + scrollable bidirectional history list.
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct QuickTransferView: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject var manager = QuickTransferManager.shared

    @State private var isDropTargeted: Bool = false
    @State private var copiedItemId: String? = nil

    var body: some View {
        VStack(spacing: 6) {
            topBar

            HStack(spacing: 8) {
                leftControlPane
                    .frame(width: 248)
                    .frame(maxHeight: .infinity)

                rightHistoryPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(.horizontal, 4)
        .padding(.top, 2)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onDrop(of: [.fileURL, .url, .utf8PlainText, .plainText, .image, .item, .data], isTargeted: $isDropTargeted) { providers in
            vm.dropEvent = true
            return manager.handleDroppedProviders(providers)
        }
        .onAppear {
            manager.probePeers()
        }
        .onDisappear {
            manager.releaseKeyboardFocus()
        }
    }

    // MARK: - Top Bar

    private var topBar: some View {
        HStack(spacing: 6) {
            // Server ON/OFF master switch button
            Button {
                manager.toggleServer()
            } label: {
                HStack(spacing: 5) {
                    Circle()
                        .fill(manager.isRunning ? Color.green : Color.gray.opacity(0.65))
                        .frame(width: 6.5, height: 6.5)
                        .shadow(color: manager.isRunning ? .green.opacity(0.75) : .clear, radius: 3)

                    Text(manager.isBusyToggling ? "处理中…" : (manager.isRunning ? "已开启" : "开启快传"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(manager.isRunning ? .white : .white.opacity(0.95))

                    if manager.isRunning && !manager.isBusyToggling {
                        Text("关闭")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.85))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.black.opacity(0.32)))
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    Capsule()
                        .fill(manager.isRunning ? Color.green.opacity(0.24) : Color.effectiveAccent.opacity(0.65))
                        .overlay(
                            Capsule().strokeBorder(
                                manager.isRunning ? Color.green.opacity(0.55) : Color.white.opacity(0.18),
                                lineWidth: 0.7
                            )
                        )
                )
            }
            .buttonStyle(.plain)
            .disabled(manager.isBusyToggling)
            .help(manager.isRunning ? "点击关闭局域网快传服务器（关闭后零资源占用）" : "点击开启局域网快传服务器")

            if let banner = manager.statusBanner {
                Text(banner)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(manager.statusIsError ? .orange : .green.opacity(0.95))
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else if manager.isRunning && !manager.serverURL.isEmpty {
                Button {
                    manager.copyServerURL()
                } label: {
                    HStack(spacing: 4) {
                        Text(manager.serverURL.replacingOccurrences(of: "http://", with: ""))
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.86))
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 9))
                            .foregroundStyle(.gray)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(Capsule().fill(Color.white.opacity(0.09)))
                }
                .buttonStyle(.plain)
                .help("点击复制局域网网址，手机或其他电脑浏览器打开即可免装互传")
            } else {
                Text("默认关闭 · 零资源占用")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.gray.opacity(0.85))
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            // Quick actions on right
            Button {
                manager.sendClipboardText()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "doc.on.clipboard")
                        .font(.system(size: 9.5))
                    Text("发剪贴板")
                        .font(.system(size: 10.5, weight: .medium))
                }
                .foregroundStyle(.white.opacity(0.88))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.white.opacity(0.09)))
            }
            .buttonStyle(.plain)
            .help("把当前剪贴板文字/链接一键发给附近设备或快传网页")

            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    manager.isComposingText.toggle()
                    if !manager.isComposingText {
                        manager.releaseKeyboardFocus()
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: manager.isComposingText ? "qrcode" : "text.bubble")
                        .font(.system(size: 9.5))
                    Text(manager.isComposingText ? "二维码" : "发文字")
                        .font(.system(size: 10.5, weight: .medium))
                }
                .foregroundStyle(manager.isComposingText ? Color.effectiveAccent : .white.opacity(0.88))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    Capsule().fill(manager.isComposingText ? Color.effectiveAccent.opacity(0.2) : Color.white.opacity(0.09))
                )
            }
            .buttonStyle(.plain)
            .help(manager.isComposingText ? "返回扫码与拖放视图" : "手动输入文字或链接发给附近设备 / 网页")

            Button {
                manager.openSaveDirectory()
            } label: {
                Image(systemName: "folder")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(Color.white.opacity(0.09)))
            }
            .buttonStyle(.plain)
            .help("打开接收目录（下载/灵屿快传）")

            if !manager.items.isEmpty {
                Button {
                    manager.clearItems()
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.gray)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Color.white.opacity(0.07)))
                }
                .buttonStyle(.plain)
                .help("清空列表记录（不删除磁盘文件）")
            }
        }
        .frame(height: 22)
    }

    // MARK: - Left Pane: QR / Drop / Composer

    private var leftControlPane: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isDropTargeted ? Color.effectiveAccent.opacity(0.16) : Color.white.opacity(0.06))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(
                            isDropTargeted ? Color.effectiveAccent : Color.white.opacity(0.12),
                            style: isDropTargeted ? StrokeStyle(lineWidth: 1.8) : StrokeStyle(lineWidth: 1)
                        )
                )

            if manager.isComposingText {
                inlineTextComposer
            } else if !manager.isRunning {
                serverOffPlaceholder
            } else {
                activeQRAndDropPane
            }
        }
    }

    private var serverOffPlaceholder: some View {
        VStack(spacing: 6) {
            Image(systemName: isDropTargeted ? "arrow.down.doc.fill" : "wifi")
                .font(.system(size: 20, weight: .light))
                .foregroundStyle(isDropTargeted ? Color.effectiveAccent : .white.opacity(0.75))

            Text(isDropTargeted ? "松手自动开启并跨设备传输" : "局域网跨设备快传")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white.opacity(0.92))

            Text("Mac ↔ Windows 免扫码直传 · 手机扫码互传")
                .font(.system(size: 10))
                .foregroundStyle(.gray)
                .lineLimit(1)

            HStack(spacing: 6) {
                Button {
                    manager.startServer()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "power")
                            .font(.system(size: 10, weight: .semibold))
                        Text("开启服务")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Color.effectiveAccent))
                }
                .buttonStyle(.plain)

                Button {
                    manager.openFilePicker()
                } label: {
                    Text("选文件快传")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.88))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(Color.white.opacity(0.1)))
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 2)
        }
        .padding(8)
    }

    private var activeQRAndDropPane: some View {
        VStack(spacing: 5) {
            if !manager.peers.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 4) {
                        ForEach(manager.peers) { peer in
                            Button {
                                manager.openFilePicker(for: peer)
                            } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: "bolt.fill")
                                        .font(.system(size: 8.5, weight: .bold))
                                    Text("直传 \(peer.deviceName)")
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .lineLimit(1)
                                    Text(peer.platformBadge)
                                        .font(.system(size: 8, weight: .bold))
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 0.5)
                                        .background(Capsule().fill(Color.black.opacity(0.28)))
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2.5)
                                .background(
                                    Capsule()
                                        .fill(Color.cyan.opacity(0.26))
                                        .overlay(Capsule().strokeBorder(Color.cyan.opacity(0.55), lineWidth: 0.7))
                                )
                            }
                            .buttonStyle(.plain)
                            .help("点击选文件（或直接拖文件到此按钮）免扫码直传给 \(peer.deviceName)")
                            .onDrop(of: [.fileURL, .image, .item, .data], isTargeted: nil) { providers in
                                vm.dropEvent = true
                                return manager.handleDroppedProviders(providers, forPeer: peer)
                            }
                        }
                    }
                }
                .scrollIndicators(.never)
                .frame(height: 20)
            }

            HStack(spacing: 8) {
                // Left sub-column: crisp QR code (tap to pop up large floating QR)
                VStack(spacing: 2) {
                    if let qr = manager.qrImage {
                        let qrDim: CGFloat = manager.peers.isEmpty ? 82 : 66
                        Button {
                            manager.showLargeQRPopup()
                        } label: {
                            Image(nsImage: qr)
                                .interpolation(.none)
                                .resizable()
                                .aspectRatio(1, contentMode: .fit)
                                .frame(width: qrDim, height: qrDim)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.7)
                                )
                        }
                        .buttonStyle(.plain)
                        .help("点击弹出放大二维码，方便远距离扫码")
                    } else {
                        ProgressView()
                            .controlSize(.small)
                            .frame(width: 66, height: 66)
                    }

                    Text("点码放大 · 扫码连")
                        .font(.system(size: 8.5))
                        .foregroundStyle(.gray)
                        .lineLimit(1)
                }

                // Right sub-column: Mac -> Phone / Peer drop zone + file picker
                VStack(spacing: 4) {
                    Image(systemName: isDropTargeted ? "arrow.down.doc.fill" : "square.and.arrow.up")
                        .font(.system(size: manager.peers.isEmpty ? 16 : 13, weight: .medium))
                        .foregroundStyle(isDropTargeted ? Color.effectiveAccent : .white.opacity(0.85))

                    Text(isDropTargeted
                         ? (manager.peers.first.map { "松手直传 \($0.deviceName)" } ?? "松手跨设备共享")
                         : (manager.peers.first.map { "拖文件直传 \($0.deviceName)" } ?? "拖文件跨设备共享"))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(1)

                    if manager.peers.isEmpty {
                        Text("电脑自动直传 · 手机扫码可下")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.gray)
                            .lineLimit(1)
                    }

                    HStack(spacing: 4) {
                        Button {
                            manager.openFilePicker()
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "plus.circle.fill")
                                    .font(.system(size: 9.5))
                                Text("选文件")
                                    .font(.system(size: 9.5, weight: .semibold))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.effectiveAccent.opacity(0.85)))
                        }
                        .buttonStyle(.plain)

                        Button {
                            manager.probePeers()
                        } label: {
                            Image(systemName: "antenna.radiowaves.left.and.right")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(.cyan)
                                .frame(width: 22, height: 20)
                                .background(Capsule().fill(Color.cyan.opacity(0.16)))
                        }
                        .buttonStyle(.plain)
                        .help("扫描局域网内在线的 Windows / Mac 灵动岛")
                    }
                    .padding(.top, 1)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(isDropTargeted ? Color.effectiveAccent.opacity(0.16) : Color.white.opacity(0.04))
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(
                                    isDropTargeted ? Color.effectiveAccent : Color.white.opacity(0.14),
                                    style: StrokeStyle(lineWidth: 1, dash: [4])
                                )
                        )
                )
                .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                .onTapGesture {
                    manager.openFilePicker()
                }
            }
        }
        .padding(7)
    }

    private var inlineTextComposer: some View {
        VStack(spacing: 5) {
            ZStack(alignment: .topLeading) {
                FocusableTransferTextView(
                    text: $manager.draftText,
                    onFocusChange: { focused in
                        if manager.wantsKeyboardFocus != focused {
                            manager.wantsKeyboardFocus = focused
                        }
                    },
                    onSubmit: {
                        manager.sendDraftText()
                    },
                    onEscape: {
                        manager.isComposingText = false
                        manager.releaseKeyboardFocus()
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if manager.draftText.isEmpty {
                    Text("输入文字或链接（⌘↵ 发给附近设备 / 网页）")
                        .font(.system(size: 11))
                        .foregroundStyle(.gray.opacity(0.7))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 5)
                        .allowsHitTesting(false)
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.black.opacity(0.32))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.7)
                    )
            )

            HStack(spacing: 6) {
                Button {
                    manager.isComposingText = false
                    manager.releaseKeyboardFocus()
                } label: {
                    Text("取消")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.gray)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.white.opacity(0.07)))
                }
                .buttonStyle(.plain)

                Spacer()

                Button {
                    manager.sendDraftText()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "paperplane.fill")
                            .font(.system(size: 9))
                        Text("立即发送")
                            .font(.system(size: 10.5, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3.5)
                    .background(Capsule().fill(Color.effectiveAccent))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(7)
    }

    // MARK: - Right Pane: Live Progress + Transfer History

    private var rightHistoryPane: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.white.opacity(0.07))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(
                            manager.activeTransfer != nil ? Color.effectiveAccent.opacity(0.55) : Color.white.opacity(0.11),
                            lineWidth: 1
                        )
                )

            VStack(spacing: 6) {
                if let active = manager.activeTransfer {
                    activeTransferCard(active)
                }

                if manager.items.isEmpty {
                    emptyHistoryGuide
                } else {
                    ScrollView {
                        LazyVStack(spacing: 5) {
                            ForEach(manager.items) { item in
                                historyRow(item)
                            }
                        }
                        .padding(.vertical, 1)
                    }
                    .scrollIndicators(.never)
                }
            }
            .padding(7)
        }
    }

    private func activeTransferCard(_ transfer: QuickTransferProgress) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: transfer.isPhoneToMac ? "arrow.down.circle.fill" : "arrow.up.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(transfer.isPhoneToMac ? .green : Color.effectiveAccent)

                Text(transfer.isPhoneToMac ? "快传接收" : "快传发送")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(transfer.isPhoneToMac ? .green : Color.effectiveAccent)

                Text(transfer.fileName)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer()

                Text(transfer.percentageText)
                    .font(.system(size: 11.5, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white)

                if !transfer.isPhoneToMac {
                    Button {
                        manager.cancelActiveTransfer()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.72))
                    }
                    .buttonStyle(.plain)
                    .help("取消当前传输")
                }
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.14))
                    Capsule()
                        .fill(transfer.isPhoneToMac ? Color.green : Color.effectiveAccent)
                        .frame(width: max(6, geo.size.width * CGFloat(transfer.progress)))
                }
            }
            .frame(height: 5.5)

            Text(transfer.sizeSummary)
                .font(.system(size: 9.5))
                .foregroundStyle(.gray)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.black.opacity(0.32))
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder((transfer.isPhoneToMac ? Color.green : Color.effectiveAccent).opacity(0.4), lineWidth: 0.7)
                )
        )
    }

    private var emptyHistoryGuide: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("收发记录将实时显示在这里")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.85))
            Text("• Mac ↔ Windows 均开启快传后自动发现，拖入文件即免扫码直传\n• 手机或其他设备扫码打开网页，即可免装互传原图/视频/文字\n• 收到的文件自动归档到「下载/灵屿快传」，右上角小文件夹直达")
                .font(.system(size: 10))
                .foregroundStyle(.gray.opacity(0.85))
                .lineSpacing(2.5)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .padding(.horizontal, 6)
    }

    @ViewBuilder
    private func historyRow(_ item: QuickTransferItem) -> some View {
        let rowContent = HStack(spacing: 7) {
            // Left icon
            Group {
                if item.isFile, let icon = manager.iconForFile(at: item.filePath) {
                    Image(nsImage: icon)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 24, height: 24)
                } else {
                    Image(systemName: iconName(for: item))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(badgeColor(for: item))
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(badgeColor(for: item).opacity(0.16)))
                }
            }

            // Middle content
            VStack(alignment: .leading, spacing: 2) {
                Text(item.isFile ? item.title : (item.text ?? item.title))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.93))
                    .lineLimit(1)
                    .truncationMode(item.isFile ? .middle : .tail)

                HStack(spacing: 5) {
                    Text(badgeLabel(for: item))
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(badgeColor(for: item))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(badgeColor(for: item).opacity(0.16)))

                    if item.isFile {
                        Text(item.formattedSize)
                            .font(.system(size: 9.5))
                            .foregroundStyle(.gray)
                    }

                    Text(item.formattedTime)
                        .font(.system(size: 9.5))
                        .foregroundStyle(.gray.opacity(0.75))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            // Right quick action buttons
            HStack(spacing: 4) {
                if item.isFile, let path = item.filePath {
                    Button {
                        manager.revealInFinder(path)
                    } label: {
                        Image(systemName: "folder")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.white.opacity(0.88))
                            .frame(width: 22, height: 22)
                            .background(Circle().fill(Color.white.opacity(0.1)))
                    }
                    .buttonStyle(.plain)
                    .help("在访达中显示")

                    Button {
                        manager.openFile(path)
                    } label: {
                        Image(systemName: "arrow.up.right.square")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.white.opacity(0.88))
                            .frame(width: 22, height: 22)
                            .background(Circle().fill(Color.white.opacity(0.1)))
                    }
                    .buttonStyle(.plain)
                    .help("打开文件")
                } else if let text = item.text {
                    Button {
                        manager.copyText(text)
                        flashCopied(item.id)
                    } label: {
                        Image(systemName: copiedItemId == item.id ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(copiedItemId == item.id ? .green : .white.opacity(0.88))
                            .frame(width: 22, height: 22)
                            .background(Circle().fill(Color.white.opacity(0.1)))
                    }
                    .buttonStyle(.plain)
                    .help("复制文字")

                    if let url = item.detectedURL {
                        Button {
                            manager.openURL(url)
                        } label: {
                            Image(systemName: "safari")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(Color.effectiveAccent)
                                .frame(width: 22, height: 22)
                                .background(Circle().fill(Color.effectiveAccent.opacity(0.16)))
                        }
                        .buttonStyle(.plain)
                        .help("在浏览器打开链接")
                    } else {
                        Button {
                            manager.sendTextToTranslation(text)
                        } label: {
                            Image(systemName: "globe")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.white.opacity(0.85))
                                .frame(width: 22, height: 22)
                                .background(Circle().fill(Color.white.opacity(0.1)))
                        }
                        .buttonStyle(.plain)
                        .help("发送到翻译")
                    }
                }

                Button {
                    manager.removeItem(item.id)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.gray)
                        .frame(width: 20, height: 20)
                        .background(Circle().fill(Color.white.opacity(0.06)))
                }
                .buttonStyle(.plain)
                .help(item.kind == "sharedFile" ? "取消分享（不删原文件）" : "从列表移除（不删磁盘文件）")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.white.opacity(0.06))
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.6)
                )
        )

        if item.isFile, let path = item.filePath, !path.isEmpty {
            rowContent
                .onDrag {
                    NSItemProvider(object: URL(fileURLWithPath: path) as NSURL)
                }
        } else {
            rowContent
        }
    }

    private func iconName(for item: QuickTransferItem) -> String {
        switch item.kind {
        case "receivedFile": return "arrow.down.doc.fill"
        case "sharedFile": return "arrow.up.doc.fill"
        case "receivedText": return item.detectedURL != nil ? "link" : "text.bubble.fill"
        default: return item.detectedURL != nil ? "link" : "paperplane.fill"
        }
    }

    private func badgeLabel(for item: QuickTransferItem) -> String {
        switch item.kind {
        case "receivedFile":
            if let sender = item.senderName, !sender.isEmpty { return "来自 \(sender)" }
            return "网页发来"
        case "sharedFile":
            return item.title.contains(" → ") ? "已直传" : "跨设备可下"
        case "receivedText":
            if let sender = item.senderName, !sender.isEmpty { return "来自 \(sender)" }
            return "收到文字"
        default:
            return item.title.contains(" → ") ? "已直传" : "已发文字"
        }
    }

    private func badgeColor(for item: QuickTransferItem) -> Color {
        switch item.kind {
        case "receivedFile": return .green
        case "sharedFile": return Color.effectiveAccent
        case "receivedText": return .purple
        default: return .cyan
        }
    }

    private func flashCopied(_ id: String) {
        copiedItemId = id
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(900))
            if copiedItemId == id {
                copiedItemId = nil
            }
        }
    }
}

// MARK: - Closed-Notch Live Transfer Progress / Arrival Pill

struct QuickTransferProgressBanner: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject var manager = QuickTransferManager.shared

    private var pillHeight: CGFloat {
        max(vm.effectiveClosedNotchHeight, 32)
    }

    var body: some View {
        HStack(spacing: 8) {
            if let active = manager.activeTransfer {
                HStack(spacing: 4) {
                    Image(systemName: active.isPhoneToMac ? "arrow.down.circle.fill" : "arrow.up.circle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(active.isPhoneToMac ? .green : Color.effectiveAccent)
                    Text(active.isPhoneToMac ? "快传接收" : "快传发送")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }

                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.16))
                        Capsule()
                            .fill(active.isPhoneToMac ? Color.green : Color.effectiveAccent)
                            .frame(width: max(6, geo.size.width * CGFloat(active.progress)))
                    }
                }
                .frame(width: 92, height: 5.5)

                Text(active.percentageText)
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .frame(width: 34, alignment: .trailing)
            } else if let toast = manager.closedNotchToast {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.green)
                Text(toast)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 210, alignment: .leading)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: pillHeight, alignment: .center)
    }
}

// MARK: - Focusable NSTextView for Inline Mac -> Phone Text Input

private struct FocusableTransferTextView: NSViewRepresentable {
    @Binding var text: String
    let onFocusChange: (Bool) -> Void
    let onSubmit: () -> Void
    let onEscape: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        let textView = TransferInputTextView()
        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.textColor = .white
        textView.insertionPointColor = .white
        textView.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        textView.textContainerInset = NSSize(width: 4, height: 4)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.string = text

        textView.onRequestFocus = { onFocusChange(true) }
        textView.onLoseFocus = { onFocusChange(false) }
        textView.onCommandReturn = { onSubmit() }
        textView.onEscapePressed = { onEscape() }

        scrollView.documentView = textView

        DispatchQueue.main.async {
            if let window = textView.window {
                onFocusChange(true)
                window.makeKey()
                window.makeFirstResponder(textView)
            }
        }

        return scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        guard let textView = nsView.documentView as? TransferInputTextView else { return }
        if !textView.hasMarkedText() && textView.string != text {
            textView.string = text
        }
        textView.onRequestFocus = { onFocusChange(true) }
        textView.onLoseFocus = { onFocusChange(false) }
        textView.onCommandReturn = { onSubmit() }
        textView.onEscapePressed = { onEscape() }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: FocusableTransferTextView

        init(_ parent: FocusableTransferTextView) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView else { return }
            if tv.hasMarkedText() { return }
            let value = tv.string
            if parent.text != value {
                parent.text = value
            }
        }
    }

    final class TransferInputTextView: NSTextView {
        var onRequestFocus: (() -> Void)?
        var onLoseFocus: (() -> Void)?
        var onCommandReturn: (() -> Void)?
        var onEscapePressed: (() -> Void)?

        override var acceptsFirstResponder: Bool { true }

        override func mouseDown(with event: NSEvent) {
            onRequestFocus?()
            if let window = self.window {
                window.makeKey()
                window.makeFirstResponder(self)
            }
            super.mouseDown(with: event)
        }

        override func becomeFirstResponder() -> Bool {
            onRequestFocus?()
            return super.becomeFirstResponder()
        }

        override func resignFirstResponder() -> Bool {
            let result = super.resignFirstResponder()
            onLoseFocus?()
            return result
        }

        override func keyDown(with event: NSEvent) {
            if event.keyCode == 53 && !hasMarkedText() {
                window?.makeFirstResponder(nil)
                onEscapePressed?()
                return
            }
            if event.keyCode == 36 && event.modifierFlags.contains(.command) && !hasMarkedText() {
                onCommandReturn?()
                return
            }
            super.keyDown(with: event)
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard event.modifierFlags.contains(.command),
                  let chars = event.charactersIgnoringModifiers?.lowercased() else {
                return super.performKeyEquivalent(with: event)
            }
            switch chars {
            case "v":
                paste(nil)
                return true
            case "c":
                copy(nil)
                return true
            case "x":
                cut(nil)
                return true
            case "a":
                selectAll(nil)
                return true
            case "z":
                if event.modifierFlags.contains(.shift) {
                    undoManager?.redo()
                } else {
                    undoManager?.undo()
                }
                return true
            default:
                return super.performKeyEquivalent(with: event)
            }
        }
    }
}
