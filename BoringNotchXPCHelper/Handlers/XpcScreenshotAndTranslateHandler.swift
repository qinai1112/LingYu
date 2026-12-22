import Foundation
import Darwin
import CoreServices
import ApplicationServices
import IOKit
import CoreGraphics
import SQLite3

extension BoringNotchXPCHelper {
    // MARK: - Screenshot Capture Management (Unsandboxed)

    static let screencaptureDomain = "com.apple.screencapture" as CFString
    static let managedScreencaptureKeys = ["location", "location-screenshot", "show-thumbnail", "target"]
    static let supportedImageExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "tiff", "tif", "gif", "webp"]

    var screenshotBaseDir: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("BoringNotch", isDirectory: true)
    }

    var screenshotStagingDir: URL {
        screenshotBaseDir.appendingPathComponent("Screenshots", isDirectory: true)
    }

    var screenshotBackupURL: URL {
        screenshotBaseDir.appendingPathComponent("screencapture_backup.plist")
    }

    func reloadSystemUIServer() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        task.arguments = ["SystemUIServer"]
        task.standardOutput = Pipe()
        task.standardError = Pipe()
        do {
            try task.run()
            task.waitUntilExit()
        } catch {
            // Ignore if SystemUIServer is momentarily absent
        }
    }

    @objc func enableScreenshotCapture(_ enable: Bool, with reply: @escaping (Bool) -> Void) {
        let fm = FileManager.default
        let stagingDir = screenshotStagingDir
        let backupURL = screenshotBackupURL
        let domain = Self.screencaptureDomain

        if enable {
            do {
                try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
            } catch {
                reply(false)
                return
            }

            // Save original com.apple.screencapture settings only once so we never overwrite the real backup
            if !fm.fileExists(atPath: backupURL.path) {
                var present: [String: Any] = [:]
                var absent: [String] = []
                for key in Self.managedScreencaptureKeys {
                    if let val = CFPreferencesCopyAppValue(key as CFString, domain) {
                        if let str = val as? String, str == stagingDir.path {
                            absent.append(key)
                        } else {
                            present[key] = val
                        }
                    } else {
                        absent.append(key)
                    }
                }
                let backupDict: [String: Any] = [
                    "present": present,
                    "absent": absent
                ]
                if let data = try? PropertyListSerialization.data(fromPropertyList: backupDict, format: .xml, options: 0) {
                    try? data.write(to: backupURL, options: .atomic)
                }
            }

            CFPreferencesSetAppValue("location" as CFString, stagingDir.path as CFString, domain)
            CFPreferencesSetAppValue("location-screenshot" as CFString, stagingDir.path as CFString, domain)
            CFPreferencesSetAppValue("target" as CFString, "file" as CFString, domain)
            CFPreferencesSetAppValue("show-thumbnail" as CFString, kCFBooleanFalse, domain)
            CFPreferencesAppSynchronize(domain)
            reloadSystemUIServer()
            reply(true)
        } else {
            if fm.fileExists(atPath: backupURL.path),
               let data = try? Data(contentsOf: backupURL),
               let dict = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] {
                let present = dict["present"] as? [String: Any] ?? [:]
                let absent = dict["absent"] as? [String] ?? []
                for (key, value) in present {
                    CFPreferencesSetAppValue(key as CFString, value as CFPropertyList, domain)
                }
                for key in absent {
                    CFPreferencesSetAppValue(key as CFString, nil, domain)
                }
                try? fm.removeItem(at: backupURL)
                CFPreferencesAppSynchronize(domain)
                reloadSystemUIServer()
                reply(true)
                return
            }

            // Fallback cleanup if backup file was missing while still pointing to our staging dir
            var changed = false
            for key in ["location", "location-screenshot"] {
                if let str = CFPreferencesCopyAppValue(key as CFString, domain) as? String, str == stagingDir.path {
                    CFPreferencesSetAppValue(key as CFString, nil, domain)
                    changed = true
                }
            }
            if changed {
                CFPreferencesSetAppValue("show-thumbnail" as CFString, nil, domain)
                CFPreferencesSetAppValue("target" as CFString, nil, domain)
                CFPreferencesAppSynchronize(domain)
                reloadSystemUIServer()
            }
            reply(true)
        }
    }

    // Arm before checking for pending writes. File events and timeout share one queue.
    @objc func waitForCaptureChange(with reply: @escaping (Bool) -> Void) {
        let dir = screenshotStagingDir
        let queue = DispatchQueue(label: "LingYu.capture.events", qos: .utility)
        let fd = open(dir.path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { reply(false); return }
        let watcher = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .rename, .delete, .revoke], queue: queue)
        watcher.setCancelHandler { close(fd); reply(true) }
        watcher.setEventHandler { watcher.cancel() }
        watcher.resume()
        queue.asyncAfter(deadline: .now() + 12) { watcher.cancel() }
        // Close the gap between the previous scan and watcher registration.
        if let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path),
           names.contains(where: { name in
               guard !name.hasPrefix("."), Self.supportedImageExtensions.contains((name as NSString).pathExtension.lowercased()),
                     let info = try? dir.appendingPathComponent(name).resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]) else { return false }
               return info.isRegularFile == true && (info.fileSize ?? 0) > 0
           }) {
            watcher.cancel()
        }
    }

    @objc func listPendingScreenshots(with reply: @escaping ([String]) -> Void) {
        let fm = FileManager.default
        let stagingDir = screenshotStagingDir
        guard let urls = try? fm.contentsOfDirectory(
            at: stagingDir,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            reply([])
            return
        }

        let now = Date()
        var candidates: [(name: String, date: Date)] = []

        for url in urls {
            let name = url.lastPathComponent
            if name.hasPrefix(".") { continue }
            let ext = url.pathExtension.lowercased()
            guard Self.supportedImageExtensions.contains(ext) else { continue }
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize, size > 0 else {
                continue
            }
            let mtime = values.contentModificationDate ?? values.creationDate ?? now
            // Wait briefly so partially flushed writes settle cleanly
            if now.timeIntervalSince(mtime) < 0.15 {
                continue
            }
            candidates.append((name: name, date: values.creationDate ?? mtime))
        }

        candidates.sort { $0.date < $1.date }
        reply(candidates.map(\.name))
    }

    @objc func readPendingScreenshot(_ fileName: String, with reply: @escaping (NSData?) -> Void) {
        let safeName = URL(fileURLWithPath: fileName).lastPathComponent
        guard !safeName.isEmpty, safeName != ".", safeName != ".." else {
            reply(nil)
            return
        }
        let fileURL = screenshotStagingDir.appendingPathComponent(safeName)
        guard let data = try? Data(contentsOf: fileURL), !data.isEmpty else {
            reply(nil)
            return
        }
        reply(data as NSData)
    }

    @objc func removePendingScreenshot(_ fileName: String, with reply: @escaping (Bool) -> Void) {
        let safeName = URL(fileURLWithPath: fileName).lastPathComponent
        guard !safeName.isEmpty, safeName != ".", safeName != ".." else {
            reply(false)
            return
        }
        let fileURL = screenshotStagingDir.appendingPathComponent(safeName)
        do {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try FileManager.default.removeItem(at: fileURL)
            }
            reply(true)
        } catch {
            reply(false)
        }
    }

    @objc func saveScreenshotToDesktop(_ fileName: String, data: NSData, with reply: @escaping (String?) -> Void) {
        let safeName = URL(fileURLWithPath: fileName).lastPathComponent
        guard !safeName.isEmpty, safeName != ".", safeName != ".." else {
            reply(nil)
            return
        }
        let fm = FileManager.default
        let desktopDir = fm.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Desktop", isDirectory: true)

        let baseURL = desktopDir.appendingPathComponent(safeName)
        let ext = baseURL.pathExtension
        let stem = baseURL.deletingPathExtension().lastPathComponent

        var targetURL = baseURL
        var counter = 1
        while fm.fileExists(atPath: targetURL.path) {
            let candidateName = ext.isEmpty ? "\(stem) (\(counter))" : "\(stem) (\(counter)).\(ext)"
            targetURL = desktopDir.appendingPathComponent(candidateName)
            counter += 1
        }

        do {
            try (data as Data).write(to: targetURL, options: .atomic)
            reply(targetURL.path)
        } catch {
            reply(nil)
        }
    }

    @objc func saveFileNearSource(_ sourcePath: String, fileName: String, data: NSData, with reply: @escaping (String?) -> Void) {
        let safeName = URL(fileURLWithPath: fileName).lastPathComponent
        guard !safeName.isEmpty, safeName != ".", safeName != ".." else {
            reply(nil)
            return
        }
        let fm = FileManager.default
        let destDir: URL
        if sourcePath.isEmpty {
            destDir = fm.urls(for: .desktopDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Desktop", isDirectory: true)
        } else {
            destDir = FileConversionEngine.resolveWritableOutputDirectory(near: URL(fileURLWithPath: sourcePath))
        }

        let baseURL = destDir.appendingPathComponent(safeName)
        let ext = baseURL.pathExtension
        let stem = baseURL.deletingPathExtension().lastPathComponent

        var targetURL = baseURL
        var counter = 1
        while fm.fileExists(atPath: targetURL.path) {
            let candidateName = ext.isEmpty ? "\(stem) (\(counter))" : "\(stem) (\(counter)).\(ext)"
            targetURL = destDir.appendingPathComponent(candidateName)
            counter += 1
        }

        do {
            try (data as Data).write(to: targetURL, options: .atomic)
            reply(targetURL.path)
        } catch {
            reply(nil)
        }
    }

    @objc func captureInteractiveScreenshot(with reply: @escaping (NSData?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("BoringNotch_Snap_\(UUID().uuidString).png")
            defer {
                try? FileManager.default.removeItem(at: tempURL)
            }

            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            task.arguments = ["-i", tempURL.path]
            task.standardOutput = Pipe()
            task.standardError = Pipe()

            do {
                try task.run()
                task.waitUntilExit()
            } catch {
                reply(nil)
                return
            }

            guard task.terminationStatus == 0,
                  FileManager.default.fileExists(atPath: tempURL.path),
                  let data = try? Data(contentsOf: tempURL),
                  !data.isEmpty else {
                reply(nil)
                return
            }

            reply(data as NSData)
        }
    }

    // MARK: - Selected Text Grabbing for Translation

    @objc func readFocusedSelectedText(with reply: @escaping (String?) -> Void) {
        guard AXIsProcessTrusted() else {
            reply(nil)
            return
        }

        let systemWide = AXUIElementCreateSystemWide()
        var focusedObj: CFTypeRef?
        let focusErr = AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedObj)
        guard focusErr == .success, let focusedElement = focusedObj else {
            reply(nil)
            return
        }

        var selectedTextObj: CFTypeRef?
        let textErr = AXUIElementCopyAttributeValue(focusedElement as! AXUIElement, kAXSelectedTextAttribute as CFString, &selectedTextObj)
        if textErr == .success, let text = selectedTextObj as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            reply(trimmed.isEmpty ? nil : trimmed)
            return
        }

        reply(nil)
    }

    @objc func simulateCommandC(with reply: @escaping (Bool) -> Void) {
        guard AXIsProcessTrusted(),
              let source = CGEventSource(stateID: .combinedSessionState),
              let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 8, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 8, keyDown: false) else {
            reply(false)
            return
        }

        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
        reply(true)
    }


    // MARK: - Scrolling Screenshot Smooth Wheel Pulse (Unsandboxed CGEvent)

    @objc func sendSmoothScrollWheel(_ screenX: Double, screenY: Double, deltaLines: Int32, moveCursor: Bool, with reply: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .userInteractive).async {
            guard AXIsProcessTrusted() || CGPreflightPostEventAccess() else {
                reply(false)
                return
            }

            let eventSource = CGEventSource(stateID: .hidSystemState)
            eventSource?.localEventsSuppressionInterval = 0.0

            let pt = CGPoint(x: screenX, y: screenY)
            if moveCursor {
                CGWarpMouseCursorPosition(pt)
                CGAssociateMouseAndMouseCursorPosition(1)
                if let moveEv = CGEvent(mouseEventSource: eventSource, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left) {
                    moveEv.post(tap: .cghidEventTap)
                }
                usleep(30_000)
            }

            let total = Int(deltaLines)
            guard total != 0 else {
                reply(true)
                return
            }

            // Values with |delta| > 20 are pixel-unit smooth pulses; smaller values are legacy line units.
            let usePixels = abs(total) > 20
            let sign = total < 0 ? -1 : 1
            let maxStep = usePixels ? 28 : 2
            let units: CGScrollEventUnit = usePixels ? .pixel : .line
            var remaining = abs(total)
            while remaining > 0 {
                let step = min(maxStep, remaining) * sign
                remaining -= abs(step)
                if let ev = CGEvent(
                    scrollWheelEvent2Source: eventSource,
                    units: units,
                    wheelCount: 1,
                    wheel1: Int32(step),
                    wheel2: 0,
                    wheel3: 0
                ) {
                    ev.location = pt
                    ev.post(tap: .cghidEventTap)
                }
                if remaining > 0 {
                    usleep(usePixels ? 12_000 : 16_000)
                }
            }

            reply(true)
        }
    }

}
