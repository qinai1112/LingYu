//
//  LiveActivityViews.swift
//  boringNotch
//
//  iOS Dynamic Island style Right Side Bubble + Generic External Live Activity Main Pill.
//  Strictly preserves zero-alpha click-through outside the pill & bubble and isolates hover.
//

import AppKit
import SwiftUI

// Animate only the ring's backing layer. SwiftUI still owns layout, hover and transitions.
private struct ActivityPulse: NSViewRepresentable {
    let color: Color
    let width: CGFloat
    let low: Float
    let high: Float
    let duration: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    final class Ring: NSView {
        let circle = CALayer()
        var pulseAnimation: CABasicAnimation?

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            circle.frame = bounds
            circle.cornerRadius = min(bounds.width, bounds.height) / 2
            CATransaction.commit()
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            updateAnimation()
        }

        func updateAnimation() {
            guard window != nil, let animation = pulseAnimation else {
                circle.removeAnimation(forKey: "pulse")
                return
            }
            if circle.animation(forKey: "pulse") == nil {
                circle.add(animation, forKey: "pulse")
            }
        }
    }

    func makeNSView(context: Context) -> Ring {
        let view = Ring(frame: .zero)
        view.wantsLayer = true
        view.layer?.addSublayer(view.circle)
        return view
    }

    func updateNSView(_ view: Ring, context: Context) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let tint = NSColor(color).cgColor
        view.circle.borderWidth = width
        view.circle.borderColor = tint
        view.circle.backgroundColor = width == 0 ? tint : nil
        view.circle.opacity = (high + low) / 2
        CATransaction.commit()
        if reduceMotion {
            view.pulseAnimation = nil
        } else if view.pulseAnimation == nil {
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = low
            pulse.toValue = high
            pulse.duration = duration
            pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            view.pulseAnimation = pulse
        }
        view.updateAnimation()
    }
}

// MARK: - Right Side Detached Circular Bubble

struct LiveActivitySideBubbleView: View {
    let item: LiveActivityItem
    let diameter: CGFloat
    let queuedCount: Int
    let albumArt: NSImage?
    let onTap: () -> Void
    let onSwapToPrimary: () -> Void
    let onCycleNext: (_ step: Int) -> Void
    let onDismiss: (() -> Void)?

    @ObservedObject private var timerManager = TimerManager.shared
    @State private var isHovered: Bool = false
    @State private var appeared: Bool = false

    private var accentColor: Color {
        switch item.status {
        case .waiting:
            return Color(red: 0.96, green: 0.62, blue: 0.04) // Amber
        case .error:
            return Color(red: 0.94, green: 0.27, blue: 0.27) // Coral Red
        case .success:
            return Color(red: 0.13, green: 0.77, blue: 0.37) // Emerald Green
        case .quiet:
            return Color.white.opacity(0.55)
        case .unknown:
            return Color(red: 0.66, green: 0.55, blue: 0.98)
        case .running:
            return liveActivityColor(hex: item.accentHex)
        }
    }

    private var borderStrokeColor: Color {
        switch item.status {
        case .waiting:
            return .clear
        case .error:
            return accentColor.opacity(0.85)
        case .success:
            return accentColor.opacity(0.80)
        case .quiet, .unknown:
            return Color.white.opacity(0.14)
        case .running:
            return isHovered ? Color.white.opacity(0.30) : Color.white.opacity(0.14)
        }
    }

    private var tooltipText: String {
        var base = item.title
        if !item.compactText.isEmpty && !base.contains(item.compactText) {
            base += " · \(item.compactText)"
        }
        if queuedCount > 1 {
            return "\(base)\n单击切换为主胶囊 · 右键/滚轮切换活动（共 \(queuedCount) 项）"
        }
        return "\(base)\n单击切换为主胶囊"
    }

    private var shouldPulse: Bool {
        item.status == .waiting || item.isIndeterminate || item.builtinKind == .recording
    }

