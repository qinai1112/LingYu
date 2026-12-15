//
//  AiEdgeHudWindow.swift
//  boringNotch
//
//  Agent-HUD-inspired screen-edge AI Quota & Live Agent HUD + Full AI Usage Statistics Window.
//  - Zero extra polling: observes AiQuotaManager.shared & LiveActivityHub.shared directly.
//  - L0 Default Glow Edge Bar (~7pt breathing quota health strip, springs out on hover)
//    OR switchable Always-Visible 42pt Concentric Dual-Ring Icon Rail.
//  - L1 Hover Single-Line Quick Pill (zero click, non-activating).
//  - L2 Click Single-Provider Detail Card (dual progress bars + clickable Burn-Rate toggle + 14d mini bars).
//  - L3 Live Agent / Approval / Reply Floating Cards (Approve / Deny / Return to session).
//  - Full AI Usage Statistics Window (30-day heatmap, daily bars, provider breakdown, KPIs).
//

import AppKit
import Combine
import Defaults
import SwiftUI

// MARK: - Enums & Burn-Rate Math

enum AiEdgeHudDisplayStyle: String, CaseIterable, Identifiable {
    case glowBar = "glowBar"
    case iconRail = "iconRail"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .glowBar: return "光晕细条（碰边滑出，推荐）"
        case .iconRail: return "常驻圆环图标列"
        }
    }
}

enum AiEdgeHudDockSide: String, CaseIterable, Identifiable {
    case left = "left"
    case right = "right"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .left: return "屏幕左侧边缘"
        case .right: return "屏幕右侧边缘"
        }
    }
}

private enum AiQuotaHealthHelper {
    static func healthColor(for item: AiQuotaSnapshotItem) -> Color {
        guard item.available else { return Color.white.opacity(0.28) }
        let worstRemaining: Double = {
            if let sec = item.secondary {
                return min(item.primaryRemainingPercent, sec.remainingPercent)
            }
            return item.primaryRemainingPercent
        }()
        let used = 100.0 - worstRemaining
        if used >= 90 {
            return Color(red: 0.94, green: 0.27, blue: 0.27) // Coral red
        } else if used >= 70 {
            return Color(red: 0.96, green: 0.65, blue: 0.14) // Amber yellow
        } else {
            return item.provider?.brandColor ?? Color(red: 0.13, green: 0.77, blue: 0.37)
        }
    }

    static func glowSegmentColor(for item: AiQuotaSnapshotItem) -> Color {
        guard item.available else { return Color.white.opacity(0.25) }
        let worstRemaining = item.secondary.map { min(item.primaryRemainingPercent, $0.remainingPercent) } ?? item.primaryRemainingPercent
        let used = 100.0 - worstRemaining
        if used >= 90 {
            return Color(red: 0.94, green: 0.27, blue: 0.27)
        } else if used >= 70 {
            return Color(red: 0.96, green: 0.65, blue: 0.14)
        } else {
            return Color(red: 0.18, green: 0.80, blue: 0.44)
        }
    }

    static func burnRateSummary(for window: AiQuotaWindow, now: Date = Date()) -> (rateText: String, etaText: String, isRisky: Bool) {
        let used = window.usedPercent
        guard let epoch = window.resetEpoch, epoch > 0 else {
            return ("速率待采样", "无重置时间", false)
        }
        let remainingSec = max(0, epoch - now.timeIntervalSince1970)
        if remainingSec <= 30 {
            return ("即将重置", "准备回满", false)
        }
        let lowerLabel = window.label.lowercased()
        let isWeekly = lowerLabel.contains("周") || lowerLabel.contains("7") || lowerLabel.contains("week") || remainingSec > 6 * 3600
        let totalWindowSec: Double = isWeekly ? (7 * 24 * 3600) : (5 * 3600)
        let elapsedSec = max(300, totalWindowSec - remainingSec)

        if used < 0.8 {
            return ("0% / \(isWeekly ? "天" : "h")", "几乎未消耗", false)
        }

        let unitSec: Double = isWeekly ? 86400.0 : 3600.0
        let unitLabel = isWeekly ? "天" : "h"
        let ratePerUnit = used / (elapsedSec / unitSec)
        let rateText = String(format: "%.1f%% / %@", ratePerUnit, unitLabel)

        if window.remainingPercent <= 0.5 {
            return (rateText, "已触顶 · 等重置", true)
        }

        let secPerPct = elapsedSec / used
        let etaSec = window.remainingPercent * secPerPct
        if etaSec < remainingSec {
            let mins = max(1, Int(etaSec / 60.0))
            let eta: String
            if mins < 60 {
                eta = "约 \(mins)m 耗尽"
            } else if mins < 48 * 60 {
                eta = "约 \(mins / 60)h \(mins % 60)m 耗尽"
            } else {
                eta = "约 \(mins / (24 * 60))天 耗尽"
            }
            return (rateText, eta, true)
        } else {
            return (rateText, "节奏安全 · 有余量", false)
        }
    }
}

// MARK: - Observable State Shared Between Panel Controller & SwiftUI

@MainActor
final class AiEdgeHudState: ObservableObject {
    @Published var isRailHovered: Bool = false
    @Published var hoveredItemId: String? = nil
    @Published var selectedItemId: String? = nil
    @Published var showAgentsDrawer: Bool = false
    @Published var showBurnRate: Bool = false
    @Published var isDraggingEdge: Bool = false

    var isExpandedRail: Bool {
        let style = AiEdgeHudDisplayStyle(rawValue: Defaults[.aiEdgeHudStyle]) ?? .glowBar
        return style == .iconRail
            || isRailHovered
            || selectedItemId != nil
            || showAgentsDrawer
            || isDraggingEdge
    }

    var needsWideCanvas: Bool {
        hoveredItemId != nil || selectedItemId != nil || showAgentsDrawer
    }

    func collapseOverlays() {
        hoveredItemId = nil
        selectedItemId = nil
        showAgentsDrawer = false
    }
}

// MARK: - Non-Activating Edge HUD Panel

private final class AiEdgeHudPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: - Edge HUD Controller (Singleton, Zero Overhead When Disabled)

@MainActor
final class AiEdgeHudController: NSObject {
    static let shared = AiEdgeHudController()

    let state = AiEdgeHudState()
    private var panel: AiEdgeHudPanel?
    private var observers: Set<AnyCancellable> = []
    private var outsideClickMonitor: Any?
    private var escKeyMonitor: Any?
    private var hoverCollapseTask: Task<Void, Never>?
    private var autoAgentHideTask: Task<Void, Never>?
    private var lastAlertedAgentSignature: String = ""
    private var isStarted: Bool = false

