//
//  BoringNotchWindow.swift
//  boringNotch
//
//  Created by Harsh Vardhan  Goswami  on 06/08/24.
//

import Cocoa

class BoringNotchWindow: NSPanel {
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
    }
    
    override var canBecomeKey: Bool {
        TranslationManager.shared.wantsKeyboardFocus
            || CalculatorManager.shared.wantsKeyboardFocus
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
        QuickTransferManager.shared.releaseKeyboardFocus()
        ArchiveManager.shared.releaseKeyboardFocus()
    }
}
