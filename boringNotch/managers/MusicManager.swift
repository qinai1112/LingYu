//
//  MusicManager.swift
//  boringNotch
//
//  Created by Harsh Vardhan  Goswami  on 03/08/24.
//
import AppKit
import Combine
import Defaults
import SwiftUI

let defaultImage: NSImage = .init(
    systemSymbolName: "heart.fill",
    accessibilityDescription: "Album Art"
)!

class MusicManager: ObservableObject {
    // MARK: - Properties
    static let shared = MusicManager()
    private var cancellables = Set<AnyCancellable>()
    private var controllerCancellables = Set<AnyCancellable>()
    private var debounceIdleTask: Task<Void, Never>?

    // Helper to check if macOS has removed support for NowPlayingController
    public private(set) var isNowPlayingDeprecated: Bool = false
    private let mediaChecker = MediaChecker()

    // Active controller
    private var activeController: (any MediaControllerProtocol)?

    // Published properties for UI
    @Published var songTitle: String = "I'm Handsome"
    @Published var artistName: String = "Me"
    @Published var albumArt: NSImage = defaultImage
    @Published var isPlaying = false
    @Published var album: String = "Self Love"
    @Published var isPlayerIdle: Bool = true
    @Published var animations: BoringAnimations = .init()
    @Published var avgColor: NSColor = .white
    @Published var ambientGlowColor: NSColor = NSColor(srgbRed: 0.22, green: 0.74, blue: 0.97, alpha: 1.0)
    @Published var bundleIdentifier: String? = nil
    @Published var songDuration: TimeInterval = 0
    @Published var elapsedTime: TimeInterval = 0
    @Published var timestampDate: Date = .init()
    @Published var playbackRate: Double = 1
    @Published var isShuffled: Bool = false
    @Published var repeatMode: RepeatMode = .off
    @Published var volume: Double = 0.5
    @Published var volumeControlSupported: Bool = true
    @ObservedObject var coordinator = BoringViewCoordinator.shared
    @Published var usingAppIconForArtwork: Bool = false
    @Published var currentLyrics: String = ""
    @Published var isFetchingLyrics: Bool = false
    @Published var syncedLyrics: [(time: Double, text: String)] = []
    @Published var canFavoriteTrack: Bool = false
    @Published var isFavoriteTrack: Bool = false
    @Published var availableMediaSources: [MediaSourceSession] = []
    @Published var activeMediaSessionId: String = ""
    @Published var recentMediaApps: [ObservedMediaApp] = []

    struct ObservedMediaApp: Identifiable, Equatable {
        let id: String          // lowercased bundle identifier or name key
        let displayName: String
    }

    private struct CachedLyrics {
        let plain: String
        let synced: [(time: Double, text: String)]
    }
    var cachedItemCount: Int { lyricsCache.count }
    func purgeDerivedCache() { lyricsCache.removeAll() }
    private var lyricsCache: [String: CachedLyrics] = [:]
    private var lyricsFetchTask: Task<Void, Never>?
    private var lastFetchedLyricsKey: String = ""
    private var lastFetchedLyricsDuration: TimeInterval = 0

    private var artworkData: Data? = nil

    // Store last values at the time artwork was changed
    private var lastArtworkTitle: String = "I'm Handsome"
    private var lastArtworkArtist: String = "Me"
    private var lastArtworkAlbum: String = "Self Love"
    private var lastArtworkBundleIdentifier: String? = nil

    @Published var isFlipping: Bool = false
    private var flipWorkItem: DispatchWorkItem?

    @Published var isTransitioning: Bool = false
    private var transitionWorkItem: DispatchWorkItem?