    private override init() {
        super.init()
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true

        // Observe master switches & appearance settings
        Publishers.CombineLatest(
            Defaults.publisher(.aiQuotaEnabled).map(\.newValue),
            Defaults.publisher(.aiEdgeHudEnabled).map(\.newValue)
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] _, _ in
            self?.syncVisibilityAndLifecycle()
        }
        .store(in: &observers)

        Defaults.publisher(.aiEdgeHudStyle)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.state.objectWillChange.send()
                self?.relayoutPanel(animated: true)
            }
            .store(in: &observers)

        Defaults.publisher(.aiEdgeHudSide)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.relayoutPanel(animated: true)
            }
            .store(in: &observers)

        Defaults.publisher(.hideFromScreenRecording)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.applySharingType()
            }
            .store(in: &observers)

        Defaults.publisher(.aiEdgeHudHideInFullscreen)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.syncVisibilityAndLifecycle()
            }
            .store(in: &observers)

        FullscreenMediaDetector.shared.$fullscreenStatus
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.syncVisibilityAndLifecycle()
            }
            .store(in: &observers)

        AiQuotaManager.shared.$snapshots
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.relayoutPanel(animated: false)
            }
            .store(in: &observers)

        LiveActivityHub.shared.$externalActivities
            .receive(on: RunLoop.main)
            .sink { [weak self] activities in
                self?.handleExternalActivitiesChanged(activities)
            }
            .store(in: &observers)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenParamsChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        syncVisibilityAndLifecycle()
    }

    func stop() {
        hoverCollapseTask?.cancel()
        hoverCollapseTask = nil
        autoAgentHideTask?.cancel()
        autoAgentHideTask = nil
        removeOutsideMonitors()
        panel?.orderOut(nil)
        panel = nil
    }

    @objc private func handleScreenParamsChanged() {
        relayoutPanel(animated: false)
    }

    private var shouldBeActive: Bool {
        Defaults[.aiQuotaEnabled] && Defaults[.aiEdgeHudEnabled]
    }

    private func targetScreen() -> NSScreen? {
        let uuid = BoringViewCoordinator.shared.selectedScreenUUID
        if !uuid.isEmpty, let matched = NSScreen.screen(withUUID: uuid) {
            return matched
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    private func isTargetScreenFullscreen() -> Bool {
        guard Defaults[.aiEdgeHudHideInFullscreen],
              let uuid = targetScreen()?.displayUUID else { return false }
        return FullscreenMediaDetector.shared.fullscreenStatus[uuid] ?? false
    }

    func syncVisibilityAndLifecycle() {
        guard shouldBeActive else {
            stop()
            return
        }

        if isTargetScreenFullscreen() {
            state.collapseOverlays()
            panel?.orderOut(nil)
            return
        }

        ensurePanelCreated()
        relayoutPanel(animated: false)
        panel?.orderFrontRegardless()
    }

    private func ensurePanelCreated() {
        guard panel == nil else { return }

        let p = AiEdgeHudPanel(
            contentRect: NSRect(x: 0, y: 0, width: 56, height: 220),
            styleMask: [.borderless, .nonactivatingPanel, .utilityWindow, .hudWindow],
            backing: .buffered,
            defer: false
        )
        p.isFloatingPanel = true
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.isMovable = false
        p.isReleasedWhenClosed = false
        p.level = .mainMenu + 2
        p.appearance = NSAppearance(named: .darkAqua)
        p.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle
        ]

        let root = AiEdgeHudRootView(state: state, controller: self)
        let host = NSHostingView(rootView: root)
        host.sizingOptions = []
        p.contentView = host

        panel = p
        applySharingType()
    }

    private func applySharingType() {
        panel?.sharingType = Defaults[.hideFromScreenRecording] ? .none : .readOnly
    }

    // MARK: - Dynamic Panel Framing (Zero Idle Click-Stealing)

    private func desiredPanelSize() -> CGSize {
        let itemsCount = max(1, min(8, AiQuotaManager.shared.visibleSnapshots.count))
        let hasAgents = Defaults[.aiEdgeHudShowAgents] && !LiveActivityHub.shared.externalActivities.isEmpty
        let railH = CGFloat(itemsCount) * 38.0 + (hasAgents ? 38.0 : 0.0) + 40.0
        let baseH = max(120, min(420, railH))

        let width: CGFloat
        let height: CGFloat
        if state.selectedItemId != nil || state.showAgentsDrawer {
            width = 344
            height = max(baseH, 260)
        } else if state.hoveredItemId != nil {
            width = 336
            height = max(baseH, 120)
        } else if state.isExpandedRail {
            width = 58
            height = baseH
        } else {
            // Ultra-thin trigger zone for glowBar mode: only 16pt wide at screen edge!
            width = 16
            height = max(92, CGFloat(itemsCount) * 22.0 + (hasAgents ? 20.0 : 0.0) + 24.0)
        }
        return CGSize(width: width, height: height)
    }

    func relayoutPanel(animated: Bool) {
        guard let panel, let screen = targetScreen() else { return }
        let frame = screen.visibleFrame
        let size = desiredPanelSize()
        let side = AiEdgeHudDockSide(rawValue: Defaults[.aiEdgeHudSide]) ?? .left
        let ratio = min(0.86, max(0.14, Defaults[.aiEdgeHudVerticalRatio]))

        let x: CGFloat = (side == .left) ? frame.minX : (frame.maxX - size.width)
        let centerY = frame.minY + frame.height * (1.0 - ratio)
        let rawY = centerY - size.height / 2.0
        let clampedY = max(frame.minY + 16, min(frame.maxY - size.height - 16, rawY))

        let targetRect = NSRect(x: round(x), y: round(clampedY), width: size.width, height: size.height)
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.16
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrame(targetRect, display: true)
            }
        } else {
            panel.setFrame(targetRect, display: true)
        }
    }

    // MARK: - Interaction State Management

    func setRailHovered(_ hovering: Bool) {
        hoverCollapseTask?.cancel()
        hoverCollapseTask = nil

        if hovering {
            if !state.isRailHovered {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                    state.isRailHovered = true
                }
                relayoutPanel(animated: false)
            }
        } else {
            hoverCollapseTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(160))
                guard !Task.isCancelled, let self else { return }
                if self.state.selectedItemId == nil && !self.state.showAgentsDrawer && !self.state.isDraggingEdge {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                        self.state.hoveredItemId = nil
                        self.state.isRailHovered = false
                    }
                    self.relayoutPanel(animated: false)
                }
            }
        }
    }

    func setHoveredItem(_ id: String?) {
        if id != nil {
            hoverCollapseTask?.cancel()
            hoverCollapseTask = nil
        }
        guard state.selectedItemId == nil && !state.showAgentsDrawer else { return }
        if state.hoveredItemId != id {
            withAnimation(.easeOut(duration: 0.14)) {
                state.hoveredItemId = id
            }
            relayoutPanel(animated: false)
        }
    }

    func toggleSelectItem(_ id: String) {
        hoverCollapseTask?.cancel()
        withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) {
            if state.selectedItemId == id {
                state.selectedItemId = nil
                removeOutsideMonitors()
            } else {
                state.showAgentsDrawer = false
                state.hoveredItemId = nil
                state.selectedItemId = id
                installOutsideMonitors()
                if AiQuotaManager.shared.billingSummary == nil {
                    Task { await AiQuotaManager.shared.refreshBilling(forceRescan: false) }
                }
            }
        }
        relayoutPanel(animated: false)
    }

    func toggleAgentsDrawer() {
        hoverCollapseTask?.cancel()
        withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) {
            if state.showAgentsDrawer {
                state.showAgentsDrawer = false
                removeOutsideMonitors()
            } else {
                state.selectedItemId = nil
                state.hoveredItemId = nil
                state.showAgentsDrawer = true
                installOutsideMonitors()
            }
        }
        relayoutPanel(animated: false)
    }

    func dismissOverlays() {
        autoAgentHideTask?.cancel()
        removeOutsideMonitors()
        withAnimation(.spring(response: 0.26, dampingFraction: 0.88)) {
            state.collapseOverlays()
            if !isCursorInsidePanel() {
                state.isRailHovered = false
            }
        }
        relayoutPanel(animated: false)
    }

    private func isCursorInsidePanel() -> Bool {
        guard let panel else { return false }
        return panel.frame.contains(NSEvent.mouseLocation)
    }

    func handleDragChanged(screenPoint: NSPoint) {
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(screenPoint) }) ?? targetScreen() else { return }
        if !state.isDraggingEdge {
            state.isDraggingEdge = true
            state.collapseOverlays()
        }
        let vf = screen.visibleFrame
        let newSide: AiEdgeHudDockSide = screenPoint.x < vf.midX ? .left : .right
        if Defaults[.aiEdgeHudSide] != newSide.rawValue {
            Defaults[.aiEdgeHudSide] = newSide.rawValue
        }
        let ratio = 1.0 - Double((screenPoint.y - vf.minY) / max(1, vf.height))
        Defaults[.aiEdgeHudVerticalRatio] = min(0.86, max(0.14, ratio))
        relayoutPanel(animated: false)
    }

    func handleDragEnded() {
        state.isDraggingEdge = false
        relayoutPanel(animated: true)
    }

    private func handleExternalActivitiesChanged(_ activities: [LiveActivityItem]) {
        guard shouldBeActive, Defaults[.aiEdgeHudShowAgents] else { return }
        relayoutPanel(animated: false)

        // Automatically pop Agent card when an agent needs approval (.waiting) or finishes (.success)
        if let urgent = activities.first(where: { $0.status == .waiting || $0.status == .success }) {
            let sig = "\(urgent.id)|\(urgent.status.rawValue)|\(urgent.title)"
            guard sig != lastAlertedAgentSignature else { return }
            lastAlertedAgentSignature = sig

            if state.selectedItemId == nil {
                withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) {
                    state.showAgentsDrawer = true
                    state.hoveredItemId = nil
                }
                installOutsideMonitors()
                relayoutPanel(animated: false)

                autoAgentHideTask?.cancel()
                if urgent.status == .success {
                    autoAgentHideTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .seconds(6))
                        guard !Task.isCancelled, let self else { return }
                        if !self.isCursorInsidePanel() && self.state.showAgentsDrawer {
                            self.dismissOverlays()
                        }
                    }
                }
            }
        } else if activities.isEmpty && state.showAgentsDrawer {
            dismissOverlays()
        }
    }

    private func installOutsideMonitors() {
        guard outsideClickMonitor == nil else { return }
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !self.isCursorInsidePanel() {
                    self.dismissOverlays()
                }
            }
        }
        escKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 { // Esc
                Task { @MainActor [weak self] in
                    self?.dismissOverlays()
                }
                return nil
            }
            return event
        }
    }

    private func removeOutsideMonitors() {
        if let m = outsideClickMonitor {
            NSEvent.removeMonitor(m)
            outsideClickMonitor = nil
        }
        if let k = escKeyMonitor {
            NSEvent.removeMonitor(k)
            escKeyMonitor = nil
        }
    }
}