    var body: some View {
        ZStack {
            // Pure black detached circular island shell
            Circle()
                .fill(Color.black)
                .overlay {
                    if item.status == .waiting {
                        ActivityPulse(color: accentColor, width: 1.5, low: 0.35, high: 0.92, duration: 0.95)
                    } else {
                        Circle().strokeBorder(borderStrokeColor, lineWidth: 1.0)
                    }
                }
                .shadow(color: isHovered ? Color.black.opacity(0.55) : .clear, radius: 4, y: 1)

            // Outer ultra-thin progress ring
            if item.builtinKind == .timer {
                TimelineView(.animation(minimumInterval: 0.25, paused: !timerManager.hasRunningTimer)) { timeline in
                    let now = timeline.date
                    let mode = timerManager.primaryClosedMode(at: now)
                    let progress = mode == .stopwatch
                        ? timerManager.stopwatchRingProgress(at: now)
                        : timerManager.countdownProgress(at: now)
                    let ringColor = timerManager.semanticAccentColor(for: mode, at: now)
                    sideProgressRing(progress: progress, color: ringColor, isStopwatch: mode == .stopwatch)
                }
            } else if let progress = item.progress {
                sideProgressRing(progress: progress, color: accentColor, isStopwatch: false)
            } else if shouldPulse {
                ActivityPulse(color: accentColor, width: 2, low: 0.16, high: 0.55, duration: 0.95)
                    .padding(2.4)
            }

            // Center icon or mini circular album art
            centerSymbol

            // Overflow queue badge (only when >=2 activities are queued in side bubble)
            if queuedCount > 1 {
                Text("\(min(queuedCount, 9))")
                    .font(.system(size: 7.5, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .frame(width: 12, height: 12)
                    .background(
                        Circle()
                            .fill(Color(red: 0.16, green: 0.16, blue: 0.19))
                            .overlay(Circle().strokeBorder(Color.white.opacity(0.28), lineWidth: 0.7))
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .offset(x: 2, y: 2)
            }
        }
        .frame(width: diameter, height: diameter)
        .background(
            Group {
                if queuedCount > 1 {
                    SideBubbleScrollWheelCatcher { step in
                        onCycleNext(step)
                    }
                }
            }
        )
        .contentShape(Circle())
        // Inner spring slide-in so the outer HStack frame stays fixed and MainPill NEVER shifts horizontally
        .scaleEffect(appeared ? (isHovered ? 1.07 : 1.0) : 0.62)
        .offset(x: appeared ? 0 : -14)
        .opacity(appeared ? 1.0 : 0.0)
        .animation(.spring(response: 0.34, dampingFraction: 0.80), value: appeared)
        .animation(.spring(response: 0.24, dampingFraction: 0.82), value: isHovered)
        .onAppear {
            appeared = true
        }
        .onHover { hovering in
            isHovered = hovering
        }
        .onTapGesture {
            onTap()
        }
        .contextMenu {
            Button("切换至主胶囊") {
                onSwapToPrimary()
            }
            if queuedCount > 1 {
                Button("切换下一个活动 (\(queuedCount))") {
                    onCycleNext(1)
                }
            }
            if item.dismissible, let onDismiss {
                Divider()
                Button("关闭此活动", role: .destructive) {
                    onDismiss()
                }
            }
        }
        .help(tooltipText)
    }

    @ViewBuilder
    private func sideProgressRing(progress: Double, color: Color, isStopwatch: Bool) -> some View {
        let clamped = min(1.0, max(0.02, progress))
        ZStack {
            Circle()
                .stroke(Color.white.opacity(0.14), lineWidth: 2.1)
            Circle()
                .trim(from: isStopwatch ? max(0, clamped - 0.30) : 0, to: clamped)
                .stroke(color, style: StrokeStyle(lineWidth: 2.1, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .padding(2.6)
    }

    @ViewBuilder
    private var centerSymbol: some View {
        if item.builtinKind == .music, let art = albumArt {
            Image(nsImage: art)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: max(14, diameter - 12), height: max(14, diameter - 12))
                .clipShape(Circle())
        } else {
            Image(systemName: liveActivitySystemSymbol(for: item.icon))
                .font(.system(size: max(10, diameter * 0.37), weight: .semibold))
                .foregroundStyle(accentColor)
        }
    }
}

// MARK: - Generic External Live Activity Main Pill (Phase 2 Local API / GitHub CI / Phase 3 AI Agent)

struct ExternalLiveActivityPillView: View {
    let item: LiveActivityItem
    let pillHeight: CGFloat
    var onButtonHoverChanged: (Bool) -> Void = { _ in }
    let onAction: (LiveActivityAction) -> Void


    private var accentColor: Color {
        switch item.status {
        case .waiting:
            return Color(red: 0.96, green: 0.62, blue: 0.04)
        case .error:
            return Color(red: 0.94, green: 0.27, blue: 0.27)
        case .success:
            return Color(red: 0.13, green: 0.77, blue: 0.37)
        case .quiet:
            return Color.white.opacity(0.55)
        case .unknown:
            return Color(red: 0.66, green: 0.55, blue: 0.98)
        case .running:
            return liveActivityColor(hex: item.accentHex)
        }
    }

    private var showInlineProgressBar: Bool {
        item.status == .running && (item.progress != nil || item.icon.lowercased() == "download")
    }

    var body: some View {
        HStack(spacing: 7) {
            // Left semantic icon + micro ring or breathing dot
            ZStack {
                if let progress = item.progress {
                    Circle()
                        .stroke(Color.white.opacity(0.16), lineWidth: 1.8)
                    Circle()
                        .trim(from: 0, to: min(1.0, max(0.03, progress)))
                        .stroke(accentColor, style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                } else if item.status == .waiting || item.isIndeterminate {
                    ActivityPulse(color: accentColor, width: 0, low: 0.10, high: 0.28, duration: 0.9)
                } else {
                    Circle().fill(accentColor.opacity(0.10))
                }

                Image(systemName: liveActivitySystemSymbol(for: item.icon))
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(accentColor)
            }
            .frame(width: 18, height: 18)

            // Center title
            Text(item.title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(item.status == .error ? Color(red: 0.98, green: 0.55, blue: 0.55) : .white)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: showInlineProgressBar ? 132 : 220, alignment: .leading)

            // Volume-HUD-style sleek horizontal progress bar for downloads & determinate tasks
            if showInlineProgressBar {
                InlinePillProgressBar(progress: item.progress, tint: accentColor)
                    .frame(width: 68, height: 5.5)
            }

            // Optional compact progress badge (live 1s tick when running with startedAt, zero extra disk I/O)
            if item.status == .running, let startedAt = item.startedAt {
                TimelineView(.periodic(from: .now, by: 1.0)) { timeline in
                    Text(formatLiveElapsed(since: startedAt, at: timeline.date))
                        .font(.system(size: 10.0, weight: .bold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(accentColor)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(accentColor.opacity(0.16)))
                        .lineLimit(1)
                }
            } else if !item.compactText.isEmpty {
                Text(item.compactText)
                    .font(.system(size: 10.0, weight: .bold, design: .monospaced))
                    .foregroundStyle(accentColor)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(accentColor.opacity(0.16)))
                    .lineLimit(1)
            }

            // Up to 2 whitelisted quick action pills (with 4pt hover suppression buffer)
            if !item.actions.isEmpty {
                HStack(spacing: 5) {
                    ForEach(item.actions.prefix(2)) { action in
                        let btnColor = action.accentHex.map { liveActivityColor(hex: $0) } ?? accentColor
                        Button {
                            onAction(action)
                        } label: {
                            Text(action.label)
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(btnColor.opacity(0.84)))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 3)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
                .onHover { hovering in
                    onButtonHoverChanged(hovering)
                }
            }
        }
        .padding(.horizontal, 10)
        .frame(height: pillHeight, alignment: .center)

    }
}

/// Sleek Volume-HUD-style linear capsule progress bar for downloads and determinate live activities.
private struct InlinePillProgressBar: View {
    let progress: Double?
    let tint: Color

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.18))

                if let progress {
                    let clamped = min(1.0, max(0.02, progress))
                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: [tint.opacity(0.88), tint, Color.white.opacity(0.92)],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: max(6, geo.size.width * CGFloat(clamped)))
                        .animation(.spring(response: 0.32, dampingFraction: 0.85), value: clamped)
                } else {
                    TimelineView(.animation(minimumInterval: 1.0 / 24.0)) { tl in
                        let phase = (tl.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.35)) / 1.35
                        let segW = geo.size.width * 0.38
                        let travel = geo.size.width + segW
                        let offsetX = CGFloat(phase) * travel - segW
                        Capsule()
                            .fill(
                                LinearGradient(
                                    colors: [tint.opacity(0.15), tint, tint.opacity(0.15)],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            )
                            .frame(width: segW)
                            .offset(x: offsetX)
                    }
                }
            }
            .clipShape(Capsule())
        }
    }
}

// MARK: - Scoped Local Scroll Wheel Catcher (Only Inside the 30x30 Bubble)

private struct SideBubbleScrollWheelCatcher: NSViewRepresentable {
    let onStep: (Int) -> Void

