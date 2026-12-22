import AppKit
import AVFoundation
import Combine
import CoreGraphics
import CoreMedia
import Defaults
import Foundation
import IOKit.pwr_mgt
import QuartzCore
import ScreenCaptureKit
import SwiftUI

// MARK: - Interactive Region Selection Overlay

@MainActor
final class RegionSelectionOverlayController {
    private var panel: KeyableOverlayPanel?
    private let screen: NSScreen
    private let completion: (CGRect?) -> Void
    private var finished = false

    init(screen: NSScreen, completion: @escaping (CGRect?) -> Void) {
        self.screen = screen
        self.completion = completion
    }

    func show() {
        let p = KeyableOverlayPanel(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.level = .screenSaver
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.ignoresMouseEvents = false

        let canvas = RegionSelectionCanvasView(
            frame: NSRect(origin: .zero, size: screen.frame.size),
            backingScale: screen.backingScaleFactor,
            onConfirm: { [weak self] rect in
                self?.finish(rect: rect)
            },
            onCancel: { [weak self] in
                self?.finish(rect: nil)
            }
        )
        p.contentView = canvas
        panel = p
        p.makeKeyAndOrderFront(nil)
        p.makeFirstResponder(canvas)
        NSApp.activate(ignoringOtherApps: true)
    }

    func dismiss() {
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
    }

    private func finish(rect: CGRect?) {
        guard !finished else { return }
        finished = true
        dismiss()
        completion(rect)
    }
}

final class KeyableOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class RegionSelectionCanvasView: NSView {
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    private let backingScale: CGFloat
    private let onConfirm: (CGRect) -> Void
    private let onCancel: () -> Void

    private var dragOrigin: CGPoint?
    private var selectionRect: CGRect = .zero
    private var isDraggingMove: Bool = false
    private var moveAnchorOffset: CGPoint = .zero
    private var confirmButtonRect: CGRect = .zero
    private var cancelButtonRect: CGRect = .zero

    init(
        frame: NSRect,
        backingScale: CGFloat,
        onConfirm: @escaping (CGRect) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.backingScale = backingScale
        self.onConfirm = onConfirm
        self.onCancel = onCancel
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Esc
            onCancel()
        } else if (event.keyCode == 36 || event.keyCode == 76) && selectionRect.width >= 32 && selectionRect.height >= 32 {
            onConfirm(selectionRect)
        }
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if selectionRect.width >= 32 && selectionRect.height >= 32 {
            if confirmButtonRect.contains(p) {
                onConfirm(selectionRect)
                return
            }
            if cancelButtonRect.contains(p) {
                onCancel()
                return
            }
            if selectionRect.contains(p) {
                isDraggingMove = true
                moveAnchorOffset = CGPoint(x: p.x - selectionRect.origin.x, y: p.y - selectionRect.origin.y)
                return
            }
        }
        isDraggingMove = false
        dragOrigin = p
        selectionRect = CGRect(origin: p, size: .zero)
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if isDraggingMove {
            let nx = max(0, min(bounds.width - selectionRect.width, p.x - moveAnchorOffset.x))
            let ny = max(0, min(bounds.height - selectionRect.height, p.y - moveAnchorOffset.y))
            selectionRect.origin = CGPoint(x: nx, y: ny)
            needsDisplay = true
            return
        }
        guard let origin = dragOrigin else { return }
        let x = min(origin.x, p.x)
        let y = min(origin.y, p.y)
        let w = abs(p.x - origin.x)
        let h = abs(p.y - origin.y)
        selectionRect = CGRect(x: x, y: y, width: w, height: h).intersection(bounds)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        dragOrigin = nil
        isDraggingMove = false
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        // Dim overlay with clear cutout for selection
        ctx.saveGState()
        let fullPath = CGMutablePath()
        fullPath.addRect(bounds)
        if selectionRect.width >= 4 && selectionRect.height >= 4 {
            fullPath.addRect(selectionRect)
            ctx.addPath(fullPath)
            ctx.setFillColor(NSColor.black.withAlphaComponent(0.45).cgColor)
            ctx.fillPath(using: .evenOdd)
        } else {
            ctx.setFillColor(NSColor.black.withAlphaComponent(0.38).cgColor)
            ctx.fill(bounds)
        }
        ctx.restoreGState()

        if selectionRect.width < 16 || selectionRect.height < 16 {
            drawCenterHint("拖拽框选录制区域 · 按 Esc 取消")
            confirmButtonRect = .zero
            cancelButtonRect = .zero
            return
        }

