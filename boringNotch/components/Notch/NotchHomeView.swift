//
//  NotchHomeView.swift
//  boringNotch
//
//  Created by Hugo Persson on 2024-08-18.
//  Modified by Harsh Vardhan Goswami & Richard Kunkli & Mustafa Ramadan
//

import AppKit
import Combine
import Defaults
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Music Player Components

struct MusicPlayerView: View {
    @EnvironmentObject var vm: BoringViewModel
    let albumArtNamespace: Namespace.ID

    var body: some View {
        HStack {
            AlbumArtView(vm: vm, albumArtNamespace: albumArtNamespace)
                .frame(width: vm.isCameraExpanded ? 66 : 94, height: vm.isCameraExpanded ? 66 : 94)
                .padding(5)
            MusicControlsView()
        }
    }
}

struct AlbumArtView: View {
    @ObservedObject var musicManager = MusicManager.shared
    @ObservedObject var vm: BoringViewModel
    let albumArtNamespace: Namespace.ID

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            if Defaults[.lightingEffect] {
                albumArtBackground
            }
            albumArtButton
        }
    }

    private var albumArtBackground: some View {
        Image(nsImage: musicManager.albumArt)
            .resizable()
            .clipped()
            .clipShape(
                RoundedRectangle(
                    cornerRadius: Defaults[.cornerRadiusScaling]
                        ? MusicPlayerImageSizes.cornerRadiusInset.opened
                        : MusicPlayerImageSizes.cornerRadiusInset.closed)
            )
            .aspectRatio(1, contentMode: .fit)
            .scaleEffect(x: 1.3, y: 1.4)
            .rotationEffect(.degrees(92))
            .blur(radius: 40)
            .opacity(musicManager.isPlaying ? 0.22 : 0)
    }

    private var albumArtButton: some View {
        ZStack {
            Button {
                musicManager.openMusicApp()
            } label: {
                ZStack(alignment:.bottomTrailing) {
                    albumArtImage
                    appIconOverlay
                }
            }
            .buttonStyle(PlainButtonStyle())
            .scaleEffect(musicManager.isPlaying ? 1 : 0.88)
            .animation(.spring(response: 0.34, dampingFraction: 0.78), value: musicManager.isPlaying)
            .contextMenu {
                if let bid = musicManager.bundleIdentifier, !bid.isEmpty {
                    let appName = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first?.localizedName
                        ?? musicManager.availableMediaSources.first(where: { $0.bundleIdentifier == bid })?.displayName
                        ?? (bid.components(separatedBy: ".").last ?? bid)
                    Button("打开 \(appName)") {
                        musicManager.openMusicApp()
                    }
                    Divider()
                    Button("忽略「\(appName)」（不再在灵动岛显示）") {
                        musicManager.ignoreMediaApp(bundleIdentifier: bid, displayName: appName)
                    }
                }
            }
            
            albumArtDarkOverlay
        }
    }

    private var albumArtDarkOverlay: some View {
        RoundedRectangle(
            cornerRadius: Defaults[.cornerRadiusScaling]
                ? MusicPlayerImageSizes.cornerRadiusInset.opened
                : MusicPlayerImageSizes.cornerRadiusInset.closed,
            style: .continuous
        )
        .fill(Color.black.opacity(musicManager.isPlaying ? 0 : 0.42))
        .aspectRatio(1, contentMode: .fit)
        .scaleEffect(musicManager.isPlaying ? 1 : 0.88)
        .animation(.spring(response: 0.34, dampingFraction: 0.82), value: musicManager.isPlaying)
        .allowsHitTesting(false)
    }
                

    private var albumArtImage: some View {
        Image(nsImage: musicManager.albumArt)
            .resizable()
            .aspectRatio(1, contentMode: .fit)
            .matchedGeometryEffect(id: "albumArt", in: albumArtNamespace)
            .clipped()
            .clipShape(
                RoundedRectangle(
                    cornerRadius: Defaults[.cornerRadiusScaling]
                        ? MusicPlayerImageSizes.cornerRadiusInset.opened
                        : MusicPlayerImageSizes.cornerRadiusInset.closed,
                    style: .continuous)
            )
    }

    @ViewBuilder
    private var appIconOverlay: some View {
        if vm.notchState == .open && !musicManager.usingAppIconForArtwork {
            AppIcon(for: musicManager.bundleIdentifier ?? "com.apple.Music")
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: 22, height: 22)
                .offset(x: 5, y: 5)
                .transition(.scale.combined(with: .opacity))
                .zIndex(2)
        }
    }
}

struct MusicControlsView: View {
    @ObservedObject var musicManager = MusicManager.shared
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject var coordinator = BoringViewCoordinator.shared
    @ObservedObject var webcamManager = WebcamManager.shared
    @ObservedObject var displayMonitor = SystemDisplayVisibilityMonitor.shared
    @State private var sliderValue: Double = 0
    @State private var dragging: Bool = false
    @State private var lastDragged: Date = .distantPast
    @Default(.musicControlSlots) private var slotConfig
    @Default(.musicControlSlotLimit) private var slotLimit
    @Default(.enableLyrics) private var enableLyrics
    @Default(.lyricsTimeOffset) private var lyricsTimeOffset

    private var isHomeMusicVisible: Bool {
        vm.notchState == .open && coordinator.currentView == .home && !displayMonitor.shouldPauseVisibleAnimations
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            songInfoAndSlider
            slotToolbar
        }
        .buttonStyle(PlainButtonStyle())
    }

    private var songInfoAndSlider: some View {
        GeometryReader { geo in
            VStack(alignment: .leading, spacing: 4) {
                songInfo(width: geo.size.width)
                musicSlider
            }
        }
        .padding(.top, 7)
        .padding(.leading, 2)
    }

    private func songInfo(width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 6) {
                MarqueeText(
                    $musicManager.songTitle, font: .headline, nsFont: .headline, textColor: .white,
                    frameWidth: max(60, width - 58))
                Spacer(minLength: 0)
                Button {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.84)) {
                        QuickNotesManager.shared.requestQuickEntry()
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "square.and.pencil")
                            .font(.system(size: 9, weight: .semibold))
                        Text("速记")
                            .font(.system(size: 9.5, weight: .semibold))
                    }
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .islandSurface(IslandStyle.raised, radius: 7)
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help("一键直达速记便签并开始记录（快捷键 ⌥N）")
            }
            let multiSources = musicManager.availableMediaSources
            let hasMultiSources = multiSources.count >= 2
            let visibleSourceCount = min(multiSources.count, 4)
            let switcherReserve: CGFloat = hasMultiSources ? (CGFloat(visibleSourceCount) * 20.5 + 16) : 0
            HStack(alignment: .center, spacing: 6) {
                MarqueeText(
                    $musicManager.artistName,
                    font: .headline,
                    nsFont: .headline,
                    textColor: Defaults[.playerColorTinting]
                        ? Color(nsColor: musicManager.avgColor)
                            .ensureMinimumBrightness(factor: 0.6) : .gray,
                    frameWidth: max(48, width - switcherReserve)
                )
                .fontWeight(.medium)
                if hasMultiSources {
                    Spacer(minLength: 0)
                    MediaSourceSwitcherPill(
                        sources: Array(multiSources.prefix(4)),
                        onSelect: { source in
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                                MusicManager.shared.selectMediaSource(id: source.id)
                            }
                        }
                    )
                    .transition(.opacity.combined(with: .scale(scale: 0.92)))
                }
            }
            if enableLyrics {
                ExpandedSyncedLyricsView(
                    width: width,
                    isVisible: isHomeMusicVisible,
                    lyricsTimeOffset: lyricsTimeOffset
                )
            }
        }
    }

    private var musicSlider: some View {
        // Keep a single stable MusicSliderView identity across dragging/playing changes
        // so CustomSlider's DragGesture and NotchInteractionLock are never torn down mid-drag.
        let isTickActive = isHomeMusicVisible
            && musicManager.isPlaying
            && musicManager.playbackRate > 0
            && musicManager.songDuration > 0.5
        return MusicSliderView(
            sliderValue: $sliderValue,
            duration: $musicManager.songDuration,
            lastDragged: $lastDragged,
            color: musicManager.avgColor,
            dragging: $dragging,
            isTickActive: isTickActive,
            isVisible: isHomeMusicVisible,
            timestampDate: musicManager.timestampDate,
            elapsedTime: musicManager.elapsedTime,
            playbackRate: musicManager.playbackRate,
            isPlaying: musicManager.isPlaying
        ) { newValue in
            MusicManager.shared.seek(to: newValue)
        }
        .padding(.top, 5)
        .frame(height: 36)
    }

    private var slotToolbar: some View {
        let slots = activeSlots
        return HStack(spacing: 6) {
            ForEach(Array(slots.enumerated()), id: \.offset) { index, slot in
                slotView(for: slot)
                    .frame(alignment: .center)
            }
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    enableLyrics.toggle()
                }
            } label: {
                Text("词")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(enableLyrics ? Color.cyan : Color.gray.opacity(0.75))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2.5)
                    .background(
                        Capsule()
                            .fill(enableLyrics ? Color.cyan.opacity(0.20) : Color.white.opacity(0.08))
                    )
            }
            .buttonStyle(.plain)
            .help(enableLyrics ? "点击隐藏实时歌词" : "点击显示实时歌词")
        }
        .frame(maxWidth: .infinity, alignment: .center)
    }

    private var activeSlots: [MusicControlButton] {
        let sanitizedLimit = min(
            max(slotLimit, MusicControlButton.minSlotCount),
            MusicControlButton.maxSlotCount
        )
        let padded = slotConfig.padded(to: sanitizedLimit, filler: .none)
        let result = Array(padded.prefix(sanitizedLimit))
        // If calendar and camera are both visible alongside music, hide the edge slots
        let shouldHideEdges = Defaults[.showCalendar] && Defaults[.showMirror] && webcamManager.cameraAvailable && vm.isCameraExpanded
        if shouldHideEdges && result.count >= 5 {
            return Array(result.dropFirst().dropLast())
        }

        return result
    }

    @ViewBuilder
    private func slotView(for slot: MusicControlButton) -> some View {
        switch slot {
        case .shuffle:
            HoverButton(icon: "shuffle", iconColor: musicManager.isShuffled ? .red : .primary, scale: .medium) {
                MusicManager.shared.toggleShuffle()
            }
        case .previous:
            HoverButton(icon: "backward.fill", scale: .medium) {
                MusicManager.shared.previousTrack()
            }
        case .playPause:
            HoverButton(icon: musicManager.isPlaying ? "pause.fill" : "play.fill", scale: .large) {
                MusicManager.shared.togglePlay()
            }
            .background(Circle().fill(Color.white.opacity(0.09)).allowsHitTesting(false))
        case .next:
            HoverButton(icon: "forward.fill", scale: .medium) {
                MusicManager.shared.nextTrack()
            }
        case .repeatMode:
            HoverButton(icon: repeatIcon, iconColor: repeatIconColor, scale: .medium) {
                MusicManager.shared.toggleRepeat()
            }
        case .volume:
            VolumeControlView()
        case .favorite:
            FavoriteControlButton()
        case .goBackward:
            HoverButton(icon: "gobackward.15", scale: .medium) {
                MusicManager.shared.skip(seconds: -15)
            }
        case .goForward:
            HoverButton(icon: "goforward.15", scale: .medium) {
                MusicManager.shared.skip(seconds: 15)
            }
        case .none:
            Color.clear.frame(height: 1)
        }
    }

    private var repeatIcon: String {
        switch musicManager.repeatMode {
        case .off:
            return "repeat"
        case .all:
            return "repeat"
        case .one:
            return "repeat.1"
        }
    }

    private var repeatIconColor: Color {
        switch musicManager.repeatMode {
        case .off:
            return .primary
        case .all, .one:
            return .red
        }
    }
}

struct MediaSourceSwitcherPill: View {
    let sources: [MediaSourceSession]
    let onSelect: (MediaSourceSession) -> Void
    @State private var hoveredId: String?

