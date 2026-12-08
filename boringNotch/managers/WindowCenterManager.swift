//
//  WindowCenterManager.swift
//  boringNotch
//
//  Interactive "Click Any Window to Center" tool for macOS:
//  - Displays a lightweight transparent highlight overlay across all screens.
//  - Hovering any visible app window highlights its exact frame + app badge.
//  - Left-click centers the window on its current screen's visible work area (avoiding Menu Bar & Dock).
//  - Shift + Left-click resizes the window to a comfortable 75% x 78% and centers it.
//  - Right-click or Esc cancels cleanly.
//

import AppKit
import ApplicationServices
import SwiftUI

struct CenterableWindowTarget: Equatable {
    let windowNumber: Int
    let ownerPID: pid_t
    let ownerName: String
    let windowTitle: String
    /// Quartz top-left global coordinate frame
    let cgBounds: CGRect
}

@MainActor
final class WindowCenterManager: ObservableObject {
    static let shared = WindowCenterManager()

    @Published private(set) var isSelecting: Bool = false

    private var overlayWindows: [WindowCenterOverlayWindow] = []
    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?
    private var toastWindow: NSWindow?
    private var toastHideTask: Task<Void, Never>?

    private init() {}

    func startWindowSelection() {
        if isSelecting {
            cancelSelection()
            return
        }

        guard AXIsProcessTrusted() else {
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
            showFloatingToast("请先授予「辅助功能」权限后再使用点选窗口居中")
            return
        }

        isSelecting = true
        NSCursor.crosshair.push()

        let screens = NSScreen.screens
        var created: [WindowCenterOverlayWindow] = []
        for (idx, screen) in screens.enumerated() {
            let win = WindowCenterOverlayWindow(
                screen: screen,
                showHintBanner: idx == 0 || screen == NSScreen.main,
                onPick: { [weak self] target, resizeToComfort in
                    self?.handlePicked(target: target, resizeToComfort: resizeToComfort)
                },
                onCancel: { [weak self] in
                    self?.cancelSelection()
                }
            )
            win.orderFrontRegardless()
            created.append(win)
        }
        overlayWindows = created
        if let mainOverlay = created.first(where: { $0.screen == NSScreen.main }) ?? created.first {
            NSApp.activate(ignoringOtherApps: true)
            mainOverlay.makeKeyAndOrderFront(nil)
        }

        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .rightMouseDown]) { [weak self] event in
            if event.type == .rightMouseDown || (event.type == .keyDown && event.keyCode == 53) {
                self?.cancelSelection()
                return nil
            }
            return event
        }
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            if event.keyCode == 53 {
                Task { @MainActor in
                    self?.cancelSelection()
                }
            }
        }
    }

    func cancelSelection() {
        guard isSelecting else { return }
        isSelecting = false
        NSCursor.pop()

        if let m = localKeyMonitor {
            NSEvent.removeMonitor(m)
            localKeyMonitor = nil
        }
        if let m = globalKeyMonitor {
            NSEvent.removeMonitor(m)
            globalKeyMonitor = nil
        }
        for win in overlayWindows {
            win.orderOut(nil)
            win.close()
        }
        overlayWindows.removeAll()
    }

    private func handlePicked(target: CenterableWindowTarget?, resizeToComfort: Bool) {
        cancelSelection()
        guard let target else {
            showFloatingToast("未选中可移动的应用窗口")
            return
        }
        let ok = centerWindow(target: target, resizeToComfort: resizeToComfort)
        if ok {
            let label = target.ownerName.isEmpty ? "窗口" : target.ownerName
            showFloatingToast(resizeToComfort ? "已调整大小并居中：\(label)" : "已居中：\(label)")
        } else {
            showFloatingToast("无法移动「\(target.ownerName)」，请检查辅助功能权限或窗口是否处于全屏")
        }
    }

    // MARK: - Quartz <-> AppKit Coordinate Conversion

    static var primaryScreenHeight: CGFloat {
        NSScreen.screens.first?.frame.height ?? NSScreen.main?.frame.height ?? 1080
    }

    static func cocoaPointToCG(_ pt: NSPoint) -> CGPoint {
        CGPoint(x: pt.x, y: primaryScreenHeight - pt.y)
    }

    static func cgRectToCocoa(_ rect: CGRect) -> NSRect {
        let h = primaryScreenHeight
        return NSRect(x: rect.origin.x, y: h - rect.origin.y - rect.height, width: rect.width, height: rect.height)
    }

    static func cocoaRectToCG(_ rect: NSRect) -> CGRect {
        let h = primaryScreenHeight
        return CGRect(x: rect.origin.x, y: h - rect.origin.y - rect.height, width: rect.width, height: rect.height)
    }

    // MARK: - Window Hit-Testing

    static func hitTestWindow(atCocoaPoint pt: NSPoint) -> CenterableWindowTarget? {
        let cgPt = cocoaPointToCG(pt)
        let myPID = ProcessInfo.processInfo.processIdentifier
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }

        let ignoredOwners: Set<String> = ["Window Server", "Dock", "Control Center", "Notification Center", "SystemUIServer"]

        for dict in list {
            guard let layer = dict[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            guard let pid = dict[kCGWindowOwnerPID as String] as? pid_t, pid != myPID else { continue }
            let owner = (dict[kCGWindowOwnerName as String] as? String) ?? ""
            if ignoredOwners.contains(owner) { continue }
            if let alpha = dict[kCGWindowAlpha as String] as? Double, alpha <= 0.05 { continue }

            guard let boundsDict = dict[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width >= 60, bounds.height >= 40 else {
                continue
            }

            if bounds.contains(cgPt) {
                let num = (dict[kCGWindowNumber as String] as? Int) ?? 0
                let title = (dict[kCGWindowName as String] as? String) ?? ""
                return CenterableWindowTarget(
                    windowNumber: num,
                    ownerPID: pid,
                    ownerName: owner,
                    windowTitle: title,
                    cgBounds: bounds
                )
            }
        }
        return nil
    }

    // MARK: - AXUIElement Centering

    private func centerWindow(target: CenterableWindowTarget, resizeToComfort: Bool) -> Bool {
        let appElem = AXUIElementCreateApplication(target.ownerPID)
        var axWindowsRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(appElem, kAXWindowsAttribute as CFString, &axWindowsRef)

        var chosenWindow: AXUIElement?
        if err == .success, let axWindows = axWindowsRef as? [AXUIElement], !axWindows.isEmpty {
            var bestScore = Double.greatestFiniteMagnitude
            for win in axWindows {
                guard let frame = axWindowFrame(win) else { continue }
                let dx = abs(frame.origin.x - target.cgBounds.origin.x)
                let dy = abs(frame.origin.y - target.cgBounds.origin.y)
                let dw = abs(frame.width - target.cgBounds.width)
                let dh = abs(frame.height - target.cgBounds.height)
                let score = Double(dx + dy + dw + dh)
                if score < bestScore {
                    bestScore = score
                    chosenWindow = win
                }
            }
            if chosenWindow == nil {
                chosenWindow = axWindows.first
            }
        }

        if chosenWindow == nil {
            var focusedRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(appElem, kAXFocusedWindowAttribute as CFString, &focusedRef) == .success,
               let focusedRef {
                chosenWindow = (focusedRef as! AXUIElement)
            }
        }

        guard let axWindow = chosenWindow else { return false }

        // If the window is in native macOS FullScreen, exit fullscreen first? Skip moving fullscreen spaces.
        var fsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(axWindow, "AXFullScreen" as CFString, &fsRef) == .success,
           let isFS = fsRef as? Bool, isFS {
            return false
        }

        let currentFrame = axWindowFrame(axWindow) ?? target.cgBounds
        let centerCocoa = Self.cgRectToCocoa(currentFrame)
        let centerPt = NSPoint(x: centerCocoa.midX, y: centerCocoa.midY)
        let targetScreen = NSScreen.screens.first(where: { $0.frame.contains(centerPt) }) ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen = targetScreen else { return false }

        let visibleCG = Self.cocoaRectToCG(screen.visibleFrame)
        var finalWidth = currentFrame.width
        var finalHeight = currentFrame.height

        if resizeToComfort {
            finalWidth = round(min(visibleCG.width - 32, max(760, visibleCG.width * 0.75)))
            finalHeight = round(min(visibleCG.height - 32, max(540, visibleCG.height * 0.78)))
            var newSize = CGSize(width: finalWidth, height: finalHeight)
            if let sizeVal = AXValueCreate(.cgSize, &newSize) {
                _ = AXUIElementSetAttributeValue(axWindow, kAXSizeAttribute as CFString, sizeVal)
            }
            if let applied = axWindowFrame(axWindow) {
                finalWidth = applied.width
                finalHeight = applied.height
            }
        } else if finalWidth > visibleCG.width || finalHeight > visibleCG.height {
            finalWidth = min(finalWidth, visibleCG.width - 24)
            finalHeight = min(finalHeight, visibleCG.height - 24)
            var clampedSize = CGSize(width: finalWidth, height: finalHeight)
            if let sizeVal = AXValueCreate(.cgSize, &clampedSize) {
                _ = AXUIElementSetAttributeValue(axWindow, kAXSizeAttribute as CFString, sizeVal)
            }
            if let applied = axWindowFrame(axWindow) {
                finalWidth = applied.width
                finalHeight = applied.height
            }
        }

        let targetX = round(visibleCG.minX + (visibleCG.width - finalWidth) / 2.0)
        let targetY = round(visibleCG.minY + (visibleCG.height - finalHeight) / 2.0)
        var newPos = CGPoint(x: targetX, y: targetY)
        guard let posVal = AXValueCreate(.cgPoint, &newPos) else { return false }

        let setRes = AXUIElementSetAttributeValue(axWindow, kAXPositionAttribute as CFString, posVal)
        AXUIElementPerformAction(axWindow, kAXRaiseAction as CFString)
        NSRunningApplication(processIdentifier: target.ownerPID)?.activate(options: [])
        return setRes == .success
    }

    private func axWindowFrame(_ win: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(win, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(win, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRef, let sizeRef else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(posRef as! AXValue, .cgPoint, &pt),
              AXValueGetValue(sizeRef as! AXValue, .cgSize, &sz) else {
            return nil
        }
        return CGRect(origin: pt, size: sz)
    }

    // MARK: - Subtle Floating Confirmation Toast

    private func showFloatingToast(_ message: String) {
        toastHideTask?.cancel()
        toastWindow?.orderOut(nil)
        toastWindow = nil

        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let toastView = HStack(spacing: 6) {
            Image(systemName: "rectangle.center.inset.filled")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.cyan)
            Text(message)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.white)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(
            Capsule()
                .fill(Color.black.opacity(0.84))
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.8))
        )
        .shadow(color: .black.opacity(0.35), radius: 12, y: 4)

        let host = NSHostingView(rootView: toastView)
        let fitting = host.fittingSize
        let w = max(160, fitting.width + 8)
        let h = max(34, fitting.height + 6)
        let rect = NSRect(
            x: screen.visibleFrame.midX - w / 2,
            y: screen.visibleFrame.maxY - h - 22,
            width: w,
            height: h
        )
        let panel = NSPanel(
            contentRect: rect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.hasShadow = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentView = host
        panel.orderFrontRegardless()
        toastWindow = panel

        toastHideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.8))
            guard !Task.isCancelled else { return }
            self?.toastWindow?.orderOut(nil)
            self?.toastWindow = nil
        }
    }
}

