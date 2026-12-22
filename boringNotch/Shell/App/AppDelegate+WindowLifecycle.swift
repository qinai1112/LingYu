import AVFoundation
import Combine
import Defaults
import KeyboardShortcuts
import SwiftUI

extension AppDelegate {
    @MainActor
    func onScreenLocked(_ notification: Notification) {
        isScreenLocked = true
        stopCursorScreenFollowTimer()
        ClipboardManager.shared.setScreenLocked(true)
        AiQuotaManager.shared.setPollingSuspended(true)
        InputSourceManager.shared.setScreenLocked(true)
        KvmManager.shared.releaseControlForSystemSleepOrLock()
        WindowCenterManager.shared.cancelSelection()
        ScrollingCaptureManager.shared.cancelSession()
        if !Defaults[.showOnLockScreen] {
            cleanupWindows()
        } else {
            enableSkyLightOnAllWindows()
        }
    }

    @MainActor
    func onScreenUnlocked(_ notification: Notification) {
        isScreenLocked = false
        ClipboardManager.shared.setScreenLocked(false)
        AiQuotaManager.shared.setPollingSuspended(false)
        InputSourceManager.shared.setScreenLocked(false)
        KvmManager.shared.handleSystemWake()
        updateCursorScreenFollowTimer()
        if !Defaults[.showOnLockScreen] {
            adjustWindowPosition(changeAlpha: true)
        } else {
            disableSkyLightOnAllWindows()
        }
    }
    
    @MainActor
    func enableSkyLightOnAllWindows() {
        if Defaults[.showOnAllDisplays] {
            windows.values.forEach { window in
                if let skyWindow = window as? BoringNotchSkyLightWindow {
                    skyWindow.enableSkyLight()
                }
            }
        } else {
            if let skyWindow = window as? BoringNotchSkyLightWindow {
                skyWindow.enableSkyLight()
            }
        }
    }
    
    @MainActor
    func disableSkyLightOnAllWindows() {
        // Delay disabling SkyLight to avoid flicker during unlock transition,
        // then re-assert NotchSpace membership, front ordering, and DragDetectors so drag hit-testing never goes stale!
        Task {
            try? await Task.sleep(for: .milliseconds(150))
            await MainActor.run {
                if Defaults[.showOnAllDisplays] {
                    self.windows.values.forEach { window in
                        if let skyWindow = window as? BoringNotchSkyLightWindow {
                            skyWindow.disableSkyLight()
                        }
                        NotchSpaceManager.shared.notchSpace.windows.insert(window)
                        window.orderFrontRegardless()
                    }
                } else {
                    if let win = self.window {
                        if let skyWindow = win as? BoringNotchSkyLightWindow {
                            skyWindow.disableSkyLight()
                        }
                        NotchSpaceManager.shared.notchSpace.windows.insert(win)
                        win.orderFrontRegardless()
                    }
                }
                self.setupDragDetectors()
            }
        }
    }

    func cleanupWindows(shouldInvert: Bool = false) {
        let shouldCleanupMulti = shouldInvert ? !Defaults[.showOnAllDisplays] : Defaults[.showOnAllDisplays]
        
        if shouldCleanupMulti {
            windows.values.forEach { window in
                let key = ObjectIdentifier(window)
                if let obs = windowScreenDidChangeObservers.removeValue(forKey: key) {
                    NotificationCenter.default.removeObserver(obs)
                }
                window.close()
                NotchSpaceManager.shared.notchSpace.windows.remove(window)
            }
            viewModels.values.forEach { $0.destroy() }
            windows.removeAll()
            viewModels.removeAll()
        } else if let window = window {
            let key = ObjectIdentifier(window)
            if let obs = windowScreenDidChangeObservers.removeValue(forKey: key) {
                NotificationCenter.default.removeObserver(obs)
            }
            window.close()
            NotchSpaceManager.shared.notchSpace.windows.remove(window)
            self.window = nil
        }
    }

