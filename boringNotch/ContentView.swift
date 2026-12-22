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

    @ObservedObject private var interaction = NotchInteractionCoordinator.shared
    @State private var isAbsorbingSubIsland: Bool = false
    @State private var absorbOpenTask: Task<Void, Never>?
    @State private var closedJellyPulse: Bool = false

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

        if isMusicLiveActivityShowing && !shouldUseThreeCapsuleMusicMode {
            let visibleTitle = MusicManager.visibleDisplayText(musicManager.songTitle)
            let title = visibleTitle.isEmpty ? "正在播放" : visibleTitle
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
            && (vm.notchState == .open || resolvedLiveSlots.primary?.builtinKind == .music || shouldShowDetachedLyricsSubIsland)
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

    private var isDetachedMusicModeEnabled: Bool {
        !hasHardwareNotch && closedLyricsDisplayMode == .detached
    }

    /// Only dedicated music players / lyric-eligible tracks expand into the 3-capsule layout.
    /// Douyin, Bilibili, YouTube, browser videos, VLC/IINA automatically stay in the clean single-capsule layout!
    private var shouldUseThreeCapsuleMusicMode: Bool {
        isDetachedMusicModeEnabled && musicManager.isLyricsEligibleMedia
    }

    private var useFloatingClosedCenterCapsule: Bool {
        !hasHardwareNotch && vm.notchState == .closed && closedNotchCenterStyle == .floatingCapsule
    }

    private var closedWingTopOffset: CGFloat {
        3
    }

    private var closedWingCapsuleHeight: CGFloat {
        max(26, vm.effectiveClosedNotchHeight - closedWingTopOffset)
    }

    private var effectiveRightPodLeftWidget: ClosedNotchMicroWidget {
        rightCapsuleIndependent ? rightCapsuleLeftWidget : leftMicroWidget
    }

    private var effectiveRightPodRightWidget: ClosedNotchMicroWidget {
        rightCapsuleIndependent ? rightCapsuleRightWidget : rightMicroWidget
    }

    private var shouldShowDetachedLyricsSubIsland: Bool {
        shouldUseThreeCapsuleMusicMode
        && vm.notchState == .closed
        && !vm.hideOnClosed
        && isMusicLiveActivityShowing
        && !coordinator.helloAnimationRunning
    }

    private var shouldShowMergedClosedNotchLyrics: Bool {
        shouldShowClosedNotchLyrics && !shouldShowDetachedLyricsSubIsland
    }

    private var hasConfiguredMicroWidgets: Bool {
        leftMicroWidget != .none || rightMicroWidget != .none
    }

    private var detachedCenterLyricsWidth: CGFloat {
        248
    }

    private var detachedLyricsSubIslandWidth: CGFloat {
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

    private var topCornerRadius: CGFloat {
       ((vm.notchState == .open) && Defaults[.cornerRadiusScaling])
                ? cornerRadiusInsets.opened.top
                : cornerRadiusInsets.closed.top
    }

    private var currentNotchShape: LingYuMorphingNotchShape {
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

    private func triggerClosedJellyTap() {
        closedJellyPulse = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
            closedJellyPulse = false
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
            doOpen(explicit: true)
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
        doOpen(explicit: true)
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

    private func makeUniversalDropDelegate() -> NotchUniversalDropDelegate {
        NotchUniversalDropDelegate(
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
                    coordinator.confirmShelfDrop()
                    ShelfStateViewModel.shared.load(providers)
                    return true
                }
            }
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
        let activeHeight = useFloatingClosedCenterCapsule ? closedWingCapsuleHeight : vm.effectiveClosedNotchHeight
        let artDim = max(16, activeHeight - 10)
        HStack(spacing: useFloatingClosedCenterCapsule ? 8 : 6) {
            Image(nsImage: musicManager.albumArt)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .clipped()
                .clipShape(
                    RoundedRectangle(
                        cornerRadius: useFloatingClosedCenterCapsule ? artDim / 2 : MusicPlayerImageSizes.cornerRadiusInset.closed)
                )
                .matchedGeometryEffect(id: "albumArt", in: albumArtNamespace)
                .frame(width: artDim, height: artDim)

            Rectangle()
                .fill(useFloatingClosedCenterCapsule ? Color.clear : Color.black)
                .overlay(
                    Group {
                        if coordinator.expandingView.show
                            && coordinator.expandingView.type == .music
                            && Defaults[.sneakPeekStyles] == .inline
                            && !isDetachedMusicModeEnabled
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
                        } else if shouldShowMergedClosedNotchLyrics {
                            ClosedNotchSyncedLyricsView(
                                containerWidth: max(120, effectiveClosedLyricsWidth - 16),
                                lyricsTimeOffset: lyricsTimeOffset,
                                marqueeEnabled: enableLyricsMarquee,
                                isActive: vm.notchState == .closed
                            )
                        } else if useFloatingClosedCenterCapsule && !musicManager.isLyricsEligibleMedia {
                            // Clean single-capsule mode for Douyin / Bilibili / browser video / local video players
                            let cleanTitle = MusicManager.visibleDisplayText(musicManager.songTitle)
                            ClosedLyricsMarqueeView(
                                text: cleanTitle.isEmpty ? "媒体播放中" : cleanTitle,
                                fontSize: 11.5,
                                fontWeight: .medium,
                                textColor: Color.white.opacity(0.90),
                                containerWidth: 146,
                                lineDuration: 6.0,
                                marqueeEnabled: enableLyricsMarquee
                            )
                            .id(cleanTitle)
                        }
                    }
                )
                .frame(
                    width: (coordinator.expandingView.show
                        && coordinator.expandingView.type == .music
                        && Defaults[.sneakPeekStyles] == .inline
                        && !isDetachedMusicModeEnabled)
                        ? 380
                        : (shouldShowMergedClosedNotchLyrics
                            ? effectiveClosedLyricsWidth
                            : (useFloatingClosedCenterCapsule && !musicManager.isLyricsEligibleMedia
                                ? 150
                                : vm.closedNotchSize.width + -cornerRadiusInsets.closed.top))
                )
                .animation(.spring(response: 0.34, dampingFraction: 0.84), value: shouldShowMergedClosedNotchLyrics)
                .animation(.spring(response: 0.34, dampingFraction: 0.84), value: effectiveClosedLyricsWidth)

            if shouldCoexistTimerWithMusic {
                TimerCoexistenceChip {
                    handleClosedActionButtonClicked()
                    calculatorManager.activeSubTab = .timer
                    coordinator.currentView = .calculator
                    doOpen(explicit: true)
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
                        coordinator.confirmShelfDrop()
                        ShelfStateViewModel.shared.load(providers)
                        return true
                    }
                )
        } else {
            EmptyView()
        }
    }

    private func doOpen(explicit: Bool = false) {
        guard vm.notchState == .closed else { return }
        coordinator.consumeResultPage(explicit: explicit)
        if screenshotManager.isShowingIngestion {
            screenshotManager.dismissIngestionImmediately()
        }
        absorbOpenTask?.cancel()
        absorbOpenTask = nil

        let performOpen = { [self] in
            withAnimation(openSpring) {
                isAbsorbingSubIsland = false
                vm.open()
            }
            if showFloatingLock && !Defaults[.hasSeenFloatingLockHint] {
                Defaults[.hasSeenFloatingLockHint] = true
                interaction.showFloatingHint("点击顶栏锁图标可固定灵屿，按 Esc 随时收起", duration: 3.6)
            }
        }

        if shouldShowDetachedLyricsSubIsland {
            // Beat 1: detach left lyrics sub-island absorbs smoothly into the main pill before Beat 2 spring open
            withAnimation(.easeIn(duration: 0.095)) {
                isAbsorbingSubIsland = true
            }
            absorbOpenTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(85))
                guard !Task.isCancelled, vm.notchState == .closed else { return }
                performOpen()
            }
        } else {
            performOpen()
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
        guard !interaction.isManualPinned,
              !interaction.isHomeEditMode else { return }
        guard !vm.isMouseInsideOpenNotch(margin: 14) else { return }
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
        if interaction.isHomeEditMode {
            withAnimation(.spring(response: 0.26, dampingFraction: 0.84)) {
                interaction.setHomeEditMode(false)
            }
            return true
        }
        if hasNotchKeyboardFocus {
            vm.releaseAllKeyboardFocus()
        }
        if interaction.isManualPinned {
            interaction.setManualPinned(false)
        }
        interaction.dismissFloatingHint()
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

    private var fallbackTitleText: String {
        let visible = MusicManager.visibleDisplayText(musicManager.songTitle)
        return visible.isEmpty ? "♪ 正在播放" : "♪ \(visible)"
    }

    var body: some View {
        ClosedLyricsMarqueeView(
            text: displayLine.isEmpty ? fallbackTitleText : displayLine,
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
        displayLine = intro ? fallbackTitleText : state.current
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

// MARK: - Smooth Morphing Floating-Capsule <-> Top-Notch Shape

private struct LingYuMorphingNotchShape: Shape {
    var topCornerRadius: CGFloat
    var bottomCornerRadius: CGFloat
    var flareProgress: CGFloat // 0 = floating rounded capsule, 1 = top-flush concave notch
    var topInset: CGFloat

    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<CGFloat, CGFloat>> {
        get {
            AnimatablePair(
                AnimatablePair(topCornerRadius, bottomCornerRadius),
                AnimatablePair(flareProgress, topInset)
            )
        }
        set {
            topCornerRadius = newValue.first.first
            bottomCornerRadius = newValue.first.second
            flareProgress = newValue.second.first
            topInset = newValue.second.second
        }
    }

    private func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat {
        a + (b - a) * t
    }

    func path(in rect: CGRect) -> Path {
        let t = max(0, min(1, flareProgress))
        let y0 = topInset
        let availH = max(2, rect.height - y0)
        let rCap = min(bottomCornerRadius, availH / 2, rect.width / 2)
        let rBot = lerp(rCap, min(bottomCornerRadius, availH / 2), t)
        let rTop = topCornerRadius

        let xL = lerp(rect.minX, rect.minX + rTop, t)
        let xR = lerp(rect.maxX, rect.maxX - rTop, t)

        let tlStart = CGPoint(x: lerp(rect.minX + rCap, rect.minX, t), y: lerp(y0, rect.minY, t))
        let tlCtrl  = CGPoint(x: lerp(rect.minX, rect.minX + rTop, t), y: lerp(y0, rect.minY, t))
        let tlEnd   = CGPoint(x: xL, y: lerp(y0 + rCap, rect.minY + rTop, t))

        let trStart = CGPoint(x: xR, y: lerp(y0 + rCap, rect.minY + rTop, t))
        let trCtrl  = CGPoint(x: lerp(rect.maxX, rect.maxX - rTop, t), y: lerp(y0, rect.minY, t))
        let trEnd   = CGPoint(x: lerp(rect.maxX - rCap, rect.maxX, t), y: lerp(y0, rect.minY, t))

        var path = Path()
        path.move(to: tlStart)
        path.addQuadCurve(to: tlEnd, control: tlCtrl)
        path.addLine(to: CGPoint(x: xL, y: rect.maxY - rBot))
        path.addQuadCurve(to: CGPoint(x: xL + rBot, y: rect.maxY), control: CGPoint(x: xL, y: rect.maxY))
        path.addLine(to: CGPoint(x: xR - rBot, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: xR, y: rect.maxY - rBot), control: CGPoint(x: xR, y: rect.maxY))
        path.addLine(to: trStart)
        path.addQuadCurve(to: trEnd, control: trCtrl)
        path.closeSubpath()
        return path
    }
}

// MARK: - Surface Material, Symmetric Dual Sub-Islands & Customizable Micro-Widgets

private struct NotchSurfaceBackground: View {
    let material: NotchSurfaceMaterial
    let isOpen: Bool

    var body: some View {
        ZStack {
            // Single stable SwiftUI native material identity: clips smoothly at 120fps with NotchShape
            // during open/close springs (zero AppKit NSVisualEffectView boxy corners or rectangular ghosting).
            Rectangle()
                .fill(.ultraThinMaterial)
                .environment(\.colorScheme, .dark)
                .opacity(isOpen && material != .pure ? 1.0 : 0.0)

            LinearGradient(
                colors: scrimColors,
                startPoint: .top,
                endPoint: .bottom
            )

            // iOS 26 Liquid Glass top-leading specular sheen
            RadialGradient(
                colors: [
                    Color.white.opacity(isOpen && material == .liquid ? 0.13 : (isOpen && material == .smoked ? 0.05 : 0.0)),
                    Color.clear
                ],
                center: .topLeading,
                startRadius: 4,
                endRadius: 280
            )
        }
    }

    private var scrimColors: [Color] {
        guard isOpen else {
            return [.black, .black, .black]
        }
        switch material {
        case .pure:
            return [.black, .black, .black]
        case .smoked:
            return [
                Color.black.opacity(0.95),
                Color.black.opacity(0.76),
                Color(red: 0.04, green: 0.05, blue: 0.08).opacity(0.64)
            ]
        case .liquid:
            return [
                Color.black.opacity(0.88),
                Color(red: 0.06, green: 0.08, blue: 0.13).opacity(0.50),
                Color(red: 0.08, green: 0.11, blue: 0.18).opacity(0.38)
            ]
        }
    }
}

private struct NotchBlurScaleRevealModifier: ViewModifier {
    @State private var revealed: Bool = false

    func body(content: Content) -> some View {
        let reduceMotion = SystemDisplayVisibilityMonitor.shared.reduceMotionEnabled
        content
            .scaleEffect(revealed || reduceMotion ? 1.0 : 0.96, anchor: .top)
            .blur(radius: revealed || reduceMotion ? 0 : 4.0)
            .opacity(revealed || reduceMotion ? 1.0 : 0.0)
            .onAppear {
                if reduceMotion {
                    revealed = true
                } else {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.84)) {
                        revealed = true
                    }
                }
            }
    }
}

private struct ClosedSubIslandShellModifier: ViewModifier {
    let enableAmbientGlow: Bool
    let ambientGlowColor: Color
    let enableShadow: Bool

    func body(content: Content) -> some View {
        let material = Defaults[.notchSurfaceMaterial]
        content
            .background {
                ZStack {
                    if material != .pure {
                        Capsule()
                            .fill(.ultraThinMaterial)
                            .environment(\.colorScheme, .dark)
                    }
                    Capsule()
                        .fill(
                            material == .pure
                                ? Color.black
                                : (material == .liquid
                                    ? Color(red: 0.05, green: 0.07, blue: 0.12).opacity(0.66)
                                    : Color.black.opacity(0.82))
                        )
                }
            }
            .overlay {
                ZStack {
                    LinearGradient(
                        colors: [
                            ambientGlowColor.opacity(0.0),
                            ambientGlowColor.opacity(0.14),
                            ambientGlowColor.opacity(0.24)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    RadialGradient(
                        colors: [ambientGlowColor.opacity(0.22), ambientGlowColor.opacity(0.0)],
                        center: .leading,
                        startRadius: 2,
                        endRadius: 120
                    )
                    Capsule()
                        .stroke(
                            LinearGradient(
                                colors: [
                                    ambientGlowColor.opacity(0.32),
                                    ambientGlowColor.opacity(0.16),
                                    ambientGlowColor.opacity(0.56)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 1.35
                        )
                }
                .opacity(enableAmbientGlow ? 1.0 : 0.0)
                .allowsHitTesting(false)
                .animation(.easeInOut(duration: 0.45), value: enableAmbientGlow)
                .animation(.easeInOut(duration: 0.45), value: ambientGlowColor)
            }
            .overlay {
                if !enableAmbientGlow {
                    Capsule()
                        .stroke(
                            IslandStyle.liquidGlassBorder(
                                topLeadingOpacity: material == .liquid ? 0.38 : 0.22,
                                midOpacity: 0.06,
                                bottomTrailingOpacity: material == .liquid ? 0.20 : 0.14
                            ),
                            lineWidth: 1.15
                        )
                        .allowsHitTesting(false)
                }
            }
            .clipShape(Capsule())
            .shadow(
                color: enableShadow ? .black.opacity(0.46) : .clear,
                radius: 6,
                x: 0,
                y: 3
            )
    }
}

/// Left compact floating pill capsule hosting album cover + song title (Golden Pyramid left wing: ~148pt).
private struct DetachedLyricsSubIslandView: View {
    @ObservedObject private var musicManager = MusicManager.shared
    let width: CGFloat
    let height: CGFloat
    let lyricsTimeOffset: Double
    let marqueeEnabled: Bool
    let isAbsorbing: Bool
    let enableAmbientGlow: Bool
    let ambientGlowColor: Color
    let enableShadow: Bool
    let useMusicVisualizer: Bool
    let onTap: () -> Void

    private var displayTrackTitle: String {
        let cleanTitle = MusicManager.visibleDisplayText(musicManager.songTitle)
        if !cleanTitle.isEmpty { return cleanTitle }
        let cleanArtist = MusicManager.visibleDisplayText(musicManager.artistName)
        if !cleanArtist.isEmpty { return cleanArtist }
        return "正在播放"
    }

    var body: some View {
        let artSize = max(16, height - 10)
        let titleWidth = max(68, width - artSize - 26)
        HStack(spacing: 6) {
            Image(nsImage: musicManager.albumArt)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: artSize, height: artSize)
                .clipShape(Circle())
                .overlay(
                    Circle()
                        .stroke(Color.white.opacity(0.22), lineWidth: 0.8)
                )

            ClosedLyricsMarqueeView(
                text: displayTrackTitle,
                fontSize: 11.5,
                fontWeight: .semibold,
                textColor: Color.white.opacity(0.92),
                containerWidth: titleWidth,
                lineDuration: 6.0,
                marqueeEnabled: marqueeEnabled
            )
            .id(displayTrackTitle)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 9)
        .frame(width: width, height: height, alignment: .center)
        .modifier(
            ClosedSubIslandShellModifier(
                enableAmbientGlow: enableAmbientGlow,
                ambientGlowColor: ambientGlowColor,
                enableShadow: enableShadow
            )
        )
        .contentShape(Capsule())
        .onTapGesture {
            onTap()
        }
        .offset(x: isAbsorbing ? 32 : 0)
        .scaleEffect(isAbsorbing ? 0.72 : 1.0, anchor: .trailing)
        .opacity(isAbsorbing ? 0.0 : 1.0)
    }
}

/// Center hero main capsule hosting live synced lyrics + animated spectrum equalizer (Golden Pyramid C-position: ~248pt).
private struct DetachedMusicCenterPillView: View {
    @ObservedObject private var musicManager = MusicManager.shared
    let width: CGFloat
    let height: CGFloat
    let lyricsTimeOffset: Double
    let marqueeEnabled: Bool
    let useMusicVisualizer: Bool
    let isActive: Bool

    private var fallbackCenterText: String {
        if musicManager.isFetchingLyrics {
            return "正在匹配歌词…"
        }
        // Left wing already shows album art + song title; never repeat the exact same title here!
        let cleanTitle = MusicManager.visibleDisplayText(musicManager.songTitle)
        let cleanArtist = MusicManager.visibleDisplayText(musicManager.artistName)
        if !cleanArtist.isEmpty && cleanArtist.lowercased() != cleanTitle.lowercased() {
            return "♪ \(cleanArtist)"
        }
        return "纯音乐 · 欣赏中"
    }

    var body: some View {
        let lyricWidth = max(120, width - (useMusicVisualizer ? 34 : 12))
        HStack(spacing: 8) {
            if Defaults[.enableLyrics] && Defaults[.showClosedNotchLyrics] && !musicManager.syncedLyrics.isEmpty {
                ClosedNotchSyncedLyricsView(
                    containerWidth: lyricWidth,
                    lyricsTimeOffset: lyricsTimeOffset,
                    marqueeEnabled: marqueeEnabled,
                    isActive: isActive
                )
                .frame(maxWidth: .infinity, alignment: .center)
            } else {
                ClosedLyricsMarqueeView(
                    text: fallbackCenterText,
                    fontSize: 11.5,
                    fontWeight: .medium,
                    textColor: Color.white.opacity(0.84),
                    containerWidth: lyricWidth,
                    lineDuration: 6.0,
                    marqueeEnabled: marqueeEnabled
                )
                .id(fallbackCenterText)
                .frame(maxWidth: .infinity, alignment: .center)
            }

            if useMusicVisualizer {
                Rectangle()
                    .fill(
                        Defaults[.coloredSpectrogram]
                            ? Color(nsColor: musicManager.avgColor).gradient
                            : Color.gray.gradient
                    )
                    .frame(width: 16, height: 12)
                    .mask {
                        AudioSpectrumView(isPlaying: $musicManager.isPlaying)
                            .frame(width: 16, height: 12)
                    }
            }
        }
        .frame(width: width, height: height, alignment: .center)
    }
}

/// Right symmetric floating pill capsule showing user-configured dual micro-widgets when music plays (Plan 3).
private struct DetachedMicroStatusSubIslandView: View {
    let width: CGFloat
    let height: CGFloat
    let leftWidget: ClosedNotchMicroWidget
    let rightWidget: ClosedNotchMicroWidget
    let isAbsorbing: Bool
    let enableAmbientGlow: Bool
    let ambientGlowColor: Color
    let enableShadow: Bool
    let onTap: () -> Void

    var body: some View {
        ClosedNotchMicroStatusBar(
            leftWidget: leftWidget == .none && rightWidget == .none ? .aiTodayTokens : leftWidget,
            rightWidget: leftWidget == .none && rightWidget == .none ? .aiTodayCost : rightWidget,
            minWidth: max(120, width - 20),
            height: height
        )
        .padding(.horizontal, 10)
        .frame(width: width, height: height, alignment: .center)
        .modifier(
            ClosedSubIslandShellModifier(
                enableAmbientGlow: enableAmbientGlow,
                ambientGlowColor: ambientGlowColor,
                enableShadow: enableShadow
            )
        )
        .contentShape(Capsule())
        .onTapGesture {
            onTap()
        }
        .offset(x: isAbsorbing ? -32 : 0)
        .scaleEffect(isAbsorbing ? 0.72 : 1.0, anchor: .leading)
        .opacity(isAbsorbing ? 0.0 : 1.0)
    }
}

/// Reusable dual-slot micro-widget bar shown inside the idle single main pill (when no music)
/// OR inside the symmetric right sub-island (when music is playing in Plan 3).
private struct ClosedNotchMicroStatusBar: View {
    @ObservedObject private var aiQuota = AiQuotaManager.shared
    @ObservedObject private var metrics = ClosedNotchMetricsSampler.shared
    @ObservedObject private var notes = QuickNotesManager.shared
    @ObservedObject private var clipboard = ClipboardManager.shared
    @ObservedObject private var inputSource = InputSourceManager.shared
    @ObservedObject private var timerManager = TimerManager.shared
    @ObservedObject private var displayMonitor = SystemDisplayVisibilityMonitor.shared

    let leftWidget: ClosedNotchMicroWidget
    let rightWidget: ClosedNotchMicroWidget
    let minWidth: CGFloat
    let height: CGFloat

    private var needsNet: Bool { leftWidget == .netSpeed || rightWidget == .netSpeed }
    private var needsCpu: Bool { leftWidget == .cpuUsage || rightWidget == .cpuUsage }
    private var needsMem: Bool { leftWidget == .memoryUsage || rightWidget == .memoryUsage }

    var body: some View {
        HStack(spacing: 8) {
            if leftWidget != .none {
                microSlotView(for: leftWidget)
            }
            if leftWidget != .none && rightWidget != .none {
                Circle()
                    .fill(Color.white.opacity(0.24))
                    .frame(width: 2.5, height: 2.5)
            }
            if rightWidget != .none {
                microSlotView(for: rightWidget)
            }
        }
        .frame(minWidth: minWidth)
        .frame(height: height, alignment: .center)
        .onAppear {
            metrics.updateDemand(isVisible: true, needsNet: needsNet, needsCpu: needsCpu, needsMem: needsMem)
            if (leftWidget == .aiTodayTokens || leftWidget == .aiTodayCost || rightWidget == .aiTodayTokens || rightWidget == .aiTodayCost),
               aiQuota.billingSummary == nil {
                Task { await aiQuota.refreshBilling(forceRescan: false) }
            }
        }
        .onChange(of: leftWidget) { _, _ in
            metrics.updateDemand(isVisible: true, needsNet: needsNet, needsCpu: needsCpu, needsMem: needsMem)
        }
        .onChange(of: rightWidget) { _, _ in
            metrics.updateDemand(isVisible: true, needsNet: needsNet, needsCpu: needsCpu, needsMem: needsMem)
        }
        .onChange(of: displayMonitor.shouldPauseVisibleAnimations) { _, paused in
            metrics.updateDemand(isVisible: !paused, needsNet: needsNet, needsCpu: needsCpu, needsMem: needsMem)
        }
        .onDisappear {
            metrics.updateDemand(isVisible: false, needsNet: false, needsCpu: false, needsMem: false)
        }
    }

    @ViewBuilder
    private func microSlotView(for widget: ClosedNotchMicroWidget) -> some View {
        switch widget {
        case .aiTodayTokens:
            let tokens = aiQuota.billingSummary?.today.tokens ?? 0
            HStack(spacing: 3.5) {
                Image(systemName: "sparkles")
                    .font(.system(size: 9, weight: .semibold))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(Color(red: 0.35, green: 0.80, blue: 1.0))
                Text(ClosedNotchMetricsSampler.formatCompactTokens(tokens))
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .foregroundStyle(.white.opacity(0.92))
                    .lineLimit(1)
            }

        case .aiTodayCost:
            let cost = aiQuota.billingSummary?.today.costUSD ?? 0
            HStack(spacing: 2) {
                Text(String(format: "$%.2f", cost))
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .foregroundStyle(Color(red: 0.40, green: 0.88, blue: 0.65))
                    .lineLimit(1)
            }

        case .aiLowestQuota:
            let lowest = aiQuota.visibleSnapshots.filter(\.available).map(\.primaryRemainingPercent).min()
            let pct = Int(round(lowest ?? 100))
            let color: Color = pct <= 15 ? .red : (pct <= 35 ? .orange : Color(red: 0.32, green: 0.84, blue: 0.56))
            HStack(spacing: 3) {
                Image(systemName: "bolt.fill")
                    .font(.system(size: 8.5, weight: .bold))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(color)
                Text(lowest == nil ? "—" : "\(pct)%")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .foregroundStyle(.white.opacity(0.92))
                    .lineLimit(1)
            }

        case .clock:
            TimelineView(.everyMinute) { context in
                Text(Self.clockFormatter.string(from: context.date))
                    .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .foregroundStyle(.white.opacity(0.92))
                    .lineLimit(1)
            }

        case .dateClock:
            TimelineView(.everyMinute) { context in
                Text(Self.dateClockFormatter.string(from: context.date))
                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .foregroundStyle(.white.opacity(0.90))
                    .lineLimit(1)
            }

        case .netSpeed:
            HStack(spacing: 6) {
                HStack(spacing: 2) {
                    Text("↑")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(Color(red: 0.98, green: 0.68, blue: 0.24))
                    Text(ClosedNotchMetricsSampler.formatCompactSpeed(metrics.uploadBytesPerSec))
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                        .foregroundStyle(.white.opacity(0.88))
                }
                HStack(spacing: 2) {
                    Text("↓")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(Color(red: 0.24, green: 0.80, blue: 0.98))
                    Text(ClosedNotchMetricsSampler.formatCompactSpeed(metrics.downloadBytesPerSec))
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                        .foregroundStyle(.white.opacity(0.94))
                }
            }
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)

        case .cpuUsage:
            HStack(spacing: 3) {
                Image(systemName: "cpu")
                    .font(.system(size: 9, weight: .semibold))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(metrics.cpuPercent >= 80 ? .orange : Color.cyan.opacity(0.88))
                Text("\(metrics.cpuPercent)%")
                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .foregroundStyle(.white.opacity(0.90))
                    .lineLimit(1)
            }

        case .memoryUsage:
            HStack(spacing: 3) {
                Image(systemName: "memorychip")
                    .font(.system(size: 9, weight: .semibold))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(metrics.memoryPercent >= 85 ? .orange : Color(red: 0.66, green: 0.56, blue: 1.0))
                Text("\(metrics.memoryPercent)%")
                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .foregroundStyle(.white.opacity(0.90))
                    .lineLimit(1)
            }

        case .activeInputSource:
            let isCN = inputSource.currentLanguage == .chinese
            Text(inputSource.currentLanguage.shortBadge)
                .font(.system(size: 10, weight: .bold, design: .rounded))
                .foregroundStyle(.black)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(
                    Capsule().fill(isCN ? Color(red: 0.98, green: 0.64, blue: 0.18) : Color(red: 0.25, green: 0.76, blue: 0.98))
                )

        case .clipboardCount:
            HStack(spacing: 3) {
                Image(systemName: "doc.on.clipboard")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.72))
                Text("\(clipboard.items.count)")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.90))
            }

        case .pendingNotes:
            let pending = notes.notes.filter { !$0.isCompleted }.count
            HStack(spacing: 3) {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Color(red: 0.99, green: 0.76, blue: 0.30))
                Text("\(pending)")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.90))
            }

        case .pomodoro:
            let running = timerManager.countdownPhase == .running
            HStack(spacing: 3) {
                Image(systemName: "timer")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(running ? Color(red: 0.98, green: 0.45, blue: 0.09) : .white.opacity(0.65))
                Text(TimerManager.formatCountdown(running ? timerManager.countdownRemaining() : 1500))
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.90))
                    .lineLimit(1)
            }

        case .dayProgress:
            TimelineView(.everyMinute) { context in
                let cal = Calendar.current
                let start = cal.startOfDay(for: context.date)
                let frac = max(0, min(1, context.date.timeIntervalSince(start) / 86400.0))
                timeProgressMicroView(label: "日", fraction: frac, tint: Color(red: 0.28, green: 0.78, blue: 0.98))
            }

        case .weekProgress:
            TimelineView(.everyMinute) { context in
                let cal = Calendar.current
                let weekday = cal.component(.weekday, from: context.date) // 1=Sun, 2=Mon...
                let mondayBasedDay = (weekday + 5) % 7 // 0=Mon ... 6=Sun
                let startOfDay = cal.startOfDay(for: context.date)
                let secsToday = context.date.timeIntervalSince(startOfDay)
                let frac = max(0, min(1, (Double(mondayBasedDay) * 86400.0 + secsToday) / (7.0 * 86400.0)))
                timeProgressMicroView(label: "周", fraction: frac, tint: Color(red: 0.34, green: 0.86, blue: 0.62))
            }

        case .yearProgress:
            TimelineView(.everyMinute) { context in
                let cal = Calendar.current
                let year = cal.component(.year, from: context.date)
                let startOfYear = cal.date(from: DateComponents(year: year, month: 1, day: 1)) ?? context.date
                let nextYear = cal.date(from: DateComponents(year: year + 1, month: 1, day: 1)) ?? context.date.addingTimeInterval(365 * 86400)
                let span = max(86400, nextYear.timeIntervalSince(startOfYear))
                let frac = max(0, min(1, context.date.timeIntervalSince(startOfYear) / span))
                timeProgressMicroView(label: "年", fraction: frac, tint: Color(red: 0.98, green: 0.72, blue: 0.28))
            }

        case .none:
            EmptyView()
        }
    }

    private func timeProgressMicroView(label: String, fraction: Double, tint: Color) -> some View {
        let pct = Int(round(fraction * 100))
        return HStack(spacing: 4) {
            Text("\(label) \(pct)%")
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.90))
                .lineLimit(1)
            Capsule()
                .fill(Color.white.opacity(0.16))
                .frame(width: 24, height: 3.5)
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(tint)
                        .frame(width: max(3, 24 * fraction), height: 3.5)
                }
        }
    }

    private static let clockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private static let dateClockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "M/d HH:mm"
        return f
    }()
}

private struct NotchFloatingHintPill: View {
    let text: String

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "sparkles")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.75))
            Text(text)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.88))
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background {
            Capsule()
                .fill(.ultraThinMaterial)
                .environment(\.colorScheme, .dark)
                .overlay(Capsule().fill(Color.black.opacity(0.62)))
        }
        .overlay(
            Capsule()
                .stroke(Color.white.opacity(0.16), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.38), radius: 4, x: 0, y: 1)
        .padding(.bottom, 5)
        .allowsHitTesting(false)
    }
}

#Preview {
    let vm = BoringViewModel()
    vm.open()
    return ContentView()
        .environmentObject(vm)
        .frame(width: vm.notchSize.width, height: vm.notchSize.height)
}
