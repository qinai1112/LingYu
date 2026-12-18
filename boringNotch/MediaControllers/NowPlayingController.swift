//
//  NowPlayingController.swift
//  boringNotch
//
//  Created by Alexander on 2025-03-29.
//  Upgraded with multi-client MediaRemote bridge, music-app priority selection,
//  automatic fallback on pause, and targeted MRPlayerPath playback controls.
//

import AppKit
import Combine
import Defaults
import Foundation

final class NowPlayingController: ObservableObject, MediaControllerProtocol {
    func updatePlaybackInfo() async {
        await sendBridgeAction("refresh")
        await fetchFavoriteStateIfSupported()
    }

    // MARK: - Properties
    @Published private(set) var playbackState: PlaybackState = .init(
        bundleIdentifier: "com.apple.Music"
    )

    var playbackStatePublisher: AnyPublisher<PlaybackState, Never> {
        $playbackState.eraseToAnyPublisher()
    }

    var supportsVolumeControl: Bool {
        let bundleID = playbackState.bundleIdentifier
        return bundleID == "com.apple.Music" || bundleID == "com.spotify.client"
    }

    var supportsFavorite: Bool {
        let bundleID = playbackState.bundleIdentifier
        return bundleID == "com.apple.Music"
    }

    func setFavorite(_ favorite: Bool) async {
        let bundleID = playbackState.bundleIdentifier

        if bundleID == "com.apple.Music" {
            let runningApps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music")
            if !runningApps.isEmpty {
                let script = """
                tell application "Music"
                    try
                        set favorited of current track to \(favorite ? "true" : "false")
                    end try
                end tell
                """
                try? await AppleScriptHelper.executeVoid(script)
            }
        }

        try? await Task.sleep(for: .milliseconds(150))
        await updatePlaybackInfo()
    }

    // MARK: - Multi-Client State
    private struct ClientRecord {
        var pid: Int32
        var bundleIdentifier: String
        var displayName: String
        var title: String
        var artist: String
        var album: String
        var duration: Double
        var elapsedTime: Double
        var playbackRate: Double
        var lastUpdated: Date
        var isPlaying: Bool
        var isShuffled: Bool
        var repeatMode: RepeatMode
        var artworkData: Data?
        var volume: Double
        var isMusicApp: Bool
        var lastPlayingAt: Date

        var id: String { "pid:\(pid)" }
    }

    private let stateLock = NSLock()
    private var usingMultiClientBridge: Bool = false
    private var clientRecordsByPid: [Int32: ClientRecord] = [:]
    private var orderedPids: [Int32] = []
    private var lastSystemActivePid: Int32 = -1
    private var selectedPid: Int32 = 0
    private var pinnedSessionId: String? = nil
    private var pinnedWasPlaying: Bool = false

    // MARK: - Media Remote Functions (legacy fallback)
    private let mediaRemoteBundle: CFBundle
    private let MRMediaRemoteSendCommandFunction: @convention(c) (Int, AnyObject?) -> Void
    private let MRMediaRemoteSetElapsedTimeFunction: @convention(c) (Double) -> Void
    private let MRMediaRemoteSetShuffleModeFunction: @convention(c) (Int) -> Void
    private let MRMediaRemoteSetRepeatModeFunction: @convention(c) (Int) -> Void

    private var process: Process?
    private var stdinPipe: Pipe?
    private var pipeHandler: JSONLinesPipeHandler?
    private var streamTask: Task<Void, Never>?
    private var ignoredObserverCancellable: AnyCancellable?

    // MARK: - Initialization
    init?() {
        guard
            let bundle = CFBundleCreate(
                kCFAllocatorDefault,
                NSURL(fileURLWithPath: "/System/Library/PrivateFrameworks/MediaRemote.framework")),
            let MRMediaRemoteSendCommandPointer = CFBundleGetFunctionPointerForName(
                bundle, "MRMediaRemoteSendCommand" as CFString),
            let MRMediaRemoteSetElapsedTimePointer = CFBundleGetFunctionPointerForName(
                bundle, "MRMediaRemoteSetElapsedTime" as CFString),
            let MRMediaRemoteSetShuffleModePointer = CFBundleGetFunctionPointerForName(
                bundle, "MRMediaRemoteSetShuffleMode" as CFString),
            let MRMediaRemoteSetRepeatModePointer = CFBundleGetFunctionPointerForName(
                bundle, "MRMediaRemoteSetRepeatMode" as CFString)
        else { return nil }

        mediaRemoteBundle = bundle
        MRMediaRemoteSendCommandFunction = unsafeBitCast(
            MRMediaRemoteSendCommandPointer, to: (@convention(c) (Int, AnyObject?) -> Void).self)
        MRMediaRemoteSetElapsedTimeFunction = unsafeBitCast(
            MRMediaRemoteSetElapsedTimePointer, to: (@convention(c) (Double) -> Void).self)
        MRMediaRemoteSetShuffleModeFunction = unsafeBitCast(
            MRMediaRemoteSetShuffleModePointer, to: (@convention(c) (Int) -> Void).self)
        MRMediaRemoteSetRepeatModeFunction = unsafeBitCast(
            MRMediaRemoteSetRepeatModePointer, to: (@convention(c) (Int) -> Void).self)

        ignoredObserverCancellable = Defaults.publisher(.ignoredMediaApps)
            .dropFirst()
            .sink { [weak self] _ in
                Task { await self?.republishAfterIgnoreListChange() }
            }

        Task { await setupNowPlayingObserver() }
    }

