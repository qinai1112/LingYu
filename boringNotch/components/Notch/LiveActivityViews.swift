//
//  LiveActivityViews.swift
//  boringNotch
//
//  iOS Dynamic Island style Right Side Bubble + Generic External Live Activity Main Pill.
//  Strictly preserves zero-alpha click-through outside the pill & bubble and isolates hover.
//

import AppKit
import SwiftUI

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
    @State private var pulsePhase: Bool = false

    private var accentColor: Color {
        switch item.status {
        case .waiting:
            return Color(red: 0.96, green: 0.62, blue: 0.04) // Amber
        case .error:
            return Color(red: 0.94, green: 0.27, blue: 0.27) // Coral Red
        case .success:
            return Color(red: 0.13, green: 0.77, blue: 0.37) // Emerald Green
        case .running:
            return liveActivityColor(hex: item.accentHex)
        }
    }

    private var borderStrokeColor: Color {
        switch item.status {
        case .waiting:
            return accentColor.opacity(pulsePhase ? 0.92 : 0.35)
        case .error:
            return accentColor.opacity(0.85)
        case .success:
            return accentColor.opacity(0.80)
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
                .overlay(
                    Circle()
                        .strokeBorder(borderStrokeColor, lineWidth: item.status == .waiting ? 1.5 : 1.0)
                        .animation(shouldPulse ? .easeInOut(duration: 0.95).repeatForever(autoreverses: true) : .default, value: pulsePhase)
                )
                .shadow(color: isHovered ? Color.black.opacity(0.55) : .clear, radius: 4, y: 1)

            // Outer ultra-thin progress ring
            if item.builtinKind == .timer {
                TimelineView(.animation(minimumInterval: 0.25)) { timeline in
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
                Circle()
                    .strokeBorder(accentColor.opacity(pulsePhase ? 0.55 : 0.16), lineWidth: 2.0)
                    .padding(2.4)
                    .animation(.easeInOut(duration: 0.95).repeatForever(autoreverses: true), value: pulsePhase)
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
        .animation(.spring(response: 0.36, dampingFraction: 0.78), value: appeared)
        .animation(.spring(response: 0.25, dampingFraction: 0.78), value: isHovered)
        .onAppear {
            appeared = true
            pulsePhase = shouldPulse
        }
        .onChange(of: item.id) { _, _ in
            pulsePhase = false
            if shouldPulse {
                DispatchQueue.main.async {
                    pulsePhase = true
                }
            }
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
    let onAction: (LiveActivityAction) -> Void

    @State private var pulse: Bool = false

    private var accentColor: Color {
        switch item.status {
        case .waiting:
            return Color(red: 0.96, green: 0.62, blue: 0.04)
        case .error:
            return Color(red: 0.94, green: 0.27, blue: 0.27)
        case .success:
            return Color(red: 0.13, green: 0.77, blue: 0.37)
        case .running:
            return liveActivityColor(hex: item.accentHex)
        }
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
                } else {
                    Circle()
                        .fill(accentColor.opacity(pulse ? 0.28 : 0.10))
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
                .truncationMode(.tail)
                .frame(maxWidth: 220, alignment: .leading)

            // Optional compact progress badge
            if !item.compactText.isEmpty {
                Text(item.compactText)
                    .font(.system(size: 10.0, weight: .bold, design: .monospaced))
                    .foregroundStyle(accentColor)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(accentColor.opacity(0.16)))
                    .lineLimit(1)
            }

            // Up to 2 whitelisted quick action pills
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
                        .background(Capsule().fill(btnColor.opacity(0.82)))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: pillHeight, alignment: .center)
        .onAppear {
            if item.status == .waiting || item.isIndeterminate {
                withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                    pulse = true
                }
            }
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
    default: return "bolt.fill"
    }
}
