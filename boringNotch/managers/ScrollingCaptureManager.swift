//
//  ScrollingCaptureManager.swift
//  boringNotch
//
//  Dual-mode (Auto-Scroll + Seamless Manual Handover) Scrolling Screenshot with
//  automatic sticky header/footer anti-ghosting, row-fingerprint + 2D RGB SAD stitching,
//  live side preview strip, and direct ingestion into ScreenshotManager gallery & clipboard.
//

import AppKit
import Combine
import CoreGraphics
import Defaults
import Foundation
import ImageIO
import ScreenCaptureKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Main Scrolling Capture Manager

@MainActor
final class ScrollingCaptureManager: ObservableObject {
    static let shared = ScrollingCaptureManager()

    @Published private(set) var isActive: Bool = false

    private var pickerPanel: ScrollingKeyablePanel?
    private var borderPanel: ScrollingNonActivatingPanel?
    private var controlPanel: ScrollingNonActivatingPanel?
    private var previewPanel: ScrollingNonActivatingPanel?
    private var sessionState = ScrollingCaptureSessionState()
    private var captureTask: Task<Void, Never>?
    private var stitcher: ScrollingImageStitcher?
    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?
    private var anchorMouseAppKit: NSPoint = .zero
    private var hasAnchorMouse: Bool = false
    private var autoScrollDesired: Bool = true
    private var needsInitialWarp: Bool = true
    private var isFinishing: Bool = false
    private weak var previousFrontApp: NSRunningApplication?

    private init() {}

    func toggleFromShortcut() {
        if isActive {
            if sessionState.frameCount > 0 && !isFinishing {
                finishAndSave()
            } else {
                cancelSession()
            }
        } else {
            startFlow()
        }
    }

