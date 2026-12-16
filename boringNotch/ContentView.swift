//
//  ContentView.swift
//  boringNotchApp
//
//  Created by Harsh Vardhan Goswami  on 02/08/24
//  Modified by Richard Kunkli on 24/08/2024.
//

import AVFoundation
import Combine
import Defaults
import KeyboardShortcuts
import SwiftUI
import SwiftUIIntrospect
import UniformTypeIdentifiers

@MainActor
struct ContentView: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject var webcamManager = WebcamManager.shared

    @ObservedObject var coordinator = BoringViewCoordinator.shared
    @ObservedObject var musicManager = MusicManager.shared
    @ObservedObject var brightnessManager = BrightnessManager.shared
    @ObservedObject var volumeManager = VolumeManager.shared
    @ObservedObject var screenshotManager = ScreenshotManager.shared
    @ObservedObject var recorderManager = ScreenRecorderManager.shared
    @ObservedObject var translationManager = TranslationManager.shared
    @ObservedObject var calculatorManager = CalculatorManager.shared
    @ObservedObject var converterManager = FileConverterManager.shared
    @ObservedObject var archiveManager = ArchiveManager.shared
    @ObservedObject var transferManager = QuickTransferManager.shared
    @ObservedObject var timerManager = TimerManager.shared
    @ObservedObject var aiQuotaManager = AiQuotaManager.shared
    @ObservedObject var kvmManager = KvmManager.shared
    @ObservedObject var inputSourceManager = InputSourceManager.shared
    @Default(.aiQuotaEnabled) private var quotaEnabled
    @Default(.aiEdgeHudEnabled) private var edgeHudEnabled
    @Default(.aiEdgeHudShowAgents) private var edgeHudShowsAgents
    @ObservedObject var liveActivityHub = LiveActivityHub.shared
    @ObservedObject var quickNotesManager = QuickNotesManager.shared
    @ObservedObject var fileSearchManager = FastFileSearchManager.shared
    @ObservedObject var smartFileManager = SmartFileManager.shared
    @StateObject private var openHoverWatchdog = NotchOpenHoverWatchdog()
    @State private var hoverTask: Task<Void, Never>?
    @State private var isHovering: Bool = false
    @State private var isHoveringClosedActionButton: Bool = false
    @State private var suppressHoverOpenUntil: Date = .distantPast
    @State private var anyDropDebounceTask: Task<Void, Never>?

    @State private var gestureProgress: CGFloat = .zero

    @State private var haptics: Bool = false

    @Namespace var albumArtNamespace

    @Default(.useMusicVisualizer) var useMusicVisualizer

    @Default(.showNotHumanFace) var showNotHumanFace
    @Default(.enableLyrics) var enableLyrics
    @Default(.showClosedNotchLyrics) var showClosedNotchLyrics
    @Default(.closedNotchLyricsWidth) var closedNotchLyricsWidth
    @Default(.lyricsTimeOffset) var lyricsTimeOffset
    @Default(.enableAlbumAmbientGlow) var enableAlbumAmbientGlow
    @Default(.enableLyricsMarquee) var enableLyricsMarquee
    @Default(.enableShadow) var enableShadow

    // Unified Phase 1 interactive spring parameters: snappy micro-bounce on open, crisp zero-overshoot on close
    private let openSpring = Animation.spring(response: 0.34, dampingFraction: 0.80, blendDuration: 0)
    private let closeSpring = Animation.spring(response: 0.34, dampingFraction: 0.98, blendDuration: 0)
    private let animationSpring = Animation.interactiveSpring(response: 0.34, dampingFraction: 0.82, blendDuration: 0)

    private var closedPillHasInteractiveButtons: Bool {
        guard vm.notchState == .closed else { return false }
        if let primary = resolvedLiveSlots.primary {
            if primary.source != .builtin && !primary.actions.isEmpty {
                return true
            }
            if primary.builtinKind == .kvm && kvmManager.isActiveSession {
                return true
            }
            if primary.builtinKind == .recording || primary.builtinKind == .timerCompleted {
                return true
            }
        }
        return shouldCoexistTimerWithMusic
    }

    private let extendedHoverPadding: CGFloat = 30
    private let zeroHeightHoverPadding: CGFloat = 10

    private var shouldPreventAutoCloseForTranslation: Bool {
        Defaults[.keepNotchOpenInTranslation] && coordinator.currentView == .translation
    }

    private var hasNotchKeyboardFocus: Bool {
        translationManager.wantsKeyboardFocus
            || calculatorManager.wantsKeyboardFocus
            || timerManager.wantsKeyboardFocus
            || transferManager.wantsKeyboardFocus
            || archiveManager.wantsKeyboardFocus
            || quickNotesManager.wantsKeyboardFocus
            || fileSearchManager.wantsKeyboardFocus
            || smartFileManager.wantsKeyboardFocus
    }

    private var hasVisiblePopupMenu: Bool {
        NSApp.windows.contains { win in
            win.isVisible && win.level.rawValue >= NSWindow.Level.popUpMenu.rawValue
        }
    }

    private var canAutoCloseOpenNotch: Bool {
        vm.notchState == .open
            && !vm.isBatteryPopoverActive
            && !vm.anyDropZoneTargeting
            && !SharingStateManager.shared.preventNotchClose
            && !hasNotchKeyboardFocus
            && !shouldPreventAutoCloseForTranslation
            && !hasVisiblePopupMenu
            && !NotchInteractionCoordinator.shared.hasAnyLock
            && (NSEvent.pressedMouseButtons & 1) == 0
    }

    private var isMusicLiveActivityShowing: Bool {
        (!coordinator.expandingView.show || coordinator.expandingView.type == .music)
            && vm.notchState == .closed
            && (musicManager.isPlaying || !musicManager.isPlayerIdle)
            && coordinator.musicLiveActivityEnabled
            && !vm.hideOnClosed
    }

    private var shouldCoexistTimerWithMusic: Bool {
        isMusicLiveActivityShowing && timerManager.shouldShowClosedPill && !timerManager.isCountdownCompleted
    }

    private var hasHardwareNotch: Bool {
        (NSScreen.screen(withUUID: coordinator.selectedScreenUUID)?.safeAreaInsets.top ?? 0) > 0
    }

    private var activeBuiltinLiveActivities: [LiveActivityItem] {
        guard vm.notchState == .closed else { return [] }
        var items: [LiveActivityItem] = []

        if recorderManager.isActiveRecording {
            items.append(LiveActivityItem(
                id: "builtin.recording",
                source: .builtin,
                builtinKind: .recording,
                priority: LiveActivityPriority.recording,
                status: .running,
                isIndeterminate: true,
                title: "录屏中",
                icon: "record",
                accentHex: "#EF4444"
            ))
        }

        if kvmManager.isActiveSession || kvmManager.statusBanner != nil {
            let kvmTitle: String = {
                if let banner = kvmManager.statusBanner, !banner.isEmpty { return banner }
                switch kvmManager.phase {
                case .controlling(_, let name): return "正控 \(name)"
                case .waitingBoot(let name): return "等待 \(name) 上线…"
                case .controlledBy(_, let name): return "\(name) 控制中"
                case .idle: return "跨机键鼠"
                }
            }()
            items.append(LiveActivityItem(
                id: "builtin.kvm",
                source: .builtin,
                builtinKind: .kvm,
                priority: LiveActivityPriority.kvm,
                status: .running,
                title: kvmTitle,
                icon: "kvm",
                accentHex: kvmManager.isControllingRemote ? "#22C55E" : "#38BDF8"
            ))
        }

        if recorderManager.isShowingSavedBanner {
            items.append(LiveActivityItem(
                id: "builtin.recordingSaved",
                source: .builtin,
                builtinKind: .recordingSaved,
                priority: LiveActivityPriority.recordingSaved,
                status: .success,
                title: "录屏已保存",
                icon: "check",
                accentHex: "#22C55E"
            ))
        }

        if screenshotManager.isShowingIngestion {
            items.append(LiveActivityItem(
                id: "builtin.screenshot",
                source: .builtin,
                builtinKind: .screenshot,
                priority: LiveActivityPriority.screenshot,
                status: .running,
                title: "截图已收纳",
                icon: "screenshot",
                accentHex: "#38BDF8"
            ))
        }

        if case .converting = converterManager.phase {
            items.append(LiveActivityItem(
                id: "builtin.converter",
                source: .builtin,
                builtinKind: .converter,
                priority: LiveActivityPriority.converter,
                status: .running,
                progress: converterManager.progress,
                title: "格式转换中",
                compactText: "\(Int(round(converterManager.progress * 100)))%",
                icon: "convert",
                accentHex: "#38BDF8"
            ))
        }

        if archiveManager.shouldShowClosedBanner {
            items.append(LiveActivityItem(
                id: "builtin.archive",
                source: .builtin,
                builtinKind: .archive,
                priority: LiveActivityPriority.archive,
                status: archiveManager.isBusy ? .running : .success,
                progress: archiveManager.isBusy ? archiveManager.progress : 1.0,
                title: archiveManager.isBusy ? "归档处理中" : "归档完成",
                compactText: archiveManager.isBusy ? "\(Int(round(archiveManager.progress * 100)))%" : "",
                icon: "archive",
                accentHex: archiveManager.isBusy ? "#38BDF8" : "#22C55E"
            ))
        }

        if transferManager.shouldShowClosedBanner {
            let active = transferManager.activeTransfer
            items.append(LiveActivityItem(
                id: "builtin.transfer",
                source: .builtin,
                builtinKind: .transfer,
                priority: LiveActivityPriority.transfer,
                status: active != nil ? .running : .success,
                progress: active?.progress,
                title: active?.fileName ?? "快传完成",
                compactText: active?.percentageText ?? "",
                icon: "transfer",
                accentHex: active != nil ? "#38BDF8" : "#22C55E"
            ))
        }

        if timerManager.isCountdownCompleted {
            items.append(LiveActivityItem(
                id: "builtin.timerCompleted",
                source: .builtin,
                builtinKind: .timerCompleted,
                priority: LiveActivityPriority.timerCompleted,
                status: .error,
                progress: 1.0,
                title: "倒计时结束",
                icon: "timer",
                accentHex: "#EF4444"
            ))
        }

        if let quotaAlert = aiQuotaManager.lowQuotaBanner {
            items.append(LiveActivityItem(
                id: "builtin.aiLowQuota",
                source: .builtin,
                builtinKind: .aiLowQuota,
                priority: LiveActivityPriority.aiLowQuota,
                status: .error,
                progress: Double(max(0, min(100, quotaAlert.remainingPercent))) / 100.0,
                title: "\(quotaAlert.providerName) 仅剩 \(quotaAlert.remainingPercent)%",
                compactText: "\(quotaAlert.remainingPercent)%",
                icon: "quota",
                accentHex: "#EF4444"
            ))
        }

        if isMusicLiveActivityShowing {
            let title = musicManager.songTitle.isEmpty ? "正在播放" : musicManager.songTitle
            items.append(LiveActivityItem(
                id: "builtin.music",
                source: .builtin,
                builtinKind: .music,
                priority: LiveActivityPriority.music,
                status: .running,
                title: title,
                compactText: musicManager.artistName,
                icon: "music",
                accentHex: "#38BDF8"
            ))
        }

        if timerManager.shouldShowClosedPill && !timerManager.isCountdownCompleted && !vm.hideOnClosed {
            let mode = timerManager.primaryClosedMode()
            items.append(LiveActivityItem(
                id: "builtin.timer",
                source: .builtin,
                builtinKind: .timer,
                priority: LiveActivityPriority.timer,
                status: .running,
                progress: mode == .stopwatch ? timerManager.stopwatchRingProgress() : timerManager.countdownProgress(),
                title: mode == .stopwatch ? "秒表计时中" : "倒计时进行中",
                icon: mode == .stopwatch ? "stopwatch" : "timer",
                accentHex: "#38BDF8"
            ))
        }

        return items
    }

    private var resolvedLiveSlots: LiveActivitySlotState {
        liveActivityHub.resolveSlots(
            builtinItems: activeBuiltinLiveActivities,
            hideAiAgents: quotaEnabled && edgeHudEnabled && edgeHudShowsAgents,
            preserveMusicTimerCoexistence: true
        )
    }

    private var sideBubbleDiameter: CGFloat {
        max(26, min(32, vm.effectiveClosedNotchHeight - 2))
    }

    private var isSideBubbleVisible: Bool {
        vm.notchState == .closed
            && !vm.hideOnClosed
            && !coordinator.helloAnimationRunning
            && resolvedLiveSlots.secondary != nil
            && inputSourceManager.closedNotchBadge == nil
            && !(coordinator.sneakPeek.show && (coordinator.sneakPeek.type != .music) && (coordinator.sneakPeek.type != .battery))
    }

    private var effectiveClosedLyricsWidth: CGFloat {
        let base = min(450, max(220, closedNotchLyricsWidth))
        // Reserve symmetric space for the +8pt trailing circular side bubble inside the 640pt window
        return isSideBubbleVisible ? min(372, max(220, base - 56)) : base
    }

    private var shouldShowAlbumAmbientGlow: Bool {
        enableAlbumAmbientGlow
            && musicManager.isPlaying
            && !vm.hideOnClosed
            && (vm.notchState == .open || resolvedLiveSlots.primary?.builtinKind == .music)
    }

    @ViewBuilder
    private var albumAmbientGlowOverlay: some View {
        let glowColor = Color(nsColor: musicManager.ambientGlowColor)
        let isOpen = vm.notchState == .open
        ZStack {
            // Subtle inner ambient wash strictly clipped inside the island capsule
            LinearGradient(
                colors: [
                    glowColor.opacity(0.0),
                    glowColor.opacity(isOpen ? 0.035 : 0.14),
                    glowColor.opacity(isOpen ? 0.07 : 0.24)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            RadialGradient(
                colors: [
                    glowColor.opacity(isOpen ? 0.08 : 0.22),
                    glowColor.opacity(0.0)
                ],
                center: .leading,
                startRadius: 2,
                endRadius: isOpen ? 220 : 120
            )
            // Hairline inner rim stroke along bottom & sides (1.5pt clipped -> crisp 0.75pt inner rim on 1x & 2x displays)
            currentNotchShape
                .stroke(
                    LinearGradient(
                        colors: [
                            glowColor.opacity(0.18),
                            glowColor.opacity(isOpen ? 0.42 : 0.48),
                            glowColor.opacity(isOpen ? 0.54 : 0.62)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1.5
                )
        }
        .opacity(shouldShowAlbumAmbientGlow ? 1.0 : 0.0)
        .allowsHitTesting(false)
        .animation(.easeInOut(duration: 0.45), value: shouldShowAlbumAmbientGlow)
        .animation(.easeInOut(duration: 0.45), value: musicManager.ambientGlowColor)
    }

    private var shouldShowClosedNotchLyrics: Bool {
        !hasHardwareNotch
        && vm.notchState == .closed
        && musicManager.isPlaying
        && !vm.hideOnClosed
        && enableLyrics
        && showClosedNotchLyrics
        && !musicManager.syncedLyrics.isEmpty
        && !(coordinator.expandingView.show && coordinator.expandingView.type == .music && Defaults[.sneakPeekStyles] == .inline)
    }

    private var topCornerRadius: CGFloat {
       ((vm.notchState == .open) && Defaults[.cornerRadiusScaling])
                ? cornerRadiusInsets.opened.top
                : cornerRadiusInsets.closed.top
    }

    private var currentNotchShape: NotchShape {
        NotchShape(
            topCornerRadius: topCornerRadius,
            bottomCornerRadius: ((vm.notchState == .open) && Defaults[.cornerRadiusScaling])
                ? cornerRadiusInsets.opened.bottom
                : cornerRadiusInsets.closed.bottom
        )
    }

    private var computedChinWidth: CGFloat {
        var chinWidth: CGFloat = vm.closedNotchSize.width

        if inputSourceManager.closedNotchBadge != nil && vm.notchState == .closed {
            chinWidth += 78
        } else if vm.notchState == .closed, let primary = resolvedLiveSlots.primary {
            if primary.source != .builtin {
                chinWidth += 136
            } else {
                switch primary.builtinKind {
                case .recording:
                    chinWidth += 110
                case .kvm:
                    chinWidth += 136
                case .recordingSaved:
                    chinWidth += 116
                case .screenshot:
                    chinWidth += 126
                case .converter:
                    chinWidth += 90
                case .archive:
                    chinWidth += 110
                case .transfer:
                    chinWidth += 96
                case .timerCompleted:
                    chinWidth += 140
                case .aiLowQuota:
                    chinWidth += 126
                case .music:
                    chinWidth += (2 * max(0, vm.effectiveClosedNotchHeight - 12) + 20)
                    if shouldShowClosedNotchLyrics {
                        chinWidth += max(0, effectiveClosedLyricsWidth - vm.closedNotchSize.width)
                    }
                    if shouldCoexistTimerWithMusic {
                        chinWidth += 64
                    }
                case .timer:
                    chinWidth += 86
                case .none:
                    break
                }
            }
        } else if !aiQuotaManager.idleMiniRingSnapshots.isEmpty && vm.notchState == .closed && !vm.hideOnClosed {
            chinWidth += CGFloat(aiQuotaManager.idleMiniRingSnapshots.count * 38)
        } else if !coordinator.expandingView.show && vm.notchState == .closed
            && (!musicManager.isPlaying && musicManager.isPlayerIdle) && Defaults[.showNotHumanFace]
            && !vm.hideOnClosed
        {
            chinWidth += (2 * max(0, vm.effectiveClosedNotchHeight - 12) + 20)
        }

        return chinWidth
    }

    var body: some View {
        // Calculate scale based on gesture progress only
        let gestureScale: CGFloat = {
            guard gestureProgress != 0 else { return 1.0 }
            let scaleFactor = 1.0 + gestureProgress * 0.01
            return max(0.6, scaleFactor)
        }()
        
        let slots = resolvedLiveSlots
        let showSideBubble = isSideBubbleVisible

        ZStack(alignment: .top) {
            HStack(alignment: .top, spacing: 8) {
                // Symmetric invisible left counterweight keeps MainPill locked to exact horizontal center
                // (never shifts hardware notch), while strictly preserving alpha==0 click-through.
                if showSideBubble {
                    Color.clear
                        .frame(width: sideBubbleDiameter, height: 1)
                        .allowsHitTesting(false)
                }

                VStack(spacing: 0) {
                    let openHorizontalInset = topCornerRadius + 12
                    let mainLayout = NotchLayout(slots: slots)
                        .frame(
                            maxWidth: vm.notchState == .open ? .infinity : nil,
                            maxHeight: vm.notchState == .open ? .infinity : nil,
                            alignment: .top
                        )
                        .padding(
                            .horizontal,
                            vm.notchState == .open ? openHorizontalInset : cornerRadiusInsets.closed.bottom
                        )
                        .padding(.bottom, vm.notchState == .open ? 12 : 0)
                        .frame(
                            width: vm.notchState == .open ? vm.notchSize.width : nil,
                            height: vm.notchState == .open ? vm.notchSize.height : nil,
                            alignment: .top
                        )
                        .background(vm.notchState == .open ? IslandStyle.shell : Color.black)
                        .overlay {
                            albumAmbientGlowOverlay
                        }
                        .overlay {
                            if !shouldShowAlbumAmbientGlow {
                                currentNotchShape
                                    .stroke(
                                        LinearGradient(
                                            colors: [
                                                Color.white.opacity(0.08),
                                                Color.white.opacity(vm.notchState == .open ? 0.16 : 0.12),
                                                Color.white.opacity(vm.notchState == .open ? 0.20 : 0.14)
                                            ],
                                            startPoint: .top,
                                            endPoint: .bottom
                                        ),
                                        lineWidth: 1.4
                                    )
                            }
                        }
                        .clipShape(currentNotchShape)
                        .overlay(alignment: .top) {
                            Rectangle()
                                .fill(.black)
                                .frame(height: 1.5)
                                .padding(.horizontal, topCornerRadius)
                        }
                        .shadow(
                            color: ((vm.notchState == .open || isHovering) && enableShadow)
                                ? .black.opacity(vm.notchState == .open ? 0.40 : 0.68) : .clear,
                            radius: Defaults[.cornerRadiusScaling] ? 8 : 5,
                            x: 0,
                            y: 4
                        )
                        .padding(
                            .bottom,
                            vm.effectiveClosedNotchHeight == 0 ? 10 : 0
                        )
                    
                    mainLayout
                        .animation(vm.notchState == .open ? openSpring : closeSpring, value: vm.notchState)
                        .animation(.spring(response: 0.34, dampingFraction: 0.84), value: gestureProgress)
                        .contentShape(Rectangle())
                        .onHover { hovering in
                            handleHover(hovering)
                        }
                        // Keep mainLayout's identity through the original open/close spring.
                        // When open, only descendants should handle pointer gestures.
                        .gesture(
                            TapGesture().onEnded {
                                guard vm.notchState == .closed else { return }
                                if let primary = slots.primary {
                                    openActivityDetail(primary)
                                } else if !aiQuotaManager.idleMiniRingSnapshots.isEmpty {
                                    aiQuotaManager.activeDeckSubMode = .aiQuota
                                    coordinator.currentView = .mediaDeck
                                    doOpen()
                                } else {
                                    doOpen()
                                }
                            },
                            including: vm.notchState == .closed ? .all : .subviews
                        )
                        .panGesture(direction: .down, enabled: Defaults[.enableGestures] && vm.notchState == .closed) { translation, phase in
                            handleDownGesture(translation: translation, phase: phase)
                        }
                        .panGesture(
                            direction: .up,
                            enabled: Defaults[.closeGestureEnabled] && Defaults[.enableGestures] && vm.notchState == .open,
                            includeMouseDrag: false
                        ) { translation, phase in
                            handleUpGesture(translation: translation, phase: phase)
                        }
                        .onReceive(NotificationCenter.default.publisher(for: .sharingDidFinish)) { _ in
                            NotchInteractionCoordinator.shared.setLock(.fileDrag, active: false)
                            reconcileOpenPointerState(delayMs: NotchInteractionCoordinator.unifiedLeaveToleranceMs)
                        }
                        .onChange(of: vm.notchState) { _, newState in
                            if newState == .closed {
                                openHoverWatchdog.stop()
                                NotchInteractionCoordinator.shared.markNotchClosed()
                                NotchInteractionCoordinator.shared.onAllLocksReleased = nil
                                hoverTask?.cancel()
                                hoverTask = nil
                                isHoveringClosedActionButton = false
                                if isHovering {
                                    withAnimation(closeSpring) {
                                        isHovering = false
                                    }
                                }
                            } else {
                                isHoveringClosedActionButton = false
                                NotchInteractionCoordinator.shared.markNotchOpened()
                                NotchInteractionCoordinator.shared.onAllLocksReleased = {
                                    reconcileOpenPointerState(delayMs: NotchInteractionCoordinator.unifiedLeaveToleranceMs)
                                }
                                openHoverWatchdog.start(
                                    onPointerCheck: {
                                        reconcileOpenPointerState(delayMs: NotchInteractionCoordinator.unifiedLeaveToleranceMs)
                                    },
                                    onOutsideClick: {
                                        handleOutsideClickWhileOpen()
                                    },
                                    onEscapeClose: {
                                        handleEscapeKeyWhileOpen()
                                    }
                                )
                            }
                        }
                        .onDisappear {
                            openHoverWatchdog.stop()
                            NotchInteractionCoordinator.shared.stopHoverCandidateSampling()
                        }
                        .onChange(of: vm.isBatteryPopoverActive) { _, active in
                            NotchInteractionCoordinator.shared.setLock(.popover, active: active)
                            if !active {
                                reconcileOpenPointerState(delayMs: NotchInteractionCoordinator.unifiedLeaveToleranceMs)
                            }
                        }
                        .sensoryFeedback(.alignment, trigger: haptics)
                        .contextMenu {
                            Button("设置") {
                                DispatchQueue.main.async {
                                    SettingsWindowController.shared.showWindow()
                                }
                            }
                            .keyboardShortcut(KeyEquivalent(","), modifiers: .command)
                        }
                    if vm.chinHeight > 0 {
                        Rectangle()
                            .fill(Color.black.opacity(0.01))
                            .frame(width: computedChinWidth, height: vm.chinHeight)
                    }
                }

                // Independent iOS-style trailing circular side bubble (hover isolated from mainLayout!)
                if showSideBubble, let secondary = slots.secondary {
                    LiveActivitySideBubbleView(
                        item: secondary,
                        diameter: sideBubbleDiameter,
                        queuedCount: slots.queuedSecondary.count,
                        albumArt: secondary.builtinKind == .music ? musicManager.albumArt : nil,
                        onTap: {
                            handleSideBubbleTap(secondary, slots: slots)
                        },
                        onSwapToPrimary: {
                            withAnimation(.spring(response: 0.36, dampingFraction: 0.8)) {
                                liveActivityHub.swapPrimaryWithSecondary(slots: slots)
                            }
                        },
                        onCycleNext: { step in
                            withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
                                liveActivityHub.cycleSecondary(step: step, queueCount: slots.queuedSecondary.count)
                            }
                        },
                        onDismiss: secondary.dismissible ? {
                            withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) {
                                liveActivityHub.dismissActivity(secondary)
                            }
                        } : nil
                    )
                    .padding(.top, max(0, (vm.effectiveClosedNotchHeight - sideBubbleDiameter) / 2))
                }
            }
        }
        .padding(.bottom, 8)
        .frame(width: windowSize.width, height: windowSize.height, alignment: .top)
        .conditionalModifier(gestureProgress != 0) { view in
            view.scaleEffect(
                x: gestureScale,
                y: gestureScale,
                anchor: .top
            )
        }
        .background(dragDetector)
        .preferredColorScheme(.dark)
        .environmentObject(vm)
        .modifier(AppleTranslationNotchModifier())
        .onChange(of: hasNotchKeyboardFocus) { _, focused in
            NotchInteractionCoordinator.shared.setLock(.textEditing, active: focused)
            if !focused {
                reconcileOpenPointerState(delayMs: NotchInteractionCoordinator.unifiedLeaveToleranceMs)
            }
        }
        .onChange(of: enableAlbumAmbientGlow) { _, enabled in
            if enabled {
                musicManager.extractAmbientGlowColor()
            }
        }
        .onChange(of: screenshotManager.latestIngestedItem) { _, newItem in
            if newItem != nil && vm.notchState == .open {
                withAnimation(.smooth) {
                    Defaults[.captureTabSubMode] = "screenshots"
                    coordinator.currentView = .screenshots
                }
            }
        }
        .onChange(of: vm.anyDropZoneTargeting) { _, isTargeted in
            anyDropDebounceTask?.cancel()

            if isTargeted {
                if vm.notchState == .closed {
                    if coordinator.currentView != .converter && coordinator.currentView != .transfer {
                        coordinator.currentView = .shelf
                    }
                    doOpen()
                }
                return
            }

            anyDropDebounceTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(550))
                guard !Task.isCancelled else { return }

                // Never slam the notch shut while the user is still holding down the mouse button dragging a file!
                if (NSEvent.pressedMouseButtons & 1) != 0 {
                    return
                }

                if vm.dropEvent {
                    vm.dropEvent = false
                    return
                }

                vm.dropEvent = false
                if !SharingStateManager.shared.preventNotchClose && !shouldPreventAutoCloseForTranslation && !isHovering && !hasNotchKeyboardFocus {
                    vm.close()
                }
            }
        }
    }

    private func handleSideBubbleTap(_ item: LiveActivityItem, slots: LiveActivitySlotState) {
        let shouldOpenDirectly: Bool = {
            if item.status == .waiting || item.status == .error || item.status == .success {
                return true
            }
            switch item.builtinKind {
            case .aiLowQuota, .recordingSaved, .screenshot, .timerCompleted:
                return true
            default:
                return false
            }
        }()

        if shouldOpenDirectly {
            openActivityDetail(item)
        } else {
            withAnimation(.spring(response: 0.36, dampingFraction: 0.8)) {
                liveActivityHub.swapPrimaryWithSecondary(slots: slots)
            }
        }
    }

    private func openActivityDetail(_ item: LiveActivityItem) {
        if item.source != .builtin {
            if Defaults[.aiQuotaEnabled] {
                aiQuotaManager.activeDeckSubMode = .aiQuota
                aiQuotaManager.deckViewMode = .live
                coordinator.currentView = .mediaDeck
            }
            doOpen()
            return
        }

        switch item.builtinKind {
        case .recording:
            Defaults[.captureTabSubMode] = "recording"
            coordinator.currentView = .screenshots
        case .recordingSaved:
            recorderManager.dismissSavedBanner()
            Defaults[.captureTabSubMode] = "recording"
            coordinator.currentView = .screenshots
        case .screenshot:
            screenshotManager.dismissIngestionImmediately()
            Defaults[.captureTabSubMode] = "screenshots"
            coordinator.currentView = .screenshots
        case .kvm:
            aiQuotaManager.activeDeckSubMode = .controls
            coordinator.currentView = .mediaDeck
        case .converter:
            converterManager.activeSubMode = .convert
            coordinator.currentView = .converter
        case .archive:
            archiveManager.dismissClosedDoneBanner()
            converterManager.activeSubMode = .archive
            coordinator.currentView = .converter
        case .transfer:
            coordinator.currentView = .transfer
        case .timerCompleted, .timer:
            calculatorManager.activeSubTab = .timer
            coordinator.currentView = .calculator
        case .aiLowQuota:
            aiQuotaManager.dismissLowQuotaBanner()
            aiQuotaManager.activeDeckSubMode = .aiQuota
            coordinator.currentView = .mediaDeck
        case .music:
            coordinator.currentView = .home
        case .none:
            break
        }
        doOpen()
    }

    @ViewBuilder
    func NotchLayout(slots: LiveActivitySlotState) -> some View {
        VStack(alignment: .leading) {
            VStack(alignment: .leading) {
                if coordinator.helloAnimationRunning {
                    Spacer()
                    HelloAnimation(onFinish: {
                        vm.closeHello()
                    }).frame(
                        width: getClosedNotchSize().width,
                        height: 80
                    )
                    .padding(.top, 40)
                    Spacer()
                } else {
                    if let lang = inputSourceManager.closedNotchBadge, vm.notchState == .closed {
                        InputSourceClosedBanner(language: lang)
                            .transition(.opacity)
                    } else if coordinator.sneakPeek.show && Defaults[.inlineHUD] && (coordinator.sneakPeek.type != .music) && (coordinator.sneakPeek.type != .battery) && vm.notchState == .closed {
                        InlineHUD(type: $coordinator.sneakPeek.type, value: $coordinator.sneakPeek.value, icon: $coordinator.sneakPeek.icon, hoverAnimation: $isHovering, gestureProgress: $gestureProgress)
                            .transition(.opacity)
                    } else if vm.notchState == .closed, let primary = slots.primary {
                        if primary.source != .builtin {
                            ExternalLiveActivityPillView(
                                item: primary,
                                pillHeight: vm.effectiveClosedNotchHeight,
                                onButtonHoverChanged: { hovering in
                                    handleClosedActionButtonHover(hovering)
                                }
                            ) { action in
                                handleClosedActionButtonClicked()
                                liveActivityHub.performAction(action, activityId: primary.id)
                            }
                            .transition(.opacity)
                        } else {
                            switch primary.builtinKind {
                            case .recording:
                                RecordingLiveBanner(
                                    onButtonHoverChanged: { hovering in
                                        handleClosedActionButtonHover(hovering)
                                    },
                                    onButtonClicked: {
                                        handleClosedActionButtonClicked()
                                    }
                                )
                                .transition(.opacity)
                            case .kvm:
                                KvmLiveBanner()
                                    .transition(.opacity)
                            case .recordingSaved:
                                RecordingSavedBanner()
                                    .transition(.opacity)
                            case .screenshot:
                                ScreenshotIngestionBanner()
                                    .transition(.opacity)
                            case .converter:
                                ConverterProgressBanner()
                                    .transition(.opacity)
                            case .archive:
                                ArchiveProgressBanner()
                                    .transition(.opacity)
                            case .transfer:
                                QuickTransferProgressBanner()
                                    .transition(.opacity)
                            case .timerCompleted:
                                TimerClosedBanner(
                                    hasHardwareNotch: hasHardwareNotch,
                                    onButtonHoverChanged: { hovering in
                                        handleClosedActionButtonHover(hovering)
                                    },
                                    onButtonClicked: {
                                        handleClosedActionButtonClicked()
                                    }
                                )
                                .transition(.opacity)
                            case .aiLowQuota:
                                if let quotaAlert = aiQuotaManager.lowQuotaBanner {
                                    AiQuotaClosedAlertBanner(alert: quotaAlert)
                                        .transition(.opacity)
                                }
                            case .music:
                                MusicLiveActivity()
                                    .frame(alignment: .center)
                            case .timer:
                                TimerClosedBanner(hasHardwareNotch: hasHardwareNotch)
                                    .transition(.opacity)
                            case .none:
                                Rectangle().fill(.clear).frame(width: vm.closedNotchSize.width - 20, height: vm.effectiveClosedNotchHeight)
                            }
                        }
                    } else if !aiQuotaManager.idleMiniRingSnapshots.isEmpty && vm.notchState == .closed && !vm.hideOnClosed {
                        AiQuotaIdleRingsBanner(
                            items: aiQuotaManager.idleMiniRingSnapshots,
                            alertThreshold: Double(Defaults[.aiQuotaAlertThreshold])
                        )
                        .transition(.opacity)
                    } else if !coordinator.expandingView.show && vm.notchState == .closed && (!musicManager.isPlaying && musicManager.isPlayerIdle) && Defaults[.showNotHumanFace] && !vm.hideOnClosed  {
                        BoringFaceAnimation()
                    } else if vm.notchState == .open {
                        BoringHeader()
                            .frame(maxWidth: .infinity)
                            .frame(height: max(24, vm.effectiveClosedNotchHeight))
                            .opacity(gestureProgress != 0 ? 1.0 - min(abs(gestureProgress) * 0.1, 0.3) : 1.0)
                    } else {
                        Rectangle().fill(.clear).frame(width: vm.closedNotchSize.width - 20, height: vm.effectiveClosedNotchHeight)
                    }

                      if coordinator.sneakPeek.show {
                          if (coordinator.sneakPeek.type != .music) && (coordinator.sneakPeek.type != .battery) && !Defaults[.inlineHUD] && vm.notchState == .closed {
                              SystemEventIndicatorModifier(
                                  eventType: $coordinator.sneakPeek.type,
                                  value: $coordinator.sneakPeek.value,
                                  icon: $coordinator.sneakPeek.icon,
                                  sendEventBack: { newVal in
                                      switch coordinator.sneakPeek.type {
                                      case .volume:
                                          VolumeManager.shared.setAbsolute(Float32(newVal))
                                      case .brightness:
                                          BrightnessManager.shared.setAbsolute(value: Float32(newVal))
                                      default:
                                          break
                                      }
                                  }
                              )
                              .padding(.bottom, 10)
                              .padding(.leading, 4)
                              .padding(.trailing, 8)
                          }
                          // Old sneak peek music
                          else if coordinator.sneakPeek.type == .music {
                              if vm.notchState == .closed && !vm.hideOnClosed && Defaults[.sneakPeekStyles] == .standard {
                                  HStack(alignment: .center) {
                                      Image(systemName: "music.note")
                                      GeometryReader { geo in
                                          MarqueeText(.constant(musicManager.songTitle + " - " + musicManager.artistName),  textColor: Defaults[.playerColorTinting] ? Color(nsColor: musicManager.avgColor).ensureMinimumBrightness(factor: 0.6) : .gray, minDuration: 1, frameWidth: geo.size.width)
                                      }
                                  }
                                  .foregroundStyle(.gray)
                                  .padding(.bottom, 10)
                              }
                          }
                      }
                  }
              }
              .conditionalModifier((coordinator.sneakPeek.show && (coordinator.sneakPeek.type == .music) && vm.notchState == .closed && !vm.hideOnClosed && Defaults[.sneakPeekStyles] == .standard) || (coordinator.sneakPeek.show && (coordinator.sneakPeek.type != .music) && (vm.notchState == .closed))) { view in
                  view
                      .fixedSize()
              }
              .zIndex(2)
            if vm.notchState == .open {
                VStack {
                    switch coordinator.currentView {
                    case .home:
                        NotchHomeView(albumArtNamespace: albumArtNamespace)
                    case .shelf:
                        ShelfView()
                    case .screenshots:
                        ScreenshotsView()
                    case .translation:
                        TranslationView()
                    case .clipboard:
                        ClipboardView()
                    case .calculator:
                        CalculatorView()
                    case .converter:
                        FileConverterView()
                    case .transfer:
                        QuickTransferView()
                    case .mediaDeck:
                        MediaDeckView()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .overlay(alignment: .bottom) {
                    ActionFeedbackInlineBanner()
                        .padding(.horizontal, 12)
                        .padding(.bottom, 4)
                }
                .id(coordinator.currentView)
                .transition(.opacity)
                .animation(.easeOut(duration: 0.16), value: coordinator.currentView)
                .zIndex(1)
                .allowsHitTesting(vm.notchState == .open)
                .opacity(gestureProgress != 0 ? 1.0 - min(abs(gestureProgress) * 0.1, 0.3) : 1.0)
            }
        }
        .onDrop(
            of: DropInfo.lingyuAcceptedDropTypes,
            delegate: NotchUniversalDropDelegate(
                isTargeted: $vm.generalDropTargeting,
                currentView: coordinator.currentView,
                onPerformFallbackDrop: { providers in
                    vm.dropEvent = true
                    if coordinator.currentView == .converter {
                        let preferred = FileConverterManager.shared.preferredModeForDrop()
                        FileConverterManager.shared.clearDragHoverState()
                        return FileConverterManager.shared.handleDroppedProviders(providers, preferredMode: preferred)
                    } else if coordinator.currentView == .transfer {
                        return QuickTransferManager.shared.handleDroppedProviders(providers)
                    } else {
                        if coordinator.currentView != .shelf {
                            withAnimation(.smooth) {
                                coordinator.currentView = .shelf
                            }
                        }
                        ShelfStateViewModel.shared.load(providers)
                        return true
                    }
                }
            )
        )
    }

    @ViewBuilder
    func KvmLiveBanner() -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(kvmManager.isControllingRemote ? Color.green : Color.cyan)
                .frame(width: 7, height: 7)

            let title: String = {
                if let banner = kvmManager.statusBanner, !banner.isEmpty {
                    return banner
                }
                switch kvmManager.phase {
                case .controlling(_, let name): return "正控 \(name)"
                case .waitingBoot(let name): return "等待 \(name) 上线…"
                case .controlledBy(_, let name): return "\(name) 控制中"
                case .idle: return ""
                }
            }()

            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .truncationMode(.tail)

            if kvmManager.isActiveSession {
                Button {
                    handleClosedActionButtonClicked()
                    kvmManager.releaseControlOnly()
                } label: {
                    Text(kvmManager.isControllingRemote ? "归还" : "释放")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.green.opacity(0.75)))
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 3)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
                .onHover { hovering in
                    handleClosedActionButtonHover(hovering)
                }
            }
        }
        .padding(.horizontal, 10)
        .frame(height: vm.effectiveClosedNotchHeight, alignment: .center)
    }

    @ViewBuilder
    func InputSourceClosedBanner(language: InputTargetLanguage) -> some View {
        let isChinese = language == .chinese
        let badgeColor = isChinese
            ? Color(red: 0.98, green: 0.62, blue: 0.16)
            : Color(red: 0.25, green: 0.76, blue: 0.98)

        HStack(spacing: 8) {
            Circle()
                .fill(badgeColor)
                .frame(width: 7, height: 7)

            Text(language.shortBadge)
                .font(.system(size: 11, weight: .bold, design: .rounded))
                .foregroundStyle(.black)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(Capsule().fill(badgeColor))

            Text(isChinese ? "中文输入" : "English")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .frame(height: vm.effectiveClosedNotchHeight, alignment: .center)
    }

    @ViewBuilder
    func BoringFaceAnimation() -> some View {
        HStack {
            HStack {
                Rectangle()
                    .fill(.clear)
                    .frame(
                        width: max(0, vm.effectiveClosedNotchHeight - 12),
                        height: max(0, vm.effectiveClosedNotchHeight - 12)
                    )
                Rectangle()
                    .fill(.black)
                    .frame(width: vm.closedNotchSize.width - 20)
                MinimalFaceFeatures()
            }
        }.frame(
            height: vm.effectiveClosedNotchHeight,
            alignment: .center
        )
    }

    @ViewBuilder
    func MusicLiveActivity() -> some View {
        HStack {
            Image(nsImage: musicManager.albumArt)
                .resizable()
                .clipped()
                .clipShape(
                    RoundedRectangle(
                        cornerRadius: MusicPlayerImageSizes.cornerRadiusInset.closed)
                )
                .matchedGeometryEffect(id: "albumArt", in: albumArtNamespace)
                .frame(
                    width: max(0, vm.effectiveClosedNotchHeight - 12),
                    height: max(0, vm.effectiveClosedNotchHeight - 12)
                )

            Rectangle()
                .fill(.black)
                .overlay(
                    Group {
                        if coordinator.expandingView.show
                            && coordinator.expandingView.type == .music
                            && Defaults[.sneakPeekStyles] == .inline
                        {
                            HStack(alignment: .center) {
                                MarqueeText(
                                    .constant(musicManager.songTitle),
                                    textColor: Defaults[.coloredSpectrogram]
                                        ? Color(nsColor: musicManager.avgColor) : Color.gray,
                                    minDuration: 0.4,
                                    frameWidth: 100
                                )
                                Spacer(minLength: vm.closedNotchSize.width)
                                Text(musicManager.artistName)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .foregroundStyle(
                                        Defaults[.coloredSpectrogram]
                                            ? Color(nsColor: musicManager.avgColor)
                                            : Color.gray
                                    )
                            }
                        } else if shouldShowClosedNotchLyrics {
                            ClosedNotchSyncedLyricsView(
                                containerWidth: max(120, effectiveClosedLyricsWidth - 16),
                                lyricsTimeOffset: lyricsTimeOffset,
                                marqueeEnabled: enableLyricsMarquee,
                                isActive: vm.notchState == .closed
                            )
                        }
                    }
                )
                .frame(
                    width: (coordinator.expandingView.show
                        && coordinator.expandingView.type == .music
                        && Defaults[.sneakPeekStyles] == .inline)
                        ? 380
                        : (shouldShowClosedNotchLyrics
                            ? effectiveClosedLyricsWidth
                            : vm.closedNotchSize.width + -cornerRadiusInsets.closed.top)
                )
                .animation(.spring(response: 0.34, dampingFraction: 0.84), value: shouldShowClosedNotchLyrics)
                .animation(.spring(response: 0.34, dampingFraction: 0.84), value: effectiveClosedLyricsWidth)

            if shouldCoexistTimerWithMusic {
                TimerCoexistenceChip {
                    handleClosedActionButtonClicked()
                    calculatorManager.activeSubTab = .timer
                    coordinator.currentView = .calculator
                    doOpen()
                }
                .padding(.horizontal, 2)
                .padding(.vertical, 3)
                .contentShape(Rectangle())
                .onHover { hovering in
                    handleClosedActionButtonHover(hovering)
                }
                .transition(.scale(scale: 0.88).combined(with: .opacity))
            } else {
                HStack {
                    if useMusicVisualizer {
                        Rectangle()
                            .fill(
                                Defaults[.coloredSpectrogram]
                                    ? Color(nsColor: musicManager.avgColor).gradient
                                    : Color.gray.gradient
                            )
                            .frame(width: 50, alignment: .center)
                            .matchedGeometryEffect(id: "spectrum", in: albumArtNamespace)
                            .mask {
                                AudioSpectrumView(isPlaying: $musicManager.isPlaying)
                                    .frame(width: 16, height: 12)
                            }
                    } else {
                        LottieAnimationContainer()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .frame(
                    width: max(
                        0,
                        vm.effectiveClosedNotchHeight - 12
                            + gestureProgress / 2
                    ),
                    height: max(
                        0,
                        vm.effectiveClosedNotchHeight - 12
                    ),
                    alignment: .center
                )
            }
        }
        .frame(
            height: vm.effectiveClosedNotchHeight,
            alignment: .center
        )
    }

    @ViewBuilder
    var dragDetector: some View {
        if Defaults[.boringShelf] && vm.notchState == .closed {
            // Keep alpha strictly 0 (Color.clear) on the full 640x210 window when closed:
            // any non-zero alpha (even 0.001) makes macOS WindowServer swallow clicks/hovers
            // across the entire expanded-notch rectangle behind the collapsed pill.
            // Global file drags are detected by DragDetector which opens the solid notch before drop,
            // and NotchLayout itself also handles direct drops on the closed pill.
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onDrop(
                    of: DropInfo.lingyuAcceptedDropTypes,
                    delegate: LingYuFileDropDelegate(isTargeted: $vm.dragDetectorTargeting, rejectInternalDrag: true) { providers in
                        vm.dropEvent = true
                        if coordinator.currentView == .converter {
                            return FileConverterManager.shared.handleDroppedProviders(providers)
                        } else if coordinator.currentView == .transfer {
                            return QuickTransferManager.shared.handleDroppedProviders(providers)
                        }
                        if coordinator.currentView != .shelf {
                            withAnimation(.smooth) {
                                coordinator.currentView = .shelf
                            }
                        }
                        ShelfStateViewModel.shared.load(providers)
                        return true
                    }
                )
        } else {
            EmptyView()
        }
    }

    private func doOpen() {
        if screenshotManager.isShowingIngestion {
            screenshotManager.dismissIngestionImmediately()
            coordinator.currentView = .screenshots
        }
        withAnimation(openSpring) {
            vm.open()
        }
    }

    // MARK: - Hover Management (Plan A: Button Hover Suppression + Relaxed Delay + Post-Click Debounce)

    private func handleClosedActionButtonHover(_ hovering: Bool) {
        isHoveringClosedActionButton = hovering
        if hovering {
            // Immediately cancel pending hover-open so the user can click quick buttons calmly
            hoverTask?.cancel()
            hoverTask = nil
        } else if isHovering && vm.notchState == .closed && Defaults[.openNotchOnHover] && Date() >= suppressHoverOpenUntil {
            scheduleHoverOpen(delay: max(Defaults[.minimumHoverDuration], 0.48))
        }
    }

    private func handleClosedActionButtonClicked() {
        hoverTask?.cancel()
        hoverTask = nil
        suppressHoverOpenUntil = Date().addingTimeInterval(0.60)
    }

    private func scheduleHoverOpen(delay: TimeInterval) {
        hoverTask?.cancel()
        let clampedDelay = max(0, delay)
        if clampedDelay <= 0.001 {
            // Respect user's explicit 0s immediate hover-open preference
            NotchInteractionCoordinator.shared.stopHoverCandidateSampling()
            guard vm.notchState == .closed,
                  isHovering,
                  !isHoveringClosedActionButton,
                  Date() >= suppressHoverOpenUntil,
                  !coordinator.sneakPeek.show else { return }
            doOpen()
            return
        }

        NotchInteractionCoordinator.shared.beginHoverCandidateSampling()
        hoverTask = Task {
            try? await Task.sleep(for: .seconds(clampedDelay))
            guard !Task.isCancelled else {
                await MainActor.run { NotchInteractionCoordinator.shared.stopHoverCandidateSampling() }
                return
            }

            // Up to 2 brief stability checks if the user is sweeping horizontally across top bar
            var attempts = 0
            while !Task.isCancelled {
                let decision: NotchHoverIntentDecision? = await MainActor.run {
                    guard self.vm.notchState == .closed,
                          self.isHovering,
                          !self.isHoveringClosedActionButton,
                          Date() >= self.suppressHoverOpenUntil,
                          !self.coordinator.sneakPeek.show else {
                        NotchInteractionCoordinator.shared.stopHoverCandidateSampling()
                        return nil
                    }
                    return NotchInteractionCoordinator.shared.evaluateHoverIntent()
                }
                guard let decision else { return }
                switch decision {
                case .readyToOpen:
                    await MainActor.run {
                        NotchInteractionCoordinator.shared.stopHoverCandidateSampling()
                        guard self.vm.notchState == .closed,
                              self.isHovering,
                              !self.isHoveringClosedActionButton,
                              Date() >= self.suppressHoverOpenUntil,
                              !self.coordinator.sneakPeek.show else { return }
                        self.doOpen()
                    }
                    return
                case .deferForStability(let waitMs):
                    attempts += 1
                    if attempts > 3 {
                        await MainActor.run {
                            NotchInteractionCoordinator.shared.stopHoverCandidateSampling()
                        }
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(waitMs))
                }
            }
        }
    }

    private func handleHover(_ hovering: Bool) {
        if coordinator.firstLaunch { return }
        if hovering {
            hoverTask?.cancel()
            hoverTask = nil
            withAnimation(animationSpring) {
                isHovering = true
            }
            
            if vm.notchState == .closed && Defaults[.enableHaptics] {
                haptics.toggle()
            }
            
            guard vm.notchState == .closed,
                  !coordinator.sneakPeek.show,
                  !(recorderManager.isActiveRecording && Defaults[.hideFromScreenRecording]),
                  !isHoveringClosedActionButton,
                  Date() >= suppressHoverOpenUntil,
                  Defaults[.openNotchOnHover] else { return }

            // When collapsed pill contains interactive buttons, relax hover-open delay to ~480ms
            // so moving across the text to reach the right-side button never pops the island prematurely.
            let delay = closedPillHasInteractiveButtons
                ? max(Defaults[.minimumHoverDuration], 0.48)
                : Defaults[.minimumHoverDuration]
            scheduleHoverOpen(delay: delay)
        } else {
            NotchInteractionCoordinator.shared.stopHoverCandidateSampling()
            isHoveringClosedActionButton = false
            if vm.notchState == .closed {
                hoverTask?.cancel()
                hoverTask = nil
                withAnimation(closeSpring) {
                    isHovering = false
                }
            } else {
                // Start unified 200ms leave tolerance once; do not restart if already counting down
                if hoverTask == nil {
                    scheduleOpenAutoClose(delayMs: NotchInteractionCoordinator.unifiedLeaveToleranceMs)
                }
            }
        }
    }

    private func scheduleOpenAutoClose(delayMs: Int) {
        hoverTask?.cancel()
        let generation = NotchInteractionCoordinator.shared.openSessionGeneration
        hoverTask = Task {
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard !Task.isCancelled else { return }

            await MainActor.run {
                guard generation == NotchInteractionCoordinator.shared.openSessionGeneration else {
                    self.hoverTask = nil
                    return
                }
                if self.vm.notchState == .open && self.vm.isMouseInsideOpenNotch(margin: 14) {
                    self.hoverTask = nil
                    return
                }
                if !self.canAutoCloseOpenNotch {
                    self.hoverTask = nil
                    return
                }
                withAnimation(self.closeSpring) {
                    self.isHovering = false
                    self.vm.close()
                }
                self.hoverTask = nil
            }
        }
    }

    private func reconcileOpenPointerState(delayMs: Int) {
        guard vm.notchState == .open else { return }
        if vm.isMouseInsideOpenNotch(margin: 14) {
            hoverTask?.cancel()
            hoverTask = nil
            if !isHovering {
                withAnimation(animationSpring) {
                    isHovering = true
                }
            }
            return
        }
        if isHovering {
            withAnimation(closeSpring) {
                isHovering = false
            }
        }
        guard canAutoCloseOpenNotch else { return }
        // Start leave tolerance timer once on exit; continued outside movement never extends it
        if hoverTask == nil {
            scheduleOpenAutoClose(delayMs: delayMs)
        }
    }

    private func handleOutsideClickWhileOpen() {
        guard vm.notchState == .open else { return }
        guard !vm.isMouseInsideOpenNotch(margin: 10) else { return }
        guard !SharingStateManager.shared.preventNotchClose,
              !vm.isBatteryPopoverActive,
              !hasVisiblePopupMenu,
              !NotchInteractionCoordinator.shared.hasActiveImeComposition(),
              !NotchInteractionCoordinator.shared.activeLocks.contains(.musicSliderDrag),
              !NotchInteractionCoordinator.shared.activeLocks.contains(.volumeDrag),
              !NotchInteractionCoordinator.shared.activeLocks.contains(.fileDrag) else { return }
        if hasNotchKeyboardFocus {
            vm.releaseAllKeyboardFocus()
        }
        guard !shouldPreventAutoCloseForTranslation else { return }
        hoverTask?.cancel()
        hoverTask = nil
        withAnimation(closeSpring) {
            isHovering = false
            vm.close()
        }
    }

    private func handleEscapeKeyWhileOpen() -> Bool {
        guard vm.notchState == .open else { return false }
        // Let IME candidate composition, popup menus, or active drags handle Esc first
        if NotchInteractionCoordinator.shared.hasActiveImeComposition()
            || hasVisiblePopupMenu
            || SharingStateManager.shared.preventNotchClose
            || (NSEvent.pressedMouseButtons & 1) != 0 {
            return false
        }
        if hasNotchKeyboardFocus {
            vm.releaseAllKeyboardFocus()
        }
        hoverTask?.cancel()
        hoverTask = nil
        withAnimation(closeSpring) {
            isHovering = false
            vm.close()
        }
        return true
    }

    // MARK: - Gesture Handling

    private func handleDownGesture(translation: CGFloat, phase: NSEvent.Phase) {
        guard vm.notchState == .closed else { return }

        if phase == .ended {
            withAnimation(animationSpring) { gestureProgress = .zero }
            return
        }

        withAnimation(animationSpring) {
            gestureProgress = (translation / Defaults[.gestureSensitivity]) * 20
        }

        if translation > Defaults[.gestureSensitivity] {
            if Defaults[.enableHaptics] {
                haptics.toggle()
            }
            withAnimation(animationSpring) {
                gestureProgress = .zero
            }
            doOpen()
        }
    }

    private func handleUpGesture(translation: CGFloat, phase: NSEvent.Phase) {
        guard vm.notchState == .open && !vm.isHoveringCalendar else { return }

        withAnimation(animationSpring) {
            gestureProgress = (translation / Defaults[.gestureSensitivity]) * -20
        }

        if phase == .ended {
            withAnimation(animationSpring) {
                gestureProgress = .zero
            }
        }

        if translation > Defaults[.gestureSensitivity] {
            withAnimation(animationSpring) {
                isHovering = false
            }
            if !SharingStateManager.shared.preventNotchClose { 
                gestureProgress = .zero
                vm.close()
            }

            if Defaults[.enableHaptics] {
                haptics.toggle()
            }
        }
    }
}

struct FullScreenDropDelegate: DropDelegate {
    @Binding var isTargeted: Bool
    let onDrop: () -> Void

    func dropEntered(info _: DropInfo) {
        isTargeted = true
    }

    func dropExited(info _: DropInfo) {
        isTargeted = false
    }

    func performDrop(info _: DropInfo) -> Bool {
        isTargeted = false
        onDrop()
        return true
    }

}

struct NotchUniversalDropDelegate: DropDelegate {
    @Binding var isTargeted: Bool
    let currentView: NotchViews
    let onPerformFallbackDrop: ([NSItemProvider]) -> Bool

    private var acceptsCurrentDrag: Bool {
        guard SharingStateManager.isInternalFileDragActive else { return true }
        guard let source = SharingStateManager.internalFileDragSource else { return false }
        let liveView = SharingStateManager.activeNotchView
        guard source != liveView else { return false }
        return liveView == .transfer || liveView == .converter || liveView == .shelf
    }

    func validateDrop(info: DropInfo) -> Bool {
        // Always return true for valid file/content drags so AppKit never permanently rejects
        // the window before the user drags an internal card onto another top tab pill.
        return info.hasItemsConforming(to: DropInfo.lingyuAcceptedDropTypes)
    }

    func dropEntered(info: DropInfo) {
        let pt = NSEvent.mouseLocation
        Task { @MainActor in
            TabDragSpringRouter.shared.handleDragMoved(to: pt)
        }
        guard acceptsCurrentDrag else {
            isTargeted = false
            return
        }
        isTargeted = true
    }

    func dropExited(info: DropInfo) {
        isTargeted = false
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        let pt = NSEvent.mouseLocation
        Task { @MainActor in
            TabDragSpringRouter.shared.handleDragMoved(to: pt)
        }
        guard acceptsCurrentDrag else {
            isTargeted = false
            // Return nil (not .cancel/.forbidden) so child drop targets like FileShareView or
            // TabSelectionView can still receive drops while still on the source tab.
            return nil
        }
        // Always advertise .copy so macOS never turns the cursor into a forbidden symbol or blocks child drops
        isTargeted = true
        return DropProposal(operation: .copy)
    }

    func performDrop(info: DropInfo) -> Bool {
        isTargeted = false
        guard acceptsCurrentDrag else { return false }
        let providers = info.lingyuPreferredItemProviders()
        guard !providers.isEmpty else { return false }
        if SharingStateManager.isInternalFileDragActive {
            SharingStateManager.internalDropConsumedInternally = true
        }
        return onPerformFallbackDrop(providers)
    }
}

/// Active ONLY while the notch is open (0% CPU when closed). Compensates for macOS 15/26
/// non-activating panels dropping SwiftUI `.onHover(false)` after fast pointer exits, drags, or menus,
/// and forwards scroll / context-menu / Esc events to NotchInteractionCoordinator.
@MainActor
private final class NotchOpenHoverWatchdog: ObservableObject {
    nonisolated(unsafe) private var globalMoveMonitor: Any?
    nonisolated(unsafe) private var localMoveMonitor: Any?
    nonisolated(unsafe) private var globalClickMonitor: Any?
    nonisolated(unsafe) private var localScrollAndKeyMonitor: Any?
    nonisolated(unsafe) private var menuBeginObserver: NSObjectProtocol?
    nonisolated(unsafe) private var menuEndObserver: NSObjectProtocol?
    private var lastMoveCheckTime: TimeInterval = 0

    func start(
        onPointerCheck: @escaping () -> Void,
        onOutsideClick: @escaping () -> Void,
        onEscapeClose: @escaping () -> Bool
    ) {
        stop()

        globalMoveMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseUp]) { [weak self] event in
            self?.handleMoveOrUp(event: event, onPointerCheck: onPointerCheck)
        }
        localMoveMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseUp, .leftMouseDragged]) { [weak self] event in
            if event.type == .leftMouseDragged {
                if let responder = NSApp.keyWindow?.firstResponder, responder is NSTextView {
                    Task { @MainActor in
                        NotchInteractionCoordinator.shared.setLock(.textSelection, active: true)
                    }
                }
                return event
            }
            if event.type == .leftMouseUp {
                Task { @MainActor in
                    NotchInteractionCoordinator.shared.setLock(.textSelection, active: false)
                }
            }
            self?.handleMoveOrUp(event: event, onPointerCheck: onPointerCheck)
            return event
        }
        localScrollAndKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .keyDown]) { event in
            if event.type == .scrollWheel {
                Task { @MainActor in
                    NotchInteractionCoordinator.shared.handleScrollEvent(event)
                }
                return event
            }
            if event.type == .keyDown && event.keyCode == 53 {
                if MainActor.assumeIsolated({ onEscapeClose() }) {
                    return nil
                }
            }
            return event
        }
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { _ in
            Task { @MainActor in
                onOutsideClick()
            }
        }
        menuBeginObserver = NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                NotchInteractionCoordinator.shared.setLock(.contextMenu, active: true)
            }
        }
        menuEndObserver = NotificationCenter.default.addObserver(
            forName: NSMenu.didEndTrackingNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                NotchInteractionCoordinator.shared.setLock(.contextMenu, active: false)
                try? await Task.sleep(for: .milliseconds(60))
                onPointerCheck()
            }
        }
    }

    private func handleMoveOrUp(event: NSEvent, onPointerCheck: @escaping () -> Void) {
        if event.type == .mouseMoved {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastMoveCheckTime < 0.05 { return }
            lastMoveCheckTime = now
        }
        Task { @MainActor in
            onPointerCheck()
        }
    }

    func stop() {
        if let m = globalMoveMonitor {
            NSEvent.removeMonitor(m)
            globalMoveMonitor = nil
        }
        if let m = localMoveMonitor {
            NSEvent.removeMonitor(m)
            localMoveMonitor = nil
        }
        if let m = localScrollAndKeyMonitor {
            NSEvent.removeMonitor(m)
            localScrollAndKeyMonitor = nil
        }
        if let m = globalClickMonitor {
            NSEvent.removeMonitor(m)
            globalClickMonitor = nil
        }
        if let obs = menuBeginObserver {
            NotificationCenter.default.removeObserver(obs)
            menuBeginObserver = nil
        }
        if let obs = menuEndObserver {
            NotificationCenter.default.removeObserver(obs)
            menuEndObserver = nil
        }
    }

    deinit {
        if let m = globalMoveMonitor { NSEvent.removeMonitor(m) }
        if let m = localMoveMonitor { NSEvent.removeMonitor(m) }
        if let m = localScrollAndKeyMonitor { NSEvent.removeMonitor(m) }
        if let m = globalClickMonitor { NSEvent.removeMonitor(m) }
        if let obs = menuBeginObserver { NotificationCenter.default.removeObserver(obs) }
        if let obs = menuEndObserver { NotificationCenter.default.removeObserver(obs) }
    }
}

