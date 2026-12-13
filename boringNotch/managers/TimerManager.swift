//
//  TimerManager.swift
//  boringNotch
//
//  Single countdown timer + independent stopwatch with wall-clock accuracy,
//  disk persistence, semantic warning thresholds, and gentle completion chime.
//

import AppKit
import Combine
import Foundation
import SwiftUI

enum LingYuTimerMode: String, Codable, CaseIterable {
    case countdown
    case stopwatch

    var title: String {
        switch self {
        case .countdown: return "倒计时"
        case .stopwatch: return "秒表"
        }
    }
}

enum CountdownPhase: String, Codable, Equatable {
    case idle
    case running
    case paused
    case completed
}

enum StopwatchPhase: String, Codable, Equatable {
    case idle
    case running
    case paused
}

struct StopwatchLap: Identifiable, Codable, Equatable {
    let id: UUID
    let index: Int
    let lapDuration: TimeInterval
    let totalDuration: TimeInterval
    let timestamp: Date
}

private struct TimerPersistedState: Codable {
    var activeMode: LingYuTimerMode
    var countdownTotalDuration: TimeInterval
    var countdownRemainingSnapshot: TimeInterval
    var countdownTargetTimestamp: TimeInterval?
    var countdownPhase: CountdownPhase
    var stopwatchPhase: StopwatchPhase
    var stopwatchAccumulated: TimeInterval
    var stopwatchStartTimestamp: TimeInterval?
    var laps: [StopwatchLap]
}

@MainActor
final class TimerManager: ObservableObject {
    static let shared = TimerManager()

    static let presets: [(label: String, seconds: TimeInterval)] = [
        ("1分", 60),
        ("3分", 180),
        ("5分", 300),
        ("10分", 600),
        ("15分", 900),
        ("25分", 1500)
    ]

    @Published var activeMode: LingYuTimerMode = .countdown {
        didSet {
            if oldValue != activeMode {
                saveStateToDisk()
            }
        }
    }

    // Countdown
    @Published private(set) var countdownTotalDuration: TimeInterval = 300
    @Published private(set) var countdownRemainingSnapshot: TimeInterval = 300
    @Published private(set) var countdownTargetDate: Date? = nil
    @Published private(set) var countdownPhase: CountdownPhase = .idle

    // Independent Stopwatch
    @Published private(set) var stopwatchPhase: StopwatchPhase = .idle
    @Published private(set) var stopwatchAccumulated: TimeInterval = 0
    @Published private(set) var stopwatchStartDate: Date? = nil
    @Published private(set) var laps: [StopwatchLap] = []

    /// Keeps the floating notch open while editing custom H/M/S inputs.
    @Published var wantsKeyboardFocus: Bool = false

    /// Incremented whenever the user picks a preset or custom duration (triggers spring-fill animation).
    @Published private(set) var presetSelectionPulse: Int = 0

    /// Tracks warning/critical transitions for closed-notch and tab indicator reactivity without 60Hz publish storms.
    @Published private(set) var liveVisualBucket: Int = 0

    private var watchTimer: Timer?
    private var alarmTimer: Timer?
    private var alarmRingsRemaining: Int = 0

