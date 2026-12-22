import AppKit
import Combine
import Defaults
import SwiftUI

extension MusicManager {
    // MARK: - Lyrics (Dual Engine: LRCLIB + NetEase with Duration Matching & Music-Only Filter)

    static let nonMusicLyricsBlockedTokens: [String] = [
        // Browsers (Douyin/Bilibili/YouTube web videos should never trigger random lyrics)
        "safari", "chrome", "chromium", "edgemac", "microsoft.edgemac", "firefox", "org.mozilla",
        "thebrowser.browser", "brave", "opera", "vivaldi", "orion", "qqbrowser", "quark", "360",
        // Short video & video streaming/players
        "douyin", "aweme", "tiktok", "bytedance.ies", "bilibili", "danmaku", "youtube",
        "iina", "videolan.vlc", "quicktime", "movist", "mpv", "infuse", "elmedia", "potplayer",
        "iqiyi", "tenvideo", "qqlive", "youku", "xiaohongshu", "kuaishou", "netflix", "twitch",
        // Social / conferencing / non-music system apps
        "wechat", "xinwechat", "tencent.qq", "feishu", "lark", "dingtalk", "zoom", "teams",
        "discord", "telegram", "podcasts", "com.apple.tv", "com.apple.photos", "com.apple.preview"
    ]

    static let musicPlayerAllowedTokens: [String] = [
        "com.apple.music", "com.apple.itunes", "com.spotify", "com.netease.163music",
        "com.tencent.qqmusic", "com.kugou", "com.kuwo", "com.luna", "com.bytedance.luna",
        "sodamusic", "com.tidal", "com.qobuz", "com.deezer", "com.amazon.music",
        "com.lxmusic", "yesplaymusic", "youtube-music", "ytmdesktop", "com.audirvana",
        "com.foobar2000", "com.swinsian", "com.plexamp", "com.roon", "com.migu",
        "cider", "musicbee", "aimp", "dopamine", "saltplayer", "网易云", "qq音乐",
        "酷狗", "酷我", "汽水音乐", "apple music", "spotify"
    ]

    static func isDedicatedMusicApp(bundleIdentifier: String?, displayName: String? = nil) -> Bool {
        let bid = (bundleIdentifier ?? "").lowercased()
        let name = (displayName ?? "").lowercased()
        if !bid.isEmpty && musicPlayerAllowedTokens.contains(where: { bid.contains($0) }) {
            return true
        }
        if !name.isEmpty && musicPlayerAllowedTokens.contains(where: { name.contains($0) }) {
            return true
        }
        return false
    }

