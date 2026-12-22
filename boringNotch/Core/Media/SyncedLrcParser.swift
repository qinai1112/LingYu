import Foundation

/// Pure Foundation-only synced LRC parser (zero UI/Defaults dependencies).
/// Supports `[mm:ss]`, `[mm:ss.xx]`, `[mm:ss.xxx]`, multi-timestamps per line,
/// `[offset:ms]`, and Traditional-to-Simplified Chinese normalization while
/// preserving Japanese kana and Korean hangul tracks verbatim.
enum SyncedLrcParser {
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
}