        // Selection frame border + corner handles
        let borderPath = NSBezierPath(rect: selectionRect)
        borderPath.lineWidth = 2
        NSColor.systemRed.withAlphaComponent(0.95).setStroke()
        borderPath.stroke()

        let handles: [CGPoint] = [
            CGPoint(x: selectionRect.minX, y: selectionRect.minY),
            CGPoint(x: selectionRect.maxX, y: selectionRect.minY),
            CGPoint(x: selectionRect.minX, y: selectionRect.maxY),
            CGPoint(x: selectionRect.maxX, y: selectionRect.maxY)
        ]
        NSColor.white.setFill()
        for pt in handles {
            NSBezierPath(ovalIn: CGRect(x: pt.x - 4, y: pt.y - 4, width: 8, height: 8)).fill()
        }

        // Dimensions badge above selection
        let pxW = Int(round(selectionRect.width * backingScale))
        let pxH = Int(round(selectionRect.height * backingScale))
        let dimText = "\(pxW) × \(pxH) px"
        drawPill(text: dimText, at: CGPoint(x: selectionRect.minX, y: max(12, selectionRect.minY - 30)), bg: NSColor.black.withAlphaComponent(0.8))

        // Action bar below selection
        let barY = min(bounds.height - 46, selectionRect.maxY + 10)
        let barX = max(12, min(bounds.width - 208, selectionRect.maxX - 196))
        cancelButtonRect = CGRect(x: barX, y: barY, width: 76, height: 30)
        confirmButtonRect = CGRect(x: barX + 84, y: barY, width: 112, height: 30)

        drawButton(rect: cancelButtonRect, title: "取消", bg: NSColor.black.withAlphaComponent(0.82), fg: .white)
        drawButton(rect: confirmButtonRect, title: "● 开始录制", bg: NSColor.systemRed, fg: .white)
    }

    private func drawCenterHint(_ text: String) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        let pillRect = CGRect(
            x: bounds.midX - size.width / 2 - 18,
            y: bounds.midY - size.height / 2 - 10,
            width: size.width + 36,
            height: size.height + 20
        )
        NSColor.black.withAlphaComponent(0.75).setFill()
        NSBezierPath(roundedRect: pillRect, xRadius: pillRect.height / 2, yRadius: pillRect.height / 2).fill()
        (text as NSString).draw(at: CGPoint(x: pillRect.minX + 18, y: pillRect.minY + 10), withAttributes: attrs)
    }

    private func drawPill(text: String, at origin: CGPoint, bg: NSColor) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        let rect = CGRect(x: origin.x, y: origin.y, width: size.width + 16, height: 22)
        bg.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
        (text as NSString).draw(at: CGPoint(x: rect.minX + 8, y: rect.minY + 3.5), withAttributes: attrs)
    }

    private func drawButton(rect: CGRect, title: String, bg: NSColor, fg: NSColor) {
        bg.setFill()
        let path = NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2)
        path.fill()
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .semibold),
            .foregroundColor: fg
        ]
        let size = (title as NSString).size(withAttributes: attrs)
        (title as NSString).draw(
            at: CGPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2),
            withAttributes: attrs
        )
    }
}

// MARK: - Interactive Window Picker Overlay

@MainActor
final class WindowSelectionOverlayController {
    private var panels: [KeyableOverlayPanel] = []
    private let windows: [SCWindow]
    private let completion: (SCWindow?) -> Void
    private var finished = false

    init(windows: [SCWindow], completion: @escaping (SCWindow?) -> Void) {
        self.windows = windows
        self.completion = completion
    }

