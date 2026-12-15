//
//  BoringNotchWindow.swift
//  boringNotch
//
//  Created by Harsh Vardhan  Goswami  on 06/08/24.
//

import Cocoa
import Combine
import Defaults

class BoringNotchWindow: NSPanel {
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
    
    override var canBecomeKey: Bool {
        TranslationManager.shared.wantsKeyboardFocus
            || CalculatorManager.shared.wantsKeyboardFocus
            || TimerManager.shared.wantsKeyboardFocus
            || QuickNotesManager.shared.wantsKeyboardFocus
            || FastFileSearchManager.shared.wantsKeyboardFocus
            || QuickTransferManager.shared.wantsKeyboardFocus
            || ArchiveManager.shared.wantsKeyboardFocus
    }
    
    override var canBecomeMain: Bool {
        false
    }

    override func resignKey() {
        super.resignKey()
        if firstResponder is NSTextView || firstResponder is NSTextField {
            makeFirstResponder(nil)
        }
        TranslationManager.shared.releaseKeyboardFocus()
        CalculatorManager.shared.releaseKeyboardFocus()
        TimerManager.shared.releaseKeyboardFocus()
        QuickNotesManager.shared.releaseKeyboardFocus()
        FastFileSearchManager.shared.wantsKeyboardFocus = false
        QuickTransferManager.shared.releaseKeyboardFocus()
        ArchiveManager.shared.releaseKeyboardFocus()
    }
}
