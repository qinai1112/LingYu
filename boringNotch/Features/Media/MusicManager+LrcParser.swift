import Defaults
import Foundation

extension MusicManager {
    // MARK: - Synced LRC Parser (delegated to pure Core/Media/SyncedLrcParser)

    static func parseLRC(_ lrc: String) -> [(time: Double, text: String)] {
        SyncedLrcParser.parseLRC(lrc)
    }

    static func normalizeChineseLinesToSimplified(_ lines: [(time: Double, text: String)]) -> [(time: Double, text: String)] {
        SyncedLrcParser.normalizeChineseLinesToSimplified(lines)
    }

    func lyricState(at elapsed: Double) -> (current: String, next: String?) {
        guard !syncedLyrics.isEmpty else {
            return (current: currentLyrics, next: nil)
        }
        let adjusted = elapsed + Defaults[.lyricsTimeOffset]
        if adjusted < syncedLyrics[0].time {
            return (current: "", next: syncedLyrics[0].text)
        }
        var low = 0
        var high = syncedLyrics.count - 1
        var idx = 0
        while low <= high {
            let mid = (low + high) / 2
            if syncedLyrics[mid].time <= adjusted {
                idx = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        let nextLine = (idx + 1 < syncedLyrics.count) ? syncedLyrics[idx + 1].text : nil
        return (current: syncedLyrics[idx].text, next: nextLine)
    }

    func lyricLineDuration(at elapsed: Double) -> Double {
        guard !syncedLyrics.isEmpty else { return 4.5 }
        let adjusted = elapsed + Defaults[.lyricsTimeOffset]
        if adjusted < syncedLyrics[0].time {
            return max(2.2, min(8.0, syncedLyrics[0].time - adjusted))
        }
        var low = 0
        var high = syncedLyrics.count - 1
        var idx = 0
        while low <= high {
            let mid = (low + high) / 2
            if syncedLyrics[mid].time <= adjusted {
                idx = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        if idx + 1 < syncedLyrics.count {
            let span = syncedLyrics[idx + 1].time - syncedLyrics[idx].time
            return max(2.0, min(10.0, span))
        }
        return 4.5
    }

    func lyricLine(at elapsed: Double) -> String {
        let state = lyricState(at: elapsed)
        if !state.current.isEmpty {
            return state.current
        }
        return syncedLyrics.first?.text ?? currentLyrics
    }

    /// Wall-clock seconds until the next synced lyric line activates (event-driven scheduling, zero polling).
    /// Returns nil when paused, playbackRate <= 0, no synced lyrics, or already on the final line.
    func nextLyricBoundaryDelay(at date: Date = Date()) -> TimeInterval? {
        guard isPlaying, playbackRate > 0.01, !syncedLyrics.isEmpty else { return nil }
        let elapsed = estimatedPlaybackPosition(at: date)
        let adjusted = elapsed + Defaults[.lyricsTimeOffset]

        let nextTrackTime: Double?
        if adjusted < syncedLyrics[0].time {
            nextTrackTime = syncedLyrics[0].time
        } else {
            var low = 0
            var high = syncedLyrics.count - 1
            var idx = 0
            while low <= high {
                let mid = (low + high) / 2
                if syncedLyrics[mid].time <= adjusted {
                    idx = mid
                    low = mid + 1
                } else {
                    high = mid - 1
                }
            }
            nextTrackTime = (idx + 1 < syncedLyrics.count) ? syncedLyrics[idx + 1].time : nil
        }

        guard let target = nextTrackTime else { return nil }
        let trackDelta = max(0.03, target - adjusted)
        let wallDelta = trackDelta / max(0.25, playbackRate)
        // Cap at 60s so clock drift or external jumps self-heal cleanly
        return min(60.0, max(0.04, wallDelta + 0.02))
    }
}