    var body: some View {
        HStack(spacing: 3) {
            ForEach(sources) { source in
                let isActive = source.isSelected
                let isHover = hoveredId == source.id
                Button {
                    onSelect(source)
                } label: {
                    ZStack(alignment: .bottomTrailing) {
                        AppIcon(for: source.bundleIdentifier.isEmpty ? "com.apple.Music" : source.bundleIdentifier)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 13, height: 13)
                            .clipShape(RoundedRectangle(cornerRadius: 3.5, style: .continuous))
                            .opacity(isActive || isHover ? 1.0 : 0.62)

                        if source.isPlaying {
                            Circle()
                                .fill(Color(red: 0.13, green: 0.77, blue: 0.37))
                                .frame(width: 4.5, height: 4.5)
                                .overlay(
                                    Circle()
                                        .stroke(Color.black.opacity(0.85), lineWidth: 0.9)
                                )
                                .offset(x: 1.5, y: 1.5)
                        }
                    }
                    .frame(width: 18, height: 18)
                    .background(
                        Circle()
                            .fill(isActive ? Color.white.opacity(0.18) : (isHover ? Color.white.opacity(0.10) : Color.clear))
                    )
                    .overlay(
                        Circle()
                            .stroke(isActive ? Color.cyan.opacity(0.68) : Color.clear, lineWidth: 1)
                    )
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    hoveredId = hovering ? source.id : (hoveredId == source.id ? nil : hoveredId)
                }
                .contextMenu {
                    Button("切换到 \(source.displayName)") {
                        onSelect(source)
                    }
                    Divider()
                    Button("忽略「\(source.displayName)」（不再在灵动岛显示）") {
                        MusicManager.shared.ignoreMediaApp(
                            bundleIdentifier: source.bundleIdentifier,
                            displayName: source.displayName
                        )
                    }
                }
                .help(tooltipText(for: source))
            }
        }
        .padding(.horizontal, 3.5)
        .padding(.vertical, 1.5)
        .islandSurface(IslandStyle.raised, radius: 10)
        .fixedSize()
    }

    private func tooltipText(for source: MediaSourceSession) -> String {
        let status = source.isPlaying ? "播放中" : "已暂停"
        if source.title.isEmpty {
            return "\(source.displayName)（\(status)）· 点击切换"
        }
        return "\(source.displayName) · \(source.title)（\(status)）· 点击切换"
    }
}

struct FavoriteControlButton: View {
    @ObservedObject var musicManager = MusicManager.shared

    var body: some View {
        HoverButton(icon: iconName, iconColor: iconColor, scale: .medium) {
            MusicManager.shared.toggleFavoriteTrack()
        }
        .disabled(!musicManager.canFavoriteTrack)
        .opacity(musicManager.canFavoriteTrack ? 1 : 0.35)
    }

    private var iconName: String {
        musicManager.isFavoriteTrack ? "heart.fill" : "heart"
    }

    private var iconColor: Color {
        musicManager.isFavoriteTrack ? .red : .primary
    }
}

private extension Array where Element == MusicControlButton {
    func padded(to length: Int, filler: MusicControlButton) -> [MusicControlButton] {
        if count >= length { return self }
        return self + Array(repeating: filler, count: length - count)
    }
}

// MARK: - Volume Control View

struct VolumeControlView: View {
    @ObservedObject var musicManager = MusicManager.shared
    @State private var volumeSliderValue: Double = 0.5
    @State private var dragging: Bool = false
    @State private var showVolumeSlider: Bool = false
    @State private var lastVolumeUpdateTime: Date = Date.distantPast
    private let volumeUpdateThrottle: TimeInterval = 0.1
    
    var body: some View {
        HStack(spacing: 4) {
            Button(action: {
                if musicManager.volumeControlSupported {
                    withAnimation(.easeInOut(duration: 0.12)) {
                        showVolumeSlider.toggle()
                    }
                }
            }) {
                Image(systemName: volumeIcon)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(musicManager.volumeControlSupported ? .white : .gray)
            }
            .buttonStyle(PlainButtonStyle())
            .disabled(!musicManager.volumeControlSupported)
            .frame(width: 24)

            if showVolumeSlider && musicManager.volumeControlSupported {
                CustomSlider(
                    value: $volumeSliderValue,
                    range: 0.0...1.0,
                    color: .white,
                    dragging: $dragging,
                    lastDragged: .constant(Date.distantPast),
                    interactionLock: .volumeDrag,
                    onValueChange: { newValue in
                        MusicManager.shared.setVolume(to: newValue)
                    },
                    onDragChange: { newValue in
                        let now = Date()
                        if now.timeIntervalSince(lastVolumeUpdateTime) > volumeUpdateThrottle {
                            MusicManager.shared.setVolume(to: newValue)
                            lastVolumeUpdateTime = now
                        }
                    }
                )
                .frame(width: 48, height: 8)
                .transition(.scale.combined(with: .opacity))
            }
        }
        .clipped()
        .onReceive(musicManager.$volume) { volume in
            if !dragging {
                volumeSliderValue = volume
            }
        }
        .onReceive(musicManager.$volumeControlSupported) { supported in
            if !supported {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showVolumeSlider = false
                }
            }
        }
        .onChange(of: showVolumeSlider) { _, isShowing in
            if isShowing {
                // Sync volume from app when slider appears
                Task {
                    await MusicManager.shared.syncVolumeFromActiveApp()
                }
            }
        }
        .onDisappear {
            // volumeUpdateTask?.cancel() // No longer needed
        }
    }
    
    
    private var volumeIcon: String {
        if !musicManager.volumeControlSupported {
            return "speaker.slash"
        } else if volumeSliderValue == 0 {
            return "speaker.slash.fill"
        } else if volumeSliderValue < 0.33 {
            return "speaker.1.fill"
        } else if volumeSliderValue < 0.66 {
            return "speaker.2.fill"
        } else {
            return "speaker.3.fill"
        }
    }
}

// MARK: - Main View

struct NotchHomeView: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject var webcamManager = WebcamManager.shared
    @ObservedObject var batteryModel = BatteryStatusViewModel.shared
    @ObservedObject var coordinator = BoringViewCoordinator.shared
    @Default(.homeWidgetDockEnabled) private var homeWidgetDockEnabled
    let albumArtNamespace: Namespace.ID

    var body: some View {
        Group {
            if !coordinator.firstLaunch {
                if homeWidgetDockEnabled {
                    dockContent
                } else {
                    mainContent
                }
            }
        }
        // simplified: use a straightforward opacity transition
        .transition(.opacity)
    }

    private var shouldShowCamera: Bool {
        Defaults[.showMirror] && webcamManager.cameraAvailable && vm.isCameraExpanded
    }

    private var dockContent: some View {
        HStack(alignment: .center, spacing: 8) {
            HomeWidgetDockView(albumArtNamespace: albumArtNamespace)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if shouldShowCamera {
                CameraPreviewView(webcamManager: webcamManager)
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .opacity(vm.notchState == .closed ? 0 : 1)
                    .animation(.interactiveSpring(response: 0.32, dampingFraction: 0.76, blendDuration: 0), value: shouldShowCamera)
            }
        }
        .transition(.asymmetric(insertion: .opacity.combined(with: .move(edge: .top)), removal: .opacity))
    }

    private var mainContent: some View {
        HStack(alignment: .center, spacing: 8) {
            MusicPlayerView(albumArtNamespace: albumArtNamespace)
                .padding(.horizontal, shouldShowCamera ? 3 : 9)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .islandSurface()

            if Defaults[.showCalendar] {
                CalendarView()
                    .frame(width: shouldShowCamera ? 160 : 220)
                    .padding(.horizontal, shouldShowCamera ? 5 : 10)
                    .frame(maxHeight: .infinity)
                    .islandSurface()
                    .onHover { isHovering in
                        vm.isHoveringCalendar = isHovering
                    }
                    .environmentObject(vm)
                    .transition(.opacity)
            }

            if shouldShowCamera {
                CameraPreviewView(webcamManager: webcamManager)
                    .scaledToFit()
                    .opacity(vm.notchState == .closed ? 0 : 1)
                    .animation(.interactiveSpring(response: 0.32, dampingFraction: 0.76, blendDuration: 0), value: shouldShowCamera)
            }
        }
        .transition(.asymmetric(insertion: .opacity.combined(with: .move(edge: .top)), removal: .opacity))
    }
}

struct MusicSliderView: View {
    @Binding var sliderValue: Double
    @Binding var duration: Double
    @Binding var lastDragged: Date
    var color: NSColor
    @Binding var dragging: Bool
    let isTickActive: Bool
    let isVisible: Bool
    let timestampDate: Date
    let elapsedTime: Double
    let playbackRate: Double
    let isPlaying: Bool
    var onValueChange: (Double) -> Void


    var body: some View {
        let safeDuration = max(0, duration)
        let canSeek = safeDuration > 0.5
        VStack(spacing: 3) {
            CustomSlider(
                value: $sliderValue,
                range: 0...safeDuration,
                color: Defaults[.sliderColor] == SliderColorEnum.albumArt
                    ? Color(nsColor: color).ensureMinimumBrightness(factor: 0.8)
                    : Defaults[.sliderColor] == SliderColorEnum.accent ? .effectiveAccent : .white,
                dragging: $dragging,
                lastDragged: $lastDragged,
                isEnabled: canSeek,
                interactionLock: .musicSliderDrag,
                onValueChange: onValueChange
            )
            .frame(height: 10, alignment: .center)

            HStack {
                Text(timeString(from: min(max(0, sliderValue), safeDuration > 0 ? safeDuration : max(0, sliderValue))))
                    .foregroundStyle(isPlaying ? IslandStyle.mint : IslandStyle.secondary)
                    .monospacedDigit()
                    .contentTransition(.numericText())
                Spacer()
                Text(safeDuration > 0 ? timeString(from: safeDuration) : "--:--")
                    .monospacedDigit()
            }
            .fontWeight(.medium)
            .foregroundColor(
                Defaults[.playerColorTinting]
                    ? Color(nsColor: color).ensureMinimumBrightness(factor: 0.6) : IslandStyle.secondary
            )
            .font(.system(size: 10, weight: .semibold, design: .rounded))
            .monospacedDigit()
            .contentTransition(.numericText())
        }
        .onChange(of: elapsedTime, initial: true) {
            syncFromPlayer(at: Date())
        }
        .onChange(of: timestampDate) {
            syncFromPlayer(at: Date())
        }
        .onChange(of: isPlaying) {
            syncFromPlayer(at: Date())
        }
        .onChange(of: isVisible) { _, visible in
            if visible {
                syncFromPlayer(at: Date())
            }
        }
        .task(id: isTickActive) {
            guard isTickActive else { return }
            syncFromPlayer(at: Date())
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { break }
                if !dragging {
                    RuntimeDiagnostics.shared.recordTimerCallback()
                    syncFromPlayer(at: Date())
                }
            }
        }
        .task(id: lastDragged) {
            // If seek confirmation never arrived from player within 1.6s, revert to real position.
            guard lastDragged != .distantPast else { return }
            try? await Task.sleep(for: .milliseconds(1600))
            guard !Task.isCancelled, !dragging else { return }
            if timestampDate <= lastDragged {
                sliderValue = MusicManager.shared.estimatedPlaybackPosition(at: Date())
            }
        }
    }

    private func syncFromPlayer(at date: Date) {
        guard !dragging else { return }
        if date.timeIntervalSince(lastDragged) < 1.5 && timestampDate <= lastDragged {
            return
        }
        sliderValue = MusicManager.shared.estimatedPlaybackPosition(at: date)
    }

    func timeString(from seconds: Double) -> String {
        let totalMinutes = Int(seconds) / 60
        let remainingSeconds = Int(seconds) % 60
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60

        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, remainingSeconds)
        } else {
            return String(format: "%d:%02d", minutes, remainingSeconds)
        }
    }
}

struct CustomSlider: View {
    @Binding var value: Double
    var range: ClosedRange<Double>
    var color: Color = .white
    @Binding var dragging: Bool
    @Binding var lastDragged: Date
    var isEnabled: Bool = true
    var interactionLock: NotchInteractionLock = .musicSliderDrag
    var onValueChange: ((Double) -> Void)?
    var onDragChange: ((Double) -> Void)?

    @State private var isHovering: Bool = false

