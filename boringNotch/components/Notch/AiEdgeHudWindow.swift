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


// MARK: - Dual-Panel Edge HUD Controller

@MainActor
final class AiEdgeHudController: NSObject {
    static let shared = AiEdgeHudController()

    let state = AiEdgeHudState()
    var railPanel: AiEdgeHudPanel?
    var popoverPanel: AiEdgeHudPanel?
    var observers: Set<AnyCancellable> = []
    var pointerMoveMonitor: Any?
    var localPointerMonitor: Any?
    var outsideClickMonitor: Any?
    var escKeyMonitor: Any?
    var collapseGraceTask: Task<Void, Never>?
    var hoverIntentTask: Task<Void, Never>?
    var autoAgentDismissTask: Task<Void, Never>?
    var alertedAgentIds = Set<String>()
    var railExpandedAt: Date = .distantPast
    var isStarted: Bool = false
    var railOcclusionObserver: NSObjectProtocol?
    var popoverOcclusionObserver: NSObjectProtocol?
    var spaceChangeObserver: NSObjectProtocol?
    var lastRelayoutItemCount: Int = -1
    var dragGrabOffset: NSPoint = .zero
    var dragGrabSide: AiEdgeHudDockSide? = nil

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

    @objc func handleScreenParamsChanged() {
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

    var shouldBeActive: Bool {
        Defaults[.aiQuotaEnabled] && Defaults[.aiEdgeHudEnabled]
    }

    func targetScreen() -> NSScreen? {
        let uuid = BoringViewCoordinator.shared.selectedScreenUUID
        if !uuid.isEmpty, let matched = NSScreen.screen(withUUID: uuid) {
            return matched
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    func isTargetScreenFullscreen() -> Bool {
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

    func makePanel(level: NSWindow.Level) -> AiEdgeHudPanel {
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
    func installContent<Content: View>(_ content: Content, in panel: AiEdgeHudPanel) {
        let container = NSView(frame: NSRect(origin: .zero, size: panel.contentLayoutRect.size))
        panel.contentView = container
        let host = NSHostingView(rootView: content)
        host.sizingOptions = []
        host.safeAreaRegions = []
        host.frame = container.bounds
        host.autoresizingMask = [.width, .height]
        container.addSubview(host)
    }

    func ensurePanelsCreated() {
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

    func applySharingType() {
        let mode: NSWindow.SharingType = Defaults[.hideFromScreenRecording] ? .none : .readOnly
        railPanel?.sharingType = mode
        popoverPanel?.sharingType = mode
    }
}
