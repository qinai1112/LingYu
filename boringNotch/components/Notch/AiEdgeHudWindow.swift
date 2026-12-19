//
//  AiEdgeHudWindow.swift
//  boringNotch
//
//  Agent-HUD-inspired dual-panel floating screen-edge AI Quota & Live Agent HUD
//  + Full AI Usage Statistics Window.
//
//  Architecture (Zero Drift / Zero Ghosting / Zero Clipped Shadow):
//  - Panel 1 (`railPanel`): Fixed-size floating obsidian pill (or 16pt glow edge bar).
//    Never resizes width when hovering icons; single AppKit interaction layer handles exact
//    mathematical icon hit-testing, click, right-click menu, and drag-anywhere to Left/Right/Bottom.
//  - Panel 2 (`popoverPanel`): Separate borderless floating panel anchored precisely to the
//    hovered / selected / alerting icon's screen Y (or X on bottom edge), with clean transparent
//    padding and crisp border (no murky gray halo on white backgrounds).
//  - Zero idle overhead: observes AiQuotaManager.shared & LiveActivityHub.shared directly;
//    pointer monitor only active while HUD is hovered or open.
//

import AppKit
import Combine
import Defaults
import QuartzCore
import SwiftUI

// MARK: - Enums & Burn-Rate Math

enum AiEdgeHudDisplayStyle: String, CaseIterable, Identifiable {
    case glowBar = "glowBar"
    case iconRail = "iconRail"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .glowBar: return "光晕细条（碰边滑出，推荐）"
        case .iconRail: return "常驻悬浮圆环胶囊"
        }
    }
}

enum AiEdgeHudDockSide: String, CaseIterable, Identifiable {
    case left = "left"
    case right = "right"
    case bottom = "bottom"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .left: return "屏幕左侧边缘"
        case .right: return "屏幕右侧边缘"
        case .bottom: return "屏幕底部边缘"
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
            return Color(red: 0.94, green: 0.27, blue: 0.27)
        } else if used >= 70 {
            return Color(red: 0.96, green: 0.65, blue: 0.14)
        } else {
            return item.provider?.brandColor ?? Color(red: 0.18, green: 0.80, blue: 0.44)
        }
    }

    static func percentTextColor(for item: AiQuotaSnapshotItem, showRemaining: Bool) -> Color {
        guard item.available else { return Color.white.opacity(0.42) }
        if item.isBalanceBased { return Color(red: 0.96, green: 0.78, blue: 0.26) }
        let remaining = item.primaryRemainingPercent
        if remaining <= 12 { return Color(red: 0.95, green: 0.34, blue: 0.34) }
        if remaining <= 30 { return Color(red: 0.96, green: 0.67, blue: 0.20) }
        return Color(red: 0.26, green: 0.84, blue: 0.52)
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
            return ("--/h", "无重置", false)
        }
        let remainingSec = max(0, epoch - now.timeIntervalSince1970)
        if remainingSec <= 30 {
            return ("重置中", "回满", false)
        }
        let lowerLabel = window.label.lowercased()
        let isWeekly = lowerLabel.contains("周") || lowerLabel.contains("7") || lowerLabel.contains("week") || remainingSec > 6 * 3600
        let totalWindowSec: Double = isWeekly ? (7 * 24 * 3600) : (5 * 3600)
        let elapsedSec = max(300, totalWindowSec - remainingSec)

        if used < 0.8 {
            return ("0.0%/\(isWeekly ? "天" : "h")", "安全", false)
        }

        let unitSec: Double = isWeekly ? 86400.0 : 3600.0
        let unitLabel = isWeekly ? "天" : "h"
        let ratePerUnit = used / (elapsedSec / unitSec)
        let rateText = String(format: "%.1f%%/%@", ratePerUnit, unitLabel)

        if window.remainingPercent <= 0.5 {
            return (rateText, "已耗尽", true)
        }

        let secPerPct = elapsedSec / used
        let etaSec = window.remainingPercent * secPerPct
        if etaSec < remainingSec {
            let mins = max(1, Int(etaSec / 60.0))
            let eta: String
            if mins < 60 {
                eta = "\(mins)m 耗尽"
            } else if mins < 48 * 60 {
                eta = "\(mins / 60)h \(mins % 60)m"
            } else {
                eta = "\(mins / (24 * 60))天"
            }
            return (rateText, eta, true)
        } else {
            let resetStr = window.formattedResetCountdown()
            return (rateText, resetStr.isEmpty ? "安全" : resetStr, false)
        }
    }

    /// Match a LiveActivityItem (Claude / Codex / Antigravity / Gemini / Copilot) to the right item in the rail.
    /// When a provider has multiple accounts (e.g. Antigravity), prefer:
    /// 1) Explicit account/email match in activity text
    /// 2) Currently logged-in local account (`isActiveAccount == true`)
    /// 3) Account showing active quota usage (`primaryRemainingPercent < 99.5`)
    /// 4) First matching account
    static func matchingItemIndex(for activity: LiveActivityItem, in items: [AiQuotaSnapshotItem]) -> Int? {
        let haystack = "\(activity.id) \(activity.icon) \(activity.title) \(activity.compactText ?? "")".lowercased()
        var candidates: [Int] = []
        for (idx, item) in items.enumerated() {
            let pid = item.providerId.lowercased()
            let title = item.cardTitle.lowercased()
            let acct = (item.accountLabel ?? "").lowercased()
            let matchesProvider = haystack.contains(pid)
                || (!title.isEmpty && haystack.contains(title))
                || (!acct.isEmpty && haystack.contains(acct))
                || (pid == "antigravity" && (haystack.contains("agy") || haystack.contains("反重力")))
                || (pid == "claude" && haystack.contains("anthropic"))
            if matchesProvider {
                candidates.append(idx)
            }
        }
        guard !candidates.isEmpty else { return nil }
        if candidates.count == 1 { return candidates[0] }

        // 1. Explicit account/email match
        if let exact = candidates.first(where: { idx in
            let item = items[idx]
            let title = item.cardTitle.lowercased()
            let acct = (item.accountLabel ?? "").lowercased()
            return (!acct.isEmpty && haystack.contains(acct)) || (!title.isEmpty && title != item.providerId.lowercased() && haystack.contains(title))
        }) {
            return exact
        }

        // 2. Currently logged-in local account
        if let active = candidates.first(where: { items[$0].isActiveAccount == true }) {
            return active
        }

        // 3. Fallback: account actively consuming quota
        if let activeUsage = candidates.first(where: { items[$0].available && items[$0].primaryRemainingPercent < 99.5 }) {
            return activeUsage
        }

        return candidates[0]
    }
}

// MARK: - Popover Display Mode & Observable State

enum EdgeHudPopoverMode: Equatable {
    case none
    case hoverPill(itemId: String, anchorIndex: Int)
    case detailCard(itemId: String, anchorIndex: Int)
    case agentReplyPill(activityId: String, anchorIndex: Int)
    case agentCard(activityId: String, anchorIndex: Int)
    case agentInbox(anchorIndex: Int)

    var anchorIndex: Int {
        switch self {
        case .none: return 0
        case .hoverPill(_, let i), .detailCard(_, let i), .agentReplyPill(_, let i), .agentCard(_, let i), .agentInbox(let i):
            return i
        }
    }

    var isPinnedClickMode: Bool {
        switch self {
        case .detailCard, .agentCard, .agentReplyPill, .agentInbox: return true
        default: return false
        }
    }
}

@MainActor
final class AiEdgeHudState: ObservableObject {
    @Published var isRailHovered: Bool = false
    @Published var hoveredItemId: String? = nil
    @Published var selectedItemId: String? = nil
    @Published var popoverMode: EdgeHudPopoverMode = .none
    @Published var showBurnRate: Bool = false
    @Published var isDraggingEdge: Bool = false
    @Published var hoveredChartBucketId: String? = nil
    @Published var isRailVisuallyActive: Bool = true
    @Published var isPopoverVisuallyActive: Bool = false

    /// Development-time fallback toggle (must stay false in production so CA layers run exclusively).
    static let useLegacySwiftUIHudAnimations: Bool = false

    var isExpandedRail: Bool {
        let style = AiEdgeHudDisplayStyle(rawValue: Defaults[.aiEdgeHudStyle]) ?? .glowBar
        return style == .iconRail
            || isRailHovered
            || selectedItemId != nil
            || popoverMode != .none
            || isDraggingEdge
    }

    func resetTransient() {
        hoveredItemId = nil
        selectedItemId = nil
        popoverMode = .none
        hoveredChartBucketId = nil
    }
}

// MARK: - Non-Activating Edge HUD Panel

private final class AiEdgeHudPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: - Dual-Panel Edge HUD Controller

@MainActor
final class AiEdgeHudController: NSObject {
    static let shared = AiEdgeHudController()

    let state = AiEdgeHudState()
    private var railPanel: AiEdgeHudPanel?
    private var popoverPanel: AiEdgeHudPanel?
    private var observers: Set<AnyCancellable> = []
    private var pointerMoveMonitor: Any?
    private var localPointerMonitor: Any?
    private var outsideClickMonitor: Any?
    private var escKeyMonitor: Any?
    private var collapseGraceTask: Task<Void, Never>?
    private var hoverIntentTask: Task<Void, Never>?
    private var autoAgentDismissTask: Task<Void, Never>?
    private var alertedAgentIds = Set<String>()
    private var railExpandedAt: Date = .distantPast
    private var isStarted: Bool = false
    private var railOcclusionObserver: NSObjectProtocol?
    private var popoverOcclusionObserver: NSObjectProtocol?
    private var spaceChangeObserver: NSObjectProtocol?
    private var lastRelayoutItemCount: Int = -1
    private var dragGrabOffset: NSPoint = .zero
    private var dragGrabSide: AiEdgeHudDockSide? = nil

    // Layout constants shared between SwiftUI rail & mathematical hit-tester
    static let slotPitch: CGFloat = 40.0
    static let percentRowWidth: CGFloat = 104.0
    static let ringOnlyWidth: CGFloat = 48.0
    static let bottomPercentPitch: CGFloat = 88.0
    static let capsuleInset: CGFloat = 6.0   // Clean breathing gap from screen edge
    static let capsulePadding: CGFloat = 7.0 // Inner padding inside capsule around icons
    static let popoverMargin: CGFloat = 12.0 // Transparent margin inside popoverPanel so shadow never clips

    var hudScale: CGFloat { Defaults[.aiEdgeHudSize].scaleFactor }
    var effectiveSlotPitch: CGFloat { round(Self.slotPitch * hudScale) }
    var effectivePercentRowWidth: CGFloat { round(Self.percentRowWidth * hudScale) }
    var effectiveRingOnlyWidth: CGFloat { round(Self.ringOnlyWidth * hudScale) }
    var effectiveBottomPercentPitch: CGFloat { round(Self.bottomPercentPitch * hudScale) }
    var effectiveCapsulePadding: CGFloat { round(Self.capsulePadding * hudScale) }

    private override init() {
        super.init()
    }

    var currentItems: [AiQuotaSnapshotItem] {
        Array(AiQuotaManager.shared.visibleSnapshots.prefix(12))
    }

    var currentDockSide: AiEdgeHudDockSide {
        AiEdgeHudDockSide(rawValue: Defaults[.aiEdgeHudSide]) ?? .left
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true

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
                withAnimation(.spring(response: 0.30, dampingFraction: 0.80)) {
                    self?.state.objectWillChange.send()
                }
                self?.relayoutRailPanel(animated: true)
                self?.relayoutPopoverPanel(animated: true)
            }
            .store(in: &observers)