    var body: some View {
        GeometryReader { geometry in
            let width = max(1, geometry.size.width)
            let expanded = dragging || isHovering
            let height = CGFloat(dragging ? 8.5 : (isHovering ? 7.0 : 4.5))
            let rangeSpan = max(0, range.upperBound - range.lowerBound)

            let progress = rangeSpan == .zero ? 0 : (value - range.lowerBound) / rangeSpan
            let filledTrackWidth = min(max(progress, 0), 1) * width

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(expanded ? 0.22 : 0.16))
                    .frame(height: height)

                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [color.opacity(0.86), color],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: max(height, filledTrackWidth), height: height)
                    .shadow(color: expanded ? color.opacity(0.42) : .clear, radius: expanded ? 6 : 0)
            }
            .clipShape(Capsule())
            .frame(height: 12)
            .contentShape(Rectangle())
            .allowsHitTesting(isEnabled && rangeSpan > 0)
            .onHover { hovering in
                withAnimation(.spring(response: 0.24, dampingFraction: 0.76)) {
                    isHovering = hovering
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        guard isEnabled, rangeSpan > 0 else { return }
                        if !dragging {
                            NotchInteractionCoordinator.shared.setLock(interactionLock, active: true)
                            withAnimation(.spring(response: 0.24, dampingFraction: 0.74)) {
                                dragging = true
                            }
                        }
                        let newValue = range.lowerBound + Double(gesture.location.x / width) * rangeSpan
                        value = min(max(newValue, range.lowerBound), range.upperBound)
                        onDragChange?(value)
                    }
                    .onEnded { _ in
                        NotchInteractionCoordinator.shared.setLock(interactionLock, active: false)
                        guard isEnabled, rangeSpan > 0 else {
                            dragging = false
                            return
                        }
                        onValueChange?(value)
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.78)) {
                            dragging = false
                        }
                        lastDragged = Date()
                    }
            )
            .onDisappear {
                if dragging {
                    dragging = false
                    NotchInteractionCoordinator.shared.setLock(interactionLock, active: false)
                }
            }
            .animation(.spring(response: 0.28, dampingFraction: 0.76), value: dragging)
        }
    }
}

/// Event-driven expanded lyrics view: wakes only at exact next lyric timestamp boundaries
/// instead of running a 5 Hz TimelineView loop.
private struct ExpandedSyncedLyricsView: View {
    @ObservedObject var musicManager = MusicManager.shared
    @ObservedObject var displayMonitor = SystemDisplayVisibilityMonitor.shared
    let width: CGFloat
    let isVisible: Bool
    let lyricsTimeOffset: Double

    @State private var currentLine: String = ""
    @State private var nextLine: String? = nil

    private struct ScheduleKey: Equatable {
        let isVisible: Bool
        let isPlaying: Bool
        let isFetching: Bool
        let songTitle: String
        let syncedCount: Int
        let plainLyrics: String
        let elapsed: Double
        let timestamp: Date
        let rate: Double
        let offset: Double
        let wakeRevision: Int
    }

    private var scheduleKey: ScheduleKey {
        ScheduleKey(
            isVisible: isVisible,
            isPlaying: musicManager.isPlaying,
            isFetching: musicManager.isFetchingLyrics,
            songTitle: musicManager.songTitle,
            syncedCount: musicManager.syncedLyrics.count,
            plainLyrics: musicManager.currentLyrics,
            elapsed: musicManager.elapsedTime,
            timestamp: musicManager.timestampDate,
            rate: musicManager.playbackRate,
            offset: lyricsTimeOffset,
            wakeRevision: displayMonitor.wakeRevision
        )
    }

    var body: some View {
        Group {
            if !currentLine.isEmpty {
                VStack(alignment: .leading, spacing: 1) {
                    MarqueeText(
                        .constant(currentLine),
                        font: .system(size: 12.5, weight: .medium),
                        nsFont: .subheadline,
                        textColor: musicManager.isFetchingLyrics ? .gray.opacity(0.75) : .white,
                        frameWidth: width
                    )
                    .lineLimit(1)

                    if let nextLine, !nextLine.isEmpty {
                        Text(nextLine)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.gray.opacity(0.68))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(width: width, alignment: .leading)
                    }
                }
                .opacity(musicManager.isPlaying ? 1 : 0.6)
                .transition(.opacity)
            }
        }
        .task(id: scheduleKey) {
            await runLyricScheduleLoop()
        }
    }

    @MainActor
    private func refreshLines(at date: Date) {
        if musicManager.isFetchingLyrics {
            currentLine = "正在匹配歌词…"
            nextLine = nil
            return
        }
        if !musicManager.syncedLyrics.isEmpty {
            let elapsed = musicManager.estimatedPlaybackPosition(at: date)
            let state = musicManager.lyricState(at: elapsed)
            currentLine = state.current.isEmpty ? "♪ \(musicManager.songTitle)" : state.current
            nextLine = state.next
            return
        }
        let trimmed = musicManager.currentLyrics.trimmingCharacters(in: .whitespacesAndNewlines)
        currentLine = trimmed.isEmpty ? "" : trimmed.replacingOccurrences(of: "\n", with: " ")
        nextLine = nil
    }

    @MainActor
    private func runLyricScheduleLoop() async {
        refreshLines(at: Date())
        guard isVisible, musicManager.isPlaying, !musicManager.isFetchingLyrics, !musicManager.syncedLyrics.isEmpty else {
            return
        }
        while !Task.isCancelled {
            guard let delay = musicManager.nextLyricBoundaryDelay(at: Date()) else { break }
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { break }
            RuntimeDiagnostics.shared.recordTimerCallback()
            refreshLines(at: Date())
        }
    }
}

// MARK: - Nook X Inspired Home Horizontal Widget Dock & In-Island Edit Mode

private enum HomeDockWidgetKind: String, CaseIterable, Identifiable {
    case player
    case lyrics
    case ai
    case launcher
    case clock
    case notes
    case pomodoro
    case system
    case shortcuts

    var id: String { rawValue }

    var title: String {
        switch self {
        case .player: return "磁带播放"
        case .lyrics: return "景深歌词"
        case .ai: return "AI 额度"
        case .launcher: return "快捷启动"
        case .clock: return "星辰时钟"
        case .notes: return "随手便签"
        case .pomodoro: return "番茄专注"
        case .system: return "系统脉搏"
        case .shortcuts: return "灵屿快键"
        }
    }

    var icon: String {
        switch self {
        case .player: return "music.note"
        case .lyrics: return "quote.bubble"
        case .ai: return "gauge.with.dots.needle.67percent"
        case .launcher: return "square.grid.2x2.fill"
        case .clock: return "clock"
        case .notes: return "square.and.pencil"
        case .pomodoro: return "timer"
        case .system: return "cpu"
        case .shortcuts: return "bolt.fill"
        }
    }

    var cardWidth: CGFloat {
        switch self {
        case .player: return 206
        case .lyrics: return 186
        case .ai: return 192
        case .launcher: return 168
        case .clock: return 198
        case .notes: return 198
        case .pomodoro: return 152
        case .system: return 158
        case .shortcuts: return 164
        }
    }
}

private struct HomeWidgetDockView: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject private var interaction = NotchInteractionCoordinator.shared
    @Default(.homeWidgetOrder) private var widgetOrder
    @Default(.homeWidgetHidden) private var hiddenWidgets
    @Default(.notchExpandedSize) private var expandedSize
    let albumArtNamespace: Namespace.ID

    private var widthScale: CGFloat {
        switch expandedSize {
        case .standard: return 1.0
        case .large: return 1.12
        case .extraLarge: return 1.24
        }
    }

    private var visibleWidgets: [HomeDockWidgetKind] {
        let hiddenSet = Set(hiddenWidgets)
        var ordered: [HomeDockWidgetKind] = []
        for raw in widgetOrder {
            if let kind = HomeDockWidgetKind(rawValue: raw), !hiddenSet.contains(raw), !ordered.contains(kind) {
                ordered.append(kind)
            }
        }
        for kind in HomeDockWidgetKind.allCases where !hiddenSet.contains(kind.rawValue) && !ordered.contains(kind) {
            ordered.append(kind)
        }
        if ordered.isEmpty {
            return [.player]
        }
        return ordered
    }

    private var hiddenWidgetKinds: [HomeDockWidgetKind] {
        let hiddenSet = Set(hiddenWidgets)
        return HomeDockWidgetKind.allCases.filter { hiddenSet.contains($0.rawValue) }
    }

    private func normalizedOrder() -> [String] {
        var result = widgetOrder.filter { HomeDockWidgetKind(rawValue: $0) != nil }
        for kind in HomeDockWidgetKind.allCases where !result.contains(kind.rawValue) {
            result.append(kind.rawValue)
        }
        return result
    }

    private func moveWidget(_ kind: HomeDockWidgetKind, delta: Int) {
        let visible = visibleWidgets
        guard let idx = visible.firstIndex(of: kind) else { return }
        let targetIdx = idx + delta
        guard visible.indices.contains(targetIdx) else { return }
        let neighbor = visible[targetIdx]

        var order = normalizedOrder()
        guard let i1 = order.firstIndex(of: kind.rawValue),
              let i2 = order.firstIndex(of: neighbor.rawValue) else { return }
        withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
            order.swapAt(i1, i2)
            widgetOrder = order
        }
    }

    private func hideWidget(_ kind: HomeDockWidgetKind) {
        guard visibleWidgets.count > 1 else { return }
        withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
            if !hiddenWidgets.contains(kind.rawValue) {
                hiddenWidgets.append(kind.rawValue)
            }
        }
    }

    private func restoreWidget(_ kind: HomeDockWidgetKind) {
        withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
            hiddenWidgets.removeAll { $0 == kind.rawValue }
            var order = normalizedOrder()
            if !order.contains(kind.rawValue) {
                order.append(kind.rawValue)
            }
            widgetOrder = order
        }
    }

    var body: some View {
        let visible = visibleWidgets
        let hidden = hiddenWidgetKinds
        let isEditing = interaction.isHomeEditMode

        GeometryReader { geo in
            let cardHeight = max(112, geo.size.height - 2)
            ScrollView(.horizontal) {
                HStack(alignment: .center, spacing: 8) {
                    ForEach(Array(visible.enumerated()), id: \.element.id) { index, kind in
                        ZStack {
                            widgetCard(for: kind)
                                .allowsHitTesting(!isEditing)
                                .scaleEffect(isEditing ? 0.86 : 1.0, anchor: .top)
                                .offset(y: isEditing ? 4 : 0)
                                .opacity(isEditing ? 0.88 : 1.0)

                            if isEditing {
                                HomeWidgetEditOverlay(
                                    title: kind.title,
                                    canMoveLeft: index > 0,
                                    canMoveRight: index < visible.count - 1,
                                    canHide: visible.count > 1,
                                    onMoveLeft: { moveWidget(kind, delta: -1) },
                                    onMoveRight: { moveWidget(kind, delta: 1) },
                                    onHide: { hideWidget(kind) }
                                )
                                .transition(.opacity.combined(with: .scale(scale: 0.96)))
                            }
                        }
                        .frame(width: round(kind.cardWidth * widthScale), height: cardHeight)
                        .clipped()
                    }

                    if isEditing && !hidden.isEmpty {
                        HomeHiddenWidgetsRestoreCard(hidden: hidden) { kind in
                            restoreWidget(kind)
                        }
                        .frame(width: 150, height: cardHeight)
                        .transition(.opacity.combined(with: .scale(scale: 0.94)))
                    }
                }
                .padding(.horizontal, 2)
                .padding(.vertical, 1)
            }
            .scrollIndicators(.never)
            .animation(.spring(response: 0.30, dampingFraction: 0.84), value: isEditing)
            .animation(.spring(response: 0.30, dampingFraction: 0.84), value: visible)
        }
    }

    @ViewBuilder
    private func widgetCard(for kind: HomeDockWidgetKind) -> some View {
        switch kind {
        case .player:
            HomePlayerWidgetCard(albumArtNamespace: albumArtNamespace)
        case .lyrics:
            HomeLyricsWidgetCard()
        case .ai:
            HomeAiQuotaWidgetCard()
        case .launcher:
            HomeLauncherWidgetCard()
        case .clock:
            HomeClockWidgetCard()
        case .notes:
            HomeQuickNotesWidgetCard()
        case .pomodoro:
            HomePomodoroWidgetCard()
        case .system:
            HomeSystemPulseWidgetCard()
        case .shortcuts:
            HomeShortcutsWidgetCard()
        }
    }
}

private struct HomeWidgetEditOverlay: View {
    let title: String
    let canMoveLeft: Bool
    let canMoveRight: Bool
    let canHide: Bool
    let onMoveLeft: () -> Void
    let onMoveRight: () -> Void
    let onHide: () -> Void

    var body: some View {
        ZStack(alignment: .bottom) {
            RoundedRectangle(cornerRadius: IslandStyle.radius, style: .continuous)
                .fill(Color.black.opacity(0.24))
                .overlay(
                    RoundedRectangle(cornerRadius: IslandStyle.radius, style: .continuous)
                        .strokeBorder(
                            Color.cyan.opacity(0.55),
                            style: StrokeStyle(lineWidth: 1.2, dash: [5, 4])
                        )
                )

            HStack(spacing: 4) {
                Button(action: onMoveLeft) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 10, weight: .bold))
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Color.white.opacity(canMoveLeft ? 0.16 : 0.05)))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white.opacity(canMoveLeft ? 0.95 : 0.32))
                .disabled(!canMoveLeft)

                Text(title)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity)

                Button(action: onMoveRight) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .bold))
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Color.white.opacity(canMoveRight ? 0.16 : 0.05)))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white.opacity(canMoveRight ? 0.95 : 0.32))
                .disabled(!canMoveRight)

                Button(action: onHide) {
                    Image(systemName: "minus")
                        .font(.system(size: 10, weight: .bold))
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Color.red.opacity(canHide ? 0.72 : 0.18)))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white.opacity(canHide ? 1.0 : 0.35))
                .disabled(!canHide)
                .help("隐藏此组件")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                Capsule()
                    .fill(Color.black.opacity(0.84))
                    .overlay(
                        Capsule()
                            .stroke(Color.white.opacity(0.18), lineWidth: 0.9)
                    )
            )
            .padding(.horizontal, 8)
            .padding(.bottom, 8)
        }
    }
}

