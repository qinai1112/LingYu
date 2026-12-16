//
//  BoringHeader.swift
//  boringNotch
//
//  Created by Harsh Vardhan  Goswami  on 04/08/24.
//

import Defaults
import SwiftUI

struct BoringHeader: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject var coordinator = BoringViewCoordinator.shared
    @ObservedObject var mediaDeck = MediaDeckManager.shared
    @ObservedObject var aiQuota = AiQuotaManager.shared
    @ObservedObject var kvm = KvmManager.shared
    @Default(.kvmEnabled) var kvmEnabled
    @StateObject var tvm = ShelfStateViewModel.shared

    private var hasHardwareNotch: Bool {
        (NSScreen.screen(withUUID: coordinator.selectedScreenUUID)?.safeAreaInsets.top ?? 0) > 0
    }

    var body: some View {
        let kvmActive = kvmEnabled && kvm.isActiveSession
        HStack(spacing: hasHardwareNotch ? 0 : (kvmActive ? 4 : 8)) {
            HStack {
                if coordinator.alwaysShowTabs || !tvm.isEmpty || !ScreenshotManager.shared.items.isEmpty || Defaults[.enableScreenshotCapture] || Defaults[.enableClipboardHistory] {
                    TabSelectionView(showLabels: !hasHardwareNotch, compact: kvmActive && !hasHardwareNotch)
                } else if vm.notchState == .open {
                    EmptyView()
                }
            }
            .frame(maxWidth: hasHardwareNotch ? .infinity : nil, alignment: .leading)
            .opacity(vm.notchState == .closed ? 0 : 1)
            .zIndex(2)

            if vm.notchState == .open {
                if hasHardwareNotch {
                    Rectangle()
                        .fill(.black)
                        .frame(width: vm.closedNotchSize.width)
                        .mask {
                            NotchShape()
                        }
                } else {
                    Spacer(minLength: kvmActive ? 4 : 8)
                }
            }

            HStack(spacing: kvmActive ? 2 : 3) {
                if vm.notchState == .open {
                    if isHUDType(coordinator.sneakPeek.type) && coordinator.sneakPeek.show && Defaults[.showOpenNotchHUD] {
                        OpenNotchHUD(type: $coordinator.sneakPeek.type, value: $coordinator.sneakPeek.value, icon: $coordinator.sneakPeek.icon)
                            .transition(.scale(scale: 0.8).combined(with: .opacity))
                    } else {
                        if Defaults[.showMirror] {
                            NotchHeaderCircleButton(action: {
                                vm.toggleCameraPreview()
                            }) {
                                Image(systemName: "web.camera")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundColor(.white)
                            }
                            .help("镜像自拍预览")
                        }
                        if kvmEnabled && (kvm.isActiveSession || kvm.primaryTargetPeer != nil || !kvm.discoveredPeers.isEmpty) {
                            if kvm.isActiveSession {
                                let kvmColor = kvm.isControllingRemote
                                    ? Color(red: 34 / 255.0, green: 197 / 255.0, blue: 94 / 255.0)
                                    : Color(red: 56 / 255.0, green: 189 / 255.0, blue: 248 / 255.0)
                                let kvmLabel: String = {
                                    if hasHardwareNotch {
                                        return kvm.isControllingRemote ? "主控 · 归还" : "被控 · 释放"
                                    }
                                    return kvm.isControllingRemote ? "正控对方 · 归还" : "被控中 · 释放"
                                }()
                                Button(action: {
                                    kvm.releaseControlOnly()
                                }) {
                                    HStack(spacing: 4) {
                                        Circle()
                                            .fill(kvmColor)
                                            .frame(width: 6, height: 6)
                                        Text(kvmLabel)
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundColor(.white)
                                            .lineLimit(1)
                                            .fixedSize(horizontal: true, vertical: false)
                                    }
                                    .padding(.horizontal, 8)
                                    .frame(height: 26)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .background(
                                        Capsule().fill(kvmColor.opacity(kvm.isControllingRemote ? 0.32 : 0.28))
                                    )
                                    .overlay(
                                        Capsule().strokeBorder(
                                            kvmColor.opacity(kvm.isControllingRemote ? 0.65 : 0.62),
                                            lineWidth: 0.75
                                        )
                                    )
                                }
                                .buttonStyle(NotchTactileButtonStyle(pressedScale: 0.95))
                                .fixedSize(horizontal: true, vertical: false)
                                .layoutPriority(2)
                                .help(kvm.isControllingRemote ? "点击立即归还本机键鼠控制（也可连按 3 次 Esc）" : "当前正被对方键鼠控制 · 点击立即释放")
                            } else {
                                let peerOnline = kvm.primaryTargetPeer.map { kvm.isPeerOnline($0.peerId) } ?? false
                                NotchHeaderCircleButton(action: {
                                    kvm.startPrimaryControl()
                                }) {
                                    Image(systemName: "keyboard")
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundColor(peerOnline ? .green : .white.opacity(0.85))
                                }
                                .help("一键接管局域网配对设备键鼠（联动开启时同步切显示器信号源）")
                            }
                        }

                        NotchHeaderCircleButton(action: {
                            TranslationManager.shared.releaseKeyboardFocus()
                            CalculatorManager.shared.releaseKeyboardFocus()
                            TimerManager.shared.releaseKeyboardFocus()
                            QuickNotesManager.shared.releaseKeyboardFocus()
                            QuickTransferManager.shared.releaseKeyboardFocus()
                            ArchiveManager.shared.releaseKeyboardFocus()
                            withAnimation(.spring(response: 0.34, dampingFraction: 0.98, blendDuration: 0)) {
                                vm.close()
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                                WindowCenterManager.shared.startWindowSelection()
                            }
                        }) {
                            Image(systemName: "rectangle.center.inset.filled")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundColor(.white.opacity(0.92))
                        }
                        .help("点选窗口居中（左键居中 · Shift+左键居中并适配尺寸）")

                        NotchHeaderCircleButton(isActive: coordinator.currentView == .mediaDeck, action: {
                            TranslationManager.shared.releaseKeyboardFocus()
                            CalculatorManager.shared.releaseKeyboardFocus()
                            TimerManager.shared.releaseKeyboardFocus()
                            QuickNotesManager.shared.releaseKeyboardFocus()
                            QuickTransferManager.shared.releaseKeyboardFocus()
                            ArchiveManager.shared.releaseKeyboardFocus()
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                                coordinator.toggleMediaDeck()
                            }
                        }) {
                            Image(systemName: "slider.horizontal.3")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(coordinator.currentView == .mediaDeck ? Color.effectiveAccent : .white)
                        }
                        .help("外接屏与音频控制台")

                        NotchHeaderCircleButton(action: {
                            TranslationManager.shared.releaseKeyboardFocus(reactivateFrontmostApp: true)
                            CalculatorManager.shared.releaseKeyboardFocus(reactivateFrontmostApp: true)
                            TimerManager.shared.releaseKeyboardFocus(reactivateFrontmostApp: true)
                            QuickNotesManager.shared.releaseKeyboardFocus(reactivateFrontmostApp: true)
                            QuickTransferManager.shared.releaseKeyboardFocus(reactivateFrontmostApp: true)
                            ArchiveManager.shared.releaseKeyboardFocus(reactivateFrontmostApp: true)
                            withAnimation(.spring(response: 0.34, dampingFraction: 0.98, blendDuration: 0)) {
                                vm.close()
                            }
                        }) {
                            Image(systemName: "chevron.up")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(.white)
                        }
                        .help("收起灵动岛")

                        if Defaults[.settingsIconInNotch] {
                            NotchHeaderCircleButton(action: {
                                TranslationManager.shared.releaseKeyboardFocus()
                                CalculatorManager.shared.releaseKeyboardFocus()
                                TimerManager.shared.releaseKeyboardFocus()
                                QuickNotesManager.shared.wantsKeyboardFocus = false
                                QuickTransferManager.shared.releaseKeyboardFocus()
                                ArchiveManager.shared.releaseKeyboardFocus()
                                DispatchQueue.main.async {
                                    SettingsWindowController.shared.showWindow()
                                }
                            }) {
                                Image(systemName: "gear")
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundColor(.white)
                            }
                            .help("设置")
                        }
                    }
                }
            }
            .font(.system(.headline, design: .rounded))
            .frame(maxWidth: hasHardwareNotch ? .infinity : nil, alignment: .trailing)
            .opacity(vm.notchState == .closed ? 0 : 1)
            .zIndex(2)
        }
        .foregroundColor(.gray)
        .environmentObject(vm)
    }

    func isHUDType(_ type: SneakContentType) -> Bool {
        switch type {
        case .volume, .brightness, .backlight, .mic:
            return true
        default:
            return false
        }
    }
}

#Preview {
    BoringHeader().environmentObject(BoringViewModel())
}
