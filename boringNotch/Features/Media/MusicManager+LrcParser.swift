import Defaults
import Foundation

extension MusicManager {
    // MARK: - Synced LRC Parser (supports [mm:ss], [mm:ss.xx], [mm:ss.xxx], multi-timestamps, [offset:])

    static func parseLRC(_ lrc: String) -> [(time: Double, text: String)] {
        var result: [(Double, String)] = []
        var offsetSeconds: Double = 0.0

        let timestampRegex = try? NSRegularExpression(pattern: #"\[(\d{1,2}):(\d{2})(?:[\.:](\d{1,3}))?\]"#)
        let offsetRegex = try? NSRegularExpression(pattern: #"\[offset:\s*([+-]?\d+)\]"#, options: [.caseInsensitive])
        let metaTagRegex = try? NSRegularExpression(pattern: #"^\[(ti|ar|al|by|re|ve|length|offset):.*\]$"#, options: [.caseInsensitive])

        for lineSub in lrc.split(whereSeparator: \.isNewline) {
            let line = String(lineSub).trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let nsLine = line as NSString
            let fullRange = NSRange(location: 0, length: nsLine.length)

            if let offsetMatch = offsetRegex?.firstMatch(in: line, range: fullRange) {
                let msStr = nsLine.substring(with: offsetMatch.range(at: 1))
                if let ms = Double(msStr) {
                    offsetSeconds = ms / 1000.0
                }
                continue
            }

            if metaTagRegex?.firstMatch(in: line, range: fullRange) != nil {
                continue
            }

            guard let matches = timestampRegex?.matches(in: line, range: fullRange), !matches.isEmpty else {
                continue
            }

            guard let lastMatch = matches.last else { continue }
            let textStart = lastMatch.range.location + lastMatch.range.length
            let text = nsLine.substring(from: textStart).trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { continue }

            // Skip generic pure-instrumental placeholders
            if text == "纯音乐，请欣赏" || text == "纯音乐,请欣赏" {
                continue
            }

            for match in matches {
                let minVal = Double(nsLine.substring(with: match.range(at: 1))) ?? 0
                let secVal = Double(nsLine.substring(with: match.range(at: 2))) ?? 0
                var fracSec = 0.0
                let fracRange = match.range(at: 3)
                if fracRange.location != NSNotFound {
                    let fracStr = nsLine.substring(with: fracRange)
                    let rawFrac = Double(fracStr) ?? 0
                    switch fracStr.count {
                    case 1: fracSec = rawFrac / 10.0
                    case 2: fracSec = rawFrac / 100.0
                    default: fracSec = rawFrac / 1000.0
                    }
                }
                let t = max(0, minVal * 60.0 + secVal + fracSec - offsetSeconds)
                result.append((t, text))
            }
        }
        return normalizeChineseLinesToSimplified(result.sorted { $0.0 < $1.0 })
    }

    /// Converts Traditional Chinese lyrics to Simplified Chinese strictly when the track
    /// does not contain Japanese kana or Korean hangul (preserving foreign original lyrics).
    static func normalizeChineseLinesToSimplified(_ lines: [(time: Double, text: String)]) -> [(time: Double, text: String)] {
        guard !lines.isEmpty else { return lines }
        var hasHan = false
        for (_, text) in lines {
            for scalar in text.unicodeScalars {
                let v = scalar.value
                if (v >= 0x3040 && v <= 0x30FF) || (v >= 0x31F0 && v <= 0x31FF) ||
                   (v >= 0xAC00 && v <= 0xD7AF) || (v >= 0x1100 && v <= 0x11FF) {
                    return lines
                }
                if (v >= 0x4E00 && v <= 0x9FFF) || (v >= 0x3400 && v <= 0x4DBF) {
                    hasHan = true
                }
            }
        }
        guard hasHan else { return lines }
        let transform = StringTransform(rawValue: "Traditional-Simplified")
        return lines.map { item in
            let converted = item.text.applyingTransform(transform, reverse: false) ?? item.text
            return (item.time, converted)
        }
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