private struct HomeHiddenWidgetsRestoreCard: View {
    let hidden: [HomeDockWidgetKind]
    let onRestore: (HomeDockWidgetKind) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Image(systemName: "plus.circle.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.cyan)
                Text("已隐藏组件")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.88))
            }

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(hidden) { kind in
                        Button {
                            onRestore(kind)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: kind.icon)
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(Color.cyan.opacity(0.9))
                                Text(kind.title)
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.92))
                                Spacer(minLength: 0)
                                Image(systemName: "plus")
                                    .font(.system(size: 9.5, weight: .bold))
                                    .foregroundStyle(Color.cyan)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .fill(Color.white.opacity(0.08))
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .scrollIndicators(.never)
        }
        .padding(11)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: IslandStyle.radius, style: .continuous)
                .fill(Color.white.opacity(0.05))
                .overlay(
                    RoundedRectangle(cornerRadius: IslandStyle.radius, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                )
        )
    }
}

// MARK: - 1. Home Player Widget Card (Retro Cassette & Minimal Album Skins)

private struct HomePlayerWidgetCard: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject private var musicManager = MusicManager.shared
    @ObservedObject private var coordinator = BoringViewCoordinator.shared
    @ObservedObject private var displayMonitor = SystemDisplayVisibilityMonitor.shared
    @Default(.homePlayerSkin) private var playerSkin
    @Default(.notchExpandedSize) private var expandedSize
    let albumArtNamespace: Namespace.ID

    @State private var isHoveringCard: Bool = false
    @State private var sliderValue: Double = 0
    @State private var dragging: Bool = false
    @State private var lastDragged: Date = .distantPast
    @State private var isReelSpinning: Bool = false

    private var isCardVisible: Bool {
        vm.notchState == .open && coordinator.currentView == .home && !displayMonitor.shouldPauseVisibleAnimations
    }

    private var shouldSpinReels: Bool {
        playerSkin == .cassette && isCardVisible && musicManager.isPlaying
    }

    private var accentColor: Color {
        Color(nsColor: musicManager.avgColor).ensureMinimumBrightness(factor: 0.68)
    }

    var body: some View {
        ZStack {
            if playerSkin == .cassette {
                cassetteBody
            } else {
                minimalAlbumBody
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: IslandStyle.radius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: IslandStyle.radius, style: .continuous)
                .strokeBorder(
                    IslandStyle.liquidGlassBorder(topLeadingOpacity: 0.32, midOpacity: 0.05, bottomTrailingOpacity: 0.14),
                    lineWidth: 0.95
                )
        )
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.16)) {
                isHoveringCard = hovering
            }
        }
        .onAppear {
            isReelSpinning = shouldSpinReels
        }
        .onChange(of: shouldSpinReels) { _, active in
            isReelSpinning = active
        }
    }

    private var cassetteBody: some View {
        let elapsedSec = Int(max(0, sliderValue))
        let counterText = String(format: "%02d:%02d", elapsedSec / 60, elapsedSec % 60)
        let cleanTitle = MusicManager.visibleDisplayText(musicManager.songTitle)
        let cleanArtist = MusicManager.visibleDisplayText(musicManager.artistName)

        return ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.16, green: 0.17, blue: 0.21).opacity(0.96),
                    Color(red: 0.08, green: 0.09, blue: 0.11).opacity(0.98)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            RadialGradient(
                colors: [accentColor.opacity(musicManager.isPlaying ? 0.26 : 0.09), .clear],
                center: .topLeading,
                startRadius: 4,
                endRadius: 150
            )

            VStack(spacing: 6) {
                // Nook X inspired split physical cassette player: Left transparent tape deck + Right brushed metal control unit
                HStack(spacing: 7) {
                    // Left: Retro Tape Cassette Shell
                    VStack(spacing: 5) {
                        // Top tape sticker with mini album art + title
                        HStack(spacing: 5) {
                            Button {
                                musicManager.openMusicApp()
                            } label: {
                                Image(nsImage: musicManager.albumArt)
                                    .resizable()
                                    .aspectRatio(1, contentMode: .fill)
                                    .matchedGeometryEffect(id: "albumArt", in: albumArtNamespace)
                                    .frame(width: 22, height: 22)
                                    .clipShape(RoundedRectangle(cornerRadius: 5.5, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                                            .stroke(Color.white.opacity(0.24), lineWidth: 0.8)
                                    )
                            }
                            .buttonStyle(.plain)

                            VStack(alignment: .leading, spacing: 0.5) {
                                Text(cleanTitle.isEmpty ? "等待播放" : cleanTitle)
                                    .font(.system(size: 10.5, weight: .bold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Text(cleanArtist.isEmpty ? "C-90 HI-FI" : cleanArtist)
                                    .font(.system(size: 8.5, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.56))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.white.opacity(0.08))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .stroke(accentColor.opacity(0.42), lineWidth: 0.8)
                                )
                        )

                        // Tape reels window
                        ZStack {
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(Color.black.opacity(0.62))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        .stroke(Color.white.opacity(0.10), lineWidth: 0.8)
                                )

                            HStack(spacing: expandedSize == .standard ? 12 : (expandedSize == .large ? 16 : 20)) {
                                let reelDia: CGFloat = expandedSize == .standard ? 24 : (expandedSize == .large ? 29 : 35)
                                cassetteReel(diameter: reelDia)
                                Capsule()
                                    .fill(Color.white.opacity(0.14))
                                    .frame(width: expandedSize == .standard ? 22 : (expandedSize == .large ? 28 : 34), height: 3.5)
                                    .overlay(alignment: .leading) {
                                        let barW: CGFloat = expandedSize == .standard ? 22 : (expandedSize == .large ? 28 : 34)
                                        let ratio = musicManager.songDuration > 0.5 ? min(1, max(0, sliderValue / musicManager.songDuration)) : 0
                                        Capsule()
                                            .fill(accentColor)
                                            .frame(width: barW * ratio, height: 3.5)
                                    }
                                cassetteReel(diameter: reelDia)
                            }
                            .opacity(isHoveringCard ? 0.18 : 1.0)

                            if isHoveringCard {
                                HStack(spacing: 14) {
                                    Button { MusicManager.shared.previousTrack() } label: {
                                        Image(systemName: "backward.fill")
                                            .font(.system(size: 11.5, weight: .semibold))
                                            .foregroundStyle(.white.opacity(0.94))
                                            .frame(width: 28, height: 28)
                                            .background(Circle().fill(Color.white.opacity(0.16)))
                                    }
                                    .buttonStyle(.plain)
                                    .help("上一首")

                                    Button { MusicManager.shared.nextTrack() } label: {
                                        Image(systemName: "forward.fill")
                                            .font(.system(size: 11.5, weight: .semibold))
                                            .foregroundStyle(.white.opacity(0.94))
                                            .frame(width: 28, height: 28)
                                            .background(Circle().fill(Color.white.opacity(0.16)))
                                    }
                                    .buttonStyle(.plain)
                                    .help("下一首")
                                }
                                .transition(.opacity.combined(with: .scale(scale: 0.94)))
                            }
                        }
                        .frame(maxHeight: .infinity)
                    }
                    .frame(maxWidth: .infinity)

                    // Right: Brushed Metal Side Deck (Single-line mechanical counter + orange LED + hardware play button)
                    VStack(spacing: 5) {
                        HStack(spacing: 3) {
                            Circle()
                                .fill(musicManager.isPlaying ? Color(red: 0.98, green: 0.45, blue: 0.09) : Color.white.opacity(0.28))
                                .frame(width: 5, height: 5)
                                .shadow(color: musicManager.isPlaying ? Color(red: 0.98, green: 0.45, blue: 0.09).opacity(0.8) : .clear, radius: 3)
                            Spacer(minLength: 0)
                            skinToggleButton
                        }

                        // Mechanical single-line digital tape counter (never wraps!)
                        Text(counterText)
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(.white.opacity(0.92))
                            .lineLimit(1)
                            .minimumScaleFactor(0.72)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 3)
                            .frame(maxWidth: .infinity)
                            .background(
                                RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                                    .fill(Color.black.opacity(0.75))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                                            .stroke(Color.white.opacity(0.12), lineWidth: 0.7)
                                    )
                            )

                        Spacer(minLength: 0)

                        // Single tactile orange hardware play/pause button
                        Button {
                            MusicManager.shared.togglePlay()
                        } label: {
                            Image(systemName: musicManager.isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 10.5, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity)
                                .frame(height: 22)
                                .background(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(
                                            LinearGradient(
                                                colors: [Color(red: 0.98, green: 0.48, blue: 0.14), Color(red: 0.84, green: 0.30, blue: 0.06)],
                                                startPoint: .top,
                                                endPoint: .bottom
                                            )
                                        )
                                        .shadow(color: Color(red: 0.98, green: 0.45, blue: 0.09).opacity(0.35), radius: 4, y: 1)
                                )
                        }
                        .buttonStyle(.plain)
                        .help(musicManager.isPlaying ? "暂停" : "播放")
                    }
                    .padding(6)
                    .frame(width: 54)
                    .frame(maxHeight: .infinity)
                    .background(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [Color.white.opacity(0.11), Color.white.opacity(0.04)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .stroke(Color.white.opacity(0.12), lineWidth: 0.8)
                            )
                    )
                }

                // Bottom interactive scrubber with clean breathing space
                compactSlider
                    .padding(.bottom, 1)
            }
            .padding(.horizontal, 9)
            .padding(.top, 9)
            .padding(.bottom, 10)
        }
    }

    private func cassetteReel(diameter: CGFloat) -> some View {
        ZStack {
            Circle()
                .fill(Color.white.opacity(0.08))
                .overlay(Circle().stroke(Color.white.opacity(0.24), lineWidth: 1.2))
            ForEach(0..<3, id: \.self) { idx in
                RoundedRectangle(cornerRadius: 1)
                    .fill(Color.white.opacity(0.75))
                    .frame(width: 2.2, height: diameter * 0.56)
                    .rotationEffect(.degrees(Double(idx) * 60))
            }
            Circle()
                .fill(Color.black.opacity(0.85))
                .frame(width: diameter * 0.34, height: diameter * 0.34)
                .overlay(Circle().stroke(accentColor.opacity(0.85), lineWidth: 1))
        }
        .frame(width: diameter, height: diameter)
        .rotationEffect(.degrees(isReelSpinning ? 360 : 0))
        .animation(
            isReelSpinning
                ? .linear(duration: 4.2).repeatForever(autoreverses: false)
                : .default,
            value: isReelSpinning
        )
    }

    private var minimalAlbumBody: some View {
        let coverSize: CGFloat = expandedSize == .standard ? 56 : (expandedSize == .large ? 68 : 80)
        let titleSize: CGFloat = expandedSize == .standard ? 13 : (expandedSize == .large ? 14.5 : 16)
        let artistSize: CGFloat = expandedSize == .standard ? 10.5 : (expandedSize == .large ? 11.5 : 13)
        let playBtnSize: CGFloat = expandedSize == .standard ? 28 : (expandedSize == .large ? 34 : 40)
        let skipBtnSize: CGFloat = expandedSize == .standard ? 24 : (expandedSize == .large ? 28 : 32)
        let playIconSize: CGFloat = expandedSize == .standard ? 13 : (expandedSize == .large ? 15 : 17)
        let skipIconSize: CGFloat = expandedSize == .standard ? 12 : (expandedSize == .large ? 13.5 : 15)

        return VStack(spacing: 0) {
            HStack(alignment: .center, spacing: expandedSize == .standard ? 10 : 12) {
                Button {
                    musicManager.openMusicApp()
                } label: {
                    Image(nsImage: musicManager.albumArt)
                        .resizable()
                        .aspectRatio(1, contentMode: .fill)
                        .matchedGeometryEffect(id: "albumArt", in: albumArtNamespace)
                        .frame(width: coverSize, height: coverSize)
                        .clipShape(RoundedRectangle(cornerRadius: expandedSize == .standard ? 12 : 14, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: expandedSize == .standard ? 12 : 14, style: .continuous)
                                .stroke(Color.white.opacity(0.24), lineWidth: 0.9)
                        )
                        .shadow(color: Color.black.opacity(0.32), radius: 5, y: 2)
                }
                .buttonStyle(.plain)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .top, spacing: 4) {
                        VStack(alignment: .leading, spacing: expandedSize == .standard ? 2.5 : 3.5) {
                            Text(musicManager.songTitle.isEmpty ? "等待播放音乐" : musicManager.songTitle)
                                .font(.system(size: titleSize, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Text(musicManager.artistName.isEmpty ? "未在播放" : musicManager.artistName)
                                .font(.system(size: artistSize, weight: .medium))
                                .foregroundStyle(.white.opacity(0.68))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        Spacer(minLength: 0)
                        skinToggleButton
                    }
                }
            }

            Spacer(minLength: 4)

            HStack(spacing: expandedSize == .standard ? 18 : 22) {
                Button { MusicManager.shared.previousTrack() } label: {
                    Image(systemName: "backward.fill")
                        .font(.system(size: skipIconSize, weight: .semibold))
                        .frame(width: skipBtnSize, height: skipBtnSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("上一首")

                Button { MusicManager.shared.togglePlay() } label: {
                    Image(systemName: musicManager.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: playIconSize, weight: .bold))
                        .frame(width: playBtnSize, height: playBtnSize)
                        .background(Circle().fill(Color.white.opacity(0.20)))
                        .overlay(Circle().stroke(Color.white.opacity(0.16), lineWidth: 0.7))
                }
                .buttonStyle(.plain)
                .help(musicManager.isPlaying ? "暂停" : "播放")

                Button { MusicManager.shared.nextTrack() } label: {
                    Image(systemName: "forward.fill")
                        .font(.system(size: skipIconSize, weight: .semibold))
                        .frame(width: skipBtnSize, height: skipBtnSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("下一首")
            }
            .foregroundStyle(.white.opacity(0.95))

            Spacer(minLength: 4)

            compactSlider
        }
        .padding(.horizontal, expandedSize == .standard ? 12 : 14)
        .padding(.vertical, expandedSize == .standard ? 10 : 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            // Keep blurred cover & dual-point ambient mesh strictly inside .background + .clipped()
            let meshColor = Color(nsColor: musicManager.ambientGlowColor)
            ZStack {
                Image(nsImage: musicManager.albumArt)
                    .resizable()
                    .scaledToFill()
                    .blur(radius: 26)
                    .scaleEffect(1.25)
                    .opacity(0.42)
                RadialGradient(
                    colors: [meshColor.opacity(0.32), .clear],
                    center: .topLeading,
                    startRadius: 6,
                    endRadius: 150
                )
                RadialGradient(
                    colors: [meshColor.opacity(0.24), .clear],
                    center: .bottomTrailing,
                    startRadius: 6,
                    endRadius: 160
                )
                .hueRotation(.degrees(38))
                LinearGradient(
                    colors: [Color.black.opacity(0.38), Color.black.opacity(0.76)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .animation(.easeInOut(duration: 0.55), value: musicManager.ambientGlowColor)
            .clipped()
        }
    }

    private var skinToggleButton: some View {
        Button {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                playerSkin = (playerSkin == .cassette) ? .album : .cassette
            }
        } label: {
            Image(systemName: playerSkin == .cassette ? "photo.artframe" : "recordingtape")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.80))
                .frame(width: 22, height: 22)
                .background(Circle().fill(Color.white.opacity(0.11)))
        }
        .buttonStyle(.plain)
        .help(playerSkin == .cassette ? "切换至极简专辑封面外观" : "切换至复古磁带外观")
    }

    private var compactSlider: some View {
        let isTickActive = isCardVisible
            && musicManager.isPlaying
            && musicManager.playbackRate > 0
            && musicManager.songDuration > 0.5
        let safeDuration = max(0, musicManager.songDuration)
        return CustomSlider(
            value: $sliderValue,
            range: 0...safeDuration,
            color: accentColor,
            dragging: $dragging,
            lastDragged: $lastDragged,
            isEnabled: safeDuration > 0.5,
            interactionLock: .musicSliderDrag
        ) { newVal in
            MusicManager.shared.seek(to: newVal)
        }
        .frame(height: 10)
        .onChange(of: musicManager.elapsedTime, initial: true) {
            if !dragging { sliderValue = musicManager.estimatedPlaybackPosition(at: Date()) }
        }
        .onChange(of: musicManager.timestampDate) {
            if !dragging { sliderValue = musicManager.estimatedPlaybackPosition(at: Date()) }
        }
        .onChange(of: isCardVisible) { _, visible in
            if visible && !dragging { sliderValue = musicManager.estimatedPlaybackPosition(at: Date()) }
        }
        .task(id: isTickActive) {
            guard isTickActive else { return }
            if !dragging { sliderValue = musicManager.estimatedPlaybackPosition(at: Date()) }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { break }
                if !dragging {
                    RuntimeDiagnostics.shared.recordTimerCallback()
                    sliderValue = musicManager.estimatedPlaybackPosition(at: Date())
                }
            }
        }
    }
}

// MARK: - 2. Home 4-Line Depth-of-Field Lyrics Widget Card (Event-Driven Zero Polling)

private struct HomeLyricsWidgetCard: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject private var musicManager = MusicManager.shared
    @ObservedObject private var coordinator = BoringViewCoordinator.shared
    @ObservedObject private var displayMonitor = SystemDisplayVisibilityMonitor.shared
    @Default(.lyricsTimeOffset) private var lyricsTimeOffset
    @Default(.enableAlbumAmbientGlow) private var enableAlbumAmbientGlow

    @State private var prevLine: String = ""
    @State private var currentLine: String = ""
    @State private var nextLine: String = ""
    @State private var next2Line: String = ""

    private var isVisible: Bool {
        vm.notchState == .open && coordinator.currentView == .home && !displayMonitor.shouldPauseVisibleAnimations
    }

    private struct LyricsScheduleKey: Equatable {
        let isVisible: Bool
        let isPlaying: Bool
        let isFetching: Bool
        let songTitle: String
        let syncedCount: Int
        let plainLyrics: String
        let elapsed: Double
        let timestamp: Date
        let rate: Double
        let offset: Double
        let wakeRevision: Int
    }

    private var scheduleKey: LyricsScheduleKey {
        LyricsScheduleKey(
            isVisible: isVisible,
            isPlaying: musicManager.isPlaying,
            isFetching: musicManager.isFetchingLyrics,
            songTitle: musicManager.songTitle,
            syncedCount: musicManager.syncedLyrics.count,
            plainLyrics: musicManager.currentLyrics,
            elapsed: musicManager.elapsedTime,
            timestamp: musicManager.timestampDate,
            rate: musicManager.playbackRate,
            offset: lyricsTimeOffset,
            wakeRevision: displayMonitor.wakeRevision
        )
    }

    var body: some View {
        let glowColor = Color(nsColor: musicManager.ambientGlowColor)
        // Frameless Nook X aesthetic: lyrics float directly on the smoked frosted glass with zero heavy box/border,
        // creating natural breathing rhythm between neighboring tactile cards!
        ZStack(alignment: .leading) {
            if currentLine.isEmpty && !musicManager.isFetchingLyrics {
                let cleanTitle = MusicManager.visibleDisplayText(musicManager.songTitle)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 5) {
                        Image(systemName: "quote.bubble.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.50))
                        Text("景深歌词")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.62))
                    }
                    Text(cleanTitle.isEmpty ? "播放音乐后自动匹配\n悬浮景深同步歌词" : "♪ \(cleanTitle)\n暂无同步歌词")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.46))
                        .lineSpacing(3)
                        .lineLimit(3)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 10)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    if !prevLine.isEmpty {
                        Text(prevLine)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.32))
                            .blur(radius: 0.6)
                            .lineLimit(1)
                    }

                    Text(currentLine)
                        .font(.system(size: 13.5, weight: .bold))
                        .foregroundStyle(.white)
                        .shadow(color: (enableAlbumAmbientGlow ? glowColor : Color.white).opacity(0.42), radius: 8, x: 0, y: 0)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .id(currentLine)
                        .transition(.opacity.combined(with: .offset(y: 4)))

                    if !nextLine.isEmpty {
                        Text(nextLine)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.46))
                            .blur(radius: 0.35)
                            .lineLimit(1)
                    }

                    if !next2Line.isEmpty {
                        Text(next2Line)
                            .font(.system(size: 9.5, weight: .regular))
                            .foregroundStyle(.white.opacity(0.24))
                            .blur(radius: 0.85)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .animation(.spring(response: 0.34, dampingFraction: 0.84), value: currentLine)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture {
            musicManager.openMusicApp()
        }
        .task(id: scheduleKey) {
            await runLoop()
        }
    }

    @MainActor
    private func updateLines(at date: Date) {
        if musicManager.isFetchingLyrics {
            prevLine = ""
            currentLine = "正在匹配歌词…"
            nextLine = ""
            next2Line = ""
            return
        }
        let synced = musicManager.syncedLyrics
        if !synced.isEmpty {
            let elapsed = musicManager.estimatedPlaybackPosition(at: date) + lyricsTimeOffset
            var activeIdx = -1
            for i in synced.indices {
                if synced[i].time <= elapsed {
                    activeIdx = i
                } else {
                    break
                }
            }
            if activeIdx < 0 {
                prevLine = ""
                currentLine = "♪ \(musicManager.songTitle)"
                nextLine = synced.indices.contains(0) ? synced[0].text : ""
                next2Line = synced.indices.contains(1) ? synced[1].text : ""
            } else {
                prevLine = activeIdx > 0 ? synced[activeIdx - 1].text : ""
                currentLine = synced[activeIdx].text
                nextLine = synced.indices.contains(activeIdx + 1) ? synced[activeIdx + 1].text : ""
                next2Line = synced.indices.contains(activeIdx + 2) ? synced[activeIdx + 2].text : ""
            }
            return
        }
        let lines = musicManager.currentLyrics
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        prevLine = ""
        currentLine = lines.first ?? ""
        nextLine = lines.count > 1 ? lines[1] : ""
        next2Line = lines.count > 2 ? lines[2] : ""
    }

    @MainActor
    private func runLoop() async {
        updateLines(at: Date())
        guard isVisible, musicManager.isPlaying, !musicManager.isFetchingLyrics, !musicManager.syncedLyrics.isEmpty else {
            return
        }
        while !Task.isCancelled {
            guard let delay = musicManager.nextLyricBoundaryDelay(at: Date()) else { break }
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { break }
            RuntimeDiagnostics.shared.recordTimerCallback()
            updateLines(at: Date())
        }
    }
}

