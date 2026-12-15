//
//  HoverButton.swift
//  boringNotch
//
//  Created by Kraigo on 04.09.2024.
//

import AppKit
import SwiftUI

/// AppKit-backed hover tracker that uses `NSTrackingArea(.inVisibleRect)` so hover hit-testing
/// inside horizontal `ScrollView`s and non-activating panels never drifts on macOS 15/26.
private struct PreciseHoverBridge: NSViewRepresentable {
    let onHoverChanged: (Bool) -> Void

    func makeNSView(context: Context) -> PreciseHoverNSView {
        let view = PreciseHoverNSView()
        view.onHoverChanged = onHoverChanged
        return view
    }

    func updateNSView(_ nsView: PreciseHoverNSView, context: Context) {
        nsView.onHoverChanged = onHoverChanged
        nsView.reconcileHoverState()
    }

    final class PreciseHoverNSView: NSView {
        var onHoverChanged: ((Bool) -> Void)?
        private var trackingArea: NSTrackingArea?
        private var isCurrentlyHovered = false

        override func hitTest(_ point: NSPoint) -> NSView? {
            nil
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let existing = trackingArea {
                removeTrackingArea(existing)
            }
            let area = NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingArea = area
            reconcileHoverState()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                setHovered(false)
            } else {
                reconcileHoverState()
            }
        }

        override func mouseEntered(with event: NSEvent) {
            setHovered(true)
        }

        override func mouseExited(with event: NSEvent) {
            setHovered(false)
        }

        func reconcileHoverState() {
            guard let window = self.window, window.isVisible, !visibleRect.isEmpty else {
                setHovered(false)
                return
            }
            let windowPt = window.mouseLocationOutsideOfEventStream
            let localPt = convert(windowPt, from: nil)
            setHovered(visibleRect.contains(localPt))
        }

        private func setHovered(_ hovering: Bool) {
            guard hovering != isCurrentlyHovered else { return }
            isCurrentlyHovered = hovering
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.onHoverChanged?(self.isCurrentlyHovered)
            }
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
                .fill(isActive ? Color.white.opacity(0.20) : (isHovered ? Color.white.opacity(0.14) : Color.black))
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