    private var stateFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("boringNotch/timer_state.json")
    }

    private init() {
        loadStateFromDisk()
        updateWatchTimerState()
    }

    // MARK: - Focus Management

    func releaseKeyboardFocus(reactivateFrontmostApp: Bool = false) {
        var notchWasKey = false
        for window in NSApp.windows where window is BoringNotchSkyLightWindow || window is BoringNotchWindow {
            if window.isKeyWindow {
                notchWasKey = true
            }
            if window.firstResponder is NSTextView || window.firstResponder is NSTextField {
                window.makeFirstResponder(nil)
            }
        }
        if wantsKeyboardFocus {
            wantsKeyboardFocus = false
        }
        if reactivateFrontmostApp && notchWasKey {
            if let frontApp = NSWorkspace.shared.frontmostApplication,
               frontApp.bundleIdentifier != Bundle.main.bundleIdentifier {
                frontApp.activate()
            }
        }
    }

    // MARK: - Derived Real-Time Queries (Zero-overhead, evaluated at TimelineView date)

    var isCountdownRunning: Bool { countdownPhase == .running }
    var isCountdownPaused: Bool { countdownPhase == .paused }
    var isCountdownCompleted: Bool { countdownPhase == .completed }
    var isCountdownActive: Bool { countdownPhase != .idle }

    var isStopwatchRunning: Bool { stopwatchPhase == .running }
    var isStopwatchPaused: Bool { stopwatchPhase == .paused }
    var isStopwatchActive: Bool { stopwatchPhase != .idle }

    var hasRunningTimer: Bool {
        countdownPhase == .running || countdownPhase == .completed || stopwatchPhase == .running
    }

    var hasActiveTimer: Bool {
        isCountdownActive || isStopwatchActive
    }

    var hasBothActive: Bool {
        isCountdownActive && isStopwatchActive
    }

    var shouldShowClosedPill: Bool {
        hasActiveTimer
    }

    func countdownRemaining(at now: Date = Date()) -> TimeInterval {
        switch countdownPhase {
        case .running:
            guard let target = countdownTargetDate else { return max(0, countdownRemainingSnapshot) }
            return max(0, target.timeIntervalSince(now))
        case .paused, .idle:
            return max(0, countdownRemainingSnapshot)
        case .completed:
            return 0
        }
    }

    func countdownProgress(at now: Date = Date()) -> Double {
        guard countdownTotalDuration > 0 else { return 0 }
        if countdownPhase == .completed { return 0 }
        let rem = countdownRemaining(at: now)
        return min(1, max(0, rem / countdownTotalDuration))
    }

    func isCountdownCritical(at now: Date = Date()) -> Bool {
        guard countdownPhase == .running else { return false }
        let rem = countdownRemaining(at: now)
        return rem > 0 && rem <= 10.0
    }

    func isCountdownWarning(at now: Date = Date()) -> Bool {
        guard countdownPhase == .running else { return false }
        let rem = countdownRemaining(at: now)
        let threshold = max(10.0, min(60.0, countdownTotalDuration * 0.2))
        return rem > 10.0 && rem <= threshold
    }

    func stopwatchElapsed(at now: Date = Date()) -> TimeInterval {
        switch stopwatchPhase {
        case .running:
            guard let start = stopwatchStartDate else { return max(0, stopwatchAccumulated) }
            return max(0, stopwatchAccumulated + now.timeIntervalSince(start))
        case .paused:
            return max(0, stopwatchAccumulated)
        case .idle:
            return 0
        }
    }

    func stopwatchRingProgress(at now: Date = Date()) -> Double {
        let elapsed = stopwatchElapsed(at: now)
        if elapsed <= 0 { return 0 }
        return elapsed.truncatingRemainder(dividingBy: 60.0) / 60.0
    }

    func primaryClosedMode(at now: Date = Date()) -> LingYuTimerMode {
        if countdownPhase == .completed { return .countdown }
        if isCountdownCritical(at: now) { return .countdown }
        if isCountdownRunning && !isStopwatchRunning { return .countdown }
        if isStopwatchRunning && !isCountdownRunning { return .stopwatch }
        if isCountdownRunning && isStopwatchRunning { return activeMode }
        if isCountdownActive && !isStopwatchActive { return .countdown }
        if isStopwatchActive && !isCountdownActive { return .stopwatch }
        return activeMode
    }

    func semanticAccentColor(for mode: LingYuTimerMode, at now: Date = Date()) -> Color {
        switch mode {
        case .countdown:
            switch countdownPhase {
            case .completed:
                return Color(red: 0.94, green: 0.27, blue: 0.27) // Coral Red
            case .running:
                if isCountdownCritical(at: now) {
                    return Color(red: 0.94, green: 0.27, blue: 0.27) // Coral Red
                } else if isCountdownWarning(at: now) {
                    return Color(red: 0.96, green: 0.62, blue: 0.04) // Warm Amber
                } else {
                    return Color(red: 0.22, green: 0.74, blue: 0.97) // Sky Cyan
                }
            case .paused:
                return Color(red: 0.96, green: 0.62, blue: 0.04)
            case .idle:
                return Color(red: 0.22, green: 0.74, blue: 0.97)
            }
        case .stopwatch:
            switch stopwatchPhase {
            case .running:
                return Color(red: 0.20, green: 0.83, blue: 0.60) // Emerald Mint
            case .paused:
                return Color(red: 0.96, green: 0.62, blue: 0.04)
            case .idle:
                return Color(red: 0.20, green: 0.83, blue: 0.60)
            }
        }
    }

    var tabIndicatorColor: Color {
        let now = Date()
        if countdownPhase == .completed || isCountdownCritical(at: now) {
            return Color(red: 0.94, green: 0.27, blue: 0.27)
        }
        if isCountdownWarning(at: now) {
            return Color(red: 0.96, green: 0.62, blue: 0.04)
        }
        if isCountdownRunning {
            return Color(red: 0.22, green: 0.74, blue: 0.97)
        }
        if isStopwatchRunning {
            return Color(red: 0.20, green: 0.83, blue: 0.60)
        }
        return Color(red: 0.96, green: 0.62, blue: 0.04)
    }

    var fastestLapID: UUID? {
        guard laps.count >= 2 else { return nil }
        return laps.min(by: { $0.lapDuration < $1.lapDuration })?.id
    }

    var slowestLapID: UUID? {
        guard laps.count >= 2 else { return nil }
        return laps.max(by: { $0.lapDuration < $1.lapDuration })?.id
    }

    // MARK: - Formatting

    static func formatCountdown(_ seconds: TimeInterval) -> String {
        let clamped = max(0, Int(ceil(seconds - 0.001)))
        let h = clamped / 3600
        let m = (clamped % 3600) / 60
        let s = clamped % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    static func formatStopwatch(_ seconds: TimeInterval, includeCentiseconds: Bool = true) -> String {
        let clamped = max(0, seconds)
        let totalCentis = Int(clamped * 100.0)
        let centis = totalCentis % 100
        let totalSecs = totalCentis / 100
        let h = totalSecs / 3600
        let m = (totalSecs % 3600) / 60
        let s = totalSecs % 60
        if !includeCentiseconds {
            if h > 0 {
                return String(format: "%d:%02d:%02d", h, m, s)
            }
            return String(format: "%02d:%02d", m, s)
        }
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d.%02d", m, s, centis)
    }

    func closedPillDisplayText(at now: Date = Date()) -> String {
        let mode = primaryClosedMode(at: now)
        switch mode {
        case .countdown:
            if countdownPhase == .completed {
                return "时间到"
            }
            return Self.formatCountdown(countdownRemaining(at: now))
        case .stopwatch:
            return Self.formatStopwatch(stopwatchElapsed(at: now), includeCentiseconds: false)
        }
    }

    // MARK: - Countdown Controls

    func selectPreset(seconds: TimeInterval, autoStart: Bool = false) {
        let clamped = max(1, min(86399, seconds))
        stopAlarm()
        countdownTotalDuration = clamped
        countdownRemainingSnapshot = clamped
        countdownTargetDate = nil
        countdownPhase = .idle
        presetSelectionPulse += 1
        if autoStart {
            startCountdown()
        } else {
            updateWatchTimerState()
            saveStateToDisk()
        }
    }

    func setCustomDuration(hours: Int, minutes: Int, seconds: Int, autoStart: Bool = false) {
        let total = TimeInterval(max(0, hours) * 3600 + max(0, minutes) * 60 + max(0, seconds))
        guard total >= 1 else { return }
        selectPreset(seconds: total, autoStart: autoStart)
    }

    func startCountdown() {
        stopAlarm()
        let baseRemaining: TimeInterval
        if countdownPhase == .completed || countdownRemainingSnapshot <= 0.05 {
            baseRemaining = max(1, countdownTotalDuration)
        } else {
            baseRemaining = countdownRemainingSnapshot
        }
        countdownRemainingSnapshot = baseRemaining
        countdownTargetDate = Date().addingTimeInterval(baseRemaining)
        countdownPhase = .running
        updateWatchTimerState()
        saveStateToDisk()
    }

    func pauseCountdown() {
        guard countdownPhase == .running else { return }
        countdownRemainingSnapshot = countdownRemaining(at: Date())
        countdownTargetDate = nil
        countdownPhase = .paused
        updateWatchTimerState()
        saveStateToDisk()
    }

    func toggleCountdown() {
        switch countdownPhase {
        case .running:
            pauseCountdown()
        case .idle, .paused, .completed:
            startCountdown()
        }
    }

    func resetCountdown() {
        stopAlarm()
        countdownTargetDate = nil
        countdownRemainingSnapshot = max(1, countdownTotalDuration)
        countdownPhase = .idle
        updateWatchTimerState()
        saveStateToDisk()
    }

    func extendCountdown(by extraSeconds: TimeInterval = 60) {
        let add = max(1, extraSeconds)
        stopAlarm()
        let now = Date()
        switch countdownPhase {
        case .running:
            let rem = countdownRemaining(at: now) + add
            countdownTotalDuration = max(countdownTotalDuration, rem)
            countdownRemainingSnapshot = rem
            countdownTargetDate = now.addingTimeInterval(rem)
        case .paused:
            let rem = countdownRemainingSnapshot + add
            countdownTotalDuration = max(countdownTotalDuration, rem)
            countdownRemainingSnapshot = rem
        case .completed:
            countdownTotalDuration = max(countdownTotalDuration, add)
            countdownRemainingSnapshot = add
            countdownTargetDate = now.addingTimeInterval(add)
            countdownPhase = .running
        case .idle:
            let rem = countdownTotalDuration + add
            countdownTotalDuration = min(86399, rem)
            countdownRemainingSnapshot = countdownTotalDuration
            presetSelectionPulse += 1
        }
        updateWatchTimerState()
        saveStateToDisk()
    }

    func dismissCompletedCountdown() {
        stopAlarm()
        countdownTargetDate = nil
        countdownRemainingSnapshot = max(1, countdownTotalDuration)
        countdownPhase = .idle
        updateWatchTimerState()
        saveStateToDisk()
    }

    // MARK: - Stopwatch Controls

    func toggleStopwatch() {
        switch stopwatchPhase {
        case .running:
            pauseStopwatch()
        case .idle, .paused:
            startStopwatch()
        }
    }

    func startStopwatch() {
        guard stopwatchPhase != .running else { return }
        stopwatchStartDate = Date()
        stopwatchPhase = .running
        updateWatchTimerState()
        saveStateToDisk()
    }

    func pauseStopwatch() {
        guard stopwatchPhase == .running else { return }
        stopwatchAccumulated = stopwatchElapsed(at: Date())
        stopwatchStartDate = nil
        stopwatchPhase = .paused
        updateWatchTimerState()
        saveStateToDisk()
    }

    func resetStopwatch() {
        stopwatchAccumulated = 0
        stopwatchStartDate = nil
        stopwatchPhase = .idle
        laps.removeAll()
        updateWatchTimerState()
        saveStateToDisk()
    }

    func recordLap() {
        guard stopwatchPhase == .running || stopwatchPhase == .paused else { return }
        let total = stopwatchElapsed(at: Date())
        let previousTotal = laps.first?.totalDuration ?? 0
        let lapDelta = max(0, total - previousTotal)
        let nextIndex = (laps.first?.index ?? 0) + 1
        let lap = StopwatchLap(
            id: UUID(),
            index: nextIndex,
            lapDuration: lapDelta,
            totalDuration: total,
            timestamp: Date()
        )
        laps.insert(lap, at: 0)
        if laps.count > 50 {
            laps = Array(laps.prefix(50))
        }
        saveStateToDisk()
    }

    // MARK: - Background Watchdog & Gentle Chime

    private func updateWatchTimerState() {
        let needsWatch = (countdownPhase == .running) || (stopwatchPhase == .running)
        if needsWatch {
            if watchTimer == nil {
                let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.handleWatchTick()
                    }
                }
                RunLoop.main.add(timer, forMode: .common)
                watchTimer = timer
            }
        } else {
            watchTimer?.invalidate()
            watchTimer = nil
        }
        refreshVisualBucket()
    }

    private func handleWatchTick() {
        let now = Date()
        if countdownPhase == .running {
            let rem = countdownRemaining(at: now)
            if rem <= 0.02 {
                triggerCountdownCompleted(playSound: true)
                return
            }
        }
        refreshVisualBucket()
    }

    private func refreshVisualBucket() {
        let now = Date()
        let bucket: Int
        if countdownPhase == .completed {
            bucket = 3
        } else if isCountdownCritical(at: now) {
            bucket = 2
        } else if isCountdownWarning(at: now) {
            bucket = 1
        } else {
            bucket = 0
        }
        if liveVisualBucket != bucket {
            liveVisualBucket = bucket
        }
    }

    private func triggerCountdownCompleted(playSound: Bool) {
        countdownRemainingSnapshot = 0
        countdownTargetDate = nil
        countdownPhase = .completed
        updateWatchTimerState()
        saveStateToDisk()
        if playSound {
            startGentleAlarm()
        }
    }

    private func startGentleAlarm() {
        stopAlarm()
        alarmRingsRemaining = 3
        playChimeOnce()
        alarmRingsRemaining -= 1
        guard alarmRingsRemaining > 0 else { return }
        let timer = Timer(timeInterval: 1.65, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.countdownPhase != .completed || self.alarmRingsRemaining <= 0 {
                    self.stopAlarm()
                    return
                }
                self.playChimeOnce()
                self.alarmRingsRemaining -= 1
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        alarmTimer = timer
    }

    private func stopAlarm() {
        alarmTimer?.invalidate()
        alarmTimer = nil
        alarmRingsRemaining = 0
    }

    private func playChimeOnce() {
        if let sound = NSSound(named: NSSound.Name("Glass")) ?? NSSound(named: NSSound.Name("Ping")) {
            sound.volume = 0.72
            sound.play()
        } else {
            NSSound.beep()
        }
    }

    // MARK: - Persistence

    private func saveStateToDisk() {
        let snapshot = TimerPersistedState(
            activeMode: activeMode,
            countdownTotalDuration: countdownTotalDuration,
            countdownRemainingSnapshot: countdownRemainingSnapshot,
            countdownTargetTimestamp: countdownTargetDate?.timeIntervalSince1970,
            countdownPhase: countdownPhase,
            stopwatchPhase: stopwatchPhase,
            stopwatchAccumulated: stopwatchAccumulated,
            stopwatchStartTimestamp: stopwatchStartDate?.timeIntervalSince1970,
            laps: laps
        )
        let url = stateFileURL
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(snapshot)
            try data.write(to: url, options: .atomic)
        } catch {
            NSLog("TimerManager save error: %@", error.localizedDescription)
        }
    }

    private func loadStateFromDisk() {
        let url = stateFileURL
        guard let data = try? Data(contentsOf: url),
              let state = try? JSONDecoder().decode(TimerPersistedState.self, from: data) else {
            return
        }
        activeMode = state.activeMode
        countdownTotalDuration = max(1, min(86399, state.countdownTotalDuration))
        countdownRemainingSnapshot = max(0, min(countdownTotalDuration, state.countdownRemainingSnapshot))
        stopwatchAccumulated = max(0, state.stopwatchAccumulated)
        laps = Array(state.laps.prefix(50))

        let now = Date()
        switch state.countdownPhase {
        case .running:
            if let ts = state.countdownTargetTimestamp {
                let target = Date(timeIntervalSince1970: ts)
                let rem = target.timeIntervalSince(now)
                if rem > 0.2 {
                    countdownTargetDate = target
                    countdownRemainingSnapshot = rem
                    countdownPhase = .running
                } else {
                    countdownTargetDate = nil
                    countdownRemainingSnapshot = 0
                    countdownPhase = .completed
                    // Only chime if it finished within the last 20 seconds
                    if rem > -20 {
                        startGentleAlarm()
                    }
                }
            } else {
                countdownPhase = .idle
                countdownRemainingSnapshot = countdownTotalDuration
            }
        case .paused:
            countdownTargetDate = nil
            countdownPhase = countdownRemainingSnapshot > 0 ? .paused : .idle
        case .completed:
            countdownTargetDate = nil
            countdownRemainingSnapshot = 0
            countdownPhase = .completed
        case .idle:
            countdownTargetDate = nil
            countdownRemainingSnapshot = countdownTotalDuration
            countdownPhase = .idle
        }

        switch state.stopwatchPhase {
        case .running:
            if let ts = state.stopwatchStartTimestamp {
                stopwatchStartDate = Date(timeIntervalSince1970: ts)
                stopwatchPhase = .running
            } else {
                stopwatchPhase = .idle
            }
        case .paused:
            stopwatchStartDate = nil
            stopwatchPhase = stopwatchAccumulated > 0 ? .paused : .idle
        case .idle:
            stopwatchStartDate = nil
            stopwatchPhase = .idle
        }
    }
}