/// Event-driven collapsed-notch lyrics scheduler: wakes strictly at exact lyric timestamps
/// instead of a 0.45s TimelineView polling loop.
private struct ClosedNotchSyncedLyricsView: View {
    @ObservedObject var musicManager = MusicManager.shared
    @ObservedObject var displayMonitor = SystemDisplayVisibilityMonitor.shared
    let containerWidth: CGFloat
    let lyricsTimeOffset: Double
    let marqueeEnabled: Bool
    let isActive: Bool

    @State private var displayLine: String = ""
    @State private var isIntro: Bool = true
    @State private var lineDuration: Double = 4.5

    private struct ScheduleKey: Equatable {
        let isActive: Bool
        let isPausedByDisplay: Bool
        let isPlaying: Bool
        let songTitle: String
        let syncedCount: Int
        let elapsed: Double
        let timestamp: Date
        let rate: Double
        let offset: Double
        let wakeRevision: Int
    }

    private var scheduleKey: ScheduleKey {
        ScheduleKey(
            isActive: isActive,
            isPausedByDisplay: displayMonitor.shouldPauseVisibleAnimations,
            isPlaying: musicManager.isPlaying,
            songTitle: musicManager.songTitle,
            syncedCount: musicManager.syncedLyrics.count,
            elapsed: musicManager.elapsedTime,
            timestamp: musicManager.timestampDate,
            rate: musicManager.playbackRate,
            offset: lyricsTimeOffset,
            wakeRevision: displayMonitor.wakeRevision
        )
    }

