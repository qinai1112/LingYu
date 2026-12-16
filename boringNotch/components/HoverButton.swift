//
//  HoverButton.swift
//  boringNotch
//
//  Created by Kraigo on 04.09.2024.
//

import AppKit
import SwiftUI

/// Window-accurate pointer reconciler so non-activating panels never miss `mouseExited`
/// or leave stale hover highlights behind on macOS 15/26, with zero idle overhead.
@MainActor
final class PreciseHoverCoordinator {
    static let shared = PreciseHoverCoordinator()

    private final class WeakBox {
        weak var view: PreciseHoverNSView?
        init(_ view: PreciseHoverNSView) { self.view = view }
    }

    private var boxes: [ObjectIdentifier: WeakBox] = [:]
    private var localMonitor: Any?
    private var globalMonitor: Any?
    private var lastReconcileTime: TimeInterval = 0

    private init() {}

    func register(_ view: PreciseHoverNSView) {
        boxes[ObjectIdentifier(view)] = WeakBox(view)
        ensureLocalMonitorIfNeeded()
    }

    func unregister(_ view: PreciseHoverNSView) {
        boxes.removeValue(forKey: ObjectIdentifier(view))
        pruneAndSyncMonitors()
    }

    func notifyHoverStateChanged() {
        pruneAndSyncMonitors()
    }

    func reconcileAll(throttled: Bool = false) {
        if throttled {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastReconcileTime < 0.012 { return } // ~80Hz cap
            lastReconcileTime = now
        }
        let screenPt = NSEvent.mouseLocation
        var deadKeys: [ObjectIdentifier] = []
        var anyHovered = false

        for (key, box) in boxes {
            guard let view = box.view else {
                deadKeys.append(key)
                continue
            }
            if view.reconcile(screenPoint: screenPt) {
                anyHovered = true
            }
        }
        for key in deadKeys {
            boxes.removeValue(forKey: key)
        }
        syncGlobalMonitor(active: anyHovered)
        if boxes.isEmpty {
            removeLocalMonitor()
        }
    }

    private func pruneAndSyncMonitors() {
        var anyHovered = false
        var deadKeys: [ObjectIdentifier] = []
        for (key, box) in boxes {
            guard let view = box.view else {
                deadKeys.append(key)
                continue
            }
            if view.isCurrentlyHovered {
                anyHovered = true
            }
        }
        for key in deadKeys {
            boxes.removeValue(forKey: key)
        }
        if boxes.isEmpty {
            removeLocalMonitor()
            syncGlobalMonitor(active: false)
        } else {
            ensureLocalMonitorIfNeeded()
            syncGlobalMonitor(active: anyHovered)
        }
    }

    private func ensureLocalMonitorIfNeeded() {
        guard localMonitor == nil else { return }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .scrollWheel, .mouseExited]) { [weak self] event in
            if event.type == .scrollWheel {
                DispatchQueue.main.async {
                    self?.reconcileAll(throttled: false)
                }
            } else {
                self?.reconcileAll(throttled: true)
            }
            return event
        }
    }

    private func removeLocalMonitor() {
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
    }

    private func syncGlobalMonitor(active: Bool) {
        if active {
            guard globalMonitor == nil else { return }
            globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .scrollWheel]) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.reconcileAll(throttled: true)
                }
            }
        } else if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
            self.globalMonitor = nil
        }
    }
}

