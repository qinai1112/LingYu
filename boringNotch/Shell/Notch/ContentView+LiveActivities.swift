import AVFoundation
import Combine
import Defaults
import KeyboardShortcuts
import SwiftUI
import SwiftUIIntrospect
import UniformTypeIdentifiers

@MainActor
extension ContentView {
    var activeBuiltinLiveActivities: [LiveActivityItem] {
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

    func triggerClosedJellyTap() {
        closedJellyPulse = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
            closedJellyPulse = false
        }
    }

    func handleSideBubbleTap(_ item: LiveActivityItem, slots: LiveActivitySlotState) {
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

    func openActivityDetail(_ item: LiveActivityItem) {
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
}