    deinit {
        ignoredObserverCancellable?.cancel()
        streamTask?.cancel()

        if let stdinPipe = self.stdinPipe {
            try? stdinPipe.fileHandleForWriting.close()
        }
        if let pipeHandler = self.pipeHandler {
            Task { await pipeHandler.close() }
        }
        if let process = self.process {
            if process.isRunning {
                process.terminate()
                process.waitUntilExit()
            }
        }

        self.stdinPipe = nil
        self.process = nil
        self.pipeHandler = nil
    }

    private func republishAfterIgnoreListChange() async {
        let nextState: PlaybackState? = stateLock.withLock {
            guard usingMultiClientBridge else { return nil }
            return buildPublishedStateLocked()
        }
        if let nextState {
            await MainActor.run {
                self.playbackState = nextState
            }
        }
    }

    // MARK: - Multi-Source Selection
    func selectMediaSource(id: String) async {
        let nextState: PlaybackState? = stateLock.withLock {
            guard usingMultiClientBridge else { return nil }
            guard let target = clientRecordsByPid.values.first(where: { $0.id == id }) else { return nil }
            pinnedSessionId = target.id
            pinnedWasPlaying = target.isPlaying
            selectedPid = target.pid
            return buildPublishedStateLocked()
        }

        if let nextState {
            await MainActor.run {
                self.playbackState = nextState
            }
            await sendBridgeAction("refresh")
        }
    }

    // MARK: - Targeted Command Dispatch
    private func currentTargetInfo() -> (multi: Bool, pid: Int32, activePid: Int32, bundleId: String) {
        stateLock.withLock {
            let bid = selectedPid > 0 ? (clientRecordsByPid[selectedPid]?.bundleIdentifier ?? "") : ""
            return (usingMultiClientBridge, selectedPid, lastSystemActivePid, bid)
        }
    }

    private func currentTargetPid() -> (multi: Bool, pid: Int32) {
        stateLock.withLock { (usingMultiClientBridge, selectedPid) }
    }

    /// On macOS 15.4+ / 26.x, `mediaremoted` ignores target `MRPlayerPath` for unentitled
    /// callers and routes MediaRemote commands to the system active client (e.g. Douyin).
    /// When the user is viewing/controlling a background client (`selectedPid != lastSystemActivePid`),
    /// dispatch directly to that exact app via AppleScript (Music/Spotify) or unsandboxed XPC
    /// AXMenuBar control (NetEase Cloud Music, QQ Music, Kugou, IINA, VLC, etc.) with zero focus steal.
    private func dispatchTargetedBackgroundCommand(action: String) async -> Bool {
        let info = currentTargetInfo()
        guard info.multi, info.pid > 0, info.activePid > 0, info.pid != info.activePid else {
            return false
        }

        // Tier 1: Direct AppleScript for Apple Music & Spotify (background-safe, zero focus steal)
        if info.bundleId == "com.apple.Music" {
            let cmd: String? = {
                switch action {
                case "play": return "play"
                case "pause": return "pause"
                case "togglePlay": return "playpause"
                case "next": return "next track"
                case "previous": return "previous track"
                default: return nil
                }
            }()
            if let cmd, !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music").isEmpty {
                do {
                    try await AppleScriptHelper.executeVoid("tell application \"Music\" to \(cmd)")
                    Task { [weak self] in
                        try? await Task.sleep(for: .milliseconds(140))
                        await self?.sendBridgeAction("refresh")
                    }
                    return true
                } catch {}
            }
        } else if info.bundleId == "com.spotify.client" {
            let cmd: String? = {
                switch action {
                case "play": return "play"
                case "pause": return "pause"
                case "togglePlay": return "playpause"
                case "next": return "next track"
                case "previous": return "previous track"
                default: return nil
                }
            }()
            if let cmd, !NSRunningApplication.runningApplications(withBundleIdentifier: "com.spotify.client").isEmpty {
                do {
                    try await AppleScriptHelper.executeVoid("tell application \"Spotify\" to \(cmd)")
                    Task { [weak self] in
                        try? await Task.sleep(for: .milliseconds(140))
                        await self?.sendBridgeAction("refresh")
                    }
                    return true
                } catch {}
            }
        }