    var body: some View {
        ClosedLyricsMarqueeView(
            text: displayLine.isEmpty ? "♪ \(musicManager.songTitle)" : displayLine,
            fontSize: isIntro ? 11.5 : 12.5,
            fontWeight: isIntro ? .regular : .medium,
            textColor: isIntro ? Color.white.opacity(0.75) : Color.white,
            containerWidth: containerWidth,
            lineDuration: lineDuration,
            marqueeEnabled: marqueeEnabled
        )
        .id(displayLine)
        .transition(.opacity)
        .animation(.easeInOut(duration: 0.2), value: displayLine)
        .task(id: scheduleKey) {
            await runLoop()
        }
    }

    @MainActor
    private func updateLine(at date: Date) {
        let elapsed = musicManager.estimatedPlaybackPosition(at: date)
        let state = musicManager.lyricState(at: elapsed)
        let intro = state.current.isEmpty
        isIntro = intro
        displayLine = intro ? "♪ \(musicManager.songTitle)" : state.current
        lineDuration = musicManager.lyricLineDuration(at: elapsed)
    }

    @MainActor
    private func runLoop() async {
        updateLine(at: Date())
        guard isActive, !displayMonitor.shouldPauseVisibleAnimations, musicManager.isPlaying, !musicManager.syncedLyrics.isEmpty else {
            return
        }
        while !Task.isCancelled {
            guard let delay = musicManager.nextLyricBoundaryDelay(at: Date()) else { break }
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { break }
            RuntimeDiagnostics.shared.recordTimerCallback()
            updateLine(at: Date())
        }
    }
}

#Preview {
    let vm = BoringViewModel()
    vm.open()
    return ContentView()
        .environmentObject(vm)
        .frame(width: vm.notchSize.width, height: vm.notchSize.height)
}
