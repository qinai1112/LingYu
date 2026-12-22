import AppKit
import Combine
import Defaults
import QuartzCore
import SwiftUI

// MARK: - Panel 1 SwiftUI View: Floating Rounded Capsule / Glow Edge Bar

// Animate only the visual rail after AppKit has assigned its final frame.
// The tracking overlay stays full size throughout, including rapid re-entry.
struct EdgeRailEntrance: ViewModifier {
    let side: AiEdgeHudDockSide
    let animate: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var revealed = false

    func body(content: Content) -> some View {
        let ready = revealed || !animate || reduceMotion
        let bottom = side == .bottom
        let anchor: UnitPoint = bottom ? .bottom : (side == .left ? .leading : .trailing)
        content
            .scaleEffect(x: ready ? 1 : (bottom ? 0.78 : 0.48),
                         y: ready ? 1 : (bottom ? 0.48 : 0.78), anchor: anchor)
            .offset(x: ready || bottom ? 0 : (side == .left ? -18 : 18),
                    y: !ready && bottom ? 18 : 0)
            .opacity(ready ? 1 : 0.25)
            .task {
                guard !revealed else { return }
                guard animate && !reduceMotion else { revealed = true; return }
                try? await Task.sleep(for: .milliseconds(16))
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.24)) { revealed = true }
            }
    }
}

struct AiEdgeHudRailRootView: View {
    @ObservedObject var state: AiEdgeHudState
    unowned let controller: AiEdgeHudController
    @ObservedObject var quota = AiQuotaManager.shared
    @ObservedObject var hub = LiveActivityHub.shared
    @Default(.aiEdgeHudStyle) private var styleRaw
    @Default(.aiEdgeHudSide) private var sideRaw
    @Default(.aiEdgeHudShowPercent) private var showPercent
    @Default(.aiEdgeHudShowAgents) private var showAgents
    @Default(.aiEdgeHudSize) private var hudSize
    @Default(.aiQuotaShowRemaining) private var showRemaining
    @Default(.enableShadow) private var enableShadow

    private var s: CGFloat { hudSize.scaleFactor }

    private var side: AiEdgeHudDockSide {
        AiEdgeHudDockSide(rawValue: sideRaw) ?? .left
    }

    private var items: [AiQuotaSnapshotItem] {
        Array(quota.visibleSnapshots.prefix(12))
    }

    private var activeAgents: [LiveActivityItem] {
        showAgents ? hub.externalActivities.filter { $0.source == .aiAgent } : []
    }

    /// Assign 1-based mini badge index for providers that appear multiple times (e.g. 2 Antigravity accounts).
    private func multiAccountBadge(for index: Int) -> Int? {
        guard index < items.count else { return nil }
        let pid = items[index].providerId
        let matches = items.enumerated().filter { $0.element.providerId == pid }
        guard matches.count > 1 else { return nil }
        if let pos = matches.firstIndex(where: { $0.offset == index }) {
            return pos + 1
        }
        return nil
    }

    private func matchingAgentStatus(for index: Int) -> LiveActivityStatus? {
        guard index < items.count else { return nil }
        return controller.matchingLiveAgent(for: items[index])?.status
    }