// MARK: - Edge HUD Root SwiftUI View

private struct AiEdgeHudRootView: View {
    @ObservedObject var state: AiEdgeHudState
    unowned let controller: AiEdgeHudController
    @ObservedObject var quota = AiQuotaManager.shared
    @ObservedObject var hub = LiveActivityHub.shared
    @Default(.aiEdgeHudStyle) private var styleRaw
    @Default(.aiEdgeHudSide) private var sideRaw
    @Default(.aiEdgeHudShowPercent) private var showPercent
    @Default(.aiEdgeHudShowAgents) private var showAgents
    @Default(.aiQuotaShowRemaining) private var showRemaining

    private var isLeft: Bool {
        (AiEdgeHudDockSide(rawValue: sideRaw) ?? .left) == .left
    }

    private var items: [AiQuotaSnapshotItem] {
        Array(quota.visibleSnapshots.prefix(8))
    }

    private var activeAgents: [LiveActivityItem] {
        showAgents ? hub.externalActivities : []
    }

    private var hoveredItem: AiQuotaSnapshotItem? {
        guard let id = state.hoveredItemId else { return nil }
        return items.first(where: { $0.id == id })
    }

    private var selectedItem: AiQuotaSnapshotItem? {
        guard let id = state.selectedItemId else { return nil }
        return items.first(where: { $0.id == id })
    }