        // Tier 2: Unsandboxed XPC AXUIElement menu-bar dispatch by exact PID
        let axOk = await XPCHelperClient.shared.triggerMediaMenuCommand(ownerPID: info.pid, action: action)
        if axOk {
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(140))
                await self?.sendBridgeAction("refresh")
            }
            return true
        }

        return false
    }

    private func writeBridgeJSON(_ payload: [String: Any]) -> Bool {
        guard let stdinPipe = self.stdinPipe,
              let data = try? JSONSerialization.data(withJSONObject: payload, options: []),
              var line = String(data: data, encoding: .utf8) else {
            return false
        }
        line.append("\n")
        guard let lineData = line.data(using: .utf8) else { return false }
        do {
            try stdinPipe.fileHandleForWriting.write(contentsOf: lineData)
            return true
        } catch {
            return false
        }
    }

    private func sendBridgeAction(_ action: String) async {
        let (isMulti, _) = currentTargetPid()
        guard isMulti else { return }
        _ = writeBridgeJSON(["action": action])
    }

    private func sendBridgeCommand(_ cmd: Int, extra: [String: Any] = [:]) -> Bool {
        let (isMulti, pid) = currentTargetPid()
        guard isMulti else { return false }
        var dict: [String: Any] = ["cmd": cmd]
        if pid > 0 {
            dict["pid"] = Int(pid)
        }
        for (k, v) in extra {
            dict[k] = v
        }
        return writeBridgeJSON(dict)
    }

    // MARK: - Protocol Implementation
    func play() async {
        if await dispatchTargetedBackgroundCommand(action: "play") { return }
        if !sendBridgeCommand(0) {
            MRMediaRemoteSendCommandFunction(0, nil)
        }
    }

    func pause() async {
        if await dispatchTargetedBackgroundCommand(action: "pause") { return }
        if !sendBridgeCommand(1) {
            MRMediaRemoteSendCommandFunction(1, nil)
        }
    }

    func togglePlay() async {
        if await dispatchTargetedBackgroundCommand(action: "togglePlay") { return }
        if !sendBridgeCommand(2) {
            MRMediaRemoteSendCommandFunction(2, nil)
        }
    }

    func nextTrack() async {
        if await dispatchTargetedBackgroundCommand(action: "next") { return }
        if !sendBridgeCommand(4) {
            MRMediaRemoteSendCommandFunction(4, nil)
        }
    }

    func previousTrack() async {
        if await dispatchTargetedBackgroundCommand(action: "previous") { return }
        if !sendBridgeCommand(5) {
            MRMediaRemoteSendCommandFunction(5, nil)
        }
    }

    func seek(to time: Double) async {
        let clampedTime = max(0, playbackState.duration > 0 ? min(time, playbackState.duration) : time)

        let bridgeSent = sendBridgeCommand(24, extra: ["position": clampedTime])
        if !bridgeSent {
            // Fallback: legacy mediaremote-adapter.pl seek <microseconds>
            let adapterOK = await runAdapterSeek(seconds: clampedTime)
            if !adapterOK {
                let bundleID = playbackState.bundleIdentifier
                if bundleID == "com.apple.Music",
                   !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music").isEmpty {
                    try? await AppleScriptHelper.executeVoid("tell application \"Music\" to set player position to \(clampedTime)")
                } else if bundleID == "com.spotify.client",
                          !NSRunningApplication.runningApplications(withBundleIdentifier: "com.spotify.client").isEmpty {
                    try? await AppleScriptHelper.executeVoid("tell application \"Spotify\" to set player position to \(clampedTime)")
                } else {
                    MRMediaRemoteSetElapsedTimeFunction(clampedTime)
                }
            }
        }

        // Optimistically update local state & cached record so slider & lyrics jump smoothly
        let now = Date()
        stateLock.withLock {
            if selectedPid > 0, var rec = clientRecordsByPid[selectedPid] {
                rec.elapsedTime = clampedTime
                rec.lastUpdated = now
                clientRecordsByPid[selectedPid] = rec
            }
        }
        await MainActor.run {
            var updated = self.playbackState
            updated.currentTime = clampedTime
            updated.lastUpdated = now
            self.playbackState = updated
        }
    }

    private func runAdapterSeek(seconds: Double) async -> Bool {
        guard let scriptURL = Bundle.main.url(forResource: "mediaremote-adapter", withExtension: "pl"),
              let frameworkPath = Bundle.main.privateFrameworksPath?.appending("/MediaRemoteAdapter.framework") else {
            return false
        }
        let micros = Int64((seconds * 1_000_000.0).rounded())

        return await Task.detached(priority: .userInitiated) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
            proc.arguments = [scriptURL.path, frameworkPath, "seek", String(micros)]
            proc.standardOutput = Pipe()
            proc.standardError = Pipe()
            do {
                try proc.run()
                proc.waitUntilExit()
                return proc.terminationStatus == 0
            } catch {
                return false
            }
        }.value
    }

    func isActive() -> Bool {
        return true
    }

    func toggleShuffle() async {
        let nextMode = playbackState.isShuffled ? 1 : 3
        let handled = await dispatchTargetedBackgroundCommand(action: "shuffle")
        if !handled && !sendBridgeCommand(26, extra: ["shuffleMode": nextMode]) {
            MRMediaRemoteSetShuffleModeFunction(nextMode)
        }
        await MainActor.run {
            var updated = self.playbackState
            updated.isShuffled.toggle()
            self.playbackState = updated
        }
    }

    func toggleRepeat() async {
        let newRepeatMode = (playbackState.repeatMode == .off) ? 3 : (playbackState.repeatMode.rawValue - 1)
        let handled = await dispatchTargetedBackgroundCommand(action: "repeat")
        if !handled && !sendBridgeCommand(25, extra: ["repeatMode": newRepeatMode]) {
            MRMediaRemoteSetRepeatModeFunction(newRepeatMode)
        }
        await MainActor.run {
            var updated = self.playbackState
            updated.repeatMode = RepeatMode(rawValue: newRepeatMode) ?? .off
            self.playbackState = updated
        }
    }

    func setVolume(_ level: Double) async {
        let clampedLevel = max(0.0, min(1.0, level))
        let volumePercentage = Int(clampedLevel * 100)

        let bundleID = playbackState.bundleIdentifier
        if !bundleID.isEmpty {
            if bundleID == "com.apple.Music" {
                let runningApps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music")
                if !runningApps.isEmpty {
                    let script = "tell application \"Music\" to set sound volume to \(volumePercentage)"
                    try? await AppleScriptHelper.executeVoid(script)
                }
            } else if bundleID == "com.spotify.client" {
                let runningApps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.spotify.client")
                if !runningApps.isEmpty {
                    let script = "tell application \"Spotify\" to set sound volume to \(volumePercentage)"
                    try? await AppleScriptHelper.executeVoid(script)
                }
            }
        }

        await MainActor.run {
            var updated = self.playbackState
            updated.volume = clampedLevel
            self.playbackState = updated
        }
    }

    // MARK: - Setup Methods
    private func setupNowPlayingObserver() async {
        // Primary: Multi-client LingYuMediaBridge (supports simultaneous clients, music priority, targeted commands)
        if let bridgeScriptURL = Bundle.main.url(forResource: "lingyu-media-bridge", withExtension: "pl"),
           let privateFrameworks = Bundle.main.privateFrameworksPath {
            let dylibPath = privateFrameworks.appending("/libLingYuMediaBridge.dylib")
            if FileManager.default.fileExists(atPath: dylibPath) {
                let launched = await launchMultiClientBridge(scriptURL: bridgeScriptURL, dylibPath: dylibPath)
                if launched { return }
            }
        }

        // Fallback: Original single-client mediaremote-adapter.pl
        await launchLegacySingleClientAdapter()
    }

    private func launchMultiClientBridge(scriptURL: URL, dylibPath: String) async -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = [scriptURL.path, dylibPath, "stream"]

        let pipeHandler = JSONLinesPipeHandler()
        let stdinPipe = Pipe()
        process.standardOutput = await pipeHandler.getPipe()
        process.standardInput = stdinPipe

        self.process = process
        self.pipeHandler = pipeHandler
        self.stdinPipe = stdinPipe

        do {
            try process.run()
            stateLock.withLock { usingMultiClientBridge = true }
            streamTask = Task { [weak self] in
                await self?.processMultiClientJSONStream()
            }
            return true
        } catch {
            NSLog("Failed to launch lingyu-media-bridge.pl: \(error.localizedDescription)")
            self.process = nil
            self.pipeHandler = nil
            self.stdinPipe = nil
            return false
        }
    }

    private func launchLegacySingleClientAdapter() async {
        let process = Process()
        guard
            let scriptURL = Bundle.main.url(forResource: "mediaremote-adapter", withExtension: "pl"),
            let frameworkPath = Bundle.main.privateFrameworksPath?.appending("/MediaRemoteAdapter.framework")
        else {
            assertionFailure("Could not find mediaremote-adapter.pl script or framework path")
            return
        }

        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = [scriptURL.path, frameworkPath, "stream"]

        let pipeHandler = JSONLinesPipeHandler()
        process.standardOutput = await pipeHandler.getPipe()

        self.process = process
        self.pipeHandler = pipeHandler
        stateLock.withLock { usingMultiClientBridge = false }

        do {
            try process.run()
            streamTask = Task { [weak self] in
                await self?.processLegacyJSONStream()
            }
        } catch {
            assertionFailure("Failed to launch mediaremote-adapter.pl: \(error)")
        }
    }

    // MARK: - Async Stream Processing
    private func processMultiClientJSONStream() async {
        guard let pipeHandler = self.pipeHandler else { return }

        await pipeHandler.readJSONLines(as: MultiClientSnapshot.self) { [weak self] snapshot in
            await self?.handleMultiClientSnapshot(snapshot)
        }
    }

    private func processLegacyJSONStream() async {
        guard let pipeHandler = self.pipeHandler else { return }

        await pipeHandler.readJSONLines(as: NowPlayingUpdate.self) { [weak self] update in
            await self?.handleLegacyAdapterUpdate(update)
        }
    }

    private static let isoFormatterWithFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoFormatterStandard: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static func parseISO8601Timestamp(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        return isoFormatterWithFractional.date(from: raw) ?? isoFormatterStandard.date(from: raw)
    }

    // MARK: - Multi-Client Snapshot Handling (Strategy B: Music App Priority + Auto-Fallback + Manual Pin)
    private func handleMultiClientSnapshot(_ snapshot: MultiClientSnapshot) async {
        let now = Date()

        let published: PlaybackState = stateLock.withLock {
            lastSystemActivePid = snapshot.activePid
            var nextRecords: [Int32: ClientRecord] = [:]
            var seenPids = Set<Int32>()

            for raw in snapshot.clients {
                guard raw.pid > 0 else { continue }
                seenPids.insert(raw.pid)

                let prev = clientRecordsByPid[raw.pid]
                let resolvedBundle: String = {
                    if let parent = raw.parentBundleIdentifier, !parent.isEmpty { return parent }
                    if let bid = raw.bundleIdentifier, !bid.isEmpty { return bid }
                    if let app = NSRunningApplication(processIdentifier: raw.pid),
                       let appBid = app.bundleIdentifier, !appBid.isEmpty {
                        return appBid
                    }
                    return prev?.bundleIdentifier ?? ""
                }()

                let resolvedName: String = {
                    if let dn = raw.displayName, !dn.isEmpty { return dn }
                    if let app = NSRunningApplication(processIdentifier: raw.pid),
                       let loc = app.localizedName, !loc.isEmpty {
                        return loc
                    }
                    if !resolvedBundle.isEmpty {
                        return resolvedBundle.components(separatedBy: ".").last ?? resolvedBundle
                    }
                    return prev?.displayName ?? "媒体"
                }()

                let title = raw.title ?? ""
                let artist = raw.artist ?? ""
                let album = raw.album ?? ""
                let duration = max(0, raw.duration ?? 0)
                let isPlaying = raw.playing ?? false
                let playbackRate = raw.playbackRate ?? (isPlaying ? 1.0 : 0.0)

                let parsedTs = Self.parseISO8601Timestamp(raw.timestamp)
                let effectiveTs = parsedTs.map { $0 > now ? now : $0 }

                var elapsed = max(0, raw.elapsedTime ?? 0)
                if duration > 0 {
                    elapsed = min(elapsed, duration)
                }

                let trackChanged = prev == nil || prev?.title != title || prev?.artist != artist
                let lastUpdated: Date
                if raw.elapsedTime != nil {
                    lastUpdated = effectiveTs ?? now
                } else if let prev, !trackChanged {
                    elapsed = prev.elapsedTime
                    lastUpdated = effectiveTs ?? prev.lastUpdated
                } else {
                    lastUpdated = effectiveTs ?? now
                }

                let artworkData: Data?
                if raw.artworkUnchanged == true {
                    artworkData = prev?.artworkData
                } else if let b64 = raw.artworkData, !b64.isEmpty {
                    artworkData = Data(base64Encoded: b64.trimmingCharacters(in: .whitespacesAndNewlines))
                } else {
                    artworkData = nil
                }

                let isShuffled: Bool = {
                    if let sh = raw.shuffleMode { return sh != 1 }
                    return prev?.isShuffled ?? false
                }()

                let repeatMode: RepeatMode = {
                    if let rp = raw.repeatMode { return RepeatMode(rawValue: rp) ?? .off }
                    return prev?.repeatMode ?? .off
                }()

                let isMusic = MusicManager.isDedicatedMusicApp(
                    bundleIdentifier: resolvedBundle,
                    displayName: resolvedName
                )

                let lastPlayingAt: Date
                if isPlaying {
                    lastPlayingAt = now
                } else if let prev {
                    lastPlayingAt = prev.lastPlayingAt
                } else {
                    lastPlayingAt = .distantPast
                }

                let record = ClientRecord(
                    pid: raw.pid,
                    bundleIdentifier: resolvedBundle,
                    displayName: resolvedName,
                    title: title,
                    artist: artist,
                    album: album,
                    duration: duration,
                    elapsedTime: elapsed,
                    playbackRate: playbackRate,
                    lastUpdated: lastUpdated,
                    isPlaying: isPlaying,
                    isShuffled: isShuffled,
                    repeatMode: repeatMode,
                    artworkData: artworkData,
                    volume: prev?.volume ?? 0.5,
                    isMusicApp: isMusic,
                    lastPlayingAt: lastPlayingAt
                )
                nextRecords[raw.pid] = record

                if !orderedPids.contains(raw.pid) {
                    orderedPids.append(raw.pid)
                }
            }

            orderedPids.removeAll { !seenPids.contains($0) }
            clientRecordsByPid = nextRecords

            let observedPairs = orderedPids.compactMap { pid -> (bundleIdentifier: String, displayName: String)? in
                guard let rec = nextRecords[pid] else { return nil }
                return (rec.bundleIdentifier, rec.displayName)
            }
            if !observedPairs.isEmpty {
                MusicManager.shared.recordObservedMediaApps(observedPairs)
            }

            return buildPublishedStateLocked()
        }

        await MainActor.run {
            self.playbackState = published
        }
    }

    private func buildPublishedStateLocked() -> PlaybackState {
        let allOrdered = orderedPids.compactMap { clientRecordsByPid[$0] }
            .filter { !MusicManager.isIgnoredMediaApp(bundleIdentifier: $0.bundleIdentifier, displayName: $0.displayName) }
        // Keep clients that were recently playing or currently selected/system-active even if
        // their title clears to "" on pause (e.g. Douyin desktop clears title when paused,
        // which otherwise drops it and forces an unwanted jump back to a long-paused music app).
        let meaningful = allOrdered.filter {
            !$0.title.isEmpty
                || $0.isPlaying
                || $0.pid == selectedPid
                || $0.pid == lastSystemActivePid
                || $0.lastPlayingAt > .distantPast
        }
        let candidates = meaningful.isEmpty ? allOrdered : meaningful

        guard !candidates.isEmpty else {
            selectedPid = 0
            pinnedSessionId = nil
            pinnedWasPlaying = false
            return PlaybackState(
                bundleIdentifier: "",
                isPlaying: false,
                title: "",
                artist: "",
                album: "",
                currentTime: 0,
                duration: 0,
                playbackRate: 0,
                isShuffled: false,
                repeatMode: .off,
                lastUpdated: Date(),
                artwork: nil,
                volume: 0.5,
                isFavorite: false,
                activeSessionId: "",
                availableSources: []
            )
        }

        // 1. Evaluate manual pin
        var chosen: ClientRecord? = nil
        if let pinId = pinnedSessionId {
            if let pinned = candidates.first(where: { $0.id == pinId }) {
                if pinned.isPlaying {
                    pinnedWasPlaying = true
                    chosen = pinned
                } else if pinnedWasPlaying && candidates.contains(where: { $0.id != pinId && $0.isPlaying }) {
                    // Pinned session was playing and just paused while another media is playing -> auto-fallback!
                    pinnedSessionId = nil
                    pinnedWasPlaying = false
                } else {
                    // User intentionally switched to a paused session (or nothing else is playing) -> keep pinned
                    chosen = pinned
                }
            } else {
                pinnedSessionId = nil
                pinnedWasPlaying = false
            }
        }

        // 2. Automatic Strategy B selection (Music App Priority + Playing always beats Paused)
        if chosen == nil {
            chosen = selectAutomaticRecord(
                candidates: candidates,
                systemActivePid: lastSystemActivePid,
                previousSelectedPid: selectedPid
            )
        }

        let winner = chosen ?? candidates[0]
        selectedPid = winner.pid

        // Build stable switcher list (music apps first, then remaining in arrival order)
        let sortedForUi = candidates.sorted { lhs, rhs in
            if lhs.isMusicApp != rhs.isMusicApp {
                return lhs.isMusicApp && !rhs.isMusicApp
            }
            let li = orderedPids.firstIndex(of: lhs.pid) ?? Int.max
            let ri = orderedPids.firstIndex(of: rhs.pid) ?? Int.max
            return li < ri
        }

        let sources: [MediaSourceSession] = sortedForUi.map { rec in
            MediaSourceSession(
                id: rec.id,
                pid: rec.pid,
                bundleIdentifier: rec.bundleIdentifier,
                displayName: rec.displayName,
                title: rec.title,
                artist: rec.artist,
                isPlaying: rec.isPlaying,
                isMusicApp: rec.isMusicApp,
                isSelected: rec.pid == winner.pid,
                isPinned: pinnedSessionId == rec.id
            )
        }

        return PlaybackState(
            bundleIdentifier: winner.bundleIdentifier,
            isPlaying: winner.isPlaying,
            title: winner.title,
            artist: winner.artist,
            album: winner.album,
            currentTime: winner.elapsedTime,
            duration: winner.duration,
            playbackRate: winner.playbackRate,
            isShuffled: winner.isShuffled,
            repeatMode: winner.repeatMode,
            lastUpdated: winner.lastUpdated,
            artwork: winner.artworkData,
            volume: winner.volume,
            isFavorite: (winner.bundleIdentifier == self.playbackState.bundleIdentifier && winner.title == self.playbackState.title)
                ? self.playbackState.isFavorite : false,
            activeSessionId: winner.id,
            availableSources: sources
        )
    }

    private func selectAutomaticRecord(
        candidates: [ClientRecord],
        systemActivePid: Int32,
        previousSelectedPid: Int32
    ) -> ClientRecord? {
        let playingMusic = candidates.filter { $0.isPlaying && $0.isMusicApp }
        if !playingMusic.isEmpty {
            if playingMusic.count == 1 { return playingMusic[0] }
            if let active = playingMusic.first(where: { $0.pid == systemActivePid }) {
                return active
            }
            return playingMusic.sorted { lhs, rhs in
                if lhs.lastPlayingAt != rhs.lastPlayingAt { return lhs.lastPlayingAt > rhs.lastPlayingAt }
                if lhs.pid == previousSelectedPid { return true }
                if rhs.pid == previousSelectedPid { return false }
                return false
            }.first
        }

        let playingOther = candidates.filter { $0.isPlaying && !$0.isMusicApp }
        if !playingOther.isEmpty {
            if playingOther.count == 1 { return playingOther[0] }
            if let active = playingOther.first(where: { $0.pid == systemActivePid }) {
                return active
            }
            return playingOther.sorted { lhs, rhs in
                if lhs.lastPlayingAt != rhs.lastPlayingAt { return lhs.lastPlayingAt > rhs.lastPlayingAt }
                if lhs.pid == previousSelectedPid { return true }
                if rhs.pid == previousSelectedPid { return false }
                return false
            }.first
        }

        // All candidates are paused: stay on whichever client was most recently playing or
        // currently selected (so pausing Douyin NEVER jumps back to a long-paused NetEase
        // and flashes the 3-capsule music layout).
        let paused = candidates.filter { !$0.isPlaying }
        guard !paused.isEmpty else { return nil }
        if paused.count == 1 { return paused[0] }

        return paused.sorted { lhs, rhs in
            let dt = lhs.lastPlayingAt.timeIntervalSince(rhs.lastPlayingAt)
            if abs(dt) > 0.5 {
                return lhs.lastPlayingAt > rhs.lastPlayingAt
            }
            if lhs.pid == previousSelectedPid && rhs.pid != previousSelectedPid { return true }
            if rhs.pid == previousSelectedPid && lhs.pid != previousSelectedPid { return false }
            if lhs.pid == systemActivePid && rhs.pid != systemActivePid { return true }
            if rhs.pid == systemActivePid && lhs.pid != systemActivePid { return false }
            if lhs.isMusicApp != rhs.isMusicApp { return lhs.isMusicApp }
            return false
        }.first
    }

    // MARK: - Legacy Single-Client Fallback Handler
    private func handleLegacyAdapterUpdate(_ update: NowPlayingUpdate) async {
        let payload = update.payload
        let diff = update.diff ?? false
        let now = Date()

        await MainActor.run {
            var newPlaybackState = PlaybackState(bundleIdentifier: self.playbackState.bundleIdentifier)

            newPlaybackState.title = payload.title ?? (diff ? self.playbackState.title : "")
            newPlaybackState.artist = payload.artist ?? (diff ? self.playbackState.artist : "")
            newPlaybackState.album = payload.album ?? (diff ? self.playbackState.album : "")
            newPlaybackState.duration = payload.duration ?? (diff ? self.playbackState.duration : 0)
            newPlaybackState.playbackRate = payload.playbackRate ?? (diff ? self.playbackState.playbackRate : 1.0)
            newPlaybackState.isPlaying = payload.playing ?? (diff ? self.playbackState.isPlaying : false)

            let trackChanged = (newPlaybackState.title != self.playbackState.title) || (newPlaybackState.artist != self.playbackState.artist)
            let parsedTimestamp = Self.parseISO8601Timestamp(payload.timestamp)
            let effectiveTimestamp: Date? = parsedTimestamp.map { $0 > now ? now : $0 }

            if let elapsedTime = payload.elapsedTime {
                newPlaybackState.currentTime = max(0, elapsedTime)
                newPlaybackState.lastUpdated = effectiveTimestamp ?? now
            } else if diff {
                if trackChanged {
                    newPlaybackState.currentTime = 0
                    newPlaybackState.lastUpdated = effectiveTimestamp ?? now
                } else if payload.playing == false && self.playbackState.isPlaying {
                    let dt = max(0, now.timeIntervalSince(self.playbackState.lastUpdated))
                    let rate = self.playbackState.playbackRate > 0 ? self.playbackState.playbackRate : 1.0
                    newPlaybackState.currentTime = max(0, self.playbackState.currentTime + (rate * dt))
                    newPlaybackState.lastUpdated = effectiveTimestamp ?? now
                } else if payload.playing == true && !self.playbackState.isPlaying {
                    newPlaybackState.currentTime = self.playbackState.currentTime
                    newPlaybackState.lastUpdated = effectiveTimestamp ?? now
                } else {
                    newPlaybackState.currentTime = self.playbackState.currentTime
                    newPlaybackState.lastUpdated = effectiveTimestamp ?? self.playbackState.lastUpdated
                }
            } else {
                newPlaybackState.currentTime = 0
                newPlaybackState.lastUpdated = effectiveTimestamp ?? now
            }

            if newPlaybackState.duration > 0 {
                newPlaybackState.currentTime = min(newPlaybackState.currentTime, newPlaybackState.duration)
            }

            if let shuffleMode = payload.shuffleMode {
                newPlaybackState.isShuffled = shuffleMode != 1
            } else if !diff {
                newPlaybackState.isShuffled = false
            } else {
                newPlaybackState.isShuffled = self.playbackState.isShuffled
            }
            if let repeatModeValue = payload.repeatMode {
                newPlaybackState.repeatMode = RepeatMode(rawValue: repeatModeValue) ?? .off
            } else if !diff {
                newPlaybackState.repeatMode = .off
            } else {
                newPlaybackState.repeatMode = self.playbackState.repeatMode
            }

            if let artworkDataString = payload.artworkData {
                newPlaybackState.artwork = Data(
                    base64Encoded: artworkDataString.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            } else if !diff {
                newPlaybackState.artwork = nil
            } else {
                newPlaybackState.artwork = self.playbackState.artwork
            }

            newPlaybackState.bundleIdentifier = (
                payload.parentApplicationBundleIdentifier ??
                payload.bundleIdentifier ??
                (diff ? self.playbackState.bundleIdentifier : "")
            )

            newPlaybackState.volume = payload.volume ?? (diff ? self.playbackState.volume : 0.5)

            self.playbackState = newPlaybackState
        }
    }

    private func fetchFavoriteStateIfSupported() async {
        let bundleID = playbackState.bundleIdentifier

        if bundleID == "com.apple.Music" {
            let runningApps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music")
            guard !runningApps.isEmpty else { return }

            let script = """
            tell application "Music"
                try
                    return favorited of current track
                on error
                    return false
                end try
            end tell
            """
            if let result = try? await AppleScriptHelper.execute(script) {
                await MainActor.run {
                    var updated = self.playbackState
                    updated.isFavorite = result.booleanValue
                    self.playbackState = updated
                }
            }
        }
    }
}