        Defaults.publisher(.aiEdgeHudSide)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.state.objectWillChange.send()
                self?.relayoutRailPanel(animated: true)
                self?.relayoutPopoverPanel(animated: true)
            }
            .store(in: &observers)

        Defaults.publisher(.aiEdgeHudShowPercent)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                withAnimation(.spring(response: 0.30, dampingFraction: 0.80)) {
                    self?.state.objectWillChange.send()
                }
                self?.relayoutRailPanel(animated: true)
                self?.relayoutPopoverPanel(animated: true)
            }
            .store(in: &observers)

        Defaults.publisher(.aiEdgeHudSize)
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                    self?.state.objectWillChange.send()
                }
                self?.relayoutRailPanel(animated: true)
                self?.relayoutPopoverPanel(animated: true)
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

        Publishers.Merge4(
            AiQuotaManager.shared.$snapshots.map { _ in () },
            AiQuotaManager.shared.$providerConfigs.map { _ in () },
            AiQuotaManager.shared.$antigravityAccounts.map { _ in () },
            AiQuotaManager.shared.$providerAccounts.map { _ in () }
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] _ in
            guard let self else { return }
            let count = self.currentItems.count
            if count != self.lastRelayoutItemCount {
                self.lastRelayoutItemCount = count
                self.relayoutRailPanel(animated: false)
            }
            if self.state.popoverMode != .none {
                self.relayoutPopoverPanel()
            }
        }
        .store(in: &observers)

        let displayMonitor = SystemDisplayVisibilityMonitor.shared
        Publishers.CombineLatest(
            displayMonitor.$isScreenSleeping,
            displayMonitor.$isScreenLocked
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] _, _ in
            self?.refreshWindowVisualActivity()
        }
        .store(in: &observers)

        spaceChangeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshWindowVisualActivity()
            }
        }

        LiveActivityHub.shared.onExternalUpsert = { item in
            if item.source == .aiAgent && (item.status == .success || item.status == .error) {
                AgentCompletionInbox.shared.record(from: item)
            }
        }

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
        collapseGraceTask?.cancel()
        collapseGraceTask = nil
        hoverIntentTask?.cancel()
        hoverIntentTask = nil
        autoAgentDismissTask?.cancel()
        autoAgentDismissTask = nil
        removeAllMonitors()
        if let obs = railOcclusionObserver {
            NotificationCenter.default.removeObserver(obs)
            railOcclusionObserver = nil
        }
        if let obs = popoverOcclusionObserver {
            NotificationCenter.default.removeObserver(obs)
            popoverOcclusionObserver = nil
        }
        popoverPanel?.orderOut(nil)
        popoverPanel = nil
        railPanel?.orderOut(nil)
        railPanel = nil
        state.isRailHovered = false
        state.isRailVisuallyActive = false
        state.isPopoverVisuallyActive = false
        state.resetTransient()
    }

    @objc private func handleScreenParamsChanged() {
        relayoutRailPanel(animated: false)
        relayoutPopoverPanel()
        refreshWindowVisualActivity()
    }

    func refreshWindowVisualActivity() {
        let displayPaused = SystemDisplayVisibilityMonitor.shared.shouldPauseVisibleAnimations
        let fullscreenHidden = isTargetScreenFullscreen()
        let railActive: Bool = {
            guard shouldBeActive, !displayPaused, !fullscreenHidden,
                  let rp = railPanel, rp.isVisible else { return false }
            return rp.occlusionState.contains(.visible)
        }()
        let popActive: Bool = {
            guard shouldBeActive, !displayPaused, !fullscreenHidden,
                  state.popoverMode != .none,
                  let pp = popoverPanel, pp.isVisible else { return false }
            return pp.occlusionState.contains(.visible)
        }()
        if state.isRailVisuallyActive != railActive {
            state.isRailVisuallyActive = railActive
        }
        if state.isPopoverVisuallyActive != popActive {
            state.isPopoverVisuallyActive = popActive
        }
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
            dismissPopover(collapseRail: true)
            railPanel?.orderOut(nil)
            refreshWindowVisualActivity()
            return
        }

        ensurePanelsCreated()
        relayoutRailPanel(animated: false)
        railPanel?.orderFrontRegardless()
        relayoutPopoverPanel()
        refreshWindowVisualActivity()
    }

    private func makePanel(level: NSWindow.Level) -> AiEdgeHudPanel {
        let p = AiEdgeHudPanel(
            contentRect: NSRect(x: 0, y: 0, width: 56, height: 180),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isFloatingPanel = true
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.isMovable = false
        p.isReleasedWhenClosed = false
        p.level = level
        p.appearance = NSAppearance(named: .darkAqua)
        p.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle
        ]
        return p
    }

    // Keep NSHostingView out of the window's content-size negotiation. Both
    // panels have explicit frames. A frame-based container also isolates safe
    // area invalidations when a pill is replaced by a larger detail card.
    private func installContent<Content: View>(_ content: Content, in panel: AiEdgeHudPanel) {
        let container = NSView(frame: NSRect(origin: .zero, size: panel.contentLayoutRect.size))
        panel.contentView = container
        let host = NSHostingView(rootView: content)
        host.sizingOptions = []
        host.safeAreaRegions = []
        host.frame = container.bounds
        host.autoresizingMask = [.width, .height]
        container.addSubview(host)
    }

    private func ensurePanelsCreated() {
        if railPanel == nil {
            let p = makePanel(level: .mainMenu + 2)
            installContent(AiEdgeHudRailRootView(state: state, controller: self), in: p)
            railPanel = p
            railOcclusionObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification,
                object: p,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refreshWindowVisualActivity()
                }
            }
        }
        if popoverPanel == nil {
            let p = makePanel(level: .mainMenu + 3)
            installContent(AiEdgeHudPopoverRootView(state: state, controller: self), in: p)
            popoverPanel = p
            popoverOcclusionObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification,
                object: p,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refreshWindowVisualActivity()
                }
            }
        }
        applySharingType()
    }

    private func applySharingType() {
        let mode: NSWindow.SharingType = Defaults[.hideFromScreenRecording] ? .none : .readOnly
        railPanel?.sharingType = mode
        popoverPanel?.sharingType = mode
    }

    // MARK: - Panel 1 (Rail) Geometry

    private func desiredRailSize() -> CGSize {
        let count = max(1, currentItems.count)
        let side = currentDockSide
        let showPercent = Defaults[.aiEdgeHudShowPercent]
        let s = hudScale

        if !state.isExpandedRail {
            // Ultra-thin glowing edge strip (Default B)
            let stripThickness = round(16.0 * s)
            let stripLength = round(max(76.0 * s, CGFloat(count) * (18.0 * s) + 24.0 * s))
            if side == .bottom {
                return CGSize(width: stripLength, height: stripThickness)
            } else {
                return CGSize(width: stripThickness, height: stripLength)
            }
        }

        // Floating rounded capsule (scaled cleanly with aiEdgeHudSize)
        let margin = Self.capsuleInset * 2.0
        let pad = effectiveCapsulePadding * 2.0
        if side == .bottom {
            let pitch = showPercent ? effectiveBottomPercentPitch : effectiveSlotPitch
            let w = CGFloat(count) * pitch + pad + margin
            let h = effectiveRingOnlyWidth + margin
            return CGSize(width: w, height: h)
        } else {
            let w = (showPercent ? effectivePercentRowWidth : effectiveRingOnlyWidth) + margin
            let h = CGFloat(count) * effectiveSlotPitch + pad + margin
            return CGSize(width: w, height: h)
        }
    }

    func relayoutRailPanel(animated: Bool) {
        guard let railPanel, let screen = targetScreen() else { return }
        let vf = screen.visibleFrame
        let size = desiredRailSize()
        let side = currentDockSide
        let ratio = min(0.86, max(0.14, Defaults[.aiEdgeHudVerticalRatio]))

        let x: CGFloat
        let y: CGFloat
        switch side {
        case .left:
            x = vf.minX
            let centerY = vf.minY + vf.height * (1.0 - ratio)
            y = max(vf.minY + 12, min(vf.maxY - size.height - 12, centerY - size.height / 2.0))
        case .right:
            x = vf.maxX - size.width
            let centerY = vf.minY + vf.height * (1.0 - ratio)
            y = max(vf.minY + 12, min(vf.maxY - size.height - 12, centerY - size.height / 2.0))
        case .bottom:
            let centerX = vf.minX + vf.width * ratio
            x = max(vf.minX + 16, min(vf.maxX - size.width - 16, centerX - size.width / 2.0))
            y = vf.minY
        }

        let target = NSRect(x: round(x), y: round(y), width: round(size.width), height: round(size.height))
        if railPanel.frame != target {
            railPanel.setFrame(target, display: true)
        }
    }

    // MARK: - Panel 2 (Popover) Geometry — Pixel-Aligned to Exact Icon Row/Column!

    private func desiredPopoverContentSize(for mode: EdgeHudPopoverMode) -> CGSize {
        let s = hudScale
        switch mode {
        case .none:
            return .zero
        case .hoverPill:
            return CGSize(width: ceil(300 * s), height: ceil(36 * s))
        case .detailCard(let itemId, _):
            let items = currentItems
            let item = items.first(where: { $0.id == itemId })
            let hasLiveAgent = item.flatMap { matchingLiveAgent(for: $0) } != nil
            let hasProviderTokens: Bool = {
                guard let item, let sum = AiQuotaManager.shared.billingSummary else { return false }
                return sum.daily30(forProvider: item.providerId) != nil
            }()
            let baseH: CGFloat = hasProviderTokens ? 304 : 206
            return CGSize(width: ceil(296 * s), height: ceil((baseH + (hasLiveAgent ? 46 : 0)) * s))
        case .agentReplyPill:
            return CGSize(width: ceil(288 * s), height: ceil(88 * s))
        case .agentCard:
            return CGSize(width: ceil(292 * s), height: ceil(184 * s))
        case .agentInbox:
            let count = min(5, max(1, AgentCompletionInbox.shared.records.count))
            return CGSize(width: ceil(296 * s), height: ceil(CGFloat(84 + count * 48) * s))
        }
    }

    private static func statusSortRank(_ status: LiveActivityStatus) -> Int {
        switch status {
        case .waiting: return 0
        case .running: return 1
        case .error: return 2
        case .quiet: return 3
        case .unknown: return 4
        case .success: return 5
        }
    }

    func matchingLiveAgents(for item: AiQuotaSnapshotItem) -> [LiveActivityItem] {
        guard Defaults[.aiEdgeHudShowAgents] else { return [] }
        let items = currentItems
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return [] }
        return LiveActivityHub.shared.externalActivities
            .filter { $0.source == .aiAgent && AiQuotaHealthHelper.matchingItemIndex(for: $0, in: items) == idx }
            .sorted { a, b in
                let ra = Self.statusSortRank(a.status)
                let rb = Self.statusSortRank(b.status)
                if ra != rb { return ra < rb }
                return a.updatedAt > b.updatedAt
            }
    }

    func matchingLiveAgent(for item: AiQuotaSnapshotItem) -> LiveActivityItem? {
        matchingLiveAgents(for: item).first
    }

    func relayoutPopoverPanel(animated: Bool = false) {
        guard let popoverPanel, let railPanel, let screen = targetScreen() else { return }
        let mode = state.popoverMode
        guard mode != .none, !state.isDraggingEdge else {
            popoverPanel.orderOut(nil)
            refreshWindowVisualActivity()
            return
        }

        let contentSize = desiredPopoverContentSize(for: mode)
        let pad = Self.popoverMargin
        let panelW = contentSize.width + pad * 2
        let panelH = contentSize.height + pad * 2

        let vf = screen.visibleFrame
        let rf = railPanel.frame
        let side = currentDockSide
        let count = max(1, currentItems.count)
        let idx = min(count - 1, max(0, mode.anchorIndex))
        let showPercent = Defaults[.aiEdgeHudShowPercent]

        let x: CGFloat
        let y: CGFloat

        switch side {
        case .left:
            x = rf.maxX + 4 - pad
            let topOfIcons = rf.maxY - Self.capsuleInset - effectiveCapsulePadding
            let iconCenterY = topOfIcons - (CGFloat(idx) + 0.5) * effectiveSlotPitch
            let rawY = iconCenterY - panelH / 2.0
            y = max(vf.minY + 8, min(vf.maxY - panelH - 8, rawY))
        case .right:
            x = rf.minX - 4 - contentSize.width - pad
            let topOfIcons = rf.maxY - Self.capsuleInset - effectiveCapsulePadding
            let iconCenterY = topOfIcons - (CGFloat(idx) + 0.5) * effectiveSlotPitch
            let rawY = iconCenterY - panelH / 2.0
            y = max(vf.minY + 8, min(vf.maxY - panelH - 8, rawY))
        case .bottom:
            let pitch = showPercent ? effectiveBottomPercentPitch : effectiveSlotPitch
            let leftOfIcons = rf.minX + Self.capsuleInset + effectiveCapsulePadding
            let iconCenterX = leftOfIcons + (CGFloat(idx) + 0.5) * pitch
            let rawX = iconCenterX - panelW / 2.0
            x = max(vf.minX + 8, min(vf.maxX - panelW - 8, rawX))
            y = rf.maxY + 4 - pad
        }

        let rect = NSRect(x: round(x), y: round(y), width: round(panelW), height: round(panelH))
        if popoverPanel.frame != rect {
            popoverPanel.setFrame(rect, display: true)
        }
        if !popoverPanel.isVisible { popoverPanel.orderFrontRegardless() }
        refreshWindowVisualActivity()
    }

    // MARK: - Unified Exact Pointer Hit-Testing (Zero Drift, Zero Stuck Hover)

    func iconIndex(atScreenPoint pt: NSPoint) -> Int? {
        guard let railPanel, railPanel.isVisible, state.isExpandedRail else { return nil }
        let items = currentItems
        guard !items.isEmpty else { return nil }
        let rf = railPanel.frame
        guard rf.contains(pt) else { return nil }

        let side = currentDockSide
        let showPercent = Defaults[.aiEdgeHudShowPercent]

        if side == .bottom {
            let pitch = showPercent ? effectiveBottomPercentPitch : effectiveSlotPitch
            let localX = pt.x - (rf.minX + Self.capsuleInset + effectiveCapsulePadding)
            let idx = Int(floor(localX / pitch))
            guard idx >= 0 && idx < items.count else { return nil }
            return idx
        } else {
            let topOfIcons = rf.maxY - Self.capsuleInset - effectiveCapsulePadding
            let localYFromTop = topOfIcons - pt.y
            let idx = Int(floor(localYFromTop / effectiveSlotPitch))
            guard idx >= 0 && idx < items.count else { return nil }
            return idx
        }
    }

    func handleRailMouseEntered() {
        collapseGraceTask?.cancel()
        collapseGraceTask = nil
        let wasExpanded = state.isExpandedRail
        if !state.isRailHovered {
            state.isRailHovered = true
        }
        if !wasExpanded {
            railExpandedAt = Date()
            relayoutRailPanel(animated: true)
        }
        installPointerMonitors()
        handlePointerMoved(screenPoint: NSEvent.mouseLocation)
    }

    func handlePointerMoved(screenPoint pt: NSPoint) {
        guard !state.isDraggingEdge else { return }
        guard let railPanel, railPanel.isVisible else { return }

        let inRail = railPanel.frame.insetBy(dx: -3, dy: -3).contains(pt)
        let inPopover: Bool = {
            guard let pp = popoverPanel, pp.isVisible, state.popoverMode != .none else { return false }
            return pp.frame.contains(pt)
        }()
        let inBridge: Bool = {
            guard let pp = popoverPanel, pp.isVisible, state.popoverMode != .none else { return false }
            let unionRect = railPanel.frame.union(pp.frame)
            return unionRect.contains(pt)
        }()

        if inRail {
            collapseGraceTask?.cancel()
            collapseGraceTask = nil
            if !state.isRailHovered {
                let wasExpanded = state.isExpandedRail
                state.isRailHovered = true
                if !wasExpanded {
                    railExpandedAt = Date()
                    relayoutRailPanel(animated: false)
                }
            }

            // Don't hijack click-pinned detail card or active approval card on simple hover
            if state.popoverMode.isPinnedClickMode {
                if let idx = iconIndex(atScreenPoint: pt), idx < currentItems.count {
                    let id = currentItems[idx].id
                    if state.hoveredItemId != id { state.hoveredItemId = id }
                }
                return
            }

            // Allow the expanding rail to settle before showing a hover pill
            let sinceExpand = Date().timeIntervalSince(railExpandedAt)
            if sinceExpand < 0.24 {
                hoverIntentTask?.cancel()
                hoverIntentTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(0.25 - sinceExpand))
                    guard !Task.isCancelled, let self else { return }
                    self.handlePointerMoved(screenPoint: NSEvent.mouseLocation)
                }
                return
            }

            if let idx = iconIndex(atScreenPoint: pt), idx < currentItems.count {
                let item = currentItems[idx]
                if state.hoveredItemId != item.id {
                    state.hoveredItemId = item.id
                }
                let nextMode: EdgeHudPopoverMode = .hoverPill(itemId: item.id, anchorIndex: idx)
                if state.popoverMode != nextMode {
                    let wasHover = {
                        if case .hoverPill = state.popoverMode { return true }
                        return false
                    }()
                    withAnimation(.spring(response: 0.24, dampingFraction: 0.84)) {
                        state.popoverMode = nextMode
                    }
                    relayoutPopoverPanel(animated: wasHover)
                }
            } else {
                if state.hoveredItemId != nil { state.hoveredItemId = nil }
                if case .hoverPill = state.popoverMode {
                    state.popoverMode = .none
                    relayoutPopoverPanel()
                }
            }
            return
        }

        if inPopover || inBridge {
            collapseGraceTask?.cancel()
            collapseGraceTask = nil
            // Pause 6s completion toast countdown while the user is hovering/reading it
            if inPopover, case .agentReplyPill = state.popoverMode {
                autoAgentDismissTask?.cancel()
                autoAgentDismissTask = nil
            }
            return
        }

        // If cursor moved away from an auto-showing completion toast, resume a brief 3s dismiss countdown
        if case .agentReplyPill(let aid, _) = state.popoverMode {
            if state.hoveredItemId != nil { state.hoveredItemId = nil }
            if autoAgentDismissTask == nil {
                scheduleReplyPillAutoDismiss(activityId: aid, seconds: 3.0)
            }
            return
        }

        // Cursor is outside both rail and popover
        if state.popoverMode.isPinnedClickMode {
            if state.hoveredItemId != nil { state.hoveredItemId = nil }
            return
        }

        if collapseGraceTask == nil {
            // Section 05: 250ms fault-tolerance window when moving between rail and popover
            collapseGraceTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self else { return }
                self.collapseGraceTask = nil
                guard !self.state.isDraggingEdge, !self.state.popoverMode.isPinnedClickMode else { return }
                self.state.hoveredItemId = nil
                if case .hoverPill = self.state.popoverMode {
                    self.state.popoverMode = .none
                    self.relayoutPopoverPanel()
                }
                if self.state.isRailHovered {
                    self.state.isRailHovered = false
                    self.relayoutRailPanel(animated: false)
                }
                if self.state.popoverMode == .none && !self.state.isRailHovered {
                    self.removeAllMonitors()
                }
            }
        }
    }

    // MARK: - Click / Popover Actions

    func handleIconClick(atScreenPoint pt: NSPoint) {
        let items = currentItems
        guard !items.isEmpty else {
            Task { await AiQuotaManager.shared.refreshNow(force: true) }
            return
        }
        guard let idx = iconIndex(atScreenPoint: pt), idx < items.count else { return }
        let item = items[idx]

        // If this provider has an active waiting/reply Agent activity, clicking toggles its card first if currently showing a reply pill
        if case .agentReplyPill(let actId, let aIdx) = state.popoverMode, aIdx == idx {
            openAgentReply(activityId: actId, anchorIndex: idx)
            return
        }

        if state.selectedItemId == item.id {
            dismissPopover(collapseRail: false)
        } else {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                state.selectedItemId = item.id
                state.hoveredChartBucketId = nil
                state.popoverMode = .detailCard(itemId: item.id, anchorIndex: idx)
            }
            if AiQuotaManager.shared.billingSummary?.daily30ByProvider == nil {
                Task { await AiQuotaManager.shared.refreshBilling(forceRescan: false) }
            }
            installPointerMonitors()
            installOutsideClickMonitors()
            relayoutPopoverPanel(animated: true)
        }
    }

    func openAgentReply(activityId: String, anchorIndex: Int) {
        let hub = LiveActivityHub.shared
        guard let activity = hub.externalActivities.first(where: {
            $0.id == activityId && $0.source == .aiAgent && $0.status == .success
        }) else {
            dismissPopover(collapseRail: true)
            return
        }
        // Only focus on a reply click. Approval actions require their own explicit buttons.
        if let focus = activity.actions.first(where: { $0.type == .focusApp }) {
            dismissPopover(collapseRail: true)
            hub.performAction(focus, activityId: activityId)
            return
        }
        autoAgentDismissTask?.cancel()
        autoAgentDismissTask = nil
        state.selectedItemId = nil
        state.popoverMode = .agentCard(activityId: activityId, anchorIndex: anchorIndex)
        installOutsideClickMonitors()
        relayoutPopoverPanel()
    }

    func dismissPopover(collapseRail: Bool) {
        collapseGraceTask?.cancel()
        collapseGraceTask = nil
        autoAgentDismissTask?.cancel()
        autoAgentDismissTask = nil
        state.selectedItemId = nil
        state.hoveredItemId = nil
        state.hoveredChartBucketId = nil
        state.popoverMode = .none
        if collapseRail {
            state.isRailHovered = false
        }
        relayoutPopoverPanel()
        relayoutRailPanel(animated: false)
        if !state.isRailHovered {
            removeAllMonitors()
        } else {
            removeOutsideClickMonitors()
        }
    }

    // MARK: - Drag Anywhere on Capsule to Left / Right / Bottom Edge

    func handleDragChanged(screenPoint: NSPoint, startPoint: NSPoint? = nil) {
        guard let screen = targetScreen() else { return }
        let vf = screen.visibleFrame
        if !state.isDraggingEdge {
            state.isDraggingEdge = true
            state.selectedItemId = nil
            state.hoveredItemId = nil
            state.popoverMode = .none
            relayoutPopoverPanel()
            if let rf = railPanel?.frame {
                let anchor = startPoint ?? screenPoint
                dragGrabOffset = NSPoint(x: anchor.x - rf.midX, y: anchor.y - rf.midY)
                dragGrabSide = currentDockSide
            } else {
                dragGrabOffset = .zero
                dragGrabSide = currentDockSide
            }
        }

        // Determine nearest allowed edge: Left, Right, or Bottom (never Top so we stay clear of Dynamic Island)
        let distLeft = abs(screenPoint.x - vf.minX)
        let distRight = abs(vf.maxX - screenPoint.x)
        let distBottom = abs(screenPoint.y - vf.minY)

        let newSide: AiEdgeHudDockSide
        if distBottom < 95 && distBottom < min(distLeft, distRight) {
            newSide = .bottom
        } else {
            newSide = distLeft <= distRight ? .left : .right
        }

        // Preserve exact pointer grab offset along the same axis; reset only if rotating between vertical and horizontal dock
        let wasBottom = (dragGrabSide == .bottom)
        let nowBottom = (newSide == .bottom)
        let effectiveOffset = (wasBottom == nowBottom) ? dragGrabOffset : .zero

        if Defaults[.aiEdgeHudSide] != newSide.rawValue {
            Defaults[.aiEdgeHudSide] = newSide.rawValue
        }

        let targetCenterX = screenPoint.x - effectiveOffset.x
        let targetCenterY = screenPoint.y - effectiveOffset.y
        if newSide == .bottom {
            let normX = (targetCenterX - vf.minX) / max(1, vf.width)
            Defaults[.aiEdgeHudVerticalRatio] = min(0.86, max(0.14, Double(normX)))
        } else {
            let normFromTop = 1.0 - ((targetCenterY - vf.minY) / max(1, vf.height))
            Defaults[.aiEdgeHudVerticalRatio] = min(0.86, max(0.14, Double(normFromTop)))
        }
        relayoutRailPanel(animated: false)
    }

    func handleDragEnded() {
        state.isDraggingEdge = false
        dragGrabOffset = .zero
        dragGrabSide = nil
        relayoutRailPanel(animated: false)
        handlePointerMoved(screenPoint: NSEvent.mouseLocation)
    }

    // MARK: - Right-Click Context Menu on Capsule

    func makeContextMenu() -> NSMenu {
        let menu = NSMenu()
        let showPct = Defaults[.aiEdgeHudShowPercent]
        let pctItem = NSMenuItem(
            title: showPct ? "切换为纯圆环胶囊" : "展开显示百分比 / 余额",
            action: #selector(menuTogglePercent),
            keyEquivalent: ""
        )
        pctItem.target = self
        menu.addItem(pctItem)

        let isGlow = (AiEdgeHudDisplayStyle(rawValue: Defaults[.aiEdgeHudStyle]) ?? .glowBar) == .glowBar
        let styleItem = NSMenuItem(
            title: isGlow ? "改为常驻悬浮胶囊" : "改为碰边光晕细条",
            action: #selector(menuToggleStyle),
            keyEquivalent: ""
        )
        styleItem.target = self
        menu.addItem(styleItem)

        let sizeMenu = NSMenu()
        let currentSize = Defaults[.aiEdgeHudSize]
        for preset in AiEdgeHudSizePreset.allCases {
            let item = NSMenuItem(title: preset.displayName, action: #selector(menuSelectHudSize(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = preset.rawValue
            item.state = (preset == currentSize) ? .on : .off
            sizeMenu.addItem(item)
        }
        let sizeParent = NSMenuItem(title: "HUD 尺寸（当前：\(currentSize.displayName)）", action: nil, keyEquivalent: "")
        sizeParent.submenu = sizeMenu
        menu.addItem(sizeParent)

        menu.addItem(.separator())

        let refreshItem = NSMenuItem(title: "立即刷新所有平台额度", action: #selector(menuRefresh), keyEquivalent: "")
        refreshItem.target = self
        menu.addItem(refreshItem)

        let inboxUnread = AgentCompletionInbox.shared.unreadCount
        let inboxTitle = inboxUnread > 0 ? "近期完成任务（\(inboxUnread) 未读）" : "近期完成任务"
        let inboxItem = NSMenuItem(title: inboxTitle, action: #selector(menuOpenAgentInbox), keyEquivalent: "")
        inboxItem.target = self
        menu.addItem(inboxItem)

        let statsItem = NSMenuItem(title: "打开 AI 用量与账单统计大窗", action: #selector(menuOpenStats), keyEquivalent: "")
        statsItem.target = self
        menu.addItem(statsItem)

        let settingsItem = NSMenuItem(title: "AI 额度与贴边 HUD 设置…", action: #selector(menuOpenSettings), keyEquivalent: "")
        settingsItem.target = self
        menu.addItem(settingsItem)

        return menu
    }

    @objc private func menuTogglePercent() {
        Defaults[.aiEdgeHudShowPercent].toggle()
    }

    @objc private func menuToggleStyle() {
        let isGlow = (AiEdgeHudDisplayStyle(rawValue: Defaults[.aiEdgeHudStyle]) ?? .glowBar) == .glowBar
        Defaults[.aiEdgeHudStyle] = isGlow ? AiEdgeHudDisplayStyle.iconRail.rawValue : AiEdgeHudDisplayStyle.glowBar.rawValue
    }

    @objc private func menuSelectHudSize(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String,
           let preset = AiEdgeHudSizePreset(rawValue: raw) {
            Defaults[.aiEdgeHudSize] = preset
        }
    }

    @objc private func menuRefresh() {
        Task { await AiQuotaManager.shared.refreshNow(force: true) }
    }

    @objc private func menuOpenAgentInbox() {
        openAgentInbox(anchorIndex: 0)
    }

    func openAgentInbox(anchorIndex: Int = 0) {
        autoAgentDismissTask?.cancel()
        autoAgentDismissTask = nil
        state.selectedItemId = nil
        state.popoverMode = .agentInbox(anchorIndex: anchorIndex)
        relayoutRailPanel(animated: false)
        relayoutPopoverPanel(animated: true)
        installPointerMonitors()
        installOutsideClickMonitors()
    }

    @objc private func menuOpenStats() {
        dismissPopover(collapseRail: true)
        AiUsageStatisticsWindowController.shared.showWindow()
    }

    @objc private func menuOpenSettings() {
        dismissPopover(collapseRail: true)
        SettingsWindowController.shared.showWindow(tab: "AiQuota")
    }

    private func scheduleReplyPillAutoDismiss(activityId: String, seconds: Double) {
        autoAgentDismissTask?.cancel()
        autoAgentDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self else { return }
            self.autoAgentDismissTask = nil
            // Keep visible if user moved cursor over the toast before timeout fired
            if let pp = self.popoverPanel, pp.isVisible, pp.frame.contains(NSEvent.mouseLocation) {
                return
            }
            if case .agentReplyPill(let aid, _) = self.state.popoverMode, aid == activityId {
                self.dismissPopover(collapseRail: !self.state.isRailHovered)
            }
        }
    }

    // MARK: - L3 Live Agent Auto-Pop (Approval & New Reply)

    private func handleExternalActivitiesChanged(_ activities: [LiveActivityItem]) {
        guard shouldBeActive, Defaults[.aiEdgeHudShowAgents] else { return }
        // In fullscreen or locked screen, completions are already silently recorded in AgentCompletionInbox
        guard !isTargetScreenFullscreen(), !SystemDisplayVisibilityMonitor.shared.shouldPauseVisibleAnimations else { return }

        // Only surface AI Agent activities (skip generic download center pill which lives in Dynamic Island)
        let agentActs = activities.filter { $0.source == .aiAgent }

        switch state.popoverMode {
        case .agentCard(let id, _), .agentReplyPill(let id, _):
            if !agentActs.contains(where: { $0.id == id && ($0.status == .waiting || $0.status == .success || $0.status == .error) }) {
                dismissPopover(collapseRail: !state.isRailHovered)
            }
        default: break
        }
        let alerts = agentActs.filter { $0.status == .success || $0.status == .waiting || $0.status == .error }
        func alertKey(_ item: LiveActivityItem) -> String {
            let token = item.turnKey ?? (item.status == .waiting ? item.actions.first?.callbackId : nil) ?? item.title
            return item.status.rawValue + ":" + item.id + ":" + token
        }
        alertedAgentIds = alertedAgentIds.intersection(alerts.map(alertKey))

        // First pending approval request takes priority, without replacing an approval the user is actively inspecting
        if let waiting = agentActs.first(where: { $0.status == .waiting }) {
            if case .agentCard(let currentId, _) = state.popoverMode, currentId != waiting.id,
               agentActs.contains(where: { $0.id == currentId && $0.status == .waiting }) {
                return
            }
            if alertedAgentIds.insert(alertKey(waiting)).inserted {
                autoAgentDismissTask?.cancel()
                autoAgentDismissTask = nil
                let idx = AiQuotaHealthHelper.matchingItemIndex(for: waiting, in: currentItems) ?? 0
                state.selectedItemId = nil
                state.popoverMode = .agentCard(activityId: waiting.id, anchorIndex: idx)
                relayoutRailPanel(animated: false)
                relayoutPopoverPanel()
                installPointerMonitors()
                installOutsideClickMonitors()
            }
            return
        }

        // Terminal completions/failures enter AgentCompletionInbox first (in LiveActivityHub.upsertExternal),
        // then optionally surface as a 6s toast if the user isn't currently inside a pinned card.
        guard let finished = agentActs.filter({ $0.status == .success || $0.status == .error })
            .max(by: { $0.updatedAt < $1.updatedAt }),
            alertedAgentIds.insert(alertKey(finished)).inserted else { return }
        if state.popoverMode.isPinnedClickMode { return }
        let idx = AiQuotaHealthHelper.matchingItemIndex(for: finished, in: currentItems) ?? 0
        state.selectedItemId = nil
        installPointerMonitors()
        installOutsideClickMonitors()
        state.popoverMode = .agentReplyPill(activityId: finished.id, anchorIndex: idx)
        relayoutRailPanel(animated: false)
        relayoutPopoverPanel()
        scheduleReplyPillAutoDismiss(activityId: finished.id, seconds: 6.0)
    }

    // MARK: - Lightweight Event Monitors (Active ONLY While Interacting)

    private func installPointerMonitors() {
        if pointerMoveMonitor == nil {
            pointerMoveMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handlePointerMoved(screenPoint: NSEvent.mouseLocation)
                }
            }
        }
        if localPointerMonitor == nil {
            localPointerMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
                self?.handlePointerMoved(screenPoint: NSEvent.mouseLocation)
                return event
            }
        }
    }

    private func installOutsideClickMonitors() {
        if outsideClickMonitor == nil {
            outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let pt = NSEvent.mouseLocation
                    let inRail = self.railPanel?.frame.contains(pt) ?? false
                    let inPop = self.popoverPanel?.frame.contains(pt) ?? false
                    if !inRail && !inPop {
                        self.dismissPopover(collapseRail: true)
                    }
                }
            }
        }
        if escKeyMonitor == nil {
            escKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                if event.keyCode == 53 {
                    Task { @MainActor [weak self] in
                        self?.dismissPopover(collapseRail: true)
                    }
                    return nil
                }
                return event
            }
        }
    }

    private func removeOutsideClickMonitors() {
        if let m = outsideClickMonitor {
            NSEvent.removeMonitor(m)
            outsideClickMonitor = nil
        }
        if let k = escKeyMonitor {
            NSEvent.removeMonitor(k)
            escKeyMonitor = nil
        }
    }

    private func removeAllMonitors() {
        removeOutsideClickMonitors()
        if let m = pointerMoveMonitor {
            NSEvent.removeMonitor(m)
            pointerMoveMonitor = nil
        }
        if let l = localPointerMonitor {
            NSEvent.removeMonitor(l)
            localPointerMonitor = nil
        }
    }
}