// MARK: - 3. Home AI Quota Quick Rings & Today Cost Card (LingYu Exclusive)

private struct HomeAiQuotaWidgetCard: View {
    @ObservedObject private var manager = AiQuotaManager.shared
    @ObservedObject private var coordinator = BoringViewCoordinator.shared
    @Default(.aiQuotaShowRemaining) private var showRemaining
    @Default(.notchExpandedSize) private var expandedSize

    var body: some View {
        let items = Array(manager.visibleSnapshots.prefix(3))
        let todayCost = manager.billingSummary?.today.costUSD ?? 0

        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.08, green: 0.13, blue: 0.19).opacity(0.95),
                    Color(red: 0.06, green: 0.08, blue: 0.12).opacity(0.96)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            RadialGradient(
                colors: [Color.cyan.opacity(0.16), .clear],
                center: .topTrailing,
                startRadius: 4,
                endRadius: 130
            )

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 5) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color.cyan)
                    Text("AI 额度")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.90))
                    Spacer(minLength: 0)
                    Text(String(format: "今日 $%.2f", todayCost))
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Color.cyan.opacity(0.95))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.cyan.opacity(0.14)))

                    Button {
                        Task { await manager.refreshNow(force: true) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.70))
                            .rotationEffect(.degrees(manager.isRefreshing ? 360 : 0))
                            .animation(manager.isRefreshing ? .linear(duration: 0.9).repeatForever(autoreverses: false) : .default, value: manager.isRefreshing)
                    }
                    .buttonStyle(.plain)
                    .help("立即刷新 AI 额度")
                }

                if items.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("点击配置 AI 账号")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.85))
                        Text("支持 Antigravity / Codex / Claude 等多账号同屏监控")
                            .font(.system(size: 10))
                            .foregroundStyle(.white.opacity(0.50))
                            .lineLimit(2)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                } else {
                    HStack(spacing: 8) {
                        ForEach(items) { item in
                            miniRingCell(item)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                }
            }
            .padding(11)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: IslandStyle.radius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: IslandStyle.radius, style: .continuous)
                .strokeBorder(
                    IslandStyle.liquidGlassBorder(topLeadingOpacity: 0.30, midOpacity: 0.05, bottomTrailingOpacity: 0.14),
                    lineWidth: 0.95
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: IslandStyle.radius, style: .continuous))
        .onTapGesture {
            withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) {
                manager.activeDeckSubMode = .aiQuota
                coordinator.currentView = .mediaDeck
            }
        }
        .onAppear {
            if manager.visibleSnapshots.isEmpty {
                Task { await manager.refreshNow(force: false) }
            }
        }
    }

    private func miniRingCell(_ item: AiQuotaSnapshotItem) -> some View {
        let primaryFrac = max(0, min(1, item.primaryRemainingPercent / 100.0))
        let secondaryFrac = item.secondary.map { max(0, min(1, $0.remainingPercent / 100.0)) }
        let ringColor: Color = {
            if item.primaryRemainingPercent <= 15 { return Color(red: 0.96, green: 0.30, blue: 0.30) }
            if item.primaryRemainingPercent <= 35 { return Color(red: 0.98, green: 0.65, blue: 0.14) }
            return item.provider?.brandColor ?? Color.cyan
        }()
        let ringSize: CGFloat = expandedSize == .standard ? 40 : (expandedSize == .large ? 50 : 60)
        let primaryStroke: CGFloat = expandedSize == .standard ? 3.4 : (expandedSize == .large ? 4.0 : 4.6)
        let secInset: CGFloat = expandedSize == .standard ? 4.8 : (expandedSize == .large ? 5.8 : 6.8)
        let iconSize: CGFloat = expandedSize == .standard ? 12 : (expandedSize == .large ? 14.5 : 17)
        let percentFont: CGFloat = expandedSize == .standard ? 10 : (expandedSize == .large ? 11.5 : 13)
        let titleFont: CGFloat = expandedSize == .standard ? 8.8 : (expandedSize == .large ? 9.8 : 10.8)

        return VStack(spacing: expandedSize == .standard ? 4 : 5) {
            ZStack {
                Circle()
                    .stroke(Color.white.opacity(0.11), lineWidth: primaryStroke)
                Circle()
                    .trim(from: 0, to: primaryFrac)
                    .stroke(ringColor, style: StrokeStyle(lineWidth: primaryStroke, lineCap: .round))
                    .rotationEffect(.degrees(-90))

                if let sec = secondaryFrac {
                    Circle()
                        .inset(by: secInset)
                        .stroke(Color.white.opacity(0.08), lineWidth: 2.4)
                    Circle()
                        .inset(by: secInset)
                        .trim(from: 0, to: sec)
                        .stroke(Color.white.opacity(0.55), style: StrokeStyle(lineWidth: 2.4, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }

                if let p = item.provider {
                    AiProviderIconView(provider: p, size: iconSize)
                }
            }
            .frame(width: ringSize, height: ringSize)

            Text(item.formattedCenterText(showRemaining: showRemaining))
                .font(.system(size: percentFont, weight: .bold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(1)

            Text(item.cardTitle)
                .font(.system(size: titleFont, weight: .medium))
                .foregroundStyle(.white.opacity(0.54))
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - 4. Home Frameless Quick App Launcher (Nook X 2x3 Vibrant App Icons)

struct HomeAppLauncherCatalog {
    /// Static rasterized icon cache keyed by symlink-resolved app path so hovering never re-queries
    /// NSWorkspace.shared.icon(forFile:) (fixes macOS 26 Tahoe hover flicker & removes Safari alias arrows).
    @MainActor private static var iconCache: [String: NSImage] = [:]

    @MainActor
    static func cachedIcon(for rawPath: String) -> NSImage {
        let resolvedPath = URL(fileURLWithPath: rawPath).resolvingSymlinksInPath().path
        if let cached = iconCache[resolvedPath] {
            return cached
        }
        let rawIcon = NSWorkspace.shared.icon(forFile: resolvedPath)
        // Rasterize once into a crisp 96x96 bitmap so SwiftUI hover animations never re-composite dynamic AppKit icons
        let targetSize = NSSize(width: 96, height: 96)
        let baked = NSImage(size: targetSize)
        baked.lockFocus()
        NSGraphicsContext.current?.imageInterpolation = .high
        rawIcon.draw(in: NSRect(origin: .zero, size: targetSize), from: .zero, operation: .sourceOver, fraction: 1.0)
        baked.unlockFocus()
        baked.isTemplate = false
        iconCache[resolvedPath] = baked
        return baked
    }

    static func resolvedAppPaths(from saved: [String]) -> [String] {
        let fm = FileManager.default
        let validSaved = saved.filter { fm.fileExists(atPath: $0) }
        if !validSaved.isEmpty {
            return Array(validSaved.prefix(6))
        }
        let defaults = [
            "/Applications/Google Chrome.app",
            "/Applications/Safari.app",
            "/Applications/WeChat.app",
            "/Applications/NeteaseMusic.app",
            "/Applications/Antigravity.app",
            "/Applications/Cursor.app",
            "/Applications/Visual Studio Code.app",
            "/System/Applications/Utilities/Terminal.app",
            "/System/Library/CoreServices/Finder.app",
            "/System/Applications/Notes.app"
        ]
        var found: [String] = []
        for path in defaults where fm.fileExists(atPath: path) {
            found.append(path)
            if found.count >= 6 { break }
        }
        return found
    }

    @MainActor
    static func pickApplicationPath() -> String? {
        let panel = NSOpenPanel()
        panel.title = "选择添加到快捷启动的应用"
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        NSApp.activate(ignoringOtherApps: true)
        return panel.runModal() == .OK ? panel.url?.path : nil
    }
}

private struct HomeLauncherWidgetCard: View {
    @EnvironmentObject var vm: BoringViewModel
    @Default(.homeLauncherAppPaths) private var savedPaths
    @Default(.notchExpandedSize) private var expandedSize
    @State private var hoveredPath: String? = nil

    private var gridSpacing: CGFloat {
        switch expandedSize {
        case .standard: return 8
        case .large: return 10
        case .extraLarge: return 12
        }
    }

    private var iconSize: CGFloat {
        switch expandedSize {
        case .standard: return 42
        case .large: return 50
        case .extraLarge: return 60
        }
    }

    private var columns: [GridItem] {
        [
            GridItem(.flexible(), spacing: gridSpacing),
            GridItem(.flexible(), spacing: gridSpacing),
            GridItem(.flexible(), spacing: gridSpacing)
        ]
    }

    var body: some View {
        let paths = HomeAppLauncherCatalog.resolvedAppPaths(from: savedPaths)
        // Frameless vibrant 2x3 app grid floating directly over smoked glass (rasterized icons = zero hover flicker!)
        LazyVGrid(columns: columns, spacing: gridSpacing) {
            ForEach(paths, id: \.self) { path in
                let resolvedURL = URL(fileURLWithPath: path).resolvingSymlinksInPath()
                let appName = FileManager.default.displayName(atPath: resolvedURL.path).replacingOccurrences(of: ".app", with: "")
                let icon = HomeAppLauncherCatalog.cachedIcon(for: path)
                let isHovered = hoveredPath == path

                Button {
                    let config = NSWorkspace.OpenConfiguration()
                    config.activates = true
                    NSWorkspace.shared.openApplication(at: resolvedURL, configuration: config)
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.98, blendDuration: 0)) {
                        vm.close()
                    }
                } label: {
                    Image(nsImage: icon)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: iconSize, height: iconSize)
                        .shadow(color: .black.opacity(isHovered ? 0.50 : 0.28), radius: isHovered ? 6 : 3, y: 2)
                        .scaleEffect(isHovered ? 1.08 : 1.0)
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    withAnimation(.easeOut(duration: 0.14)) {
                        hoveredPath = hovering ? path : (hoveredPath == path ? nil : hoveredPath)
                    }
                }
                .help("启动 \(appName)（右键可替换应用）")
                .contextMenu {
                    Button("替换此位置的应用…") {
                        if let newPath = HomeAppLauncherCatalog.pickApplicationPath() {
                            var current = HomeAppLauncherCatalog.resolvedAppPaths(from: savedPaths)
                            if let idx = current.firstIndex(of: path) {
                                current[idx] = newPath
                                savedPaths = current
                            }
                        }
                    }
                    Button("恢复默认应用列表") {
                        savedPaths = []
                    }
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }
}

// MARK: - 5. Home Clock Widget Card (Nook X Wide Saturn & Daylight Sky Layout)

private struct HomeClockWidgetCard: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject private var coordinator = BoringViewCoordinator.shared
    @Default(.homeClockSkin) private var clockSkin
    @Default(.notchExpandedSize) private var expandedSize

    private var isVisible: Bool {
        vm.notchState == .open && coordinator.currentView == .home
    }

    private static let starPositions: [(CGFloat, CGFloat, CGFloat, Double)] = [
        (0.14, 0.28, 1.5, 0.55), (0.38, 0.18, 1.2, 0.42), (0.56, 0.30, 1.8, 0.65),
        (0.24, 0.72, 1.2, 0.35), (0.64, 0.78, 1.5, 0.50), (0.86, 0.24, 1.4, 0.60),
        (0.48, 0.84, 1.1, 0.38), (0.76, 0.86, 1.3, 0.48)
    ]

    var body: some View {
        TimelineView(.everyMinute) { context in
            let now = isVisible ? context.date : Date()
            clockContent(for: now)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: IslandStyle.radius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: IslandStyle.radius, style: .continuous)
                .strokeBorder(
                    IslandStyle.liquidGlassBorder(topLeadingOpacity: 0.28, midOpacity: 0.05, bottomTrailingOpacity: 0.13),
                    lineWidth: 0.95
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: IslandStyle.radius, style: .continuous))
        .onTapGesture {
            withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) {
                clockSkin = (clockSkin == .saturn) ? .sky : .saturn
            }
        }
        .help("点击切换星辰土星 / 晴空时钟外观")
    }

    private func clockContent(for date: Date) -> some View {
        let hour = Calendar.current.component(.hour, from: date)
        let isDaytime = hour >= 6 && hour < 18

        return ZStack(alignment: .topLeading) {
            if clockSkin == .saturn {
                LinearGradient(
                    colors: [
                        Color(red: 0.06, green: 0.06, blue: 0.16),
                        Color(red: 0.03, green: 0.04, blue: 0.09)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )

                // Subtle static starfield dots
                GeometryReader { g in
                    ForEach(Array(Self.starPositions.enumerated()), id: \.offset) { _, star in
                        Circle()
                            .fill(Color.white.opacity(star.3))
                            .frame(width: star.2, height: star.2)
                            .position(x: g.size.width * star.0, y: g.size.height * star.1)
                    }
                }
                .allowsHitTesting(false)

                // Ringed Saturn glowing on the right half (responsive trailing anchor for all notch sizes)
                HStack {
                    Spacer(minLength: 0)
                    let saturnScale: CGFloat = expandedSize == .standard ? 1.0 : (expandedSize == .large ? 1.16 : 1.32)
                    ZStack {
                        Circle()
                            .fill(
                                RadialGradient(
                                    colors: [Color(red: 0.99, green: 0.82, blue: 0.54).opacity(0.28), .clear],
                                    center: .center,
                                    startRadius: 6,
                                    endRadius: 42 * saturnScale
                                )
                            )
                            .frame(width: 82 * saturnScale, height: 82 * saturnScale)
                        Ellipse()
                            .stroke(
                                LinearGradient(
                                    colors: [Color.amberGold.opacity(0.78), Color.white.opacity(0.22)],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                ),
                                lineWidth: 2.4
                            )
                            .frame(width: 82 * saturnScale, height: 22 * saturnScale)
                            .rotationEffect(.degrees(-20))
                        Circle()
                            .fill(
                                RadialGradient(
                                    colors: [
                                        Color(red: 0.99, green: 0.84, blue: 0.58),
                                        Color(red: 0.72, green: 0.46, blue: 0.28),
                                        Color(red: 0.32, green: 0.20, blue: 0.16)
                                    ],
                                    center: .topLeading,
                                    startRadius: 2,
                                    endRadius: 30 * saturnScale
                                )
                            )
                            .frame(width: 38 * saturnScale, height: 38 * saturnScale)
                            .shadow(color: Color(red: 0.98, green: 0.78, blue: 0.42).opacity(0.38), radius: 12)
                    }
                    .padding(.trailing, expandedSize == .standard ? 4 : 10)
                    .padding(.top, expandedSize == .standard ? 20 : 28)
                }
            } else {
                LinearGradient(
                    colors: isDaytime
                        ? [Color(red: 0.22, green: 0.54, blue: 0.88), Color(red: 0.46, green: 0.64, blue: 0.78)]
                        : [Color(red: 0.08, green: 0.14, blue: 0.34), Color(red: 0.04, green: 0.06, blue: 0.16)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                HStack {
                    Spacer(minLength: 0)
                    let orbSize: CGFloat = expandedSize == .standard ? 72 : (expandedSize == .large ? 86 : 100)
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: isDaytime
                                    ? [Color(red: 1.0, green: 0.93, blue: 0.66), Color(red: 1.0, green: 0.88, blue: 0.52).opacity(0.25), .clear]
                                    : [Color(red: 0.88, green: 0.92, blue: 1.0).opacity(0.82), Color.clear],
                                center: .center,
                                startRadius: 4,
                                endRadius: orbSize * 0.5
                            )
                        )
                        .frame(width: orbSize, height: orbSize)
                        .padding(.trailing, expandedSize == .standard ? 6 : 12)
                        .padding(.top, 12)
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                // Top row: Gregorian Date + Weekday (left) & Lunar Calendar (right) — aligned at 11pt!
                HStack(spacing: 4) {
                    Text("\(Self.dateFormatter.string(from: date)) \(Self.weekdayFormatter.string(from: date))")
                        .font(.system(size: expandedSize == .standard ? 10.5 : (expandedSize == .large ? 11.5 : 12.5), weight: .semibold))
                        .foregroundStyle(.white.opacity(0.88))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(Self.lunarDateString(from: date))
                        .font(.system(size: expandedSize == .standard ? 10 : (expandedSize == .large ? 11 : 12), weight: .medium))
                        .foregroundStyle(.white.opacity(0.70))
                        .lineLimit(1)
                }

                Spacer(minLength: 0)

                Text(Self.timeFormatter.string(from: date))
                    .font(.system(size: expandedSize == .standard ? 38 : (expandedSize == .large ? 44 : 52), weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)

                HStack(spacing: 5) {
                    Image(systemName: clockSkin == .saturn ? "sparkles" : (isDaytime ? "sun.max.fill" : "moon.stars.fill"))
                        .font(.system(size: expandedSize == .standard ? 9.5 : 10.5, weight: .semibold))
                        .foregroundStyle(clockSkin == .saturn ? Color.amberGold : .white.opacity(0.85))
                    Text(clockSkin == .saturn ? "星辰模式" : (isDaytime ? "晴朗白昼" : "静谧夜空"))
                        .font(.system(size: expandedSize == .standard ? 9.5 : 10.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.70))
                }
            }
            .padding(expandedSize == .standard ? 11 : 13)
        }
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日"
        return f
    }()

    private static let weekdayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "EEE"
        return f
    }()

    private static let lunarMonths = ["正月", "二月", "三月", "四月", "五月", "六月", "七月", "八月", "九月", "十月", "冬月", "腊月"]
    private static let lunarDays = [
        "初一", "初二", "初三", "初四", "初五", "初六", "初七", "初八", "初九", "初十",
        "十一", "十二", "十三", "十四", "十五", "十六", "十七", "十八", "十九", "二十",
        "廿一", "廿二", "廿三", "廿四", "廿五", "廿六", "廿七", "廿八", "廿九", "三十"
    ]

    private static func lunarDateString(from date: Date) -> String {
        let cal = Calendar(identifier: .chinese)
        let comps = cal.dateComponents([.month, .day], from: date)
        let mIdx = (comps.month ?? 1) - 1
        let dIdx = (comps.day ?? 1) - 1
        let m = lunarMonths.indices.contains(mIdx) ? lunarMonths[mIdx] : ""
        let d = lunarDays.indices.contains(dIdx) ? lunarDays[dIdx] : ""
        return "\(m)\(d)"
    }
}

private extension Color {
    static let amberGold = Color(red: 0.98, green: 0.78, blue: 0.42)
}

// MARK: - 6. Home Multi-Page Tactile Sticky Notes Card (Nook X 4-Dot Page Switcher)

private struct HomeQuickNotesWidgetCard: View {
    @ObservedObject private var manager = QuickNotesManager.shared
    @ObservedObject private var coordinator = BoringViewCoordinator.shared
    @Default(.notchExpandedSize) private var expandedSize
    @State private var draftText: String = ""
    @State private var isFocused: Bool = false
    @State private var localFocusTrigger: Int = 0
    @State private var selectedPage: Int = 0 // 0..<min(4, activeNotes.count) = exact 1:1 note pages

    private func submit() {
        let trimmed = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
            manager.addNote(text: trimmed, reminderAt: nil)
            draftText = ""
            selectedPage = 0
        }
    }

    var body: some View {
        let activeNotes = manager.notes.filter { !$0.isCompleted }
        let visibleNotes = Array(activeNotes.prefix(4))
        let clampedPage = visibleNotes.isEmpty ? 0 : min(selectedPage, visibleNotes.count - 1)
        let showPaginationDots = visibleNotes.count >= 2

        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.14, green: 0.12, blue: 0.09).opacity(0.95),
                    Color(red: 0.08, green: 0.07, blue: 0.06).opacity(0.96)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 5) {
                        Image(systemName: "square.and.pencil")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Color(red: 0.99, green: 0.76, blue: 0.30))
                        Text("随手便签")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.90))
                        if !activeNotes.isEmpty {
                            Text("\(activeNotes.count)")
                                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                .foregroundStyle(Color(red: 0.99, green: 0.76, blue: 0.30))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color(red: 0.99, green: 0.76, blue: 0.30).opacity(0.16)))
                        }
                        Spacer(minLength: 0)
                        Button {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                                manager.activeClipboardSubTab = .notes
                                coordinator.currentView = .clipboard
                            }
                        } label: {
                            Text("全部")
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.58))
                        }
                        .buttonStyle(.plain)
                    }

                    // Always-available inline IME composer at top
                    HStack(spacing: 4) {
                        QuickNoteFocusableField(
                            text: $draftText,
                            placeholder: "随手记… 回车保存",
                            focusTrigger: localFocusTrigger,
                            onFocusChange: { focused in
                                isFocused = focused
                                manager.wantsKeyboardFocus = focused
                            },
                            onSubmit: submit,
                            onEscape: {
                                isFocused = false
                                manager.releaseKeyboardFocus(reactivateFrontmostApp: true)
                            }
                        )
                        .frame(height: 16)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(Color.black.opacity(0.38))
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .strokeBorder(isFocused ? Color(red: 0.99, green: 0.76, blue: 0.30).opacity(0.75) : Color.white.opacity(0.12), lineWidth: 0.9)
                            )
                    )
                    .onTapGesture {
                        manager.acquireKeyboardFocus()
                        isFocused = true
                        localFocusTrigger &+= 1
                    }

                    if visibleNotes.isEmpty {
                        Text("支持中文输入，回车即存 · 随时速记待办与灵感")
                            .font(.system(size: expandedSize == .standard ? 9.5 : (expandedSize == .large ? 10.5 : 11.5)))
                            .foregroundStyle(.white.opacity(0.42))
                            .lineSpacing(2)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    } else {
                        let focusedNote = visibleNotes[clampedPage]
                        let pillFont: CGFloat = expandedSize == .standard ? 9 : (expandedSize == .large ? 10 : 11)
                        VStack(alignment: .leading, spacing: 5) {
                            noteRow(focusedNote)

                            Spacer(minLength: 4)

                            HStack(spacing: 6) {
                                Button {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(focusedNote.text, forType: .string)
                                    ActionFeedbackCenter.shared.reportSuccess(id: "home.note.copy", title: "已复制便签内容")
                                } label: {
                                    Label("复制", systemImage: "doc.on.doc")
                                        .font(.system(size: pillFont, weight: .medium))
                                        .foregroundStyle(.white.opacity(0.72))
                                        .padding(.horizontal, expandedSize == .standard ? 6.5 : 8)
                                        .padding(.vertical, expandedSize == .standard ? 2.5 : 3.5)
                                        .background(Capsule().fill(Color.white.opacity(0.09)))
                                }
                                .buttonStyle(.plain)

                                Button {
                                    withAnimation(.easeOut(duration: 0.18)) {
                                        manager.toggleCompleted(id: focusedNote.id)
                                        selectedPage = max(0, min(clampedPage, visibleNotes.count - 2))
                                    }
                                } label: {
                                    Label("完成", systemImage: "checkmark")
                                        .font(.system(size: pillFont, weight: .medium))
                                        .foregroundStyle(Color(red: 0.99, green: 0.76, blue: 0.30))
                                        .padding(.horizontal, expandedSize == .standard ? 6.5 : 8)
                                        .padding(.vertical, expandedSize == .standard ? 2.5 : 3.5)
                                        .background(Capsule().fill(Color(red: 0.99, green: 0.76, blue: 0.30).opacity(0.15)))
                                }
                                .buttonStyle(.plain)

                                Spacer(minLength: 0)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

                // Exact 1:1 note pagination dots — only shown when >= 2 notes exist (never an extra dot, never shown when empty)
                if showPaginationDots {
                    VStack(spacing: 6) {
                        ForEach(0..<visibleNotes.count, id: \.self) { idx in
                            Button {
                                withAnimation(.easeOut(duration: 0.16)) {
                                    selectedPage = idx
                                }
                            } label: {
                                Circle()
                                    .fill(clampedPage == idx ? Color(red: 0.99, green: 0.76, blue: 0.30) : Color.white.opacity(0.24))
                                    .frame(width: clampedPage == idx ? 7 : 5, height: clampedPage == idx ? 7 : 5)
                                    .shadow(color: clampedPage == idx ? Color(red: 0.99, green: 0.76, blue: 0.30).opacity(0.7) : .clear, radius: 4)
                            }
                            .buttonStyle(.plain)
                            .help("第 \(idx + 1) 条便签")
                        }
                    }
                    .padding(.vertical, 6)
                    .padding(.horizontal, 4)
                    .background(Capsule().fill(Color.black.opacity(0.32)))
                }
            }
            .padding(11)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: IslandStyle.radius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: IslandStyle.radius, style: .continuous)
                .strokeBorder(
                    IslandStyle.liquidGlassBorder(topLeadingOpacity: 0.28, midOpacity: 0.05, bottomTrailingOpacity: 0.13),
                    lineWidth: 0.95
                )
        )
    }

    private func noteRow(_ note: QuickNoteItem) -> some View {
        let noteFont: CGFloat = expandedSize == .standard ? 10.5 : (expandedSize == .large ? 11.8 : 13)
        let maxLines: Int = expandedSize == .standard ? 2 : (expandedSize == .large ? 3 : 4)
        return HStack(alignment: .top, spacing: 5.5) {
            Button {
                withAnimation(.easeOut(duration: 0.18)) {
                    manager.toggleCompleted(id: note.id)
                }
            } label: {
                Image(systemName: "circle")
                    .font(.system(size: expandedSize == .standard ? 9.5 : 10.5, weight: .medium))
                    .foregroundStyle(Color(red: 0.99, green: 0.76, blue: 0.30).opacity(0.85))
                    .padding(.top, 2)
            }
            .buttonStyle(.plain)

            Text(note.text)
                .font(.system(size: noteFont, weight: .medium))
                .foregroundStyle(.white.opacity(0.88))
                .lineLimit(maxLines)
                .lineSpacing(2)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(note.text, forType: .string)
            ActionFeedbackCenter.shared.reportSuccess(id: "home.note.copy", title: "已复制便签内容")
        }
    }
}

