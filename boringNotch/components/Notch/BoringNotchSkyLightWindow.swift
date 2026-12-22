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

// Private CoreGraphics / SkyLight space helpers so lock-screen elevation NEVER evicts
// the notch window from managed User Spaces (mask 0x7). On macOS 26+, WindowManager's
// `com.apple.windowmanager.dragserver` (CoreDrag) only hit-tests windows that belong to
// a managed User Space; calling SkyLightWindow's `SLSSpaceAddWindowsAndRemoveFromSpaces(..., 7)`
// strips the window from Space 1 permanently across unlock, causing all file drops to fall
// straight through LingYu onto the Desktop behind it.
fileprivate typealias LYCGSConnectionID = UInt
fileprivate typealias LYCGSSpaceID = UInt64

@_silgen_name("_CGSDefaultConnection")
fileprivate func LYCGSDefaultConnection() -> LYCGSConnectionID
@_silgen_name("CGSCopySpacesForWindows")
fileprivate func LYCGSCopySpacesForWindows(_ cid: LYCGSConnectionID, _ mask: Int, _ wids: NSArray) -> NSArray?
@_silgen_name("CGSCopySpaces")
fileprivate func LYCGSCopySpaces(_ cid: LYCGSConnectionID, _ mask: Int) -> NSArray?
@_silgen_name("CGSGetActiveSpace")
fileprivate func LYCGSGetActiveSpace(_ cid: LYCGSConnectionID) -> LYCGSSpaceID
@_silgen_name("CGSAddWindowsToSpaces")
fileprivate func LYCGSAddWindowsToSpaces(_ cid: LYCGSConnectionID, _ windows: NSArray, _ spaces: NSArray)
@_silgen_name("CGSRemoveWindowsFromSpaces")
fileprivate func LYCGSRemoveWindowsFromSpaces(_ cid: LYCGSConnectionID, _ windows: NSArray, _ spaces: NSArray)

extension SkyLightOperator {
    /// Attaches the window to the lock-screen SkyLight space WITHOUT evicting it from managed User Spaces (`mask 0x7`).
    func attachWindowPreservingUserSpaces(_ window: NSWindow) {
        let winNum = window.windowNumber
        guard winNum > 0 else { return }
        let cid = LYCGSDefaultConnection()
        let skySpace = LYCGSSpaceID(bitPattern: Int64(space))
        LYCGSAddWindowsToSpaces(cid, [winNum] as NSArray, [skySpace] as NSArray)
    }

    /// Removes the window from the lock-screen SkyLight space and guarantees it remains in managed User Spaces (`mask 0x7`).
    func undelegateWindow(_ window: NSWindow) {
        let winNum = window.windowNumber
        guard winNum > 0 else { return }
        let cid = LYCGSDefaultConnection()
        let skySpace = LYCGSSpaceID(bitPattern: Int64(space))
        LYCGSRemoveWindowsFromSpaces(cid, [winNum] as NSArray, [skySpace] as NSArray)
        ensureWindowInManagedUserSpaces(window)
    }

    /// Verifies the window belongs to managed User Spaces (`mask 0x7`) so macOS CoreDrag / WindowManager
    /// always hit-tests it above Desktop and Menubar. Restores membership immediately if missing.
    func ensureWindowInManagedUserSpaces(_ window: NSWindow) {
        let winNum = window.windowNumber
        guard winNum > 0 else { return }
        let cid = LYCGSDefaultConnection()
        let currentUserSpaces = (LYCGSCopySpacesForWindows(cid, 0x7, [winNum] as NSArray) as? [LYCGSSpaceID]) ?? []
        let activeSpace = LYCGSGetActiveSpace(cid)

        // Check if already present in the active managed user space (or any user space if active is 0)
        if !currentUserSpaces.isEmpty && (activeSpace == 0 || currentUserSpaces.contains(activeSpace)) {
            return
        }

        let managedSpaces = (LYCGSCopySpaces(cid, 0x7) as? [LYCGSSpaceID]) ?? []
        let targetSpaces: [LYCGSSpaceID] = !managedSpaces.isEmpty
            ? managedSpaces
            : (activeSpace != 0 ? [activeSpace] : [])
        guard !targetSpaces.isEmpty else { return }

        LYCGSAddWindowsToSpaces(cid, [winNum] as NSArray, targetSpaces as NSArray)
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
    
    static var isSystemScreenLocked: Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        if let locked = dict["CGSSessionScreenIsLocked"] as? Bool {
            return locked
        }
        if let lockedNum = dict["CGSSessionScreenIsLocked"] as? NSNumber {
            return lockedNum.boolValue
        }
        return false
    }

    func enableSkyLight() {
        if !isSkyLightEnabled {
            SkyLightOperator.shared.attachWindowPreservingUserSpaces(self)
            isSkyLightEnabled = true
        }
    }
    
    func disableSkyLight() {
        // Always detach SkyLight space and verify managed user-space membership even if
        // `isSkyLightEnabled` was out of sync across sleep/wake transitions.
        SkyLightOperator.shared.undelegateWindow(self)
        isSkyLightEnabled = false
        collectionBehavior = [
            .fullScreenAuxiliary,
            .stationary,
            .canJoinAllSpaces,
            .ignoresCycle,
        ]
    }

    func ensureUserSpaceMembership(isScreenLocked: Bool) {
        guard !isScreenLocked && !Self.isSystemScreenLocked else { return }
        if isSkyLightEnabled {
            disableSkyLight()
        } else {
            // Defensively detach any stray SkyLight space and ensure managed user-space membership (`mask 0x7`)
            SkyLightOperator.shared.undelegateWindow(self)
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
