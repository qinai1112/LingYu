//
//  MediaDeckView.swift
//  boringNotch
//
//  Compact dual-pane External Display & Audio Control Console inside the 640×146pt notch area:
//  - Left pane: AOC / External DDC brightness & contrast, HDMI/DP input switch,
//               Night Eye-Care (warm/ultra-dim Gamma), Keep-Awake toggle.
//  - Right pane: 1-click Output Device pills, Master Volume (auto HDMI DDC bridge),
//                and Zero-Idle 0%–100% Per-App Volume sliders.
//

import AppKit
import Defaults
import SwiftUI

struct MediaDeckView: View {
    @ObservedObject var manager = MediaDeckManager.shared
    @ObservedObject var kvm = KvmManager.shared
    @Default(.kvmEnabled) var kvmEnabled
    @Default(.kvmLinkDisplaySwitch) var kvmLinkDisplaySwitch

    var body: some View {
        HStack(spacing: 10) {
            displayPane
                .frame(width: 244)
                .frame(maxHeight: .infinity)

            Rectangle()
                .fill(Color.white.opacity(0.10))
                .frame(width: 1)
                .padding(.vertical, 4)

            audioPane
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(.horizontal, 6)
        .padding(.top, 2)
        .padding(.bottom, 2)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            manager.startLiveRefresh()
        }
        .onDisappear {
            manager.stopLiveRefresh()
        }
    }

    // MARK: - Left Pane: External Display DDC / Gamma / Keep-Awake

