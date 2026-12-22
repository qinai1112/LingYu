import AppKit
import Combine
import Defaults
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 7. Home Mechanical Red-Orange Tomato Pomodoro Card (Fixed Top Baseline Alignment!)

struct HomePomodoroWidgetCard: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject private var timerManager = TimerManager.shared
    @ObservedObject private var coordinator = BoringViewCoordinator.shared
    @ObservedObject private var displayMonitor = SystemDisplayVisibilityMonitor.shared
    @Default(.notchExpandedSize) private var expandedSize
    @State private var nowDate: Date = Date()

    private let tomatoRed = Color(red: 0.95, green: 0.32, blue: 0.18)
    private let tomatoDeep = Color(red: 0.72, green: 0.16, blue: 0.10)
    private let stemGreen = Color(red: 0.28, green: 0.78, blue: 0.44)

    private var isTickingVisible: Bool {
        vm.notchState == .open
            && coordinator.currentView == .home
            && !displayMonitor.shouldPauseVisibleAnimations
            && timerManager.countdownPhase == .running
    }

    private func badgeText(for totalSeconds: TimeInterval) -> String {
        let total = max(1, Int(round(totalSeconds)))
        if total >= 60 && total % 60 == 0 {
            return "\(total / 60)m"
        }
        if total < 60 {
            return "\(total)s"
        }
        return "\(total / 60)m\(total % 60)s"
    }

    private func dialScaleLabel(for totalSeconds: TimeInterval) -> String {
        let mins = max(1, Int(round(totalSeconds / 60.0)))
        if mins >= 10 {
            return "\(max(1, mins - 5)) · \(mins) · \(mins + 5)"
        }
        return "\(max(1, mins - 1)) · \(mins) · \(mins + 1)"
    }

    var body: some View {
        // Directly synced with TimerManager's last selected countdown duration (25m / 5m / 3m / custom)!
        let displayedRemaining = timerManager.countdownRemaining(at: nowDate)
        let displayedDuration = timerManager.countdownTotalDuration
        let progress = timerManager.countdownProgress(at: nowDate)
        let isRunning = timerManager.countdownPhase == .running
        let isCompleted = timerManager.countdownPhase == .completed

        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.15, green: 0.09, blue: 0.08).opacity(0.96),
                    Color(red: 0.07, green: 0.06, blue: 0.07).opacity(0.96)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            RadialGradient(
                colors: [tomatoRed.opacity(isRunning ? 0.28 : 0.14), .clear],
                center: .center,
                startRadius: 4,
                endRadius: 95
            )

            // Strictly top-aligned at padding(11) so header aligns pixel-for-pixel with Notes, AI Quota & Clock!
            VStack(spacing: 4) {
                HStack(spacing: 4) {
                    Circle()
                        .fill(isCompleted ? Color.red : (isRunning ? tomatoRed : stemGreen))
                        .frame(width: 5.5, height: 5.5)
                    Text("番茄专注")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.90))
                    Spacer(minLength: 0)
                    Button {
                        let nextSec: TimeInterval = abs(displayedDuration - 1500) < 10 ? 300 : 1500
                        timerManager.selectPreset(seconds: nextSec, autoStart: false)
                        nowDate = Date()
                    } label: {
                        Text(badgeText(for: displayedDuration))
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(Color(red: 1.0, green: 0.62, blue: 0.44))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(tomatoRed.opacity(0.22)))
                    }
                    .buttonStyle(.plain)
                    .help("与计时器最后所选时长自动同步 · 点击快捷切换 25m / 5m")
                }

                let dialSize: CGFloat = expandedSize == .standard ? 60 : (expandedSize == .large ? 76 : 94)
                let ringSize: CGFloat = dialSize - 2
                let stemW: CGFloat = expandedSize == .standard ? 10 : (expandedSize == .large ? 12 : 14)
                let stemH: CGFloat = expandedSize == .standard ? 4 : 4.5
                let scaleFont: CGFloat = expandedSize == .standard ? 6.5 : (expandedSize == .large ? 7.5 : 8.5)
                let timerFont: CGFloat = expandedSize == .standard ? 13.5 : (expandedSize == .large ? 16.5 : 20)

                Spacer(minLength: 2)

                // Nook X inspired tactile mechanical tomato body with dynamic scale label matching synced timer duration
                ZStack {
                    Capsule()
                        .fill(stemGreen)
                        .frame(width: stemW, height: stemH)
                        .offset(y: -(dialSize * 0.5 + 1))

                    Circle()
                        .fill(
                            LinearGradient(
                                colors: [tomatoRed, tomatoDeep],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .frame(width: dialSize, height: dialSize)
                        .shadow(color: tomatoRed.opacity(isRunning ? 0.48 : 0.25), radius: 8, y: 2)

                    Circle()
                        .stroke(Color.white.opacity(0.18), lineWidth: expandedSize == .standard ? 2.5 : 3.0)
                        .frame(width: ringSize, height: ringSize)
                    Circle()
                        .trim(from: 0, to: max(0, min(1, 1.0 - progress)))
                        .stroke(Color.white.opacity(0.90), style: StrokeStyle(lineWidth: expandedSize == .standard ? 2.5 : 3.0, lineCap: .round))
                        .frame(width: ringSize, height: ringSize)
                        .rotationEffect(.degrees(-90))

                    VStack(spacing: 1) {
                        Text(dialScaleLabel(for: displayedDuration))
                            .font(.system(size: scaleFont, weight: .bold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.68))
                        Text(isCompleted ? "完成" : TimerManager.formatCountdown(displayedRemaining))
                            .font(.system(size: timerFont, weight: .heavy, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.white)
                            .contentTransition(.numericText())
                    }
                }
                .frame(height: dialSize + 4)
                .contentShape(Circle())
                .onTapGesture {
                    togglePomodoro()
                }

                Spacer(minLength: 2)

                // Compact bottom transport controls (Reset synced duration + Play/Pause)
                HStack(spacing: expandedSize == .standard ? 12 : 16) {
                    Button {
                        timerManager.resetCountdown()
                        nowDate = Date()
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: expandedSize == .standard ? 9.5 : 11, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.62))
                    }
                    .buttonStyle(.plain)
                    .help("重置当前计时时长")

                    Button {
                        togglePomodoro()
                    } label: {
                        Image(systemName: isRunning ? "pause.fill" : "play.fill")
                            .font(.system(size: expandedSize == .standard ? 10 : 11.5, weight: .bold))
                            .foregroundStyle(.white.opacity(0.92))
                    }
                    .buttonStyle(.plain)
                    .help(isRunning ? "暂停计时" : "开始计时")
                }
            }
            .padding(11)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: IslandStyle.radius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: IslandStyle.radius, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        stops: [
                            .init(color: tomatoRed.opacity(isRunning ? 0.56 : 0.32), location: 0.0),
                            .init(color: Color.white.opacity(0.06), location: 0.5),
                            .init(color: tomatoRed.opacity(isRunning ? 0.34 : 0.16), location: 1.0)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.95
                )
        )
        .onAppear { nowDate = Date() }
        .onChange(of: timerManager.countdownPhase) { _, _ in nowDate = Date() }
        .onChange(of: timerManager.countdownTotalDuration) { _, _ in nowDate = Date() }
        .onChange(of: timerManager.presetSelectionPulse) { _, _ in nowDate = Date() }
        .task(id: isTickingVisible) {
            guard isTickingVisible else { return }
            nowDate = Date()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { break }
                RuntimeDiagnostics.shared.recordTimerCallback()
                nowDate = Date()
            }
        }
    }

    private func togglePomodoro() {
        if timerManager.countdownPhase == .completed {
            timerManager.resetCountdown()
        } else {
            timerManager.toggleCountdown()
        }
        nowDate = Date()
    }
}