// MARK: - Panel 1 SwiftUI View: Floating Rounded Capsule / Glow Edge Bar

// Animate only the visual rail after AppKit has assigned its final frame.
// The tracking overlay stays full size throughout, including rapid re-entry.
private struct EdgeRailEntrance: ViewModifier {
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

private struct AiEdgeHudRailRootView: View {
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

private struct EdgeHudRingSlotView: View, Equatable {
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

// MARK: - Core Animation HUD Layer Views (Zero SwiftUI Per-Frame Layout)

private struct HudOrbitalArcLayerView: NSViewRepresentable {
    let slotId: String
    let nsColor: NSColor
    let isActive: Bool

    func makeNSView(context: Context) -> HudOrbitalArcNSView {
        let view = HudOrbitalArcNSView(slotId: slotId)
        view.configure(color: nsColor, isActive: isActive)
        return view
    }

    func updateNSView(_ nsView: HudOrbitalArcNSView, context: Context) {
        nsView.configure(color: nsColor, isActive: isActive)
    }

    static func dismantleNSView(_ nsView: HudOrbitalArcNSView, coordinator: ()) {
        nsView.teardown()
    }

    final class HudOrbitalArcNSView: NSView {
        private let diagnosticsId: String
        private let rotatingContainer = CALayer()
        private let gradientLayer = CAGradientLayer()
        private let maskShapeLayer = CAShapeLayer()
        private var currentColor: NSColor = .systemCyan
        private var desiredActive: Bool = false
        private var isSpinning: Bool = false
        private var lastBoundsSize: CGSize = .zero
        private var lastScale: CGFloat = 0
        private var policyCancellables = Set<AnyCancellable>()