    var body: some View {
        let expanded = state.isExpandedRail
        HStack(alignment: .center, spacing: 8) {
            if !isLeft {
                Spacer(minLength: 0)
                inwardOverlayContent
            }

            if expanded {
                iconRailView
                    .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: isLeft ? .leading : .trailing)))
            } else {
                glowEdgeStripView
                    .transition(.opacity)
            }

            if isLeft {
                inwardOverlayContent
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: isLeft ? .leading : .trailing)
        .preciseHover { hovering in
            controller.setRailHovered(hovering)
        }
    }

    // MARK: L0 · Ultra-Thin Glowing Edge Strip (Default B)

    private var glowEdgeStripView: some View {
        let cornerRadii = isLeft
            ? RectangleCornerRadii(topLeading: 0, bottomLeading: 0, bottomTrailing: 5, topTrailing: 5)
            : RectangleCornerRadii(topLeading: 5, bottomLeading: 5, bottomTrailing: 0, topTrailing: 0)

        return VStack(spacing: 4) {
            if items.isEmpty {
                Capsule()
                    .fill(Color.cyan.opacity(0.65))
                    .frame(width: 3.5, height: 22)
            } else {
                ForEach(items) { item in
                    let color = AiQuotaHealthHelper.glowSegmentColor(for: item)
                    Capsule()
                        .fill(color)
                        .frame(width: 3.5, height: 16)
                        .shadow(color: color.opacity(0.85), radius: 3)
                }
            }

            if !activeAgents.isEmpty {
                let waiting = activeAgents.contains(where: { $0.status == .waiting })
                Circle()
                    .fill(waiting ? Color.orange : Color.cyan)
                    .frame(width: 5, height: 5)
                    .shadow(color: (waiting ? Color.orange : Color.cyan).opacity(0.9), radius: 3)
                    .padding(.top, 2)
            }
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 2.5)
        .background(
            UnevenRoundedRectangle(cornerRadii: cornerRadii, style: .continuous)
                .fill(Color.black.opacity(0.92))
                .overlay(
                    UnevenRoundedRectangle(cornerRadii: cornerRadii, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.7)
                )
        )
        .shadow(color: .black.opacity(0.55), radius: 5, x: isLeft ? 2 : -2, y: 0)
        // Extra transparent inward padding widens trigger hit area cleanly to ~14pt
        .padding(isLeft ? .trailing : .leading, 6)
        .contentShape(Rectangle())
    }

    // MARK: L0/L1 · 42pt Concentric Dual-Ring Icon Rail

    private var iconRailView: some View {
        let cornerRadii = isLeft
            ? RectangleCornerRadii(topLeading: 0, bottomLeading: 0, bottomTrailing: 15, topTrailing: 15)
            : RectangleCornerRadii(topLeading: 15, bottomLeading: 15, bottomTrailing: 0, topTrailing: 0)

        return VStack(spacing: 5) {
            // Drag Handle (drag anywhere along screen edge to reposition or switch left/right)
            EdgeHudDragHandle(
                onDragChanged: { pt in controller.handleDragChanged(screenPoint: pt) },
                onDragEnded: { controller.handleDragEnded() }
            )
            .frame(width: 34, height: 12)
            .help("按住上下拖动调高度，拖过屏幕中线可吸附另一侧边缘")

            if items.isEmpty {
                Button {
                    Task { await quota.refreshNow(force: true) }
                } label: {
                    Image(systemName: "gauge.with.dots.needle.67percent")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.cyan)
                        .frame(width: 32, height: 32)
                        .background(Circle().fill(Color.white.opacity(0.08)))
                }
                .buttonStyle(.plain)
                .help("点击探测 AI 额度")
            } else {
                ForEach(items) { item in
                    EdgeHudProviderIconButton(
                        item: item,
                        isSelected: state.selectedItemId == item.id,
                        isHovered: state.hoveredItemId == item.id,
                        showRemaining: showRemaining,
                        showPercent: showPercent,
                        onHoverChanged: { over in
                            controller.setHoveredItem(over ? item.id : (state.hoveredItemId == item.id ? nil : state.hoveredItemId))
                        },
                        onTap: {
                            controller.toggleSelectItem(item.id)
                        }
                    )
                }
            }

            if !activeAgents.isEmpty {
                Divider()
                    .background(Color.white.opacity(0.12))
                    .frame(width: 24)
                    .padding(.vertical, 1)

                let hasWaiting = activeAgents.contains(where: { $0.status == .waiting })
                Button {
                    controller.toggleAgentsDrawer()
                } label: {
                    ZStack(alignment: .topTrailing) {
                        Circle()
                            .fill(state.showAgentsDrawer ? Color.cyan.opacity(0.28) : (hasWaiting ? Color.orange.opacity(0.22) : Color.white.opacity(0.08)))
                            .frame(width: 30, height: 30)
                            .overlay(
                                Circle().strokeBorder(hasWaiting ? Color.orange.opacity(0.75) : Color.cyan.opacity(0.45), lineWidth: 1)
                            )
                        Image(systemName: hasWaiting ? "exclamationmark.bubble.fill" : "bolt.horizontal.fill")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(hasWaiting ? Color.orange : Color.cyan)
                            .frame(width: 30, height: 30)

                        Text("\(activeAgents.count)")
                            .font(.system(size: 8.5, weight: .bold, design: .rounded))
                            .foregroundStyle(.black)
                            .frame(width: 13, height: 13)
                            .background(Circle().fill(hasWaiting ? Color.orange : Color.cyan))
                            .offset(x: 2, y: -2)
                    }
                }
                .buttonStyle(.plain)
                .help("查看正在运行或等待审批的 AI Agent 会话")
            }

            // Tiny bottom stats shortcut
            Button {
                controller.dismissOverlays()
                AiUsageStatisticsWindowController.shared.showWindow()
            } label: {
                Image(systemName: "chart.bar.xaxis")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.55))
                    .frame(width: 26, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("打开 AI 用量与账单统计大窗")
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 5)
        .background(
            UnevenRoundedRectangle(cornerRadii: cornerRadii, style: .continuous)
                .fill(Color(red: 0.04, green: 0.04, blue: 0.05).opacity(0.96))
                .overlay(
                    UnevenRoundedRectangle(cornerRadii: cornerRadii, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8)
                )
        )
        .shadow(color: .black.opacity(0.62), radius: 10, x: isLeft ? 3 : -3, y: 2)
    }

    // MARK: L1 / L2 / L3 Inward Overlay Container

    @ViewBuilder
    private var inwardOverlayContent: some View {
        if let selected = selectedItem {
            EdgeHudDetailCardView(
                item: selected,
                showRemaining: showRemaining,
                showBurnRate: $state.showBurnRate,
                onClose: { controller.dismissOverlays() },
                onOpenStatistics: {
                    controller.dismissOverlays()
                    AiUsageStatisticsWindowController.shared.showWindow()
                },
                onOpenSettings: {
                    controller.dismissOverlays()
                    SettingsWindowController.shared.showWindow(tab: "AiQuota")
                }
            )
            .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: isLeft ? .leading : .trailing)))
        } else if state.showAgentsDrawer && !activeAgents.isEmpty {
            EdgeHudAgentsDrawerView(
                activities: activeAgents,
                onAction: { action, id in
                    hub.performAction(action, activityId: id)
                },
                onDismiss: { item in
                    hub.dismissActivity(item)
                },
                onClose: { controller.dismissOverlays() }
            )
            .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: isLeft ? .leading : .trailing)))
        } else if let hovered = hoveredItem {
            EdgeHudHoverQuickPill(item: hovered, showRemaining: showRemaining)
                .transition(.opacity)
        }
    }
}