// MARK: - Overlay Panel & Highlight Canvas

private final class WindowCenterOverlayWindow: NSPanel {
    private let overlayCanvas: WindowCenterOverlayView

    init(
        screen: NSScreen,
        showHintBanner: Bool,
        onPick: @escaping (CenterableWindowTarget?, Bool) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.overlayCanvas = WindowCenterOverlayView(
            frame: NSRect(origin: .zero, size: screen.frame.size),
            screenFrame: screen.frame,
            showHintBanner: showHintBanner,
            onPick: onPick,
            onCancel: onCancel
        )
        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) - 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        acceptsMouseMovedEvents = true
        contentView = overlayCanvas
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class WindowCenterOverlayView: NSView {
    private let screenFrame: NSRect
    private let showHintBanner: Bool
    private let onPick: (CenterableWindowTarget?, Bool) -> Void
    private let onCancel: () -> Void
    private var hoveredTarget: CenterableWindowTarget?
    private var trackingArea: NSTrackingArea?

    init(
        frame: NSRect,
        screenFrame: NSRect,
        showHintBanner: Bool,
        onPick: @escaping (CenterableWindowTarget?, Bool) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.screenFrame = screenFrame
        self.showHintBanner = showHintBanner
        self.onPick = onPick
        self.onCancel = onCancel
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = NSEvent.mouseLocation
        let hit = WindowCenterManager.hitTestWindow(atCocoaPoint: pt)
        if hit != hoveredTarget {
            hoveredTarget = hit
            needsDisplay = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        if hoveredTarget != nil {
            hoveredTarget = nil
            needsDisplay = true
        }
    }

    override func mouseDown(with event: NSEvent) {
        let pt = NSEvent.mouseLocation
        let hit = WindowCenterManager.hitTestWindow(atCocoaPoint: pt) ?? hoveredTarget
        let shift = event.modifierFlags.contains(.shift)
        onPick(hit, shift)
    }

    override func rightMouseDown(with event: NSEvent) {
        onCancel()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onCancel()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        // Subtle dim scrim so highlighted target window pops clearly
        NSColor.black.withAlphaComponent(0.14).setFill()
        bounds.fill()

        if let target = hoveredTarget {
            let cocoaGlobal = WindowCenterManager.cgRectToCocoa(target.cgBounds)
            let localRect = NSRect(
                x: cocoaGlobal.origin.x - screenFrame.origin.x,
                y: cocoaGlobal.origin.y - screenFrame.origin.y,
                width: cocoaGlobal.width,
                height: cocoaGlobal.height
            )
            if localRect.intersects(bounds) {
                let path = NSBezierPath(roundedRect: localRect.insetBy(dx: 1.5, dy: 1.5), xRadius: 11, yRadius: 11)
                NSColor.systemCyan.withAlphaComponent(0.18).setFill()
                path.fill()

                NSColor.systemCyan.withAlphaComponent(0.95).setStroke()
                path.lineWidth = 3.0
                path.stroke()

                // Target app badge at top-left of highlighted window
                let labelText = target.ownerName.isEmpty ? "点击居中此窗口" : "点击居中 · \(target.ownerName)"
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 12.5, weight: .semibold),
                    .foregroundColor: NSColor.white
                ]
                let textSize = (labelText as NSString).size(withAttributes: attrs)
                let badgeW = textSize.width + 20
                let badgeH: CGFloat = 26
                let badgeX = max(12, min(bounds.width - badgeW - 12, localRect.minX + 10))
                let badgeY = max(12, min(bounds.height - badgeH - 12, localRect.maxY - badgeH - 10))
                let badgeRect = NSRect(x: badgeX, y: badgeY, width: badgeW, height: badgeH)

                let badgePath = NSBezierPath(roundedRect: badgeRect, xRadius: 13, yRadius: 13)
                NSColor.black.withAlphaComponent(0.82).setFill()
                badgePath.fill()
                NSColor.systemCyan.withAlphaComponent(0.75).setStroke()
                badgePath.lineWidth = 1.0
                badgePath.stroke()

                let textPt = NSPoint(x: badgeRect.minX + 10, y: badgeRect.minY + (badgeH - textSize.height) / 2)
                (labelText as NSString).draw(at: textPt, withAttributes: attrs)
            }
        }

        if showHintBanner {
            let hint = "移动鼠标选择窗口 · 左键居中 · Shift+左键 居中并适配 75% · Esc / 右键 取消"
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 13, weight: .medium),
                .foregroundColor: NSColor.white
            ]
            let sz = (hint as NSString).size(withAttributes: attrs)
            let pillW = sz.width + 30
            let pillH: CGFloat = 34
            let pillRect = NSRect(
                x: (bounds.width - pillW) / 2,
                y: bounds.height - pillH - 44,
                width: pillW,
                height: pillH
            )
            let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: 17, yRadius: 17)
            NSColor.black.withAlphaComponent(0.82).setFill()
            pillPath.fill()
            NSColor.white.withAlphaComponent(0.22).setStroke()
            pillPath.lineWidth = 1.0
            pillPath.stroke()

            let textPt = NSPoint(x: pillRect.minX + 15, y: pillRect.minY + (pillH - sz.height) / 2)
            (hint as NSString).draw(at: textPt, withAttributes: attrs)
        }
    }
}