        private static let rotationDuration: CFTimeInterval = 360.0 / 210.0 // ~1.7142857s (exact 210°/s)
        private static let arcFraction: CGFloat = 0.28
        private static let strokeLineWidth: CGFloat = 2.2

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        init(slotId: String) {
            self.diagnosticsId = "hud.orbit.\(slotId)"
            super.init(frame: NSRect(x: 0, y: 0, width: 35, height: 35))
            wantsLayer = true
            layerContentsRedrawPolicy = .never
            setupLayers()
            observePolicy()
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) not supported")
        }

        deinit {
            RuntimeDiagnostics.shared.unregisterDecorativeAnimation(diagnosticsId)
        }

        private func setupLayers() {
            guard let root = layer else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            root.masksToBounds = false
            root.allowsEdgeAntialiasing = true

            rotatingContainer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            rotatingContainer.allowsEdgeAntialiasing = true
            rotatingContainer.isGeometryFlipped = true

            gradientLayer.type = .conic
            gradientLayer.startPoint = CGPoint(x: 0.5, y: 0.5)
            gradientLayer.endPoint = CGPoint(x: 1.0, y: 0.5)
            gradientLayer.allowsEdgeAntialiasing = true

            maskShapeLayer.fillColor = nil
            maskShapeLayer.strokeColor = NSColor.white.cgColor
            maskShapeLayer.lineWidth = Self.strokeLineWidth
            maskShapeLayer.lineCap = .round
            maskShapeLayer.allowsEdgeAntialiasing = true

            gradientLayer.mask = maskShapeLayer
            rotatingContainer.addSublayer(gradientLayer)
            root.addSublayer(rotatingContainer)
            CATransaction.commit()
        }

        private func observePolicy() {
            let monitor = SystemDisplayVisibilityMonitor.shared
            Publishers.CombineLatest4(
                monitor.$isScreenSleeping,
                monitor.$isScreenLocked,
                monitor.$reduceMotionEnabled,
                monitor.$isLowPowerModeEnabled
            )
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _, _, _ in
                self?.syncAnimation(forceRebuild: true)
            }
            .store(in: &policyCancellables)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            updateGeometryIfNeeded()
            syncAnimation(forceRebuild: false)
        }

        override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()
            updateGeometryIfNeeded()
        }

        override func layout() {
            super.layout()
            updateGeometryIfNeeded()
        }

        private func updateGeometryIfNeeded() {
            let size = bounds.size
            guard size.width > 0, size.height > 0 else { return }
            let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            guard size != lastBoundsSize || scale != lastScale else { return }
            lastBoundsSize = size
            lastScale = scale

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let rect = CGRect(origin: .zero, size: size)
            rotatingContainer.bounds = rect
            rotatingContainer.position = CGPoint(x: size.width / 2.0, y: size.height / 2.0)
            rotatingContainer.contentsScale = scale

            gradientLayer.frame = rect
            gradientLayer.contentsScale = scale

            maskShapeLayer.frame = rect
            maskShapeLayer.contentsScale = scale

            let radius = max(1.0, min(size.width, size.height) / 2.0 - Self.strokeLineWidth / 2.0)
            let path = CGMutablePath()
            path.addArc(
                center: CGPoint(x: size.width / 2.0, y: size.height / 2.0),
                radius: radius,
                startAngle: 0,
                endAngle: Self.arcFraction * 2.0 * .pi,
                clockwise: false
            )
            maskShapeLayer.path = path
            CATransaction.commit()
        }

        func configure(color: NSColor, isActive: Bool) {
            let colorChanged = (color != currentColor)
            currentColor = color
            desiredActive = isActive

            if colorChanged || gradientLayer.colors == nil {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                let resolved = color.usingColorSpace(.sRGB) ?? color
                let clear = resolved.withAlphaComponent(0.0).cgColor
                let peak = resolved.withAlphaComponent(0.95).cgColor
                // Match SwiftUI AngularGradient([0.0, 0.95]) across the 28% visible arc smoothly
                gradientLayer.colors = [clear, peak, peak, clear]
                gradientLayer.locations = [0.0, NSNumber(value: Double(Self.arcFraction)), NSNumber(value: Double(Self.arcFraction) + 0.02), 1.0]
                CATransaction.commit()
            }

            updateGeometryIfNeeded()
            syncAnimation(forceRebuild: false)
        }

        func teardown() {
            desiredActive = false
            removeSpinAnimation()
        }

        private func syncAnimation(forceRebuild: Bool) {
            let monitor = SystemDisplayVisibilityMonitor.shared
            let canShow = desiredActive && window != nil && !monitor.shouldPauseVisibleAnimations

            guard canShow else {
                removeSpinAnimation()
                return
            }

            if monitor.reduceMotionEnabled {
                removeSpinAnimation()
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                rotatingContainer.transform = CATransform3DIdentity
                CATransaction.commit()
                return
            }

            if isSpinning && !forceRebuild {
                return
            }

            let anim = CABasicAnimation(keyPath: "transform.rotation.z")
            anim.fromValue = 0.0
            anim.toValue = Double.pi * 2.0
            anim.duration = Self.rotationDuration
            anim.repeatCount = .infinity
            anim.isRemovedOnCompletion = false
            anim.timeOffset = monitor.alignedTimeOffset(forDuration: Self.rotationDuration)
            if #available(macOS 13.0, *), monitor.isLowPowerModeEnabled {
                anim.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 24, preferred: 20)
            }

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            rotatingContainer.removeAnimation(forKey: "orbitalSpin")
            rotatingContainer.add(anim, forKey: "orbitalSpin")
            CATransaction.commit()

            isSpinning = true
            RuntimeDiagnostics.shared.registerDecorativeAnimation(diagnosticsId)
        }

        private func removeSpinAnimation() {
            if isSpinning {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                rotatingContainer.removeAnimation(forKey: "orbitalSpin")
                CATransaction.commit()
                isSpinning = false
            }
            RuntimeDiagnostics.shared.unregisterDecorativeAnimation(diagnosticsId)
        }
    }
}

private struct HudBreathingDotLayerView: NSViewRepresentable {
    let nsColor: NSColor
    let isActive: Bool

    func makeNSView(context: Context) -> HudBreathingDotNSView {
        let view = HudBreathingDotNSView()
        view.configure(color: nsColor, isActive: isActive)
        return view
    }

    func updateNSView(_ nsView: HudBreathingDotNSView, context: Context) {
        nsView.configure(color: nsColor, isActive: isActive)
    }

    static func dismantleNSView(_ nsView: HudBreathingDotNSView, coordinator: ()) {
        nsView.teardown()
    }

    final class HudBreathingDotNSView: NSView {
        private let diagnosticsId = "hud.breath.dot"
        private let dotLayer = CALayer()
        private var currentColor: NSColor = .systemCyan
        private var desiredActive: Bool = false
        private var isBreathing: Bool = false
        private var lastBoundsSize: CGSize = .zero
        private var policyCancellables = Set<AnyCancellable>()

