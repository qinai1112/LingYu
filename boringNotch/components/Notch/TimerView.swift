//
//  TimerView.swift
//  boringNotch
//
//  Countdown Timer + Stopwatch view for the Dynamic Island (方案 A: header right icon + live mini pill).
//  Includes:
//  - Expanded panel with sliding mode pill, animated circular progress ring, numeric text transitions,
//    quick presets (including Pomodoro), custom minute/second stepper, and stopwatch lap list.
//  - Closed-notch Live Activity banner (`TimerClosedBanner`) with mini progress ring, warning glow,
//    and completion pulse with quick +1m / Dismiss actions.
//

import SwiftUI

struct TimerView: View {
    @ObservedObject var manager = TimerManager.shared
    @Namespace private var modePillNamespace

    @State private var isEditingCustom: Bool = false
    @State private var customMinutes: Int = 5
    @State private var customSeconds: Int = 0
    @State private var completionPulse: Bool = false
    @State private var stopwatchAngle: Double = 0

    var body: some View {
        VStack(spacing: 8) {
            topBar

            Group {
                if manager.mode == .countdown {
                    countdownBody
                        .transition(.asymmetric(
                            insertion: .move(edge: .leading).combined(with: .opacity),
                            removal: .move(edge: .leading).combined(with: .opacity)
                        ))
                } else {
                    stopwatchBody
                        .transition(.asymmetric(
                            insertion: .move(edge: .trailing).combined(with: .opacity),
                            removal: .move(edge: .trailing).combined(with: .opacity)
                        ))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(.spring(response: 0.34, dampingFraction: 0.84), value: manager.mode)
        }
        .padding(.horizontal, 6)
        .padding(.top, 2)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: manager.isCountdownCompleted) { _, completed in
            if completed {
                withAnimation(.easeInOut(duration: 0.75).repeatForever(autoreverses: true)) {
                    completionPulse = true
                }
            } else {
                withAnimation(.easeOut(duration: 0.2)) {
                    completionPulse = false
                }
            }
        }
        .onAppear {
            if manager.isCountdownCompleted {
                withAnimation(.easeInOut(duration: 0.75).repeatForever(autoreverses: true)) {
                    completionPulse = true
                }
            }
        }
    }

    // MARK: - Top Bar

    private var topBar: some View {
        HStack(spacing: 8) {
            // Sliding Pill Segmented Control
            HStack(spacing: 2) {
                modePillButton(title: "倒计时", icon: "timer", target: .countdown)
                modePillButton(title: "秒表", icon: "stopwatch", target: .stopwatch)
            }
            .padding(2)
            .background(Capsule().fill(Color.white.opacity(0.08)))

            if manager.isCountdownCompleted {
                HStack(spacing: 4) {
                    Image(systemName: "bell.and.waves.left.and.right.fill")
                        .font(.system(size: 10, weight: .semibold))
                    Text("倒计时结束")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .foregroundStyle(.orange)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.orange.opacity(0.18)))
                .transition(.scale(scale: 0.85).combined(with: .opacity))
            } else if manager.isCountdownWarning {
                Text("即将结束")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.orange)
                    .transition(.opacity)
            }

            Spacer(minLength: 4)

            if manager.mode == .countdown {
                Button {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.82)) {
                        if !isEditingCustom {
                            let secs = Int(round(manager.countdownTotalSeconds))
                            customMinutes = secs / 60
                            customSeconds = secs % 60
                        }
                        isEditingCustom.toggle()
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: isEditingCustom ? "checkmark" : "slider.horizontal.2.square")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text(isEditingCustom ? "返回" : "自定义")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .foregroundStyle(isEditingCustom ? Color.effectiveAccent : .white.opacity(0.85))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        Capsule().fill(isEditingCustom ? Color.effectiveAccent.opacity(0.2) : Color.white.opacity(0.09))
                    )
                }
                .buttonStyle(.plain)
            }

            Button {
                manager.toggleSound()
            } label: {
                Image(systemName: manager.soundEnabled ? "bell.fill" : "bell.slash")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(manager.soundEnabled ? .white.opacity(0.9) : .gray)
                    .frame(width: 24, height: 22)
                    .background(Capsule().fill(Color.white.opacity(0.09)))
            }
            .buttonStyle(.plain)
            .help(manager.soundEnabled ? "提示音已开启（点击静音）" : "提示音已静音（点击开启）")
        }
        .frame(height: 24)
    }

    private func modePillButton(title: String, icon: String, target: LingYuTimerMode) -> some View {
        let active = manager.mode == target
        return Button {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
                isEditingCustom = false
                manager.mode = target
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .semibold))
                Text(title)
                    .font(.system(size: 10.5, weight: active ? .semibold : .medium))
            }
            .foregroundStyle(active ? .white : .gray)
            .padding(.horizontal, 10)
            .padding(.vertical, 3.5)
            .background {
                if active {
                    Capsule()
                        .fill(Color.white.opacity(0.18))
                        .matchedGeometryEffect(id: "timerModePill", in: modePillNamespace)
                }
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: - Countdown Body

    private var countdownRingColor: Color {
        if manager.isCountdownCompleted { return .orange }
        if manager.isCountdownWarning { return Color(red: 1.0, green: 0.48, blue: 0.22) }
        return Color.effectiveAccent
    }

    private var countdownBody: some View {
        HStack(spacing: 12) {
            // Left: Animated Circular Progress Ring + Monospaced Digits
            ZStack {
                if manager.isCountdownCompleted || manager.isCountdownWarning {
                    Circle()
                        .stroke(countdownRingColor.opacity(completionPulse ? 0.42 : 0.14), lineWidth: 10)
                        .blur(radius: 6)
                        .frame(width: 104, height: 104)
                }

                Circle()
                    .stroke(Color.white.opacity(0.10), lineWidth: 6.5)
                    .frame(width: 104, height: 104)

                Circle()
                    .trim(from: 0, to: manager.isCountdownCompleted ? 1.0 : manager.countdownProgress)
                    .stroke(
                        countdownRingColor,
                        style: StrokeStyle(lineWidth: 6.5, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
                    .frame(width: 104, height: 104)
                    .animation(.easeOut(duration: 0.18), value: manager.countdownProgress)
                    .animation(.easeInOut(duration: 0.35), value: manager.isCountdownWarning)

                VStack(spacing: 2) {
                    Text(manager.isCountdownCompleted ? "00:00" : manager.formattedCountdown)
                        .font(.system(size: manager.countdownRemainingSeconds >= 3600 ? 18 : 22, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(manager.isCountdownCompleted ? .orange : .white)
                        .contentTransition(.numericText(countsDown: true))
                        .animation(.snappy(duration: 0.18), value: manager.formattedCountdown)

                    Text(manager.isCountdownCompleted ? "时间到" : (manager.isCountdownRunning ? "倒计时中" : "已就绪"))
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(manager.isCountdownCompleted ? .orange.opacity(0.9) : .gray)
                }
            }
            .frame(width: 126)
            .scaleEffect(manager.isCountdownCompleted && completionPulse ? 1.03 : 1.0)

            // Right: Presets / Custom Picker + Action Controls
            VStack(alignment: .leading, spacing: 8) {
                if isEditingCustom {
                    customDurationEditor
                } else {
                    presetPillsSection
                }

                Spacer(minLength: 0)

                countdownActionRow
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.white.opacity(0.06))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.09), lineWidth: 0.7)
                    )
            )
        }
    }

    private var presetPillsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("快捷预设")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.gray)

            HStack(spacing: 6) {
                ForEach(manager.presets, id: \.self) { sec in
                    let isSelected = Int(round(manager.countdownTotalSeconds)) == sec && !manager.isCountdownRunning && !manager.isCountdownCompleted
                    Button {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.78)) {
                            manager.selectPreset(seconds: sec)
                        }
                    } label: {
                        Text(TimerManager.presetLabel(for: sec))
                            .font(.system(size: 10.5, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? .white : .white.opacity(0.84))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(
                                Capsule()
                                    .fill(isSelected ? Color.effectiveAccent.opacity(0.45) : Color.white.opacity(0.09))
                                    .overlay(
                                        Capsule().strokeBorder(
                                            isSelected ? Color.effectiveAccent : Color.white.opacity(0.08),
                                            lineWidth: 0.7
                                        )
                                    )
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var customDurationEditor: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("自定义时长")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.gray)

            HStack(spacing: 8) {
                stepperPill(label: "分", value: $customMinutes, range: 0...180)
                stepperPill(label: "秒", value: $customSeconds, range: 0...55, step: 5)

                Button {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.8)) {
                        manager.setCustomDuration(minutes: customMinutes, seconds: customSeconds, autoStart: true)
                        isEditingCustom = false
                    }
                } label: {
                    Text("设为并开始")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(Color.effectiveAccent))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func stepperPill(label: String, value: Binding<Int>, range: ClosedRange<Int>, step: Int = 1) -> some View {
        HStack(spacing: 4) {
            Button {
                value.wrappedValue = max(range.lowerBound, value.wrappedValue - step)
            } label: {
                Image(systemName: "minus")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(width: 20, height: 20)
                    .background(Circle().fill(Color.white.opacity(0.1)))
            }
            .buttonStyle(.plain)

            Text(String(format: "%02d%@", value.wrappedValue, label))
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white)
                .frame(minWidth: 34)

            Button {
                value.wrappedValue = min(range.upperBound, value.wrappedValue + step)
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(width: 20, height: 20)
                    .background(Circle().fill(Color.white.opacity(0.1)))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 3)
        .background(Capsule().fill(Color.black.opacity(0.32)))
    }

    private var countdownActionRow: some View {
        HStack(spacing: 7) {
            if manager.isCountdownCompleted {
                Button {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                        manager.dismissCompletion()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 11))
                        Text("知道了")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(Color.orange))
                }
                .buttonStyle(.plain)
            } else {
                Button {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                        manager.toggleCountdown()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: manager.isCountdownRunning ? "pause.fill" : "play.fill")
                            .font(.system(size: 10.5))
                        Text(manager.isCountdownRunning ? "暂停" : "开始")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .background(
                        Capsule().fill(manager.isCountdownRunning ? Color.orange.opacity(0.85) : Color.effectiveAccent)
                    )
                }
                .buttonStyle(.plain)
            }

            Button {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                    manager.addOneMinute()
                }
            } label: {
                Text("+1m")
                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(Color.white.opacity(0.11)))
            }
            .buttonStyle(.plain)
            .help("延长 1 分钟")

            Button {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                    manager.resetCountdown()
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 10, weight: .semibold))
                    Text("重置")
                        .font(.system(size: 10.5, weight: .medium))
                }
                .foregroundStyle(.white.opacity(0.82))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Capsule().fill(Color.white.opacity(0.08)))
            }
            .buttonStyle(.plain)

            Spacer(minLength: 0)
        }
    }

    // MARK: - Stopwatch Body

    private var stopwatchBody: some View {
        HStack(spacing: 12) {
            // Left: Rotating Arc + Monospaced Stopwatch Digits + Controls
            VStack(spacing: 8) {
                ZStack {
                    Circle()
                        .stroke(Color.white.opacity(0.09), lineWidth: 4.5)
                        .frame(width: 84, height: 84)

                    Circle()
                        .trim(from: 0, to: manager.isStopwatchRunning ? 0.32 : (manager.stopwatchElapsedSeconds > 0 ? 0.14 : 0))
                        .stroke(
                            AngularGradient(
                                colors: [Color.green.opacity(0.1), Color.green, Color.cyan],
                                center: .center
                            ),
                            style: StrokeStyle(lineWidth: 4.5, lineCap: .round)
                        )
                        .frame(width: 84, height: 84)
                        .rotationEffect(.degrees(manager.stopwatchElapsedSeconds.truncatingRemainder(dividingBy: 6.0) * 60.0 - 90.0))

                    Text(manager.formattedStopwatch)
                        .font(.system(size: manager.stopwatchElapsedSeconds >= 3600 ? 13.5 : 16, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                }

                HStack(spacing: 6) {
                    Button {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                            manager.toggleStopwatch()
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: manager.isStopwatchRunning ? "pause.fill" : "play.fill")
                                .font(.system(size: 9.5))
                            Text(manager.isStopwatchRunning ? "暂停" : "开始")
                                .font(.system(size: 10.5, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(manager.isStopwatchRunning ? Color.orange.opacity(0.85) : Color.green.opacity(0.8)))
                    }
                    .buttonStyle(.plain)

                    Button {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                            manager.recordLap()
                        }
                    } label: {
                        Text("计次")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(manager.stopwatchElapsedSeconds > 0 ? .white.opacity(0.92) : .gray)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(Color.white.opacity(0.1)))
                    }
                    .buttonStyle(.plain)
                    .disabled(manager.stopwatchElapsedSeconds <= 0)

                    Button {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                            manager.resetStopwatch()
                        }
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.82))
                            .frame(width: 26, height: 24)
                            .background(Circle().fill(Color.white.opacity(0.08)))
                    }
                    .buttonStyle(.plain)
                    .help("归零秒表")
                }
            }
            .frame(width: 196)

            // Right: Lap History List
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("计次记录")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.gray)
                    Spacer()
                    if !manager.laps.isEmpty {
                        Text("共 \(manager.laps.count) 圈")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.gray.opacity(0.85))
                    }
                }

                if manager.laps.isEmpty {
                    VStack(spacing: 3) {
                        Text("运行中点击「计次」记录单圈耗时")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.gray.opacity(0.8))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            ForEach(manager.laps) { lap in
                                lapRow(lap)
                                    .transition(.move(edge: .top).combined(with: .opacity))
                            }
                        }
                    }
                    .scrollIndicators(.never)
                }
            }
            .padding(9)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.white.opacity(0.06))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.09), lineWidth: 0.7)
                    )
            )
        }
    }

    private func lapRow(_ lap: StopwatchLap) -> some View {
        let isFastest = manager.fastestLapId == lap.id
        let isSlowest = manager.slowestLapId == lap.id
        let accentColor: Color = isFastest ? .green : (isSlowest ? .orange : .white.opacity(0.9))

        return HStack(spacing: 8) {
            Text("#\(lap.index)")
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(isFastest ? .green : (isSlowest ? .orange : .gray))
                .frame(width: 24, alignment: .leading)

            Text("+\(TimerManager.formatStopwatchDetailed(lap.splitSeconds))")
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(accentColor)

            Spacer()

            Text(TimerManager.formatStopwatchDetailed(lap.totalSeconds))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.gray)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.white.opacity(isFastest || isSlowest ? 0.08 : 0.04))
        )
    }
}

