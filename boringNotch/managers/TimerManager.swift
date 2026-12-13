//
//  TimerManager.swift
//  boringNotch
//
//  Countdown timer + Stopwatch manager for LingYu Dynamic Island.
//  - Zero idle cost: timer only ticks while countdown or stopwatch is actively running.
//  - Drift-free wall-clock calculation using target/start timestamps.
//  - Persists presets, active countdown target timestamp, and stopwatch laps to Application Support.
//

import AppKit
import Combine
import Foundation
import SwiftUI

enum LingYuTimerMode: String, Codable, Equatable {
    case countdown
    case stopwatch
}

struct StopwatchLap: Identifiable, Codable, Equatable {
    let id: UUID
    let index: Int
    let splitSeconds: TimeInterval
    let totalSeconds: TimeInterval
}

private struct PersistedTimerState: Codable {
    var mode: LingYuTimerMode
    var soundEnabled: Bool
    var countdownTotalSeconds: TimeInterval
    var countdownRemainingSeconds: TimeInterval
    var countdownEndUnix: Double?
    var presets: [Int]
    var stopwatchAccumulated: TimeInterval
    var stopwatchStartUnix: Double?
    var laps: [StopwatchLap]
}

@MainActor
final class TimerManager: ObservableObject {
    static let shared = TimerManager()

    static let defaultPresets: [Int] = [60, 300, 900, 1500, 2700]

    @Published var mode: LingYuTimerMode = .countdown {
        didSet { saveStateToDisk() }
    }
    @Published var soundEnabled: Bool = true {
        didSet { saveStateToDisk() }
    }

    // Countdown state
    @Published private(set) var countdownTotalSeconds: TimeInterval = 300
    @Published private(set) var countdownRemainingSeconds: TimeInterval = 300
    @Published private(set) var isCountdownRunning: Bool = false
    @Published private(set) var isCountdownCompleted: Bool = false
    @Published private(set) var presets: [Int] = TimerManager.defaultPresets

    // Stopwatch state
    @Published private(set) var stopwatchElapsedSeconds: TimeInterval = 0
    @Published private(set) var isStopwatchRunning: Bool = false
    @Published private(set) var laps: [StopwatchLap] = []

    // Focus flag so inline custom time input doesn't auto-close the notch
    @Published var wantsKeyboardFocus: Bool = false

    private var countdownEndDate: Date?
    private var stopwatchStartDate: Date?
    private var stopwatchAccumulated: TimeInterval = 0
    private var tickTimer: Timer?
    private var completionAutoDismissTask: Task<Void, Never>?

