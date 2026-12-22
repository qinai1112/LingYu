import AppKit
import ApplicationServices
import Combine
import CryptoKit
import Darwin
import Defaults
import Foundation

extension KvmNetworkAndInputEngine {
    // MARK: - macOS Client Input Injection (When Windows Controls Mac)

    static func computeUnionDisplayBounds() -> CGRect {
        var displayCount: UInt32 = 0
        var displays = [CGDirectDisplayID](repeating: 0, count: 8)
        if CGGetActiveDisplayList(8, &displays, &displayCount) == .success, displayCount > 0 {
            var unionRect = CGDisplayBounds(displays[0])
            for i in 1..<Int(displayCount) {
                unionRect = unionRect.union(CGDisplayBounds(displays[i]))
            }
            return unionRect
        }
        return CGRect(x: 0, y: 0, width: 1920, height: 1080)
    }

    func refreshDisplayBoundsNow() {
        _ = currentUnionDisplayBounds(forceRefresh: true)
    }

    func currentUnionDisplayBounds(forceRefresh: Bool = false) -> CGRect {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        let stale = forceRefresh || (now - cachedBoundsLastRefresh > 3.0)
        let current = cachedUnionBounds
        lock.unlock()
        if !stale { return current }
        let refreshed = Self.computeUnionDisplayBounds()
        lock.lock()
        cachedUnionBounds = refreshed
        cachedBoundsLastRefresh = now
        lock.unlock()
        return refreshed
    }

    func clampToAllDisplays(_ pt: CGPoint) -> CGPoint {
        let unionRect = currentUnionDisplayBounds()
        return CGPoint(
            x: max(unionRect.minX, min(unionRect.maxX - 1, pt.x)),
            y: max(unionRect.minY, min(unionRect.maxY - 1, pt.y))
        )
    }

    func injectMouseMoveAbs(nx: Float, ny: Float) {
        let clampedX = CGFloat(max(0, min(1, nx)))
        let clampedY = CGFloat(max(0, min(1, ny)))
        let bounds = currentUnionDisplayBounds()
        let next = CGPoint(
            x: bounds.minX + clampedX * max(1, bounds.width - 1),
            y: bounds.minY + clampedY * max(1, bounds.height - 1)
        )

        lock.lock()
        let prev = injectedCursorPos
        injectedCursorPos = next
        let btnMask = injectedButtonMask
        let modFlags = injectedModifierFlags
        lock.unlock()

        let evType: CGEventType
        let btn: CGMouseButton
        if (btnMask & 1) != 0 {
            evType = .leftMouseDragged; btn = .left
        } else if (btnMask & 2) != 0 {
            evType = .rightMouseDragged; btn = .right
        } else if (btnMask & 4) != 0 {
            evType = .otherMouseDragged; btn = .center
        } else {
            evType = .mouseMoved; btn = .left
        }

        CGWarpMouseCursorPosition(next)
        if let ev = CGEvent(mouseEventSource: injectEventSource, mouseType: evType, mouseCursorPosition: next, mouseButton: btn) {
            ev.setIntegerValueField(.eventSourceUserData, value: KvmHidMap.syntheticEventTag)
            ev.setDoubleValueField(.mouseEventDeltaX, value: Double(next.x - prev.x))
            ev.setDoubleValueField(.mouseEventDeltaY, value: Double(next.y - prev.y))
            ev.flags = modFlags
            ev.post(tap: .cghidEventTap)
        }
    }

    func injectMouseMoveRel(dx: Float, dy: Float) {
        lock.lock()
        let cur = injectedCursorPos
        let next = clampToAllDisplays(CGPoint(x: cur.x + CGFloat(dx), y: cur.y + CGFloat(dy)))
        injectedCursorPos = next
        let btnMask = injectedButtonMask
        let modFlags = injectedModifierFlags
        lock.unlock()

        let evType: CGEventType
        let btn: CGMouseButton
        if (btnMask & 1) != 0 {
            evType = .leftMouseDragged; btn = .left
        } else if (btnMask & 2) != 0 {
            evType = .rightMouseDragged; btn = .right
        } else if (btnMask & 4) != 0 {
            evType = .otherMouseDragged; btn = .center
        } else {
            evType = .mouseMoved; btn = .left
        }

        CGWarpMouseCursorPosition(next)
        if let ev = CGEvent(mouseEventSource: injectEventSource, mouseType: evType, mouseCursorPosition: next, mouseButton: btn) {
            ev.setIntegerValueField(.eventSourceUserData, value: KvmHidMap.syntheticEventTag)
            ev.setDoubleValueField(.mouseEventDeltaX, value: Double(dx))
            ev.setDoubleValueField(.mouseEventDeltaY, value: Double(dy))
            ev.flags = modFlags
            ev.post(tap: .cghidEventTap)
        }
    }