// MARK: - Single Provider Icon + Concentric Mini Ring Button

private struct EdgeHudProviderIconButton: View {
    let item: AiQuotaSnapshotItem
    let isSelected: Bool
    let isHovered: Bool
    let showRemaining: Bool
    let showPercent: Bool
    let onHoverChanged: (Bool) -> Void
    let onTap: () -> Void

    var body: some View {
        let primaryVal = item.available
            ? (showRemaining ? item.primaryRemainingPercent : (100.0 - item.primaryRemainingPercent))
            : 0.0
        let secVal: Double? = (item.available && item.secondary != nil)
            ? (showRemaining ? item.secondary!.remainingPercent : item.secondary!.usedPercent)
            : nil
        let ringColor = AiQuotaHealthHelper.healthColor(for: item)
        let brand = item.provider?.brandColor ?? Color.cyan

        Button(action: onTap) {
            ZStack {
                if showPercent {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(isSelected ? Color.white.opacity(0.18) : (isHovered ? Color.white.opacity(0.11) : Color.white.opacity(0.05)))
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(isSelected ? ringColor.opacity(0.85) : Color.white.opacity(0.10), lineWidth: 1)
                        )
                    VStack(spacing: 1.5) {
                        if let p = item.provider {
                            AiProviderIconView(provider: p, size: 10.5)
                        }
                        Text(item.formattedCenterText(showRemaining: showRemaining))
                            .font(.system(size: 8.5, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(item.available ? ringColor : .gray)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                    .padding(.horizontal, 2)
                } else {
                    if isSelected || isHovered {
                        Circle()
                            .fill(Color.white.opacity(isSelected ? 0.16 : 0.09))
                            .frame(width: 34, height: 34)
                    }

                    // Outer 5h Ring
                    Circle()
                        .stroke(Color.white.opacity(0.14), lineWidth: 2.5)
                        .frame(width: 30, height: 30)

                    if item.available && primaryVal > 0.5 {
                        Circle()
                            .trim(from: 0, to: CGFloat(min(1.0, max(0.0, primaryVal / 100.0))))
                            .stroke(ringColor, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                            .frame(width: 30, height: 30)
                    }

                    // Inner 7d Ring (when available)
                    if let sec = secVal {
                        Circle()
                            .stroke(Color.white.opacity(0.10), lineWidth: 1.8)
                            .frame(width: 22.5, height: 22.5)

                        if sec > 0.5 {
                            Circle()
                                .trim(from: 0, to: CGFloat(min(1.0, max(0.0, sec / 100.0))))
                                .stroke(brand.opacity(0.82), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                                .frame(width: 22.5, height: 22.5)
                        }
                    }

                    if let p = item.provider {
                        AiProviderIconView(provider: p, size: 11.5)
                    }
                }
            }
            .frame(width: 34, height: 34)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .preciseHover(onHoverChanged)
    }
}

// MARK: - L1 Hover Single-Line Quick Pill

private struct EdgeHudHoverQuickPill: View {
    let item: AiQuotaSnapshotItem
    let showRemaining: Bool

    var body: some View {
        let color = AiQuotaHealthHelper.healthColor(for: item)
        let primaryText = item.formattedCenterText(showRemaining: showRemaining)
        let reset = item.primary?.formattedResetCountdown() ?? ""

        HStack(spacing: 6) {
            if let p = item.provider {
                AiProviderIconView(provider: p, size: 12)
            }
            Text(item.cardTitle)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)

            Text("·")
                .foregroundStyle(.white.opacity(0.35))

            if !item.available {
                Text(item.statusMessage ?? "暂无数据")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.gray)
            } else if item.isBalanceBased {
                Text("余额 \(primaryText)")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(color)
            } else {
                Text("\(showRemaining ? "剩" : "已用") \(primaryText)")
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(color)
                if !reset.isEmpty {
                    Text("(\(reset))")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.white.opacity(0.55))
                }
                if let sec = item.secondary {
                    let sv = Int(round(showRemaining ? sec.remainingPercent : sec.usedPercent))
                    Text("· 周 \(sv)%")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.75))
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            Capsule()
                .fill(Color(red: 0.04, green: 0.04, blue: 0.05).opacity(0.96))
                .overlay(Capsule().strokeBorder(color.opacity(0.38), lineWidth: 0.9))
        )
        .shadow(color: .black.opacity(0.55), radius: 8, y: 2)
        .fixedSize()
        .allowsHitTesting(false)
    }
}

// MARK: - L2 Click Single-Provider Detail Card (With Burn-Rate Toggle & 14d Mini Trend)

private struct EdgeHudDetailCardView: View {
    let item: AiQuotaSnapshotItem
    let showRemaining: Bool
    @Binding var showBurnRate: Bool
    let onClose: () -> Void
    let onOpenStatistics: () -> Void
    let onOpenSettings: () -> Void

    @ObservedObject var manager = AiQuotaManager.shared

    var body: some View {
        let brand = item.provider?.brandColor ?? Color.cyan
        let health = AiQuotaHealthHelper.healthColor(for: item)

        VStack(alignment: .leading, spacing: 8) {
            // Header
            HStack(spacing: 6) {
                if let p = item.provider {
                    AiProviderIconView(provider: p, size: 14)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.cardTitle)
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if let acc = item.accountLabel, !acc.isEmpty {
                        Text(acc)
                            .font(.system(size: 9.5))
                            .foregroundStyle(.white.opacity(0.52))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else if let plan = item.planLabel, !plan.isEmpty {
                        Text(plan)
                            .font(.system(size: 9.5))
                            .foregroundStyle(.white.opacity(0.52))
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)

                Button {
                    Task { await manager.refreshNow(force: true) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white.opacity(manager.isRefreshing ? 0.45 : 0.82))
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Color.white.opacity(0.08)))
                }
                .buttonStyle(.plain)
                .disabled(manager.isRefreshing)
                .help("立即刷新额度")

                Button(action: onOpenStatistics) {
                    Image(systemName: "chart.bar.xaxis")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color.cyan)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Color.cyan.opacity(0.14)))
                }
                .buttonStyle(.plain)
                .help("打开完整 AI 用量统计大窗")

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white.opacity(0.62))
                        .frame(width: 20, height: 20)
                        .background(Circle().fill(Color.white.opacity(0.07)))
                }
                .buttonStyle(.plain)
            }

            Divider().background(Color.white.opacity(0.10))

            // Quota Bars (Tap anywhere in quota area to toggle Remaining <-> Burn Rate)
            VStack(alignment: .leading, spacing: 7) {
                if !item.available {
                    Text(item.statusMessage ?? "暂未获取到该平台数据，请检查登录态或密钥")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.65))
                        .padding(.vertical, 6)
                } else if item.isBalanceBased {
                    HStack(alignment: .firstTextBaseline) {
                        Text("可用余额")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.65))
                        Spacer()
                        Text(item.formattedCenterText(showRemaining: true))
                            .font(.system(size: 18, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(health)
                    }
                    quotaProgressBar(ratio: item.primaryRemainingPercent / 100.0, tint: health)
                } else {
                    if let p = item.primary {
                        windowProgressRow(window: p, tint: health)
                    }
                    if let s = item.secondary {
                        let sUsed = s.usedPercent
                        let sColor = sUsed >= 90 ? Color(red: 0.94, green: 0.27, blue: 0.27) : (sUsed >= 70 ? Color.orange : brand.opacity(0.85))
                        windowProgressRow(window: s, tint: sColor)
                    }
                }
            }
            .padding(8)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.white.opacity(0.05))
            )
            .contentShape(Rectangle())
            .onTapGesture {
                if item.available && !item.isBalanceBased {
                    withAnimation(.easeOut(duration: 0.16)) {
                        showBurnRate.toggle()
                    }
                }
            }
            .help("点击切换「剩余额度 / 消耗速率与预计耗尽时间」")

            if item.available && !item.isBalanceBased {
                HStack {
                    Text(showBurnRate ? "当前显示：消耗速率 · 点击上方切回剩余比例" : "点击额度条可切换查看消耗速率")
                        .font(.system(size: 9))
                        .foregroundStyle(.white.opacity(0.42))
                    Spacer()
                }
            }

            // Mini 14-day Token / Cost Trend (reusing AiBillingSummary)
            if let summary = manager.billingSummary {
                let slice = Array(summary.daily30.suffix(14))
                let maxCost = max(0.01, slice.map(\.costUSD).max() ?? 0.01)
                let today = summary.today
                let month = summary.last30Days

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("近 14 日 Token 趋势")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.72))
                        Spacer()
                        Text("今日 \(manager.formatBillingCost(today.costUSD)) · 30天 \(manager.formatBillingCost(month.costUSD))")
                            .font(.system(size: 9, weight: .medium, design: .monospaced))
                            .foregroundStyle(Color.cyan.opacity(0.9))
                    }

                    HStack(alignment: .bottom, spacing: 3) {
                        ForEach(Array(slice.enumerated()), id: \.element.id) { idx, b in
                            let ratio = b.costUSD > 0 ? max(0.10, min(1.0, b.costUSD / maxCost)) : 0.05
                            let isLast = idx == slice.count - 1
                            RoundedRectangle(cornerRadius: 2, style: .continuous)
                                .fill(isLast ? Color.cyan : (b.costUSD > 0 ? brand.opacity(0.65) : Color.white.opacity(0.10)))
                                .frame(maxWidth: .infinity)
                                .frame(height: max(3, 28.0 * ratio))
                        }
                    }
                    .frame(height: 30, alignment: .bottom)
                }
                .padding(8)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.white.opacity(0.045))
                )
            }

            HStack {
                Button("平台设置") {
                    onOpenSettings()
                }
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.white.opacity(0.72))
                .buttonStyle(.plain)

                Spacer()

                Button("查看完整统计 →") {
                    onOpenStatistics()
                }
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Color.cyan)
                .buttonStyle(.plain)
            }
        }
        .padding(11)
        .frame(width: 274)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(red: 0.04, green: 0.04, blue: 0.05).opacity(0.97))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.9)
                )
        )
        .shadow(color: .black.opacity(0.68), radius: 14, y: 4)
    }

    @ViewBuilder
    private func windowProgressRow(window: AiQuotaWindow, tint: Color) -> some View {
        let ratio = (showRemaining ? window.remainingPercent : window.usedPercent) / 100.0
        let pctInt = Int(round(showRemaining ? window.remainingPercent : window.usedPercent))
        let burn = AiQuotaHealthHelper.burnRateSummary(for: window)

        VStack(alignment: .leading, spacing: 3.5) {
            HStack {
                Text(window.label)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.86))
                Spacer()
                if showBurnRate {
                    Text("\(burn.rateText) · \(burn.etaText)")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(burn.isRisky ? Color.orange : Color.cyan)
                        .lineLimit(1)
                } else {
                    Text("\(showRemaining ? "剩" : "已用") \(pctInt)%")
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(tint)
                    let reset = window.formattedResetCountdown()
                    if !reset.isEmpty {
                        Text("· \(reset)")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.white.opacity(0.52))
                    }
                }
            }
            quotaProgressBar(ratio: ratio, tint: tint)
        }
    }

    private func quotaProgressBar(ratio: Double, tint: Color) -> some View {
        let clamped = min(1.0, max(0.0, ratio))
        return GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.11))
                if clamped > 0.005 {
                    Capsule()
                        .fill(tint)
                        .frame(width: max(5, geo.size.width * CGFloat(clamped)))
                }
            }
        }
        .frame(height: 5.5)
    }
}