    private var stateFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("boringNotch/timer_state.json")
    }

    private init() {
        loadStateFromDisk()
        syncTickTimer()
    }

    // MARK: - Computed Properties

    var hasActiveTimer: Bool {
        isCountdownRunning || isStopwatchRunning || isCountdownCompleted
    }

    var shouldShowClosedBanner: Bool {
        isCountdownRunning || isStopwatchRunning || isCountdownCompleted
    }

    var isCountdownWarning: Bool {
        isCountdownRunning && countdownRemainingSeconds > 0 && countdownRemainingSeconds <= 10.0
    }

    var countdownProgress: Double {
        guard countdownTotalSeconds > 0 else { return 0 }
        return min(1.0, max(0.0, countdownRemainingSeconds / countdownTotalSeconds))
    }

    /// Compact string for header mini pill & closed notch banner
    var liveCompactText: String {
        if isCountdownCompleted {
            return "时间到"
        }
        if isCountdownRunning {
            return Self.formatCountdown(countdownRemainingSeconds)
        }
        if isStopwatchRunning {
            return Self.formatStopwatchCompact(stopwatchElapsedSeconds)
        }
        return ""
    }

    var formattedCountdown: String {
        Self.formatCountdown(countdownRemainingSeconds)
    }

    var formattedStopwatch: String {
        Self.formatStopwatchDetailed(stopwatchElapsedSeconds)
    }

    var fastestLapId: UUID? {
        guard laps.count >= 2 else { return nil }
        return laps.min(by: { $0.splitSeconds < $1.splitSeconds })?.id
    }

    var slowestLapId: UUID? {
        guard laps.count >= 2 else { return nil }
        return laps.max(by: { $0.splitSeconds < $1.splitSeconds })?.id
    }

    // MARK: - Countdown Actions

    func selectPreset(seconds: Int) {
        let clamped = max(1, min(seconds, 86_399))
        completionAutoDismissTask?.cancel()
        isCountdownCompleted = false
        isCountdownRunning = false
        countdownEndDate = nil
        countdownTotalSeconds = TimeInterval(clamped)
        countdownRemainingSeconds = TimeInterval(clamped)
        mode = .countdown
        syncTickTimer()
        saveStateToDisk()
    }

    func setCustomDuration(minutes: Int, seconds: Int, autoStart: Bool = false) {
        let total = max(1, min(minutes * 60 + seconds, 86_399))
        selectPreset(seconds: total)
        if autoStart {
            startCountdown()
        }
    }

    func adjustCountdown(by deltaSeconds: Int) {
        if isCountdownCompleted {
            isCountdownCompleted = false
            completionAutoDismissTask?.cancel()
            let next = max(10, deltaSeconds)
            countdownTotalSeconds = TimeInterval(next)
            countdownRemainingSeconds = TimeInterval(next)
            startCountdown()
            return
        }

        if isCountdownRunning, let end = countdownEndDate {
            let newRemaining = max(1, min(end.timeIntervalSinceNow + TimeInterval(deltaSeconds), 86_399))
            countdownEndDate = Date().addingTimeInterval(newRemaining)
            countdownRemainingSeconds = newRemaining
            if newRemaining > countdownTotalSeconds {
                countdownTotalSeconds = newRemaining
            }
        } else {
            let newVal = max(10, min(countdownRemainingSeconds + TimeInterval(deltaSeconds), 86_399))
            countdownRemainingSeconds = newVal
            countdownTotalSeconds = newVal
        }
        saveStateToDisk()
    }

    func toggleCountdown() {
        if isCountdownCompleted {
            resetCountdown()
            return
        }
        if isCountdownRunning {
            pauseCountdown()
        } else {
            startCountdown()
        }
    }

    func startCountdown() {
        completionAutoDismissTask?.cancel()
        isCountdownCompleted = false
        if countdownRemainingSeconds <= 0.05 {
            countdownRemainingSeconds = max(1, countdownTotalSeconds)
        }
        countdownEndDate = Date().addingTimeInterval(countdownRemainingSeconds)
        isCountdownRunning = true
        mode = .countdown
        syncTickTimer()
        saveStateToDisk()
    }

    func pauseCountdown() {
        if let end = countdownEndDate {
            countdownRemainingSeconds = max(0, end.timeIntervalSinceNow)
        }
        countdownEndDate = nil
        isCountdownRunning = false
        syncTickTimer()
        saveStateToDisk()
    }

    func resetCountdown() {
        completionAutoDismissTask?.cancel()
        isCountdownCompleted = false
        isCountdownRunning = false
        countdownEndDate = nil
        countdownRemainingSeconds = max(1, countdownTotalSeconds)
        syncTickTimer()
        saveStateToDisk()
    }

    func addOneMinute() {
        adjustCountdown(by: 60)
    }

    func dismissCompletion() {
        completionAutoDismissTask?.cancel()
        isCountdownCompleted = false
        countdownRemainingSeconds = max(1, countdownTotalSeconds)
        saveStateToDisk()
    }

    func toggleSound() {
        soundEnabled.toggle()
    }

    // MARK: - Stopwatch Actions

    func toggleStopwatch() {
        if isStopwatchRunning {
            pauseStopwatch()
        } else {
            startStopwatch()
        }
    }

    func startStopwatch() {
        stopwatchStartDate = Date()
        isStopwatchRunning = true
        mode = .stopwatch
        syncTickTimer()
        saveStateToDisk()
    }

    func pauseStopwatch() {
        if let start = stopwatchStartDate {
            stopwatchAccumulated += max(0, Date().timeIntervalSince(start))
            stopwatchElapsedSeconds = stopwatchAccumulated
        }
        stopwatchStartDate = nil
        isStopwatchRunning = false
        syncTickTimer()
        saveStateToDisk()
    }

    func recordLap() {
        let currentTotal = currentStopwatchElapsed()
        guard currentTotal > 0 else { return }
        let prevTotal = laps.first?.totalSeconds ?? 0
        let split = max(0, currentTotal - prevTotal)
        let lap = StopwatchLap(
            id: UUID(),
            index: laps.count + 1,
            splitSeconds: split,
            totalSeconds: currentTotal
        )
        laps.insert(lap, at: 0)
        if laps.count > 50 {
            laps = Array(laps.prefix(50))
        }
        saveStateToDisk()
    }

    func resetStopwatch() {
        isStopwatchRunning = false
        stopwatchStartDate = nil
        stopwatchAccumulated = 0
        stopwatchElapsedSeconds = 0
        laps.removeAll()
        syncTickTimer()
        saveStateToDisk()
    }

    // MARK: - Keyboard Focus Helper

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

    // MARK: - Tick Loop (Zero Idle Cost)

    private func syncTickTimer() {
        let needsTick = isCountdownRunning || isStopwatchRunning
        if !needsTick {
            tickTimer?.invalidate()
            tickTimer = nil
            return
        }

        let desiredInterval: TimeInterval = isStopwatchRunning ? 0.05 : 0.1
        if let existing = tickTimer, abs(existing.timeInterval - desiredInterval) < 0.01 {
            return
        }

        tickTimer?.invalidate()
        let timer = Timer(timeInterval: desiredInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.onTick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        tickTimer = timer
    }

    private func onTick() {
        if isCountdownRunning, let end = countdownEndDate {
            let rem = end.timeIntervalSinceNow
            if rem <= 0 {
                countdownRemainingSeconds = 0
                countdownEndDate = nil
                isCountdownRunning = false
                isCountdownCompleted = true
                playCompletionSound()
                scheduleCompletionAutoDismiss()
                saveStateToDisk()
                syncTickTimer()
            } else {
                countdownRemainingSeconds = rem
            }
        }

        if isStopwatchRunning {
            stopwatchElapsedSeconds = currentStopwatchElapsed()
        }
    }

    private func currentStopwatchElapsed() -> TimeInterval {
        if let start = stopwatchStartDate {
            return stopwatchAccumulated + max(0, Date().timeIntervalSince(start))
        }
        return stopwatchAccumulated
    }

    private func playCompletionSound() {
        guard soundEnabled else { return }
        if let sound = NSSound(named: NSSound.Name("Glass")) ?? NSSound(named: NSSound.Name("Ping")) {
            sound.play()
        } else {
            NSSound.beep()
        }
    }

    private func scheduleCompletionAutoDismiss() {
        completionAutoDismissTask?.cancel()
        completionAutoDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(25))
            guard !Task.isCancelled, let self, self.isCountdownCompleted else { return }
            self.dismissCompletion()
        }
    }

    // MARK: - Formatting

    static func formatCountdown(_ seconds: TimeInterval) -> String {
        let clamped = max(0, Int(ceil(seconds - 0.02)))
        let h = clamped / 3600
        let m = (clamped % 3600) / 60
        let s = clamped % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    static func formatStopwatchCompact(_ seconds: TimeInterval) -> String {
        let clamped = max(0, Int(seconds))
        let h = clamped / 3600
        let m = (clamped % 3600) / 60
        let s = clamped % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    static func formatStopwatchDetailed(_ seconds: TimeInterval) -> String {
        let clamped = max(0, seconds)
        let totalCentis = Int(clamped * 100)
        let cs = totalCentis % 100
        let totalSec = totalCentis / 100
        let s = totalSec % 60
        let m = (totalSec / 60) % 60
        let h = totalSec / 3600
        if h > 0 {
            return String(format: "%d:%02d:%02d.%02d", h, m, s, cs)
        }
        return String(format: "%02d:%02d.%02d", m, s, cs)
    }

    static func presetLabel(for seconds: Int) -> String {
        if seconds == 1500 { return "25m 番茄" }
        if seconds >= 3600 && seconds % 3600 == 0 {
            return "\(seconds / 3600)h"
        }
        if seconds >= 60 && seconds % 60 == 0 {
            return "\(seconds / 60)m"
        }
        return "\(seconds)s"
    }

    // MARK: - Persistence

    private func loadStateFromDisk() {
        guard let data = try? Data(contentsOf: stateFileURL),
              let state = try? JSONDecoder().decode(PersistedTimerState.self, from: data) else {
            return
        }

        mode = state.mode
        soundEnabled = state.soundEnabled
        countdownTotalSeconds = max(1, state.countdownTotalSeconds)
        if !state.presets.isEmpty {
            presets = state.presets
        }

        if let endUnix = state.countdownEndUnix {
            let endDate = Date(timeIntervalSince1970: endUnix)
            let rem = endDate.timeIntervalSinceNow
            if rem > 0.2 {
                countdownEndDate = endDate
                countdownRemainingSeconds = rem
                isCountdownRunning = true
            } else {
                countdownRemainingSeconds = countdownTotalSeconds
                isCountdownRunning = false
            }
        } else {
            countdownRemainingSeconds = max(0, min(state.countdownRemainingSeconds, countdownTotalSeconds))
            if countdownRemainingSeconds <= 0 {
                countdownRemainingSeconds = countdownTotalSeconds
            }
        }

        stopwatchAccumulated = max(0, state.stopwatchAccumulated)
        laps = Array(state.laps.prefix(50))
        if let startUnix = state.stopwatchStartUnix {
            stopwatchStartDate = Date(timeIntervalSince1970: startUnix)
            isStopwatchRunning = true
            stopwatchElapsedSeconds = currentStopwatchElapsed()
        } else {
            stopwatchElapsedSeconds = stopwatchAccumulated
        }
    }

    private func saveStateToDisk() {
        let state = PersistedTimerState(
            mode: mode,
            soundEnabled: soundEnabled,
            countdownTotalSeconds: countdownTotalSeconds,
            countdownRemainingSeconds: countdownRemainingSeconds,
            countdownEndUnix: isCountdownRunning ? countdownEndDate?.timeIntervalSince1970 : nil,
            presets: presets,
            stopwatchAccumulated: stopwatchAccumulated,
            stopwatchStartUnix: isStopwatchRunning ? stopwatchStartDate?.timeIntervalSince1970 : nil,
            laps: laps
        )
        let url = stateFileURL
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(state) {
            try? data.write(to: url, options: .atomic)
        }
    }
}