    func makeNSView(context: Context) -> ScrollWheelCatcherNSView {
        let view = ScrollWheelCatcherNSView()
        view.onStep = onStep
        return view
    }

    func updateNSView(_ nsView: ScrollWheelCatcherNSView, context: Context) {
        nsView.onStep = onStep
    }

    final class ScrollWheelCatcherNSView: NSView {
        var onStep: ((Int) -> Void)?
        private var lastStepTime: TimeInterval = 0

        override func scrollWheel(with event: NSEvent) {
            let delta = abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX)
                ? event.scrollingDeltaY
                : event.scrollingDeltaX
            guard abs(delta) > 1.5 else {
                super.scrollWheel(with: event)
                return
            }
            let now = ProcessInfo.processInfo.systemUptime
            guard now - lastStepTime > 0.22 else { return }
            lastStepTime = now
            onStep?(delta > 0 ? -1 : 1)
        }
    }
}

// MARK: - Semantic Icon Mapping

func liveActivitySystemSymbol(for key: String) -> String {
    switch key.lowercased() {
    case "music", "audio": return "music.note"
    case "timer", "countdown": return "timer"
    case "stopwatch", "clock": return "stopwatch"
    case "record", "recording": return "record.circle.fill"
    case "kvm", "display": return "desktopcomputer"
    case "screenshot", "camera": return "camera.viewfinder"
    case "convert", "converter": return "arrow.triangle.2.circlepath"
    case "archive", "zip": return "archivebox.fill"
    case "transfer", "send": return "paperplane.fill"
    case "github", "ci", "build": return "hammer.fill"
    case "claude", "codex", "antigravity", "agent", "ai": return "sparkles"
    case "terminal", "shell": return "terminal.fill"
    case "warning", "alert", "quota": return "exclamationmark.triangle.fill"
    case "check", "success", "done": return "checkmark"
    case "error", "fail": return "xmark.octagon.fill"
    case "bell", "notify": return "bell.fill"
    case "download", "network": return "arrow.down.circle.fill"
    case "upload": return "arrow.up.circle.fill"
    default: return "bolt.fill"
    }
}

