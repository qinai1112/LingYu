//
//  TimerContentView.swift
//  boringNotch
//
//  Dual-mode Timer (Countdown + Independent Stopwatch) embedded inside the
//  Calculator tab, plus closed-notch standalone & music-coexistence live views.
//

import AppKit
import SwiftUI

// MARK: - 60fps Liquid Progress Ring

struct TimerLiquidRing: View {
    let progress: Double // 0...1
    let accentColor: Color
    let isStopwatch: Bool
    let isRunning: Bool
    let isPulsing: Bool
    let isCompleted: Bool
    let size: CGFloat
    let lineWidth: CGFloat

    @State private var pulsePhase: Bool = false

    private var clampedProgress: Double {
        min(1, max(0, progress))
    }

    var body: some View {
        ZStack {
            // Soft outer heartbeat halo during last 10s or completion
            if isPulsing || isCompleted {
                Circle()
                    .stroke(accentColor.opacity(pulsePhase ? 0.42 : 0.08), lineWidth: lineWidth + 4)
                    .scaleEffect(pulsePhase ? 1.07 : 0.98)
                    .blur(radius: 3.5)
                    .animation(.easeInOut(duration: 0.5).repeatForever(autoreverses: true), value: pulsePhase)
            }

            // Subtle base track
            Circle()
                .stroke(Color.white.opacity(0.11), lineWidth: lineWidth)

            if isStopwatch {
                // Stopwatch: 60-second sweeping comet arc
                let arcStart = max(0, clampedProgress - 0.24)
                let sweepGradient = AngularGradient(
                    gradient: Gradient(colors: [
                        accentColor.opacity(0.08),
                        accentColor.opacity(0.65),
                        accentColor
                    ]),
                    center: .center,
                    startAngle: .degrees(-90 + arcStart * 360),
                    endAngle: .degrees(-90 + clampedProgress * 360)
                )

                if clampedProgress > 0.002 {
                    Circle()
                        .trim(from: arcStart, to: clampedProgress)
                        .stroke(
                            sweepGradient,
                            style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                        )
                        .rotationEffect(.degrees(-90))

                    // Wrap-around tail near 12 o'clock
                    if clampedProgress < 0.24 && isRunning {
                        let wrapStart = 1.0 - (0.24 - clampedProgress)
                        Circle()
                            .trim(from: wrapStart, to: 1.0)
                            .stroke(
                                accentColor.opacity(0.28),
                                style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                            )
                            .rotationEffect(.degrees(-90))
                    }
                }
            } else {
                // Countdown: smooth depleting ring
                Circle()
                    .trim(from: 0, to: isCompleted ? 1.0 : clampedProgress)
                    .stroke(
                        isCompleted ? accentColor.opacity(pulsePhase ? 0.95 : 0.45) : accentColor,
                        style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
                    .shadow(color: accentColor.opacity(isRunning ? 0.55 : 0.18), radius: 4)
            }

            // Glowing leading tip dot
            if !isCompleted && clampedProgress > 0.01 {
                let angleRad = (clampedProgress * 2.0 * .pi) - (.pi / 2.0)
                let radius = size / 2.0
                Circle()
                    .fill(Color.white)
                    .frame(width: lineWidth + 1.4, height: lineWidth + 1.4)
                    .shadow(color: accentColor, radius: 4)
                    .offset(
                        x: CGFloat(cos(angleRad)) * radius,
                        y: CGFloat(sin(angleRad)) * radius
                    )
            }
        }
        .frame(width: size, height: size)
        .onAppear {
            if isPulsing || isCompleted {
                pulsePhase = true
            }
        }
        .onChange(of: isPulsing || isCompleted) { _, shouldPulse in
            pulsePhase = shouldPulse
        }
    }
}

// MARK: - Closed-Notch Mini Ring (16-18pt)

struct TimerMiniRing: View {
    let progress: Double
    let accentColor: Color
    let isStopwatch: Bool
    let isRunning: Bool
    let isPulsing: Bool
    let isCompleted: Bool
    var size: CGFloat = 17