    func injectMouseButton(button: UInt8, isDown: Bool) {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        let pos = injectedCursorPos
        let bit: UInt32 = 1 << UInt32(min(button, 4))
        if isDown { injectedButtonMask |= bit } else { injectedButtonMask &= ~bit }
        let flags = injectedModifierFlags
        let clickState: Int64
        if isDown {
            let dx = pos.x - lastClickPos.x
            let dy = pos.y - lastClickPos.y
            let nearSameSpot = (dx * dx + dy * dy) <= 36.0
            if button == lastClickButton && (now - lastClickTime) <= 0.45 && nearSameSpot {
                lastClickCount = min(3, lastClickCount + 1)
            } else {
                lastClickCount = 1
            }
            lastClickTime = now
            lastClickPos = pos
            lastClickButton = button
            clickState = lastClickCount
        } else {
            clickState = (button == lastClickButton) ? max(1, lastClickCount) : 1
        }
        lock.unlock()

        let (evType, cgBtn, btnNum): (CGEventType, CGMouseButton, Int64) = {
            switch button {
            case 0: return (isDown ? .leftMouseDown : .leftMouseUp, .left, 0)
            case 1: return (isDown ? .rightMouseDown : .rightMouseUp, .right, 1)
            case 2: return (isDown ? .otherMouseDown : .otherMouseUp, .center, 2)
            case 3: return (isDown ? .otherMouseDown : .otherMouseUp, .center, 3)
            default: return (isDown ? .otherMouseDown : .otherMouseUp, .center, 4)
            }
        }()

        if let ev = CGEvent(mouseEventSource: injectEventSource, mouseType: evType, mouseCursorPosition: pos, mouseButton: cgBtn) {
            ev.setIntegerValueField(.eventSourceUserData, value: KvmHidMap.syntheticEventTag)
            ev.setIntegerValueField(.mouseEventButtonNumber, value: btnNum)
            ev.setIntegerValueField(.mouseEventClickState, value: clickState)
            ev.flags = flags
            ev.post(tap: .cghidEventTap)
        }
    }

    func injectMouseWheel(deltaY: Int32, deltaX: Int32) {
        // Accumulate fractional pixels so Windows high-res precision touchpad deltas (<3) aren't truncated to 0.
        lock.lock()
        scrollRemY += Double(deltaY) / 3.0
        scrollRemX += Double(deltaX) / 3.0
        let py = Int32(scrollRemY.rounded(.towardZero))
        let px = Int32(scrollRemX.rounded(.towardZero))
        scrollRemY -= Double(py)
        scrollRemX -= Double(px)
        let modFlags = injectedModifierFlags
        lock.unlock()
        guard py != 0 || px != 0 else { return }
        if let ev = CGEvent(scrollWheelEvent2Source: injectEventSource, units: .pixel, wheelCount: 2, wheel1: py, wheel2: px, wheel3: 0) {
            ev.setIntegerValueField(.eventSourceUserData, value: KvmHidMap.syntheticEventTag)
            ev.flags = modFlags
            ev.post(tap: .cghidEventTap)
        }
    }

    func recomputeInjectedModifierFlagsLocked() {
        var f: CGEventFlags = injectedModifierFlags.contains(.maskAlphaShift) ? [.maskAlphaShift] : []
        if injectedHeldHidKeys.contains(0xE0) || injectedHeldHidKeys.contains(0xE4) { f.insert(.maskControl) }
        if injectedHeldHidKeys.contains(0xE1) || injectedHeldHidKeys.contains(0xE5) { f.insert(.maskShift) }
        if injectedHeldHidKeys.contains(0xE2) || injectedHeldHidKeys.contains(0xE6) { f.insert(.maskAlternate) }
        if injectedHeldHidKeys.contains(0xE3) || injectedHeldHidKeys.contains(0xE7) { f.insert(.maskCommand) }
        injectedModifierFlags = f
    }

    func injectKeyEvent(hid: UInt16, isDown: Bool) {
        let isModifier = (hid >= 0xE0 && hid <= 0xE7)
        lock.lock()
        if isDown { injectedHeldHidKeys.insert(hid) } else { injectedHeldHidKeys.remove(hid) }
        if hid == 0x39 && isDown {
            injectedModifierFlags.formSymmetricDifference(.maskAlphaShift)
        }
        recomputeInjectedModifierFlagsLocked()
        let flags = injectedModifierFlags
        lock.unlock()

        guard let macKey = KvmHidMap.hidToMac[hid] else { return }
        if let ev = CGEvent(keyboardEventSource: injectEventSource, virtualKey: macKey, keyDown: isDown) {
            if isModifier || hid == 0x39 {
                ev.type = .flagsChanged
            }
            ev.setIntegerValueField(.eventSourceUserData, value: KvmHidMap.syntheticEventTag)
            ev.flags = flags
            ev.post(tap: .cghidEventTap)
        }
    }

    func releaseAllInjectedInputs() {
        lock.lock()
        let keys = Array(injectedHeldHidKeys)
        let btnMask = injectedButtonMask
        injectedHeldHidKeys.removeAll()
        injectedButtonMask = 0
        injectedModifierFlags = []
        lock.unlock()

        for hid in keys {
            if let macKey = KvmHidMap.hidToMac[hid],
               let ev = CGEvent(keyboardEventSource: nil, virtualKey: macKey, keyDown: false) {
                ev.setIntegerValueField(.eventSourceUserData, value: KvmHidMap.syntheticEventTag)
                ev.post(tap: .cghidEventTap)
            }
        }
        for b: UInt8 in 0..<5 where (btnMask & (1 << UInt32(b))) != 0 {
            injectMouseButton(button: b, isDown: false)
        }
    }

}