    static func normalizedMediaAppKey(bundleIdentifier: String?, displayName: String? = nil) -> String {
        let bid = (bundleIdentifier ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !bid.isEmpty { return bid }
        return (displayName ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func isIgnoredMediaApp(bundleIdentifier: String?, displayName: String? = nil) -> Bool {
        let ignored = Defaults[.ignoredMediaApps]
        guard !ignored.isEmpty else { return false }
        let bid = (bundleIdentifier ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let name = (displayName ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for entry in ignored {
            let key = entry.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !key.isEmpty else { continue }
            if !bid.isEmpty && bid == key { return true }
            if !name.isEmpty && name == key { return true }
        }
        return false
    }

    func recordObservedMediaApps(_ apps: [(bundleIdentifier: String, displayName: String)]) {
        let items: [ObservedMediaApp] = apps.compactMap { pair in
            let key = Self.normalizedMediaAppKey(bundleIdentifier: pair.bundleIdentifier, displayName: pair.displayName)
            guard !key.isEmpty else { return nil }
            let label = pair.displayName.isEmpty ? key : pair.displayName
            return ObservedMediaApp(id: key, displayName: label)
        }
        guard !items.isEmpty else { return }
        DispatchQueue.main.async {
            var updated = self.recentMediaApps
            var changed = false
            for item in items {
                if let idx = updated.firstIndex(where: { $0.id == item.id }) {
                    if updated[idx].displayName != item.displayName && !item.displayName.isEmpty {
                        updated[idx] = item
                        changed = true
                    }
                } else {
                    updated.append(item)
                    changed = true
                }
            }
            if updated.count > 16 {
                updated = Array(updated.suffix(16))
                changed = true
            }
            if changed {
                self.recentMediaApps = updated
            }
        }
    }

    func ignoreMediaApp(bundleIdentifier: String?, displayName: String?) {
        let key = Self.normalizedMediaAppKey(bundleIdentifier: bundleIdentifier, displayName: displayName)
        guard !key.isEmpty else { return }
        let label = (displayName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveLabel = label.isEmpty ? key : label

        var list = Defaults[.ignoredMediaApps]
        if !list.contains(key) {
            list.append(key)
            Defaults[.ignoredMediaApps] = list
        }
        var labels = Defaults[.ignoredMediaAppLabels]
        labels[key] = effectiveLabel
        Defaults[.ignoredMediaAppLabels] = labels

        Task { @MainActor in
            ActionFeedbackCenter.shared.reportSuccess(
                id: "media.ignore.\(key)",
                title: "已忽略 \(effectiveLabel)",
                detail: "不再在灵动岛显示",
                primaryAction: ActionFeedbackAction(label: "撤销") {
                    MusicManager.shared.unignoreMediaApp(key)
                }
            )
        }
    }

    func unignoreMediaApp(_ key: String) {
        let norm = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        Defaults[.ignoredMediaApps] = Defaults[.ignoredMediaApps].filter { $0.lowercased() != norm }
        var labels = Defaults[.ignoredMediaAppLabels]
        labels.removeValue(forKey: norm)
        Defaults[.ignoredMediaAppLabels] = labels
    }

    func clearIgnoredMediaApps() {
        Defaults[.ignoredMediaApps] = []
        Defaults[.ignoredMediaAppLabels] = [:]
    }

    /// True when the active media source is a music player / song eligible for lyrics (not Douyin, Bilibili, browser video, VLC/IINA, etc.).
    var isLyricsEligibleMedia: Bool {
        Self.shouldFetchLyrics(
            bundleIdentifier: bundleIdentifier,
            title: songTitle.trimmingCharacters(in: .whitespacesAndNewlines),
            artist: artistName.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    static func shouldFetchLyrics(bundleIdentifier: String?, title: String, artist: String) -> Bool {
        let bid = (bundleIdentifier ?? "").lowercased()
        let lowerTitle = title.lowercased()
        let lowerArtist = artist.lowercased()

        // 1. Always allow dedicated music apps (check YouTube Music before generic YouTube)
        if !bid.isEmpty && musicPlayerAllowedTokens.contains(where: { bid.contains($0) }) {
            return true
        }

        // 2. Strictly block browsers, short-video apps (Douyin/TikTok/Bilibili), video players, social apps
        if !bid.isEmpty && nonMusicLyricsBlockedTokens.contains(where: { bid.contains($0) }) {
            return false
        }

        // 3. Block obvious video/web metadata even when bundleIdentifier is missing
        let videoArtistHints = ["抖音", "douyin", "tiktok", "哔哩哔哩", "bilibili", "youtube", "小红书", "快手", "爱奇艺", "腾讯视频", "优酷", "http://", "https://", ".com", ".cn", "视频"]
        if videoArtistHints.contains(where: { lowerArtist.contains($0) || lowerTitle.contains($0) }) {
            return false
        }

        // 4. For unknown apps, only fetch if we have a real artist and a plausible song title length
        if bid.isEmpty {
            return !artist.isEmpty && title.count <= 48
        }
        return !artist.isEmpty && title.count <= 60
    }

    func fetchLyricsIfAvailable(bundleIdentifier: String?, title: String, artist: String, duration: TimeInterval = 0) {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)

        guard Defaults[.enableLyrics],
              !trimmedTitle.isEmpty,
              trimmedTitle != "I'm Handsome",
              Self.shouldFetchLyrics(bundleIdentifier: bundleIdentifier, title: trimmedTitle, artist: trimmedArtist) else {
            lyricsFetchTask?.cancel()
            lyricsFetchTask = nil
            lastFetchedLyricsKey = ""
            DispatchQueue.main.async {
                self.isFetchingLyrics = false
                self.currentLyrics = ""
                self.syncedLyrics = []
            }
            return
        }

        let effectiveDuration = duration > 0 ? duration : self.songDuration
        let durationBucket = effectiveDuration > 10 ? Int(round(effectiveDuration / 5.0)) : 0
        let trackKey = "\(trimmedTitle.lowercased())|\(trimmedArtist.lowercased())|\(durationBucket)"
        if trackKey == lastFetchedLyricsKey && (!syncedLyrics.isEmpty || !currentLyrics.isEmpty || isFetchingLyrics) {
            return
        }
        lastFetchedLyricsKey = trackKey
        lastFetchedLyricsDuration = effectiveDuration

        if let cached = lyricsCache[trackKey] {
            lyricsFetchTask?.cancel()
            DispatchQueue.main.async {
                self.isFetchingLyrics = false
                self.currentLyrics = cached.plain
                self.syncedLyrics = cached.synced
            }
            return
        }

        lyricsFetchTask?.cancel()

        lyricsFetchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let retryDelays: [UInt64] = [0, 1_500_000_000, 5_000_000_000]
            for (attempt, delayNs) in retryDelays.enumerated() {
                if delayNs > 0 {
                    try? await Task.sleep(nanoseconds: delayNs)
                    guard !Task.isCancelled, self.lastFetchedLyricsKey == trackKey else { return }
                }

                let fetchStart = ProcessInfo.processInfo.systemUptime
                if attempt == 0 {
                    self.isFetchingLyrics = true
                    self.currentLyrics = ""
                    self.syncedLyrics = []
                }

                let resolved = await self.fetchLyricsTripleEngine(
                    bundleIdentifier: bundleIdentifier,
                    title: trimmedTitle,
                    artist: trimmedArtist,
                    duration: effectiveDuration
                )
                let fetchEnd = ProcessInfo.processInfo.systemUptime
                RuntimeDiagnostics.shared.recordModuleExecution(
                    id: "music.lyrics",
                    displayName: "音乐歌词匹配",
                    localMs: nil,
                    totalMs: (fetchEnd - fetchStart) * 1000.0,
                    includesExternalWait: true
                )

                guard !Task.isCancelled, self.lastFetchedLyricsKey == trackKey else { return }

                if let resolved {
                    self.lyricsCache[trackKey] = resolved
                    self.currentLyrics = resolved.plain
                    self.syncedLyrics = resolved.synced
                    self.isFetchingLyrics = false
                    return
                }

                if attempt == 0 {
                    // Stop showing "正在匹配歌词…" while waiting for background retry
                    self.isFetchingLyrics = false
                }
            }

            // Last-resort fallback: Apple Music plain lyrics if playing from Apple Music
            if let bundleIdentifier, bundleIdentifier.contains("com.apple.Music"),
               !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music").isEmpty {
                let script = """
                tell application \"Music\"
                    if it is running and (player state is playing or player state is paused) then
                        try
                            set l to lyrics of current track
                            if l is missing value then return \"\"
                            return l
                        on error
                            return \"\"
                        end try
                    end if
                end tell
                """
                if let result = try? await AppleScriptHelper.execute(script),
                   let str = result.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !str.isEmpty,
                   !Task.isCancelled, self.lastFetchedLyricsKey == trackKey {
                    let fallback = CachedLyrics(plain: str, synced: [])
                    self.lyricsCache[trackKey] = fallback
                    self.currentLyrics = str
                    self.syncedLyrics = []
                    self.isFetchingLyrics = false
                    return
                }
            }

            guard !Task.isCancelled, self.lastFetchedLyricsKey == trackKey else { return }
            self.currentLyrics = ""
            self.syncedLyrics = []
            self.isFetchingLyrics = false
        }
    }

    struct LyricCandidate {
        let plain: String
        let synced: [(time: Double, text: String)]
        let score: Double
    }

    static func cleanedTitleForSearch(_ title: String) -> String {
        var s = title
        let patterns = [
            #"\s*[\(\[（【](?:feat\.?|ft\.?|live|remaster(?:ed)?|version|ver\.?|explicit|official|纯享|现场|伴奏)[^\)\]）】]*[\)\]）】]"#,
            #"\s*-\s*(?:remaster(?:ed)?|live|single|radio edit).*$"#
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let range = NSRange(s.startIndex..., in: s)
                s = regex.stringByReplacingMatches(in: s, range: range, withTemplate: "")
            }
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func primaryArtistName(_ artist: String) -> String {
        let separators = CharacterSet(charactersIn: "/,&、;")
        return artist
            .components(separatedBy: separators)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? artist
    }

    static func candidateMatchScore(
        candTitle: String,
        candArtist: String,
        candDuration: Double?,
        targetTitle: String,
        targetArtist: String,
        targetDuration: Double,
        hasSynced: Bool
    ) -> Double {
        var score: Double = hasSynced ? 120 : 10
        let ct = candTitle.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let tt = targetTitle.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let ca = candArtist.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let ta = targetArtist.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let taPrimary = primaryArtistName(ta)

        if ct == tt {
            score += 55
        } else if ct.contains(tt) || tt.contains(ct) {
            score += 28
        } else {
            // Completely unrelated song title — heavily penalize so bogus lyrics are rejected
            score -= 90
        }

        if !ta.isEmpty {
            if ca == ta || ca == taPrimary {
                score += 55
            } else if ca.contains(taPrimary) || ta.contains(ca) {
                score += 32
            } else {
                score -= 25
            }
        }

        if targetDuration > 10, let cd = candDuration, cd > 10 {
            let diff = abs(cd - targetDuration)
            if diff <= 2.5 {
                score += 90
            } else if diff <= 6.0 {
                score += 45
            } else if diff <= 12.0 {
                score += 10
            } else {
                score -= 40
            }
        }

        // Penalize cover/DJ/remix/karaoke unless explicitly in the playing title
        let unwantedKeywords = ["dj", "remix", "翻唱", "伴奏", "instrumental", "karaoke", "治愈版", "钢琴版", "女生版", "男生版", "cover"]
        for kw in unwantedKeywords {
            if ct.contains(kw) && !tt.contains(kw) {
                score -= 70
            }
        }

        return score
    }

    /// Strips invisible Unicode format/control characters (such as U+2062 used by some NetEase uploads)
    /// so UI labels fall back cleanly instead of showing blank space.
    static func visibleDisplayText(_ raw: String) -> String {
        let filtered = raw.unicodeScalars.filter { scalar in
            let cat = scalar.properties.generalCategory
            return cat != .format && cat != .control && cat != .unassigned
        }
        return String(String.UnicodeScalarView(filtered)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func fetchLyricsTripleEngine(bundleIdentifier: String?, title: String, artist: String, duration: TimeInterval) async -> CachedLyrics? {
        // Priority 0: For NetEase Cloud Music, read exact songId from its local historyTracks SQLite DB
        // (read-only, <1ms). Solves invisible-character titles (e.g. U+2062), remixes, live/DJ covers with 100% accuracy.
        if (bundleIdentifier ?? "").lowercased().contains("com.netease.163music"),
           let exactHit = await Self.queryNetEaseDirectByLocalSongId(title: title, artist: artist, duration: duration) {
            return exactHit
        }

        // Skip text search when title contains only invisible characters
        guard !Self.visibleDisplayText(title).isEmpty else {
            return nil
        }

        async let lrclibResult = Self.queryLRCLIB(title: title, artist: artist, duration: duration)
        async let neteaseResult = Self.queryNetEase(title: title, artist: artist, duration: duration)
        async let kugouResult = Self.queryKugou(title: title, artist: artist, duration: duration)

        let candidates = await [lrclibResult, neteaseResult, kugouResult].compactMap { $0 }
        guard let best = candidates.max(by: { $0.score < $1.score }), best.score >= 55 else {
            return nil
        }
        return CachedLyrics(plain: best.plain, synced: best.synced)
    }

    static func queryNetEaseDirectByLocalSongId(title: String, artist: String, duration: TimeInterval) async -> CachedLyrics? {
        guard let songId = await XPCHelperClient.shared.resolveNetEaseSongId(title: title, duration: duration),
              !songId.isEmpty,
              let url = URL(string: "https://music.163.com/api/song/lyric?id=\(songId)&lv=1&tv=-1") else {
            return nil
        }

        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
        req.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
        req.setValue("appver=2.9.7; os=pc", forHTTPHeaderField: "Cookie")

        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let lrcObj = json["lrc"] as? [String: Any],
              let rawLrc = lrcObj["lyric"] as? String,
              !rawLrc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }

        let parsed = Self.parseLRC(rawLrc)
        if !parsed.isEmpty {
            let plainText = parsed.map(\.text).joined(separator: "\n")
            return CachedLyrics(plain: plainText, synced: parsed)
        }
        return CachedLyrics(plain: rawLrc, synced: [])
    }

    static func queryLRCLIB(title: String, artist: String, duration: TimeInterval) async -> LyricCandidate? {
        let simpleTitle = cleanedTitleForSearch(title)
        let mainArtist = primaryArtistName(artist)
        let queryTitle = simpleTitle.isEmpty ? title : simpleTitle

        func runSearch(includeArtist: Bool) async -> LyricCandidate? {
            var components = URLComponents(string: "https://lrclib.net/api/search")
            var queryItems = [URLQueryItem(name: "track_name", value: queryTitle)]
            if includeArtist && !mainArtist.isEmpty {
                queryItems.append(URLQueryItem(name: "artist_name", value: mainArtist))
            }
            components?.queryItems = queryItems

            guard let url = components?.url else { return nil }
            var req = URLRequest(url: url)
            req.timeoutInterval = 9
            req.setValue("BoringNotch-Custom/1.0", forHTTPHeaderField: "User-Agent")

            guard let (data, response) = try? await URLSession.shared.data(for: req),
                  let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let jsonArray = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
                  !jsonArray.isEmpty else {
                return nil
            }

            var best: LyricCandidate?
            for item in jsonArray.prefix(15) {
                let syncedRaw = (item["syncedLyrics"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let plainRaw = (item["plainLyrics"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !syncedRaw.isEmpty || !plainRaw.isEmpty else { continue }

                let parsed = syncedRaw.isEmpty ? [] : Self.parseLRC(syncedRaw)
                let candTitle = (item["trackName"] as? String) ?? ""
                let candArtist = (item["artistName"] as? String) ?? ""
                let candDuration = item["duration"] as? Double

                let score = candidateMatchScore(
                    candTitle: candTitle,
                    candArtist: candArtist,
                    candDuration: candDuration,
                    targetTitle: title,
                    targetArtist: artist,
                    targetDuration: duration,
                    hasSynced: !parsed.isEmpty
                )

                let candidate = LyricCandidate(
                    plain: plainRaw.isEmpty ? syncedRaw : plainRaw,
                    synced: parsed,
                    score: score
                )
                if best == nil || candidate.score > best!.score {
                    best = candidate
                }
            }
            return best
        }

        if let hit = await runSearch(includeArtist: true), hit.score >= 60 {
            return hit
        }
        // Fallback when artist alias differs (e.g. "Eason Chan" vs "陈奕迅", or Traditional vs Simplified)
        if !mainArtist.isEmpty {
            return await runSearch(includeArtist: false)
        }
        return nil
    }

    static func queryNetEase(title: String, artist: String, duration: TimeInterval) async -> LyricCandidate? {
        let simpleTitle = cleanedTitleForSearch(title)
        let mainArtist = primaryArtistName(artist)
        let keyword = mainArtist.isEmpty ? simpleTitle : "\(simpleTitle) \(mainArtist)"

        func fetchNetEaseSongs() async -> [[String: Any]] {
            // Primary: POST /api/cloudsearch/pc with PC cookie (avoids intermittent HTTP 406 throttling on /api/search/get/web)
            if let postURL = URL(string: "https://music.163.com/api/cloudsearch/pc") {
                var postReq = URLRequest(url: postURL)
                postReq.httpMethod = "POST"
                postReq.timeoutInterval = 9
                postReq.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
                postReq.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
                postReq.setValue("appver=2.9.7; os=pc", forHTTPHeaderField: "Cookie")
                postReq.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
                var form = URLComponents()
                form.queryItems = [
                    URLQueryItem(name: "s", value: keyword),
                    URLQueryItem(name: "type", value: "1"),
                    URLQueryItem(name: "limit", value: "10"),
                    URLQueryItem(name: "offset", value: "0")
                ]
                postReq.httpBody = (form.percentEncodedQuery ?? "").data(using: .utf8)

                if let (data, resp) = try? await URLSession.shared.data(for: postReq),
                   let http = resp as? HTTPURLResponse, http.statusCode == 200,
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let resultObj = json["result"] as? [String: Any],
                   let songs = resultObj["songs"] as? [[String: Any]],
                   !songs.isEmpty {
                    return songs
                }
            }

            // Fallback: legacy web search endpoint
            var searchComp = URLComponents(string: "https://music.163.com/api/search/get/web")
            searchComp?.queryItems = [
                URLQueryItem(name: "s", value: keyword),
                URLQueryItem(name: "type", value: "1"),
                URLQueryItem(name: "limit", value: "10")
            ]
            guard let searchURL = searchComp?.url else { return [] }
            var searchReq = URLRequest(url: searchURL)
            searchReq.timeoutInterval = 9
            searchReq.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
            searchReq.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
            searchReq.setValue("appver=2.9.7; os=pc", forHTTPHeaderField: "Cookie")

            guard let (searchData, searchResp) = try? await URLSession.shared.data(for: searchReq),
                  let http = searchResp as? HTTPURLResponse, http.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: searchData) as? [String: Any],
                  let resultObj = json["result"] as? [String: Any],
                  let songs = resultObj["songs"] as? [[String: Any]] else {
                return []
            }
            return songs
        }

        let songs = await fetchNetEaseSongs()
        guard !songs.isEmpty else { return nil }

        // Rank songs before querying lyrics endpoint (handles both cloudsearch ar/dt and legacy artists/duration)
        let rankedSongs: [(id: Int, score: Double)] = songs.compactMap { song in
            guard let id = song["id"] as? Int else { return nil }
            let sName = (song["name"] as? String) ?? ""
            let artistsArr = (song["ar"] as? [[String: Any]]) ?? (song["artists"] as? [[String: Any]]) ?? []
            let aName = artistsArr.compactMap { $0["name"] as? String }.joined(separator: "/")
            let durMs = (song["dt"] as? Double) ?? (song["duration"] as? Double)
            let durSec = durMs.map { $0 / 1000.0 }
            let sc = candidateMatchScore(
                candTitle: sName,
                candArtist: aName,
                candDuration: durSec,
                targetTitle: title,
                targetArtist: artist,
                targetDuration: duration,
                hasSynced: true
            )
            return (id: id, score: sc)
        }.sorted { $0.score > $1.score }

        for entry in rankedSongs.prefix(5) {
            guard entry.score >= 45 else { break }
            guard let lyricURL = URL(string: "https://music.163.com/api/song/lyric?id=\(entry.id)&lv=1&tv=-1") else { continue }
            var lyricReq = URLRequest(url: lyricURL)
            lyricReq.timeoutInterval = 8
            lyricReq.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
            lyricReq.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
            lyricReq.setValue("appver=2.9.7; os=pc", forHTTPHeaderField: "Cookie")

            guard let (lData, lResp) = try? await URLSession.shared.data(for: lyricReq),
                  let lHttp = lResp as? HTTPURLResponse, lHttp.statusCode == 200,
                  let lJson = try? JSONSerialization.jsonObject(with: lData) as? [String: Any],
                  let lrcDict = lJson["lrc"] as? [String: Any],
                  let rawLrc = lrcDict["lyric"] as? String,
                  !rawLrc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                continue
            }

            let parsed = Self.parseLRC(rawLrc)
            if !parsed.isEmpty {
                let plainText = parsed.map(\.text).joined(separator: "\n")
                return LyricCandidate(plain: plainText, synced: parsed, score: entry.score)
            }
        }
        return nil
    }

    static func queryKugou(title: String, artist: String, duration: TimeInterval) async -> LyricCandidate? {
        let simpleTitle = cleanedTitleForSearch(title)
        let mainArtist = primaryArtistName(artist)
        let keyword = mainArtist.isEmpty ? simpleTitle : "\(simpleTitle) \(mainArtist)"

        var searchComp = URLComponents(string: "https://krcs.kugou.com/search")
        var items = [
            URLQueryItem(name: "ver", value: "1"),
            URLQueryItem(name: "man", value: "yes"),
            URLQueryItem(name: "client", value: "mobi"),
            URLQueryItem(name: "keyword", value: keyword)
        ]
        if duration > 10 {
            items.append(URLQueryItem(name: "duration", value: String(Int(round(duration * 1000.0)))))
        }
        searchComp?.queryItems = items
        guard let searchURL = searchComp?.url else { return nil }

        var req = URLRequest(url: searchURL)
        req.timeoutInterval = 8
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")

        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = json["candidates"] as? [[String: Any]],
              !candidates.isEmpty else {
            return nil
        }

        let ranked: [(id: String, accesskey: String, score: Double)] = candidates.compactMap { item in
            guard let id = item["id"] as? String, !id.isEmpty,
                  let accesskey = item["accesskey"] as? String, !accesskey.isEmpty else {
                return nil
            }
            let cTitle = (item["song"] as? String) ?? ""
            let cArtist = (item["singer"] as? String) ?? ""
            let durMs = (item["duration"] as? Double) ?? Double((item["duration"] as? Int) ?? 0)
            let durSec: Double? = durMs > 1000 ? (durMs / 1000.0) : nil
            let sc = candidateMatchScore(
                candTitle: cTitle,
                candArtist: cArtist,
                candDuration: durSec,
                targetTitle: title,
                targetArtist: artist,
                targetDuration: duration,
                hasSynced: true
            )
            return (id: id, accesskey: accesskey, score: sc)
        }.sorted { $0.score > $1.score }

        for entry in ranked.prefix(3) {
            guard entry.score >= 50 else { break }
            var dlComp = URLComponents(string: "https://krcs.kugou.com/download")
            dlComp?.queryItems = [
                URLQueryItem(name: "ver", value: "1"),
                URLQueryItem(name: "client", value: "pc"),
                URLQueryItem(name: "id", value: entry.id),
                URLQueryItem(name: "accesskey", value: entry.accesskey),
                URLQueryItem(name: "fmt", value: "lrc"),
                URLQueryItem(name: "charset", value: "utf8")
            ]
            guard let dlURL = dlComp?.url else { continue }
            var dlReq = URLRequest(url: dlURL)
            dlReq.timeoutInterval = 8
            dlReq.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")

            guard let (dlData, dlResp) = try? await URLSession.shared.data(for: dlReq),
                  let dlHttp = dlResp as? HTTPURLResponse, dlHttp.statusCode == 200,
                  let dlJson = try? JSONSerialization.jsonObject(with: dlData) as? [String: Any],
                  let contentB64 = dlJson["content"] as? String,
                  let rawBytes = Data(base64Encoded: contentB64),
                  let rawLrc = String(data: rawBytes, encoding: .utf8),
                  !rawLrc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                continue
            }

            let parsed = Self.parseLRC(rawLrc)
            if !parsed.isEmpty {
                let plainText = parsed.map(\.text).joined(separator: "\n")
                return LyricCandidate(plain: plainText, synced: parsed, score: entry.score)
            }
        }
        return nil
    }

}
