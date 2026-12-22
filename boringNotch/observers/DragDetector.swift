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
    private var globalMouseDraggedMonitor: Any?
    private var localMouseDraggedMonitor: Any?
    private var globalMouseUpMonitor: Any?
    private var localMouseUpMonitor: Any?
    private var mouseMovedHealMonitor: Any?
    private var activeDragPollTimer: Timer?

    /// Baseline `NSPasteboard(name: .drag).changeCount` captured ONLY while no mouse button is held.
    /// Never blindly overwritten on `leftMouseDown` because Finder / Electron / browsers frequently
    /// write to `.drag` BEFORE a background app's async global `leftMouseDown` monitor runs!
    private var idlePasteboardChangeCount: Int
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
        self.idlePasteboardChangeCount = dragPasteboard.changeCount
    }

    // MARK: - Private Helpers
    
    /// Checks if the drag pasteboard contains valid content types that can be dropped on the notch
    private func hasValidDragContent() -> Bool {
        let validTypes: Set<NSPasteboard.PasteboardType> = [
            .fileURL,
            .png,
            .tiff,
            .string,
            NSPasteboard.PasteboardType("NSFilenamesPboardType"),
            NSPasteboard.PasteboardType("com.apple.finder.node"),
            NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-url"),
            NSPasteboard.PasteboardType("com.apple.NSFilePromiseItemMetaData"),
            NSPasteboard.PasteboardType("public.utf8-plain-text"),
            NSPasteboard.PasteboardType(UTType.url.identifier),
            NSPasteboard.PasteboardType(UTType.jpeg.identifier),
            NSPasteboard.PasteboardType(UTType.image.identifier),
        ]
        guard let types = dragPasteboard.types else { return false }
        return types.contains { validTypes.contains($0) }
    }

    private func startActiveDragPollTimer() {
        guard activeDragPollTimer == nil else { return }
        // Runs ONLY while left mouse button is actively held (0% idle CPU).
        // Compensates for macOS CoreDrag / Menu Bar swallowing global `.leftMouseDragged` or `.leftMouseUp`.
        let timer = Timer(timeInterval: 0.06, repeats: true) { [weak self] _ in
            self?.handleDragActivityTick()
        }
        RunLoop.main.add(timer, forMode: .common)
        activeDragPollTimer = timer
    }

    private func stopActiveDragPollTimer() {
        activeDragPollTimer?.invalidate()
        activeDragPollTimer = nil
    }

    private func handleMouseDown() {
        // Only refresh idle baseline if no content drag has already incremented `.drag` during this click.
        // (If Finder already started a fast drag before our async global monitor ran, preserve the delta!)
        let currentCount = dragPasteboard.changeCount
        let alreadyWroteDragContent = (currentCount != idlePasteboardChangeCount) && hasValidDragContent()
        isDragging = true
        isContentDragging = alreadyWroteDragContent
        hasEnteredNotchRegion = false
        startActiveDragPollTimer()
        if alreadyWroteDragContent {
            handleDragActivityTick()
        }
    }

    private func handleDragActivityTick() {
        // Guard against stray events when left mouse button is no longer held
        guard (NSEvent.pressedMouseButtons & 1) != 0 else {
            if isDragging || isContentDragging || hasEnteredNotchRegion || activeDragPollTimer != nil {
                handleDragFinish()
            } else {
                idlePasteboardChangeCount = dragPasteboard.changeCount
            }
            return
        }
        if SharingStateManager.isInternalFileDragActive {
            return
        }

        if !isDragging {
            isDragging = true
            startActiveDragPollTimer()
        }

        // Require an ACTUAL new write to NSPasteboard(name: .drag) since the last idle state.
        // Stale `.drag` content from prior drags can never falsely open Shelf because idle baseline
        // is synced on every drag-finish and idle mouse move.
        let newContent = dragPasteboard.changeCount != idlePasteboardChangeCount
        if newContent && !isContentDragging && hasValidDragContent() {
            isContentDragging = true
        }

        // Only process position when real content is being dragged
        if isContentDragging {
            let mouseLocation = NSEvent.mouseLocation
            onDragMove?(mouseLocation)

            // Use the compact top trigger zone while closed (so dragging windows/tabs lower on screen
            // doesn't accidentally pop the notch), and the full open region once entered or open.
            let activeRegion = (hasEnteredNotchRegion || isNotchOpenProvider())
                ? openNotchRegion
                : closedTriggerRegion
            let containsMouse = activeRegion.contains(mouseLocation)
            if containsMouse && !hasEnteredNotchRegion {
                hasEnteredNotchRegion = true
                onDragEntersNotchRegion?()
            } else if !containsMouse && hasEnteredNotchRegion {
                hasEnteredNotchRegion = false
                onDragExitsNotchRegion?()
            }
        }
    }

    private func handleDragFinish() {
        stopActiveDragPollTimer()
        let wasEntered = hasEnteredNotchRegion
        let wasContentDragging = isContentDragging
        isDragging = false
        isContentDragging = false
        hasEnteredNotchRegion = false
        idlePasteboardChangeCount = dragPasteboard.changeCount
        if wasEntered {
            onDragExitsNotchRegion?()
        }
        if wasEntered || wasContentDragging {
            onDragEnded?()
        }
        Task { @MainActor in
            // Safety net: ensure internal drag flags can never stay stuck after mouse-up
            if ShelfSelectionModel.shared.isDragging {
                ShelfSelectionModel.shared.endDrag()
            }
            SharingStateManager.shared.forceResetInternalFileDragIfStuck()
        }
    }

    func startMonitoring() {
        stopMonitoring()
        idlePasteboardChangeCount = dragPasteboard.changeCount

        // Track click-down on both global and local monitors to start active drag tracking
        globalMouseDownMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] _ in
            self?.handleMouseDown()
        }
        localMouseDownMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] event in
            self?.handleMouseDown()
            return event
        }

        // Track BOTH global and local drag movement so entering LingYu's own window never stalls detection
        globalMouseDraggedMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDragged]) { [weak self] _ in
            self?.handleDragActivityTick()
        }
        localMouseDraggedMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged]) { [weak self] event in
            self?.handleDragActivityTick()
            return event
        }

        // Monitor BOTH global and local leftMouseUp so drops inside LingYu's own window always reset drag state.
        globalMouseUpMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] _ in
            self?.handleDragFinish()
        }
        localMouseUpMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] event in
            self?.handleDragFinish()
            return event
        }

        // Idle self-heal: keep idle pasteboard baseline fresh when no button is pressed,
        // and clear any stale drag flags if AppKit's Cocoa drag session swallowed leftMouseUp.
        mouseMovedHealMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
            guard let self = self else { return }
            guard (NSEvent.pressedMouseButtons & 1) == 0 else { return }
            if self.isDragging || self.isContentDragging || self.hasEnteredNotchRegion || self.activeDragPollTimer != nil {
                self.handleDragFinish()
            } else {
                self.idlePasteboardChangeCount = self.dragPasteboard.changeCount
                if SharingStateManager.isInternalFileDragActive {
                    Task { @MainActor in
                        SharingStateManager.shared.forceResetInternalFileDragIfStuck()
                    }
                }
            }
        }
    }

    func stopMonitoring() {
        stopActiveDragPollTimer()
        [
            globalMouseDownMonitor,
            localMouseDownMonitor,
            globalMouseDraggedMonitor,
            localMouseDraggedMonitor,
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
        globalMouseDraggedMonitor = nil
        localMouseDraggedMonitor = nil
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