        private static let breathingPeriod: CFTimeInterval = (2.0 * Double.pi) / 4.2 // ~1.4959965s
        private static let sineKeyframes: [Double] = {
            let steps = 24
            return (0 ... steps).map { idx in
                let phase = (Double(idx) / Double(steps)) * 2.0 * Double.pi
                return 0.55 + 0.45 * sin(phase)
            }
        }()

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layerContentsRedrawPolicy = .never
            setupLayers()
            observePolicy()
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) not supported")
        }

        deinit {
            RuntimeDiagnostics.shared.unregisterDecorativeAnimation(diagnosticsId)
        }

        private func setupLayers() {
            guard let root = layer else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            root.masksToBounds = false
            dotLayer.masksToBounds = false
            dotLayer.shadowOpacity = 1.0
            dotLayer.shadowRadius = 3.0
            dotLayer.shadowOffset = .zero
            root.addSublayer(dotLayer)
            CATransaction.commit()
        }

        private func observePolicy() {
            let monitor = SystemDisplayVisibilityMonitor.shared
            Publishers.CombineLatest4(
                monitor.$isScreenSleeping,
                monitor.$isScreenLocked,
                monitor.$reduceMotionEnabled,
                monitor.$isLowPowerModeEnabled
            )
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _, _, _ in
                self?.syncAnimation(forceRebuild: true)
            }
            .store(in: &policyCancellables)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            updateGeometryIfNeeded()
            syncAnimation(forceRebuild: false)
        }

        override func layout() {
            super.layout()
            updateGeometryIfNeeded()
        }

        private func updateGeometryIfNeeded() {
            let size = bounds.size
            guard size.width > 0, size.height > 0, size != lastBoundsSize else { return }
            lastBoundsSize = size
            let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            dotLayer.frame = CGRect(origin: .zero, size: size)
            dotLayer.cornerRadius = min(size.width, size.height) / 2.0
            dotLayer.contentsScale = scale
            CATransaction.commit()
        }

        func configure(color: NSColor, isActive: Bool) {
            let colorChanged = (color != currentColor)
            currentColor = color
            desiredActive = isActive

            if colorChanged || dotLayer.backgroundColor == nil {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                let resolved = color.usingColorSpace(.sRGB) ?? color
                dotLayer.backgroundColor = resolved.cgColor
                dotLayer.shadowColor = resolved.withAlphaComponent(0.85).cgColor
                CATransaction.commit()
            }

            updateGeometryIfNeeded()
            syncAnimation(forceRebuild: false)
        }

        func teardown() {
            desiredActive = false
            removeBreathAnimation()
        }

        private func syncAnimation(forceRebuild: Bool) {
            let monitor = SystemDisplayVisibilityMonitor.shared
            let canShow = desiredActive && window != nil && !monitor.shouldPauseVisibleAnimations

            guard canShow else {
                removeBreathAnimation()
                return
            }

            if monitor.reduceMotionEnabled {
                removeBreathAnimation()
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                dotLayer.opacity = 0.92
                CATransaction.commit()
                return
            }

            if isBreathing && !forceRebuild {
                return
            }

            let anim = CAKeyframeAnimation(keyPath: "opacity")
            anim.values = Self.sineKeyframes
            let count = max(1, Self.sineKeyframes.count - 1)
            anim.keyTimes = (0 ... count).map { NSNumber(value: Double($0) / Double(count)) }
            anim.calculationMode = .linear
            anim.duration = Self.breathingPeriod
            anim.repeatCount = .infinity
            anim.isRemovedOnCompletion = false
            anim.timeOffset = monitor.alignedTimeOffset(forDuration: Self.breathingPeriod)
            if #available(macOS 13.0, *), monitor.isLowPowerModeEnabled {
                anim.preferredFrameRateRange = CAFrameRateRange(minimum: 12, maximum: 20, preferred: 15)
            }

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            dotLayer.removeAnimation(forKey: "breathOpacity")
            dotLayer.add(anim, forKey: "breathOpacity")
            CATransaction.commit()

            isBreathing = true
            RuntimeDiagnostics.shared.registerDecorativeAnimation(diagnosticsId)
        }

        private func removeBreathAnimation() {
            if isBreathing {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                dotLayer.removeAnimation(forKey: "breathOpacity")
                dotLayer.opacity = 0.85
                CATransaction.commit()
                isBreathing = false
            }
            RuntimeDiagnostics.shared.unregisterDecorativeAnimation(diagnosticsId)
        }
    }
}

// MARK: - Single Unified AppKit Interaction Overlay for Rail (Hover + Click + Drag Anywhere + Right-Click)

private struct EdgeHudRailInteractionOverlay: NSViewRepresentable {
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

// MARK: - Panel 2 SwiftUI Root: Crisp Aligned Popover (L1 / L2 / L3) with Spring Motion

private struct AiEdgeHudPopoverRootView: View {
    @ObservedObject var state: AiEdgeHudState
    unowned let controller: AiEdgeHudController
    @ObservedObject var quota = AiQuotaManager.shared
    @ObservedObject var hub = LiveActivityHub.shared
    @Default(.aiQuotaShowRemaining) private var showRemaining
    @Default(.aiEdgeHudSide) private var sideRaw
    @Default(.aiEdgeHudSize) private var hudSize
    @Default(.enableShadow) private var enableShadow

    private var side: AiEdgeHudDockSide {
        AiEdgeHudDockSide(rawValue: sideRaw) ?? .left
    }

    private var contentAlignment: Alignment {
        switch side {
        case .left: return .leading
        case .right: return .trailing
        case .bottom: return .bottom
        }
    }

    private var popAnchor: UnitPoint {
        switch side {
        case .left: return .leading
        case .right: return .trailing
        case .bottom: return .bottom
        }
    }

    private var items: [AiQuotaSnapshotItem] {
        Array(quota.visibleSnapshots.prefix(12))
    }

    private func isMultiAccount(_ item: AiQuotaSnapshotItem) -> Bool {
        items.filter { $0.providerId == item.providerId }.count > 1
    }

    var body: some View {
        ZStack(alignment: contentAlignment) {
            switch state.popoverMode {
            case .none:
                EmptyView()
            case .hoverPill(let itemId, _):
                if let item = items.first(where: { $0.id == itemId }) {
                    EdgeHudHoverQuickPill(
                        item: item,
                        liveAgent: controller.matchingLiveAgent(for: item),
                        showAccountName: isMultiAccount(item),
                        showRemaining: showRemaining,
                        enableShadow: enableShadow,
                        side: side,
                        isPopoverVisible: state.isPopoverVisuallyActive,
                        scale: hudSize.scaleFactor
                    )
                    .id("hover-\(item.id)")
                    .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: popAnchor)))
                }
            case .detailCard(let itemId, let anchorIdx):
                if let item = items.first(where: { $0.id == itemId }) {
                    let matchedAgents = controller.matchingLiveAgents(for: item)
                    EdgeHudDetailCardView(
                        item: item,
                        liveAgent: matchedAgents.first,
                        liveAgentCount: matchedAgents.count,
                        showRemaining: showRemaining,
                        showBurnRate: $state.showBurnRate,
                        hoveredBucketId: $state.hoveredChartBucketId,
                        enableShadow: enableShadow,
                        popAnchor: popAnchor,
                        isPopoverVisible: state.isPopoverVisuallyActive,
                        scale: hudSize.scaleFactor,
                        onAgentAction: { act, actId in
                            if act.type == .focusApp { controller.dismissPopover(collapseRail: true) }
                            hub.performAction(act, activityId: actId)
                        },
                        onOpenInbox: {
                            controller.openAgentInbox(anchorIndex: anchorIdx)
                        },
                        onOpenStatistics: {
                            controller.dismissPopover(collapseRail: true)
                            AiUsageStatisticsWindowController.shared.showWindow()
                        },
                        onOpenSettings: {
                            controller.dismissPopover(collapseRail: true)
                            SettingsWindowController.shared.showWindow(tab: "AiQuota")
                        }
                    )
                    .id("detail-\(item.id)")
                    .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: popAnchor)))
                }
            case .agentReplyPill(let activityId, let anchorIndex):
                if let act = hub.externalActivities.first(where: { $0.id == activityId }) {
                    EdgeHudAgentReplyPill(
                        activity: act,
                        enableShadow: enableShadow,
                        scale: hudSize.scaleFactor,
                        onFocusApp: {
                            controller.openAgentReply(activityId: activityId, anchorIndex: anchorIndex)
                        },
                        onViewLater: {
                            controller.dismissPopover(collapseRail: !state.isRailHovered)
                        },
                        onOpenInbox: {
                            controller.openAgentInbox(anchorIndex: anchorIndex)
                        }
                    )
                    .transition(.opacity.combined(with: .scale(scale: 0.93, anchor: popAnchor)))
                }
            case .agentCard(let activityId, _):
                if let act = hub.externalActivities.first(where: { $0.id == activityId }) {
                    EdgeHudAgentActionCard(
                        activity: act,
                        enableShadow: enableShadow,
                        isPopoverVisible: state.isPopoverVisuallyActive,
                        scale: hudSize.scaleFactor,
                        onAction: { action in
                            // Validate approval action is still live before executing callback
                            if action.type == .callback {
                                let stillLive = hub.externalActivities.contains(where: { $0.id == act.id && $0.status == .waiting })
                                guard stillLive else {
                                    controller.dismissPopover(collapseRail: false)
                                    return
                                }
                            }
                            hub.performAction(action, activityId: act.id)
                            controller.dismissPopover(collapseRail: false)
                        },
                        onViewUsage: {
                            controller.dismissPopover(collapseRail: true)
                            AiUsageStatisticsWindowController.shared.showWindow()
                        },
                        onClose: {
                            controller.dismissPopover(collapseRail: false)
                        }
                    )
                    .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: popAnchor)))
                }
            case .agentInbox:
                EdgeHudAgentInboxCard(
                    enableShadow: enableShadow,
                    scale: hudSize.scaleFactor,
                    onFocusRecord: { rec in
                        AgentCompletionInbox.shared.focusApp(for: rec)
                        controller.dismissPopover(collapseRail: true)
                    },
                    onClose: {
                        controller.dismissPopover(collapseRail: false)
                    }
                )
                .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: popAnchor)))
            }
        }
        .padding(AiEdgeHudController.popoverMargin)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: contentAlignment)
    }
}

// MARK: - L1 Minimal Hover Quick Pill (Exact 6pt Hug + Optional Live Agent Ticker)

private struct EdgeHudHoverQuickPill: View {
    let item: AiQuotaSnapshotItem
    let liveAgent: LiveActivityItem?
    let showAccountName: Bool
    let showRemaining: Bool
    let enableShadow: Bool
    let side: AiEdgeHudDockSide
    let isPopoverVisible: Bool
    var scale: CGFloat = 1.0

    @State private var appeared = false

    private func fs(_ base: CGFloat) -> CGFloat { (base * scale * 2).rounded() / 2 }