// MARK: - Expanded Notch Live Activity Deck Panel (MediaDeck -> AI 额度 -> 实时动态)

struct LiveActivityDeckPanelView: View {
    @ObservedObject private var hub = LiveActivityHub.shared
    @ObservedObject private var ciMonitor = GitHubCiMonitorManager.shared
    @ObservedObject private var agentMonitor = CodingAgentMonitorManager.shared

    var body: some View {
        let items = hub.externalActivities.sorted { a, b in
            if a.priority != b.priority { return a.priority > b.priority }
            return a.updatedAt > b.updatedAt
        }

        if items.isEmpty {
            VStack(spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "bolt.horizontal.circle")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color.cyan.opacity(0.85))
                    Text("当前没有进行中的 AI Agent、CI 编译或外部实时活动")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.76))
                }
                HStack(spacing: 8) {
                    Text(ciMonitor.lastStatusMessage)
                        .font(.system(size: 10))
                        .foregroundStyle(Color.white.opacity(0.46))
                        .lineLimit(1)
                    Button("发送测试") {
                        LocalLiveActivityServer.shared.sendSelfTestActivity()
                    }
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.white.opacity(0.12)))
                    .buttonStyle(.plain)

                    Button("实时动态设置") {
                        SettingsWindowController.shared.showWindow(tab: "LiveActivity")
                    }
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.cyan))
                    .buttonStyle(.plain)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(items) { item in
                        liveCard(for: item)
                    }
                }
                .padding(.vertical, 2)
            }
            .scrollIndicators(.never)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private func liveCard(for item: LiveActivityItem) -> some View {
        let accent: Color = {
            switch item.status {
            case .waiting: return Color(red: 0.96, green: 0.62, blue: 0.04)
            case .error: return Color(red: 0.94, green: 0.27, blue: 0.27)
            case .success: return Color(red: 0.13, green: 0.77, blue: 0.37)
            case .quiet: return Color.white.opacity(0.55)
            case .unknown: return Color(red: 0.66, green: 0.55, blue: 0.98)
            case .running: return liveActivityColor(hex: item.accentHex)
            }
        }()

        let sourceTag: String = {
            switch item.source {
            case .aiAgent: return "AI Agent"
            case .githubCi: return "GitHub CI"
            case .localApi: return "本地 API"
            case .builtin: return "内置"
            }
        }()

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: liveActivitySystemSymbol(for: item.icon))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(accent)
                Text(sourceTag)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(accent)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(accent.opacity(0.16)))
                Spacer(minLength: 4)
                if item.status == .running, let startedAt = item.startedAt {
                    TimelineView(.periodic(from: .now, by: 1.0)) { timeline in
                        Text(formatLiveElapsed(since: startedAt, at: timeline.date))
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(Color.white.opacity(0.84))
                    }
                } else if !item.compactText.isEmpty {
                    Text(item.compactText)
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(Color.white.opacity(0.84))
                }
                if item.dismissible {
                    Button {
                        hub.dismissActivity(item)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(Color.white.opacity(0.45))
                    }
                    .buttonStyle(.plain)
                }
            }

            Text(item.title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            if let progress = item.progress {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.12))
                        Capsule()
                            .fill(accent)
                            .frame(width: max(6, geo.size.width * CGFloat(min(1, max(0, progress)))))
                    }
                }
                .frame(height: 4)
            }

            Spacer(minLength: 0)

            if !item.actions.isEmpty {
                HStack(spacing: 6) {
                    ForEach(item.actions.prefix(2)) { action in
                        let btnColor = action.accentHex.map { liveActivityColor(hex: $0) } ?? accent
                        Button {
                            hub.performAction(action, activityId: item.id)
                        } label: {
                            Text(action.label)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Capsule().fill(btnColor.opacity(0.84)))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(width: 196, height: 108, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.white.opacity(0.06))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(
                            item.status == .waiting || item.status == .error ? accent.opacity(0.65) : Color.white.opacity(0.10),
                            lineWidth: item.status == .waiting ? 1.2 : 0.9
                        )
                )
        )
    }
}
