//
//  NotchHomeView.swift
//  boringNotch
//
//  Created by Hugo Persson on 2024-08-18.
//  Modified by Harsh Vardhan Goswami & Richard Kunkli & Mustafa Ramadan
//

import Combine
import Defaults
import SwiftUI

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
    let albumArtNamespace: Namespace.ID

    var body: some View {
        Group {
            if !coordinator.firstLaunch {
                mainContent
            }
        }
        // simplified: use a straightforward opacity transition
        .transition(.opacity)
    }

    private var shouldShowCamera: Bool {
        Defaults[.showMirror] && webcamManager.cameraAvailable && vm.isCameraExpanded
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
            .font(.system(size: 10, weight: .medium, design: .monospaced))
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

    var body: some View {
        GeometryReader { geometry in
            let width = max(1, geometry.size.width)
            let height = CGFloat(dragging ? 7 : 4)
            let rangeSpan = max(0, range.upperBound - range.lowerBound)

            let progress = rangeSpan == .zero ? 0 : (value - range.lowerBound) / rangeSpan
            let filledTrackWidth = min(max(progress, 0), 1) * width

            ZStack(alignment: .leading) {
                Rectangle()
                    .fill(Color.white.opacity(0.16))
                    .frame(height: height)

                Rectangle()
                    .fill(color)
                    .frame(width: filledTrackWidth, height: height)
            }
            .cornerRadius(height / 2)
            .frame(height: 10)
            .contentShape(Rectangle())
            .allowsHitTesting(isEnabled && rangeSpan > 0)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        guard isEnabled, rangeSpan > 0 else { return }
                        if !dragging {
                            NotchInteractionCoordinator.shared.setLock(interactionLock, active: true)
                            withAnimation {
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
                        dragging = false
                        lastDragged = Date()
                    }
            )
            .onDisappear {
                if dragging {
                    dragging = false
                    NotchInteractionCoordinator.shared.setLock(interactionLock, active: false)
                }
            }
            .animation(.spring(response: 0.35, dampingFraction: 0.7), value: dragging)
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