    var body: some View {
        let color = AiQuotaHealthHelper.percentTextColor(for: item, showRemaining: showRemaining)

        HStack(spacing: round(8 * scale)) {
            if showAccountName {
                HStack(spacing: round(4 * scale)) {
                    Text(item.cardTitle)
                        .font(.system(size: fs(11), weight: .semibold))
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(1)
                    if item.isActiveAccount == true {
                        Text("当前")
                            .font(.system(size: fs(8.5), weight: .bold))
                            .foregroundStyle(Color(red: 0.28, green: 0.90, blue: 0.56))
                            .padding(.horizontal, round(4.5 * scale))
                            .padding(.vertical, round(1 * scale))
                            .background(Capsule().fill(Color.green.opacity(0.18)))
                    }
                }
            }

            if !item.available {
                Text(item.cardTitle)
                    .font(.system(size: fs(11), weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(1)
                Text("未连接")
                    .font(.system(size: fs(10.5)))
                    .foregroundStyle(.white.opacity(0.48))
            } else if item.isBalanceBased {
                Text(item.cardTitle)
                    .font(.system(size: fs(10.5), weight: .medium))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
                Text(item.formattedCenterText(showRemaining: true))
                    .font(.system(size: fs(11.5), weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(color)
                    .fixedSize(horizontal: true, vertical: false)
            } else {
                if let p = item.primary {
                    let pVal = Int(round(showRemaining ? p.remainingPercent : p.usedPercent))
                    HStack(spacing: round(3 * scale)) {
                        Text(shortWindowLabel(p.label))
                            .font(.system(size: fs(10.5), weight: .medium))
                            .foregroundStyle(.white.opacity(0.50))
                        Text("\(pVal)%")
                            .font(.system(size: fs(11.5), weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(color)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }

                if let s = item.secondary {
                    let sVal = Int(round(showRemaining ? s.remainingPercent : s.usedPercent))
                    HStack(spacing: round(3 * scale)) {
                        Text(shortWindowLabel(s.label))
                            .font(.system(size: fs(10.5), weight: .medium))
                            .foregroundStyle(.white.opacity(0.50))
                        Text("\(sVal)%")
                            .font(.system(size: fs(11.5), weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.white.opacity(0.92))
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }
            }

            if let act = liveAgent, act.status == .running || act.status == .waiting {
                let tint: Color = act.status == .waiting ? .orange : .cyan
                HStack(spacing: round(4 * scale)) {
                    Circle().fill(tint).frame(width: round(5 * scale), height: round(5 * scale))
                    if act.status == .running, let started = act.startedAt {
                        if isPopoverVisible {
                            TimelineView(.periodic(from: .now, by: 1.0)) { tl in
                                Text(formatLiveElapsed(since: started, at: tl.date))
                                    .font(.system(size: fs(10), weight: .bold, design: .monospaced))
                                    .foregroundStyle(tint)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                        } else {
                            Text(formatLiveElapsed(since: started, at: Date()))
                                .font(.system(size: fs(10), weight: .bold, design: .monospaced))
                                .foregroundStyle(tint)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    } else {
                        Text("待确认")
                            .font(.system(size: fs(10), weight: .bold))
                            .foregroundStyle(tint)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .padding(.horizontal, round(6 * scale))
                .padding(.vertical, round(2 * scale))
                .background(Capsule().fill(tint.opacity(0.16)))
            }
        }
        .padding(.horizontal, round(11 * scale))
        .frame(height: round(30 * scale))
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: round(12 * scale), style: .continuous)
                    .fill(.ultraThinMaterial)
                    .environment(\.colorScheme, .dark)
                RoundedRectangle(cornerRadius: round(12 * scale), style: .continuous)
                    .fill(Color(red: 0.05, green: 0.06, blue: 0.08).opacity(0.84))
            }
            .overlay(
                RoundedRectangle(cornerRadius: round(12 * scale), style: .continuous)
                    .strokeBorder(IslandStyle.liquidGlassBorder(topLeadingOpacity: 0.34, midOpacity: 0.06, bottomTrailingOpacity: 0.16), lineWidth: 0.9)
            )
        )
        .shadow(
            color: enableShadow ? Color.black.opacity(0.22) : .clear,
            radius: enableShadow ? 4 : 0,
            y: enableShadow ? 1 : 0
        )
        .scaleEffect(appeared ? 1.0 : 0.94)
        .offset(x: appeared ? 0 : (side == .right ? 6 : (side == .left ? -6 : 0)), y: appeared ? 0 : (side == .bottom ? 6 : 0))
        .opacity(appeared ? 1.0 : 0.0)
        .onAppear {
            withAnimation(.spring(response: 0.24, dampingFraction: 0.80)) {
                appeared = true
            }
        }
    }

    private func shortWindowLabel(_ raw: String) -> String {
        let lower = raw.lowercased()
        if lower.contains("5") { return "5h" }
        if lower.contains("7") || lower.contains("周") || lower.contains("week") { return "周" }
        if lower.contains("月") || lower.contains("month") { return "月" }
        return raw
    }
}

// MARK: - L2 Detail Card (1:1 agent-hud-open: Spring Pop + Live Agent Bar + Per-Provider Tokens & Hover Callout)

private struct EdgeHudDetailCardView: View {
    let item: AiQuotaSnapshotItem
    let liveAgent: LiveActivityItem?
    var liveAgentCount: Int = 1
    let showRemaining: Bool
    @Binding var showBurnRate: Bool
    @Binding var hoveredBucketId: String?
    let enableShadow: Bool
    let popAnchor: UnitPoint
    let isPopoverVisible: Bool
    var scale: CGFloat = 1.0
    let onAgentAction: (LiveActivityAction, String) -> Void
    let onOpenInbox: () -> Void
    let onOpenStatistics: () -> Void
    let onOpenSettings: () -> Void

    @ObservedObject var manager = AiQuotaManager.shared
    @ObservedObject var inbox = AgentCompletionInbox.shared
    @Namespace private var modeToggleNS
    @State private var appeared = false

    private func fs(_ base: CGFloat) -> CGFloat { (base * scale * 2).rounded() / 2 }

    var body: some View {
        let brand = item.provider?.brandColor ?? Color.cyan
        let health = AiQuotaHealthHelper.healthColor(for: item)
        let cardR = round(16 * scale)

        VStack(alignment: .leading, spacing: round(10 * scale)) {
            cardHeader
            if let act = liveAgent {
                liveAgentBar(act)
            }
            quotaSection(brand: brand, health: health)
            tokenChartSection(brand: brand)
            footerIconsBar
        }
        .padding(round(12 * scale))
        .frame(width: round(296 * scale))
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: cardR, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .environment(\.colorScheme, .dark)
                RoundedRectangle(cornerRadius: cardR, style: .continuous)
                    .fill(Color(red: 0.05, green: 0.06, blue: 0.08).opacity(0.86))
            }
            .overlay(
                RoundedRectangle(cornerRadius: cardR, style: .continuous)
                    .strokeBorder(IslandStyle.liquidGlassBorder(topLeadingOpacity: 0.34, midOpacity: 0.06, bottomTrailingOpacity: 0.16), lineWidth: 0.95)
            )
        )
        .shadow(
            color: enableShadow ? Color.black.opacity(0.24) : .clear,
            radius: enableShadow ? 4.5 : 0,
            y: enableShadow ? 1 : 0
        )
        .scaleEffect(appeared ? 1.0 : 0.93, anchor: popAnchor)
        .opacity(appeared ? 1.0 : 0.0)
        .onAppear {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.80)) {
                appeared = true
            }
        }
    }

    private var cardHeader: some View {
        HStack(spacing: round(8 * scale)) {
            if let p = item.provider {
                AiProviderIconView(provider: p, size: round(16 * scale))
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(item.cardTitle)
                    .font(.system(size: fs(12.5), weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if let sub = item.planLabel ?? item.accountLabel, !sub.isEmpty {
                    Text(sub)
                        .font(.system(size: fs(9.5)))
                        .foregroundStyle(.white.opacity(0.46))
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)

            if item.available && !item.isBalanceBased {
                // Top-right segmented toggle: `%` (Quota) | `flame` (Burn Rate) with sliding thumb
                HStack(spacing: 2) {
                    modeToggleButton(icon: "percent", active: !showBurnRate, help: "查看额度比例") {
                        withAnimation(.spring(response: 0.24, dampingFraction: 0.80)) { showBurnRate = false }
                    }
                    modeToggleButton(icon: "flame.fill", active: showBurnRate, help: "查看消耗速率与预计耗尽时间") {
                        withAnimation(.spring(response: 0.24, dampingFraction: 0.80)) { showBurnRate = true }
                    }
                }
                .padding(2)
                .background(Capsule().fill(Color.white.opacity(0.08)))
            }

            Button {
                Task {
                    await manager.refreshNow(force: true)
                    await manager.refreshBilling(forceRescan: false)
                }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: fs(10), weight: .semibold))
                    .foregroundStyle(.white.opacity(0.58))
                    .frame(width: round(22 * scale), height: round(22 * scale))
                    .background(Circle().fill(Color.white.opacity(0.06)))
            }
            .buttonStyle(.plain)
            .help("刷新额度与账单")
        }
    }

    private func modeToggleButton(icon: String, active: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: fs(9.5), weight: .semibold))
                .foregroundStyle(active ? Color.white : Color.white.opacity(0.45))
                .frame(width: round(22 * scale), height: round(18 * scale))
                .background {
                    if active {
                        Capsule()
                            .fill(Color.white.opacity(0.20))
                            .matchedGeometryEffect(id: "hudModeThumb", in: modeToggleNS)
                    }
                }
        }
        .buttonStyle(.plain)
        .help(help)
    }

    /// Compact inline live Agent activity bar shown inside L2 card when this provider has an active task.
    private func liveAgentBar(_ act: LiveActivityItem) -> some View {
        let tint: Color = {
            switch act.status {
            case .waiting: return .orange
            case .success: return .green
            case .error: return Color(red: 0.94, green: 0.27, blue: 0.27)
            case .quiet: return Color.white.opacity(0.65)
            case .unknown: return Color(red: 0.66, green: 0.55, blue: 0.98)
            case .running: return .cyan
            }
        }()
        return HStack(spacing: round(6 * scale)) {
            Circle().fill(tint).frame(width: round(6 * scale), height: round(6 * scale))
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(act.title)
                        .font(.system(size: fs(10.5), weight: .semibold))
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if liveAgentCount > 1 {
                        Text("\(liveAgentCount) 会话")
                            .font(.system(size: fs(8.5), weight: .bold))
                            .foregroundStyle(tint)
                            .padding(.horizontal, round(4 * scale))
                            .padding(.vertical, 1)
                            .background(Capsule().fill(tint.opacity(0.16)))
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                if (act.status == .quiet || act.status == .unknown), let lp = act.lastProgressAt {
                    let secs = max(1, Int(Date().timeIntervalSince(lp)))
                    Text(secs >= 60 ? "上次进展 \(secs / 60) 分钟前" : "上次进展 \(secs) 秒前")
                        .font(.system(size: fs(8.5)))
                        .foregroundStyle(.white.opacity(0.48))
                }
            }
            Spacer(minLength: 4)
            if (act.status == .running || act.status == .quiet), let started = act.startedAt {
                if isPopoverVisible && act.status == .running {
                    TimelineView(.periodic(from: .now, by: 1.0)) { tl in
                        Text(formatLiveElapsed(since: started, at: tl.date))
                            .font(.system(size: fs(9.5), weight: .bold, design: .monospaced))
                            .foregroundStyle(tint)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                } else {
                    Text(formatLiveElapsed(since: started, at: Date()))
                        .font(.system(size: fs(9.5), weight: .bold, design: .monospaced))
                        .foregroundStyle(tint)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            if let primaryAct = act.actions.first {
                Button {
                    onAgentAction(primaryAct, act.id)
                } label: {
                    Text(primaryAct.label)
                        .font(.system(size: fs(9.5), weight: .semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, round(7 * scale))
                        .frame(height: round(19 * scale))
                        .background(Capsule().fill(tint))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, round(8 * scale))
        .padding(.vertical, round(6 * scale))
        .background(
            RoundedRectangle(cornerRadius: round(9 * scale), style: .continuous)
                .fill(tint.opacity(0.11))
                .overlay(
                    RoundedRectangle(cornerRadius: round(9 * scale), style: .continuous)
                        .strokeBorder(tint.opacity(0.28), lineWidth: 0.7)
                )
        )
    }

    @ViewBuilder
    private func quotaSection(brand: Color, health: Color) -> some View {
        VStack(alignment: .leading, spacing: round(7 * scale)) {
            if !item.available {
                Text(item.statusMessage ?? "暂未获取到该平台数据，请检查登录态或密钥")
                    .font(.system(size: fs(10.5)))
                    .foregroundStyle(.white.opacity(0.60))
                    .padding(.vertical, round(4 * scale))
            } else if item.isBalanceBased {
                HStack(spacing: round(8 * scale)) {
                    Circle().fill(health).frame(width: round(6 * scale), height: round(6 * scale))
                    Text("可用余额")
                        .font(.system(size: fs(11), weight: .medium))
                        .foregroundStyle(.white.opacity(0.82))
                    Spacer()
                    Text(item.formattedCenterText(showRemaining: true))
                        .font(.system(size: fs(14), weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(health)
                }
            } else {
                if let p = item.primary {
                    singleLineQuotaRow(window: p, tint: health)
                }
                if let s = item.secondary {
                    let sUsed = s.usedPercent
                    let sColor = sUsed >= 90
                        ? Color(red: 0.94, green: 0.27, blue: 0.27)
                        : (sUsed >= 70 ? Color.orange : Color(red: 0.26, green: 0.84, blue: 0.52))
                    singleLineQuotaRow(window: s, tint: sColor)
                }
            }
        }
    }

    /// Clean compact reset string (`45m` / `4h 59m` / `5天 23h`) without trailing `后恢复` truncation.
    private func compactResetLabel(_ window: AiQuotaWindow) -> String {
        let raw = window.formattedResetCountdown()
        if raw.isEmpty { return "—" }
        return raw
            .replacingOccurrences(of: "后恢复", with: "")
            .replacingOccurrences(of: "后重置", with: "")
            .trimmingCharacters(in: .whitespaces)
    }

    /// Single crisp horizontal row (`● 5小时  [━━──]  100%  4h 59m`) with numeric text transitions.
    private func singleLineQuotaRow(window: AiQuotaWindow, tint: Color) -> some View {
        let ratio = (showRemaining ? window.remainingPercent : window.usedPercent) / 100.0
        let pctInt = Int(round(showRemaining ? window.remainingPercent : window.usedPercent))
        let burn = AiQuotaHealthHelper.burnRateSummary(for: window)

        return HStack(spacing: round(7 * scale)) {
            Circle()
                .fill(tint)
                .frame(width: round(6 * scale), height: round(6 * scale))

            Text(window.label)
                .font(.system(size: fs(11), weight: .medium))
                .foregroundStyle(.white.opacity(0.86))
                .lineLimit(1)
                .frame(width: round(54 * scale), alignment: .leading)

            GeometryReader { geo in
                let clamped = min(1.0, max(0.0, ratio))
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.11))
                    if clamped > 0.005 {
                        Capsule()
                            .fill(tint)
                            .frame(width: max(4, geo.size.width * CGFloat(clamped)))
                            .animation(.spring(response: 0.35, dampingFraction: 0.82), value: clamped)
                    }
                }
            }
            .frame(width: round(58 * scale), height: max(4.5, 4.5 * scale))

            Spacer(minLength: 2)

            if showBurnRate {
                Text(burn.rateText)
                    .font(.system(size: fs(10.5), weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(burn.isRisky ? Color.orange : Color(red: 0.26, green: 0.84, blue: 0.52))
                    .contentTransition(.numericText())
                    .fixedSize(horizontal: true, vertical: false)
                Text(burn.etaText)
                    .font(.system(size: fs(9.5), design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.50))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            } else {
                Text("\(pctInt)%")
                    .font(.system(size: fs(11), weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(tint)
                    .contentTransition(.numericText())
                    .frame(width: round(36 * scale), alignment: .trailing)
                    .fixedSize(horizontal: true, vertical: false)
                Text(compactResetLabel(window))
                    .font(.system(size: fs(9.5), design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.48))
                    .lineLimit(1)
                    .frame(minWidth: round(44 * scale), alignment: .trailing)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
    }

    /// Per-provider independent Tokens bar chart + floating hover callout card (1:1 agent-hud-open 00:09–00:10).
    @ViewBuilder
    private func tokenChartSection(brand: Color) -> some View {
        let providerSeries = manager.billingSummary?.daily30(forProvider: item.providerId)
        let prov30 = manager.billingSummary?.providerBreakdown(for: item.providerId, period: .last30Days)
        let provToday = manager.billingSummary?.providerBreakdown(for: item.providerId, period: .today)

        if let series = providerSeries {
            let slice = Array(series.suffix(30))
            let maxVal = max(1.0, slice.map { Double($0.tokens) > 0 ? Double($0.tokens) : $0.costUSD * 100_000 }.max() ?? 1.0)
            let hoveredBucket = slice.first(where: { $0.id == hoveredBucketId })
            let summaryTokens = prov30?.tokens ?? slice.reduce(0) { $0 + $1.tokens }
            let summaryCost = prov30?.costUSD ?? slice.reduce(0) { $0 + $1.costUSD }
            let chartH = round(46 * scale)

            VStack(alignment: .leading, spacing: round(6 * scale)) {
                HStack(spacing: round(6 * scale)) {
                    Text("Tokens")
                        .font(.system(size: fs(10.5), weight: .semibold))
                        .foregroundStyle(.white.opacity(0.62))
                        .fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 4)
                    Text("30天 \(manager.formatTokenCount(summaryTokens)) · \(manager.formatBillingCost(summaryCost))")
                        .font(.system(size: fs(9.5), weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.68))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }

                GeometryReader { chartGeo in
                    HStack(alignment: .bottom, spacing: max(2, 2.5 * scale)) {
                        ForEach(Array(slice.enumerated()), id: \.element.id) { idx, bucket in
                            let metric = bucket.tokens > 0 ? Double(bucket.tokens) : bucket.costUSD * 100_000
                            let ratio = metric > 0 ? max(0.08, min(1.0, metric / maxVal)) : 0.04
                            let isHov = hoveredBucketId == bucket.id
                            let isLast = idx == slice.count - 1
                            let barColor: Color = isHov
                                ? .white
                                : (isLast
                                    ? Color(red: 0.45, green: 0.74, blue: 1.0)
                                    : (metric > 0 ? Color(red: 0.56, green: 0.44, blue: 0.94).opacity(0.78) : Color.white.opacity(0.09)))

                            RoundedRectangle(cornerRadius: round(2 * scale), style: .continuous)
                                .fill(barColor)
                                .frame(maxWidth: .infinity)
                                .frame(height: max(3, (chartH - 4) * CGFloat(ratio)))
                                .scaleEffect(y: isHov ? 1.08 : 1.0, anchor: .bottom)
                                .animation(.spring(response: 0.20, dampingFraction: 0.76), value: isHov)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let loc):
                            guard chartGeo.size.width > 0, !slice.isEmpty else { return }
                            let rawIdx = Int(floor((loc.x / chartGeo.size.width) * CGFloat(slice.count)))
                            let clamped = max(0, min(slice.count - 1, rawIdx))
                            let targetId = slice[clamped].id
                            if hoveredBucketId != targetId {
                                hoveredBucketId = targetId
                            }
                        case .ended:
                            hoveredBucketId = nil
                        }
                    }
                }
                .frame(height: chartH)

                // A single permanent readout keeps the chart and pointer coordinates stable.
                let shortDate = hoveredBucket.map { String($0.date.suffix(5)) } ?? "今日"
                let tokens = hoveredBucket?.tokens ?? provToday?.tokens ?? 0
                let cost = hoveredBucket?.costUSD ?? provToday?.costUSD ?? 0
                HStack(spacing: round(8 * scale)) {
                    VStack(alignment: .leading, spacing: 1.5) {
                        Text(shortDate)
                            .font(.system(size: fs(8.5), weight: .medium, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.white.opacity(0.55))
                        HStack(spacing: round(4 * scale)) {
                            Circle().fill(brand).frame(width: round(5 * scale), height: round(5 * scale))
                            Text("\(manager.formatTokenCount(tokens)) tokens")
                                .font(.system(size: fs(10), weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(.white)
                        }
                    }
                    Spacer(minLength: 4)
                    Text(manager.formatBillingCost(cost))
                        .font(.system(size: fs(10.5), weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(Color.cyan)
                }
                .padding(.horizontal, round(8 * scale))
                .lineLimit(1)
                .frame(height: round(34 * scale))
                .background(
                    RoundedRectangle(cornerRadius: round(7 * scale), style: .continuous)
                        .fill(Color(red: 0.10, green: 0.10, blue: 0.12).opacity(0.96))
                        .overlay(
                            RoundedRectangle(cornerRadius: round(7 * scale), style: .continuous)
                                .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.7)
                        )
                )
                .allowsHitTesting(false)
            }
            .padding(.horizontal, round(9 * scale))
            .padding(.vertical, round(8 * scale))
            .background(
                RoundedRectangle(cornerRadius: round(10 * scale), style: .continuous)
                    .fill(Color.white.opacity(0.045))
            )
        } else {
            HStack(spacing: round(6 * scale)) {
                Text("Tokens")
                    .font(.system(size: fs(10), weight: .semibold))
                    .foregroundStyle(.white.opacity(0.55))
                Spacer()
                Text("该平台暂无本地 Token 日志")
                    .font(.system(size: fs(9.5)))
                    .foregroundStyle(.white.opacity(0.42))
            }
            .padding(.horizontal, round(9 * scale))
            .padding(.vertical, round(8 * scale))
            .background(
                RoundedRectangle(cornerRadius: round(10 * scale), style: .continuous)
                    .fill(Color.white.opacity(0.04))
            )
        }
    }

    private var footerIconsBar: some View {
        HStack {
            Button(action: onOpenSettings) {
                Image(systemName: "gearshape")
                    .font(.system(size: fs(11), weight: .medium))
                    .foregroundStyle(.white.opacity(0.50))
                    .frame(width: round(24 * scale), height: round(20 * scale))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("AI 额度与贴边 HUD 设置")

            Spacer()

            Button(action: onOpenInbox) {
                HStack(spacing: round(4 * scale)) {
                    Image(systemName: "tray.full")
                        .font(.system(size: fs(10), weight: .medium))
                    if inbox.unreadCount > 0 {
                        Text("\(inbox.unreadCount)")
                            .font(.system(size: fs(9), weight: .bold, design: .rounded))
                            .foregroundStyle(.black)
                            .padding(.horizontal, round(4.5 * scale))
                            .padding(.vertical, 0.5)
                            .background(Capsule().fill(Color.cyan))
                    }
                }
                .foregroundStyle(inbox.unreadCount > 0 ? .white.opacity(0.88) : .white.opacity(0.46))
                .frame(height: round(20 * scale))
                .padding(.horizontal, round(5 * scale))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("查看近期完成任务（\(inbox.records.count) 条）")

            Spacer()

            Button(action: onOpenStatistics) {
                Image(systemName: "chart.bar.fill")
                    .font(.system(size: fs(11), weight: .medium))
                    .foregroundStyle(.white.opacity(0.65))
                    .frame(width: round(24 * scale), height: round(20 * scale))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("打开完整 AI 用量与账单统计大窗")
        }
    }
}

// MARK: - L3 Agent Completion Toast with "Focus App" & "View Later"

private struct EdgeHudAgentReplyPill: View {
    let activity: LiveActivityItem
    let enableShadow: Bool
    var scale: CGFloat = 1.0
    let onFocusApp: () -> Void
    let onViewLater: () -> Void
    let onOpenInbox: () -> Void

    @ObservedObject private var inbox = AgentCompletionInbox.shared

    private func fs(_ base: CGFloat) -> CGFloat { (base * scale * 2).rounded() / 2 }

    var body: some View {
        let isError = activity.status == .error
        let accent: Color = isError ? Color(red: 0.94, green: 0.27, blue: 0.27) : Color(red: 0.18, green: 0.80, blue: 0.44)

        VStack(alignment: .leading, spacing: round(7 * scale)) {
            HStack(spacing: round(6 * scale)) {
                Image(systemName: isError ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                    .font(.system(size: fs(11), weight: .semibold))
                    .foregroundStyle(accent)
                Text(activity.title)
                    .font(.system(size: fs(11), weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                Text("刚刚")
                    .font(.system(size: fs(9.5)))
                    .foregroundStyle(.white.opacity(0.45))
            }

            HStack(spacing: round(7 * scale)) {
                Button(action: onFocusApp) {
                    Text("切回应用")
                        .font(.system(size: fs(10), weight: .semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, round(9 * scale))
                        .frame(height: round(23 * scale))
                        .background(Capsule().fill(accent))
                }
                .buttonStyle(.plain)

                Button(action: onViewLater) {
                    Text("稍后查看")
                        .font(.system(size: fs(10), weight: .medium))
                        .foregroundStyle(.white.opacity(0.82))
                        .padding(.horizontal, round(9 * scale))
                        .frame(height: round(23 * scale))
                        .background(Capsule().fill(Color.white.opacity(0.11)))
                }
                .buttonStyle(.plain)

                Spacer(minLength: 0)

                if inbox.unreadCount > 1 {
                    Button(action: onOpenInbox) {
                        Text("近期 \(inbox.unreadCount)")
                            .font(.system(size: fs(9.5), weight: .semibold))
                            .foregroundStyle(Color.cyan)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, round(11 * scale))
        .padding(.vertical, round(9 * scale))
        .frame(width: round(288 * scale))
        .background(
            RoundedRectangle(cornerRadius: round(12 * scale), style: .continuous)
                .fill(Color(red: 0.06, green: 0.06, blue: 0.07).opacity(0.97))
                .overlay(
                    RoundedRectangle(cornerRadius: round(12 * scale), style: .continuous)
                        .strokeBorder(accent.opacity(0.32), lineWidth: 0.85)
                )
        )
        .shadow(
            color: enableShadow ? Color.black.opacity(0.24) : .clear,
            radius: enableShadow ? 4 : 0,
            y: enableShadow ? 1 : 0
        )
    }
}

// MARK: - L3 Recent Completed Agent Tasks Inbox Card

private struct EdgeHudAgentInboxCard: View {
    let enableShadow: Bool
    var scale: CGFloat = 1.0
    let onFocusRecord: (AgentCompletionRecord) -> Void
    let onClose: () -> Void

    @ObservedObject private var inbox = AgentCompletionInbox.shared

    private func fs(_ base: CGFloat) -> CGFloat { (base * scale * 2).rounded() / 2 }

    var body: some View {
        let cardR = round(16 * scale)
        VStack(alignment: .leading, spacing: round(8 * scale)) {
            HStack(spacing: round(6 * scale)) {
                Text("近期完成")
                    .font(.system(size: fs(12), weight: .bold))
                    .foregroundStyle(.white)
                if inbox.unreadCount > 0 {
                    Text("\(inbox.unreadCount)")
                        .font(.system(size: fs(9.5), weight: .bold, design: .rounded))
                        .foregroundStyle(.black)
                        .padding(.horizontal, round(5.5 * scale))
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.cyan))
                }
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: fs(9), weight: .bold))
                        .foregroundStyle(.white.opacity(0.52))
                        .frame(width: round(20 * scale), height: round(20 * scale))
                        .background(Circle().fill(Color.white.opacity(0.07)))
                }
                .buttonStyle(.plain)
            }

            if inbox.records.isEmpty {
                Text("近 24 小时暂无已完成的 Agent 任务")
                    .font(.system(size: fs(10.5)))
                    .foregroundStyle(.white.opacity(0.48))
                    .frame(maxWidth: .infinity, minHeight: round(44 * scale), alignment: .center)
            } else {
                ScrollView(.vertical) {
                    VStack(spacing: round(5 * scale)) {
                        ForEach(inbox.records) { rec in
                            HStack(spacing: round(7 * scale)) {
                                Circle()
                                    .fill(rec.isError ? Color.red : (rec.isUnread ? Color.cyan : Color.white.opacity(0.22)))
                                    .frame(width: round(5.5 * scale), height: round(5.5 * scale))
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 4) {
                                        Text(rec.agentLabel)
                                            .font(.system(size: fs(10.5), weight: .semibold))
                                            .foregroundStyle(.white.opacity(rec.isUnread ? 0.96 : 0.72))
                                        Spacer(minLength: 4)
                                        Text(relativeTimeString(from: rec.completedAt))
                                            .font(.system(size: fs(9)))
                                            .foregroundStyle(.white.opacity(0.45))
                                    }
                                    Text(rec.summary)
                                        .font(.system(size: fs(10)))
                                        .foregroundStyle(rec.isError ? Color(red: 0.98, green: 0.55, blue: 0.55) : .white.opacity(0.68))
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                }
                                Button {
                                    inbox.remove(rec.id)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: fs(8), weight: .bold))
                                        .foregroundStyle(.white.opacity(0.38))
                                        .frame(width: round(16 * scale), height: round(16 * scale))
                                }
                                .buttonStyle(.plain)
                                .help("删除此条记录")
                            }
                            .padding(.horizontal, round(8 * scale))
                            .padding(.vertical, round(6 * scale))
                            .background(
                                RoundedRectangle(cornerRadius: round(8 * scale), style: .continuous)
                                    .fill(Color.white.opacity(rec.isUnread ? 0.08 : 0.04))
                            )
                            .contentShape(Rectangle())
                            .onTapGesture {
                                onFocusRecord(rec)
                            }
                        }
                    }
                }
                .scrollIndicators(.never)
                .frame(maxHeight: round(230 * scale))
            }

            HStack {
                Button("全部已读") {
                    inbox.markAllRead()
                }
                .buttonStyle(.plain)
                .font(.system(size: fs(10), weight: .medium))
                .foregroundStyle(inbox.unreadCount > 0 ? Color.cyan : .white.opacity(0.35))
                .disabled(inbox.unreadCount == 0)

                Spacer()

                Button("清空") {
                    inbox.clearAll()
                }
                .buttonStyle(.plain)
                .font(.system(size: fs(10), weight: .medium))
                .foregroundStyle(inbox.records.isEmpty ? .white.opacity(0.35) : .white.opacity(0.68))
                .disabled(inbox.records.isEmpty)
            }
        }
        .padding(round(12 * scale))
        .frame(width: round(296 * scale))
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: cardR, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .environment(\.colorScheme, .dark)
                RoundedRectangle(cornerRadius: cardR, style: .continuous)
                    .fill(Color(red: 0.05, green: 0.06, blue: 0.08).opacity(0.86))
            }
            .overlay(
                RoundedRectangle(cornerRadius: cardR, style: .continuous)
                    .strokeBorder(IslandStyle.liquidGlassBorder(topLeadingOpacity: 0.34, midOpacity: 0.06, bottomTrailingOpacity: 0.16), lineWidth: 0.95)
            )
        )
        .shadow(
            color: enableShadow ? Color.black.opacity(0.24) : .clear,
            radius: enableShadow ? 4.5 : 0,
            y: enableShadow ? 1 : 0
        )
    }

    private func relativeTimeString(from date: Date) -> String {
        let secs = max(0, Int(Date().timeIntervalSince(date)))
        if secs < 45 { return "刚刚" }
        if secs < 3600 { return "\(secs / 60) 分钟前" }
        return "\(secs / 3600) 小时前"
    }
}

// MARK: - L3 Agent Approval / Reply Detail Card (1:1 agent-hud-open)

private struct EdgeHudAgentActionCard: View {
    let activity: LiveActivityItem
    let enableShadow: Bool
    let isPopoverVisible: Bool
    var scale: CGFloat = 1.0
    let onAction: (LiveActivityAction) -> Void
    let onViewUsage: () -> Void
    let onClose: () -> Void

    private func fs(_ base: CGFloat) -> CGFloat { (base * scale * 2).rounded() / 2 }

    var body: some View {
        let isWaiting = activity.status == .waiting
        let accent: Color = isWaiting
            ? Color(red: 0.96, green: 0.62, blue: 0.04)
            : (activity.status == .error ? Color(red: 0.94, green: 0.27, blue: 0.27) : Color(red: 0.18, green: 0.80, blue: 0.44))
        let cardR = round(16 * scale)

        VStack(alignment: .leading, spacing: round(9 * scale)) {
            HStack(spacing: round(6 * scale)) {
                Circle().fill(accent).frame(width: round(6.5 * scale), height: round(6.5 * scale))
                Text(isWaiting ? "等待审批" : (activity.status == .success ? "新回复" : "运行中"))
                    .font(.system(size: fs(11), weight: .bold))
                    .foregroundStyle(isWaiting ? accent : .white)
                Spacer()
                if activity.status == .running, let started = activity.startedAt {
                    if isPopoverVisible {
                        TimelineView(.periodic(from: .now, by: 1.0)) { tl in
                            Text(formatLiveElapsed(since: started, at: tl.date))
                                .font(.system(size: fs(10), weight: .semibold, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.65))
                        }
                    } else {
                        Text(formatLiveElapsed(since: started, at: Date()))
                            .font(.system(size: fs(10), weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.65))
                    }
                }
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: fs(9), weight: .bold))
                        .foregroundStyle(.white.opacity(0.52))
                        .frame(width: round(20 * scale), height: round(20 * scale))
                        .background(Circle().fill(Color.white.opacity(0.07)))
                }
                .buttonStyle(.plain)
            }

            // Code/Summary box
            VStack(alignment: .leading, spacing: 4) {
                Text(activity.title)
                    .font(.system(size: fs(11.5), weight: .semibold))
                    .foregroundStyle(.white.opacity(0.95))
                    .lineLimit(2)
                if !activity.compactText.isEmpty && !activity.title.contains(activity.compactText) {
                    Text(activity.compactText)
                        .font(.system(size: fs(10), design: .monospaced))
                        .foregroundStyle(.white.opacity(0.68))
                        .lineLimit(2)
                }
            }
            .padding(round(9 * scale))
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: round(9 * scale), style: .continuous)
                    .fill(Color.white.opacity(0.05))
                    .overlay(
                        RoundedRectangle(cornerRadius: round(9 * scale), style: .continuous)
                            .strokeBorder(isWaiting ? accent.opacity(0.35) : Color.white.opacity(0.08), lineWidth: 0.8)
                    )
            )

            // Bottom action row
            HStack(spacing: round(8 * scale)) {
                if !activity.actions.isEmpty {
                    ForEach(activity.actions.prefix(2)) { act in
                        let isDeny = act.label.contains("拒绝") || act.label.lowercased().contains("deny")
                        let isAllow = act.label.contains("允许") || act.label.lowercased().contains("allow")
                        Button {
                            onAction(act)
                        } label: {
                            Text(act.label)
                                .font(.system(size: fs(10.5), weight: .semibold))
                                .foregroundStyle(isDeny ? Color(red: 0.98, green: 0.45, blue: 0.45) : (isAllow ? .black : .white))
                                .padding(.horizontal, round(10 * scale))
                                .frame(height: round(26 * scale))
                                .background(
                                    RoundedRectangle(cornerRadius: round(7 * scale), style: .continuous)
                                        .fill(isAllow ? Color(red: 0.24, green: 0.84, blue: 0.46) : (isDeny ? Color.red.opacity(0.18) : Color.white.opacity(0.12)))
                                )
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer(minLength: 0)
                } else {
                    Button(action: onViewUsage) {
                        HStack(spacing: 4) {
                            Image(systemName: "chart.bar")
                                .font(.system(size: fs(9.5)))
                            Text("查看用量")
                                .font(.system(size: fs(10), weight: .medium))
                        }
                        .foregroundStyle(.white.opacity(0.75))
                        .padding(.horizontal, round(8 * scale))
                        .frame(height: round(24 * scale))
                        .background(RoundedRectangle(cornerRadius: round(6 * scale)).fill(Color.white.opacity(0.07)))
                    }
                    .buttonStyle(.plain)
                    Spacer()
                }
            }
        }
        .padding(round(12 * scale))
        .frame(width: round(292 * scale))
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: cardR, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .environment(\.colorScheme, .dark)
                RoundedRectangle(cornerRadius: cardR, style: .continuous)
                    .fill(Color(red: 0.05, green: 0.06, blue: 0.08).opacity(0.86))
            }
            .overlay(
                RoundedRectangle(cornerRadius: cardR, style: .continuous)
                    .strokeBorder(
                        isWaiting
                            ? AnyShapeStyle(accent.opacity(0.50))
                            : AnyShapeStyle(IslandStyle.liquidGlassBorder(topLeadingOpacity: 0.34, midOpacity: 0.06, bottomTrailingOpacity: 0.16)),
                        lineWidth: 0.95
                    )
            )
        )
        .shadow(
            color: enableShadow ? Color.black.opacity(0.26) : .clear,
            radius: enableShadow ? 4.5 : 0,
            y: enableShadow ? 1 : 0
        )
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
    @State private var scrolledQuotaId: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            topControlsBar

            if let summary = manager.billingSummary {
                summaryContent(summary)
            } else {
                loadingState
            }
        }
        .padding(18)
        .frame(width: 690, height: 500)
        .background(Color(red: 0.04, green: 0.04, blue: 0.05))
    }

    private var loadingState: some View {
        VStack(spacing: 8) {
            ProgressView().controlSize(.regular)
            Text("正在扫描本机历史用量与账单…")
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.65))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var topControlsBar: some View {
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
                            .foregroundStyle(sel ? Color.black : Color.white.opacity(0.75))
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
                    .foregroundStyle(Color.white.opacity(0.9))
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
                .foregroundStyle(Color.black)
                .padding(.horizontal, 11)
                .frame(height: 26)
                .background(Capsule().fill(Color.cyan))
            }
            .buttonStyle(.plain)
            .disabled(manager.isRefreshingBilling)
        }
        .padding(.top, 10)
    }

    private func summaryContent(_ summary: AiBillingSummary) -> some View {
        let totals = summary.totals(for: manager.billingPeriod)
        let activeDays = summary.daily30.filter { $0.tokens > 0 || $0.costUSD > 0 }.count
        let avgDaily = activeDays > 0 ? (summary.last30Days.costUSD / Double(activeDays)) : 0
        let maxDaily = max(0.01, summary.daily30.map(\.costUSD).max() ?? 0.01)

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                kpiCard(title: "\(manager.billingPeriod.title)估算花费", value: manager.formatBillingCost(totals.costUSD), tint: .white)
                kpiCard(title: "\(manager.billingPeriod.title) Token 总量", value: manager.formatTokenCount(totals.tokens), tint: .cyan)
                kpiCard(title: "近 30 日活跃天数", value: "\(activeDays) 天", tint: Color(red: 0.18, green: 0.80, blue: 0.44))
                kpiCard(title: "活跃日均估算", value: manager.formatBillingCost(avgDaily), tint: .orange)
            }

            heatmapAndBarsCard(daily: summary.daily30, maxDaily: maxDaily)

            HStack(alignment: .top, spacing: 10) {
                providerBreakdownCard(totals: totals)
                liveQuotasCard
            }
        }
    }

    private func heatmapAndBarsCard(daily: [AiBillingDailyBucket], maxDaily: Double) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("近 30 日用量热力图与每日趋势")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.9))
                Spacer()
                if let hb = hoveredBucket {
                    Text("\(hb.date) · \(manager.formatBillingCost(hb.costUSD)) · \(manager.formatTokenCount(hb.tokens)) tokens")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Color.cyan)
                } else {
                    Text("悬停任意方块或柱条查看单日明细")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Color.white.opacity(0.45))
                }
            }

            heatmapStrip(daily: daily, maxDaily: maxDaily)
            dailyBarsStrip(daily: daily, maxDaily: maxDaily)
        }
        .padding(12)
        .background(cardSurface)
    }

    private func heatmapStrip(daily: [AiBillingDailyBucket], maxDaily: Double) -> some View {
        HStack(spacing: 4) {
            ForEach(daily) { bucket in
                let intensity = bucket.costUSD > 0 ? max(0.18, min(1.0, bucket.costUSD / maxDaily)) : 0.0
                let isHov = hoveredBucket?.id == bucket.id
                let fillCol: Color = intensity > 0 ? Color.cyan.opacity(intensity) : Color.white.opacity(0.07)
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(fillCol)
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
    }

    private func dailyBarsStrip(daily: [AiBillingDailyBucket], maxDaily: Double) -> some View {
        let lastIndex = daily.count - 1
        return HStack(alignment: .bottom, spacing: 4) {
            ForEach(Array(daily.enumerated()), id: \.element.id) { idx, bucket in
                let ratio = bucket.costUSD > 0 ? max(0.06, min(1.0, bucket.costUSD / maxDaily)) : 0.03
                let isHov = hoveredBucket?.id == bucket.id
                let barColor: Color = isHov
                    ? Color.white
                    : (idx == lastIndex ? Color.cyan : (bucket.costUSD > 0 ? Color.cyan.opacity(0.58) : Color.white.opacity(0.08)))
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(barColor)
                    .frame(maxWidth: .infinity)
                    .frame(height: max(4, 92.0 * CGFloat(ratio)))
                    .preciseHover { over in
                        hoveredBucket = over ? bucket : (hoveredBucket?.id == bucket.id ? nil : hoveredBucket)
                    }
            }
        }
        .frame(height: 96, alignment: .bottom)
    }

    private func providerBreakdownCard(totals: AiBillingPeriodTotals) -> some View {
        let maxProv = max(0.001, totals.byProvider.first?.costUSD ?? 1.0)
        return VStack(alignment: .leading, spacing: 8) {
            Text("按厂商消费分布（\(manager.billingPeriod.title)）")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.88))

            if totals.byProvider.isEmpty {
                Text("该周期暂无本地扫描记录")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.white.opacity(0.45))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else {
                ForEach(totals.byProvider.prefix(5)) { item in
                    providerBreakdownRow(item: item, totalCost: totals.costUSD, maxProv: maxProv)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(cardSurface)
    }

    private func providerBreakdownRow(item: AiBillingProviderItem, totalCost: Double, maxProv: Double) -> some View {
        let p = item.provider
        let color = p?.brandColor ?? Color.cyan
        let share = totalCost > 0 ? Int(round(item.costUSD / totalCost * 100)) : 0
        let frac = CGFloat(min(1.0, max(0.0, item.costUSD / maxProv)))

        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                if let p { AiProviderIconView(provider: p, size: 12) }
                Text(p?.displayName ?? item.providerId)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.9))
                Spacer()
                Text("\(share)% · \(manager.formatTokenCount(item.tokens)) · \(manager.formatBillingCost(item.costUSD))")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.75))
            }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.08))
                    Capsule().fill(color).frame(width: max(4, g.size.width * frac))
                }
            }
            .frame(height: 5)
        }
    }

    private var liveQuotasCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("当前实时额度总览")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.88))

            ScrollView(.vertical) {
                VStack(spacing: 6) {
                    ForEach(manager.visibleSnapshots) { item in
                        liveQuotaRow(item)
                            .id(item.id)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollIndicators(.never)
            .scrollPosition(id: $scrolledQuotaId)
            .onChange(of: scrolledQuotaId) { _, newId in
                if let newId {
                    NotchInteractionCoordinator.shared.rememberScrollItem(newId, forPage: "aiUsageQuotas")
                }
            }
            .onAppear {
                if scrolledQuotaId == nil,
                   let saved = NotchInteractionCoordinator.shared.rememberedScrollItem(forPage: "aiUsageQuotas"),
                   manager.visibleSnapshots.contains(where: { $0.id == saved }) {
                    scrolledQuotaId = saved
                }
            }
        }
        .padding(12)
        .frame(width: 245, alignment: .topLeading)
        .frame(maxHeight: .infinity)
        .background(cardSurface)
    }

    private func liveQuotaRow(_ item: AiQuotaSnapshotItem) -> some View {
        let c = AiQuotaHealthHelper.healthColor(for: item)
        return HStack(spacing: 6) {
            if let p = item.provider { AiProviderIconView(provider: p, size: 12) }
            Text(item.cardTitle)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.9))
                .lineLimit(1)
            Spacer()
            Text(item.formattedCenterText(showRemaining: showRemaining))
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(c)
            if let sec = item.secondary {
                let secVal = Int(round(showRemaining ? sec.remainingPercent : sec.usedPercent))
                Text("周 \(secVal)%")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.55))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(0.04)))
    }

    private var cardSurface: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(Color.white.opacity(0.05))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.8)
            )
    }

    private func kpiCard(title: String, value: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.55))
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
        .background(cardSurface)
    }
}