    func show() {
        let primaryHeight = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? NSScreen.main?.frame.height ?? 1440

        for screen in NSScreen.screens {
            let p = KeyableOverlayPanel(
                contentRect: screen.frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.level = .screenSaver
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

            let view = WindowSelectionCanvasView(
                frame: NSRect(origin: .zero, size: screen.frame.size),
                screenFrameAppKit: screen.frame,
                primaryScreenHeight: primaryHeight,
                windows: windows,
                onSelect: { [weak self] win in self?.finish(win) },
                onCancel: { [weak self] in self?.finish(nil) }
            )
            p.contentView = view
            panels.append(p)
            p.makeKeyAndOrderFront(nil)
            p.makeFirstResponder(view)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    func dismiss() {
        for p in panels {
            p.orderOut(nil)
            p.close()
        }
        panels.removeAll()
    }

    private func finish(_ window: SCWindow?) {
        guard !finished else { return }
        finished = true
        dismiss()
        completion(window)
    }
}

final class WindowSelectionCanvasView: NSView {
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    private let screenFrameAppKit: CGRect
    private let primaryScreenHeight: CGFloat
    private let windows: [SCWindow]
    private let onSelect: (SCWindow) -> Void
    private let onCancel: () -> Void
    private var hoveredWindow: SCWindow?
    private var trackingAreaRef: NSTrackingArea?

    init(
        frame: NSRect,
        screenFrameAppKit: CGRect,
        primaryScreenHeight: CGFloat,
        windows: [SCWindow],
        onSelect: @escaping (SCWindow) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.screenFrameAppKit = screenFrameAppKit
        self.primaryScreenHeight = primaryScreenHeight
        self.windows = windows
        self.onSelect = onSelect
        self.onCancel = onCancel
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onCancel() }
    }

    override func mouseMoved(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let globalQuartz = localToQuartzGlobal(local)
        hoveredWindow = windows.first { $0.frame.contains(globalQuartz) }
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let globalQuartz = localToQuartzGlobal(local)
        if let target = windows.first(where: { $0.frame.contains(globalQuartz) }) {
            onSelect(target)
        } else {
            onCancel()
        }
    }

    private func localToQuartzGlobal(_ localFlipped: CGPoint) -> CGPoint {
        let appKitX = screenFrameAppKit.origin.x + localFlipped.x
        let appKitY = screenFrameAppKit.maxY - localFlipped.y
        return CGPoint(x: appKitX, y: primaryScreenHeight - appKitY)
    }

    private func quartzRectToLocal(_ qRect: CGRect) -> CGRect {
        let appKitY = primaryScreenHeight - (qRect.origin.y + qRect.height)
        let localX = qRect.origin.x - screenFrameAppKit.origin.x
        let localY = screenFrameAppKit.maxY - (appKitY + qRect.height)
        return CGRect(x: localX, y: localY, width: qRect.width, height: qRect.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.26).setFill()
        bounds.fill()

        if let win = hoveredWindow {
            let rect = quartzRectToLocal(win.frame).intersection(bounds)
            if rect.width > 10 && rect.height > 10 {
                NSColor.systemCyan.withAlphaComponent(0.16).setFill()
                let path = NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10)
                path.fill()
                path.lineWidth = 3
                NSColor.systemCyan.withAlphaComponent(0.95).setStroke()
                path.stroke()

                let appName = win.owningApplication?.applicationName ?? "应用窗口"
                let title = (win.title?.isEmpty == false) ? "\(appName) · \(win.title!)" : appName
                let label = "单击录制：\(title)（Esc 取消）"
                drawBanner(label, centeredIn: rect)
            }
        } else {
            drawBanner("移动鼠标悬停到目标窗口并单击录制 · 按 Esc 取消", centeredIn: bounds)
        }
    }

    private func drawBanner(_ text: String, centeredIn rect: CGRect) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13.5, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let clampedText = text.count > 48 ? String(text.prefix(48)) + "…" : text
        let size = (clampedText as NSString).size(withAttributes: attrs)
        let pill = CGRect(
            x: max(16, min(bounds.width - size.width - 48, rect.midX - size.width / 2 - 16)),
            y: max(16, min(bounds.height - 50, rect.midY - size.height / 2 - 9)),
            width: size.width + 32,
            height: size.height + 18
        )
        NSColor.black.withAlphaComponent(0.82).setFill()
        NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2).fill()
        (clampedText as NSString).draw(at: CGPoint(x: pill.minX + 16, y: pill.minY + 9), withAttributes: attrs)
    }
}

// MARK: - Click Highlight Ripple Overlay (Zero Idle Cost)

@MainActor
final class ClickHighlightOverlayController {
    private var panel: NSPanel?
    private var canvas: ClickRippleCanvasView?
    private var mouseMonitor: Any?
    private let screen: NSScreen

    var windowID: CGWindowID? {
        guard let num = panel?.windowNumber, num > 0 else { return nil }
        return CGWindowID(num)
    }

    init(screen: NSScreen) {
        self.screen = screen
    }

