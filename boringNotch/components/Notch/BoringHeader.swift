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
        HStack(spacing: hasHardwareNotch ? 0 : 8) {
            HStack {
                if coordinator.alwaysShowTabs || !tvm.isEmpty || !ScreenshotManager.shared.items.isEmpty || Defaults[.enableScreenshotCapture] || Defaults[.enableClipboardHistory] {
                    TabSelectionView(showLabels: !hasHardwareNotch)
                } else if vm.notchState == .open {
                    EmptyView()
                }
            }
            .frame(maxWidth: hasHardwareNotch ? .infinity : nil, alignment: .leading)
            .opacity(vm.notchState == .closed ? 0 : 1)
            .blur(radius: vm.notchState == .closed ? 20 : 0)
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
                    Spacer(minLength: 8)
                }
            }

            HStack(spacing: 4) {
                if vm.notchState == .open {
                    if isHUDType(coordinator.sneakPeek.type) && coordinator.sneakPeek.show && Defaults[.showOpenNotchHUD] {
                        OpenNotchHUD(type: $coordinator.sneakPeek.type, value: $coordinator.sneakPeek.value, icon: $coordinator.sneakPeek.icon)
                            .transition(.scale(scale: 0.8).combined(with: .opacity))
                    } else {
                        if Defaults[.showMirror] {
                            Button(action: {
                                vm.toggleCameraPreview()
                            }) {
                                Capsule()
                                    .fill(.black)
                                    .frame(width: 30, height: 30)
                                    .overlay {
                                        Image(systemName: "web.camera")
                                            .foregroundColor(.white)
                                            .padding()
                                            .imageScale(.medium)
                                    }
                            }
                            .buttonStyle(PlainButtonStyle())
                        }
                        if kvmEnabled && (kvm.isActiveSession || kvm.primaryTargetPeer != nil || !kvm.discoveredPeers.isEmpty) {
                            if kvm.isActiveSession {
                                Button(action: {
                                    kvm.releaseControlOnly()
                                }) {
                                    HStack(spacing: 4) {
                                        Circle()
                                            .fill(kvm.isControllingRemote ? Color.green : Color.cyan)
                                            .frame(width: 6, height: 6)
                                        Text(kvm.isControllingRemote ? "正控对方 · 归还" : "被控中 · 释放")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundColor(.white)
                                    }
                                    .padding(.horizontal, 8)
                                    .frame(height: 26)
                                    .background(
                                        Capsule().fill(kvm.isControllingRemote ? Color.green.opacity(0.32) : Color.cyan.opacity(0.28))
                                    )
                                    .overlay(
                                        Capsule().strokeBorder(
                                            kvm.isControllingRemote ? Color.green.opacity(0.65) : Color.cyan.opacity(0.6),
                                            lineWidth: 0.7
                                        )
                                    )
                                }
                                .buttonStyle(PlainButtonStyle())
                                .help(kvm.isControllingRemote ? "点击立即归还本机键鼠控制（也可连按 3 次 Esc）" : "当前正被对方键鼠控制 · 点击立即释放")
                            } else {
                                Button(action: {
                                    kvm.startPrimaryControl()
                                }) {
                                    let peerOnline = kvm.primaryTargetPeer.map { kvm.isPeerOnline($0.peerId) } ?? false
                                    Capsule()
                                        .fill(.black)
                                        .frame(width: 28, height: 28)
                                        .overlay {
                                            Image(systemName: "keyboard")
                                                .font(.system(size: 11.5, weight: .semibold))
                                                .foregroundColor(peerOnline ? .green : .white.opacity(0.85))
                                        }
                                }
                                .buttonStyle(PlainButtonStyle())
                                .help("一键接管局域网配对设备键鼠（联动开启时同步切显示器信号源）")
                            }
                        }

                        Button(action: {
                            TranslationManager.shared.releaseKeyboardFocus()
                            CalculatorManager.shared.releaseKeyboardFocus()
                            TimerManager.shared.releaseKeyboardFocus()
                            QuickTransferManager.shared.releaseKeyboardFocus()
                            ArchiveManager.shared.releaseKeyboardFocus()
                            FastFileSearchManager.shared.activateFromHeader()
                        }) {
                            Capsule()
                                .fill(coordinator.currentView == .shelf && FastFileSearchManager.shared.isSearchActive ? Color.white.opacity(0.20) : .black)
                                .frame(width: 28, height: 28)
                                .overlay {
                                    Image(systemName: "magnifyingglass")
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundColor(coordinator.currentView == .shelf && FastFileSearchManager.shared.isSearchActive ? .cyan : .white.opacity(0.92))
                                }
                        }
                        .buttonStyle(PlainButtonStyle())
                        .help("极速全盘文件搜索（无需热键，搜完直接拖走）")

                        Button(action: {
                            TranslationManager.shared.releaseKeyboardFocus()
                            CalculatorManager.shared.releaseKeyboardFocus()
                            TimerManager.shared.releaseKeyboardFocus()
                            QuickTransferManager.shared.releaseKeyboardFocus()
                            ArchiveManager.shared.releaseKeyboardFocus()
                            withAnimation(.spring(response: 0.35, dampingFraction: 1.0, blendDuration: 0)) {
                                vm.close()
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                                WindowCenterManager.shared.startWindowSelection()
                            }
                        }) {
                            Capsule()
                                .fill(.black)
                                .frame(width: 28, height: 28)
                                .overlay {
                                    Image(systemName: "rectangle.center.inset.filled")
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundColor(.white.opacity(0.92))
                                }
                        }
                        .buttonStyle(PlainButtonStyle())
                        .help("点选窗口居中（左键居中 · Shift+左键居中并适配尺寸）")

                        Button(action: {
                            TranslationManager.shared.releaseKeyboardFocus()
                            CalculatorManager.shared.releaseKeyboardFocus()
                            TimerManager.shared.releaseKeyboardFocus()
                            QuickTransferManager.shared.releaseKeyboardFocus()
                            ArchiveManager.shared.releaseKeyboardFocus()
                            coordinator.toggleMediaDeck()
                        }) {
                            Capsule()
                                .fill(coordinator.currentView == .mediaDeck ? Color.white.opacity(0.20) : .black)
                                .frame(width: 28, height: 28)
                                .overlay {
                                    Image(systemName: "slider.horizontal.3")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundColor(coordinator.currentView == .mediaDeck ? .cyan : .white)
                                }
                        }
                        .buttonStyle(PlainButtonStyle())
                        .help("外接屏与音频控制台")

                        Button(action: {
                            TranslationManager.shared.releaseKeyboardFocus(reactivateFrontmostApp: true)
                            CalculatorManager.shared.releaseKeyboardFocus(reactivateFrontmostApp: true)
                            TimerManager.shared.releaseKeyboardFocus(reactivateFrontmostApp: true)
                            QuickTransferManager.shared.releaseKeyboardFocus(reactivateFrontmostApp: true)
                            ArchiveManager.shared.releaseKeyboardFocus(reactivateFrontmostApp: true)
                            withAnimation(.spring(response: 0.45, dampingFraction: 1.0, blendDuration: 0)) {
                                vm.close()
                            }
                        }) {
                            Capsule()
                                .fill(.black)
                                .frame(width: 30, height: 30)
                                .overlay {
                                    Image(systemName: "chevron.up")
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .foregroundColor(.white)
                                        .padding()
                                }
                        }
                        .buttonStyle(PlainButtonStyle())
                        .help("收起灵动岛")

                        if Defaults[.settingsIconInNotch] {
                            Button(action: {
                                TranslationManager.shared.releaseKeyboardFocus()
                                CalculatorManager.shared.releaseKeyboardFocus()
                                QuickTransferManager.shared.releaseKeyboardFocus()
                                ArchiveManager.shared.releaseKeyboardFocus()
                                DispatchQueue.main.async {
                                    SettingsWindowController.shared.showWindow()
                                }
                                
                            }) {
                                Capsule()
                                    .fill(.black)
                                    .frame(width: 30, height: 30)
                                    .overlay {
                                        Image(systemName: "gear")
                                            .foregroundColor(.white)
                                            .padding()
                                            .imageScale(.medium)
                                    }
                            }
                            .buttonStyle(PlainButtonStyle())
                            .help("设置")
                        }
                    }
                }
            }
            .font(.system(.headline, design: .rounded))
            .frame(maxWidth: hasHardwareNotch ? .infinity : nil, alignment: .trailing)
            .opacity(vm.notchState == .closed ? 0 : 1)
            .blur(radius: vm.notchState == .closed ? 20 : 0)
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