// MARK: - Closed-Notch Live Activity Pill

struct TimerClosedBanner: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject var manager = TimerManager.shared
    @State private var pulse: Bool = false

    private var pillHeight: CGFloat {
        max(vm.effectiveClosedNotchHeight, 32)
    }

    private var accentColor: Color {
        if manager.isCountdownCompleted { return .orange }
        if manager.isCountdownWarning { return Color(red: 1.0, green: 0.48, blue: 0.22) }
        if manager.isCountdownRunning { return Color.effectiveAccent }
        return .green
    }

    var body: some View {
        HStack(spacing: 8) {
            if manager.isCountdownCompleted {
                Image(systemName: "bell.fill")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.orange)
                    .scaleEffect(pulse ? 1.16 : 0.94)

                Text("倒计时结束")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                Button {
                    manager.addOneMinute()
                } label: {
                    Text("+1m")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.white.opacity(0.18)))
                }
                .buttonStyle(.plain)

                Button {
                    manager.dismissCompletion()
                } label: {
                    Text("关闭")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.orange.opacity(0.85)))
                }
                .buttonStyle(.plain)
            } else if manager.isCountdownRunning {
                ZStack {
                    Circle()
                        .stroke(Color.white.opacity(0.18), lineWidth: 2.2)
                        .frame(width: 15, height: 15)
                    Circle()
                        .trim(from: 0, to: manager.countdownProgress)
                        .stroke(accentColor, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .frame(width: 15, height: 15)
                        .animation(.easeOut(duration: 0.15), value: manager.countdownProgress)
                }

                Text(manager.formattedCountdown)
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(manager.isCountdownWarning ? accentColor : .white)
                    .contentTransition(.numericText(countsDown: true))
                    .animation(.snappy(duration: 0.16), value: manager.formattedCountdown)
            } else if manager.isStopwatchRunning {
                Circle()
                    .fill(Color.green)
                    .frame(width: 7, height: 7)
                    .opacity(pulse ? 1.0 : 0.45)

                Text(TimerManager.formatStopwatchCompact(manager.stopwatchElapsedSeconds))
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .contentTransition(.numericText())
                    .animation(.snappy(duration: 0.16), value: TimerManager.formatStopwatchCompact(manager.stopwatchElapsedSeconds))
            }
        }
        .padding(.horizontal, 11)
        .frame(height: pillHeight, alignment: .center)
        .onAppear {
            withAnimation(.easeInOut(duration: 0.75).repeatForever(autoreverses: true)) {
                pulse = true
            }
        }
    }
}
