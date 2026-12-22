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
    @Published var playbackState: PlaybackState = .init(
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
    struct ClientRecord {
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

    let stateLock = NSLock()
    var usingMultiClientBridge: Bool = false
    var clientRecordsByPid: [Int32: ClientRecord] = [:]
    var orderedPids: [Int32] = []
    var lastSystemActivePid: Int32 = -1
    var selectedPid: Int32 = 0
    var pinnedSessionId: String? = nil
    var pinnedWasPlaying: Bool = false

    // MARK: - Media Remote Functions (legacy fallback)
    let mediaRemoteBundle: CFBundle
    let MRMediaRemoteSendCommandFunction: @convention(c) (Int, AnyObject?) -> Void
    let MRMediaRemoteSetElapsedTimeFunction: @convention(c) (Double) -> Void
    let MRMediaRemoteSetShuffleModeFunction: @convention(c) (Int) -> Void
    let MRMediaRemoteSetRepeatModeFunction: @convention(c) (Int) -> Void

    var process: Process?
    var stdinPipe: Pipe?
    var pipeHandler: JSONLinesPipeHandler?
    var streamTask: Task<Void, Never>?
    var ignoredObserverCancellable: AnyCancellable?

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

    func republishAfterIgnoreListChange() async {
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
    func currentTargetInfo() -> (multi: Bool, pid: Int32, activePid: Int32, bundleId: String) {
        stateLock.withLock {
            let bid = selectedPid > 0 ? (clientRecordsByPid[selectedPid]?.bundleIdentifier ?? "") : ""
            return (usingMultiClientBridge, selectedPid, lastSystemActivePid, bid)
        }
    }

    func currentTargetPid() -> (multi: Bool, pid: Int32) {
        stateLock.withLock { (usingMultiClientBridge, selectedPid) }
    }

    /// On macOS 15.4+ / 26.x, `mediaremoted` ignores target `MRPlayerPath` for unentitled
    /// callers and routes MediaRemote commands to the system active client (e.g. Douyin).
    /// When the user is viewing/controlling a background client (`selectedPid != lastSystemActivePid`),
    /// dispatch directly to that exact app via AppleScript (Music/Spotify) or unsandboxed XPC
    /// AXMenuBar control (NetEase Cloud Music, QQ Music, Kugou, IINA, VLC, etc.) with zero focus steal.
    func dispatchTargetedBackgroundCommand(action: String) async -> Bool {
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

    func writeBridgeJSON(_ payload: [String: Any]) -> Bool {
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

    func sendBridgeAction(_ action: String) async {
        let (isMulti, _) = currentTargetPid()
        guard isMulti else { return }
        _ = writeBridgeJSON(["action": action])
    }

    func sendBridgeCommand(_ cmd: Int, extra: [String: Any] = [:]) -> Bool {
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

    func runAdapterSeek(seconds: Double) async -> Bool {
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
    func setupNowPlayingObserver() async {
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

    func launchMultiClientBridge(scriptURL: URL, dylibPath: String) async -> Bool {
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

    func launchLegacySingleClientAdapter() async {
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
    func processMultiClientJSONStream() async {
        guard let pipeHandler = self.pipeHandler else { return }

        await pipeHandler.readJSONLines(as: MultiClientSnapshot.self) { [weak self] snapshot in
            await self?.handleMultiClientSnapshot(snapshot)
        }
    }

    func processLegacyJSONStream() async {
        guard let pipeHandler = self.pipeHandler else { return }

        await pipeHandler.readJSONLines(as: NowPlayingUpdate.self) { [weak self] update in
            await self?.handleLegacyAdapterUpdate(update)
        }
    }

    static let isoFormatterWithFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static let isoFormatterStandard: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func parseISO8601Timestamp(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        return isoFormatterWithFractional.date(from: raw) ?? isoFormatterStandard.date(from: raw)
    }

}