    var body: some View {
        ZStack {
            if state.isExpandedRail {
                floatingCapsuleView
                    .modifier(EdgeRailEntrance(side: side, animate: styleRaw == AiEdgeHudDisplayStyle.glowBar.rawValue))
            } else {
                glowEdgeStripView
            }
            EdgeHudRailInteractionOverlay(controller: controller)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: L0 · Ultra-Thin Glowing Edge Strip (Default B)

    private var glowEdgeStripView: some View {
        let isBottom = (side == .bottom)
        let radii: RectangleCornerRadii = {
            switch side {
            case .left: return RectangleCornerRadii(topLeading: 0, bottomLeading: 0, bottomTrailing: 5, topTrailing: 5)
            case .right: return RectangleCornerRadii(topLeading: 5, bottomLeading: 5, bottomTrailing: 0, topTrailing: 0)
            case .bottom: return RectangleCornerRadii(topLeading: 5, bottomLeading: 0, bottomTrailing: 0, topTrailing: 5)
            }
        }()

        return Group {
            if isBottom {
                HStack(spacing: 4) { glowSegments(horizontal: true) }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
            } else {
                VStack(spacing: 4) { glowSegments(horizontal: false) }
                    .padding(.vertical, 8)
                    .padding(.horizontal, 3)
            }
        }
        .background(
            UnevenRoundedRectangle(cornerRadii: radii, style: .continuous)
                .fill(Color(red: 0.05, green: 0.05, blue: 0.06).opacity(0.94))
                .overlay(
                    UnevenRoundedRectangle(cornerRadii: radii, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.7)
                )
        )
        .frame(
            maxWidth: .infinity,
            maxHeight: .infinity,
            alignment: side == .left ? .leading : (side == .right ? .trailing : .bottom)
        )
    }

    @ViewBuilder
    private func glowSegments(horizontal: Bool) -> some View {
        let barThick = round(3.5 * s * 2) / 2
        let barLen = round(14.0 * s)
        let emptyLen = round(18.0 * s)
        let dotSize = round(5.0 * s)
        if items.isEmpty {
            Capsule()
                .fill(Color.cyan.opacity(0.75))
                .frame(width: horizontal ? emptyLen : barThick, height: horizontal ? barThick : emptyLen)
        } else {
            ForEach(items) { item in
                let col = AiQuotaHealthHelper.glowSegmentColor(for: item)
                Capsule()
                    .fill(col)
                    .frame(width: horizontal ? barLen : barThick, height: horizontal ? barThick : barLen)
                    .shadow(color: col.opacity(0.75), radius: 2.5 * s)
            }
        }
        if !activeAgents.isEmpty {
            let waiting = activeAgents.contains(where: { $0.status == .waiting })
            let dotCol: Color = waiting ? .orange : .cyan
            if AiEdgeHudState.useLegacySwiftUIHudAnimations {
                TimelineView(.animation(minimumInterval: 1.0 / 20.0, paused: !state.isRailVisuallyActive)) { tl in
                    let wave = 0.55 + 0.45 * sin(tl.date.timeIntervalSinceReferenceDate * 4.2)
                    Circle()
                        .fill(dotCol.opacity(wave))
                        .frame(width: dotSize, height: dotSize)
                        .shadow(color: dotCol.opacity(0.85), radius: 3 * s)
                }
                .padding(horizontal ? .leading : .top, 2)
            } else {
                HudBreathingDotLayerView(
                    nsColor: waiting ? NSColor.systemOrange : NSColor.systemCyan,
                    isActive: state.isRailVisuallyActive
                )
                .frame(width: dotSize, height: dotSize)
                .padding(horizontal ? .leading : .top, 2)
            }
        }
    }

    // MARK: L0/L1 · Floating Fully-Rounded Agent-HUD Capsule

    private var floatingCapsuleView: some View {
        let isBottom = (side == .bottom)
        let cornerRadius: CGFloat = round(((showPercent && !isBottom) ? 18 : 23) * s)

        return Group {
            if isBottom {
                HStack(spacing: 0) {
                    capsuleIcons(horizontal: true)
                }
                .padding(.horizontal, controller.effectiveCapsulePadding)
                .frame(height: controller.effectiveRingOnlyWidth)
            } else {
                VStack(spacing: 0) {
                    capsuleIcons(horizontal: false)
                }
                .padding(.vertical, controller.effectiveCapsulePadding)
                .frame(width: showPercent ? controller.effectivePercentRowWidth : controller.effectiveRingOnlyWidth)
            }
        }
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .environment(\.colorScheme, .dark)
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(Color(red: 0.04, green: 0.05, blue: 0.07).opacity(0.84))
            }
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        state.isDraggingEdge
                            ? AnyShapeStyle(Color.white.opacity(0.72))
                            : AnyShapeStyle(IslandStyle.liquidGlassBorder(topLeadingOpacity: 0.36, midOpacity: 0.06, bottomTrailingOpacity: 0.18)),
                        style: state.isDraggingEdge
                            ? StrokeStyle(lineWidth: 1.2, dash: [4, 3])
                            : StrokeStyle(lineWidth: 0.95)
                    )
            )
        )
        .shadow(
            color: enableShadow ? Color.black.opacity(0.24) : .clear,
            radius: enableShadow ? 4 : 0,
            x: 0,
            y: enableShadow ? 1 : 0
        )
        .padding(AiEdgeHudController.capsuleInset)
    }

    @ViewBuilder
    private func capsuleIcons(horizontal: Bool) -> some View {
        if items.isEmpty {
            Image(systemName: "gauge.with.dots.needle.67percent")
                .font(.system(size: round(14 * s), weight: .semibold))
                .foregroundStyle(Color.cyan)
                .frame(width: controller.effectiveSlotPitch, height: controller.effectiveSlotPitch)
        } else {
            ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                EdgeHudRingSlotView(
                    item: item,
                    accountIndexBadge: multiAccountBadge(for: idx),
                    agentStatus: matchingAgentStatus(for: idx),
                    isHovered: state.hoveredItemId == item.id,
                    isSelected: state.selectedItemId == item.id,
                    showRemaining: showRemaining,
                    showPercent: showPercent,
                    horizontal: horizontal,
                    isHudVisible: state.isRailVisuallyActive,
                    scale: s,
                    slotPitch: controller.effectiveSlotPitch,
                    percentRowWidth: controller.effectivePercentRowWidth,
                    bottomPercentPitch: controller.effectiveBottomPercentPitch
                )
                .equatable()
            }
        }
    }
}

