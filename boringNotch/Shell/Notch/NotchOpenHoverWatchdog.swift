import AppKit
import Combine
import SwiftUI

/// Active ONLY while the notch is open (0% CPU when closed). Compensates for macOS 15/26
/// non-activating panels dropping SwiftUI `.onHover(false)` after fast pointer exits, drags, or menus,
/// and forwards scroll / context-menu / Esc events to NotchInteractionCoordinator.
@MainActor
final class NotchOpenHoverWatchdog: ObservableObject {
    nonisolated(unsafe) private var globalMoveMonitor: Any?
    nonisolated(unsafe) private var localMoveMonitor: Any?
    nonisolated(unsafe) private var globalClickMonitor: Any?
    nonisolated(unsafe) private var localScrollAndKeyMonitor: Any?
    nonisolated(unsafe) private var menuBeginObserver: NSObjectProtocol?
    nonisolated(unsafe) private var menuEndObserver: NSObjectProtocol?
    private var lastMoveCheckTime: TimeInterval = 0

    func start(
        onPointerCheck: @escaping () -> Void,
        onOutsideClick: @escaping () -> Void,
        onEscapeClose: @escaping () -> Bool
    ) {
        stop()

        globalMoveMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseUp]) { [weak self] event in
            self?.handleMoveOrUp(event: event, onPointerCheck: onPointerCheck)
        }
        localMoveMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseUp, .leftMouseDragged]) { [weak self] event in
            if event.type == .leftMouseDragged {
                if let responder = NSApp.keyWindow?.firstResponder, responder is NSTextView {
                    Task { @MainActor in
                        NotchInteractionCoordinator.shared.setLock(.textSelection, active: true)
                    }
                }
                return event
            }
            if event.type == .leftMouseUp {
                Task { @MainActor in
                    NotchInteractionCoordinator.shared.setLock(.textSelection, active: false)
                }
            }
            self?.handleMoveOrUp(event: event, onPointerCheck: onPointerCheck)
            return event
        }
        localScrollAndKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .keyDown]) { event in
            if event.type == .scrollWheel {
                Task { @MainActor in
                    NotchInteractionCoordinator.shared.handleScrollEvent(event)
                }
                return event
            }
            if event.type == .keyDown && event.keyCode == 53 {
                if MainActor.assumeIsolated({ onEscapeClose() }) {
                    return nil
                }
            }
            return event
        }
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { _ in
            Task { @MainActor in
                onOutsideClick()
            }
        }
        menuBeginObserver = NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                NotchInteractionCoordinator.shared.setLock(.contextMenu, active: true)
            }
        }
        menuEndObserver = NotificationCenter.default.addObserver(
            forName: NSMenu.didEndTrackingNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                NotchInteractionCoordinator.shared.setLock(.contextMenu, active: false)
                try? await Task.sleep(for: .milliseconds(60))
                onPointerCheck()
            }
        }
    }

    private func handleMoveOrUp(event: NSEvent, onPointerCheck: @escaping () -> Void) {
        if event.type == .mouseMoved {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastMoveCheckTime < 0.05 { return }
            lastMoveCheckTime = now
        }
        Task { @MainActor in
            onPointerCheck()
        }
    }

    func stop() {
        if let m = globalMoveMonitor {
            NSEvent.removeMonitor(m)
            globalMoveMonitor = nil
        }
        if let m = localMoveMonitor {
            NSEvent.removeMonitor(m)
            localMoveMonitor = nil
        }
        if let m = localScrollAndKeyMonitor {
            NSEvent.removeMonitor(m)
            localScrollAndKeyMonitor = nil
        }
        if let m = globalClickMonitor {
            NSEvent.removeMonitor(m)
            globalClickMonitor = nil
        }
        if let obs = menuBeginObserver {
            NotificationCenter.default.removeObserver(obs)
            menuBeginObserver = nil
        }
        if let obs = menuEndObserver {
            NotificationCenter.default.removeObserver(obs)
            menuEndObserver = nil
        }
    }

    deinit {
        if let m = globalMoveMonitor { NSEvent.removeMonitor(m) }
        if let m = localMoveMonitor { NSEvent.removeMonitor(m) }
        if let m = localScrollAndKeyMonitor { NSEvent.removeMonitor(m) }
        if let m = globalClickMonitor { NSEvent.removeMonitor(m) }
        if let obs = menuBeginObserver { NotificationCenter.default.removeObserver(obs) }
        if let obs = menuEndObserver { NotificationCenter.default.removeObserver(obs) }
    }
}

/// Event-driven collapsed-notch lyrics scheduler: wakes strictly at exact lyric timestamps

struct NotchFloatingHintPill: View {
    let text: String

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "sparkles")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.75))
            Text(text)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.88))
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background {
            Capsule()
                .fill(.ultraThinMaterial)
                .environment(\.colorScheme, .dark)
                .overlay(Capsule().fill(Color.black.opacity(0.62)))
        }
        .overlay(
            Capsule()
                .stroke(Color.white.opacity(0.16), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.38), radius: 4, x: 0, y: 1)
        .padding(.bottom, 5)
        .allowsHitTesting(false)
    }
}
