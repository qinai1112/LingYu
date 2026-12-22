import AVFoundation
import Combine
import Defaults
import KeyboardShortcuts
import SwiftUI
import SwiftUIIntrospect
import UniformTypeIdentifiers

@MainActor
extension ContentView {
    func doOpen(explicit: Bool = false) {
        guard vm.notchState == .closed else { return }
        coordinator.consumeResultPage(explicit: explicit)
        if screenshotManager.isShowingIngestion {
            screenshotManager.dismissIngestionImmediately()
        }
        absorbOpenTask?.cancel()
        absorbOpenTask = nil

        let performOpen = { [self] in
            withAnimation(openSpring) {
                isAbsorbingSubIsland = false
                vm.open()
            }
            if showFloatingLock && !Defaults[.hasSeenFloatingLockHint] {
                Defaults[.hasSeenFloatingLockHint] = true
                interaction.showFloatingHint("点击顶栏锁图标可固定灵屿，按 Esc 随时收起", duration: 3.6)
            }
        }

        if shouldShowDetachedLyricsSubIsland {
            // Beat 1: detach left lyrics sub-island absorbs smoothly into the main pill before Beat 2 spring open
            withAnimation(.easeIn(duration: 0.095)) {
                isAbsorbingSubIsland = true
            }
            absorbOpenTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(85))
                guard !Task.isCancelled, vm.notchState == .closed else { return }
                performOpen()
            }
        } else {
            performOpen()
        }
    }

    // MARK: - Hover Management (Plan A: Button Hover Suppression + Relaxed Delay + Post-Click Debounce)

    func handleClosedActionButtonHover(_ hovering: Bool) {
        isHoveringClosedActionButton = hovering
        if hovering {
            // Immediately cancel pending hover-open so the user can click quick buttons calmly
            hoverTask?.cancel()
            hoverTask = nil
        } else if isHovering && vm.notchState == .closed && Defaults[.openNotchOnHover] && Date() >= suppressHoverOpenUntil {
            scheduleHoverOpen(delay: max(Defaults[.minimumHoverDuration], 0.48))
        }
    }

    func handleClosedActionButtonClicked() {
        hoverTask?.cancel()
        hoverTask = nil
        suppressHoverOpenUntil = Date().addingTimeInterval(0.60)
    }

    func scheduleHoverOpen(delay: TimeInterval) {
        hoverTask?.cancel()
        let clampedDelay = max(0, delay)
        if clampedDelay <= 0.001 {
            // Respect user's explicit 0s immediate hover-open preference
            NotchInteractionCoordinator.shared.stopHoverCandidateSampling()
            guard vm.notchState == .closed,
                  isHovering,
                  !isHoveringClosedActionButton,
                  Date() >= suppressHoverOpenUntil,
                  !coordinator.sneakPeek.show else { return }
            doOpen()
            return
        }

        NotchInteractionCoordinator.shared.beginHoverCandidateSampling()
        hoverTask = Task {
            try? await Task.sleep(for: .seconds(clampedDelay))
            guard !Task.isCancelled else {
                await MainActor.run { NotchInteractionCoordinator.shared.stopHoverCandidateSampling() }
                return
            }

            // Up to 2 brief stability checks if the user is sweeping horizontally across top bar
            var attempts = 0
            while !Task.isCancelled {
                let decision: NotchHoverIntentDecision? = await MainActor.run {
                    guard self.vm.notchState == .closed,
                          self.isHovering,
                          !self.isHoveringClosedActionButton,
                          Date() >= self.suppressHoverOpenUntil,
                          !self.coordinator.sneakPeek.show else {
                        NotchInteractionCoordinator.shared.stopHoverCandidateSampling()
                        return nil
                    }
                    return NotchInteractionCoordinator.shared.evaluateHoverIntent()
                }
                guard let decision else { return }
                switch decision {
                case .readyToOpen:
                    await MainActor.run {
                        NotchInteractionCoordinator.shared.stopHoverCandidateSampling()
                        guard self.vm.notchState == .closed,
                              self.isHovering,
                              !self.isHoveringClosedActionButton,
                              Date() >= self.suppressHoverOpenUntil,
                              !self.coordinator.sneakPeek.show else { return }
                        self.doOpen()
                    }
                    return
                case .deferForStability(let waitMs):
                    attempts += 1
                    if attempts > 3 {
                        await MainActor.run {
                            NotchInteractionCoordinator.shared.stopHoverCandidateSampling()
                        }
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(waitMs))
                }
            }
        }
    }

    func handleHover(_ hovering: Bool) {
        if coordinator.firstLaunch { return }
        if hovering {
            hoverTask?.cancel()
            hoverTask = nil
            withAnimation(animationSpring) {
                isHovering = true
            }
            
            if vm.notchState == .closed && Defaults[.enableHaptics] {
                haptics.toggle()
            }
            
            guard vm.notchState == .closed,
                  !coordinator.sneakPeek.show,
                  !(recorderManager.isActiveRecording && Defaults[.hideFromScreenRecording]),
                  !isHoveringClosedActionButton,
                  Date() >= suppressHoverOpenUntil,
                  Defaults[.openNotchOnHover] else { return }

            // When collapsed pill contains interactive buttons, relax hover-open delay to ~480ms
            // so moving across the text to reach the right-side button never pops the island prematurely.
            let delay = closedPillHasInteractiveButtons
                ? max(Defaults[.minimumHoverDuration], 0.48)
                : Defaults[.minimumHoverDuration]
            scheduleHoverOpen(delay: delay)
        } else {
            NotchInteractionCoordinator.shared.stopHoverCandidateSampling()
            isHoveringClosedActionButton = false
            if vm.notchState == .closed {
                hoverTask?.cancel()
                hoverTask = nil
                withAnimation(closeSpring) {
                    isHovering = false
                }
            } else {
                // Start unified 200ms leave tolerance once; do not restart if already counting down
                if hoverTask == nil {
                    scheduleOpenAutoClose(delayMs: NotchInteractionCoordinator.unifiedLeaveToleranceMs)
                }
            }
        }
    }

    func scheduleOpenAutoClose(delayMs: Int) {
        hoverTask?.cancel()
        let generation = NotchInteractionCoordinator.shared.openSessionGeneration
        hoverTask = Task {
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard !Task.isCancelled else { return }

            await MainActor.run {
                guard generation == NotchInteractionCoordinator.shared.openSessionGeneration else {
                    self.hoverTask = nil
                    return
                }
                if self.vm.notchState == .open && self.vm.isMouseInsideOpenNotch(margin: 14) {
                    self.hoverTask = nil
                    return
                }
                if !self.canAutoCloseOpenNotch {
                    self.hoverTask = nil
                    return
                }
                withAnimation(self.closeSpring) {
                    self.isHovering = false
                    self.vm.close()
                }
                self.hoverTask = nil
            }
        }
    }

    func reconcileOpenPointerState(delayMs: Int) {
        guard vm.notchState == .open else { return }
        if vm.isMouseInsideOpenNotch(margin: 14) {
            hoverTask?.cancel()
            hoverTask = nil
            if !isHovering {
                withAnimation(animationSpring) {
                    isHovering = true
                }
            }
            return
        }
        if isHovering {
            withAnimation(closeSpring) {
                isHovering = false
            }
        }
        guard canAutoCloseOpenNotch else { return }
        // Start leave tolerance timer once on exit; continued outside movement never extends it
        if hoverTask == nil {
            scheduleOpenAutoClose(delayMs: delayMs)
        }
    }

    func handleOutsideClickWhileOpen() {
        guard vm.notchState == .open else { return }
        guard !interaction.isManualPinned,
              !interaction.isHomeEditMode else { return }
        guard !vm.isMouseInsideOpenNotch(margin: 14) else { return }
        guard !SharingStateManager.shared.preventNotchClose,
              !vm.isBatteryPopoverActive,
              !hasVisiblePopupMenu,
              !NotchInteractionCoordinator.shared.hasActiveImeComposition(),
              !NotchInteractionCoordinator.shared.activeLocks.contains(.musicSliderDrag),
              !NotchInteractionCoordinator.shared.activeLocks.contains(.volumeDrag),
              !NotchInteractionCoordinator.shared.activeLocks.contains(.fileDrag) else { return }
        if hasNotchKeyboardFocus {
            vm.releaseAllKeyboardFocus()
        }
        guard !shouldPreventAutoCloseForTranslation else { return }
        hoverTask?.cancel()
        hoverTask = nil
        withAnimation(closeSpring) {
            isHovering = false
            vm.close()
        }
    }

    func handleEscapeKeyWhileOpen() -> Bool {
        guard vm.notchState == .open else { return false }
        // Let IME candidate composition, popup menus, or active drags handle Esc first
        if NotchInteractionCoordinator.shared.hasActiveImeComposition()
            || hasVisiblePopupMenu
            || SharingStateManager.shared.preventNotchClose
            || (NSEvent.pressedMouseButtons & 1) != 0 {
            return false
        }
        if interaction.isHomeEditMode {
            withAnimation(.spring(response: 0.26, dampingFraction: 0.84)) {
                interaction.setHomeEditMode(false)
            }
            return true
        }
        if hasNotchKeyboardFocus {
            vm.releaseAllKeyboardFocus()
        }
        if interaction.isManualPinned {
            interaction.setManualPinned(false)
        }
        interaction.dismissFloatingHint()
        hoverTask?.cancel()
        hoverTask = nil
        withAnimation(closeSpring) {
            isHovering = false
            vm.close()
        }
        return true
    }

    // MARK: - Gesture Handling

    func handleDownGesture(translation: CGFloat, phase: NSEvent.Phase) {
        guard vm.notchState == .closed else { return }

        if phase == .ended {
            withAnimation(animationSpring) { gestureProgress = .zero }
            return
        }

        withAnimation(animationSpring) {
            gestureProgress = (translation / Defaults[.gestureSensitivity]) * 20
        }

        if translation > Defaults[.gestureSensitivity] {
            if Defaults[.enableHaptics] {
                haptics.toggle()
            }
            withAnimation(animationSpring) {
                gestureProgress = .zero
            }
            doOpen()
        }
    }

    func handleUpGesture(translation: CGFloat, phase: NSEvent.Phase) {
        guard vm.notchState == .open && !vm.isHoveringCalendar else { return }

        withAnimation(animationSpring) {
            gestureProgress = (translation / Defaults[.gestureSensitivity]) * -20
        }

        if phase == .ended {
            withAnimation(animationSpring) {
                gestureProgress = .zero
            }
        }

        if translation > Defaults[.gestureSensitivity] {
            withAnimation(animationSpring) {
                isHovering = false
            }
            if !SharingStateManager.shared.preventNotchClose { 
                gestureProgress = .zero
                vm.close()
            }

            if Defaults[.enableHaptics] {
                haptics.toggle()
            }
        }
    }
}