// MARK: - Single Dual-Ring Icon Slot (1:1 agent-hud-open style)

struct EdgeHudRingSlotView: View, Equatable {
    let item: AiQuotaSnapshotItem
    let accountIndexBadge: Int?
    let agentStatus: LiveActivityStatus?
    let isHovered: Bool
    let isSelected: Bool
    let showRemaining: Bool
    let showPercent: Bool
    let horizontal: Bool
    let isHudVisible: Bool
    let scale: CGFloat
    let slotPitch: CGFloat
    let percentRowWidth: CGFloat
    let bottomPercentPitch: CGFloat

    static func == (lhs: EdgeHudRingSlotView, rhs: EdgeHudRingSlotView) -> Bool {
        lhs.item.id == rhs.item.id
            && lhs.item.available == rhs.item.available
            && lhs.item.primaryRemainingPercent == rhs.item.primaryRemainingPercent
            && lhs.item.secondary?.remainingPercent == rhs.item.secondary?.remainingPercent
            && lhs.item.formattedCenterText(showRemaining: lhs.showRemaining) == rhs.item.formattedCenterText(showRemaining: rhs.showRemaining)
            && lhs.accountIndexBadge == rhs.accountIndexBadge
            && lhs.agentStatus == rhs.agentStatus
            && lhs.isHovered == rhs.isHovered
            && lhs.isSelected == rhs.isSelected
            && lhs.showRemaining == rhs.showRemaining
            && lhs.showPercent == rhs.showPercent
            && lhs.horizontal == rhs.horizontal
            && lhs.isHudVisible == rhs.isHudVisible
            && lhs.scale == rhs.scale
            && lhs.slotPitch == rhs.slotPitch
    }