    private var displayPane: some View {
        VStack(alignment: .leading, spacing: 7) {
            // Header: Display Name + DDC/Soft badge + Night + KeepAwake
            HStack(spacing: 5) {
                Image(systemName: "display")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.cyan)

                Text(manager.displayState.displayName)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Text(manager.displayState.supportsDDC ? "DDC" : "软调")
                    .font(.system(size: 8.5, weight: .bold, design: .rounded))
                    .foregroundStyle(manager.displayState.supportsDDC ? .green : .orange)
                    .padding(.horizontal, 4.5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill((manager.displayState.supportsDDC ? Color.green : Color.orange).opacity(0.16)))

                Spacer(minLength: 2)

                // Night Eye-Care toggle
                Button {
                    manager.toggleNightMode()
                } label: {
                    HStack(spacing: 2.5) {
                        Image(systemName: manager.displayState.nightModeEnabled ? "moon.fill" : "moon")
                            .font(.system(size: 9.5, weight: .semibold))
                        if manager.displayState.nightModeEnabled {
                            Text(manager.nightPreset.label)
                                .font(.system(size: 9.5, weight: .semibold))
                        }
                    }
                    .foregroundStyle(manager.displayState.nightModeEnabled ? .orange : .gray)
                    .padding(.horizontal, manager.displayState.nightModeEnabled ? 6 : 5)
                    .frame(height: 20)
                    .background(Capsule().fill(manager.displayState.nightModeEnabled ? Color.orange.opacity(0.18) : Color.white.opacity(0.07)))
                }
                .buttonStyle(.plain)
                .help(manager.displayState.nightModeEnabled ? "关闭夜间护眼（右键或点右侧切换模式）" : "开启夜间超暗 / 暖色护眼")

                if manager.displayState.nightModeEnabled {
                    Button {
                        manager.cycleNightPreset()
                    } label: {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(.orange.opacity(0.9))
                            .frame(width: 18, height: 20)
                            .background(Capsule().fill(Color.orange.opacity(0.14)))
                    }
                    .buttonStyle(.plain)
                    .help("切换护眼档位：暖护眼 / 深夜暗 / 纯暗光")
                }

                // Keep Awake toggle
                Button {
                    manager.toggleKeepAwake()
                } label: {
                    Image(systemName: manager.displayState.keepAwakeEnabled ? "cup.and.saucer.fill" : "cup.and.saucer")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(manager.displayState.keepAwakeEnabled ? .yellow : .gray)
                        .frame(width: 22, height: 20)
                        .background(Capsule().fill(manager.displayState.keepAwakeEnabled ? Color.yellow.opacity(0.18) : Color.white.opacity(0.07)))
                }
                .buttonStyle(.plain)
                .help(manager.displayState.keepAwakeEnabled ? "防休眠已开启（点击关闭）" : "一键防休眠（保持屏幕常亮）")
            }

            // Brightness slider
            HStack(spacing: 6) {
                Image(systemName: "sun.max.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.yellow.opacity(0.9))
                    .frame(width: 14)

                DeckSlimSlider(
                    value: Binding(
                        get: { Double(manager.displayState.brightness) / 100.0 },
                        set: { val in
                            manager.setBrightness(Int(round(val * 100.0)))
                        }
                    ),
                    tint: .yellow,
                    onEditingChanged: { editing in
                        manager.isDraggingBrightness = editing
                    }
                )
                .frame(height: 16)

                Text("\(manager.displayState.brightness)%")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(width: 32, alignment: .trailing)
            }

            // Contrast slider (DDC hardware)
            HStack(spacing: 6) {
                Image(systemName: "circle.lefthalf.filled")
                    .font(.system(size: 11))
                    .foregroundStyle(.cyan.opacity(0.88))
                    .frame(width: 14)

                DeckSlimSlider(
                    value: Binding(
                        get: { Double(manager.displayState.contrast) / 100.0 },
                        set: { val in
                            manager.setContrast(Int(round(val * 100.0)))
                        }
                    ),
                    tint: .cyan,
                    onEditingChanged: { editing in
                        manager.isDraggingContrast = editing
                    }
                )
                .frame(height: 16)
                .opacity(manager.displayState.supportsDDC ? 1.0 : 0.35)
                .allowsHitTesting(manager.displayState.supportsDDC)

                Text("\(manager.displayState.contrast)%")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(manager.displayState.supportsDDC ? .white.opacity(0.85) : .gray)
                    .frame(width: 32, alignment: .trailing)
            }

            Spacer(minLength: 0)

            // Cross-Device KVM Quick Control Strip
            if kvmEnabled {
                HStack(spacing: 5) {
                    let target = kvm.primaryTargetPeer
                    let online = target.map { kvm.isPeerOnline($0.peerId) } ?? false
                    let firstUnpaired = kvm.discoveredPeers.first { !kvm.isPeerTrusted($0.peerId) }

                    Circle()
                        .fill(
                            kvm.isControllingRemote ? Color.green :
                            (kvm.isBeingControlled ? Color.cyan :
                             (online ? Color.green.opacity(0.85) : (firstUnpaired != nil ? Color.orange : Color.gray.opacity(0.45))))
                        )
                        .frame(width: 6, height: 6)

                    Text(kvmStatusShortLabel(target: target, unpaired: firstUnpaired))
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.82))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 2)

                    if let unpaired = firstUnpaired, target == nil {
                        Button {
                            kvm.pairWithPeer(unpaired)
                        } label: {
                            Text("配对")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 6.5)
                                .padding(.vertical, 2.5)
                                .background(Capsule().fill(Color.orange.opacity(0.18)))
                        }
                        .buttonStyle(.plain)
                        .help("与 \(unpaired.deviceName) 配对建立跨机键鼠连接")
                    } else if kvm.isActiveSession {
                        Button {
                            kvm.releaseControlOnly()
                        } label: {
                            Text(kvm.isControllingRemote ? "归还" : "释放")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6.5)
                                .padding(.vertical, 2.5)
                                .background(Capsule().fill(Color.green.opacity(0.75)))
                        }
                        .buttonStyle(.plain)
                        .help(kvm.isControllingRemote ? "立即归还本机键鼠（也可连按 3 次 Esc）" : "释放对方对本机的键鼠控制")
                    } else if target != nil {
                        Button {
                            kvm.startPrimaryControl()
                        } label: {
                            Text("接管")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.green)
                                .padding(.horizontal, 6.5)
                                .padding(.vertical, 2.5)
                                .background(Capsule().fill(Color.green.opacity(0.18)))
                        }
                        .buttonStyle(.plain)
                        .help(kvmLinkDisplaySwitch ? "用本机键鼠接管对方（同时自动切换显示器信号源）" : "用本机键鼠接管对方电脑（仅切键鼠）")
                    }

                    // Auto-link display switch toggle
                    Button {
                        kvmLinkDisplaySwitch.toggle()
                        kvm.syncConfigToEngine()
                    } label: {
                        HStack(spacing: 2) {
                            Image(systemName: kvmLinkDisplaySwitch ? "link" : "link.badge.plus")
                                .font(.system(size: 8.5, weight: .bold))
                            Text("联动")
                                .font(.system(size: 8.5, weight: .semibold))
                        }
                        .foregroundStyle(kvmLinkDisplaySwitch ? .cyan : .gray)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 2.5)
                        .background(Capsule().fill(kvmLinkDisplaySwitch ? Color.cyan.opacity(0.18) : Color.white.opacity(0.06)))
                    }
                    .buttonStyle(.plain)
                    .help(kvmLinkDisplaySwitch ? "接管/释放键鼠时自动同步切换信号源（单独点信号源不会触发接管）" : "开启：接管/释放键鼠时自动切换显示器信号源")
                }
            }

            // Input Source Switcher (VCP 0x60)
            HStack(spacing: 5) {
                Image(systemName: "arrow.left.arrow.right")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.gray)

                Text("信号源")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.gray)

                Spacer(minLength: 2)

                HStack(spacing: 3) {
                    ForEach(DisplayInputSource.allCases) { src in
                        let active = manager.displayState.supportsDDC && manager.displayState.inputSource == src.rawValue
                        Button {
                            manager.selectInputSource(src)
                        } label: {
                            Text(src.label)
                                .font(.system(size: 9.5, weight: active ? .semibold : .medium))
                                .foregroundStyle(active ? .white : .gray)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(
                                    Capsule().fill(active ? Color.cyan.opacity(0.28) : Color.white.opacity(0.07))
                                )
                                .overlay(
                                    Capsule().strokeBorder(active ? Color.cyan.opacity(0.6) : Color.clear, lineWidth: 0.7)
                                )
                        }
                        .buttonStyle(.plain)
                        .disabled(!manager.displayState.supportsDDC)
                        .help("切换显示器信号源到 \(src.label)")
                    }
                }
            }
            .opacity(manager.displayState.supportsDDC ? 1.0 : 0.45)
        }
        .padding(.vertical, 4)
    }

    // MARK: - Right Pane: Output Devices + Master Volume + Zero-Idle Per-App Volume

    private var audioPane: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Row 1: 1-Click Output Device Pills (zero hover-stealing popup menus!)
            ScrollView(.horizontal) {
                HStack(spacing: 5) {
                    ForEach(manager.audioState.devices) { device in
                        Button {
                            manager.selectOutputDevice(device)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: device.symbolName)
                                    .font(.system(size: 9.5, weight: .semibold))
                                Text(device.shortName)
                                    .font(.system(size: 10.5, weight: device.isDefault ? .semibold : .regular))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(device.isDefault ? .white : .gray)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3.5)
                            .background(
                                Capsule().fill(device.isDefault ? Color.white.opacity(0.18) : Color.white.opacity(0.06))
                            )
                            .overlay(
                                Capsule().strokeBorder(device.isDefault ? Color.white.opacity(0.28) : Color.clear, lineWidth: 0.7)
                            )
                        }
                        .buttonStyle(.plain)
                        .help("切换音频输出到 \(device.name)")
                    }
                }
            }
            .scrollIndicators(.never)
            .frame(height: 22)

            // Row 2: Master Volume + Mute + Reset Taps
            HStack(spacing: 6) {
                Button {
                    manager.toggleMasterMute()
                } label: {
                    Image(systemName: masterSpeakerIcon)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(manager.audioState.masterMuted ? .red : .white.opacity(0.9))
                        .frame(width: 18)
                }
                .buttonStyle(.plain)
                .help(manager.audioState.masterMuted ? "取消系统静音" : "系统静音")

                DeckSlimSlider(
                    value: Binding(
                        get: { manager.audioState.masterMuted ? 0.0 : manager.audioState.masterVolume },
                        set: { val in
                            manager.setMasterVolume(val)
                        }
                    ),
                    tint: manager.audioState.masterMuted ? .gray : .white,
                    onEditingChanged: { editing in
                        manager.isDraggingMasterVolume = editing
                    }
                )
                .frame(height: 16)

                Text("\(Int(round((manager.audioState.masterMuted ? 0 : manager.audioState.masterVolume) * 100)))%")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(width: 32, alignment: .trailing)

                if manager.audioState.masterUsesDDC {
                    Text("DDC")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.green)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.green.opacity(0.16)))
                }

                if manager.audioState.activeTapCount > 0 {
                    Button {
                        manager.resetAllAppVolumes()
                    } label: {
                        Text("复位(\(manager.audioState.activeTapCount))")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.cyan)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.cyan.opacity(0.16)))
                    }
                    .buttonStyle(.plain)
                    .help("将全部应用音量恢复为 100% 并销毁音频 Tap（恢复零占用）")
                }
            }

            Rectangle()
                .fill(Color.white.opacity(0.08))
                .frame(height: 1)

            // Row 3: Per-App Active Audio Sliders (0%–100%, Zero-Idle Process Tap)
            if !manager.audioState.lastTapError.isEmpty {
                HStack(spacing: 5) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.orange)
                    Text(manager.audioState.lastTapError)
                        .font(.system(size: 9.5))
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                    Spacer()
                    Button("授权") {
                        manager.openAudioCaptureSettings()
                    }
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(Color.orange.opacity(0.35)))
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.orange.opacity(0.12)))
            }

            if manager.audioState.apps.isEmpty {
                HStack {
                    Spacer()
                    Text("暂无发声应用 · 播放音视频时自动出现独立音量条")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.gray)
                    Spacer()
                }
                .frame(maxHeight: .infinity)
            } else {
                ScrollView(.vertical) {
                    VStack(spacing: 5) {
                        ForEach(manager.audioState.apps) { app in
                            AppVolumeRow(app: app)
                        }
                    }
                    .padding(.trailing, 2)
                }
                .scrollIndicators(.hidden)
                .frame(maxHeight: .infinity)
            }
        }
        .padding(.vertical, 4)
    }

    private func kvmStatusShortLabel(target: KvmTrustedPeer?, unpaired: KvmDiscoveredPeer?) -> String {
        switch kvm.phase {
        case .controlling(_, let name):
            return "正控 \(name)"
        case .waitingBoot(let name):
            return "等待 \(name) 上线…"
        case .controlledBy(_, let name):
            return "\(name) 控中"
        case .idle:
            if let target {
                let online = kvm.isPeerOnline(target.peerId)
                return online ? "键鼠 · \(target.deviceName)" : "\(target.deviceName) (离线)"
            }
            if let unpaired {
                return "发现 \(unpaired.deviceName)"
            }
            return "跨机键鼠 · 待发现"
        }
    }

    private var masterSpeakerIcon: String {
        if manager.audioState.masterMuted || manager.audioState.masterVolume <= 0.005 {
            return "speaker.slash.fill"
        } else if manager.audioState.masterVolume < 0.35 {
            return "speaker.wave.1.fill"
        } else if manager.audioState.masterVolume < 0.70 {
            return "speaker.wave.2.fill"
        } else {
            return "speaker.wave.3.fill"
        }
    }
}

