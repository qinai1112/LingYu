import Defaults
import SwiftUI

struct ClosedNotchSyncedLyricsView: View {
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

struct DetachedLyricsSubIslandView: View {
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
struct DetachedMusicCenterPillView: View {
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
struct DetachedMicroStatusSubIslandView: View {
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
struct ClosedNotchMicroStatusBar: View {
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