    // MARK: - Initialization
    init() {
        // Listen for changes to the default controller preference
        NotificationCenter.default.publisher(for: Notification.Name.mediaControllerChanged)
            .sink { [weak self] _ in
                self?.setActiveControllerBasedOnPreference()
            }
            .store(in: &cancellables)

        // Immediately fetch or clear lyrics when user toggles enableLyrics in Settings
        Defaults.publisher(.enableLyrics)
            .dropFirst()
            .sink { [weak self] change in
                Task { @MainActor in
                    guard let self else { return }
                    if change.newValue {
                        self.lastFetchedLyricsKey = ""
                        self.fetchLyricsIfAvailable(
                            bundleIdentifier: self.bundleIdentifier,
                            title: self.songTitle,
                            artist: self.artistName,
                            duration: self.songDuration
                        )
                    } else {
                        self.lyricsFetchTask?.cancel()
                        self.lyricsFetchTask = nil
                        self.lastFetchedLyricsKey = ""
                        self.isFetchingLyrics = false
                        self.currentLyrics = ""
                        self.syncedLyrics = []
                    }
                }
            }
            .store(in: &cancellables)

        // Initialize deprecation check asynchronously
        Task { @MainActor in
            do {
                self.isNowPlayingDeprecated = try await self.mediaChecker.checkDeprecationStatus()
                print("Deprecation check completed: \(self.isNowPlayingDeprecated)")
            } catch {
                print("Failed to check deprecation status: \(error). Defaulting to false.")
                self.isNowPlayingDeprecated = false
            }
            
            // Initialize the active controller after deprecation check
            self.setActiveControllerBasedOnPreference()
        }
    }

    deinit {
        destroy()
    }
    
    public func destroy() {
        debounceIdleTask?.cancel()
        lyricsFetchTask?.cancel()
        cancellables.removeAll()
        controllerCancellables.removeAll()
        flipWorkItem?.cancel()
        transitionWorkItem?.cancel()

        // Release active controller
        activeController = nil
    }

    // MARK: - Setup Methods
    private func createController(for type: MediaControllerType) -> (any MediaControllerProtocol)? {
        // Cleanup previous controller
        if activeController != nil {
            controllerCancellables.removeAll()
            activeController = nil
        }

        let newController: (any MediaControllerProtocol)?

        switch type {
        case .nowPlaying:
            // Only create NowPlayingController if not deprecated on this macOS version
            if !self.isNowPlayingDeprecated {
                newController = NowPlayingController()
            } else {
                return nil
            }
        case .appleMusic:
            newController = AppleMusicController()
        case .spotify:
            newController = SpotifyController()
        case .youtubeMusic:
            newController = YouTubeMusicController()
        }

        // Set up state observation for the new controller
        if let controller = newController {
            controller.playbackStatePublisher
                .receive(on: DispatchQueue.main)
                .sink { [weak self] state in
                    guard let self = self,
                          self.activeController === controller else { return }
                    self.updateFromPlaybackState(state)
                }
                .store(in: &controllerCancellables)
        }

        return newController
    }

    private func setActiveControllerBasedOnPreference() {
        let preferredType = Defaults[.mediaController]
        print("Preferred Media Controller: \(preferredType)")

        // If NowPlaying is deprecated but that's the preference, use Apple Music instead
        let controllerType = (self.isNowPlayingDeprecated && preferredType == .nowPlaying)
            ? .appleMusic
            : preferredType

        if let controller = createController(for: controllerType) {
            setActiveController(controller)
        } else if controllerType != .appleMusic, let fallbackController = createController(for: .appleMusic) {
            // Fallback to Apple Music if preferred controller couldn't be created
            setActiveController(fallbackController)
        }
    }

    private func setActiveController(_ controller: any MediaControllerProtocol) {
        // Cancel any existing flip animation
        flipWorkItem?.cancel()

        // Set new active controller
        activeController = controller
        
        self.canFavoriteTrack = controller.supportsFavorite

        // Get current state from active controller
        forceUpdate()
    }