    func createBoringNotchWindow(for screen: NSScreen, with viewModel: BoringViewModel) -> NSWindow {
        let rect = NSRect(x: 0, y: 0, width: windowSize.width, height: windowSize.height)
        let styleMask: NSWindow.StyleMask = [.borderless, .nonactivatingPanel, .utilityWindow, .hudWindow]
        
        let window = BoringNotchSkyLightWindow(contentRect: rect, styleMask: styleMask, backing: .buffered, defer: false)
        
        let hostingView = NSHostingView(
            rootView: ContentView()
                .environmentObject(viewModel)
        )
        hostingView.sizingOptions = []
        window.contentView = hostingView

        window.orderFrontRegardless()
        NotchSpaceManager.shared.notchSpace.windows.insert(window)

        // Attach/detach SkyLight AFTER `orderFrontRegardless()` so `windowNumber > 0` and
        // managed User Space (`mask 0x7`) membership is guaranteed for macOS CoreDrag.
        if isScreenLocked && BoringNotchSkyLightWindow.isSystemScreenLocked {
            window.enableSkyLight()
        } else {
            window.disableSkyLight()
        }

        // Observe when the window's screen changes so we can update drag detectors
        let obs = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeScreenNotification,
            object: window,
            queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.setupDragDetectors()
                }
        }
        windowScreenDidChangeObservers[ObjectIdentifier(window)] = obs
        return window
    }

    @MainActor
    func positionWindow(_ window: NSWindow, on screen: NSScreen, changeAlpha: Bool = false) {
        if changeAlpha {
            window.alphaValue = 0
        }

        let screenFrame = screen.frame
        let targetSize = windowSize
        let targetFrame = NSRect(
            x: screenFrame.origin.x + (screenFrame.width / 2) - targetSize.width / 2,
            y: screenFrame.origin.y + screenFrame.height - targetSize.height,
            width: targetSize.width,
            height: targetSize.height
        )
        if window.frame != targetFrame {
            window.setFrame(targetFrame, display: true)
        }
        window.alphaValue = 1
    }

    @objc func screenConfigurationDidChange() {
        let currentScreens = NSScreen.screens

        let screensChanged =
            currentScreens.count != previousScreens?.count
            || Set(currentScreens.compactMap { $0.displayUUID })
                != Set(previousScreens?.compactMap { $0.displayUUID } ?? [])
            || Set(currentScreens.map { $0.frame }) != Set(previousScreens?.map { $0.frame } ?? [])

        previousScreens = currentScreens

        if screensChanged {
            screenChangeDebounceWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                if Defaults[.showOnAllDisplays] || self.window == nil {
                    self.cleanupWindows()
                }
                self.adjustWindowPosition()
                self.setupDragDetectors()
                self.updateCursorScreenFollowTimer()
                KvmManager.shared.refreshDisplayBounds()
            }
            screenChangeDebounceWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
        }
    }

    @objc func adjustWindowPosition(changeAlpha: Bool = false) {
        if Defaults[.showOnAllDisplays] {
            let currentScreenUUIDs = Set(NSScreen.screens.compactMap { $0.displayUUID })

            // Remove windows for screens that no longer exist
            for uuid in windows.keys where !currentScreenUUIDs.contains(uuid) {
                if let window = windows[uuid] {
                    let key = ObjectIdentifier(window)
                    if let obs = windowScreenDidChangeObservers.removeValue(forKey: key) {
                        NotificationCenter.default.removeObserver(obs)
                    }
                    window.close()
                    NotchSpaceManager.shared.notchSpace.windows.remove(window)
                    windows.removeValue(forKey: uuid)
                    viewModels[uuid]?.destroy()
                    viewModels.removeValue(forKey: uuid)
                }
            }

            // Create or update windows for all screens
            for screen in NSScreen.screens {
                guard let uuid = screen.displayUUID else { continue }
                
                if windows[uuid] == nil {
                    let viewModel = BoringViewModel(screenUUID: uuid)
                    let window = createBoringNotchWindow(for: screen, with: viewModel)

                    windows[uuid] = window
                    viewModels[uuid] = viewModel
                }

                if let window = windows[uuid], let viewModel = viewModels[uuid] {
                    let closedSize = getClosedNotchSize(screenUUID: uuid)
                    viewModel.closedNotchSize = closedSize
                    if viewModel.notchState == .open {
                        viewModel.notchSize = openNotchSize
                    }
                    positionWindow(window, on: screen, changeAlpha: changeAlpha)

                    if viewModel.notchState == .closed {
                        viewModel.close()
                    }
                }
            }
        } else {
            let mode = Defaults[.multiDisplayMode]
            let primaryScreen = NSScreen.screens.first ?? NSScreen.main
            let selectedScreen: NSScreen

            switch mode {
            case .preferred:
                if let pref = NSScreen.screen(withUUID: coordinator.preferredScreenUUID ?? "") {
                    selectedScreen = pref
                } else if let primary = primaryScreen {
                    selectedScreen = primary
                } else {
                    window?.alphaValue = 0
                    return
                }
            case .followCursor:
                let mousePt = NSEvent.mouseLocation
                if let cursorScreen = NSScreen.screens.first(where: { $0.frame.contains(mousePt) }) {
                    selectedScreen = cursorScreen
                } else if let existing = NSScreen.screen(withUUID: coordinator.selectedScreenUUID) {
                    selectedScreen = existing
                } else if let primary = primaryScreen {
                    selectedScreen = primary
                } else {
                    window?.alphaValue = 0
                    return
                }
            case .primary, .allDisplays:
                guard let primary = primaryScreen else {
                    window?.alphaValue = 0
                    return
                }
                selectedScreen = primary
            }

            if let uuid = selectedScreen.displayUUID {
                coordinator.selectedScreenUUID = uuid
            }

            vm.screenUUID = selectedScreen.displayUUID
            let closedSize = getClosedNotchSize(screenUUID: selectedScreen.displayUUID)
            vm.closedNotchSize = closedSize
            vm.notchSize = (vm.notchState == .open) ? openNotchSize : closedSize

            if window == nil {
                window = createBoringNotchWindow(for: selectedScreen, with: vm)
            }

            if let window = window {
                positionWindow(window, on: selectedScreen, changeAlpha: changeAlpha)

                if vm.notchState == .closed {
                    vm.close()
                }
            }
        }
    }
}
