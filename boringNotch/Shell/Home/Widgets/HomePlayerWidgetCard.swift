import AppKit
import Combine
import Defaults
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 1. Home Player Widget Card (Retro Cassette & Minimal Album Skins)

struct HomePlayerWidgetCard: View {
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