    func show() {
        let p = NSPanel(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.level = .screenSaver
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let view = ClickRippleCanvasView(frame: NSRect(origin: .zero, size: screen.frame.size))
        view.wantsLayer = true
        p.contentView = view
        p.orderFrontRegardless()
        panel = p
        canvas = view

        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let globalPt = NSEvent.mouseLocation
                guard self.screen.frame.contains(globalPt) else { return }
                let localPt = CGPoint(
                    x: globalPt.x - self.screen.frame.origin.x,
                    y: globalPt.y - self.screen.frame.origin.y
                )
                let color: NSColor = (event.type == .rightMouseDown) ? .systemOrange : .systemCyan
                self.canvas?.spawnRipple(at: localPt, color: color)
            }
        }
    }

    func dismiss() {
        if let monitor = mouseMonitor {
            NSEvent.removeMonitor(monitor)
            mouseMonitor = nil
        }
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
        canvas = nil
    }
}

final class ClickRippleCanvasView: NSView {
    func spawnRipple(at point: CGPoint, color: NSColor) {
        guard let rootLayer = layer else { return }
        let ring = CAShapeLayer()
        let baseDiameter: CGFloat = 14
        ring.bounds = CGRect(x: 0, y: 0, width: baseDiameter, height: baseDiameter)
        ring.position = point
        ring.path = CGPath(ellipseIn: ring.bounds, transform: nil)
        ring.fillColor = color.withAlphaComponent(0.24).cgColor
        ring.strokeColor = color.withAlphaComponent(0.95).cgColor
        ring.lineWidth = 2.5
        rootLayer.addSublayer(ring)

        let scaleAnim = CABasicAnimation(keyPath: "transform.scale")
        scaleAnim.fromValue = 0.6
        scaleAnim.toValue = 3.4

        let opacityAnim = CABasicAnimation(keyPath: "opacity")
        opacityAnim.fromValue = 1.0
        opacityAnim.toValue = 0.0

        let group = CAAnimationGroup()
        group.animations = [scaleAnim, opacityAnim]
        group.duration = 0.36
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.isRemovedOnCompletion = false
        group.fillMode = .forwards

        CATransaction.begin()
        CATransaction.setCompletionBlock {
            ring.removeFromSuperlayer()
        }
        ring.add(group, forKey: "ripple")
        CATransaction.commit()
    }
}

// MARK: - Countdown Overlay

@MainActor
final class RecordingCountdownOverlayController {
    private var panel: KeyableOverlayPanel?
    private let screen: NSScreen
    private let onCancel: () -> Void
    private var label: NSTextField?

    init(screen: NSScreen, onCancel: @escaping () -> Void) {
        self.screen = screen
        self.onCancel = onCancel
    }

    func show(count: Int) {
        let size = NSSize(width: 150, height: 150)
        let origin = NSPoint(x: screen.frame.midX - size.width / 2, y: screen.frame.midY - size.height / 2)
        let p = KeyableOverlayPanel(
            contentRect: NSRect(origin: origin, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.level = .screenSaver
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let container = CountdownContainerView(frame: NSRect(origin: .zero, size: size), onCancel: onCancel)
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.78).cgColor
        container.layer?.cornerRadius = 75
        container.layer?.borderWidth = 2
        container.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor

        let tf = NSTextField(labelWithString: "\(count)")
        tf.font = NSFont.monospacedDigitSystemFont(ofSize: 64, weight: .bold)
        tf.textColor = .white
        tf.alignment = .center
        tf.frame = NSRect(x: 0, y: 40, width: 150, height: 76)
        container.addSubview(tf)

        let hint = NSTextField(labelWithString: "Esc 取消")
        hint.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        hint.textColor = NSColor.white.withAlphaComponent(0.65)
        hint.alignment = .center
        hint.frame = NSRect(x: 0, y: 18, width: 150, height: 18)
        container.addSubview(hint)

        p.contentView = container
        panel = p
        label = tf
        p.makeKeyAndOrderFront(nil)
        p.makeFirstResponder(container)
    }

    func update(count: Int) {
        label?.stringValue = "\(count)"
    }

    func dismiss() {
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
        label = nil
    }
}

final class CountdownContainerView: NSView {
    override var acceptsFirstResponder: Bool { true }
    private let onCancel: () -> Void
    init(frame: NSRect, onCancel: @escaping () -> Void) {
        self.onCancel = onCancel
        super.init(frame: frame)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onCancel() }
    }
}

// MARK: - NSScreen Display ID Helper

extension NSScreen {
    var displayIDNumber: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map { CGDirectDisplayID($0.uint32Value) } ?? CGMainDisplayID()
    }
}