// MARK: - Single App Volume Row (0%–100%)

private struct AppVolumeRow: View {
    let app: MediaDeckAudioApp
    @ObservedObject var manager = MediaDeckManager.shared

    var body: some View {
        HStack(spacing: 6) {
            Image(nsImage: manager.icon(for: app))
                .resizable()
                .frame(width: 16, height: 16)
                .clipShape(RoundedRectangle(cornerRadius: 3.5, style: .continuous))

            Text(app.displayName)
                .font(.system(size: 10.5, weight: app.isTapped ? .semibold : .regular))
                .foregroundStyle(app.isMuted ? .gray : .white.opacity(0.9))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(width: 78, alignment: .leading)

            DeckSlimSlider(
                value: Binding(
                    get: { app.isMuted ? 0.0 : app.volume },
                    set: { val in
                        manager.setAppVolume(appKey: app.appKey, volume: val, muted: false)
                    }
                ),
                tint: app.isMuted ? .gray : (app.isTapped ? .cyan : .white.opacity(0.8)),
                onEditingChanged: { editing in
                    manager.draggingAppKey = editing ? app.appKey : nil
                    if !editing {
                        manager.setAppVolume(appKey: app.appKey, volume: app.volume, muted: app.isMuted, forceSend: true)
                    }
                }
            )
            .frame(height: 15)

            Text("\(Int(round((app.isMuted ? 0 : app.volume) * 100)))%")
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(app.isTapped ? .cyan : .gray)
                .frame(width: 30, alignment: .trailing)
                .onTapGesture(count: 2) {
                    manager.setAppVolume(appKey: app.appKey, volume: 1.0, muted: false, forceSend: true)
                }
                .help("双击恢复 100%（释放音频 Tap）")

            Button {
                manager.setAppVolume(appKey: app.appKey, volume: app.volume, muted: !app.isMuted, forceSend: true)
            } label: {
                Image(systemName: app.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(app.isMuted ? .red : .gray)
                    .frame(width: 18, height: 16)
            }
            .buttonStyle(.plain)
            .help(app.isMuted ? "取消静音" : "仅静音此应用")
        }
        .frame(height: 20)
    }
}

// MARK: - Compact Custom Dark Notch Slider

private struct DeckSlimSlider: View {
    @Binding var value: Double
    let tint: Color
    var onEditingChanged: ((Bool) -> Void)? = nil

    @State private var isDragging: Bool = false

    var body: some View {
        GeometryReader { geo in
            let w = max(1, geo.size.width)
            let clamped = max(0.0, min(1.0, value))
            let fillW = w * clamped

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.14))
                    .frame(height: isDragging ? 6 : 4.5)

                Capsule()
                    .fill(tint)
                    .frame(width: max(4, fillW), height: isDragging ? 6 : 4.5)

                Circle()
                    .fill(Color.white)
                    .frame(width: isDragging ? 11 : 9, height: isDragging ? 11 : 9)
                    .shadow(color: .black.opacity(0.55), radius: 1.5)
                    .offset(x: max(0, min(w - (isDragging ? 11 : 9), fillW - (isDragging ? 5.5 : 4.5))))
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        if !isDragging {
                            isDragging = true
                            onEditingChanged?(true)
                        }
                        let ratio = max(0.0, min(1.0, drag.location.x / w))
                        value = ratio
                    }
                    .onEnded { _ in
                        isDragging = false
                        onEditingChanged?(false)
                    }
            )
            .animation(.easeOut(duration: 0.1), value: isDragging)
        }
    }
}
