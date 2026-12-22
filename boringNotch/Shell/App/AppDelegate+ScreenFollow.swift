import AVFoundation
import Combine
import Defaults
import KeyboardShortcuts
import SwiftUI

extension AppDelegate {
    // MARK: - Phase 3: Multi-Screen Cursor Auto-Follow (250ms Debounce, Window Reuse, Zero Single-Screen Overhead)

    @MainActor
    func stopCursorScreenFollowTimer() {
        cursorFollowTimer?.invalidate()
        cursorFollowTimer = nil
        pendingFollowScreenUUID = nil
        pendingFollowSince = nil
    }

    @MainActor
    func updateCursorScreenFollowTimer() {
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
    func evaluateCursorScreenFollow() {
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
    func migrateSingleWindow(_ win: NSWindow, to targetScreen: NSScreen, uuid: String) {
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
}