    func startFlow() {
        guard !isActive else { return }

        if !CGPreflightScreenCaptureAccess() {
            let granted = CGRequestScreenCaptureAccess()
            if !granted {
                return
            }
        }

        // Capture the user's current foreground app BEFORE our picker steals activation
        let front = NSWorkspace.shared.frontmostApplication
        previousFrontApp = (front?.processIdentifier == ProcessInfo.processInfo.processIdentifier) ? nil : front

        isActive = true
        isFinishing = false
        NotificationCenter.default.post(name: .closeNotchForRecording, object: nil)

        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(220))
            guard let self, self.isActive else { return }
            self.presentRegionPicker()
        }
    }

    func cancelSession() {
        captureTask?.cancel()
        captureTask = nil
        teardownOverlays()
        stitcher = nil
        previousFrontApp = nil
        isFinishing = false
        isActive = false
    }

    func toggleAutoScroll() {
        guard !isFinishing else { return }
        autoScrollDesired.toggle()
        sessionState.isAutoScrolling = autoScrollDesired
        if autoScrollDesired {
            hasAnchorMouse = false
            needsInitialWarp = true
            previousFrontApp?.activate(options: [])
            sessionState.statusText = "继续自动滚动…"
        } else {
            sessionState.statusText = "手动滚动页面 · 滚完点完成"
        }
    }

    func finishAndSave() {
        guard isActive, !isFinishing else { return }
        isFinishing = true
        captureTask?.cancel()
        captureTask = nil
        sessionState.isSaving = true
        sessionState.statusText = "正在生成无损长图…"

        let activeStitcher = stitcher
        Task { @MainActor [weak self] in
            let rendered = await Task.detached(priority: .userInitiated) {
                activeStitcher?.renderFinalPNG()
            }.value
            guard let self else { return }
            self.teardownOverlays()
            self.stitcher = nil
            self.previousFrontApp = nil
            self.isFinishing = false
            self.isActive = false

            guard let rendered else { return }
            _ = await ScreenshotManager.shared.ingestGeneratedPNG(
                rendered.data,
                prefix: "长截图",
                alwaysCopyToClipboard: true
            )
        }
    }

    // MARK: - Step 1: Region Picker

    private func presentRegionPicker() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else {
            cancelSession()
            return
        }

        if previousFrontApp == nil {
            let front = NSWorkspace.shared.frontmostApplication
            if front?.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                previousFrontApp = front
            }
        }

        let panel = ScrollingKeyablePanel(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .screenSaver
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let view = ScrollingRegionPickerView(
            frame: NSRect(origin: .zero, size: screen.frame.size),
            backingScale: screen.backingScaleFactor
        ) { [weak self] localFlippedRect in
            Task { @MainActor in
                guard let self else { return }
                self.pickerPanel?.orderOut(nil)
                self.pickerPanel?.close()
                self.pickerPanel = nil

                guard let rect = localFlippedRect else {
                    self.previousFrontApp?.activate(options: [])
                    self.cancelSession()
                    return
                }
                // Restore focus to the user's target app immediately so synthetic/manual scroll reaches it cleanly
                self.previousFrontApp?.activate(options: [])
                self.beginScrollingCapture(on: screen, localFlippedRect: rect)
            }
        }
        panel.contentView = view
        pickerPanel = panel
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(view)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - Step 2: Live Stitching + Dual-Mode Scroll Loop

    private func beginScrollingCapture(on screen: NSScreen, localFlippedRect: CGRect) {
        let screenFrame = screen.frame
        let primaryHeight = NSScreen.screens.first(where: { abs($0.frame.origin.x) < 1 && abs($0.frame.origin.y) < 1 })?.frame.height
            ?? NSScreen.main?.frame.height
            ?? screenFrame.height

        // Convert local flipped (top-left on screen) to AppKit global (bottom-left)
        let appKitRect = CGRect(
            x: screenFrame.origin.x + localFlippedRect.origin.x,
            y: screenFrame.maxY - localFlippedRect.maxY,
            width: localFlippedRect.width,
            height: localFlippedRect.height
        )

        // Probe points inside selection (center -> lower-center -> left-center -> right-center)
        // in case dead-center lands on a non-scrollable element (chart, video, sticky widget)
        let probeFractions: [(CGFloat, CGFloat)] = [
            (0.50, 0.50),
            (0.50, 0.72),
            (0.28, 0.55),
            (0.72, 0.55)
        ]
        func quartzProbePoint(index: Int) -> CGPoint {
            let (fx, fy) = probeFractions[index % probeFractions.count]
            let ax = appKitRect.minX + appKitRect.width * fx
            let ay = appKitRect.maxY - appKitRect.height * fy
            return CGPoint(x: ax, y: primaryHeight - ay)
        }

        // Scale smooth pixel scroll to ~30% of selection height so every frame keeps ~65%+ overlap
        var adaptiveScrollPixels: Double = min(240.0, max(96.0, Double(appKitRect.height) * 0.30))

        sessionState = ScrollingCaptureSessionState()
        stitcher = ScrollingImageStitcher()
        hasAnchorMouse = false
        autoScrollDesired = true
        needsInitialWarp = true

        showLiveOverlays(appKitSelection: appKitRect, on: screen)
        installKeyMonitors()

        captureTask = Task { [weak self] in
            guard let self else { return }

            // Resolve ScreenCaptureKit display & filter (excluding our own app so overlays never pollute frames!)
            guard let scContext = await self.buildScreenCaptureContext(for: screen, localFlippedRect: localFlippedRect) else {
                await MainActor.run {
                    self.sessionState.statusText = "无法获取屏幕捕获上下文"
                }
                try? await Task.sleep(for: .milliseconds(900))
                await MainActor.run { self.cancelSession() }
                return
            }

            let mainAxReady = AXIsProcessTrusted() || CGPreflightPostEventAccess()
            let xpcAxReady = mainAxReady ? true : await XPCHelperClient.shared.isAccessibilityAuthorized()
            let canAutoScroll = mainAxReady || xpcAxReady
            await MainActor.run {
                if !canAutoScroll {
                    self.autoScrollDesired = false
                    self.sessionState.isAutoScrolling = false
                    self.sessionState.statusText = "手动滚轮滚动 · 滚完点完成"
                } else {
                    self.autoScrollDesired = true
                    self.sessionState.isAutoScrolling = true
                    self.sessionState.statusText = "自动滚动中 · 动鼠标可切手动"
                }
            }

            // Let target app regain focus and picker fully disappear before Frame 0
            try? await Task.sleep(for: .milliseconds(160))

            var probeIndex = 0
            var initialAutoStalls = 0
            var scrollSign: Int32 = -1 // negative = scroll downward on macOS
            var flippedSignOnce = false

            while !Task.isCancelled {
                // Capture current frame
                guard let cgImage = try? await SCScreenshotManager.captureImage(
                    contentFilter: scContext.filter,
                    configuration: scContext.config
                ) else {
                    try? await Task.sleep(for: .milliseconds(160))
                    continue
                }

                // Stitch on background thread
                guard let activeStitcher = await MainActor.run(body: { self.stitcher }) else { break }
                let stepResult: (outcome: StitchStepOutcome, totalH: Int, frames: Int, bodyH: Int, stickyTop: Int, stickyBottom: Int, streak: Int, preview: NSImage?) =
                    await Task.detached(priority: .userInitiated) {
                        let outcome = activeStitcher.appendFrame(cgImage)
                        let preview: NSImage?
                        switch outcome {
                        case .initialFrame, .stitched, .reachedLimit:
                            preview = activeStitcher.renderPreviewImage(targetWidth: 88, maxHeight: 310)
                        case .identical, .scrolledBackward, .misaligned:
                            preview = nil
                        }
                        return (
                            outcome,
                            activeStitcher.estimatedOutputHeight,
                            activeStitcher.frameCount,
                            activeStitcher.currentBodyHeight,
                            activeStitcher.stickyTop,
                            activeStitcher.stickyBottom,
                            activeStitcher.unchangedStreak,
                            preview
                        )
                    }.value

                guard !Task.isCancelled else { break }

                var shouldAutoFinish = false
                await MainActor.run {
                    self.sessionState.stitchedPixelHeight = stepResult.totalH
                    self.sessionState.frameCount = stepResult.frames
                    if let p = stepResult.preview {
                        self.sessionState.previewImage = p
                    }
                    if stepResult.stickyTop > 0 || stepResult.stickyBottom > 0 {
                        self.sessionState.stickyHint = "已防吸顶重影"
                    }

                    switch stepResult.outcome {
                    case .reachedLimit:
                        self.sessionState.statusText = "已达最大高度，自动保存…"
                        shouldAutoFinish = true
                    case .identical:
                        // CRITICAL: Only auto-finish when at least 2 frames have actually been stitched!
                        // Never auto-finish a 1-frame capture into a normal screenshot.
                        if self.autoScrollDesired && stepResult.frames >= 2 && stepResult.streak >= 4 {
                            self.sessionState.statusText = "已滚到底部，自动完成…"
                            shouldAutoFinish = true
                        }
                    case .stitched(let addedRows):
                        let ratio = Double(addedRows) / Double(max(1, stepResult.bodyH))
                        if ratio < 0.12 {
                            adaptiveScrollPixels = min(320.0, adaptiveScrollPixels * 1.32)
                        } else if ratio > 0.50 {
                            adaptiveScrollPixels = max(72.0, adaptiveScrollPixels * 0.72)
                        }
                        if !self.autoScrollDesired {
                            self.sessionState.statusText = "手动滚动拼接中 · 滚完点完成"
                        } else {
                            self.sessionState.statusText = "自动滚动拼接中 · 动鼠标可切手动"
                        }
                    case .scrolledBackward:
                        if !self.autoScrollDesired {
                            self.sessionState.statusText = "请向下滚动页面 · 滚完点完成"
                        }
                    case .misaligned:
                        if !self.autoScrollDesired {
                            self.sessionState.statusText = "滚动稍快 · 请放慢滚轮速度"
                        } else {
                            // Dial down auto-scroll step if a burst jumped too far
                            adaptiveScrollPixels = max(64.0, adaptiveScrollPixels * 0.68)
                        }
                    case .initialFrame:
                        break
                    }
                }

                if shouldAutoFinish {
                    try? await Task.sleep(for: .milliseconds(180))
                    await MainActor.run { self.finishAndSave() }
                    break
                }

                let wantAuto = await MainActor.run { self.autoScrollDesired }
                if wantAuto {
                    // If auto-scroll moved the page UPWARD (e.g. third-party scroll reverser like Mos/LinearMouse),
                    // flip scroll direction once and retry!
                    if case .scrolledBackward = stepResult.outcome, !flippedSignOnce {
                        flippedSignOnce = true
                        scrollSign = -scrollSign
                    }

                    // If we still only have Frame 1 and page hasn't moved, rotate probe points & re-focus target app.
                    // If still stalled after 5 attempts, hand over cleanly to Manual Mode instead of saving 1 frame!
                    if case .identical = stepResult.outcome, stepResult.frames <= 1 {
                        initialAutoStalls += 1
                        if initialAutoStalls >= 5 {
                            await MainActor.run {
                                self.autoScrollDesired = false
                                self.sessionState.isAutoScrolling = false
                                self.sessionState.statusText = "请手动滚轮向下滚动 · 滚完点完成"
                            }
                            try? await Task.sleep(for: .milliseconds(150))
                            continue
                        } else {
                            probeIndex += 1
                            await MainActor.run {
                                self.needsInitialWarp = true
                                self.hasAnchorMouse = false
                                self.previousFrontApp?.activate(options: [])
                                self.sessionState.statusText = "尝试定位可滚动区域…"
                            }
                        }
                    } else if case .stitched = stepResult.outcome {
                        initialAutoStalls = 0
                    }

                    // If user moved mouse significantly after our initial anchor, hand over cleanly to manual mode!
                    let movedManually = await MainActor.run { () -> Bool in
                        guard self.hasAnchorMouse else { return false }
                        let cur = NSEvent.mouseLocation
                        let dist = hypot(cur.x - self.anchorMouseAppKit.x, cur.y - self.anchorMouseAppKit.y)
                        if dist > 34 {
                            self.autoScrollDesired = false
                            self.sessionState.isAutoScrolling = false
                            self.sessionState.statusText = "已切手动滚动 · 滚完点完成"
                            return true
                        }
                        return false
                    }

                    if !movedManually {
                        let shouldWarp = await MainActor.run { self.needsInitialWarp }
                        let targetPt = quartzProbePoint(index: probeIndex)
                        let pxDelta = Int32(round(adaptiveScrollPixels)) * scrollSign
                        let scrolled = await self.dispatchSmoothScroll(
                            quartzPoint: targetPt,
                            pixelDelta: pxDelta,
                            moveCursor: shouldWarp
                        )
                        if shouldWarp && scrolled {
                            await MainActor.run {
                                self.needsInitialWarp = false
                                self.anchorMouseAppKit = NSEvent.mouseLocation
                                self.hasAnchorMouse = true
                            }
                        } else if !scrolled {
                            await MainActor.run {
                                self.autoScrollDesired = false
                                self.sessionState.isAutoScrolling = false
                                self.sessionState.statusText = "手动滚轮滚动 · 滚完点完成"
                            }
                        }
                        // Allow browser/Electron smooth-scroll easing to settle completely before capturing next frame
                        try? await Task.sleep(for: .milliseconds(310))
                        continue
                    }
                }

                // Manual scroll polling cadence (responsive enough for trackpad/wheel)
                try? await Task.sleep(for: .milliseconds(130))
            }
        }
    }

    /// Dispatches smooth pixel-unit scroll pulses with zero local-event suppression interval.
    /// Prefers direct in-process CGEvent injection (matching KvmManager's proven path) when trusted,
    /// falling back to the unsandboxed XPC helper otherwise.
    private nonisolated func dispatchSmoothScroll(quartzPoint: CGPoint, pixelDelta: Int32, moveCursor: Bool) async -> Bool {
        if AXIsProcessTrusted() || CGPreflightPostEventAccess() {
            return await Task.detached(priority: .userInteractive) {
                let src = CGEventSource(stateID: .hidSystemState)
                src?.localEventsSuppressionInterval = 0.0

                if moveCursor {
                    CGWarpMouseCursorPosition(quartzPoint)
                    CGAssociateMouseAndMouseCursorPosition(1)
                    if let moveEv = CGEvent(
                        mouseEventSource: src,
                        mouseType: .mouseMoved,
                        mouseCursorPosition: quartzPoint,
                        mouseButton: .left
                    ) {
                        moveEv.post(tap: .cghidEventTap)
                    }
                    usleep(30_000)
                }

                let total = Int(pixelDelta)
                guard total != 0 else { return true }
                let sign = total < 0 ? -1 : 1
                var remaining = abs(total)
                while remaining > 0 {
                    let step = min(28, remaining) * sign
                    remaining -= abs(step)
                    if let ev = CGEvent(
                        scrollWheelEvent2Source: src,
                        units: .pixel,
                        wheelCount: 1,
                        wheel1: Int32(step),
                        wheel2: 0,
                        wheel3: 0
                    ) {
                        ev.location = quartzPoint
                        ev.post(tap: .cghidEventTap)
                    }
                    if remaining > 0 {
                        usleep(12_000)
                    }
                }
                return true
            }.value
        }

        return await XPCHelperClient.shared.sendSmoothScrollWheel(
            screenX: Double(quartzPoint.x),
            screenY: Double(quartzPoint.y),
            deltaLines: pixelDelta,
            moveCursor: moveCursor
        )
    }

    private func buildScreenCaptureContext(for screen: NSScreen, localFlippedRect: CGRect) async -> (filter: SCContentFilter, config: SCStreamConfiguration)? {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else {
            return nil
        }
        let targetDisplayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        let display = content.displays.first(where: { $0.displayID == targetDisplayID }) ?? content.displays.first
        guard let display else { return nil }

        // Preserve normal app windows (especially Settings) while excluding floating overlays.
        let floating = Set(NSApp.windows.filter { $0.level != .normal || $0 is ScrollingNonActivatingPanel }.map(\.windowNumber))
        let excluded = content.windows.filter { floating.contains(Int($0.windowID)) }
        let filter = SCContentFilter(display: display, excludingWindows: excluded)

        let scale = screen.backingScaleFactor
        let config = SCStreamConfiguration()
        config.sourceRect = localFlippedRect
        config.width = max(32, Int(round(localFlippedRect.width * scale)))
        config.height = max(32, Int(round(localFlippedRect.height * scale)))
        config.showsCursor = false
        config.scalesToFit = true
        return (filter, config)
    }

    // MARK: - Live Overlays & Key Monitors

    private func showLiveOverlays(appKitSelection: CGRect, on screen: NSScreen) {
        let vis = screen.visibleFrame

        // 1. Click-through glowing border frame around selection
        let borderRect = appKitSelection.insetBy(dx: -4, dy: -4)
        let bp = ScrollingNonActivatingPanel(
            contentRect: borderRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        bp.isOpaque = false
        bp.backgroundColor = .clear
        bp.hasShadow = false
        bp.ignoresMouseEvents = true
        bp.level = .statusBar + 2
        bp.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        bp.sharingType = .none
        bp.contentView = ScrollingBorderFrameView(frame: NSRect(origin: .zero, size: borderRect.size))
        bp.orderFrontRegardless()
        borderPanel = bp

        // 2. Floating interactive control bar (below selection, or above if near bottom edge)
        let barW: CGFloat = 456
        let barH: CGFloat = 54
        var barX = appKitSelection.midX - barW / 2
        barX = min(max(barX, vis.minX + 8), max(vis.minX + 8, vis.maxX - barW - 8))
        var barY = appKitSelection.minY - barH - 6
        if barY < vis.minY + 6 {
            barY = min(vis.maxY - barH - 6, appKitSelection.maxY + 6)
        }

        let cp = ScrollingNonActivatingPanel(
            contentRect: NSRect(x: barX, y: barY, width: barW, height: barH),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        cp.isOpaque = false
        cp.backgroundColor = .clear
        cp.hasShadow = false
        cp.ignoresMouseEvents = false
        cp.level = .statusBar + 4
        cp.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        cp.sharingType = .none
        cp.contentView = NSHostingView(
            rootView: ScrollingCaptureControlBarView(
                state: sessionState,
                onToggleAuto: { [weak self] in self?.toggleAutoScroll() },
                onFinish: { [weak self] in self?.finishAndSave() },
                onCancel: { [weak self] in self?.cancelSession() }
            )
        )
        cp.orderFrontRegardless()
        controlPanel = cp

        // 3. Mini live preview strip (to the right of selection, or left if tight)
        let prevW: CGFloat = 114
        let prevH: CGFloat = min(350, max(160, appKitSelection.height))
        var prevX = appKitSelection.maxX + 10
        if prevX + prevW > vis.maxX - 6 {
            prevX = max(vis.minX + 6, appKitSelection.minX - prevW - 10)
        }
        let prevY = min(max(appKitSelection.maxY - prevH, vis.minY + 8), max(vis.minY + 8, vis.maxY - prevH - 8))

        let pp = ScrollingNonActivatingPanel(
            contentRect: NSRect(x: prevX, y: prevY, width: prevW, height: prevH),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        pp.isOpaque = false
        pp.backgroundColor = .clear
        pp.hasShadow = false
        pp.ignoresMouseEvents = true
        pp.level = .statusBar + 3
        pp.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        pp.sharingType = .none
        pp.contentView = NSHostingView(rootView: ScrollingPreviewStripView(state: sessionState))
        pp.orderFrontRegardless()
        previewPanel = pp
    }

    private func installKeyMonitors() {
        removeKeyMonitors()
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            Task { @MainActor in
                self?.handleControlKey(event.keyCode)
            }
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 || event.keyCode == 36 || event.keyCode == 76 || event.keyCode == 49 {
                Task { @MainActor in
                    self?.handleControlKey(event.keyCode)
                }
                return nil
            }
            return event
        }
    }

    private func handleControlKey(_ keyCode: UInt16) {
        guard isActive else { return }
        switch keyCode {
        case 53: // Esc
            cancelSession()
        case 36, 76: // Return / Enter
            if sessionState.frameCount > 0 {
                finishAndSave()
            }
        case 49: // Space
            toggleAutoScroll()
        default:
            break
        }
    }

    private func removeKeyMonitors() {
        if let m = globalKeyMonitor {
            NSEvent.removeMonitor(m)
            globalKeyMonitor = nil
        }
        if let m = localKeyMonitor {
            NSEvent.removeMonitor(m)
            localKeyMonitor = nil
        }
    }

    private func teardownOverlays() {
        removeKeyMonitors()
        pickerPanel?.orderOut(nil)
        pickerPanel?.close()
        pickerPanel = nil
        borderPanel?.orderOut(nil)
        borderPanel?.close()
        borderPanel = nil
        controlPanel?.orderOut(nil)
        controlPanel?.close()
        controlPanel = nil
        previewPanel?.orderOut(nil)
        previewPanel?.close()
        previewPanel = nil
    }
}