    @State private var beat: Bool = false

    var body: some View {
        ZStack {
            if isPulsing || isCompleted {
                Circle()
                    .fill(accentColor.opacity(beat ? 0.35 : 0.08))
                    .scaleEffect(beat ? 1.32 : 0.95)
                    .animation(.easeInOut(duration: 0.5).repeatForever(autoreverses: true), value: beat)
            }

            Circle()
                .stroke(Color.white.opacity(0.20), lineWidth: 2.0)

            if isStopwatch {
                let p = min(1, max(0, progress))
                Circle()
                    .trim(from: max(0, p - 0.30), to: max(0.08, p))
                    .stroke(accentColor, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            } else {
                Circle()
                    .trim(from: 0, to: isCompleted ? 1.0 : min(1, max(0.02, progress)))
                    .stroke(accentColor, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }

            Image(systemName: isCompleted ? "bell.fill" : (isStopwatch ? "stopwatch" : "timer"))
                .font(.system(size: size * 0.44, weight: .bold))
                .foregroundStyle(isRunning || isCompleted ? accentColor : Color.white.opacity(0.75))
        }
        .frame(width: size, height: size)
        .onAppear {
            if isPulsing || isCompleted { beat = true }
        }
        .onChange(of: isPulsing || isCompleted) { _, active in
            beat = active
        }
    }
}

// MARK: - Main Timer Content View (Embedded in Calculator Tab)

struct TimerContentView: View {
    @ObservedObject var manager = TimerManager.shared
    @State private var customHours: String = "0"
    @State private var customMinutes: String = "5"
    @State private var customSeconds: String = "0"
    @State private var tappedPresetSeconds: TimeInterval? = nil
    @State private var ringBounceScale: CGFloat = 1.0

    var body: some View {
        TimelineView(.animation(minimumInterval: (1.0 / 30.0), paused: !manager.hasRunningTimer)) { timeline in
            let now = timeline.date
            HStack(spacing: 8) {
                leftDialPane(at: now)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                rightControlPane(at: now)
                    .frame(width: 248)
                    .frame(maxHeight: .infinity)
            }
        }
        .onAppear {
            syncCustomFieldsFromTotal()
        }
        .onChange(of: manager.presetSelectionPulse) { _, _ in
            syncCustomFieldsFromTotal()
            withAnimation(.spring(response: 0.24, dampingFraction: 0.52)) {
                ringBounceScale = 1.06
            }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(160))
                withAnimation(.spring(response: 0.32, dampingFraction: 0.72)) {
                    ringBounceScale = 1.0
                }
            }
        }
        .onDisappear {
            manager.releaseKeyboardFocus()
        }
    }

    // MARK: - Left Dial & Main Controls

