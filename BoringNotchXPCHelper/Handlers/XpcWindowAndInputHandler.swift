import Foundation
import Darwin
import CoreServices
import ApplicationServices
import IOKit
import CoreGraphics
import SQLite3

extension BoringNotchXPCHelper {
    // MARK: - Interactive Window Centering (Unsandboxed AXUIElement)

    @objc func centerAppWindow(
        _ ownerPID: Int32,
        hintX: Double,
        hintY: Double,
        hintW: Double,
        hintH: Double,
        visibleX: Double,
        visibleY: Double,
        visibleW: Double,
        visibleH: Double,
        resizeToComfort: Bool,
        with reply: @escaping (Bool, String) -> Void
    ) {
        let hintRect = CGRect(x: hintX, y: hintY, width: hintW, height: hintH)
        let visibleRect = CGRect(x: visibleX, y: visibleY, width: visibleW, height: visibleH)
        DispatchQueue.global(qos: .userInitiated).async {
            let res = Self.performCenterAppWindow(
                ownerPID: pid_t(ownerPID),
                hintRect: hintRect,
                visibleRect: visibleRect,
                resizeToComfort: resizeToComfort
            )
            reply(res.ok, res.error)
        }
    }

    static func performCenterAppWindow(
        ownerPID: pid_t,
        hintRect: CGRect,
        visibleRect: CGRect,
        resizeToComfort: Bool
    ) -> (ok: Bool, error: String) {
        guard AXIsProcessTrusted() else {
            return (false, "辅助功能权限尚未生效，请在「系统设置 → 辅助功能」中移除并重新勾选灵屿")
        }

        guard ownerPID > 0 else {
            return (false, "无效的目标应用进程")
        }

        let appElem = AXUIElementCreateApplication(ownerPID)

        // Chromium / Electron / WeChat compatibility: temporarily disable AXEnhancedUserInterface
        // while setting size & position so animations/layout quirks never fight our move.
        let enhancedAttr = "AXEnhancedUserInterface" as CFString
        var enhancedRef: CFTypeRef?
        let hadEnhancedUI: Bool
        if AXUIElementCopyAttributeValue(appElem, enhancedAttr, &enhancedRef) == .success,
           let flag = enhancedRef as? Bool, flag {
            hadEnhancedUI = true
            _ = AXUIElementSetAttributeValue(appElem, enhancedAttr, kCFBooleanFalse)
        } else {
            hadEnhancedUI = false
        }
        defer {
            if hadEnhancedUI {
                _ = AXUIElementSetAttributeValue(appElem, enhancedAttr, kCFBooleanTrue)
            }
        }

        var axWindowsRef: CFTypeRef?
        let listErr = AXUIElementCopyAttributeValue(appElem, kAXWindowsAttribute as CFString, &axWindowsRef)

        var chosenWindow: AXUIElement?
        if listErr == .success, let axWindows = axWindowsRef as? [AXUIElement], !axWindows.isEmpty {
            var bestScore = Double.greatestFiniteMagnitude
            for win in axWindows {
                guard let frame = axWindowFrame(win) else { continue }
                let dx = abs(frame.origin.x - hintRect.origin.x)
                let dy = abs(frame.origin.y - hintRect.origin.y)
                let dw = abs(frame.width - hintRect.width)
                let dh = abs(frame.height - hintRect.height)
                let score = Double(dx + dy + dw + dh)
                if score < bestScore {
                    bestScore = score
                    chosenWindow = win
                }
            }
            if chosenWindow == nil {
                chosenWindow = axWindows.first
            }
        }

        if chosenWindow == nil {
            var focusedRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(appElem, kAXFocusedWindowAttribute as CFString, &focusedRef) == .success,
               let focusedRef {
                chosenWindow = (focusedRef as! AXUIElement)
            }
        }
        if chosenWindow == nil {
            var mainRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(appElem, kAXMainWindowAttribute as CFString, &mainRef) == .success,
               let mainRef {
                chosenWindow = (mainRef as! AXUIElement)
            }
        }

        guard let axWindow = chosenWindow else {
            return (false, "目标应用未暴露可移动窗口 (err=\(listErr.rawValue))")
        }

        var fsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(axWindow, "AXFullScreen" as CFString, &fsRef) == .success,
           let isFS = fsRef as? Bool, isFS {
            return (false, "全屏窗口无法居中，请先退出全屏")
        }

        let currentFrame = axWindowFrame(axWindow) ?? hintRect
        let visX = visibleRect.origin.x
        let visY = visibleRect.origin.y
        let visW = visibleRect.size.width
        let visH = visibleRect.size.height

        var finalWidth = currentFrame.width
        var finalHeight = currentFrame.height
        var sizeModified = false

        if resizeToComfort {
            finalWidth = round(min(visW - 32.0, max(760.0, visW * 0.75)))
            finalHeight = round(min(visH - 32.0, max(540.0, visH * 0.78)))
            var newSize = CGSize(width: finalWidth, height: finalHeight)
            if let sizeVal = AXValueCreate(.cgSize, &newSize) {
                _ = AXUIElementSetAttributeValue(axWindow, kAXSizeAttribute as CFString, sizeVal)
                sizeModified = true
            }
        } else if finalWidth > visW || finalHeight > visH {
            finalWidth = min(finalWidth, visW - 24.0)
            finalHeight = min(finalHeight, visH - 24.0)
            var clampedSize = CGSize(width: finalWidth, height: finalHeight)
            if let sizeVal = AXValueCreate(.cgSize, &clampedSize) {
                _ = AXUIElementSetAttributeValue(axWindow, kAXSizeAttribute as CFString, sizeVal)
                sizeModified = true
            }
        }

        if sizeModified, let applied = axWindowFrame(axWindow) {
            finalWidth = applied.width
            finalHeight = applied.height
        }

        var targetX = round(visX + (visW - finalWidth) / 2.0)
        var targetY = round(visY + (visH - finalHeight) / 2.0)
        var newPos = CGPoint(x: targetX, y: targetY)
        guard let posVal = AXValueCreate(.cgPoint, &newPos) else {
            return (false, "坐标构建失败")
        }

        var setRes = AXUIElementSetAttributeValue(axWindow, kAXPositionAttribute as CFString, posVal)

        // Second-pass precision adjustment for stubborn Electron / multi-display windows
        if sizeModified, let postFrame = axWindowFrame(axWindow) {
            let reX = round(visX + (visW - postFrame.width) / 2.0)
            let reY = round(visY + (visH - postFrame.height) / 2.0)
            if abs(postFrame.origin.x - reX) > 2 || abs(postFrame.origin.y - reY) > 2 {
                targetX = reX
                targetY = reY
                var refinePos = CGPoint(x: targetX, y: targetY)
                if let refineVal = AXValueCreate(.cgPoint, &refinePos) {
                    setRes = AXUIElementSetAttributeValue(axWindow, kAXPositionAttribute as CFString, refineVal)
                }
            }
        }

        _ = AXUIElementPerformAction(axWindow, kAXRaiseAction as CFString)

        if setRes == .success {
            return (true, "")
        }

        // Some apps apply the position even while returning a non-zero AXError; verify actual frame
        if let verifyFrame = axWindowFrame(axWindow),
           abs(verifyFrame.origin.x - targetX) <= 12,
           abs(verifyFrame.origin.y - targetY) <= 12 {
            return (true, "")
        }

        return (false, "该窗口拒绝移动 (err=\(setRes.rawValue))")
    }

