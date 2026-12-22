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
    @Default(.aiQuotaEnabled) var quotaEnabled
    @Default(.aiEdgeHudEnabled) var edgeHudEnabled
    @Default(.aiEdgeHudShowAgents) var edgeHudShowsAgents
    @ObservedObject var liveActivityHub = LiveActivityHub.shared
    @ObservedObject var quickNotesManager = QuickNotesManager.shared
    @ObservedObject var fileSearchManager = FastFileSearchManager.shared
    @ObservedObject var smartFileManager = SmartFileManager.shared
    @StateObject var openHoverWatchdog = NotchOpenHoverWatchdog()
    @State var hoverTask: Task<Void, Never>?
    @State var isHovering: Bool = false
    @State var isHoveringClosedActionButton: Bool = false
    @State var suppressHoverOpenUntil: Date = .distantPast
    @State var anyDropDebounceTask: Task<Void, Never>?

    @State var gestureProgress: CGFloat = .zero

    @State var haptics: Bool = false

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
    @Default(.notchSurfaceMaterial) var surfaceMaterial
    @Default(.notchExpandedSize) var notchExpandedSize
    @Default(.closedLyricsDisplayMode) var closedLyricsDisplayMode
    @Default(.notchShowFloatingLock) var showFloatingLock
    @Default(.closedNotchCenterStyle) var closedNotchCenterStyle
    @Default(.closedNotchCenterMicroWidget) var centerMicroWidget
    @Default(.closedNotchLeftMicroWidget) var leftMicroWidget
    @Default(.closedNotchRightMicroWidget) var rightMicroWidget
    @Default(.closedNotchRightCapsuleIndependent) var rightCapsuleIndependent
    @Default(.closedNotchRightCapsuleLeftWidget) var rightCapsuleLeftWidget
    @Default(.closedNotchRightCapsuleRightWidget) var rightCapsuleRightWidget

    @ObservedObject var interaction = NotchInteractionCoordinator.shared
    @State var isAbsorbingSubIsland: Bool = false
    @State var absorbOpenTask: Task<Void, Never>?
    @State var closedJellyPulse: Bool = false

    // Unified Phase 1 interactive spring parameters: snappy micro-bounce on open, crisp zero-overshoot on close
    let openSpring = Animation.spring(response: 0.34, dampingFraction: 0.80, blendDuration: 0)
    let closeSpring = Animation.spring(response: 0.34, dampingFraction: 0.98, blendDuration: 0)
    let animationSpring = Animation.interactiveSpring(response: 0.34, dampingFraction: 0.82, blendDuration: 0)

    var closedPillHasInteractiveButtons: Bool {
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

    let extendedHoverPadding: CGFloat = 30
    let zeroHeightHoverPadding: CGFloat = 10

    var shouldPreventAutoCloseForTranslation: Bool {
        Defaults[.keepNotchOpenInTranslation] && coordinator.currentView == .translation
    }

    var hasNotchKeyboardFocus: Bool {
        switch coordinator.currentView {
        case .translation:
            return translationManager.wantsKeyboardFocus
        case .calculator:
            return calculatorManager.wantsKeyboardFocus || timerManager.wantsKeyboardFocus
        case .transfer:
            return transferManager.wantsKeyboardFocus
        case .converter:
            return archiveManager.wantsKeyboardFocus || smartFileManager.wantsKeyboardFocus
        case .clipboard:
            return quickNotesManager.wantsKeyboardFocus
        case .home:
            return quickNotesManager.wantsKeyboardFocus
        case .shelf:
            return fileSearchManager.wantsKeyboardFocus
        default:
            return false
        }
    }

    var hasVisiblePopupMenu: Bool {
        NSApp.windows.contains { win in
            win.isVisible && win.level.rawValue >= NSWindow.Level.popUpMenu.rawValue
        }
    }

    var canAutoCloseOpenNotch: Bool {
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

    var isMusicLiveActivityShowing: Bool {
        (!coordinator.expandingView.show || coordinator.expandingView.type == .music)
            && vm.notchState == .closed
            && (musicManager.isPlaying || !musicManager.isPlayerIdle)
            && coordinator.musicLiveActivityEnabled
            && !vm.hideOnClosed
    }

    var shouldCoexistTimerWithMusic: Bool {
        isMusicLiveActivityShowing && timerManager.shouldShowClosedPill && !timerManager.isCountdownCompleted
    }

    var hasHardwareNotch: Bool {
        (NSScreen.screen(withUUID: coordinator.selectedScreenUUID)?.safeAreaInsets.top ?? 0) > 0
    }


    var resolvedLiveSlots: LiveActivitySlotState {
        liveActivityHub.resolveSlots(
            builtinItems: activeBuiltinLiveActivities,
            hideAiAgents: quotaEnabled && edgeHudEnabled && edgeHudShowsAgents,
            preserveMusicTimerCoexistence: true
        )
    }

    var sideBubbleDiameter: CGFloat {
        max(26, min(32, vm.effectiveClosedNotchHeight - 2))
    }

    var isSideBubbleVisible: Bool {
        vm.notchState == .closed
            && !vm.hideOnClosed
            && !coordinator.helloAnimationRunning
            && resolvedLiveSlots.secondary != nil
            && inputSourceManager.closedNotchBadge == nil
            && !(coordinator.sneakPeek.show && (coordinator.sneakPeek.type != .music) && (coordinator.sneakPeek.type != .battery))
    }

    var effectiveClosedLyricsWidth: CGFloat {
        let base = min(450, max(220, closedNotchLyricsWidth))
        // Reserve symmetric space for the +8pt trailing circular side bubble inside the 640pt window
        return isSideBubbleVisible ? min(372, max(220, base - 56)) : base
    }

    var shouldShowAlbumAmbientGlow: Bool {
        enableAlbumAmbientGlow
            && musicManager.isPlaying
            && !vm.hideOnClosed
            && (vm.notchState == .open || resolvedLiveSlots.primary?.builtinKind == .music || shouldShowDetachedLyricsSubIsland)
    }

    @ViewBuilder
    var albumAmbientGlowOverlay: some View {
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
            // Hairline inner rim stroke along sides & bottom (fades to clear at y=0 when top-flared so no top black bar is needed)
            currentNotchShape
                .stroke(
                    LinearGradient(
                        stops: useFloatingClosedCenterCapsule
                            ? [
                                .init(color: glowColor.opacity(0.24), location: 0.0),
                                .init(color: glowColor.opacity(0.48), location: 0.55),
                                .init(color: glowColor.opacity(0.62), location: 1.0)
                            ]
                            : [
                                .init(color: .clear, location: 0.0),
                                .init(color: glowColor.opacity(0.22), location: 0.14),
                                .init(color: glowColor.opacity(isOpen ? 0.42 : 0.48), location: 0.58),
                                .init(color: glowColor.opacity(isOpen ? 0.54 : 0.62), location: 1.0)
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

    var shouldShowClosedNotchLyrics: Bool {
        !hasHardwareNotch
        && vm.notchState == .closed
        && musicManager.isPlaying
        && !vm.hideOnClosed
        && enableLyrics
        && showClosedNotchLyrics
        && !musicManager.syncedLyrics.isEmpty
        && !(coordinator.expandingView.show && coordinator.expandingView.type == .music && Defaults[.sneakPeekStyles] == .inline)
    }

    var isDetachedMusicModeEnabled: Bool {
        !hasHardwareNotch && closedLyricsDisplayMode == .detached
    }

    /// Only dedicated music players / lyric-eligible tracks expand into the 3-capsule layout.
    /// Douyin, Bilibili, YouTube, browser videos, VLC/IINA automatically stay in the clean single-capsule layout!
    var shouldUseThreeCapsuleMusicMode: Bool {
        isDetachedMusicModeEnabled && musicManager.isLyricsEligibleMedia
    }

    var useFloatingClosedCenterCapsule: Bool {
        !hasHardwareNotch && vm.notchState == .closed && closedNotchCenterStyle == .floatingCapsule
    }

    var closedWingTopOffset: CGFloat {
        3
    }

    var closedWingCapsuleHeight: CGFloat {
        max(26, vm.effectiveClosedNotchHeight - closedWingTopOffset)
    }

    var effectiveRightPodLeftWidget: ClosedNotchMicroWidget {
        rightCapsuleIndependent ? rightCapsuleLeftWidget : leftMicroWidget
    }

    var effectiveRightPodRightWidget: ClosedNotchMicroWidget {
        rightCapsuleIndependent ? rightCapsuleRightWidget : rightMicroWidget
    }

    var shouldShowDetachedLyricsSubIsland: Bool {
        shouldUseThreeCapsuleMusicMode
        && vm.notchState == .closed
        && !vm.hideOnClosed
        && isMusicLiveActivityShowing
        && !coordinator.helloAnimationRunning
    }

    var shouldShowMergedClosedNotchLyrics: Bool {
        shouldShowClosedNotchLyrics && !shouldShowDetachedLyricsSubIsland
    }

    var hasConfiguredMicroWidgets: Bool {
        leftMicroWidget != .none || rightMicroWidget != .none
    }

    var detachedCenterLyricsWidth: CGFloat {
        248
    }

    var detachedLyricsSubIslandWidth: CGFloat {
        // Golden Pyramid 3-capsule proportion: symmetric compact wings (148pt) flanking a hero C-position center (248pt),
        // dynamically adapting if a wider live activity (Recording/KVM) occupies the center.
        let estimatedCenterWidth: CGFloat = {
            if inputSourceManager.closedNotchBadge != nil {
                return 170
            }
            if resolvedLiveSlots.primary != nil {
                return min(260, max(165, computedChinWidth))
            }
            return detachedCenterLyricsWidth + 24
        }()
        let maxFit = (windowSize.width - estimatedCenterWidth - 40) * 0.5
        return min(152, max(128, min(148, maxFit)))
    }

    var topCornerRadius: CGFloat {
       ((vm.notchState == .open) && Defaults[.cornerRadiusScaling])
                ? cornerRadiusInsets.opened.top
                : cornerRadiusInsets.closed.top
    }

    var currentNotchShape: LingYuMorphingNotchShape {
        let isFloating = useFloatingClosedCenterCapsule
        let closedBottom = cornerRadiusInsets.closed.bottom
        let openBottom = notchExpandedSize.outerBottomCornerRadius
        return LingYuMorphingNotchShape(
            topCornerRadius: topCornerRadius,
            bottomCornerRadius: isFloating
                ? closedWingCapsuleHeight / 2
                : (((vm.notchState == .open) && Defaults[.cornerRadiusScaling])
                    ? openBottom
                    : closedBottom),
            flareProgress: isFloating ? 0.0 : 1.0,
            topInset: isFloating ? closedWingTopOffset : 0.0
        )
    }

    var computedChinWidth: CGFloat {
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
                    if shouldShowDetachedLyricsSubIsland {
                        if shouldCoexistTimerWithMusic {
                            chinWidth += 64
                        }
                    } else {
                        chinWidth += (2 * max(0, vm.effectiveClosedNotchHeight - 12) + 20)
                        if shouldShowMergedClosedNotchLyrics {
                            chinWidth += max(0, effectiveClosedLyricsWidth - vm.closedNotchSize.width)
                        }
                        if shouldCoexistTimerWithMusic {
                            chinWidth += 64
                        }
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
        let showDetachedLyrics = shouldShowDetachedLyricsSubIsland
        // Plan 3: Symmetric right micro-status floating capsule automatically slides out alongside left lyrics capsule when playing music
        let showRightMicroPod = showDetachedLyrics && !showSideBubble
        let wingCapsuleHeight = closedWingCapsuleHeight
        let wingTopOffset = closedWingTopOffset
        let leftCounterweightWidth: CGFloat = showSideBubble && !showDetachedLyrics ? sideBubbleDiameter : 0
        let rightCounterweightWidth: CGFloat = {
            guard showDetachedLyrics && !showRightMicroPod else { return 0 }
            let needed = detachedLyricsSubIslandWidth - (showSideBubble ? (sideBubbleDiameter + 8) : 0)
            return max(0, needed)
        }()

        ZStack(alignment: .top) {
            VStack(spacing: 6) {
                HStack(alignment: .top, spacing: 8) {
                    if showDetachedLyrics {
                        DetachedLyricsSubIslandView(
                            width: detachedLyricsSubIslandWidth,
                            height: wingCapsuleHeight,
                            lyricsTimeOffset: lyricsTimeOffset,
                            marqueeEnabled: enableLyricsMarquee,
                            isAbsorbing: isAbsorbingSubIsland,
                            enableAmbientGlow: shouldShowAlbumAmbientGlow,
                            ambientGlowColor: Color(nsColor: musicManager.ambientGlowColor),
                            enableShadow: enableShadow,
                            useMusicVisualizer: useMusicVisualizer,
                            onTap: { doOpen() }
                        )
                        .padding(.top, wingTopOffset)
                        .onHover { hovering in
                            handleHover(hovering)
                        }
                        .onDrop(
                            of: DropInfo.lingyuAcceptedDropTypes,
                            delegate: makeUniversalDropDelegate()
                        )
                        .transition(.asymmetric(
                            insertion: .offset(x: 24).combined(with: .scale(scale: 0.78, anchor: .trailing)).combined(with: .opacity),
                            removal: .offset(x: 28).combined(with: .scale(scale: 0.72, anchor: .trailing)).combined(with: .opacity)
                        ))
                    } else if leftCounterweightWidth > 0 {
                        // Symmetric invisible left counterweight keeps MainPill locked to exact horizontal center
                        // (never shifts hardware notch), while strictly preserving alpha==0 click-through.
                        Color.clear
                            .frame(width: leftCounterweightWidth, height: 1)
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
                            .padding(.top, useFloatingClosedCenterCapsule ? closedWingTopOffset : 0)
                            .padding(
                                .horizontal,
                                vm.notchState == .open
                                    ? openHorizontalInset
                                    : (useFloatingClosedCenterCapsule ? 12 : cornerRadiusInsets.closed.bottom)
                            )
                            .padding(.bottom, vm.notchState == .open ? 12 : 0)
                            .frame(
                                width: vm.notchState == .open ? vm.notchSize.width : nil,
                                height: vm.notchState == .open ? vm.notchSize.height : nil,
                                alignment: .top
                            )
                            .background {
                                NotchSurfaceBackground(
                                    material: surfaceMaterial,
                                    isOpen: vm.notchState == .open
                                )
                            }
                            .overlay {
                                albumAmbientGlowOverlay
                            }
                            .overlay {
                                if !shouldShowAlbumAmbientGlow {
                                    // 45° diagonal Fresnel Liquid Glass specular rim (fades cleanly to clear at y=0 when top-flared)
                                    let isLiquid = surfaceMaterial == .liquid
                                    let isSmoked = surfaceMaterial == .smoked
                                    let topLeftAlpha: Double = vm.notchState == .open
                                        ? (isLiquid ? 0.42 : (isSmoked ? 0.28 : 0.16))
                                        : (isLiquid ? 0.34 : 0.20)
                                    let midAlpha: Double = vm.notchState == .open
                                        ? (isLiquid ? 0.07 : (isSmoked ? 0.06 : 0.05))
                                        : 0.06
                                    let bottomRightAlpha: Double = vm.notchState == .open
                                        ? (isLiquid ? 0.26 : (isSmoked ? 0.18 : 0.12))
                                        : (isLiquid ? 0.20 : 0.14)
                                    currentNotchShape
                                        .stroke(
                                            LinearGradient(
                                                stops: [
                                                    .init(color: Color.white.opacity(topLeftAlpha), location: 0.0),
                                                    .init(color: Color.white.opacity(midAlpha), location: 0.44),
                                                    .init(color: Color.white.opacity(midAlpha * 0.7), location: 0.68),
                                                    .init(color: Color.white.opacity(bottomRightAlpha), location: 1.0)
                                                ],
                                                startPoint: .topLeading,
                                                endPoint: .bottomTrailing
                                            ),
                                            lineWidth: isLiquid ? 1.45 : 1.25
                                        )
                                        .mask {
                                            if useFloatingClosedCenterCapsule {
                                                Rectangle()
                                            } else {
                                                LinearGradient(
                                                    stops: [
                                                        .init(color: .clear, location: 0.0),
                                                        .init(color: .white, location: 0.10),
                                                        .init(color: .white, location: 1.0)
                                                    ],
                                                    startPoint: .top,
                                                    endPoint: .bottom
                                                )
                                            }
                                        }
                                        .allowsHitTesting(false)
                                }
                            }
                            .clipShape(currentNotchShape)
                            .scaleEffect(vm.notchState == .closed && closedJellyPulse ? 1.032 : 1.0, anchor: .top)
                            .animation(.spring(response: 0.24, dampingFraction: 0.56), value: closedJellyPulse)
                            .shadow(
                                color: ((vm.notchState == .open || isHovering) && enableShadow)
                                    ? .black.opacity(vm.notchState == .open ? 0.42 : 0.68) : .clear,
                                radius: Defaults[.cornerRadiusScaling] ? 9 : 5,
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
                        .onDrop(
                            of: DropInfo.lingyuAcceptedDropTypes,
                            delegate: makeUniversalDropDelegate()
                        )
                        .onHover { hovering in
                            handleHover(hovering)
                        }
                        // Keep mainLayout's identity through the original open/close spring.
                        // When open, only descendants should handle pointer gestures.
                        .gesture(
                            TapGesture().onEnded {
                                guard vm.notchState == .closed else { return }
                                triggerClosedJellyTap()
                                if let primary = slots.primary {
                                    openActivityDetail(primary)
                                } else if !aiQuotaManager.idleMiniRingSnapshots.isEmpty {
                                    aiQuotaManager.activeDeckSubMode = .aiQuota
                                    coordinator.currentView = .mediaDeck
                                    doOpen(explicit: true)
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
                                absorbOpenTask?.cancel()
                                absorbOpenTask = nil
                                isAbsorbingSubIsland = false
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
                                isAbsorbingSubIsland = false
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
                            Menu("收起态中间胶囊内容") {
                                ForEach(ClosedNotchMicroWidget.allCases) { item in
                                    Button {
                                        centerMicroWidget = item
                                    } label: {
                                        if centerMicroWidget == item {
                                            Label(item.displayName, systemImage: "checkmark")
                                        } else {
                                            Text(item.displayName)
                                        }
                                    }
                                }
                            }
                            Menu("收起态形态") {
                                ForEach(ClosedNotchCenterStyle.allCases) { style in
                                    Button {
                                        closedNotchCenterStyle = style
                                    } label: {
                                        if closedNotchCenterStyle == style {
                                            Label(style.displayName, systemImage: "checkmark")
                                        } else {
                                            Text(style.displayName)
                                        }
                                    }
                                }
                            }
                            Divider()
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
                    .onDrop(
                        of: DropInfo.lingyuAcceptedDropTypes,
                        delegate: makeUniversalDropDelegate()
                    )
                }

                if showRightMicroPod {
                    DetachedMicroStatusSubIslandView(
                        width: detachedLyricsSubIslandWidth,
                        height: wingCapsuleHeight,
                        leftWidget: effectiveRightPodLeftWidget,
                        rightWidget: effectiveRightPodRightWidget,
                        isAbsorbing: isAbsorbingSubIsland,
                        enableAmbientGlow: shouldShowAlbumAmbientGlow,
                        ambientGlowColor: Color(nsColor: musicManager.ambientGlowColor),
                        enableShadow: enableShadow,
                        onTap: {
                            let l = effectiveRightPodLeftWidget
                            let r = effectiveRightPodRightWidget
                            if l == .aiTodayTokens || l == .aiTodayCost || l == .aiLowestQuota
                                || r == .aiTodayTokens || r == .aiTodayCost || r == .aiLowestQuota {
                                aiQuotaManager.activeDeckSubMode = .aiQuota
                                coordinator.currentView = .mediaDeck
                            }
                            doOpen(explicit: true)
                        }
                    )
                    .padding(.top, wingTopOffset)
                    .onHover { hovering in
                        handleHover(hovering)
                    }
                    .onDrop(
                        of: DropInfo.lingyuAcceptedDropTypes,
                        delegate: makeUniversalDropDelegate()
                    )
                    .contextMenu {
                        Menu("右侧胶囊 · 左槽") {
                            ForEach(ClosedNotchMicroWidget.allCases) { item in
                                Button {
                                    if rightCapsuleIndependent {
                                        rightCapsuleLeftWidget = item
                                    } else {
                                        leftMicroWidget = item
                                    }
                                } label: {
                                    if effectiveRightPodLeftWidget == item {
                                        Label(item.displayName, systemImage: "checkmark")
                                    } else {
                                        Text(item.displayName)
                                    }
                                }
                            }
                        }
                        Menu("右侧胶囊 · 右槽") {
                            ForEach(ClosedNotchMicroWidget.allCases) { item in
                                Button {
                                    if rightCapsuleIndependent {
                                        rightCapsuleRightWidget = item
                                    } else {
                                        rightMicroWidget = item
                                    }
                                } label: {
                                    if effectiveRightPodRightWidget == item {
                                        Label(item.displayName, systemImage: "checkmark")
                                    } else {
                                        Text(item.displayName)
                                    }
                                }
                            }
                        }
                        Divider()
                        Button(rightCapsuleIndependent ? "切换为与空闲主岛共用" : "切换为右侧胶囊独立配置") {
                            rightCapsuleIndependent.toggle()
                        }
                        Button("打开外观设置…") {
                            DispatchQueue.main.async {
                                SettingsWindowController.shared.showWindow()
                            }
                        }
                    }
                    .transition(.asymmetric(
                        insertion: .offset(x: -24).combined(with: .scale(scale: 0.78, anchor: .leading)).combined(with: .opacity),
                        removal: .offset(x: -28).combined(with: .scale(scale: 0.72, anchor: .leading)).combined(with: .opacity)
                    ))
                } else if rightCounterweightWidth > 0 {
                    // Symmetric invisible right counterweight keeps MainPill locked to exact horizontal center
                    // when the detached left lyrics sub-island is visible alongside a trailing side bubble.
                    Color.clear
                        .frame(width: rightCounterweightWidth, height: 1)
                        .allowsHitTesting(false)
                }
            }
            .animation(.spring(response: 0.34, dampingFraction: 0.84), value: showDetachedLyrics)

            if vm.notchState == .open, let hint = interaction.floatingHintText {
                NotchFloatingHintPill(text: hint)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.84), value: interaction.floatingHintText)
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
            if newItem != nil && vm.notchState == .open && coordinator.currentView == .screenshots &&
                Defaults[.captureTabSubMode] == "screenshots" {
                coordinator.consumeResultPage(explicit: true)
            }
        }
        .onChange(of: vm.anyDropZoneTargeting) { _, isTargeted in
            anyDropDebounceTask?.cancel()

            if isTargeted {
                if vm.notchState == .closed {
                    coordinator.openTargetViewForClosedDrag()
                    doOpen(explicit: true)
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
                    } else if shouldShowDetachedLyricsSubIsland {
                        DetachedMusicCenterPillView(
                            width: detachedCenterLyricsWidth,
                            height: useFloatingClosedCenterCapsule ? closedWingCapsuleHeight : vm.effectiveClosedNotchHeight,
                            lyricsTimeOffset: lyricsTimeOffset,
                            marqueeEnabled: enableLyricsMarquee,
                            useMusicVisualizer: useMusicVisualizer,
                            isActive: vm.notchState == .closed && !isAbsorbingSubIsland
                        )
                        .transition(.opacity)
                    } else if !aiQuotaManager.idleMiniRingSnapshots.isEmpty && vm.notchState == .closed && !vm.hideOnClosed {
                        AiQuotaIdleRingsBanner(
                            items: aiQuotaManager.idleMiniRingSnapshots,
                            alertThreshold: Double(Defaults[.aiQuotaAlertThreshold])
                        )
                        .transition(.opacity)
                    } else if !coordinator.expandingView.show && vm.notchState == .closed && !vm.hideOnClosed && !hasHardwareNotch && hasConfiguredMicroWidgets {
                        ClosedNotchMicroStatusBar(
                            leftWidget: leftMicroWidget,
                            rightWidget: rightMicroWidget,
                            minWidth: useFloatingClosedCenterCapsule ? 116 : max(136, vm.closedNotchSize.width - 20),
                            height: useFloatingClosedCenterCapsule ? closedWingCapsuleHeight : vm.effectiveClosedNotchHeight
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
                        Rectangle().fill(.clear).frame(
                            width: useFloatingClosedCenterCapsule ? 72 : vm.closedNotchSize.width - 20,
                            height: useFloatingClosedCenterCapsule ? closedWingCapsuleHeight : vm.effectiveClosedNotchHeight
                        )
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
                          // Old sneak peek music (suppressed when detached pop-out lyrics capsule is active)
                          else if coordinator.sneakPeek.type == .music && !isDetachedMusicModeEnabled {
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
                .modifier(NotchBlurScaleRevealModifier())
                .transition(.identity)
                .zIndex(1)
                .allowsHitTesting(vm.notchState == .open)
                .opacity(gestureProgress != 0 ? 1.0 - min(abs(gestureProgress) * 0.1, 0.3) : 1.0)
            }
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