    private func leftDialPane(at now: Date) -> some View {
        let mode = manager.activeMode
        let isStopwatch = (mode == .stopwatch)
        let accent = manager.semanticAccentColor(for: mode, at: now)
        let isRunning = isStopwatch ? manager.isStopwatchRunning : manager.isCountdownRunning
        let isPaused = isStopwatch ? manager.isStopwatchPaused : manager.isCountdownPaused
        let isCompleted = !isStopwatch && manager.isCountdownCompleted
        let isCritical = !isStopwatch && manager.isCountdownCritical(at: now)

        let progress = isStopwatch
            ? manager.stopwatchRingProgress(at: now)
            : manager.countdownProgress(at: now)

        let displayText: String = {
            if isStopwatch {
                return TimerManager.formatStopwatch(manager.stopwatchElapsed(at: now), includeCentiseconds: true)
            } else if isCompleted {
                return "00:00"
            } else {
                return TimerManager.formatCountdown(manager.countdownRemaining(at: now))
            }
        }()

        let subtitle: String = {
            if isStopwatch {
                if manager.isStopwatchRunning { return "秒表运行中" }
                if manager.isStopwatchPaused { return "秒表已暂停" }
                return "独立秒表 · 支持计次"
            } else {
                if isCompleted { return "倒计时结束" }
                if isCritical { return "即将结束" }
                if manager.isCountdownRunning { return "倒计时运行中" }
                if manager.isCountdownPaused { return "已暂停" }
                return "总计 \(TimerManager.formatCountdown(manager.countdownTotalDuration))"
            }
        }()

        return HStack(spacing: 14) {
            // Animated 60fps Liquid Ring
            ZStack {
                TimerLiquidRing(
                    progress: progress,
                    accentColor: accent,
                    isStopwatch: isStopwatch,
                    isRunning: isRunning,
                    isPulsing: isCritical,
                    isCompleted: isCompleted,
                    size: 80,
                    lineWidth: 5.5
                )

                VStack(spacing: 1.5) {
                    Image(systemName: isCompleted ? "bell.badge.fill" : (isStopwatch ? "stopwatch.fill" : "timer"))
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(accent)
                        .symbolEffect(.bounce, value: manager.presetSelectionPulse)

                    Text(isCompleted ? "完成" : (isRunning ? "进行中" : (isPaused ? "暂停" : "就绪")))
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(isCompleted ? accent : .white.opacity(0.68))
                }
            }
            .scaleEffect(ringBounceScale)
            .padding(.leading, 4)

            // Rolling Digits + Controls
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(isRunning || isCompleted ? accent : Color.white.opacity(0.28))
                        .frame(width: 5.5, height: 5.5)
                    Text(subtitle)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(isCompleted || isCritical ? accent : Color.white.opacity(0.65))
                        .lineLimit(1)
                }

                Text(displayText)
                    .font(.system(size: isStopwatch ? 24 : 27, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(isCompleted ? accent : .white)
                    .contentTransition(.numericText(countsDown: !isStopwatch))
                    .animation(.snappy(duration: 0.22), value: displayText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)

                // Tactile Action Buttons
                HStack(spacing: 6) {
                    if isCompleted {
                        Button {
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.78)) {
                                manager.dismissCompletedCountdown()
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 10.5, weight: .bold))
                                Text("关闭")
                                    .font(.system(size: 11, weight: .semibold))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .frame(height: 25)
                            .background(Capsule().fill(Color.green.opacity(0.85)))
                        }
                        .buttonStyle(.plain)

                        Button {
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.78)) {
                                manager.extendCountdown(by: 60)
                            }
                        } label: {
                            Text("+1分")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.92))
                                .padding(.horizontal, 10)
                                .frame(height: 25)
                                .background(Capsule().fill(Color.white.opacity(0.14)))
                        }
                        .buttonStyle(.plain)
                        .help("延长 1 分钟并继续倒计时")
                    } else {
                        // Primary Start / Pause
                        Button {
                            manager.releaseKeyboardFocus()
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.75)) {
                                if isStopwatch {
                                    manager.toggleStopwatch()
                                } else {
                                    manager.toggleCountdown()
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: isRunning ? "pause.fill" : "play.fill")
                                    .font(.system(size: 10, weight: .bold))
                                    .contentTransition(.symbolEffect(.replace))
                                Text(isRunning ? "暂停" : (isPaused ? "继续" : "开始"))
                                    .font(.system(size: 11, weight: .semibold))
                            }
                            .foregroundStyle(isRunning ? Color.white : Color.black)
                            .padding(.horizontal, 12)
                            .frame(height: 25)
                            .background(
                                Capsule()
                                    .fill(isRunning ? Color.orange.opacity(0.82) : accent)
                                    .shadow(color: (isRunning ? Color.orange : accent).opacity(0.35), radius: 5)
                            )
                        }
                        .buttonStyle(.plain)

                        if isStopwatch {
                            // Lap Button
                            Button {
                                withAnimation(.spring(response: 0.32, dampingFraction: 0.76)) {
                                    manager.recordLap()
                                }
                            } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: "flag.fill")
                                        .font(.system(size: 9.5, weight: .semibold))
                                    Text("计次")
                                        .font(.system(size: 10.5, weight: .medium))
                                }
                                .foregroundStyle(.white.opacity(isRunning || isPaused ? 0.92 : 0.38))
                                .padding(.horizontal, 9)
                                .frame(height: 25)
                                .background(Capsule().fill(Color.white.opacity(isRunning || isPaused ? 0.13 : 0.06)))
                            }
                            .buttonStyle(.plain)
                            .disabled(!(isRunning || isPaused))
                        } else {
                            // +1m Quick Extend
                            Button {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.76)) {
                                    manager.extendCountdown(by: 60)
                                }
                            } label: {
                                Text("+1分")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.88))
                                    .padding(.horizontal, 8)
                                    .frame(height: 25)
                                    .background(Capsule().fill(Color.white.opacity(0.11)))
                            }
                            .buttonStyle(.plain)
                            .help("倒计时增加 1 分钟")
                        }

                        // Reset Circle Button
                        Button {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.78)) {
                                if isStopwatch {
                                    manager.resetStopwatch()
                                } else {
                                    manager.resetCountdown()
                                }
                            }
                        } label: {
                            Image(systemName: "arrow.counterclockwise")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(.white.opacity((isRunning || isPaused) ? 0.85 : 0.35))
                                .frame(width: 25, height: 25)
                                .background(Circle().fill(Color.white.opacity((isRunning || isPaused) ? 0.11 : 0.05)))
                        }
                        .buttonStyle(.plain)
                        .disabled(!(isRunning || isPaused))
                        .help("重置")
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.white.opacity(0.06))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(
                            (isCompleted || isCritical) ? accent.opacity(0.55) : Color.white.opacity(0.12),
                            lineWidth: (isCompleted || isCritical) ? 1.2 : 1.0
                        )
                )
        )
    }

    // MARK: - Right Pane (Countdown Presets & Custom Input / Stopwatch Laps)

    @ViewBuilder
    private func rightControlPane(at now: Date) -> some View {
        if manager.activeMode == .countdown {
            countdownRightPane
        } else {
            stopwatchLapsPane(at: now)
        }
    }

    private var countdownRightPane: some View {
        VStack(spacing: 6) {
            // 2x3 Tactile Preset Grid
            let columns = Array(repeating: GridItem(.flexible(), spacing: 5), count: 3)
            LazyVGrid(columns: columns, spacing: 5) {
                ForEach(TimerManager.presets, id: \.seconds) { preset in
                    let isSelected = abs(manager.countdownTotalDuration - preset.seconds) < 0.5 && manager.countdownPhase == .idle
                    let isBouncing = tappedPresetSeconds == preset.seconds
                    Button {
                        tappedPresetSeconds = preset.seconds
                        manager.releaseKeyboardFocus()
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.65)) {
                            manager.selectPreset(seconds: preset.seconds)
                        }
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(160))
                            if tappedPresetSeconds == preset.seconds {
                                tappedPresetSeconds = nil
                            }
                        }
                    } label: {
                        Text(preset.label)
                            .font(.system(size: 10.5, weight: isSelected ? .semibold : .medium, design: .rounded))
                            .foregroundStyle(isSelected ? .white : .white.opacity(0.82))
                            .frame(maxWidth: .infinity)
                            .frame(height: 24)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(isSelected ? Color(red: 0.22, green: 0.74, blue: 0.97).opacity(0.32) : Color.white.opacity(0.08))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .strokeBorder(
                                                isSelected ? Color(red: 0.22, green: 0.74, blue: 0.97).opacity(0.72) : Color.white.opacity(0.09),
                                                lineWidth: 0.8
                                            )
                                    )
                            )
                            .scaleEffect(isBouncing ? 0.92 : 1.0)
                    }
                    .buttonStyle(.plain)
                }
            }

            // Custom H : M : S Input Bar
            HStack(spacing: 4) {
                TimerDigitInputField(placeholder: "时", text: $customHours, maxVal: 23, onFocusChange: handleInputFocus, onCommit: applyCustomTime)
                Text(":")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white.opacity(0.45))
                TimerDigitInputField(placeholder: "分", text: $customMinutes, maxVal: 59, onFocusChange: handleInputFocus, onCommit: applyCustomTime)
                Text(":")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white.opacity(0.45))
                TimerDigitInputField(placeholder: "秒", text: $customSeconds, maxVal: 59, onFocusChange: handleInputFocus, onCommit: applyCustomTime)

                Button {
                    applyCustomTime()
                } label: {
                    Text("设好")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .frame(height: 23)
                        .background(Capsule().fill(Color.white.opacity(0.16)))
                }
                .buttonStyle(.plain)
                .help("应用自定义倒计时时长（回车也可应用）")
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.white.opacity(0.06))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
                )
        )
    }

    private func stopwatchLapsPane(at now: Date) -> some View {
        let fastest = manager.fastestLapID
        let slowest = manager.slowestLapID

        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("计次记录")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.62))
                Spacer()
                if !manager.laps.isEmpty {
                    Text("\(manager.laps.count) 圈")
                        .font(.system(size: 9.5, weight: .medium, design: .rounded))
                        .foregroundStyle(Color.white.opacity(0.48))
                }
            }

            if manager.laps.isEmpty {
                VStack(spacing: 4) {
                    Image(systemName: "flag")
                        .font(.system(size: 15))
                        .foregroundStyle(Color.white.opacity(0.28))
                    Text("开始后点「计次」记录分段")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Color.white.opacity(0.42))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.vertical) {
                    LazyVStack(spacing: 3.5) {
                        ForEach(manager.laps) { lap in
                            stopwatchLapRow(
                                lap: lap,
                                isFastest: lap.id == fastest,
                                isSlowest: lap.id == slowest
                            )
                        }
                    }
                }
                .scrollIndicators(.hidden)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.white.opacity(0.06))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
                )
        )
    }

    private func stopwatchLapRow(lap: StopwatchLap, isFastest: Bool, isSlowest: Bool) -> some View {
        let indexColor: Color = isFastest ? Color.green : (isSlowest ? Color.red : Color.white.opacity(0.55))
        let deltaColor: Color = isFastest ? Color.green : (isSlowest ? Color.red : Color.white.opacity(0.92))
        let deltaText = "+\(TimerManager.formatStopwatch(lap.lapDuration))"
        let totalText = TimerManager.formatStopwatch(lap.totalDuration)

        return HStack(spacing: 5) {
            Text(String(format: "#%02d", lap.index))
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(indexColor)
                .frame(width: 24, alignment: .leading)

            if isFastest {
                Text("最快")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(Color.green)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.green.opacity(0.18)))
            } else if isSlowest {
                Text("最慢")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(Color.red)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.red.opacity(0.18)))
            }

            Spacer(minLength: 2)

            Text(deltaText)
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(deltaColor)

            Text(totalText)
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(Color.white.opacity(0.45))
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3.5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.white.opacity(0.055))
        )
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    private func handleInputFocus(_ focused: Bool) {
        manager.wantsKeyboardFocus = focused
    }

    private func applyCustomTime() {
        let h = min(23, max(0, Int(customHours.trimmingCharacters(in: .whitespaces)) ?? 0))
        let m = min(59, max(0, Int(customMinutes.trimmingCharacters(in: .whitespaces)) ?? 0))
        let s = min(59, max(0, Int(customSeconds.trimmingCharacters(in: .whitespaces)) ?? 0))
        manager.releaseKeyboardFocus()
        guard h > 0 || m > 0 || s > 0 else { return }
        withAnimation(.spring(response: 0.28, dampingFraction: 0.7)) {
            manager.setCustomDuration(hours: h, minutes: m, seconds: s, autoStart: false)
        }
    }

    private func syncCustomFieldsFromTotal() {
        let total = Int(round(manager.countdownTotalDuration))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        customHours = "\(h)"
        customMinutes = "\(m)"
        customSeconds = "\(s)"
    }
}

