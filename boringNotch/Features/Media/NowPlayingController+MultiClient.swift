import AppKit
import Combine
import Defaults
import Foundation

extension NowPlayingController {
    // MARK: - Multi-Client Snapshot Handling (Strategy B: Music App Priority + Auto-Fallback + Manual Pin)
    func handleMultiClientSnapshot(_ snapshot: MultiClientSnapshot) async {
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

    func buildPublishedStateLocked() -> PlaybackState {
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

    func selectAutomaticRecord(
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
    func handleLegacyAdapterUpdate(_ update: NowPlayingUpdate) async {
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

    func fetchFavoriteStateIfSupported() async {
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