    // MARK: - Update Methods
    @MainActor
    private func updateFromPlaybackState(_ state: PlaybackState) {
        // Update identity metadata BEFORE toggling isPlaying / isPlayerIdle so SwiftUI never
        // evaluates a 1-frame hybrid state (e.g. Douyin playing with stale NetEase bundleIdentifier
        // causing a transient 3-capsule flash before snapping back to single-capsule).
        let previousBundle = self.bundleIdentifier
        let switchedToDifferentPausedSource = !state.isPlaying
            && !state.bundleIdentifier.isEmpty
            && previousBundle != nil
            && previousBundle != state.bundleIdentifier

        if state.bundleIdentifier != self.bundleIdentifier {
            self.bundleIdentifier = state.bundleIdentifier
            self.volumeControlSupported = activeController?.supportsVolumeControl ?? false
        }
        if state.title != self.songTitle {
            self.songTitle = state.title
        }
        if state.artist != self.artistName {
            self.artistName = state.artist
        }
        if state.album != self.album {
            self.album = state.album
        }
        if state.availableSources != self.availableMediaSources {
            self.availableMediaSources = state.availableSources
        }
        if state.activeSessionId != self.activeMediaSessionId {
            self.activeMediaSessionId = state.activeSessionId
        }

        // Check for playback state changes (playing/paused)
        if state.isPlaying != self.isPlaying {
            NSLog("Playback state changed: \(state.isPlaying ? "Playing" : "Paused")")
            withAnimation(.smooth) {
                self.isPlaying = state.isPlaying
                if switchedToDifferentPausedSource {
                    // Never flash a long-paused background music app when the foreground video app exits
                    self.debounceIdleTask?.cancel()
                    self.isPlayerIdle = true
                } else {
                    self.updateIdleState(state: state.isPlaying)
                }
            }

            if state.isPlaying && !state.title.isEmpty && !state.artist.isEmpty {
                self.updateSneakPeek()
            }
        } else if switchedToDifferentPausedSource && !self.isPlayerIdle {
            // Source fell back to a different already-paused app while waiting for idle debounce
            self.debounceIdleTask?.cancel()
            withAnimation(.smooth) {
                self.isPlayerIdle = true
            }
        }

        // Check for changes in track metadata using last artwork change values
        let titleChanged = state.title != self.lastArtworkTitle
        let artistChanged = state.artist != self.lastArtworkArtist
        let albumChanged = state.album != self.lastArtworkAlbum
        let bundleChanged = state.bundleIdentifier != self.lastArtworkBundleIdentifier

        // Check for artwork changes
        let artworkChanged = state.artwork != nil && state.artwork != self.artworkData
        let hasContentChange = titleChanged || artistChanged || albumChanged || artworkChanged || bundleChanged

        // Handle artwork and visual transitions for changed content
        if hasContentChange {
            self.triggerFlipAnimation()

            if artworkChanged, let artwork = state.artwork {
                self.updateArtwork(artwork)
            } else if state.artwork == nil {
                // Try to use app icon if no artwork but track changed
                if let appIconImage = AppIconAsNSImage(for: state.bundleIdentifier) {
                    self.usingAppIconForArtwork = true
                    self.updateAlbumArt(newAlbumArt: appIconImage)
                }
            }
            self.artworkData = state.artwork

            if artworkChanged || state.artwork == nil {
                // Update last artwork change values
                self.lastArtworkTitle = state.title
                self.lastArtworkArtist = state.artist
                self.lastArtworkAlbum = state.album
                self.lastArtworkBundleIdentifier = state.bundleIdentifier
            }

            // Only update sneak peek if there's actual content and something changed
            if !state.title.isEmpty && !state.artist.isEmpty && state.isPlaying {
                self.updateSneakPeek()
            }

            // Fetch lyrics when track identity changes (or if not yet fetched for this track)
            if titleChanged || artistChanged || bundleChanged || self.lastFetchedLyricsKey.isEmpty {
                self.fetchLyricsIfAvailable(
                    bundleIdentifier: state.bundleIdentifier,
                    title: state.title,
                    artist: state.artist,
                    duration: state.duration
                )
            }
        }

        let timeChanged = state.currentTime != self.elapsedTime
        let durationChanged = state.duration != self.songDuration
        let playbackRateChanged = state.playbackRate != self.playbackRate
        let shuffleChanged = state.isShuffled != self.isShuffled
        let repeatModeChanged = state.repeatMode != self.repeatMode
        let volumeChanged = state.volume != self.volume

        if timeChanged {
            self.elapsedTime = state.currentTime
        }

        if durationChanged {
            self.songDuration = state.duration
            // If lyrics were initially fetched before duration arrived (duration <= 10s), re-match with exact duration
            if state.duration > 10 && self.lastFetchedLyricsDuration <= 10 && !state.title.isEmpty {
                self.lastFetchedLyricsKey = ""
                self.fetchLyricsIfAvailable(
                    bundleIdentifier: state.bundleIdentifier,
                    title: state.title,
                    artist: state.artist,
                    duration: state.duration
                )
            }
        }

        if playbackRateChanged {
            self.playbackRate = state.playbackRate
        }
        
        if shuffleChanged {
            self.isShuffled = state.isShuffled
        }

        if repeatModeChanged {
            self.repeatMode = state.repeatMode
        }
        if state.isFavorite != self.isFavoriteTrack {
            self.isFavoriteTrack = state.isFavorite
        }
        
        if volumeChanged {
            self.volume = state.volume
        }
        
        self.timestampDate = state.lastUpdated
    }