// MARK: - L3 Live Agent / Approval / Reply Drawer

private struct EdgeHudAgentsDrawerView: View {
    let activities: [LiveActivityItem]
    let onAction: (LiveActivityAction, String) -> Void
    let onDismiss: (LiveActivityItem) -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "bolt.horizontal.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.cyan)
                Text("AI Agent 实时动态 (\(activities.count))")
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundStyle(.white)
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white.opacity(0.6))
                        .frame(width: 20, height: 20)
                        .background(Circle().fill(Color.white.opacity(0.08)))
                }
                .buttonStyle(.plain)
            }

            ScrollView(.vertical) {
                VStack(spacing: 7) {
                    ForEach(activities.prefix(4)) { item in
                        agentCard(item)
                    }
                }
            }
            .scrollIndicators(.never)
            .frame(maxHeight: 220)
        }
        .padding(11)
        .frame(width: 274)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(red: 0.04, green: 0.04, blue: 0.05).opacity(0.97))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.15), lineWidth: 0.9)
                )
        )
        .shadow(color: .black.opacity(0.68), radius: 14, y: 4)
    }

    @ViewBuilder
    private func agentCard(_ item: LiveActivityItem) -> some View {
        let accent: Color = {
            switch item.status {
            case .waiting: return .orange
            case .error: return Color(red: 0.94, green: 0.27, blue: 0.27)
            case .success: return Color(red: 0.13, green: 0.77, blue: 0.37)
            case .running: return .cyan
            }
        }()
        let statusTag: String = {
            switch item.status {
            case .waiting: return "等待确认"
            case .error: return "异常"
            case .success: return "已完成"
            case .running: return "运行中"
            }
        }()

        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Circle().fill(accent).frame(width: 6, height: 6)
                Text(statusTag)
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(accent)
                Spacer()
                if item.status == .running, let started = item.startedAt {
                    TimelineView(.periodic(from: .now, by: 1.0)) { tl in
                        Text(formatLiveElapsed(since: started, at: tl.date))
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.75))
                    }
                } else if !item.compactText.isEmpty {
                    Text(item.compactText)
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.70))
                }
                if item.dismissible {
                    Button {
                        onDismiss(item)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(.white.opacity(0.45))
                    }
                    .buttonStyle(.plain)
                }
            }

            Text(item.title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.95))
                .lineLimit(2)

            if let prog = item.progress {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.10))
                        Capsule().fill(accent).frame(width: max(5, geo.size.width * CGFloat(min(1, max(0, prog)))))
                    }
                }
                .frame(height: 4)
            }

            if !item.actions.isEmpty {
                HStack(spacing: 6) {
                    ForEach(item.actions) { act in
                        Button {
                            onAction(act, item.id)
                        } label: {
                            Text(act.label)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 3.5)
                                .background(Capsule().fill(accent.opacity(0.85)))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.white.opacity(0.055))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(item.status == .waiting ? Color.orange.opacity(0.55) : Color.white.opacity(0.10), lineWidth: 1)
                )
        )
    }
}

