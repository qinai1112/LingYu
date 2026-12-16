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
    @ObservedObject var aiQuota = AiQuotaManager.shared
    @ObservedObject var kvm = KvmManager.shared
    @ObservedObject var liveHub = LiveActivityHub.shared
    @Default(.kvmEnabled) var kvmEnabled
    @Default(.kvmLinkDisplaySwitch) var kvmLinkDisplaySwitch
    @Default(.aiQuotaEnabled) var aiQuotaEnabled
    @State private var selectedKvmPeerId: String = ""
    @Namespace private var deckSubModeNamespace

    private struct DeckKvmPeerEntry: Identifiable {
        let id: String
        let deviceName: String
        let isPaired: Bool
        let isOnline: Bool
        let trusted: KvmTrustedPeer?
        let discovered: KvmDiscoveredPeer?
    }

    private var allKvmPeerEntries: [DeckKvmPeerEntry] {
        var list: [DeckKvmPeerEntry] = []
        let pref = Defaults[.kvmPreferredPeerId]
        let sortedTrusted = kvm.trustedPeers.sorted { a, b in
            if a.peerId == pref && b.peerId != pref { return true }
            if b.peerId == pref && a.peerId != pref { return false }
            let aOn = kvm.isPeerOnline(a.peerId)
            let bOn = kvm.isPeerOnline(b.peerId)
            if aOn != bOn { return aOn }
            return a.deviceName.localizedCaseInsensitiveCompare(b.deviceName) == .orderedAscending
        }
        for tp in sortedTrusted {
            list.append(DeckKvmPeerEntry(
                id: tp.peerId,
                deviceName: kvm.displayName(tp.peerId,tp.deviceName),
                isPaired: true,
                isOnline: kvm.isPeerOnline(tp.peerId),
                trusted: tp,
                discovered: kvm.discoveredPeers.first(where: { $0.peerId == tp.peerId })
            ))
        }
        let unpaired = kvm.discoveredPeers
            .filter { !kvm.isPeerTrusted($0.peerId) }
            .sorted { $0.deviceName.localizedCaseInsensitiveCompare($1.deviceName) == .orderedAscending }
        for up in unpaired {
            list.append(DeckKvmPeerEntry(
                id: up.peerId,
                deviceName: up.deviceName,
                isPaired: false,
                isOnline: true,
                trusted: nil,
                discovered: up
            ))
        }
        return list
    }

    private var activeKvmSelection: DeckKvmPeerEntry? {
        let entries = allKvmPeerEntries
        if !selectedKvmPeerId.isEmpty, let matched = entries.first(where: { $0.id == selectedKvmPeerId }) {
            return matched
        }
        if let primary = kvm.primaryTargetPeer, let matched = entries.first(where: { $0.id == primary.peerId }) {
            return matched
        }
        return entries.first
    }

    var body: some View {
        VStack(spacing: aiQuotaEnabled ? 7 : 0) {
            if aiQuotaEnabled {
                deckSubModeBar
            }

            if aiQuotaEnabled && aiQuota.activeDeckSubMode == .aiQuota {
                AiQuotaPanelView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.opacity)
            } else {
                HStack(spacing: 10) {
                    displayPane
                        .frame(width: 248)
                        .frame(maxHeight: .infinity)

                    Rectangle()
                        .fill(Color.white.opacity(0.10))
                        .frame(width: 1)
                        .padding(.vertical, 2)

                    audioPane
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(.opacity)
            }
        }
        .padding(.horizontal, 4)
        .padding(.top, 2)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear {
            if !aiQuotaEnabled || aiQuota.activeDeckSubMode == .controls {
                manager.startLiveRefresh()
            }
        }
        .onChange(of: aiQuota.activeDeckSubMode) { _, newMode in
            if newMode == .controls {
                manager.startLiveRefresh()
            } else {
                manager.stopLiveRefresh()
            }
        }
        .onDisappear {
            manager.stopLiveRefresh()
        }
    }

    private var deckSubModeBar: some View {
        HStack(spacing: 6) {
            HStack(spacing: 1) {
                ForEach(MediaDeckSubMode.allCases, id: \.self) { mode in
                    let selected = (aiQuota.activeDeckSubMode == mode)
                    Button {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                            aiQuota.activeDeckSubMode = mode
                        }
                    } label: {
                        HStack(spacing: 3.5) {
                            Image(systemName: mode == .controls ? "slider.horizontal.3" : "gauge.with.dots.needle.67percent")
                                .font(.system(size: 9.5, weight: .semibold))
                            Text(mode.title)
                                .font(.system(size: 10.5, weight: selected ? .semibold : .medium))
                        }
                        .foregroundStyle(selected ? Color.white : Color.gray)
                        .padding(.horizontal, 7.5)
                        .frame(height: 18)
                        .background {
                            if selected {
                                Capsule()
                                    .fill(IslandStyle.selected)
                                    .matchedGeometryEffect(id: "mediaDeckSubPill", in: deckSubModeNamespace)
                            }
                        }
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(2)
            .islandSurface(IslandStyle.raised, radius: 7)

            Spacer(minLength: 4)

            if aiQuota.activeDeckSubMode == .aiQuota {
                // 3-segment switcher: 额度 | 总账单 | 实时动态 (fits cleanly without touching top 8 tabs)
                HStack(spacing: 2) {
                    aiSubSegmentButton(mode: .rings, title: "额度", icon: "circle.circle")
                    aiSubSegmentButton(mode: .billing, title: aiQuota.billingPillLabel, icon: "chart.bar.xaxis")
                    aiSubSegmentButton(
                        mode: .live,
                        title: liveHub.externalActivities.isEmpty ? "实时动态" : "动态 \(liveHub.externalActivities.count)",
                        icon: "bolt.horizontal.fill",
                        showLiveDot: !liveHub.externalActivities.isEmpty
                    )
                }
                .padding(2)
                .islandSurface(IslandStyle.raised, radius: 7)

                let spinning = aiQuota.deckViewMode == .billing
                    ? aiQuota.isRefreshingBilling
                    : (aiQuota.deckViewMode == .rings ? aiQuota.isRefreshing : false)

                AiQuotaRefreshButton(isSpinning: spinning) {
                    Task {
                        switch aiQuota.deckViewMode {
                        case .billing:
                            await aiQuota.refreshBilling(forceRescan: true)
                        case .live:
                            GitHubCiMonitorManager.shared.wakeNow(reason: "deck_refresh")
                        case .rings:
                            await aiQuota.refreshNow(force: true)
                        }
                    }
                }

                Button {
                    SettingsWindowController.shared.showWindow(tab: aiQuota.deckViewMode == .live ? "LiveActivity" : "AiQuota")
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.78))
                        .frame(width: 21, height: 20)
                        .islandSurface(IslandStyle.raised, radius: 7)
                }
                .buttonStyle(.plain)
                .help(aiQuota.deckViewMode == .live ? "配置本地 API、GitHub CI 与 AI Agent" : "配置 AI 额度平台、密钥与预警阈值")
            }
        }
        .frame(height: 22)
    }

    @ViewBuilder
    private func aiSubSegmentButton(
        mode: AiQuotaDeckViewMode,
        title: String,
        icon: String,
        showLiveDot: Bool = false
    ) -> some View {
        let selected = aiQuota.deckViewMode == mode
        Button {
            withAnimation(.spring(response: 0.24, dampingFraction: 0.84)) {
                aiQuota.deckViewMode = mode
            }
            if mode == .billing && aiQuota.billingSummary == nil {
                Task { await aiQuota.refreshBilling(forceRescan: false) }
            }
        } label: {
            HStack(spacing: 3) {
                if showLiveDot {
                    Circle()
                        .fill(selected ? Color.black : Color.cyan)
                        .frame(width: 5, height: 5)
                } else {
                    Image(systemName: icon)
                        .font(.system(size: 9, weight: .semibold))
                }
                Text(title)
                    .font(.system(size: 10, weight: selected ? .semibold : .medium))
                    .monospacedDigit()
                    .lineLimit(1)
            }
            .foregroundStyle(selected ? Color.black : Color.white.opacity(0.76))
            .padding(.horizontal, 7)
            .frame(height: 18)
            .background(Capsule().fill(selected ? Color.cyan : Color.clear))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Left Pane: External Display DDC / Gamma / Keep-Awake

    private var displayPane: some View {
        VStack(alignment: .leading, spacing: 3.5) {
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

            // Cross-Device KVM Multi-Peer Quick Control Block
            if kvmEnabled {
                let entries = allKvmPeerEntries
                let selected = activeKvmSelection

                VStack(alignment: .leading, spacing: 2.5) {
                    if !kvm.isActiveSession && entries.count >= 2 {
                        ScrollView(.horizontal) {
                            HStack(spacing: 4) {
                                ForEach(entries) { entry in
                                    let isSel = (selected?.id == entry.id)
                                    Button {
                                        selectedKvmPeerId = entry.id
                                        if entry.isPaired {
                                            Defaults[.kvmPreferredPeerId] = entry.id
                                        }
                                    } label: {
                                        HStack(spacing: 3.5) {
                                            Circle()
                                                .fill(entry.isPaired ? (entry.isOnline ? Color.green : Color.gray.opacity(0.6)) : Color.orange)
                                                .frame(width: 5, height: 5)
                                            Text(entry.isPaired ? entry.deviceName : "\(entry.deviceName) · 未配")
                                                .font(.system(size: 8.8, weight: isSel ? .semibold : .medium))
                                                .lineLimit(1)
                                        }
                                        .foregroundStyle(isSel ? .white : (entry.isPaired ? .white.opacity(0.75) : .orange.opacity(0.92)))
                                        .padding(.horizontal, 6.5)
                                        .padding(.vertical, 2)
                                        .background(
                                            Capsule().fill(
                                                isSel
                                                ? (entry.isPaired ? Color.cyan.opacity(0.28) : Color.orange.opacity(0.28))
                                                : Color.white.opacity(0.07)
                                            )
                                        )
                                        .overlay(
                                            Capsule().strokeBorder(
                                                isSel
                                                ? (entry.isPaired ? Color.cyan.opacity(0.65) : Color.orange.opacity(0.65))
                                                : Color.clear,
                                                lineWidth: 0.7
                                            )
                                        )
                                    }
                                    .buttonStyle(.plain)
                                    .help(entry.isPaired ? "选择已配对设备：\(entry.deviceName)" : "选择未配对设备：\(entry.deviceName)（点下方配对）")
                                }
                            }
                        }
                        .scrollIndicators(.never)
                        .frame(height: 16)
                    }

                    HStack(spacing: 5) {
                        Circle()
                            .fill(
                                kvm.isControllingRemote ? Color.green :
                                (kvm.isBeingControlled ? Color.cyan :
                                 (selected == nil ? Color.gray.opacity(0.45) :
                                  (selected!.isPaired ? (selected!.isOnline ? Color.green.opacity(0.85) : Color.gray.opacity(0.5)) : Color.orange)))
                            )
                            .frame(width: 6, height: 6)

                        Text(kvmStatusShortLabel(selected: selected))
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.82))
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Spacer(minLength: 2)

                        if kvm.isActiveSession {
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
                        } else if let sel = selected, let tp = sel.trusted {
                            Button {
                                kvm.startControlling(trustedPeer: tp, waitForBoot: !sel.isOnline, switchDisplayIfLinked: true)
                            } label: {
                                Text("接管")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(.green)
                                    .padding(.horizontal, 6.5)
                                    .padding(.vertical, 2.5)
                                    .background(Capsule().fill(Color.green.opacity(0.18)))
                            }
                            .buttonStyle(.plain)
                            .help(kvmLinkDisplaySwitch ? "用本机键鼠接管 \(tp.deviceName)（同时自动切换显示器信号源）" : "用本机键鼠接管 \(tp.deviceName)（仅切键鼠）")
                        } else if let sel = selected, let up = sel.discovered {
                            Button {
                                kvm.pairWithPeer(up)
                            } label: {
                                Text("配对")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(.orange)
                                    .padding(.horizontal, 6.5)
                                    .padding(.vertical, 2.5)
                                    .background(Capsule().fill(Color.orange.opacity(0.18)))
                            }
                            .buttonStyle(.plain)
                            .help("与 \(up.deviceName) 配对建立跨机键鼠连接")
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
        .padding(.vertical, 1)
    }

    // MARK: - Right Pane: Output Devices + Master Volume + Zero-Idle Per-App Volume

    private var audioPane: some View {
        VStack(alignment: .leading, spacing: 4.5) {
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
                .scrollIndicators(.never)
                .frame(maxHeight: .infinity)
            }
        }
        .padding(.vertical, 1)
    }

    private func kvmStatusShortLabel(selected: DeckKvmPeerEntry?) -> String {
        switch kvm.phase {
        case .controlling(let id, let name):
            return kvm.displayName(id,name) + (kvm.roundTrip.map { " · \($0) ms" } ?? " · 连接中")
        case .waitingBoot(let name):
            return "等待 \(name) 上线…"
        case .controlledBy(let id, let name):
            return kvm.displayName(id,name) + " 控中"
        case .idle:
            guard let sel = selected else {
                return "跨机键鼠 · 待发现"
            }
            if sel.isPaired {
                return sel.isOnline ? "键鼠 · \(sel.deviceName)" : "\(sel.deviceName) (离线)"
            }
            return "未配对 · \(sel.deviceName)"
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
                    .frame(width: clamped > 0.001 ? max(4, fillW) : 0, height: isDragging ? 6 : 4.5)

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
                            NotchInteractionCoordinator.shared.setLock(.volumeDrag, active: true)
                            onEditingChanged?(true)
                        }
                        let ratio = max(0.0, min(1.0, drag.location.x / w))
                        value = ratio
                    }
                    .onEnded { _ in
                        isDragging = false
                        NotchInteractionCoordinator.shared.setLock(.volumeDrag, active: false)
                        onEditingChanged?(false)
                    }
            )
            .onDisappear {
                if isDragging {
                    isDragging = false
                    NotchInteractionCoordinator.shared.setLock(.volumeDrag, active: false)
                }
            }
            .animation(.easeOut(duration: 0.1), value: isDragging)
        }
    }
}

/// Fixed-width AI Quota refresh button whose spinning icon rotates strictly in-place without
/// shifting layout width or pushing adjacent controls.
private struct AiQuotaRefreshButton: View {
    let isSpinning: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                ZStack {
                    if isSpinning {
                        TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { timeline in
                            let angle = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 0.85) / 0.85 * 360.0
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 9.5, weight: .semibold))
                                .rotationEffect(.degrees(angle))
                        }
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 9.5, weight: .semibold))
                    }
                }
                .frame(width: 11, height: 11)

                Text("刷新")
                    .font(.system(size: 10, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(Color.white.opacity(isSpinning ? 0.65 : 0.86))
            .frame(width: 48, height: 20)
            .islandSurface(IslandStyle.raised, radius: 7)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isSpinning)
        .help(isSpinning ? "正在刷新…" : "立即刷新")
    }
}