// MARK: - 7. Home Mechanical Red-Orange Tomato Pomodoro Card (Fixed Top Baseline Alignment!)

private struct HomePomodoroWidgetCard: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject private var timerManager = TimerManager.shared
    @ObservedObject private var coordinator = BoringViewCoordinator.shared
    @ObservedObject private var displayMonitor = SystemDisplayVisibilityMonitor.shared
    @Default(.notchExpandedSize) private var expandedSize
    @State private var nowDate: Date = Date()

    private let tomatoRed = Color(red: 0.95, green: 0.32, blue: 0.18)
    private let tomatoDeep = Color(red: 0.72, green: 0.16, blue: 0.10)
    private let stemGreen = Color(red: 0.28, green: 0.78, blue: 0.44)

    private var isTickingVisible: Bool {
        vm.notchState == .open
            && coordinator.currentView == .home
            && !displayMonitor.shouldPauseVisibleAnimations
            && timerManager.countdownPhase == .running
    }

    private func badgeText(for totalSeconds: TimeInterval) -> String {
        let total = max(1, Int(round(totalSeconds)))
        if total >= 60 && total % 60 == 0 {
            return "\(total / 60)m"
        }
        if total < 60 {
            return "\(total)s"
        }
        return "\(total / 60)m\(total % 60)s"
    }

    private func dialScaleLabel(for totalSeconds: TimeInterval) -> String {
        let mins = max(1, Int(round(totalSeconds / 60.0)))
        if mins >= 10 {
            return "\(max(1, mins - 5)) · \(mins) · \(mins + 5)"
        }
        return "\(max(1, mins - 1)) · \(mins) · \(mins + 1)"
    }

    var body: some View {
        // Directly synced with TimerManager's last selected countdown duration (25m / 5m / 3m / custom)!
        let displayedRemaining = timerManager.countdownRemaining(at: nowDate)
        let displayedDuration = timerManager.countdownTotalDuration
        let progress = timerManager.countdownProgress(at: nowDate)
        let isRunning = timerManager.countdownPhase == .running
        let isCompleted = timerManager.countdownPhase == .completed

        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.15, green: 0.09, blue: 0.08).opacity(0.96),
                    Color(red: 0.07, green: 0.06, blue: 0.07).opacity(0.96)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            RadialGradient(
                colors: [tomatoRed.opacity(isRunning ? 0.28 : 0.14), .clear],
                center: .center,
                startRadius: 4,
                endRadius: 95
            )

            // Strictly top-aligned at padding(11) so header aligns pixel-for-pixel with Notes, AI Quota & Clock!
            VStack(spacing: 4) {
                HStack(spacing: 4) {
                    Circle()
                        .fill(isCompleted ? Color.red : (isRunning ? tomatoRed : stemGreen))
                        .frame(width: 5.5, height: 5.5)
                    Text("番茄专注")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.90))
                    Spacer(minLength: 0)
                    Button {
                        let nextSec: TimeInterval = abs(displayedDuration - 1500) < 10 ? 300 : 1500
                        timerManager.selectPreset(seconds: nextSec, autoStart: false)
                        nowDate = Date()
                    } label: {
                        Text(badgeText(for: displayedDuration))
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(Color(red: 1.0, green: 0.62, blue: 0.44))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(tomatoRed.opacity(0.22)))
                    }
                    .buttonStyle(.plain)
                    .help("与计时器最后所选时长自动同步 · 点击快捷切换 25m / 5m")
                }

                let dialSize: CGFloat = expandedSize == .standard ? 60 : (expandedSize == .large ? 76 : 94)
                let ringSize: CGFloat = dialSize - 2
                let stemW: CGFloat = expandedSize == .standard ? 10 : (expandedSize == .large ? 12 : 14)
                let stemH: CGFloat = expandedSize == .standard ? 4 : 4.5
                let scaleFont: CGFloat = expandedSize == .standard ? 6.5 : (expandedSize == .large ? 7.5 : 8.5)
                let timerFont: CGFloat = expandedSize == .standard ? 13.5 : (expandedSize == .large ? 16.5 : 20)

                Spacer(minLength: 2)

                // Nook X inspired tactile mechanical tomato body with dynamic scale label matching synced timer duration
                ZStack {
                    Capsule()
                        .fill(stemGreen)
                        .frame(width: stemW, height: stemH)
                        .offset(y: -(dialSize * 0.5 + 1))

                    Circle()
                        .fill(
                            LinearGradient(
                                colors: [tomatoRed, tomatoDeep],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .frame(width: dialSize, height: dialSize)
                        .shadow(color: tomatoRed.opacity(isRunning ? 0.48 : 0.25), radius: 8, y: 2)

                    Circle()
                        .stroke(Color.white.opacity(0.18), lineWidth: expandedSize == .standard ? 2.5 : 3.0)
                        .frame(width: ringSize, height: ringSize)
                    Circle()
                        .trim(from: 0, to: max(0, min(1, 1.0 - progress)))
                        .stroke(Color.white.opacity(0.90), style: StrokeStyle(lineWidth: expandedSize == .standard ? 2.5 : 3.0, lineCap: .round))
                        .frame(width: ringSize, height: ringSize)
                        .rotationEffect(.degrees(-90))

                    VStack(spacing: 1) {
                        Text(dialScaleLabel(for: displayedDuration))
                            .font(.system(size: scaleFont, weight: .bold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.68))
                        Text(isCompleted ? "完成" : TimerManager.formatCountdown(displayedRemaining))
                            .font(.system(size: timerFont, weight: .heavy, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.white)
                            .contentTransition(.numericText())
                    }
                }
                .frame(height: dialSize + 4)
                .contentShape(Circle())
                .onTapGesture {
                    togglePomodoro()
                }

                Spacer(minLength: 2)

                // Compact bottom transport controls (Reset synced duration + Play/Pause)
                HStack(spacing: expandedSize == .standard ? 12 : 16) {
                    Button {
                        timerManager.resetCountdown()
                        nowDate = Date()
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: expandedSize == .standard ? 9.5 : 11, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.62))
                    }
                    .buttonStyle(.plain)
                    .help("重置当前计时时长")

                    Button {
                        togglePomodoro()
                    } label: {
                        Image(systemName: isRunning ? "pause.fill" : "play.fill")
                            .font(.system(size: expandedSize == .standard ? 10 : 11.5, weight: .bold))
                            .foregroundStyle(.white.opacity(0.92))
                    }
                    .buttonStyle(.plain)
                    .help(isRunning ? "暂停计时" : "开始计时")
                }
            }
            .padding(11)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: IslandStyle.radius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: IslandStyle.radius, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        stops: [
                            .init(color: tomatoRed.opacity(isRunning ? 0.56 : 0.32), location: 0.0),
                            .init(color: Color.white.opacity(0.06), location: 0.5),
                            .init(color: tomatoRed.opacity(isRunning ? 0.34 : 0.16), location: 1.0)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.95
                )
        )
        .onAppear { nowDate = Date() }
        .onChange(of: timerManager.countdownPhase) { _, _ in nowDate = Date() }
        .onChange(of: timerManager.countdownTotalDuration) { _, _ in nowDate = Date() }
        .onChange(of: timerManager.presetSelectionPulse) { _, _ in nowDate = Date() }
        .task(id: isTickingVisible) {
            guard isTickingVisible else { return }
            nowDate = Date()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { break }
                RuntimeDiagnostics.shared.recordTimerCallback()
                nowDate = Date()
            }
        }
    }

    private func togglePomodoro() {
        if timerManager.countdownPhase == .completed {
            timerManager.resetCountdown()
        } else {
            timerManager.toggleCountdown()
        }
        nowDate = Date()
    }
}