// MARK: - AppKit Drag Handle for Repositioning Edge HUD

private struct EdgeHudDragHandle: NSViewRepresentable {
    let onDragChanged: (NSPoint) -> Void
    let onDragEnded: () -> Void

    func makeNSView(context: Context) -> DragHandleNSView {
        let v = DragHandleNSView()
        v.onDragChanged = onDragChanged
        v.onDragEnded = onDragEnded
        return v
    }

    func updateNSView(_ nsView: DragHandleNSView, context: Context) {
        nsView.onDragChanged = onDragChanged
        nsView.onDragEnded = onDragEnded
    }

    final class DragHandleNSView: NSView {
        var onDragChanged: ((NSPoint) -> Void)?
        var onDragEnded: (() -> Void)?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func draw(_ dirtyRect: NSRect) {
            NSColor.white.withAlphaComponent(0.28).setFill()
            let pill = NSRect(x: (bounds.width - 18) / 2, y: (bounds.height - 3) / 2, width: 18, height: 3)
            NSBezierPath(roundedRect: pill, xRadius: 1.5, yRadius: 1.5).fill()
        }

        override func mouseDragged(with event: NSEvent) {
            onDragChanged?(NSEvent.mouseLocation)
        }

        override func mouseUp(with event: NSEvent) {
            onDragEnded?()
        }
    }
}

// MARK: - Phase 2 Full AI Usage Statistics Window (macOS Native Pure-Black)

@MainActor
final class AiUsageStatisticsWindowController: NSObject, NSWindowDelegate {
    static let shared = AiUsageStatisticsWindowController()
    private var window: NSWindow?

    func showWindow() {
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            Task { await AiQuotaManager.shared.refreshBilling(forceRescan: false) }
            return
        }

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 690, height: 500),
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "灵屿 · AI 用量与账单统计"
        win.titlebarAppearsTransparent = true
        win.backgroundColor = NSColor(red: 0.04, green: 0.04, blue: 0.05, alpha: 1.0)
        win.appearance = NSAppearance(named: .darkAqua)
        win.isReleasedWhenClosed = false
        win.center()
        win.delegate = self

        let host = NSHostingView(rootView: AiUsageStatisticsWindowView().preferredColorScheme(.dark))
        win.contentView = host
        window = win

        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        Task {
            await AiQuotaManager.shared.refreshBilling(forceRescan: false)
            await AiQuotaManager.shared.refreshNow(force: false)
        }
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
    }
}