    static func axWindowFrame(_ win: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(win, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(win, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRef, let sizeRef else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(posRef as! AXValue, .cgPoint, &pt),
              AXValueGetValue(sizeRef as! AXValue, .cgSize, &sz) else {
            return nil
        }
        return CGRect(origin: pt, size: sz)
    }


    // MARK: - Smart Input Source Helpers (Unsandboxed AX Caret + Browser Domain)

    @objc func getFocusedCaretBounds(with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInteractive).async {
            guard AXIsProcessTrusted() else {
                reply(nil)
                return
            }
            let systemWide = AXUIElementCreateSystemWide()
            var focusedRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
                  let focusedRef else {
                reply(nil)
                return
            }
            let focusedElem = focusedRef as! AXUIElement

            var rangeRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(focusedElem, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
                  let rangeRef else {
                reply(nil)
                return
            }

            var boundsRef: CFTypeRef?
            guard AXUIElementCopyParameterizedAttributeValue(
                focusedElem,
                kAXBoundsForRangeParameterizedAttribute as CFString,
                rangeRef,
                &boundsRef
            ) == .success, let boundsRef else {
                reply(nil)
                return
            }

            var rect = CGRect.zero
            guard AXValueGetValue(boundsRef as! AXValue, .cgRect, &rect),
                  rect.origin.x.isFinite, rect.origin.y.isFinite,
                  rect.size.width.isFinite, rect.size.height.isFinite,
                  rect.size.height > 0, rect.size.height < 220,
                  !(abs(rect.origin.x) < 0.5 && abs(rect.origin.y) < 0.5) else {
                reply(nil)
                return
            }

            let dict: [String: Double] = [
                "x": Double(rect.origin.x),
                "y": Double(rect.origin.y),
                "w": Double(rect.size.width),
                "h": Double(rect.size.height)
            ]
            if let data = try? JSONSerialization.data(withJSONObject: dict),
               let json = String(data: data, encoding: .utf8) {
                reply(json)
            } else {
                reply(nil)
            }
        }
    }

    @objc func getActiveBrowserDomain(_ ownerPID: Int32, with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            guard ownerPID > 0, AXIsProcessTrusted() else {
                reply(nil)
                return
            }
            let appElem = AXUIElementCreateApplication(ownerPID)
            var winRef: CFTypeRef?
            var win: AXUIElement?
            if AXUIElementCopyAttributeValue(appElem, kAXFocusedWindowAttribute as CFString, &winRef) == .success, let winRef {
                win = (winRef as! AXUIElement)
            } else if AXUIElementCopyAttributeValue(appElem, kAXMainWindowAttribute as CFString, &winRef) == .success, let winRef {
                win = (winRef as! AXUIElement)
            }
            guard let axWindow = win else {
                reply(nil)
                return
            }

            var title = ""
            var titleRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(axWindow, kAXTitleAttribute as CFString, &titleRef) == .success,
               let t = titleRef as? String {
                title = t
            }

            var foundDomain = ""

            // 1. Fast path: AXDocument on window
            var docRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(axWindow, kAXDocumentAttribute as CFString, &docRef) == .success,
               let docStr = docRef as? String,
               let host = Self.extractHostFromPossibleURL(docStr) {
                foundDomain = host
            }

            // 2. Bounded shallow BFS over toolbar / web area (max 96 nodes, < 3ms, zero AppleEvents permission prompt)
            if foundDomain.isEmpty {
                var queue: [(AXUIElement, Int)] = [(axWindow, 0)]
                var idx = 0
                let maxNodes = 96
                let maxDepth = 7

                while idx < queue.count && idx < maxNodes && foundDomain.isEmpty {
                    let (elem, depth) = queue[idx]
                    idx += 1

                    var roleRef: CFTypeRef?
                    let role = (AXUIElementCopyAttributeValue(elem, kAXRoleAttribute as CFString, &roleRef) == .success)
                        ? (roleRef as? String ?? "")
                        : ""

                    if role == "AXWebArea" {
                        var urlRef: CFTypeRef?
                        if AXUIElementCopyAttributeValue(elem, "AXURL" as CFString, &urlRef) == .success {
                            if let url = urlRef as? URL, let host = url.host, !host.isEmpty {
                                foundDomain = host.lowercased()
                                break
                            } else if let str = urlRef as? String, let host = Self.extractHostFromPossibleURL(str) {
                                foundDomain = host
                                break
                            }
                        }
                    } else if role == kAXTextFieldRole as String || role == kAXComboBoxRole as String {
                        var valRef: CFTypeRef?
                        if AXUIElementCopyAttributeValue(elem, kAXValueAttribute as CFString, &valRef) == .success,
                           let valStr = valRef as? String, !valStr.isEmpty {
                            // Check if this field looks like an address bar or already holds a URL/host
                            var descRef: CFTypeRef?
                            let desc = (AXUIElementCopyAttributeValue(elem, kAXDescriptionAttribute as CFString, &descRef) == .success ? (descRef as? String ?? "") : "").lowercased()
                            var domIdRef: CFTypeRef?
                            let domId = (AXUIElementCopyAttributeValue(elem, "AXDOMIdentifier" as CFString, &domIdRef) == .success ? (domIdRef as? String ?? "") : "").lowercased()
                            let isAddressField = desc.contains("address") || desc.contains("地址") || desc.contains("url") || desc.contains("location") || domId.contains("url") || domId.contains("address")
                            if isAddressField || valStr.contains("://") || valStr.contains(".") {
                                if let host = Self.extractHostFromPossibleURL(valStr) {
                                    foundDomain = host
                                    break
                                }
                            }
                        }
                    }

                    if depth < maxDepth {
                        var childrenRef: CFTypeRef?
                        if AXUIElementCopyAttributeValue(elem, kAXChildrenAttribute as CFString, &childrenRef) == .success,
                           let children = childrenRef as? [AXUIElement] {
                            for child in children.prefix(24) {
                                if queue.count >= maxNodes { break }
                                queue.append((child, depth + 1))
                            }
                        }
                    }
                }
            }

            let payload: [String: String] = [
                "domain": foundDomain,
                "title": title
            ]
            if let data = try? JSONSerialization.data(withJSONObject: payload),
               let json = String(data: data, encoding: .utf8) {
                reply(json)
            } else {
                reply(nil)
            }
        }
    }

    static func extractHostFromPossibleURL(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count < 512, !trimmed.contains(" ") else { return nil }
        if let url = URL(string: trimmed), let host = url.host, !host.isEmpty {
            return host.lowercased()
        }
        if !trimmed.contains("://"),
           let url = URL(string: "https://" + trimmed),
           let host = url.host,
           !host.isEmpty,
           (host.contains(".") || host.lowercased() == "localhost") {
            // Avoid mistaking plain filenames or numbers like "1.2" as domains unless valid TLD or localhost/IP
            let lower = host.lowercased()
            if lower == "localhost" || lower == "127.0.0.1" { return lower }
            let parts = lower.split(separator: ".")
            if parts.count >= 2, let tld = parts.last, tld.count >= 2, tld.allSatisfy({ $0.isLetter || $0.isNumber }) {
                return lower
            }
        }
        return nil
    }

}