    var body: some View {
        let primaryVal = item.available
            ? (showRemaining ? item.primaryRemainingPercent : (100.0 - item.primaryRemainingPercent))
            : 0.0
        let secVal: Double? = (item.available && item.secondary != nil)
            ? (showRemaining ? item.secondary!.remainingPercent : item.secondary!.usedPercent)
            : nil
        let ringColor = AiQuotaHealthHelper.healthColor(for: item)
        let brand = item.provider?.brandColor ?? Color.cyan
        let numColor = AiQuotaHealthHelper.percentTextColor(for: item, showRemaining: showRemaining)

        let hoverDiam = round(36 * scale)
        let outerDiam = round(31 * scale)
        let outerLine = 2.5 * scale
        let innerDiam = round(23 * scale)
        let innerLine = 1.5 * scale
        let orbitDiam = round(35 * scale)
        let iconSize = round(13 * scale)
        let dotDiam = round(6.5 * scale)
        let dotOffset = round(12 * scale)
        let badgeDiam = round(11 * scale)

        let ringView = ZStack {
            if isSelected || isHovered {
                Circle()
                    .fill(Color.white.opacity(isSelected ? 0.14 : 0.08))
                    .frame(width: hoverDiam, height: hoverDiam)
            }

            // Outer 5h / primary ring (subtle track so luminous arc pops like agent-hud-open)
            Circle()
                .stroke(Color.white.opacity(0.10), lineWidth: outerLine)
                .frame(width: outerDiam, height: outerDiam)

            if primaryVal > 0.5 {
                Circle()
                    .trim(from: 0, to: CGFloat(min(1.0, max(0.0, primaryVal / 100.0))))
                    .stroke(ringColor, style: StrokeStyle(lineWidth: outerLine, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .frame(width: outerDiam, height: outerDiam)
                    .animation(.spring(response: 0.40, dampingFraction: 0.85), value: primaryVal)
            }

            // Inner 7d / secondary ring
            if let sec = secVal {
                Circle()
                    .stroke(Color.white.opacity(0.08), lineWidth: innerLine)
                    .frame(width: innerDiam, height: innerDiam)
                if sec > 0.5 {
                    Circle()
                        .trim(from: 0, to: CGFloat(min(1.0, max(0.0, sec / 100.0))))
                        .stroke(brand.opacity(0.86), style: StrokeStyle(lineWidth: innerLine, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .frame(width: innerDiam, height: innerDiam)
                        .animation(.spring(response: 0.40, dampingFraction: 0.85), value: sec)
                }
            }

            // Animated rotating orbital arc when an Agent on this provider is running or waiting (agent-hud-open 00:14)
            if let status = agentStatus, status == .running || status == .waiting {
                let isWaiting = (status == .waiting)
                let arcColor: Color = isWaiting ? .orange : .cyan
                if AiEdgeHudState.useLegacySwiftUIHudAnimations {
                    TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !isHudVisible)) { tl in
                        let angle = (tl.date.timeIntervalSinceReferenceDate * 210.0).truncatingRemainder(dividingBy: 360.0)
                        Circle()
                            .trim(from: 0.0, to: 0.28)
                            .stroke(
                                AngularGradient(
                                    colors: [arcColor.opacity(0.0), arcColor.opacity(0.95)],
                                    center: .center
                                ),
                                style: StrokeStyle(lineWidth: 2.2 * scale, lineCap: .round)
                            )
                            .frame(width: orbitDiam, height: orbitDiam)
                            .rotationEffect(.degrees(angle))
                    }
                } else {
                    HudOrbitalArcLayerView(
                        slotId: item.id,
                        nsColor: isWaiting ? NSColor.systemOrange : NSColor.systemCyan,
                        isActive: isHudVisible
                    )
                    .frame(width: orbitDiam, height: orbitDiam)
                    .allowsHitTesting(false)
                }
            }

            // Provider brand icon centered cleanly inside ring
            if let p = item.provider {
                AiProviderIconView(provider: p, size: iconSize)
            }

            // Live Agent status dot (top-right) when active
            if let status = agentStatus {
                let dotColor: Color = {
                    switch status {
                    case .waiting: return .orange
                    case .success: return .green
                    case .error: return Color(red: 0.94, green: 0.27, blue: 0.27)
                    case .quiet: return Color.white.opacity(0.60)
                    case .unknown: return Color(red: 0.66, green: 0.55, blue: 0.98)
                    case .running: return .cyan
                    }
                }()
                Circle()
                    .fill(dotColor)
                    .frame(width: dotDiam, height: dotDiam)
                    .overlay(Circle().strokeBorder(Color.black, lineWidth: 1))
                    .offset(x: dotOffset, y: -dotOffset)
            }

            // Multi-account tiny badge ("1" / "2") at bottom-right so duplicate providers are distinct
            if let badge = accountIndexBadge {
                Text("\(badge)")
                    .font(.system(size: round(7.5 * scale), weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .frame(width: badgeDiam, height: badgeDiam)
                    .background(Circle().fill(Color(red: 0.14, green: 0.14, blue: 0.17)))
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.30), lineWidth: 0.6))
                    .offset(x: dotOffset, y: dotOffset)
            }
        }
        .frame(width: hoverDiam, height: hoverDiam)
        .scaleEffect(isHovered && !isSelected ? 1.07 : 1.0)
        .animation(.spring(response: 0.24, dampingFraction: 0.72), value: isHovered)
        .animation(.spring(response: 0.24, dampingFraction: 0.76), value: isSelected)

        if showPercent {
            HStack(spacing: round(5 * scale)) {
                ringView
                Text(item.available ? item.formattedCenterText(showRemaining: showRemaining) : "--")
                    .font(.system(size: round(12 * scale), weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .foregroundStyle(numColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                if !horizontal {
                    Spacer(minLength: 0)
                }
            }
            .padding(.horizontal, round((horizontal ? 4 : 7) * scale))
            .frame(
                width: horizontal ? bottomPercentPitch : percentRowWidth,
                height: slotPitch
            )
        } else {
            ringView
                .frame(width: slotPitch, height: slotPitch)
        }
    }
}


// MARK: - Single Unified AppKit Interaction Overlay for Rail (Hover + Click + Drag Anywhere + Right-Click)

struct EdgeHudRailInteractionOverlay: NSViewRepresentable {
    unowned let controller: AiEdgeHudController

    func makeNSView(context: Context) -> RailInteractNSView {
        let v = RailInteractNSView()
        v.controller = controller
        return v
    }

    func updateNSView(_ nsView: RailInteractNSView, context: Context) {
        nsView.controller = controller
    }

    final class RailInteractNSView: NSView {
        weak var controller: AiEdgeHudController?
        private var trackingArea: NSTrackingArea?
        private var mouseDownScreenPoint: NSPoint?
        private var isDragging = false

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let existing = trackingArea { removeTrackingArea(existing) }
            let area = NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingArea = area
        }

        override func mouseEntered(with event: NSEvent) {
            Task { @MainActor [weak self] in
                self?.controller?.handleRailMouseEntered()
            }
        }

        override func mouseMoved(with event: NSEvent) {
            Task { @MainActor [weak self] in
                self?.controller?.handlePointerMoved(screenPoint: NSEvent.mouseLocation)
            }
        }

        override func mouseExited(with event: NSEvent) {
            Task { @MainActor [weak self] in
                self?.controller?.handlePointerMoved(screenPoint: NSEvent.mouseLocation)
            }
        }

        override func mouseDown(with event: NSEvent) {
            mouseDownScreenPoint = NSEvent.mouseLocation
            isDragging = false
        }

        override func mouseDragged(with event: NSEvent) {
            guard let start = mouseDownScreenPoint else { return }
            let now = NSEvent.mouseLocation
            if !isDragging && hypot(now.x - start.x, now.y - start.y) >= 5.0 {
                isDragging = true
            }
            if isDragging {
                Task { @MainActor [weak self] in
                    self?.controller?.handleDragChanged(screenPoint: now, startPoint: start)
                }
            }
        }

        override func mouseUp(with event: NSEvent) {
            let wasDragging = isDragging
            let pt = NSEvent.mouseLocation
            let clicks = event.clickCount
            mouseDownScreenPoint = nil
            isDragging = false
            Task { @MainActor [weak self] in
                if wasDragging {
                    self?.controller?.handleDragEnded()
                } else if clicks == 2 {
                    withAnimation(.spring(response: 0.30, dampingFraction: 0.80)) {
                        Defaults[.aiEdgeHudShowPercent].toggle()
                    }
                } else {
                    self?.controller?.handleIconClick(atScreenPoint: pt)
                }
            }
        }

        override func rightMouseDown(with event: NSEvent) {
            Task { @MainActor [weak self] in
                guard let self, let controller = self.controller else { return }
                let menu = controller.makeContextMenu()
                NSMenu.popUpContextMenu(menu, with: event, for: self)
            }
        }
    }
}