private struct AiUsageStatisticsWindowView: View {
    @ObservedObject var manager = AiQuotaManager.shared
    @Default(.aiQuotaShowRemaining) private var showRemaining
    @State private var hoveredBucket: AiBillingDailyBucket? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Top Controls Bar
            HStack(spacing: 10) {
                HStack(spacing: 3) {
                    ForEach(AiBillingPeriod.allCases) { period in
                        let sel = manager.billingPeriod == period
                        Button {
                            withAnimation(.easeOut(duration: 0.16)) {
                                manager.billingPeriod = period
                            }
                        } label: {
                            Text(period.title)
                                .font(.system(size: 11.5, weight: sel ? .semibold : .medium))
                                .foregroundStyle(sel ? .black : .white.opacity(0.75))
                                .padding(.horizontal, 11)
                                .frame(height: 24)
                                .background(Capsule().fill(sel ? Color.cyan : Color.white.opacity(0.08)))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(3)
                .background(Capsule().fill(Color.white.opacity(0.06)))

                Spacer()

                Button {
                    manager.billingCurrencyCNY.toggle()
                } label: {
                    Text(manager.billingCurrencyCNY ? "人民币 (¥)" : "美元 ($)")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.horizontal, 10)
                        .frame(height: 26)
                        .background(Capsule().fill(Color.white.opacity(0.10)))
                }
                .buttonStyle(.plain)

                Button {
                    Task {
                        await manager.refreshBilling(forceRescan: true)
                        await manager.refreshNow(force: true)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text(manager.isRefreshingBilling ? "扫描中…" : "重新扫描")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(.black)
                    .padding(.horizontal, 11)
                    .frame(height: 26)
                    .background(Capsule().fill(Color.cyan))
                }
                .buttonStyle(.plain)
                .disabled(manager.isRefreshingBilling)
            }
            .padding(.top, 10)

            if let summary = manager.billingSummary {
                let totals = summary.totals(for: manager.billingPeriod)
                let activeDays = summary.daily30.filter { $0.tokens > 0 || $0.costUSD > 0 }.count
                let avgDaily = activeDays > 0 ? (summary.last30Days.costUSD / Double(activeDays)) : 0
                let maxDaily = max(0.01, summary.daily30.map(\.costUSD).max() ?? 0.01)

                // KPI Row
                HStack(spacing: 10) {
                    kpiCard(title: "\(manager.billingPeriod.title)估算花费", value: manager.formatBillingCost(totals.costUSD), tint: .white)
                    kpiCard(title: "\(manager.billingPeriod.title) Token 总量", value: manager.formatTokenCount(totals.tokens), tint: .cyan)
                    kpiCard(title: "近 30 日活跃天数", value: "\(activeDays) 天", tint: Color(red: 0.18, green: 0.80, blue: 0.44))
                    kpiCard(title: "活跃日均估算", value: manager.formatBillingCost(avgDaily), tint: .orange)
                }

                // 30-Day Heatmap + Daily Bar Chart
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("近 30 日用量热力图与每日趋势")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.9))
                        Spacer()
                        if let hb = hoveredBucket {
                            Text("\(hb.date) · \(manager.formatBillingCost(hb.costUSD)) · \(manager.formatTokenCount(hb.tokens)) tokens")
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.cyan)
                        } else {
                            Text("悬停任意方块或柱条查看单日明细")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.white.opacity(0.45))
                        }
                    }

                    // 30-Day Contribution Heatmap Row
                    HStack(spacing: 4) {
                        ForEach(summary.daily30) { bucket in
                            let intensity = bucket.costUSD > 0 ? max(0.18, min(1.0, bucket.costUSD / maxDaily)) : 0.0
                            let isHov = hoveredBucket?.id == bucket.id
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(intensity > 0 ? Color.cyan.opacity(intensity) : Color.white.opacity(0.07))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                        .strokeBorder(isHov ? Color.white : Color.clear, lineWidth: 1.2)
                                )
                                .frame(height: 18)
                                .preciseHover { over in
                                    hoveredBucket = over ? bucket : (hoveredBucket?.id == bucket.id ? nil : hoveredBucket)
                                }
                        }
                    }

                    // 30-Day Daily Bar Chart
                    HStack(alignment: .bottom, spacing: 4) {
                        ForEach(Array(summary.daily30.enumerated()), id: \.element.id) { idx, bucket in
                            let ratio = bucket.costUSD > 0 ? max(0.06, min(1.0, bucket.costUSD / maxDaily)) : 0.03
                            let isHov = hoveredBucket?.id == bucket.id
                            let isToday = idx == summary.daily30.count - 1
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .fill(isHov ? Color.white : (isToday ? Color.cyan : (bucket.costUSD > 0 ? Color.cyan.opacity(0.58) : Color.white.opacity(0.08))))
                                .frame(maxWidth: .infinity)
                                .frame(height: max(4, 92.0 * ratio))
                                .preciseHover { over in
                                    hoveredBucket = over ? bucket : (hoveredBucket?.id == bucket.id ? nil : hoveredBucket)
                                }
                        }
                    }
                    .frame(height: 96, alignment: .bottom)
                }
                .padding(12)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.white.opacity(0.05))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.white.opacity(0.10), lineWidth: 0.8))
                )

                // Bottom Split: Provider Breakdown + Live Quotas
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("按厂商消费分布（\(manager.billingPeriod.title)）")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.88))

                        if totals.byProvider.isEmpty {
                            Text("该周期暂无本地扫描记录")
                                .font(.system(size: 11))
                                .foregroundStyle(.white.opacity(0.45))
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                        } else {
                            let maxProv = max(0.001, totals.byProvider.first?.costUSD ?? 1.0)
                            ForEach(totals.byProvider.prefix(5)) { item in
                                let p = item.provider
                                let color = p?.brandColor ?? .cyan
                                let share = totals.costUSD > 0 ? Int(round(item.costUSD / totals.costUSD * 100)) : 0
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        if let p { AiProviderIconView(provider: p, size: 12) }
                                        Text(p?.displayName ?? item.providerId)
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundStyle(.white.opacity(0.9))
                                        Spacer()
                                        Text("\(share)% · \(manager.formatTokenCount(item.tokens)) · \(manager.formatBillingCost(item.costUSD))")
                                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                                            .foregroundStyle(.white.opacity(0.75))
                                    }
                                    GeometryReader { g in
                                        ZStack(alignment: .leading) {
                                            Capsule().fill(Color.white.opacity(0.08))
                                            Capsule().fill(color).frame(width: max(4, g.size.width * CGFloat(min(1, item.costUSD / maxProv))))
                                        }
                                    }
                                    .frame(height: 5)
                                }
                            }
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.white.opacity(0.05))
                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.white.opacity(0.10), lineWidth: 0.8))
                    )

                    VStack(alignment: .leading, spacing: 8) {
                        Text("当前实时额度总览")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.88))

                        ScrollView(.vertical) {
                            VStack(spacing: 6) {
                                ForEach(manager.visibleSnapshots) { item in
                                    let c = AiQuotaHealthHelper.healthColor(for: item)
                                    HStack(spacing: 6) {
                                        if let p = item.provider { AiProviderIconView(provider: p, size: 12) }
                                        Text(item.cardTitle)
                                            .font(.system(size: 11, weight: .medium))
                                            .foregroundStyle(.white.opacity(0.9))
                                            .lineLimit(1)
                                        Spacer()
                                        Text(item.formattedCenterText(showRemaining: showRemaining))
                                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                                            .foregroundStyle(c)
                                        if let sec = item.secondary {
                                            Text("周 \(Int(round(showRemaining ? sec.remainingPercent : sec.usedPercent)))%")
                                                .font(.system(size: 9.5, design: .monospaced))
                                                .foregroundStyle(.white.opacity(0.55))
                                        }
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(0.04)))
                                }
                            }
                        }
                        .scrollIndicators(.never)
                    }
                    .padding(12)
                    .frame(width: 245, alignment: .topLeading)
                    .frame(maxHeight: .infinity)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.white.opacity(0.05))
                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.white.opacity(0.10), lineWidth: 0.8))
                    )
                }
            } else {
                VStack(spacing: 8) {
                    ProgressView().controlSize(.regular)
                    Text("正在扫描本机历史用量与账单…")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.65))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(18)
        .frame(width: 690, height: 500)
        .background(Color(red: 0.04, green: 0.04, blue: 0.05))
    }

    private func kpiCard(title: String, value: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.55))
            Text(value)
                .font(.system(size: 20, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(tint)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.white.opacity(0.05))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.white.opacity(0.10), lineWidth: 0.8))
        )
    }
}
