import AVFoundation
import Combine
import Defaults
import KeyboardShortcuts
import SwiftUI

extension AppDelegate {
    func cleanupDragDetectors() {
        dragDetectors.values.forEach { detector in
            detector.stopMonitoring()
        }
        dragDetectors.removeAll()
    }

    func setupDragDetectors() {
        cleanupDragDetectors()

        guard Defaults[.expandedDragDetection] else { return }

        if Defaults[.showOnAllDisplays] {
            for screen in NSScreen.screens {
                setupDragDetectorForScreen(screen)
            }
        } else {
            let preferredScreen: NSScreen? = window?.screen
                ?? NSScreen.screen(withUUID: coordinator.selectedScreenUUID)
                ?? NSScreen.main

            if let screen = preferredScreen {
                setupDragDetectorForScreen(screen)
            }
        }
    }

    func setupDragDetectorForScreen(_ screen: NSScreen) {
        guard let uuid = screen.displayUUID else { return }
        
        let screenFrame = screen.frame
        let notchHeight = openNotchSize.height
        let notchWidth = openNotchSize.width
        
        // Full region used once the notch is already open or entered during an active drag
        let notchRegion = CGRect(
            x: screenFrame.midX - notchWidth / 2,
            y: screenFrame.maxY - notchHeight,
            width: notchWidth,
            height: notchHeight
        )
        // Compact top strip used while the notch is closed (covers main pill + detached wing capsules
        // while keeping lower screen space untouched so dragging windows/tabs never falsely pops Shelf).
        let closedStripWidth = min(max(notchWidth * 0.86, 560), screenFrame.width)
        let closedStripHeight: CGFloat = 84
        let closedTriggerRegion = CGRect(
            x: screenFrame.midX - closedStripWidth / 2,
            y: screenFrame.maxY - closedStripHeight,
            width: closedStripWidth,
            height: closedStripHeight
        )

        let detector = DragDetector(
            notchRegion: notchRegion,
            closedTriggerRegion: closedTriggerRegion,
            isNotchOpenProvider: { [weak self] in
                guard let self else { return false }
                if Defaults[.showOnAllDisplays], let viewModel = self.viewModels[uuid] {
                    return viewModel.notchState == .open
                }
                return self.vm.notchState == .open
            }
        )
        
        detector.onDragEntersNotchRegion = { [weak self] in
            Task { @MainActor in
                self?.handleDragEntersNotchRegion(onScreenUUID: uuid)
            }
        }
        detector.onDragExitsNotchRegion = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if Defaults[.showOnAllDisplays], let viewModel = self.viewModels[uuid] {
                    viewModel.generalDropTargeting = false
                } else {
                    self.vm.generalDropTargeting = false
                }
                FileConverterManager.shared.clearDragHoverState()
            }
        }
        detector.onDragMove = { [weak self] screenPoint in
            Task { @MainActor in
                guard let self else { return }
                let isOpen: Bool = {
                    if Defaults[.showOnAllDisplays], let viewModel = self.viewModels[uuid] {
                        return viewModel.notchState == .open
                    }
                    return self.vm.notchState == .open
                }()
                if isOpen {
                    TabDragSpringRouter.shared.handleDragMoved(to: screenPoint)
                }
                FileConverterManager.shared.handleDragScreenLocation(screenPoint)
            }
        }
        detector.onDragEnded = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if Defaults[.showOnAllDisplays], let viewModel = self.viewModels[uuid] {
                    viewModel.generalDropTargeting = false
                } else {
                    self.vm.generalDropTargeting = false
                }
                FileConverterManager.shared.clearDragHoverState()
            }
        }
        
        dragDetectors[uuid] = detector
        detector.startMonitoring()
    }

    func handleDragEntersNotchRegion(onScreenUUID uuid: String) {
        if Defaults[.showOnAllDisplays], let viewModel = viewModels[uuid] {
            if let skyWin = windows[uuid] as? BoringNotchSkyLightWindow {
                skyWin.ensureUserSpaceMembership(isScreenLocked: isScreenLocked)
            }
            let wasClosed = (viewModel.notchState == .closed)
            viewModel.generalDropTargeting = true
            if wasClosed {
                coordinator.openTargetViewForClosedDrag()
                viewModel.open()
            }
            windows[uuid]?.orderFrontRegardless()
        } else if !Defaults[.showOnAllDisplays] {
            // Compare by stable display UUID rather than cached NSScreen object equality
            // (AppKit recreates NSScreen instances after wake / KVM input switch / display change).
            let activeUUID = window?.screen?.displayUUID ?? coordinator.selectedScreenUUID
            guard activeUUID.isEmpty || activeUUID == uuid else { return }
            if let skyWin = window as? BoringNotchSkyLightWindow {
                skyWin.ensureUserSpaceMembership(isScreenLocked: isScreenLocked)
            }
            let wasClosed = (vm.notchState == .closed)
            vm.generalDropTargeting = true
            if wasClosed {
                coordinator.openTargetViewForClosedDrag()
                vm.open()
            }
            window?.orderFrontRegardless()
        }
    }
}
