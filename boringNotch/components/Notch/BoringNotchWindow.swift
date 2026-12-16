//
//  BoringNotchWindow.swift
//  boringNotch
//
//  Created by Harsh Vardhan  Goswami  on 06/08/24.
//

import Cocoa
import Combine
import Defaults

// A card owns its entire left-button sequence, even when hover changes
// the SwiftUI hit-test tree or the pointer leaves the horizontal scroller.
class NotchDragCardView: NSView {
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// SwiftUI overlays are not necessarily represented in the native card subtree.
// Track their actual window coordinates without retaining detached panels.
final class NotchCardExclusionView: NSView {
    private static let regions = NSHashTable<NotchCardExclusionView>.weakObjects()

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { Self.regions.remove(self) }
        else { Self.regions.add(self) }
    }

    static func contains(_ point: NSPoint, in window: NSWindow) -> Bool {
        regions.allObjects.contains { region in
            region.window === window && !region.isHiddenOrHasHiddenAncestor &&
                region.visibleRect.contains(region.convert(point, from: nil))
        }
    }
}

@MainActor
final class NotchCardPointer {
    private weak var pressed: NotchDragCardView?

    private func card(in view: NSView, at point: NSPoint) -> NotchDragCardView? {
        guard !view.isHidden, view.alphaValue > 0,
              view.visibleRect.contains(view.convert(point, from: nil)) else { return nil }
        if let card = view as? NotchDragCardView {
            // On macOS 14+, visibleRect can extend across sibling cards.
            return card.bounds.contains(card.convert(point, from: nil)) ? card : nil
        }
        for child in view.subviews.reversed() {
            if let match = card(in: child, at: point) { return match }
        }
        return nil
    }

    func route(_ event: NSEvent, in window: NSWindow) -> Bool {
        switch event.type {
        case .leftMouseDown:
            pressed = nil
            guard !NotchCardExclusionView.contains(event.locationInWindow, in: window),
                  let root = window.contentView,
                  let target = card(in: root, at: event.locationInWindow) else { return false }
            pressed = target
            target.mouseDown(with: event)
        case .leftMouseDragged, .leftMouseUp:
            guard let target = pressed, target.window === window else { return false }
            if event.type == .leftMouseUp {
                pressed = nil
                target.mouseUp(with: event)
            } else {
                target.mouseDragged(with: event)
                if SharingStateManager.isInternalFileDragActive {
                    pressed = nil
                }
            }
        default:
            return false
        }
        return true
    }
}

class BoringNotchWindow: NSPanel {
    private let cardPointer = NotchCardPointer()

    override func sendEvent(_ event: NSEvent) {
        if !cardPointer.route(event, in: self) { super.sendEvent(event) }
    }

    private var observers: Set<AnyCancellable> = []

    override init(
        contentRect: NSRect,
        styleMask: NSWindow.StyleMask,
        backing: NSWindow.BackingStoreType,
        defer flag: Bool
    ) {
        super.init(
            contentRect: contentRect,
            styleMask: styleMask,
            backing: backing,
            defer: flag
        )
        
        isFloatingPanel = true
        isOpaque = false
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        backgroundColor = .clear
        isMovable = false
        
        collectionBehavior = [
            .fullScreenAuxiliary,
            .stationary,
            .canJoinAllSpaces,
            .ignoresCycle,
        ]
        
        isReleasedWhenClosed = false
        level = .mainMenu + 3
        hasShadow = false
        updateSharingType()

        Defaults.publisher(.hideFromScreenRecording)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.updateSharingType()
            }
            .store(in: &observers)
    }

    private func updateSharingType() {
        sharingType = Defaults[.hideFromScreenRecording] ? .none : .readOnly
    }
    
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if NotchInteractionCoordinator.shared.undoPanel === self,
           !NotchInteractionCoordinator.shared.hasAnyLock, handleMediaUndo(event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    override var canBecomeKey: Bool {
        NotchInteractionCoordinator.shared.undoPanel === self
            || TranslationManager.shared.wantsKeyboardFocus
            || CalculatorManager.shared.wantsKeyboardFocus
            || TimerManager.shared.wantsKeyboardFocus
            || QuickNotesManager.shared.wantsKeyboardFocus
            || FastFileSearchManager.shared.wantsKeyboardFocus
            || SmartFileManager.shared.wantsKeyboardFocus
            || QuickTransferManager.shared.wantsKeyboardFocus
            || ArchiveManager.shared.wantsKeyboardFocus
    }
    
    override var canBecomeMain: Bool {
        false
    }

    override func resignKey() {
        super.resignKey()
        if NotchInteractionCoordinator.shared.undoPanel === self {
            NotchInteractionCoordinator.shared.undoPanel = nil
        }
        if firstResponder is NSTextView || firstResponder is NSTextField {
            makeFirstResponder(nil)
        }
        TranslationManager.shared.releaseKeyboardFocus()
        CalculatorManager.shared.releaseKeyboardFocus()
        TimerManager.shared.releaseKeyboardFocus()
        QuickNotesManager.shared.releaseKeyboardFocus()
        FastFileSearchManager.shared.wantsKeyboardFocus = false
        SmartFileManager.shared.releaseKeyboardFocus()
        QuickTransferManager.shared.releaseKeyboardFocus()
        ArchiveManager.shared.releaseKeyboardFocus()
    }
}
