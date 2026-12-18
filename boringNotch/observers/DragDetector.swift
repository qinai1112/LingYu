//
//  DragDetector.swift
//  boringNotch
//
//  Created by Alexander on 2025-11-20.
//

import Cocoa
import UniformTypeIdentifiers

final class DragDetector {

    // MARK: - Callbacks

    typealias VoidCallback = () -> Void
    typealias PositionCallback = (_ globalPoint: CGPoint) -> Void

    var onDragEntersNotchRegion: VoidCallback?
    var onDragExitsNotchRegion: VoidCallback?
    var onDragMove: PositionCallback?
    var onDragEnded: VoidCallback?


    private var globalMouseDownMonitor: Any?
    private var localMouseDownMonitor: Any?
    private var mouseDraggedMonitor: Any?
    private var globalMouseUpMonitor: Any?
    private var localMouseUpMonitor: Any?
    private var mouseMovedHealMonitor: Any?

    private var pasteboardChangeCount: Int
    private var isDragging: Bool = false
    private var isContentDragging: Bool = false
    private var hasEnteredNotchRegion: Bool = false

    private let closedTriggerRegion: CGRect
    private let openNotchRegion: CGRect
    private let isNotchOpenProvider: () -> Bool
    private let dragPasteboard = NSPasteboard(name: .drag)

    init(
        notchRegion: CGRect,
        closedTriggerRegion: CGRect? = nil,
        isNotchOpenProvider: @escaping () -> Bool = { false }
    ) {
        self.openNotchRegion = notchRegion
        self.closedTriggerRegion = closedTriggerRegion ?? notchRegion
        self.isNotchOpenProvider = isNotchOpenProvider
        self.pasteboardChangeCount = dragPasteboard.changeCount
    }

    // MARK: - Private Helpers
    
    /// Checks if the drag pasteboard contains valid content types that can be dropped on the shelf
    private func hasValidDragContent() -> Bool {
        let validTypes: [NSPasteboard.PasteboardType] = [
            .fileURL,
            .png,
            .tiff,
            NSPasteboard.PasteboardType(UTType.url.identifier),
            NSPasteboard.PasteboardType(UTType.jpeg.identifier),
            NSPasteboard.PasteboardType(UTType.image.identifier),
            .string
        ]
        return dragPasteboard.types?.contains(where: validTypes.contains) ?? false
    }

    private func handleMouseDown() {
        pasteboardChangeCount = dragPasteboard.changeCount
        isDragging = true
        isContentDragging = false
        hasEnteredNotchRegion = false
    }

    private func handleDragFinish() {
        let wasEntered = hasEnteredNotchRegion
        let wasContentDragging = isContentDragging
        isDragging = false
        isContentDragging = false
        hasEnteredNotchRegion = false
        pasteboardChangeCount = dragPasteboard.changeCount
        if wasEntered {
            onDragExitsNotchRegion?()
        }
        if wasEntered || wasContentDragging {
            onDragEnded?()
        }
        Task { @MainActor in
            // Safety net: ensure internal shelf drag flag can never stay stuck after mouse-up
            if ShelfSelectionModel.shared.isDragging {
                ShelfSelectionModel.shared.endDrag()
            }
        }
    }

    func startMonitoring() {
        stopMonitoring()
        pasteboardChangeCount = dragPasteboard.changeCount

        // Track pasteboard baseline on both global and local mouse-down so stale drag pasteboard
        // contents from earlier drags can NEVER falsely trigger a file drag.
        globalMouseDownMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] _ in
            self?.handleMouseDown()
        }
        localMouseDownMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] event in
            self?.handleMouseDown()
            return event
        }

        // Track drag movement and notch region intersection
        mouseDraggedMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDragged]) { [weak self] _ in
            guard let self = self else { return }

            // Guard against stray events when left mouse button is no longer held, or internal notch drags
            guard (NSEvent.pressedMouseButtons & 1) != 0 else {
                if self.isDragging || self.isContentDragging || self.hasEnteredNotchRegion {
                    self.handleDragFinish()
                }
                return
            }
            if SharingStateManager.isInternalFileDragActive {
                return
            }

            if !self.isDragging {
                self.isDragging = true
            }

            // Require an ACTUAL new write to NSPasteboard(name: .drag) since the last mouseDown/mouseUp.
            // Never decrement pasteboardChangeCount artificially, because macOS retains stale .drag content forever.
            let newContent = self.dragPasteboard.changeCount != self.pasteboardChangeCount
            if newContent && !self.isContentDragging && self.hasValidDragContent() {
                self.isContentDragging = true
            }

            // Only process position when real content is being dragged
            if self.isContentDragging {
                let mouseLocation = NSEvent.mouseLocation
                self.onDragMove?(mouseLocation)

                // Use the compact top trigger zone while closed (so dragging windows/tabs lower on screen
                // doesn't accidentally pop the notch), and the full open region once entered or open.
                let activeRegion = (self.hasEnteredNotchRegion || self.isNotchOpenProvider())
                    ? self.openNotchRegion
                    : self.closedTriggerRegion
                let containsMouse = activeRegion.contains(mouseLocation)
                if containsMouse && !self.hasEnteredNotchRegion {
                    self.hasEnteredNotchRegion = true
                    self.onDragEntersNotchRegion?()
                } else if !containsMouse && self.hasEnteredNotchRegion {
                    self.hasEnteredNotchRegion = false
                    self.onDragExitsNotchRegion?()
                }
            }
        }

        // Monitor BOTH global and local leftMouseUp so drops inside LingYu's own window always reset drag state.
        globalMouseUpMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] _ in
            self?.handleDragFinish()
        }
        localMouseUpMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] event in
            self?.handleDragFinish()
            return event
        }

        // Lightweight self-heal: if AppKit's Cocoa drag session swallowed leftMouseUp, clear stale flags on next move.
        mouseMovedHealMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
            guard let self = self else { return }
            guard self.isDragging || self.isContentDragging || self.hasEnteredNotchRegion else { return }
            if (NSEvent.pressedMouseButtons & 1) == 0 {
                self.handleDragFinish()
            }
        }
    }

    func stopMonitoring() {
        [
            globalMouseDownMonitor,
            localMouseDownMonitor,
            mouseDraggedMonitor,
            globalMouseUpMonitor,
            localMouseUpMonitor,
            mouseMovedHealMonitor
        ].forEach { monitor in
            if let monitor = monitor {
                NSEvent.removeMonitor(monitor)
            }
        }
        globalMouseDownMonitor = nil
        localMouseDownMonitor = nil
        mouseDraggedMonitor = nil
        globalMouseUpMonitor = nil
        localMouseUpMonitor = nil
        mouseMovedHealMonitor = nil
        isDragging = false
        isContentDragging = false
        hasEnteredNotchRegion = false
    }

    deinit {
        stopMonitoring()
    }
}