// MARK: - Focus-Safe Numeric Input Field for Notch Panel

private struct TimerDigitInputField: NSViewRepresentable {
    let placeholder: String
    @Binding var text: String
    let maxVal: Int
    let onFocusChange: (Bool) -> Void
    let onCommit: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> TimerNumberTextField {
        let field = TimerNumberTextField()
        field.placeholderString = placeholder
        field.stringValue = text
        field.alignment = .center
        field.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        field.textColor = .white
        field.drawsBackground = true
        field.backgroundColor = NSColor.white.withAlphaComponent(0.09)
        field.isBordered = false
        field.isBezeled = false
        field.focusRingType = .none
        field.wantsLayer = true
        field.layer?.cornerRadius = 6
        field.layer?.borderWidth = 0.8
        field.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        field.delegate = context.coordinator
        field.onFocusCallback = onFocusChange
        return field
    }

    func updateNSView(_ nsView: TimerNumberTextField, context: Context) {
        context.coordinator.parent = self
        nsView.onFocusCallback = onFocusChange
        if nsView.stringValue != text && nsView.currentEditor() == nil {
            nsView.stringValue = text
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: TimerDigitInputField
        init(_ parent: TimerDigitInputField) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            let digits = String(field.stringValue.filter { $0.isNumber }.prefix(2))
            if let num = Int(digits), num > parent.maxVal {
                let clamped = "\(parent.maxVal)"
                field.stringValue = clamped
                parent.text = clamped
            } else {
                if field.stringValue != digits {
                    field.stringValue = digits
                }
                parent.text = digits
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                parent.onCommit()
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                Task { @MainActor in
                    TimerManager.shared.releaseKeyboardFocus(reactivateFrontmostApp: true)
                }
                return true
            }
            return false
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            parent.onFocusChange(false)
        }
    }
}

