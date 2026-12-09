//
//  InputSourceHudWindow.swift
//  boringNotch
//
//  Lightweight 0.55s non-activating, click-through mini pill HUD next to the active text caret or mouse cursor.
//

import AppKit
import SwiftUI

private final class InputSourceHudPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class InputSourceHudState: ObservableObject {
    @Published var language: InputTargetLanguage = .english
    @Published var isVisible: Bool = false
    @Published var pulseToken: Int = 0
}

private struct InputSourceHudPillView: View {
    @ObservedObject var state: InputSourceHudState

    private var accentColor: Color {
        state.language == .chinese
            ? Color(red: 0.98, green: 0.62, blue: 0.16)
            : Color(red: 0.25, green: 0.76, blue: 0.98)
    }

    var body: some View {
        ZStack {
            Capsule(style: .continuous)
                .fill(Color(red: 0.07, green: 0.08, blue: 0.11).opacity(0.92))
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(accentColor.opacity(0.62), lineWidth: 1.0)
                )
                .shadow(color: Color.black.opacity(0.45), radius: 5, x: 0, y: 2)

            HStack(spacing: 4) {
                Circle()
                    .fill(accentColor)
                    .frame(width: 5, height: 5)
                Text(state.language.shortBadge)
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .foregroundStyle(Color.white)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
        }
        .frame(width: 44, height: 22)
        .scaleEffect(state.isVisible ? 1.0 : 0.86)
        .opacity(state.isVisible ? 1.0 : 0.0)
        .animation(.spring(response: 0.18, dampingFraction: 0.82), value: state.isVisible)
        .frame(width: 58, height: 34) // extra padding for shadow clipping prevention
        .allowsHitTesting(false)
    }
}

@MainActor
final class InputSourceHudController {
    static let shared = InputSourceHudController()

    private let state = InputSourceHudState()
    private var panel: InputSourceHudPanel?
    private var hideTask: Task<Void, Never>?

    private let panelWidth: CGFloat = 58
    private let panelHeight: CGFloat = 34

    private init() {}

    func show(language: InputTargetLanguage, caretCGRect: CGRect?) {
        ensurePanel()
        guard let panel else { return }

        hideTask?.cancel()
        hideTask = nil

        state.language = language
        state.pulseToken &+= 1

        let origin = computeOrigin(caretCGRect: caretCGRect)
        panel.setFrame(NSRect(x: origin.x, y: origin.y, width: panelWidth, height: panelHeight), display: false)
        panel.orderFrontRegardless()

        state.isVisible = true

        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(550))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self?.state.isVisible = false
            }
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                if self?.state.isVisible == false {
                    self?.panel?.orderOut(nil)
                }
            }
        }
    }

    func hideImmediately() {
        hideTask?.cancel()
        hideTask = nil
        state.isVisible = false
        panel?.orderOut(nil)
    }

    private func ensurePanel() {
        if panel != nil { return }
        let p = InputSourceHudPanel(
            contentRect: NSRect(x: 0, y: 0, width: panelWidth, height: panelHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        p.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 3)
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        p.sharingType = .none
        p.contentView = NSHostingView(rootView: InputSourceHudPillView(state: state))
        panel = p
    }

    private func computeOrigin(caretCGRect: CGRect?) -> NSPoint {
        var targetPoint: NSPoint

        if let cgRect = caretCGRect {
            // CoreGraphics uses top-left origin anchored on primary display (origin == 0,0 in AppKit).
            let primaryHeight = NSScreen.screens.first(where: { abs($0.frame.origin.x) < 1 && abs($0.frame.origin.y) < 1 })?.frame.height
                ?? NSScreen.main?.frame.height
                ?? 1080
            let appKitTopY = primaryHeight - cgRect.origin.y
            let centerX = cgRect.midX
            targetPoint = NSPoint(x: centerX - panelWidth / 2.0, y: appKitTopY + 4.0)
        } else {
            let mouse = NSEvent.mouseLocation
            targetPoint = NSPoint(x: mouse.x + 12.0, y: mouse.y + 10.0)
        }

        // Clamp comfortably inside the target screen's visible frame
        let probe = NSPoint(x: targetPoint.x + panelWidth / 2.0, y: targetPoint.y + panelHeight / 2.0)
        let screen = NSScreen.screens.first(where: { $0.frame.contains(probe) }) ?? NSScreen.main ?? NSScreen.screens.first
        if let vis = screen?.visibleFrame {
            let minX = vis.minX + 6
            let maxX = vis.maxX - panelWidth - 6
            let minY = vis.minY + 6
            let maxY = vis.maxY - panelHeight - 6
            targetPoint.x = min(max(targetPoint.x, minX), max(minX, maxX))
            targetPoint.y = min(max(targetPoint.y, minY), max(minY, maxY))
        }
        return targetPoint
    }
}