// MARK: - 8. Home System Pulse Telemetry Card (Zero-Subprocess CPU / Memory / Live Net Speed)

private struct HomeSystemPulseWidgetCard: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject private var coordinator = BoringViewCoordinator.shared
    @ObservedObject private var metrics = ClosedNotchMetricsSampler.shared
    @ObservedObject private var displayMonitor = SystemDisplayVisibilityMonitor.shared

    private var isVisible: Bool {
        vm.notchState == .open && coordinator.currentView == .home && !displayMonitor.shouldPauseVisibleAnimations
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.08, green: 0.11, blue: 0.16).opacity(0.95),
                    Color(red: 0.05, green: 0.07, blue: 0.10).opacity(0.97)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 5) {
                    Image(systemName: "waveform.path.ecg")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color(red: 0.24, green: 0.84, blue: 0.64))
                    Text("系统脉搏")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.90))
                    Spacer(minLength: 0)
                    Circle()
                        .fill(Color(red: 0.24, green: 0.84, blue: 0.64))
                        .frame(width: 5, height: 5)
                }

                // Dual CPU / MEM rings
                HStack(spacing: 10) {
                    telemetryRing(
                        title: "CPU",
                        percent: metrics.cpuPercent,
                        tint: metrics.cpuPercent >= 80 ? .orange : Color(red: 0.24, green: 0.78, blue: 0.98)
                    )
                    telemetryRing(
                        title: "内存",
                        percent: metrics.memoryPercent,
                        tint: metrics.memoryPercent >= 85 ? .orange : Color(red: 0.66, green: 0.56, blue: 1.0)
                    )
                }
                .frame(maxWidth: .infinity)

                // Live compact network speed strip
                HStack(spacing: 6) {
                    HStack(spacing: 2) {
                        Text("↑")
                            .foregroundStyle(Color(red: 0.98, green: 0.68, blue: 0.24))
                        Text(ClosedNotchMetricsSampler.formatCompactSpeed(metrics.uploadBytesPerSec))
                    }
                    Spacer(minLength: 0)
                    HStack(spacing: 2) {
                        Text("↓")
                            .foregroundStyle(Color(red: 0.24, green: 0.80, blue: 0.98))
                        Text(ClosedNotchMetricsSampler.formatCompactSpeed(metrics.downloadBytesPerSec))
                    }
                }
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.84))
                .padding(.horizontal, 7)
                .padding(.vertical, 3.5)
                .background(Capsule().fill(Color.white.opacity(0.07)))
            }
            .padding(11)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: IslandStyle.radius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: IslandStyle.radius, style: .continuous)
                .strokeBorder(
                    IslandStyle.liquidGlassBorder(topLeadingOpacity: 0.28, midOpacity: 0.05, bottomTrailingOpacity: 0.14),
                    lineWidth: 0.95
                )
        )
        .onAppear {
            metrics.updateDemand(isVisible: isVisible, needsNet: true, needsCpu: true, needsMem: true)
        }
        .onChange(of: isVisible) { _, visible in
            metrics.updateDemand(isVisible: visible, needsNet: true, needsCpu: true, needsMem: true)
        }
        .onDisappear {
            metrics.updateDemand(isVisible: false, needsNet: false, needsCpu: false, needsMem: false)
        }
    }

    private func telemetryRing(title: String, percent: Int, tint: Color) -> some View {
        let frac = max(0, min(1, Double(percent) / 100.0))
        return VStack(spacing: 2.5) {
            ZStack {
                Circle()
                    .stroke(Color.white.opacity(0.10), lineWidth: 3.5)
                Circle()
                    .trim(from: 0, to: frac)
                    .stroke(tint, style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Text("\(percent)%")
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .foregroundStyle(.white)
            }
            .frame(width: 40, height: 40)
            Text(title)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(.white.opacity(0.58))
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - 9. Home LingYu Quick Power Actions Card (2x2 Tactile Grid)

private struct HomeShortcutsWidgetCard: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject private var coordinator = BoringViewCoordinator.shared

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.11, green: 0.11, blue: 0.15).opacity(0.94),
                    Color(red: 0.06, green: 0.07, blue: 0.09).opacity(0.96)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 5) {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color(red: 0.98, green: 0.74, blue: 0.24))
                    Text("灵屿快键")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.90))
                    Spacer(minLength: 0)
                }

                Grid(horizontalSpacing: 6, verticalSpacing: 6) {
                    GridRow {
                        actionTile(icon: "camera.viewfinder", title: "截屏", tint: Color.cyan) {
                            withAnimation(.spring(response: 0.34, dampingFraction: 0.98, blendDuration: 0)) {
                                vm.close()
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                                ScreenshotManager.shared.startInteractiveScreenshot()
                            }
                        }
                        actionTile(icon: "record.circle", title: "录屏", tint: Color(red: 0.96, green: 0.32, blue: 0.32)) {
                            withAnimation(.spring(response: 0.34, dampingFraction: 0.98, blendDuration: 0)) {
                                vm.close()
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                                ScreenRecorderManager.shared.startRecordingFlow()
                            }
                        }
                    }
                    GridRow {
                        actionTile(icon: "rectangle.center.inset.filled", title: "居中", tint: Color(red: 0.56, green: 0.72, blue: 1.0)) {
                            withAnimation(.spring(response: 0.34, dampingFraction: 0.98, blendDuration: 0)) {
                                vm.close()
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                                WindowCenterManager.shared.startWindowSelection()
                            }
                        }
                        actionTile(icon: "paperplane.fill", title: "快传", tint: Color(red: 0.24, green: 0.84, blue: 0.64)) {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                                coordinator.currentView = .transfer
                            }
                        }
                    }
                }
                .frame(maxHeight: .infinity)
            }
            .padding(11)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: IslandStyle.radius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: IslandStyle.radius, style: .continuous)
                .strokeBorder(
                    IslandStyle.liquidGlassBorder(topLeadingOpacity: 0.28, midOpacity: 0.05, bottomTrailingOpacity: 0.13),
                    lineWidth: 0.95
                )
        )
    }

    private func actionTile(icon: String, title: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.90))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(tint.opacity(0.14))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(tint.opacity(0.28), lineWidth: 0.8)
                    )
            )
        }
        .buttonStyle(NotchTactileButtonStyle(pressedScale: 0.94))
    }
}
