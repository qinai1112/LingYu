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
    @State private var hoverTask: Task<Void, Never>?
    @State private var isHovering: Bool = false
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

    // Shared interactive spring for movement/resizing to avoid conflicting animations
    private let animationSpring = Animation.interactiveSpring(response: 0.38, dampingFraction: 0.8, blendDuration: 0)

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

    private var effectiveClosedLyricsWidth: CGFloat {
        min(450, max(220, closedNotchLyricsWidth))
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

        if recorderManager.isActiveRecording && vm.notchState == .closed {
            chinWidth += 110
        } else if (kvmManager.isActiveSession || kvmManager.statusBanner != nil) && vm.notchState == .closed {
            chinWidth += 136
        } else if recorderManager.isShowingSavedBanner && vm.notchState == .closed {
            chinWidth += 116
        } else if screenshotManager.isShowingIngestion && vm.notchState == .closed {
            chinWidth += 126
        } else if case .converting = converterManager.phase, vm.notchState == .closed {
            chinWidth += 90
        } else if archiveManager.shouldShowClosedBanner && vm.notchState == .closed {
            chinWidth += 110
        } else if transferManager.shouldShowClosedBanner && vm.notchState == .closed {
            chinWidth += 96
        } else if timerManager.isCountdownCompleted && vm.notchState == .closed {
            chinWidth += 140
        } else if aiQuotaManager.lowQuotaBanner != nil && vm.notchState == .closed {
            chinWidth += 126
        } else if inputSourceManager.closedNotchBadge != nil && vm.notchState == .closed {
            chinWidth += 78
        } else if isMusicLiveActivityShowing {
            chinWidth += (2 * max(0, vm.effectiveClosedNotchHeight - 12) + 20)
            if shouldShowClosedNotchLyrics {
                chinWidth += max(0, effectiveClosedLyricsWidth - vm.closedNotchSize.width)
            }
            if shouldCoexistTimerWithMusic {
                chinWidth += 64
            }
        } else if timerManager.shouldShowClosedPill && vm.notchState == .closed && !vm.hideOnClosed {
            chinWidth += 86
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
        
        ZStack(alignment: .top) {
            VStack(spacing: 0) {
                let mainLayout = NotchLayout()
                    .frame(alignment: .top)
                    .padding(
                        .horizontal,
                        vm.notchState == .open
                        ? Defaults[.cornerRadiusScaling]
                        ? (cornerRadiusInsets.opened.top) : (cornerRadiusInsets.opened.bottom)
                        : cornerRadiusInsets.closed.bottom
                    )
                    .padding([.horizontal, .bottom], vm.notchState == .open ? 12 : 0)
                    .background(.black)
                    .clipShape(currentNotchShape)
                    .overlay(alignment: .top) {
                        Rectangle()
                            .fill(.black)
                            .frame(height: 1)
                            .padding(.horizontal, topCornerRadius)
                    }
                    .shadow(
                        color: ((vm.notchState == .open || isHovering) && Defaults[.enableShadow])
                            ? .black.opacity(0.7) : .clear, radius: Defaults[.cornerRadiusScaling] ? 6 : 4
                    )
                    .padding(
                        .bottom,
                        vm.effectiveClosedNotchHeight == 0 ? 10 : 0
                    )
                
                mainLayout
                    .frame(height: vm.notchState == .open ? vm.notchSize.height : nil)
                    .conditionalModifier(true) { view in
                        let openAnimation = Animation.spring(response: 0.42, dampingFraction: 0.8, blendDuration: 0)
                        let closeAnimation = Animation.spring(response: 0.45, dampingFraction: 1.0, blendDuration: 0)
                        
                        return view
                            .animation(vm.notchState == .open ? openAnimation : closeAnimation, value: vm.notchState)
                            .animation(.smooth, value: gestureProgress)
                    }
                    .contentShape(Rectangle())
                    .onHover { hovering in
                        handleHover(hovering)
                    }
                    .onTapGesture {
                        if recorderManager.isActiveRecording && vm.notchState == .closed {
                            Defaults[.captureTabSubMode] = "recording"
                            coordinator.currentView = .screenshots
                        } else if recorderManager.isShowingSavedBanner && vm.notchState == .closed {
                            recorderManager.dismissSavedBanner()
                            Defaults[.captureTabSubMode] = "recording"
                            coordinator.currentView = .screenshots
                        } else if screenshotManager.isShowingIngestion && vm.notchState == .closed {
                            screenshotManager.dismissIngestionImmediately()
                            Defaults[.captureTabSubMode] = "screenshots"
                            coordinator.currentView = .screenshots
                        } else if case .converting = converterManager.phase, vm.notchState == .closed {
                            converterManager.activeSubMode = .convert
                            coordinator.currentView = .converter
                        } else if archiveManager.shouldShowClosedBanner && vm.notchState == .closed {
                            archiveManager.dismissClosedDoneBanner()
                            converterManager.activeSubMode = .archive
                            coordinator.currentView = .converter
                        } else if transferManager.shouldShowClosedBanner && vm.notchState == .closed {
                            coordinator.currentView = .transfer
                        } else if (timerManager.isCountdownCompleted || (timerManager.shouldShowClosedPill && !isMusicLiveActivityShowing)) && vm.notchState == .closed {
                            calculatorManager.activeSubTab = .timer
                            coordinator.currentView = .calculator
                        } else if (aiQuotaManager.lowQuotaBanner != nil || (!aiQuotaManager.idleMiniRingSnapshots.isEmpty && !isMusicLiveActivityShowing)) && vm.notchState == .closed {
                            aiQuotaManager.dismissLowQuotaBanner()
                            aiQuotaManager.activeDeckSubMode = .aiQuota
                            coordinator.currentView = .mediaDeck
                        }
                        doOpen()
                    }
                    .conditionalModifier(Defaults[.enableGestures]) { view in
                        view
                            .panGesture(direction: .down) { translation, phase in
                                handleDownGesture(translation: translation, phase: phase)
                            }
                    }
                    .conditionalModifier(Defaults[.closeGestureEnabled] && Defaults[.enableGestures]) { view in
                        view
                            .panGesture(direction: .up) { translation, phase in
                                handleUpGesture(translation: translation, phase: phase)
                            }
                    }
                    .onReceive(NotificationCenter.default.publisher(for: .sharingDidFinish)) { _ in
                        if vm.notchState == .open && !isHovering && !vm.isBatteryPopoverActive && !hasNotchKeyboardFocus && !shouldPreventAutoCloseForTranslation {
                            hoverTask?.cancel()
                            hoverTask = Task {
                                try? await Task.sleep(for: .milliseconds(100))
                                guard !Task.isCancelled else { return }
                                await MainActor.run {
                                    if self.vm.notchState == .open && !self.isHovering && !self.vm.isBatteryPopoverActive && !SharingStateManager.shared.preventNotchClose && !self.hasNotchKeyboardFocus && !self.shouldPreventAutoCloseForTranslation {
                                        self.vm.close()
                                    }
                                }
                            }
                        }
                    }
                    .onChange(of: vm.notchState) { _, newState in
                        if newState == .closed {
                            hoverTask?.cancel()
                            hoverTask = nil
                            if isHovering {
                                withAnimation {
                                    isHovering = false
                                }
                            }
                        }
                    }
                    .onChange(of: vm.isBatteryPopoverActive) {
                        if !vm.isBatteryPopoverActive && !isHovering && vm.notchState == .open && !SharingStateManager.shared.preventNotchClose && !hasNotchKeyboardFocus && !shouldPreventAutoCloseForTranslation {
                            hoverTask?.cancel()
                            hoverTask = Task {
                                try? await Task.sleep(for: .milliseconds(100))
                                guard !Task.isCancelled else { return }
                                await MainActor.run {
                                    if !self.vm.isBatteryPopoverActive && !self.isHovering && self.vm.notchState == .open && !SharingStateManager.shared.preventNotchClose && !self.hasNotchKeyboardFocus && !self.shouldPreventAutoCloseForTranslation {
                                        self.vm.close()
                                    }
                                }
                            }
                        }
                    }
                    .sensoryFeedback(.alignment, trigger: haptics)
                    .contextMenu {
                        Button("Settings") {
                            DispatchQueue.main.async {
                                SettingsWindowController.shared.showWindow()
                            }
                        }
                        .keyboardShortcut(KeyEquivalent(","), modifiers: .command)
                        //                    Button("Edit") { // Doesnt work....
                        //                        let dn = DynamicNotch(content: EditPanelView())
                        //                        dn.toggle()
                        //                    }
                        //                    .keyboardShortcut("E", modifiers: .command)
                    }
                if vm.chinHeight > 0 {
                    Rectangle()
                        .fill(Color.black.opacity(0.01))
                        .frame(width: computedChinWidth, height: vm.chinHeight)
                }
            }
        }
        .padding(.bottom, 8)
        .frame(maxWidth: windowSize.width, maxHeight: windowSize.height, alignment: .top)
        .compositingGroup()
        .scaleEffect(
            x: gestureScale,
            y: gestureScale,
            anchor: .top
        )
        .animation(.smooth, value: gestureProgress)
        .background(dragDetector)
        .preferredColorScheme(.dark)
        .environmentObject(vm)
        .modifier(AppleTranslationNotchModifier())
        .onChange(of: translationManager.wantsKeyboardFocus) { _, focused in
            if !focused && !isHovering && vm.notchState == .open && !vm.isBatteryPopoverActive && !SharingStateManager.shared.preventNotchClose && !hasNotchKeyboardFocus && !shouldPreventAutoCloseForTranslation {
                hoverTask?.cancel()
                hoverTask = Task {
                    try? await Task.sleep(for: .milliseconds(150))
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        if !self.hasNotchKeyboardFocus && !self.shouldPreventAutoCloseForTranslation && !self.isHovering && self.vm.notchState == .open && !SharingStateManager.shared.preventNotchClose {
                            self.vm.close()
                        }
                    }
                }
            }
        }
        .onChange(of: calculatorManager.wantsKeyboardFocus) { _, focused in
            if !focused && !isHovering && vm.notchState == .open && !vm.isBatteryPopoverActive && !SharingStateManager.shared.preventNotchClose && !hasNotchKeyboardFocus && !shouldPreventAutoCloseForTranslation {
                hoverTask?.cancel()
                hoverTask = Task {
                    try? await Task.sleep(for: .milliseconds(150))
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        if !self.hasNotchKeyboardFocus && !self.shouldPreventAutoCloseForTranslation && !self.isHovering && self.vm.notchState == .open && !SharingStateManager.shared.preventNotchClose {
                            self.vm.close()
                        }
                    }
                }
            }
        }
        .onChange(of: timerManager.wantsKeyboardFocus) { _, focused in
            if !focused && !isHovering && vm.notchState == .open && !vm.isBatteryPopoverActive && !SharingStateManager.shared.preventNotchClose && !hasNotchKeyboardFocus && !shouldPreventAutoCloseForTranslation {
                hoverTask?.cancel()
                hoverTask = Task {
                    try? await Task.sleep(for: .milliseconds(150))
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        if !self.hasNotchKeyboardFocus && !self.shouldPreventAutoCloseForTranslation && !self.isHovering && self.vm.notchState == .open && !SharingStateManager.shared.preventNotchClose {
                            self.vm.close()
                        }
                    }
                }
            }
        }
        .onChange(of: transferManager.wantsKeyboardFocus) { _, focused in
            if !focused && !isHovering && vm.notchState == .open && !vm.isBatteryPopoverActive && !SharingStateManager.shared.preventNotchClose && !hasNotchKeyboardFocus && !shouldPreventAutoCloseForTranslation {
                hoverTask?.cancel()
                hoverTask = Task {
                    try? await Task.sleep(for: .milliseconds(150))
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        if !self.hasNotchKeyboardFocus && !self.shouldPreventAutoCloseForTranslation && !self.isHovering && self.vm.notchState == .open && !SharingStateManager.shared.preventNotchClose {
                            self.vm.close()
                        }
                    }
                }
            }
        }
        .onChange(of: archiveManager.wantsKeyboardFocus) { _, focused in
            if !focused && !isHovering && vm.notchState == .open && !vm.isBatteryPopoverActive && !SharingStateManager.shared.preventNotchClose && !hasNotchKeyboardFocus && !shouldPreventAutoCloseForTranslation {
                hoverTask?.cancel()
                hoverTask = Task {
                    try? await Task.sleep(for: .milliseconds(150))
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        if !self.hasNotchKeyboardFocus && !self.shouldPreventAutoCloseForTranslation && !self.isHovering && self.vm.notchState == .open && !SharingStateManager.shared.preventNotchClose {
                            self.vm.close()
                        }
                    }
                }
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

    @ViewBuilder
    func NotchLayout() -> some View {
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
                    if recorderManager.isActiveRecording && vm.notchState == .closed {
                        RecordingLiveBanner()
                            .transition(.opacity)
                    } else if (kvmManager.isActiveSession || kvmManager.statusBanner != nil) && vm.notchState == .closed {
                        KvmLiveBanner()
                            .transition(.opacity)
                    } else if recorderManager.isShowingSavedBanner && vm.notchState == .closed {
                        RecordingSavedBanner()
                            .transition(.opacity)
                    } else if screenshotManager.isShowingIngestion && vm.notchState == .closed {
                        ScreenshotIngestionBanner()
                            .transition(.opacity)
                    } else if case .converting = converterManager.phase, vm.notchState == .closed {
                        ConverterProgressBanner()
                            .transition(.opacity)
                    } else if archiveManager.shouldShowClosedBanner && vm.notchState == .closed {
                        ArchiveProgressBanner()
                            .transition(.opacity)
                    } else if transferManager.shouldShowClosedBanner && vm.notchState == .closed {
                        QuickTransferProgressBanner()
                            .transition(.opacity)
                    } else if timerManager.isCountdownCompleted && vm.notchState == .closed {
                        TimerClosedBanner(hasHardwareNotch: hasHardwareNotch)
                            .transition(.opacity)
                    } else if let quotaAlert = aiQuotaManager.lowQuotaBanner, vm.notchState == .closed {
                        AiQuotaClosedAlertBanner(alert: quotaAlert)
                            .transition(.opacity)
                    } else if let lang = inputSourceManager.closedNotchBadge, vm.notchState == .closed {
                        InputSourceClosedBanner(language: lang)
                            .transition(.opacity)
                    } else if coordinator.sneakPeek.show && Defaults[.inlineHUD] && (coordinator.sneakPeek.type != .music) && (coordinator.sneakPeek.type != .battery) && vm.notchState == .closed {
                          InlineHUD(type: $coordinator.sneakPeek.type, value: $coordinator.sneakPeek.value, icon: $coordinator.sneakPeek.icon, hoverAnimation: $isHovering, gestureProgress: $gestureProgress)
                              .transition(.opacity)
                      } else if isMusicLiveActivityShowing {
                          MusicLiveActivity()
                              .frame(alignment: .center)
                      } else if timerManager.shouldShowClosedPill && vm.notchState == .closed && !vm.hideOnClosed {
                          TimerClosedBanner(hasHardwareNotch: hasHardwareNotch)
                              .transition(.opacity)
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
                .transition(
                    .scale(scale: 0.8, anchor: .top)
                    .combined(with: .opacity)
                    .animation(.smooth(duration: 0.35))
                )
                .zIndex(1)
                .allowsHitTesting(vm.notchState == .open)
                .opacity(gestureProgress != 0 ? 1.0 - min(abs(gestureProgress) * 0.1, 0.3) : 1.0)
            }
        }
        .onDrop(
            of: DropInfo.lingyuAcceptedDropTypes,
            delegate: NotchUniversalDropDelegate(
                isTargeted: $vm.generalDropTargeting,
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
                            TimelineView(.animation(minimumInterval: 0.45)) { timeline in
                                let _ = lyricsTimeOffset
                                let elapsed = musicManager.estimatedPlaybackPosition(at: timeline.date)
                                let state = musicManager.lyricState(at: elapsed)
                                let isIntro = state.current.isEmpty
                                let displayLine = isIntro ? "♪ \(musicManager.songTitle)" : state.current

                                Text(displayLine)
                                    .font(.system(size: isIntro ? 11.5 : 12.5, weight: isIntro ? .regular : .medium))
                                    .foregroundStyle(isIntro ? Color.white.opacity(0.75) : Color.white)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.84)
                                    .truncationMode(.tail)
                                    .frame(width: max(120, effectiveClosedLyricsWidth - 16), alignment: .center)
                                    .id(displayLine)
                                    .transition(.opacity)
                                    .animation(.easeInOut(duration: 0.2), value: displayLine)
                            }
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
                .animation(.spring(response: 0.38, dampingFraction: 0.85), value: shouldShowClosedNotchLyrics)
                .animation(.spring(response: 0.38, dampingFraction: 0.85), value: effectiveClosedLyricsWidth)

            if shouldCoexistTimerWithMusic {
                TimerCoexistenceChip {
                    calculatorManager.activeSubTab = .timer
                    coordinator.currentView = .calculator
                    doOpen()
                }
                .transition(.scale(scale: 0.85).combined(with: .opacity))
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
                    delegate: LingYuFileDropDelegate(isTargeted: $vm.dragDetectorTargeting) { providers in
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
        withAnimation(animationSpring) {
            vm.open()
        }
    }

    // MARK: - Hover Management

    private func handleHover(_ hovering: Bool) {
        if coordinator.firstLaunch { return }
        hoverTask?.cancel()
        
        if hovering {
            withAnimation(animationSpring) {
                isHovering = true
            }
            
            if vm.notchState == .closed && Defaults[.enableHaptics] {
                haptics.toggle()
            }
            
            guard vm.notchState == .closed,
                  !coordinator.sneakPeek.show,
                  !recorderManager.isActiveRecording,
                  Defaults[.openNotchOnHover] else { return }
            
            hoverTask = Task {
                try? await Task.sleep(for: .seconds(Defaults[.minimumHoverDuration]))
                guard !Task.isCancelled else { return }
                
                await MainActor.run {
                    guard self.vm.notchState == .closed,
                          self.isHovering,
                          !self.coordinator.sneakPeek.show else { return }
                    
                    self.doOpen()
                }
            }
        } else {
            hoverTask = Task {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled else { return }
                
                await MainActor.run {
                    withAnimation(animationSpring) {
                        self.isHovering = false
                    }
                    
                    if (NSEvent.pressedMouseButtons & 1) != 0 || self.vm.anyDropZoneTargeting {
                        return
                    }
                    if self.vm.notchState == .open && !self.vm.isBatteryPopoverActive && !SharingStateManager.shared.preventNotchClose && !self.hasNotchKeyboardFocus && !self.shouldPreventAutoCloseForTranslation {
                        self.vm.close()
                    }
                }
            }
        }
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
    let onPerformFallbackDrop: ([NSItemProvider]) -> Bool

    func validateDrop(info: DropInfo) -> Bool {
        info.hasItemsConforming(to: DropInfo.lingyuAcceptedDropTypes)
    }

    func dropEntered(info: DropInfo) {
        isTargeted = true
        let pt = NSEvent.mouseLocation
        Task { @MainActor in
            FileConverterManager.shared.handleDragScreenLocation(pt)
        }
    }

    func dropExited(info: DropInfo) {
        isTargeted = false
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        // Always advertise .copy so macOS never turns the cursor into a forbidden symbol or blocks child drops
        isTargeted = true
        let pt = NSEvent.mouseLocation
        Task { @MainActor in
            FileConverterManager.shared.handleDragScreenLocation(pt)
        }
        return DropProposal(operation: .copy)
    }

    func performDrop(info: DropInfo) -> Bool {
        isTargeted = false
        let providers = info.lingyuPreferredItemProviders()
        guard !providers.isEmpty else { return false }
        return onPerformFallbackDrop(providers)
    }
}

#Preview {
    let vm = BoringViewModel()
    vm.open()
    return ContentView()
        .environmentObject(vm)
        .frame(width: vm.notchSize.width, height: vm.notchSize.height)
}
