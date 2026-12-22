//
//  boringNotchApp.swift
//  boringNotchApp
//
//  Created by Harsh Vardhan  Goswami  on 02/08/24.
//

import AVFoundation
import Combine
import Defaults
import KeyboardShortcuts
import SwiftUI

@main
struct DynamicNotchApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    var body: some Scene {
        Settings { EmptyView() }
    }
}

class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem?
    var menuObservation: AnyCancellable?


    var windows: [String: NSWindow] = [:] // UUID -> NSWindow
    var viewModels: [String: BoringViewModel] = [:] // UUID -> BoringViewModel
    var window: NSWindow?
    let vm: BoringViewModel = .init()
    @ObservedObject var coordinator = BoringViewCoordinator.shared
    var quickShareService = QuickShareService.shared
    var whatsNewWindow: NSWindow?
    var timer: Timer?
    var closeNotchTask: Task<Void, Never>?
    var previousScreens: [NSScreen]?
    var screenChangeDebounceWorkItem: DispatchWorkItem?
    var onboardingWindowController: NSWindowController?
    var screenLockedObserver: Any?
    var screenUnlockedObserver: Any?
    var isScreenLocked: Bool = false
    var windowScreenDidChangeObservers: [ObjectIdentifier: NSObjectProtocol] = [:]
    var workspaceObservers: [NSObjectProtocol] = []
    var dragDetectors: [String: DragDetector] = [:] // UUID -> DragDetector
    var expandedSizeObservation: AnyCancellable?
    var cursorFollowTimer: Timer?
    var pendingFollowScreenUUID: String?
    var pendingFollowSince: Date?
    var isMigratingScreen: Bool = false

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        NotificationCenter.default.removeObserver(self)
        if let observer = screenLockedObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
            screenLockedObserver = nil
        }
        if let observer = screenUnlockedObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
            screenUnlockedObserver = nil
        }
        for obs in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        workspaceObservers.removeAll()
        WindowCenterManager.shared.cancelSelection()
        ScrollingCaptureManager.shared.cancelSession()
        MusicManager.shared.destroy()
        ScreenRecorderManager.shared.stopSynchronouslyOnTerminate()
        VideoEditorWindowManager.shared.closeIfOpen()
        ScreenshotManager.shared.stopAndRestoreSynchronously()
        ClipboardManager.shared.stopMonitoring()
        InputSourceManager.shared.stop()
        PinnedImageManager.shared.closeAll()
        ImageToolsManager.shared.closeQRPopup()
        FileConverterManager.shared.cancelConversion()
        QuickTransferManager.shared.stopServerSynchronously()
        LocalLiveActivityServer.shared.stopSynchronously()
        AiEdgeHudController.shared.stop()
        GitHubCiMonitorManager.shared.stop()
        CodingAgentMonitorManager.shared.stop()
        SystemAnomalyMonitorManager.shared.stop()
        KvmManager.shared.stopSynchronously()
        MediaDeckManager.shared.cleanupSynchronouslyOnTerminate()
        stopCursorScreenFollowTimer()
        cleanupDragDetectors()
        cleanupWindows()
        XPCHelperClient.shared.stopMonitoringAccessibilityAuthorization()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        updateMenuBar(Defaults[.menubarIcon])
        menuObservation = Defaults.publisher(.menubarIcon)
            .receive(on: RunLoop.main)
            .sink { [weak self] change in self?.updateMenuBar(change.newValue) }

        expandedSizeObservation = Defaults.publisher(.notchExpandedSize)
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                Task { @MainActor in
                    if self.vm.notchState == .open {
                        self.vm.notchSize = openNotchSize
                    }
                    for viewModel in self.viewModels.values where viewModel.notchState == .open {
                        viewModel.notchSize = openNotchSize
                    }
                    self.adjustWindowPosition()
                    self.setupDragDetectors()
                }
            }


        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenConfigurationDidChange),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        NotificationCenter.default.addObserver(
            forName: Notification.Name.selectedScreenChanged, object: nil, queue: nil
        ) { [weak self] _ in
            Task { @MainActor in
                self?.adjustWindowPosition(changeAlpha: true)
                self?.setupDragDetectors()
            }
        }

        NotificationCenter.default.addObserver(
            forName: Notification.Name.notchHeightChanged, object: nil, queue: nil
        ) { [weak self] _ in
            Task { @MainActor in
                self?.adjustWindowPosition()
                self?.setupDragDetectors()
            }
        }

        NotificationCenter.default.addObserver(
            forName: Notification.Name.automaticallySwitchDisplayChanged, object: nil, queue: nil
        ) { [weak self] _ in
            guard let self = self, let window = self.window else { return }
            Task { @MainActor in
                window.alphaValue = self.coordinator.selectedScreenUUID == self.coordinator.preferredScreenUUID ? 1 : 0
            }
        }

        NotificationCenter.default.addObserver(
            forName: Notification.Name.showOnAllDisplaysChanged, object: nil, queue: nil
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                self.cleanupWindows(shouldInvert: true)
                self.adjustWindowPosition(changeAlpha: true)
                self.setupDragDetectors()
                self.updateCursorScreenFollowTimer()
            }
        }

        NotificationCenter.default.addObserver(
            forName: Notification.Name.multiDisplayModeChanged, object: nil, queue: nil
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                self.adjustWindowPosition(changeAlpha: true)
                self.setupDragDetectors()
                self.updateCursorScreenFollowTimer()
            }
        }

        NotificationCenter.default.addObserver(
            forName: Notification.Name.expandedDragDetectionChanged, object: nil, queue: nil
        ) { [weak self] _ in
            Task { @MainActor in
                self?.setupDragDetectors()
            }
        }

        NotificationCenter.default.addObserver(
            forName: Notification.Name.openNotchForTranslation, object: nil, queue: nil
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let mouseLocation = NSEvent.mouseLocation
                var viewModel = self.vm
                if Defaults[.showOnAllDisplays] {
                    for screen in NSScreen.screens {
                        if screen.frame.contains(mouseLocation),
                           let uuid = screen.displayUUID,
                           let screenViewModel = self.viewModels[uuid] {
                            viewModel = screenViewModel
                            break
                        }
                    }
                }
                self.closeNotchTask?.cancel()
                self.closeNotchTask = nil
                withAnimation(.smooth) {
                    self.coordinator.currentView = .translation
                }
                if viewModel.notchState == .closed {
                    viewModel.open()
                }
            }
        }

        NotificationCenter.default.addObserver(
            forName: Notification.Name.closeNotchForRecording, object: nil, queue: nil
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.closeNotchTask?.cancel()
                self.closeNotchTask = nil
                if Defaults[.showOnAllDisplays] {
                    for screenVM in self.viewModels.values where screenVM.notchState == .open {
                        screenVM.close()
                    }
                } else if self.vm.notchState == .open {
                    self.vm.close()
                }
            }
        }

        // Use closure-based observers for DistributedNotificationCenter and keep tokens for removal
        screenLockedObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(rawValue: "com.apple.screenIsLocked"),
            object: nil, queue: .main) { [weak self] notification in
                Task { @MainActor in
                    self?.onScreenLocked(notification)
                }
        }

        screenUnlockedObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(rawValue: "com.apple.screenIsUnlocked"),
            object: nil, queue: .main) { [weak self] notification in
                Task { @MainActor in
                    self?.onScreenUnlocked(notification)
                }
        }

        KeyboardShortcuts.onKeyDown(for: .toggleSneakPeek) { [weak self] in
            guard let self = self else { return }
            if Defaults[.sneakPeekStyles] == .inline {
                let newStatus = !self.coordinator.expandingView.show
                self.coordinator.toggleExpandingView(status: newStatus, type: .music)
            } else {
                self.coordinator.toggleSneakPeek(
                    status: !self.coordinator.sneakPeek.show,
                    type: .music,
                    duration: 3.0
                )
            }
        }

        KeyboardShortcuts.onKeyDown(for: .toggleNotchOpen) { [weak self] in
            Task { [weak self] in
                guard let self = self else { return }

                let mouseLocation = NSEvent.mouseLocation

                var viewModel = self.vm

                if Defaults[.showOnAllDisplays] {
                    for screen in NSScreen.screens {
                        if screen.frame.contains(mouseLocation) {
                            if let uuid = screen.displayUUID, let screenViewModel = self.viewModels[uuid] {
                                viewModel = screenViewModel
                                break
                            }
                        }
                    }
                }

                self.closeNotchTask?.cancel()
                self.closeNotchTask = nil

                switch viewModel.notchState {
                case .closed:
                    await MainActor.run {
                        viewModel.open()
                    }

                    let task = Task { [weak viewModel] in
                        do {
                            try await Task.sleep(for: .seconds(3))
                            await MainActor.run {
                                viewModel?.close()
                            }
                        } catch { }
                    }
                    self.closeNotchTask = task
                case .open:
                    await MainActor.run {
                        viewModel.close()
                    }
                }
            }
        }

        KeyboardShortcuts.onKeyDown(for: .translateSelection) { [weak self] in
            Task { [weak self] in
                guard let self = self else { return }

                // Grab selected text while the previously active app still owns focus
                await TranslationManager.shared.grabSelectionOrClipboardAndTranslate()

                let mouseLocation = NSEvent.mouseLocation
                var viewModel = self.vm
                if Defaults[.showOnAllDisplays] {
                    for screen in NSScreen.screens {
                        if screen.frame.contains(mouseLocation),
                           let uuid = screen.displayUUID,
                           let screenViewModel = self.viewModels[uuid] {
                            viewModel = screenViewModel
                            break
                        }
                    }
                }

                self.closeNotchTask?.cancel()
                self.closeNotchTask = nil

                await MainActor.run {
                    withAnimation(.smooth) {
                        self.coordinator.currentView = .translation
                    }
                    if viewModel.notchState == .closed {
                        viewModel.open()
                    }
                }
            }
        }

        KeyboardShortcuts.onKeyDown(for: .toggleScreenRecording) {
            Task { @MainActor in
                ScreenRecorderManager.shared.toggleFromShortcut()
            }
        }

        KeyboardShortcuts.onKeyDown(for: .centerWindowPicker) {
            Task { @MainActor in
                WindowCenterManager.shared.startWindowSelection()
            }
        }

        KeyboardShortcuts.onKeyDown(for: .scrollingScreenshot) {
            Task { @MainActor in
                ScrollingCaptureManager.shared.toggleFromShortcut()
            }
        }

        KeyboardShortcuts.onKeyDown(for: .quickNote) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                QuickNotesManager.shared.requestQuickEntry()
                let mouseLocation = NSEvent.mouseLocation
                var viewModel = self.vm
                if Defaults[.showOnAllDisplays] {
                    for screen in NSScreen.screens {
                        if screen.frame.contains(mouseLocation),
                           let uuid = screen.displayUUID,
                           let screenVM = self.viewModels[uuid] {
                            viewModel = screenVM
                            break
                        }
                    }
                }
                if viewModel.notchState == .closed {
                    viewModel.open()
                }
            }
        }

        if Defaults[.showOnAllDisplays] && Defaults[.multiDisplayMode] != .allDisplays {
            Defaults[.multiDisplayMode] = .allDisplays
        }
        if !Defaults[.showOnAllDisplays] {
            let viewModel = self.vm
            let window = createBoringNotchWindow(
                for: NSScreen.main ?? NSScreen.screens.first!, with: viewModel)
            self.window = window
            adjustWindowPosition(changeAlpha: true)
        } else {
            adjustWindowPosition(changeAlpha: true)
        }

        setupDragDetectors()
        updateCursorScreenFollowTimer()
        TemporaryFileStorageService.shared.cleanupOrphanedTempFiles()
        ScreenshotManager.shared.start()
        ClipboardManager.shared.startMonitoring()
        InputSourceManager.shared.start()
        KvmManager.shared.startIfEnabled()
        LocalLiveActivityServer.shared.startIfEnabled()
        GitHubCiMonitorManager.shared.startIfEnabled()
        CodingAgentMonitorManager.shared.startIfEnabled()
        AiEdgeHudController.shared.start()
        QuickNotesManager.shared.start()
        DownloadCenter.shared.start()
        SystemAnomalyMonitorManager.shared.startIfEnabled()
        LingYuUpdateManager.shared.checkOnLaunchIfNeeded()

        let powerOffObs = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                KvmManager.shared.notifyShutdownToRemoteIfControlled()
                KvmManager.shared.stopSynchronously()
            }
        }
        let sleepObs = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                AiQuotaManager.shared.setPollingSuspended(true)
                KvmManager.shared.releaseControlForSystemSleepOrLock()
                WindowCenterManager.shared.cancelSelection()
                if ScreenRecorderManager.shared.isActiveRecording {
                    ScreenRecorderManager.shared.stopSynchronouslyOnTerminate()
                }
            }
        }
        let wakeObs = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let lockedNow = BoringNotchSkyLightWindow.isSystemScreenLocked
                if !lockedNow && self.isScreenLocked {
                    self.isScreenLocked = false
                }
                self.adjustWindowPosition(changeAlpha: false)
                if !lockedNow {
                    self.disableSkyLightOnAllWindows()
                }
                self.window?.orderFrontRegardless()
                self.windows.values.forEach { $0.orderFrontRegardless() }
                self.setupDragDetectors()
                if !self.isScreenLocked { AiQuotaManager.shared.setPollingSuspended(false) }
                KvmManager.shared.handleSystemWake()
                QuickTransferManager.shared.refreshNetworkStateIfRunning()
            }
        }
        let activeSpaceObs = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                guard !self.isScreenLocked && !BoringNotchSkyLightWindow.isSystemScreenLocked else { return }
                if Defaults[.showOnAllDisplays] {
                    self.windows.values.forEach { win in
                        (win as? BoringNotchSkyLightWindow)?.ensureUserSpaceMembership(isScreenLocked: false)
                    }
                } else {
                    (self.window as? BoringNotchSkyLightWindow)?.ensureUserSpaceMembership(isScreenLocked: false)
                }
            }
        }
        workspaceObservers.append(contentsOf: [powerOffObs, sleepObs, wakeObs, activeSpaceObs])

        if coordinator.firstLaunch {
            DispatchQueue.main.async {
                self.showOnboardingWindow()
            }
            playWelcomeSound()
        } else if MusicManager.shared.isNowPlayingDeprecated
            && Defaults[.mediaController] == .nowPlaying
        {
            DispatchQueue.main.async {
                self.showOnboardingWindow(step: .musicPermission)
            }
        }

        previousScreens = NSScreen.screens
    }

    func playWelcomeSound() {
        let audioPlayer = AudioPlayer()
        audioPlayer.play(fileName: "boring", fileExtension: "m4a")
    }

    func deviceHasNotch() -> Bool {
        if #available(macOS 12.0, *) {
            for screen in NSScreen.screens {
                if screen.safeAreaInsets.top > 0 {
                    return true
                }
            }
        }
        return false
    }

    func showOnboardingWindow(step: OnboardingStep = .welcome) {
        if onboardingWindowController == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 400, height: 600),
                styleMask: [.titled, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            window.center()
            window.title = "Onboarding"
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.contentView = NSHostingView(
                rootView: OnboardingView(
                    step: step,
                    onFinish: {
                        window.orderOut(nil)
//                        NSApp.setActivationPolicy(.accessory)
                        window.close()
                        NSApp.deactivate()
                    },
                    onOpenSettings: {
                        window.close()
                        SettingsWindowController.shared.showWindow()
                    }
                ))
            window.isRestorable = false
            window.identifier = NSUserInterfaceItemIdentifier("OnboardingWindow")

            onboardingWindowController = NSWindowController(window: window)
        }

//        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        onboardingWindowController?.window?.makeKeyAndOrderFront(nil)
        onboardingWindowController?.window?.orderFrontRegardless()
    }
}

extension Notification.Name {
    static let selectedScreenChanged = Notification.Name("SelectedScreenChanged")
    static let notchHeightChanged = Notification.Name("NotchHeightChanged")
    static let showOnAllDisplaysChanged = Notification.Name("showOnAllDisplaysChanged")
    static let multiDisplayModeChanged = Notification.Name("multiDisplayModeChanged")
    static let automaticallySwitchDisplayChanged = Notification.Name("automaticallySwitchDisplayChanged")
    static let expandedDragDetectionChanged = Notification.Name("expandedDragDetectionChanged")
    static let openNotchForTranslation = Notification.Name("openNotchForTranslation")
}

extension CGRect: @retroactive Hashable {
    public func hash(into hasher: inout Hasher) {
        hasher.combine(origin.x)
        hasher.combine(origin.y)
        hasher.combine(size.width)
        hasher.combine(size.height)
    }

    public static func == (lhs: CGRect, rhs: CGRect) -> Bool {
        return lhs.origin == rhs.origin && lhs.size == rhs.size
    }
}