private final class TimerNumberTextField: NSTextField {
    var onFocusCallback: ((Bool) -> Void)?

    override func mouseDown(with event: NSEvent) {
        if let win = window {
            NSApp.activate(ignoringOtherApps: true)
            win.makeKeyAndOrderFront(nil)
            win.makeFirstResponder(self)
        }
        onFocusCallback?(true)
        super.mouseDown(with: event)
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok {
            onFocusCallback?(true)
        }
        return ok
    }
}

// MARK: - Closed-Notch Standalone Timer Banner

struct TimerClosedBanner: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject var manager = TimerManager.shared
    let hasHardwareNotch: Bool
    var onButtonHoverChanged: (Bool) -> Void = { _ in }
    var onButtonClicked: () -> Void = {}

    var body: some View {
        TimelineView(.animation(minimumInterval: (1.0 / 20.0), paused: !manager.hasRunningTimer)) { timeline in
            let now = timeline.date
            let mode = manager.primaryClosedMode(at: now)
            let isStopwatch = (mode == .stopwatch)
            let accent = manager.semanticAccentColor(for: mode, at: now)
            let isCompleted = manager.isCountdownCompleted
            let isCritical = !isStopwatch && manager.isCountdownCritical(at: now)
            let isRunning = isStopwatch ? manager.isStopwatchRunning : manager.isCountdownRunning
            let progress = isStopwatch ? manager.stopwatchRingProgress(at: now) : manager.countdownProgress(at: now)
            let timeText = manager.closedPillDisplayText(at: now)

            if isCompleted {
                // Completed alarm pill with direct +1m and Dismiss buttons
                HStack(spacing: 7) {
                    TimerMiniRing(
                        progress: 1.0,
                        accentColor: accent,
                        isStopwatch: false,
                        isRunning: false,
                        isPulsing: true,
                        isCompleted: true,
                        size: 18
                    )

                    Text("时间到")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundStyle(accent)

                    if hasHardwareNotch {
                        Spacer(minLength: max(12, vm.closedNotchSize.width - 28))
                    }

                    HStack(spacing: 5) {
                        Button {
                            onButtonClicked()
                            withAnimation(.spring(response: 0.34, dampingFraction: 0.80)) {
                                manager.extendCountdown(by: 60)
                            }
                        } label: {
                            Text("+1分")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2.5)
                                .background(Capsule().fill(Color.white.opacity(0.18)))
                        }
                        .buttonStyle(.plain)

                        Button {
                            onButtonClicked()
                            withAnimation(.spring(response: 0.34, dampingFraction: 0.80)) {
                                manager.dismissCompletedCountdown()
                            }
                        } label: {
                            Text("关闭")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 7.5)
                                .padding(.vertical, 2.5)
                                .background(Capsule().fill(Color.green.opacity(0.82)))
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 3)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                    .onHover { hovering in
                        onButtonHoverChanged(hovering)
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: vm.effectiveClosedNotchHeight, alignment: .center)
            } else if hasHardwareNotch {
                // Hardware notch wings: Left wing = mini ring, Center = hardware notch, Right wing = rolling digits
                HStack(spacing: 8) {
                    TimerMiniRing(
                        progress: progress,
                        accentColor: accent,
                        isStopwatch: isStopwatch,
                        isRunning: isRunning,
                        isPulsing: isCritical,
                        isCompleted: false,
                        size: max(15, min(19, vm.effectiveClosedNotchHeight - 13))
                    )

                    Rectangle()
                        .fill(.black)
                        .frame(width: max(20, vm.closedNotchSize.width - 14))

                    Text(timeText)
                        .font(.system(size: 11.5, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(isCritical ? accent : .white)
                        .contentTransition(.numericText(countsDown: !isStopwatch))
                        .animation(.snappy(duration: 0.2), value: timeText)
                        .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .frame(height: vm.effectiveClosedNotchHeight, alignment: .center)
            } else {
                // External monitor sleek pill: Ring + Mode label + Rolling digits
                HStack(spacing: 8) {
                    TimerMiniRing(
                        progress: progress,
                        accentColor: accent,
                        isStopwatch: isStopwatch,
                        isRunning: isRunning,
                        isPulsing: isCritical,
                        isCompleted: false,
                        size: 17
                    )

                    Text(isStopwatch ? "秒表" : (manager.isCountdownPaused ? "已暂停" : "倒计时"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.70))

                    Text(timeText)
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(isCritical ? accent : .white)
                        .contentTransition(.numericText(countsDown: !isStopwatch))
                        .animation(.snappy(duration: 0.2), value: timeText)
                        .lineLimit(1)
                }
                .padding(.horizontal, 12)
                .frame(height: vm.effectiveClosedNotchHeight, alignment: .center)
            }
        }
    }
}

// MARK: - Closed-Notch Music + Timer Dual Coexistence Chip (Right Wing)

struct TimerCoexistenceChip: View {
    @ObservedObject var manager = TimerManager.shared
    let onTapTimer: () -> Void

    var body: some View {
        TimelineView(.animation(minimumInterval: (1.0 / 20.0), paused: !manager.hasRunningTimer)) { timeline in
            let now = timeline.date
            let mode = manager.primaryClosedMode(at: now)
            let isStopwatch = (mode == .stopwatch)
            let accent = manager.semanticAccentColor(for: mode, at: now)
            let isCritical = !isStopwatch && manager.isCountdownCritical(at: now)
            let isRunning = isStopwatch ? manager.isStopwatchRunning : manager.isCountdownRunning
            let progress = isStopwatch ? manager.stopwatchRingProgress(at: now) : manager.countdownProgress(at: now)
            let timeText = manager.closedPillDisplayText(at: now)

            Button(action: onTapTimer) {
                HStack(spacing: 4.5) {
                    TimerMiniRing(
                        progress: progress,
                        accentColor: accent,
                        isStopwatch: isStopwatch,
                        isRunning: isRunning,
                        isPulsing: isCritical,
                        isCompleted: false,
                        size: 15
                    )

                    Text(timeText)
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(isCritical ? accent : .white)
                        .contentTransition(.numericText(countsDown: !isStopwatch))
                        .animation(.snappy(duration: 0.2), value: timeText)
                        .lineLimit(1)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    Capsule()
                        .fill(isCritical ? accent.opacity(0.22) : Color.white.opacity(0.09))
                )
            }
            .buttonStyle(.plain)
            .help("点击直达计时器")
        }
    }
}
