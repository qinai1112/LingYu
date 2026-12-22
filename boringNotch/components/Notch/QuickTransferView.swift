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

    @State var isDropTargeted: Bool = false
    @State var hoveredPeerDropId: String? = nil
    @State var isQrDropTargeted: Bool = false
    @State var copiedItemId: String? = nil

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
        .onDrop(
            of: DropInfo.lingyuAcceptedDropTypes,
            delegate: LingYuFileDropDelegate(isTargeted: $isDropTargeted, targetView: .transfer) { providers in
                vm.dropEvent = true
                return manager.handleDroppedProviders(providers)
            }
        )
        .onChange(of: isDropTargeted) { _, targeted in
            vm.dropZoneTargeting = targeted || isQrDropTargeted || hoveredPeerDropId != nil
        }
        .onChange(of: isQrDropTargeted) { _, targeted in
            vm.dropZoneTargeting = targeted || isDropTargeted || hoveredPeerDropId != nil
        }
        .onChange(of: hoveredPeerDropId) { _, peerId in
            vm.dropZoneTargeting = peerId != nil || isDropTargeted || isQrDropTargeted
        }
        .onAppear {
            manager.onViewAppear()
        }
        .onDisappear {
            manager.releaseKeyboardFocus()
        }
    }

    // MARK: - Top Bar

    var topBar: some View {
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
                    .islandSurface(IslandStyle.raised, radius: 7)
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

            ActionFeedbackHistoryButton(compact: true)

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
                .islandSurface(IslandStyle.raised, radius: 7)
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

}
