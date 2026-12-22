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
    private var statusItem: NSStatusItem?
    private var menuObservation: AnyCancellable?

    // Control Center can temporarily hide an item. Its visibility notification
    // must never write back into the user's preference.
    private func updateMenuBar(_ enabled: Bool) {
        guard enabled else {
            if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
            statusItem = nil
            return
        }
        guard statusItem == nil else {
            statusItem?.isVisible = true
            return
        }
        // Clear legacy SwiftUI MenuBarExtra (`Item-0`) hidden flags before creating NSStatusItem,
        // otherwise macOS 26 Control Center immediately parks the new item off-screen (`x = -1`).
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: "NSStatusItem Visible Item-0")
        defaults.removeObject(forKey: "NSStatusItem VisibleCC Item-0")
        defaults.removeObject(forKey: "NSStatusItem Preferred Position Item-0")
        defaults.set(true, forKey: "NSStatusItem Visible LingYuMenu")
        defaults.set(true, forKey: "NSStatusItem VisibleCC LingYuMenu")

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.autosaveName = "LingYuMenu"
        let icon = NSImage(named: "LingYuMenu") ?? NSImage(systemSymbolName: "sparkle", accessibilityDescription: "灵屿")
        icon?.isTemplate = true
        icon?.size = NSSize(width: 18, height: 18)
        item.button?.image = icon
        item.button?.imagePosition = .imageOnly
        item.button?.toolTip = "灵屿"
        item.button?.setAccessibilityLabel("灵屿")
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector, key: String = "") {
            menu.addItem(withTitle: title, action: action, keyEquivalent: key).target = self
        }
        add("AI 用量统计", #selector(showUsage))
        add("下载中心", #selector(showDownloads))
        add("文件操作链", #selector(showChains))
        menu.addItem(.separator())
        add("偏好设置…", #selector(showPreferences), key: ",")
        add("点选窗口居中", #selector(centerWindow))
        add("性能与诊断", #selector(showPerformance))
        add("检查更新…", #selector(checkUpdates))
        menu.addItem(.separator())
        add("重启灵屿", #selector(restartLingYu))
        add("退出灵屿", #selector(quitAction), key: "q")
        item.menu = menu
        statusItem = item
        item.isVisible = true
    }

    @objc private func showUsage() { AiUsageStatisticsWindowController.shared.showWindow() }
    @objc private func showDownloads() { FileWorkspace.show() }
    @objc private func showChains() {
        FileWorkspace.show()
        FileChains.shared.tab = 1
    }
    @objc private func showPreferences() { SettingsWindowController.shared.showWindow() }
    @objc private func centerWindow() { DispatchQueue.main.async { WindowCenterManager.shared.startWindowSelection() } }
    @objc private func showPerformance() { SettingsWindowController.shared.showWindow(tab: "Performance") }
    @objc private func checkUpdates() {
        guard !LingYuUpdateManager.shared.isChecking else { return }
        Task { await LingYuUpdateManager.shared.checkForUpdates(interactive: true) }
    }
    @objc private func restartLingYu() { ApplicationRelauncher.restart() }

    var windows: [String: NSWindow] = [:] // UUID -> NSWindow
    var viewModels: [String: BoringViewModel] = [:] // UUID -> BoringViewModel
    var window: NSWindow?
    let vm: BoringViewModel = .init()
    @ObservedObject var coordinator = BoringViewCoordinator.shared
    var quickShareService = QuickShareService.shared
    var whatsNewWindow: NSWindow?
    var timer: Timer?
    var closeNotchTask: Task<Void, Never>?
    private var previousScreens: [NSScreen]?
    private var screenChangeDebounceWorkItem: DispatchWorkItem?
    private var onboardingWindowController: NSWindowController?
    private var screenLockedObserver: Any?
    private var screenUnlockedObserver: Any?
    private var isScreenLocked: Bool = false
    private var windowScreenDidChangeObservers: [ObjectIdentifier: NSObjectProtocol] = [:]
    private var workspaceObservers: [NSObjectProtocol] = []
    private var dragDetectors: [String: DragDetector] = [:] // UUID -> DragDetector
    private var expandedSizeObservation: AnyCancellable?
    private var cursorFollowTimer: Timer?
    private var pendingFollowScreenUUID: String?
    private var pendingFollowSince: Date?
    private var isMigratingScreen: Bool = false

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first, url.scheme?.lowercased() == "lingyu" else { return }
        let target = (url.host ?? "").lowercased()
        Task { @MainActor in
            if target == "ai-quota" || target == "ai-billing" {
                Defaults[.aiQuotaEnabled] = true
                AiQuotaManager.shared.activeDeckSubMode = .aiQuota
                AiQuotaManager.shared.deckViewMode = (target == "ai-billing") ? .billing : .rings
                BoringViewCoordinator.shared.currentView = .mediaDeck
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
                viewModel.open()
                if target == "ai-billing" {
                    await AiQuotaManager.shared.refreshBilling(forceRescan: false)
                } else {
                    await AiQuotaManager.shared.refreshNow(force: false)
                }
            }
        }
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
    private func enableSkyLightOnAllWindows() {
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
    private func disableSkyLightOnAllWindows() {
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

    private func cleanupWindows(shouldInvert: Bool = false) {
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

    private func cleanupDragDetectors() {
        dragDetectors.values.forEach { detector in
            detector.stopMonitoring()
        }
        dragDetectors.removeAll()
    }

    private func setupDragDetectors() {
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

    private func setupDragDetectorForScreen(_ screen: NSScreen) {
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

    private func handleDragEntersNotchRegion(onScreenUUID uuid: String) {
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

    private func createBoringNotchWindow(for screen: NSScreen, with viewModel: BoringViewModel) -> NSWindow {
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
    private func positionWindow(_ window: NSWindow, on screen: NSScreen, changeAlpha: Bool = false) {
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

    // MARK: - Phase 3: Multi-Screen Cursor Auto-Follow (250ms Debounce, Window Reuse, Zero Single-Screen Overhead)

    @MainActor
    private func stopCursorScreenFollowTimer() {
        cursorFollowTimer?.invalidate()
        cursorFollowTimer = nil
        pendingFollowScreenUUID = nil
        pendingFollowSince = nil
    }

    @MainActor
    private func updateCursorScreenFollowTimer() {
        let shouldRun = Defaults[.multiDisplayMode] == .followCursor
            && !Defaults[.showOnAllDisplays]
            && !isScreenLocked
            && NSScreen.screens.count > 1

        if !shouldRun {
            stopCursorScreenFollowTimer()
            return
        }

        guard cursorFollowTimer == nil else { return }
        cursorFollowTimer = Timer.scheduledTimer(withTimeInterval: 0.125, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.evaluateCursorScreenFollow()
            }
        }
    }

    @MainActor
    private func evaluateCursorScreenFollow() {
        guard Defaults[.multiDisplayMode] == .followCursor,
              !Defaults[.showOnAllDisplays],
              !isScreenLocked,
              !isMigratingScreen,
              NSScreen.screens.count > 1,
              vm.notchState == .closed,
              !vm.anyDropZoneTargeting,
              !vm.generalDropTargeting,
              !ScreenRecorderManager.shared.isActiveRecording,
              !KvmManager.shared.isActiveSession,
              (NSEvent.pressedMouseButtons & 1) == 0,
              let win = window
        else {
            pendingFollowScreenUUID = nil
            pendingFollowSince = nil
            return
        }

        let mousePt = NSEvent.mouseLocation
        guard let targetScreen = NSScreen.screens.first(where: { $0.frame.contains(mousePt) }),
              let targetUUID = targetScreen.displayUUID
        else { return }

        if targetUUID == coordinator.selectedScreenUUID {
            pendingFollowScreenUUID = nil
            pendingFollowSince = nil
            return
        }

        let now = Date()
        if pendingFollowScreenUUID != targetUUID {
            pendingFollowScreenUUID = targetUUID
            pendingFollowSince = now
            return
        }

        guard let since = pendingFollowSince, now.timeIntervalSince(since) >= 0.25 else { return }
        pendingFollowScreenUUID = nil
        pendingFollowSince = nil
        migrateSingleWindow(win, to: targetScreen, uuid: targetUUID)
    }

    @MainActor
    private func migrateSingleWindow(_ win: NSWindow, to targetScreen: NSScreen, uuid: String) {
        isMigratingScreen = true
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.09
            win.animator().alphaValue = 0.0
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.coordinator.selectedScreenUUID = uuid
                self.vm.screenUUID = uuid
                self.vm.notchSize = getClosedNotchSize(screenUUID: uuid)
                self.positionWindow(win, on: targetScreen, changeAlpha: false)
                if self.vm.notchState == .closed {
                    self.vm.close()
                }
                self.setupDragDetectors()
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.16
                    win.animator().alphaValue = 1.0
                }, completionHandler: { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.isMigratingScreen = false
                    }
                })
            }
        })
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

    @objc func togglePopover(_ sender: Any?) {
        if window?.isVisible == true {
            window?.orderOut(nil)
        } else {
            window?.orderFrontRegardless()
        }
    }

    @objc func showMenu() {
        statusItem?.menu?.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    @objc func quitAction() {
        NSApplication.shared.terminate(self)
    }

    private func showOnboardingWindow(step: OnboardingStep = .welcome) {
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