// MARK: - Multi-Client Bridge Models
struct MultiClientSnapshot: Codable {
    let activePid: Int32
    let clients: [MultiClientEntry]
}

struct MultiClientEntry: Codable {
    let pid: Int32
    let bundleIdentifier: String?
    let parentBundleIdentifier: String?
    let displayName: String?
    let playing: Bool?
    let playbackState: Int?
    let title: String?
    let artist: String?
    let album: String?
    let duration: Double?
    let elapsedTime: Double?
    let playbackRate: Double?
    let shuffleMode: Int?
    let repeatMode: Int?
    let timestamp: String?
    let artworkUnchanged: Bool?
    let artworkData: String?
}

// MARK: - Legacy Single-Client Adapter Models
struct NowPlayingUpdate: Codable {
    let payload: NowPlayingPayload
    let diff: Bool?
}

struct NowPlayingPayload: Codable {
    let title: String?
    let artist: String?
    let album: String?
    let duration: Double?
    let elapsedTime: Double?
    let shuffleMode: Int?
    let repeatMode: Int?
    let artworkData: String?
    let timestamp: String?
    let playbackRate: Double?
    let playing: Bool?
    let parentApplicationBundleIdentifier: String?
    let bundleIdentifier: String?
    let volume: Double?
}

actor JSONLinesPipeHandler {
    private let pipe: Pipe
    private let fileHandle: FileHandle
    private var buffer = ""

    init() {
        self.pipe = Pipe()
        self.fileHandle = pipe.fileHandleForReading
    }

    func getPipe() -> Pipe {
        return pipe
    }

    func readJSONLines<T: Decodable>(as type: T.Type, onLine: @escaping (T) async -> Void) async {
        do {
            try await self.processLines(as: type) { decodedObject in
                await onLine(decodedObject)
            }
        } catch {
            print("Error processing JSON stream: \(error)")
        }
    }

    private func processLines<T: Decodable>(as type: T.Type, onLine: @escaping (T) async -> Void) async throws {
        while true {
            let data = try await readData()
            guard !data.isEmpty else { break }

            if let chunk = String(data: data, encoding: .utf8) {
                buffer.append(chunk)

                while let range = buffer.range(of: "\n") {
                    let line = String(buffer[..<range.lowerBound])
                    buffer = String(buffer[range.upperBound...])

                    if !line.isEmpty {
                        await processJSONLine(line, as: type, onLine: onLine)
                    }
                }
            }
        }
    }

    private func processJSONLine<T: Decodable>(_ line: String, as type: T.Type, onLine: @escaping (T) async -> Void) async {
        guard let data = line.data(using: .utf8) else {
            return
        }
        do {
            let decodedObject = try JSONDecoder().decode(T.self, from: data)
            await onLine(decodedObject)
        } catch {
            // Ignore lines that can't be decoded
        }
    }

    private func readData() async throws -> Data {
        return try await withCheckedThrowingContinuation { continuation in
            fileHandle.readabilityHandler = { handle in
                let data = handle.availableData
                handle.readabilityHandler = nil
                continuation.resume(returning: data)
            }
        }
    }

    func close() async {
        do {
            fileHandle.readabilityHandler = nil
            try fileHandle.close()
            try pipe.fileHandleForWriting.close()
        } catch {
            print("Error closing pipe handler: \(error)")
        }
    }
}