final class PreciseHoverNSView: NSView {
    var onHoverChanged: ((Bool) -> Void)?
    private var trackingArea: NSTrackingArea?
    private(set) var isCurrentlyHovered = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        clipsToBounds = true
    }

    deinit {
        let viewId = ObjectIdentifier(self)
        Task { @MainActor in
            PreciseHoverCoordinator.shared.reconcileAll(throttled: false)
            _ = viewId
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
        DispatchQueue.main.async { [weak self] in
            self?.reconcileHoverState()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            setHovered(false)
            Task { @MainActor [weak self] in
                guard let self else { return }
                PreciseHoverCoordinator.shared.unregister(self)
            }
        } else {
            Task { @MainActor [weak self] in
                guard let self else { return }
                PreciseHoverCoordinator.shared.register(self)
                self.reconcileHoverState()
            }
        }
    }

    override func mouseEntered(with event: NSEvent) {
        Task { @MainActor in
            PreciseHoverCoordinator.shared.reconcileAll(throttled: false)
        }
    }

    override func mouseMoved(with event: NSEvent) {
        Task { @MainActor in
            PreciseHoverCoordinator.shared.reconcileAll(throttled: true)
        }
    }

    override func mouseExited(with event: NSEvent) {
        setHovered(false)
        Task { @MainActor in
            PreciseHoverCoordinator.shared.reconcileAll(throttled: false)
        }
    }

    func reconcileHoverState() {
        _ = reconcile(screenPoint: NSEvent.mouseLocation)
    }

    @discardableResult
    func reconcile(screenPoint: NSPoint) -> Bool {
        guard let window = self.window,
              window.isVisible,
              !isHiddenOrHasHiddenAncestor,
              !bounds.isEmpty,
              window.frame.contains(screenPoint) else {
            setHovered(false)
            return false
        }
        // On macOS 14–26 where NSView.clipsToBounds defaults to false, `visibleRect` can expand
        // to the full window rect. Always intersect with `bounds` (and any enclosing clip view).
        let activeRect = bounds.intersection(visibleRect)
        guard !activeRect.isEmpty else {
            setHovered(false)
            return false
        }
        let windowPt = window.convertPoint(fromScreen: screenPoint)
        let localPt = convert(windowPt, from: nil)
        let inside = activeRect.contains(localPt)
        setHovered(inside)
        return inside
    }

    private func setHovered(_ hovering: Bool) {
        guard hovering != isCurrentlyHovered else { return }
        isCurrentlyHovered = hovering
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.onHoverChanged?(self.isCurrentlyHovered)
            PreciseHoverCoordinator.shared.notifyHoverStateChanged()
        }
    }
}

/// AppKit-backed hover tracker that uses `NSTrackingArea(.inVisibleRect)` + window-level
/// pointer reconciliation so hover hit-testing inside horizontal `ScrollView`s and non-activating
/// panels never drifts or gets stuck on macOS 15/26.
private struct PreciseHoverBridge: NSViewRepresentable {
    let onHoverChanged: (Bool) -> Void

    func makeNSView(context: Context) -> PreciseHoverNSView {
        let view = PreciseHoverNSView()
        view.onHoverChanged = onHoverChanged
        return view
    }

    func updateNSView(_ nsView: PreciseHoverNSView, context: Context) {
        nsView.onHoverChanged = onHoverChanged
        DispatchQueue.main.async {
            nsView.reconcileHoverState()
        }
    }
}

extension View {
    func preciseHover(_ action: @escaping (Bool) -> Void) -> some View {
        background(PreciseHoverBridge(onHoverChanged: action))
    }
}

/// Tactile Apple-style press scale + subtle hover lift for notch pills & icon buttons.
struct NotchTactileButtonStyle: ButtonStyle {
    var pressedScale: CGFloat = 0.95

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? pressedScale : 1.0)
            .brightness(configuration.isPressed ? -0.05 : 0)
            .animation(.spring(response: 0.18, dampingFraction: 0.72), value: configuration.isPressed)
    }
}

/// Unified 26x26 circular header icon button with smooth hover fill & press bounce.
struct NotchHeaderCircleButton<Content: View>: View {
    var isActive: Bool = false
    var action: () -> Void
    @ViewBuilder var content: () -> Content
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Circle()
                .fill(isActive ? IslandStyle.selected : (isHovered ? Color.white.opacity(0.10) : Color.clear))
                .frame(width: 26, height: 26)
                .overlay {
                    content()
                }
                .contentShape(Circle())
        }
        .buttonStyle(NotchTactileButtonStyle(pressedScale: 0.92))
        .preciseHover { hovering in
            withAnimation(.easeOut(duration: 0.14)) {
                isHovered = hovering
            }
        }
    }
}

struct HoverButton: View {
    var icon: String
    var iconColor: Color = .primary
    var scale: Image.Scale = .medium
    var action: () -> Void
    var contentTransition: ContentTransition = .symbolEffect

    @State private var isHovering = false

    var body: some View {
        let size = CGFloat(scale == .large ? 40 : 30)

        Button(action: action) {
            Rectangle()
                .fill(.clear)
                .contentShape(Rectangle())
                .frame(width: size, height: size)
                .overlay {
                    Capsule()
                        .fill(isHovering ? Color.white.opacity(0.15) : .clear)
                        .frame(width: size, height: size)
                        .overlay {
                            Image(systemName: icon)
                                .foregroundColor(iconColor)
                                .contentTransition(contentTransition)
                                .font(scale == .large ? .largeTitle : .body)
                        }
                }
        }
        .buttonStyle(NotchTactileButtonStyle(pressedScale: 0.90))
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.16)) {
                isHovering = hovering
            }
        }
    }
}
