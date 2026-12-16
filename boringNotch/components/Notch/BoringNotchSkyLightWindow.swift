//
//  BoringNotchSkyLightWindow.swift
//  boringNotch
//
//  Created by Alexander on 2025-10-20.
//

import Cocoa
import SkyLightWindow
import Defaults
import Combine

extension SkyLightOperator {
    func undelegateWindow(_ window: NSWindow) {
        typealias F_SLSRemoveWindowsFromSpaces = @convention(c) (Int32, CFArray, CFArray) -> Int32
        
        let handler = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/SkyLight", RTLD_NOW)
        guard let SLSRemoveWindowsFromSpaces = unsafeBitCast(
            dlsym(handler, "SLSRemoveWindowsFromSpaces"),
            to: F_SLSRemoveWindowsFromSpaces?.self
        ) else {
            return
        }
        
        // Remove the window from the SkyLight space
        _ = SLSRemoveWindowsFromSpaces(
            connection,
            [window.windowNumber] as CFArray,
            [space] as CFArray
        )
    }
}

class BoringNotchSkyLightWindow: NSPanel {
    private let cardPointer = NotchCardPointer()

    override func sendEvent(_ event: NSEvent) {
        if !cardPointer.route(event, in: self) { super.sendEvent(event) }
    }

    private var isSkyLightEnabled: Bool = false
    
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
        
        configureWindow()
        setupObservers()
    }
    
    private func configureWindow() {
        isFloatingPanel = true
        isOpaque = false
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        backgroundColor = .clear
        isMovable = false
        level = .mainMenu + 3
        hasShadow = false
        isReleasedWhenClosed = false
        
        // Force dark appearance regardless of system setting
        appearance = NSAppearance(named: .darkAqua)
        
        collectionBehavior = [
            .fullScreenAuxiliary,
            .stationary,
            .canJoinAllSpaces,
            .ignoresCycle,
        ]
        
        // Apply initial sharing type setting
        updateSharingType()
    }
    
    private func setupObservers() {
        // Listen for changes to the hideFromScreenRecording setting
        Defaults.publisher(.hideFromScreenRecording)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.updateSharingType()
            }
            .store(in: &observers)
    }
    
    private func updateSharingType() {
        if Defaults[.hideFromScreenRecording] {
            sharingType = .none
        } else {
            sharingType = .readOnly
        }
    }
    
    func enableSkyLight() {
        if !isSkyLightEnabled {
            SkyLightOperator.shared.delegateWindow(self)
            isSkyLightEnabled = true
        }
    }
    
    func disableSkyLight() {
        if isSkyLightEnabled {
            SkyLightOperator.shared.undelegateWindow(self)
            isSkyLightEnabled = false
        }
    }
    
    private var observers: Set<AnyCancellable> = []
    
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
    override var canBecomeMain: Bool { false }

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