    func toggleFavoriteTrack() {
        guard canFavoriteTrack else { return }
        // Toggle based on current state
        setFavorite(!isFavoriteTrack)
    }

    @MainActor
    private func toggleAppleMusicFavorite() async {
        let runningApps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music")
        guard !runningApps.isEmpty else { return }

        let script = """
        tell application \"Music\"
            if it is running then
                try
                    set loved of current track to (not loved of current track)
                    return loved of current track
                on error
                    return false
                end try
            else
                return false
            end if
        end tell
        """

        if let result = try? await AppleScriptHelper.execute(script) {
            let loved = result.booleanValue
            self.isFavoriteTrack = loved
            self.forceUpdate()
        }
    }

    func setFavorite(_ favorite: Bool) {
        guard canFavoriteTrack else { return }
        guard let controller = activeController else { return }

        Task { @MainActor in
            await controller.setFavorite(favorite)
            try? await Task.sleep(for: .milliseconds(150))
            await controller.updatePlaybackInfo()
        }
    }

    /// Placeholder dislike function
    func dislikeCurrentTrack() {
        setFavorite(false)
    }

    // MARK: - Lyrics (Dual Engine: LRCLIB + NetEase with Duration Matching & Music-Only Filter)

    private static let nonMusicLyricsBlockedTokens: [String] = [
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

    private static let musicPlayerAllowedTokens: [String] = [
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

    private static func shouldFetchLyrics(bundleIdentifier: String?, title: String, artist: String) -> Bool {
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

    private func fetchLyricsIfAvailable(bundleIdentifier: String?, title: String, artist: String, duration: TimeInterval = 0) {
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

    private struct LyricCandidate {
        let plain: String
        let synced: [(time: Double, text: String)]
        let score: Double
    }

    private static func cleanedTitleForSearch(_ title: String) -> String {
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

    private static func primaryArtistName(_ artist: String) -> String {
        let separators = CharacterSet(charactersIn: "/,&、;")
        return artist
            .components(separatedBy: separators)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? artist
    }

    private static func candidateMatchScore(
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

    private func fetchLyricsTripleEngine(bundleIdentifier: String?, title: String, artist: String, duration: TimeInterval) async -> CachedLyrics? {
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

    private static func queryNetEaseDirectByLocalSongId(title: String, artist: String, duration: TimeInterval) async -> CachedLyrics? {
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

    private static func queryLRCLIB(title: String, artist: String, duration: TimeInterval) async -> LyricCandidate? {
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

    private static func queryNetEase(title: String, artist: String, duration: TimeInterval) async -> LyricCandidate? {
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

    private static func queryKugou(title: String, artist: String, duration: TimeInterval) async -> LyricCandidate? {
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

    private func triggerFlipAnimation() {
        // Cancel any existing animation
        flipWorkItem?.cancel()

        // Create a new animation
        let workItem = DispatchWorkItem { [weak self] in
            self?.isFlipping = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                self?.isFlipping = false
            }
        }

        flipWorkItem = workItem
        DispatchQueue.main.async(execute: workItem)
    }

    private func updateArtwork(_ artworkData: Data) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }

            if let artworkImage = NSImage(data: artworkData) {
                DispatchQueue.main.async { [weak self] in
                    self?.usingAppIconForArtwork = false
                    self?.updateAlbumArt(newAlbumArt: artworkImage)
                }
            }
        }
    }

    private func updateIdleState(state: Bool) {
        if state {
            isPlayerIdle = false
            debounceIdleTask?.cancel()
        } else {
            debounceIdleTask?.cancel()
            debounceIdleTask = Task { [weak self] in
                guard let self = self else { return }
                try? await Task.sleep(for: .seconds(Defaults[.waitInterval]))
                withAnimation {
                    self.isPlayerIdle = !self.isPlaying
                }
            }
        }
    }

    private var workItem: DispatchWorkItem?

    func updateAlbumArt(newAlbumArt: NSImage) {
        workItem?.cancel()
        withAnimation(.smooth) {
            self.albumArt = newAlbumArt
            if Defaults[.coloredSpectrogram] {
                self.calculateAverageColor()
            }
            if Defaults[.enableAlbumAmbientGlow] {
                self.extractAmbientGlowColor(from: newAlbumArt)
            }
        }
    }

    // MARK: - Playback Position Estimation
    public func estimatedPlaybackPosition(at date: Date = Date()) -> TimeInterval {
        let maxDuration = max(0, songDuration)
        guard isPlaying, playbackRate > 0 else {
            return maxDuration > 0 ? min(max(0, elapsedTime), maxDuration) : max(0, elapsedTime)
        }

        let timeDifference = max(0, date.timeIntervalSince(timestampDate))
        let estimated = elapsedTime + (timeDifference * playbackRate)
        if maxDuration > 0 {
            return min(max(0, estimated), maxDuration)
        }
        return max(0, estimated)
    }

    func calculateAverageColor() {
        albumArt.averageColor { [weak self] color in
            DispatchQueue.main.async {
                withAnimation(.smooth) {
                    self?.avgColor = color ?? .white
                }
            }
        }
    }

    /// Background 16x16 downsampled HSV saturation-weighted dominant color extraction
    /// (filters dark/muddy-gray/blinding-white so dark-mode capsule glow always looks refined).
    func extractAmbientGlowColor(from image: NSImage? = nil) {
        let targetImage = image ?? albumArt
        var proposedRect = CGRect(origin: .zero, size: targetImage.size)
        guard let cgImage = targetImage.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil) else {
            return
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let color = Self.computePurifiedDominantColor(cgImage: cgImage)
            DispatchQueue.main.async {
                withAnimation(.easeInOut(duration: 0.45)) {
                    self?.ambientGlowColor = color
                }
            }
        }
    }

    private static func computePurifiedDominantColor(cgImage: CGImage) -> NSColor {
        let fallback = NSColor(srgbRed: 0.36, green: 0.72, blue: 0.96, alpha: 1.0)
        let dim = 16
        let bytesPerRow = dim * 4
        var buffer = [UInt8](repeating: 0, count: dim * bytesPerRow)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: &buffer,
                width: dim,
                height: dim,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else {
            return fallback
        }

        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: dim, height: dim))

        let binCount = 24
        var binWeight = [Double](repeating: 0, count: binCount)
        var binCos = [Double](repeating: 0, count: binCount)
        var binSin = [Double](repeating: 0, count: binCount)
        var binSat = [Double](repeating: 0, count: binCount)
        var binVal = [Double](repeating: 0, count: binCount)

        for i in stride(from: 0, to: buffer.count, by: 4) {
            let a = Double(buffer[i + 3]) / 255.0
            if a < 0.25 { continue }
            let r = min(1.0, Double(buffer[i]) / 255.0 / a)
            let g = min(1.0, Double(buffer[i + 1]) / 255.0 / a)
            let b = min(1.0, Double(buffer[i + 2]) / 255.0 / a)

            let maxC = max(r, max(g, b))
            let minC = min(r, min(g, b))
            let delta = maxC - minC
            let v = maxC
            let s = maxC > 0.001 ? (delta / maxC) : 0.0

            // Reject too-dark, muddy-gray, or blinding near-white pixels
            if v < 0.18 || s < 0.16 || (v > 0.94 && s < 0.22) { continue }

            var h: Double = 0
            if delta > 0.0001 {
                if maxC == r {
                    h = ((g - b) / delta).truncatingRemainder(dividingBy: 6.0)
                } else if maxC == g {
                    h = ((b - r) / delta) + 2.0
                } else {
                    h = ((r - g) / delta) + 4.0
                }
                h /= 6.0
                if h < 0 { h += 1.0 }
            }

            let weight = s * s * (0.4 + 0.6 * v)
            let idx = min(binCount - 1, Int(h * Double(binCount)))
            let angle = h * Double.pi * 2.0
            binWeight[idx] += weight
            binCos[idx] += cos(angle) * weight
            binSin[idx] += sin(angle) * weight
            binSat[idx] += s * weight
            binVal[idx] += v * weight
        }

        var bestIdx = -1
        var bestW = 0.0
        for i in 0..<binCount where binWeight[i] > bestW {
            bestW = binWeight[i]
            bestIdx = i
        }
        guard bestIdx >= 0, bestW > 0.01 else { return fallback }

        var avgAngle = atan2(binSin[bestIdx], binCos[bestIdx])
        if avgAngle < 0 { avgAngle += Double.pi * 2.0 }
        let finalH = avgAngle / (Double.pi * 2.0)
        let finalS = min(0.88, max(0.48, binSat[bestIdx] / bestW))
        let finalV = min(0.92, max(0.62, binVal[bestIdx] / bestW))
        return NSColor(calibratedHue: finalH, saturation: finalS, brightness: finalV, alpha: 1.0)
    }

    private func updateSneakPeek() {
        // When detached pop-out lyrics capsule is active, never widen or drop down the center island for music track changes
        if Defaults[.closedLyricsDisplayMode] == .detached {
            return
        }
        if isPlaying && Defaults[.enableSneakPeek] {
            if Defaults[.sneakPeekStyles] == .standard {
                coordinator.toggleSneakPeek(status: true, type: .music)
            } else {
                coordinator.toggleExpandingView(status: true, type: .music)
            }
        }
    }

    // MARK: - Public Methods for controlling playback
    func selectMediaSource(id: String) {
        guard let controller = activeController else { return }
        Task {
            await controller.selectMediaSource(id: id)
        }
    }

    func playPause() {
        Task {
            await activeController?.togglePlay()
        }
    }

    func play() {
        Task {
            await activeController?.play()
        }
    }

    func pause() {
        Task {
            await activeController?.pause()
        }
    }

    func toggleShuffle() {
        Task {
            await activeController?.toggleShuffle()
        }
    }

    func toggleRepeat() {
        Task {
            await activeController?.toggleRepeat()
        }
    }
    
    func togglePlay() {
        Task {
            await activeController?.togglePlay()
        }
    }

    func nextTrack() {
        Task {
            await activeController?.nextTrack()
        }
    }

    func previousTrack() {
        Task {
            await activeController?.previousTrack()
        }
    }

    func seek(to position: TimeInterval) {
        let clamped = max(0, songDuration > 0 ? min(position, songDuration) : position)
        DispatchQueue.main.async {
            self.elapsedTime = clamped
            self.timestampDate = Date()
        }
        Task {
            await activeController?.seek(to: clamped)
        }
    }
    func skip(seconds: TimeInterval) {
        let newPos = min(max(0, elapsedTime + seconds), songDuration)
        seek(to: newPos)
    }
    
    func setVolume(to level: Double) {
        if let controller = activeController {
            Task {
                await controller.setVolume(level)
            }
        }
    }
    func openMusicApp() {
        guard let bundleID = bundleIdentifier else {
            print("Error: appBundleIdentifier is nil")
            return
        }

        let workspace = NSWorkspace.shared
        if let appURL = workspace.urlForApplication(withBundleIdentifier: bundleID) {
            let configuration = NSWorkspace.OpenConfiguration()
            workspace.openApplication(at: appURL, configuration: configuration) { (app, error) in
                if let error = error {
                    print("Failed to launch app with bundle ID: \(bundleID), error: \(error)")
                } else {
                    print("Launched app with bundle ID: \(bundleID)")
                }
            }
        } else {
            print("Failed to find app with bundle ID: \(bundleID)")
        }
    }

    func forceUpdate() {
        // Request immediate update from the active controller
        Task { [weak self] in
            if self?.activeController?.isActive() == true {
                if let youtubeController = self?.activeController as? YouTubeMusicController {
                    await youtubeController.pollPlaybackState()
                } else {
                    await self?.activeController?.updatePlaybackInfo()
                }
            }
        }
    }
    
    
    func syncVolumeFromActiveApp() async {
        // Check if bundle identifier is valid and if the app is actually running
        guard let bundleID = bundleIdentifier, !bundleID.isEmpty,
              NSWorkspace.shared.runningApplications.contains(where: { $0.bundleIdentifier == bundleID }) else { return }
        
        var script: String?
        if bundleID == "com.apple.Music" {
            script = """
            tell application "Music"
                if it is running then
                    get sound volume
                else
                    return 50
                end if
            end tell
            """
        } else if bundleID == "com.spotify.client" {
            script = """
            tell application "Spotify"
                if it is running then
                    get sound volume
                else
                    return 50
                end if
            end tell
            """
        } else {
            // For unsupported apps, don't sync volume
            return
        }
        
        if let volumeScript = script,
           let result = try? await AppleScriptHelper.execute(volumeScript) {
            let volumeValue = result.int32Value
            let currentVolume = Double(volumeValue) / 100.0
            
            await MainActor.run {
                if abs(currentVolume - self.volume) > 0.01 {
                    self.volume = currentVolume
                }
            }
        }
    }
}
