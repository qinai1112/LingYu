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
    var cancellables = Set<AnyCancellable>()
    var controllerCancellables = Set<AnyCancellable>()
    var debounceIdleTask: Task<Void, Never>?

    // Helper to check if macOS has removed support for NowPlayingController
    public private(set) var isNowPlayingDeprecated: Bool = false
    let mediaChecker = MediaChecker()

    // Active controller
    var activeController: (any MediaControllerProtocol)?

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

    struct CachedLyrics {
        let plain: String
        let synced: [(time: Double, text: String)]
    }
    var cachedItemCount: Int { lyricsCache.count }
    func purgeDerivedCache() { lyricsCache.removeAll() }
    var lyricsCache: [String: CachedLyrics] = [:]
    var lyricsFetchTask: Task<Void, Never>?
    var lastFetchedLyricsKey: String = ""
    var lastFetchedLyricsDuration: TimeInterval = 0

    var artworkData: Data? = nil

    // Store last values at the time artwork was changed
    var lastArtworkTitle: String = "I'm Handsome"
    var lastArtworkArtist: String = "Me"
    var lastArtworkAlbum: String = "Self Love"
    var lastArtworkBundleIdentifier: String? = nil

    @Published var isFlipping: Bool = false
    var flipWorkItem: DispatchWorkItem?

    @Published var isTransitioning: Bool = false
    var transitionWorkItem: DispatchWorkItem?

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
    func createController(for type: MediaControllerType) -> (any MediaControllerProtocol)? {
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

    func setActiveControllerBasedOnPreference() {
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

    func setActiveController(_ controller: any MediaControllerProtocol) {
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
    func updateFromPlaybackState(_ state: PlaybackState) {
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
    func toggleAppleMusicFavorite() async {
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

    static func computePurifiedDominantColor(cgImage: CGImage) -> NSColor {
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

    func updateSneakPeek() {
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

    func triggerFlipAnimation() {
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

    func updateArtwork(_ artworkData: Data) {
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

    func updateIdleState(state: Bool) {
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

    var workItem: DispatchWorkItem?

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
}
