import AppKit
import Combine
import Defaults
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 2. Home 4-Line Depth-of-Field Lyrics Widget Card (Event-Driven Zero Polling)

struct HomeLyricsWidgetCard: View {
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
