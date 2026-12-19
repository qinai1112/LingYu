//
//  BoringNotchXPCHelper.swift
//  BoringNotchXPCHelper
//
//  Created by Alexander on 2025-11-16.
//

import Foundation
import Darwin
import CoreServices
import ApplicationServices
import IOKit
import CoreGraphics
import SQLite3

class BoringNotchXPCHelper: NSObject, BoringNotchXPCHelperProtocol {
    
    @objc func isAccessibilityAuthorized(with reply: @escaping (Bool) -> Void) {
        reply(AXIsProcessTrusted())
    }

    @objc func requestAccessibilityAuthorization() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        AXIsProcessTrustedWithOptions(options)
    }

    @objc func ensureAccessibilityAuthorization(_ promptIfNeeded: Bool, with reply: @escaping (Bool) -> Void) {
        if AXIsProcessTrusted() {
            reply(true)
            return
        }

        if promptIfNeeded {
            requestAccessibilityAuthorization()
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            reply(AXIsProcessTrusted())
        }
    }
    
    private class KeyboardBrightnessClient {
        private static let keyboardID: UInt64 = 1
        private var clientInstance: NSObject?
        private let getSelector = NSSelectorFromString("brightnessForKeyboard:")
        private let setSelector = NSSelectorFromString("setBrightness:forKeyboard:")

        init() {
            var loaded = false
            let bundlePaths = [
                "/System/Library/PrivateFrameworks/CoreBrightness.framework",
                "/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness"
            ]
            for path in bundlePaths where !loaded {
                if let bundle = Bundle(path: path) {
                    loaded = bundle.load()
                }
            }
            if loaded, let cls = NSClassFromString("KeyboardBrightnessClient") as? NSObject.Type {
                clientInstance = cls.init()
            }
        }

        var isAvailable: Bool { clientInstance != nil }

        func currentBrightness() -> Float? {
            guard let clientInstance,
                  let fn: BrightnessGetter = methodIMP(on: clientInstance, selector: getSelector, as: BrightnessGetter.self)
            else { return nil }
            return fn(clientInstance, getSelector, Self.keyboardID)
        }

        func setBrightness(_ value: Float) -> Bool {
            guard let clientInstance,
                  let fn: BrightnessSetter = methodIMP(on: clientInstance, selector: setSelector, as: BrightnessSetter.self)
            else { return false }
            return fn(clientInstance, setSelector, value, Self.keyboardID).boolValue
        }

        private typealias BrightnessGetter = @convention(c) (NSObject, Selector, UInt64) -> Float
        private typealias BrightnessSetter = @convention(c) (NSObject, Selector, Float, UInt64) -> ObjCBool

        private func methodIMP<T>(on object: NSObject, selector: Selector, as type: T.Type) -> T? {
            guard let cls = object_getClass(object),
                  let method = class_getInstanceMethod(cls, selector)
            else { return nil }
            let imp = method_getImplementation(method)
            return unsafeBitCast(imp, to: type)
        }
    }

    private static let keyboardClient = KeyboardBrightnessClient()

    @objc func isKeyboardBrightnessAvailable(with reply: @escaping (Bool) -> Void) {
        reply(Self.keyboardClient.isAvailable)
    }

    @objc func currentKeyboardBrightness(with reply: @escaping (NSNumber?) -> Void) {
        reply(Self.keyboardClient.currentBrightness().map { NSNumber(value: $0) })
    }

    @objc func setKeyboardBrightness(_ value: Float, with reply: @escaping (Bool) -> Void) {
        reply(Self.keyboardClient.setBrightness(value))
    }
    // MARK: - Screen Brightness (moved from client app into helper)

    @objc func isScreenBrightnessAvailable(with reply: @escaping (Bool) -> Void) {
        var b: Float = 0
        if displayServicesGetBrightness(displayID: CGMainDisplayID(), out: &b) || ioServiceFor(displayID: CGMainDisplayID()) != nil {
            reply(true)
            return
        }
        reply(ExternalDisplayEngine.shared.isExternalBrightnessAvailable())
    }

    @objc func currentScreenBrightness(with reply: @escaping (NSNumber?) -> Void) {
        var b: Float = 0
        if displayServicesGetBrightness(displayID: CGMainDisplayID(), out: &b) {
            reply(NSNumber(value: b))
            return
        }
        if let io = ioServiceFor(displayID: CGMainDisplayID()) {
            var level: Float = 0
            if IODisplayGetFloatParameter(io, 0, kIODisplayBrightnessKey as CFString, &level) == kIOReturnSuccess {
                IOObjectRelease(io)
                reply(NSNumber(value: level))
                return
            }
            IOObjectRelease(io)
        }
        if let ext = ExternalDisplayEngine.shared.currentNormalizedBrightness() {
            reply(NSNumber(value: ext))
            return
        }
        reply(nil)
    }

    @objc func setScreenBrightness(_ value: Float, with reply: @escaping (Bool) -> Void) {
        let clamped = max(0, min(1, value))
        if displayServicesSetBrightness(displayID: CGMainDisplayID(), value: clamped) {
            reply(true)
            return
        }
        if let io = ioServiceFor(displayID: CGMainDisplayID()) {
            let ok = IODisplaySetFloatParameter(io, 0, kIODisplayBrightnessKey as CFString, clamped) == kIOReturnSuccess
            IOObjectRelease(io)
            reply(ok)
            return
        }
        reply(ExternalDisplayEngine.shared.setNormalizedBrightness(clamped))
    }

    // MARK: - Private helpers for DisplayServices / IOKit access
    private func displayServicesGetBrightness(displayID: CGDirectDisplayID, out: inout Float) -> Bool {
        guard let sym = dlsym(DisplayServicesHandle.handle, "DisplayServicesGetBrightness") else { return false }
        typealias Fn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
        let fn = unsafeBitCast(sym, to: Fn.self)
        var tmp: Float = 0
        let r = fn(displayID, &tmp)
        if r == 0 { out = tmp; return true }
        return false
    }

    private func displayServicesSetBrightness(displayID: CGDirectDisplayID, value: Float) -> Bool {
        guard let sym = dlsym(DisplayServicesHandle.handle, "DisplayServicesSetBrightness") else { return false }
        typealias Fn = @convention(c) (CGDirectDisplayID, Float) -> Int32
        let fn = unsafeBitCast(sym, to: Fn.self)
        return fn(displayID, value) == 0
    }

    private func ioServiceFor(displayID: CGDirectDisplayID) -> io_service_t? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IODisplayConnect"), &iterator) == kIOReturnSuccess else { return nil }
        defer { IOObjectRelease(iterator) }

        while case let service = IOIteratorNext(iterator), service != 0 {
            let info = IODisplayCreateInfoDictionary(service, 0).takeRetainedValue() as NSDictionary
            if let vendorID = info[kDisplayVendorID] as? UInt32,
               let productID = info[kDisplayProductID] as? UInt32,
               vendorID == CGDisplayVendorNumber(displayID),
               productID == CGDisplayModelNumber(displayID) {
                return service
            }
            IOObjectRelease(service)
        }
        return nil
    }

    // MARK: - Helper handle for private framework
    private enum DisplayServicesHandle {
        static let handle: UnsafeMutableRawPointer? = {
            let paths = [
                "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices",
                "/System/Library/PrivateFrameworks/DisplayServices.framework/Versions/Current/DisplayServices"
            ]
            for p in paths {
                if let h = dlopen(p, RTLD_LAZY) { return h }
            }
            return nil
        }()
    }

    // MARK: - Screenshot Capture Management (Unsandboxed)

    private static let screencaptureDomain = "com.apple.screencapture" as CFString
    private static let managedScreencaptureKeys = ["location", "location-screenshot", "show-thumbnail", "target"]
    private static let supportedImageExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "tiff", "tif", "gif", "webp"]

    private var screenshotBaseDir: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("BoringNotch", isDirectory: true)
    }

    private var screenshotStagingDir: URL {
        screenshotBaseDir.appendingPathComponent("Screenshots", isDirectory: true)
    }

    private var screenshotBackupURL: URL {
        screenshotBaseDir.appendingPathComponent("screencapture_backup.plist")
    }

    private func reloadSystemUIServer() {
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

    // MARK: - Universal File Format Conversion

    @objc func isFFmpegAvailable(with reply: @escaping (Bool) -> Void) {
        reply(FileConversionEngine.shared.findFFmpeg() != nil)
    }

    @objc func startFileConversion(_ jobId: String, inputPaths: [String], targetFormat: String, with reply: @escaping (Bool) -> Void) {
        reply(FileConversionEngine.shared.startJob(jobId: jobId, inputPaths: inputPaths, targetFormat: targetFormat))
    }

    @objc func getFileConversionStatus(_ jobId: String, with reply: @escaping ([String: String]?) -> Void) {
        reply(FileConversionEngine.shared.statusSnapshot(jobId: jobId))
    }

    @objc func cancelFileConversion(_ jobId: String, with reply: @escaping (Bool) -> Void) {
        reply(FileConversionEngine.shared.cancelJob(jobId: jobId))
    }

    // MARK: - LAN Quick Transfer (Local HTTP Server)

    @objc func startLanTransferServer(_ preferredPort: Int, with reply: @escaping ([String: String]?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let result = LanTransferServer.shared.startServer(preferredPort: preferredPort)
            reply(result)
        }
    }

    @objc func stopLanTransferServer(with reply: @escaping (Bool) -> Void) {
        reply(LanTransferServer.shared.stopServer())
    }

    @objc func getLanTransferState(with reply: @escaping (String?) -> Void) {
        reply(LanTransferServer.shared.stateSnapshotJSON())
    }

    @objc func lanTransferShareFiles(_ filePaths: [String], with reply: @escaping (Bool) -> Void) {
        reply(LanTransferServer.shared.shareFiles(filePaths))
    }

    @objc func lanTransferAddText(_ text: String, with reply: @escaping (Bool) -> Void) {
        reply(LanTransferServer.shared.addSentText(text))
    }

    @objc func lanTransferRemoveItem(_ itemId: String, with reply: @escaping (Bool) -> Void) {
        reply(LanTransferServer.shared.removeItem(itemId))
    }

    @objc func lanTransferClearItems(with reply: @escaping (Bool) -> Void) {
        reply(LanTransferServer.shared.clearItems())
    }

    @objc func getLanTransferSaveDirectory(with reply: @escaping (String?) -> Void) {
        reply(LanTransferServer.shared.ensureSaveDirectoryPath())
    }

    @objc func lanTransferProbePeers(with reply: @escaping (Bool) -> Void) {
        reply(LanTransferServer.shared.probePeersNow())
    }

    @objc func lanTransferSendFilesToPeer(_ baseURL: String, peerName: String, filePaths: [String], with reply: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let ok = LanTransferServer.shared.sendFilesToPeer(baseURL: baseURL, peerName: peerName, filePaths: filePaths)
            reply(ok)
        }
    }

    @objc func lanTransferSendTextToPeer(_ baseURL: String, peerName: String, text: String, with reply: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let ok = LanTransferServer.shared.sendTextToPeer(baseURL: baseURL, peerName: peerName, text: text)
            reply(ok)
        }
    }

    @objc func lanTransferUpdateSecurityConfig(_ onlyPairedPeers: Bool, selfPeerId: String, trustedSecretsJSON: String, with reply: @escaping (Bool) -> Void) {
        LanTransferServer.shared.updateSecurityConfig(
            onlyPairedPeers: onlyPairedPeers,
            selfPeerId: selfPeerId,
            trustedSecretsJSON: trustedSecretsJSON
        )
        reply(true)
    }

    @objc func lanTransferCancelActive(with reply: @escaping (Bool) -> Void) {
        LanTransferServer.shared.cancelActiveTransfers()
        reply(true)
    }

    @objc func lanTransferRefreshNetwork(with reply: @escaping (Bool) -> Void) {
        LanTransferServer.shared.refreshNetworkState()
        reply(true)
    }

    @objc func lanTransferOpenPath(_ path: String, revealInFinder: Bool, with reply: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                reply(false)
                return
            }
            let standardized = URL(fileURLWithPath: trimmed).standardizedFileURL.path
            guard standardized.hasPrefix("/"),
                  FileManager.default.fileExists(atPath: standardized) else {
                reply(false)
                return
            }
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            task.arguments = revealInFinder ? ["-R", standardized] : [standardized]
            task.standardOutput = Pipe()
            task.standardError = Pipe()
            do {
                try task.run()
                task.waitUntilExit()
                reply(task.terminationStatus == 0)
            } catch {
                reply(false)
            }
        }
    }

    // MARK: - Screen Recording Trim & Demo Export

    @objc func startVideoTrimExport(_ jobId: String, optionsJSON: String, with reply: @escaping (Bool) -> Void) {
        reply(VideoTrimExportEngine.shared.startJob(jobId: jobId, optionsJSON: optionsJSON))
    }

    @objc func getVideoTrimExportStatus(_ jobId: String, with reply: @escaping ([String: String]?) -> Void) {
        reply(VideoTrimExportEngine.shared.statusSnapshot(jobId: jobId))
    }

    @objc func cancelVideoTrimExport(_ jobId: String, with reply: @escaping (Bool) -> Void) {
        reply(VideoTrimExportEngine.shared.cancelJob(jobId: jobId))
    }

    @objc func saveRecordingToDesktop(_ sourcePath: String, suggestedName: String, with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let saved = VideoTrimExportEngine.shared.copyFileToDesktop(sourcePath: sourcePath, suggestedName: suggestedName)
            reply(saved)
        }
    }

    // MARK: - Media Deck (External Display DDC/Gamma/KeepAwake & Core Audio Mixer)

    @objc func getExternalDisplayState(_ forceHardwareRead: Bool, with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            reply(ExternalDisplayEngine.shared.refreshAndGetStateJSON(forceHardwareRead: forceHardwareRead))
        }
    }

    @objc func setExternalDisplayBrightness(_ percent: Int, with reply: @escaping (Bool) -> Void) {
        reply(ExternalDisplayEngine.shared.setBrightnessPercent(percent))
    }

    @objc func setExternalDisplayContrast(_ percent: Int, with reply: @escaping (Bool) -> Void) {
        reply(ExternalDisplayEngine.shared.setContrastPercent(percent))
    }

    @objc func setExternalDisplayInputSource(_ vcpValue: Int, with reply: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            reply(ExternalDisplayEngine.shared.setInputSource(vcpValue))
        }
    }

    @objc func setExternalDisplayNightMode(_ enabled: Bool, warmth: Double, dimming: Double, with reply: @escaping (Bool) -> Void) {
        reply(ExternalDisplayEngine.shared.setNightMode(enabled: enabled, warmth: warmth, dimming: dimming))
    }

    @objc func setExternalDisplayKeepAwake(_ enabled: Bool, with reply: @escaping (Bool) -> Void) {
        reply(ExternalDisplayEngine.shared.setKeepAwake(enabled))
    }

    @objc func getAudioControlState(with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            reply(AudioControlEngine.shared.getAudioStateJSON())
        }
    }

    @objc func setDefaultAudioOutputDevice(_ uid: String, with reply: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            reply(AudioControlEngine.shared.setDefaultOutputDevice(uid: uid))
        }
    }

    @objc func setAudioMasterVolume(_ volume: Float, with reply: @escaping (Bool) -> Void) {
        reply(AudioControlEngine.shared.setMasterVolume(volume))
    }

    @objc func setAudioMasterMute(_ muted: Bool, with reply: @escaping (Bool) -> Void) {
        reply(AudioControlEngine.shared.setMasterMute(muted))
    }

    @objc func setAudioAppVolume(_ appKey: String, volume: Float, muted: Bool, with reply: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            reply(AudioControlEngine.shared.setAppVolume(appKey: appKey, volume: volume, muted: muted))
        }
    }

    @objc func resetAllAudioAppVolumes(with reply: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            reply(AudioControlEngine.shared.resetAllAppVolumes())
        }
    }

    @objc func cleanupMediaDeckResources(with reply: @escaping (Bool) -> Void) {
        ExternalDisplayEngine.shared.cleanupOnTerminate()
        AudioControlEngine.shared.cleanupOnTerminate()
        reply(true)
    }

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

    private static func performCenterAppWindow(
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

    private static func axWindowFrame(_ win: AXUIElement) -> CGRect? {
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

    // MARK: - Archive Compression & Extraction (Unsandboxed)

    @objc func getArchiveEngineStatus(with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            reply(ArchiveEngine.shared.engineStatusJSON())
        }
    }

    @objc func startArchiveInstall7zz(_ jobId: String, with reply: @escaping (Bool) -> Void) {
        reply(ArchiveEngine.shared.startInstall7zz(jobId: jobId))
    }

    @objc func inspectArchivePaths(_ paths: [String], with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            reply(ArchiveEngine.shared.inspectPathsJSON(paths))
        }
    }

    @objc func startArchiveCompress(_ jobId: String, optionsJSON: String, with reply: @escaping (Bool) -> Void) {
        reply(ArchiveEngine.shared.startCompress(jobId: jobId, optionsJSON: optionsJSON))
    }

    @objc func startArchiveExtract(_ jobId: String, optionsJSON: String, with reply: @escaping (Bool) -> Void) {
        reply(ArchiveEngine.shared.startExtract(jobId: jobId, optionsJSON: optionsJSON))
    }

    @objc func getArchiveJobStatus(_ jobId: String, with reply: @escaping ([String: String]?) -> Void) {
        reply(ArchiveEngine.shared.statusSnapshot(jobId: jobId))
    }

    @objc func cancelArchiveJob(_ jobId: String, with reply: @escaping (Bool) -> Void) {
        reply(ArchiveEngine.shared.cancelJob(jobId: jobId))
    }

    @objc func prepareArchiveDragPath(_ sourcePath: String, destDir: String, with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            reply(ArchiveEngine.shared.prepareDragPath(sourcePath: sourcePath, destDir: destDir))
        }
    }

    @objc func listArchiveEntries(_ archivePath: String, password: String, with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            reply(ArchiveEngine.shared.listArchiveEntriesJSON(archivePath: archivePath, password: password))
        }
    }

    @objc func extractSingleArchiveEntry(_ archivePath: String, password: String, entryPath: String, destDir: String, with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            reply(ArchiveEngine.shared.extractSingleEntryForDrag(archivePath: archivePath, password: password, entryPath: entryPath, destDir: destDir))
        }
    }

    @objc func startArchiveExtractSelected(_ jobId: String, optionsJSON: String, with reply: @escaping (Bool) -> Void) {
        reply(ArchiveEngine.shared.startExtractSelected(jobId: jobId, optionsJSON: optionsJSON))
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

    private static func extractHostFromPossibleURL(_ raw: String) -> String? {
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

    // MARK: - Self-Contained AI Quota Collector

    @objc func fetchAiQuotas(_ requestJSON: String, with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let response = AiQuotaEngine.shared.fetchQuotas(requestJSON: requestJSON)
            reply(response)
        }
    }

    @objc func startAntigravityOAuthLogin(with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let response = AiQuotaEngine.shared.startAntigravityOAuthLogin()
            reply(response)
        }
    }

    @objc func importCodexBarAntigravityAccounts(with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let response = AiQuotaEngine.shared.importCodexBarAntigravityAccounts()
            reply(response)
        }
    }

    @objc func startProviderOAuthLogin(_ providerId: String, with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let response = AiQuotaEngine.shared.startProviderOAuthLogin(providerId: providerId)
            reply(response)
        }
    }

    @objc func exchangeProviderOAuthCode(_ providerId: String, code: String, verifier: String, state: String, with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let response = AiQuotaEngine.shared.exchangeProviderOAuthCode(providerId: providerId, code: code, verifier: verifier, state: state)
            reply(response)
        }
    }

    @objc func importLocalProviderAccount(_ providerId: String, with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let response = AiQuotaEngine.shared.importLocalProviderAccount(providerId: providerId)
            reply(response)
        }
    }

    @objc func fetchAiBillingSummary(_ forceRescan: Bool, with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            let response = AiQuotaEngine.shared.fetchBillingSummary(forceRescan: forceRescan)
            reply(response)
        }
    }

    // MARK: - Live Activity Phase 2 Helpers (Unsandboxed)

    private func realUserHomeDirectoryURL() -> URL {
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: dir), isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    @objc func writeLiveActivityDiscoveryFile(_ jsonContent: String, with reply: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            do {
                let dir = self.realUserHomeDirectoryURL().appendingPathComponent(".lingyu", isDirectory: true)
                try FileManager.default.createDirectory(
                    at: dir,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
                let fileURL = dir.appendingPathComponent("api.json")
                guard let data = jsonContent.data(using: .utf8) else {
                    reply(false)
                    return
                }
                try data.write(to: fileURL, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
                reply(true)
            } catch {
                reply(false)
            }
        }
    }

    @objc func removeLiveActivityDiscoveryFile(with reply: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            let fileURL = self.realUserHomeDirectoryURL()
                .appendingPathComponent(".lingyu", isDirectory: true)
                .appendingPathComponent("api.json")
            try? FileManager.default.removeItem(at: fileURL)
            reply(true)
        }
    }

    private func runHelperSubprocess(
        executablePath: String,
        arguments: [String],
        stdinText: String? = nil,
        timeout: TimeInterval = 4.5
    ) -> String? {
        guard FileManager.default.isExecutableFile(atPath: executablePath) else { return nil }
        let realHome = self.realUserHomeDirectoryURL().path
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executablePath)
        proc.arguments = arguments

        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        env["HOME"] = realHome
        env["GH_CONFIG_DIR"] = (realHome as NSString).appendingPathComponent(".config/gh")
        if let pw = getpwuid(getuid()), let name = pw.pointee.pw_name {
            env["USER"] = String(cString: name)
            env["LOGNAME"] = String(cString: name)
        }
        proc.environment = env

        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in exited.signal() }

        var inPipe: Pipe? = nil
        if stdinText != nil {
            let p = Pipe()
            proc.standardInput = p
            inPipe = p
        }

        do {
            try proc.run()
        } catch {
            return nil
        }

        // Drain concurrently. A process list can exceed the pipe capacity before ps exits.
        let deadline = DispatchTime.now() + timeout
        let output = NSMutableData()
        let reader = DispatchGroup()
        DispatchQueue.global(qos: .utility).async(group: reader) {
            output.append(outPipe.fileHandleForReading.readDataToEndOfFile())
        }
        if let stdinText, let inPipe {
            if let data = stdinText.data(using: .utf8) {
                inPipe.fileHandleForWriting.write(data)
            }
            try? inPipe.fileHandleForWriting.close()
        }

        guard exited.wait(timeout: deadline) == .success else {
            if proc.isRunning { proc.terminate() }
            return nil
        }
        guard proc.terminationStatus == 0, reader.wait(timeout: deadline) == .success else { return nil }
        let raw = String(data: output as Data, encoding: .utf8) ?? ""
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    @objc func readGitHubCliToken(with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            let realHome = self.realUserHomeDirectoryURL().path

            // Tier 1: Direct `gh auth token` (now inside interactive Aqua session via JoinExistingSession=true)
            let ghCandidates = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh", "/usr/bin/gh"]
            if let ghPath = ghCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }),
               let tok = self.runHelperSubprocess(executablePath: ghPath, arguments: ["auth", "token"], timeout: 4.5) {
                reply(tok)
                return
            }

            // Tier 2: Plaintext `oauth_token:` in ~/.config/gh/hosts.yml (when user logged in with --insecure-storage)
            let hostsPath = (realHome as NSString).appendingPathComponent(".config/gh/hosts.yml")
            if let yaml = try? String(contentsOfFile: hostsPath, encoding: .utf8) {
                for line in yaml.components(separatedBy: .newlines) {
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    if trimmed.hasPrefix("oauth_token:") {
                        let val = trimmed.dropFirst("oauth_token:".count)
                            .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\"'")))
                        if !val.isEmpty {
                            reply(val)
                            return
                        }
                    }
                }
            }

            // Tier 3: Apple-signed /usr/bin/security directly reading gh:github.com (decodes go-keyring-base64:)
            let loginKeychain = (realHome as NSString).appendingPathComponent("Library/Keychains/login.keychain-db")
            if let rawSec = self.runHelperSubprocess(
                executablePath: "/usr/bin/security",
                arguments: ["find-generic-password", "-s", "gh:github.com", "-w", loginKeychain],
                timeout: 4.0
            ) {
                if rawSec.hasPrefix("go-keyring-base64:") {
                    let b64 = String(rawSec.dropFirst("go-keyring-base64:".count))
                    if let data = Data(base64Encoded: b64),
                       let decoded = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !decoded.isEmpty {
                        reply(decoded)
                        return
                    }
                } else {
                    reply(rawSec)
                    return
                }
            }

            // Tier 4: macOS git-credential-osxkeychain for github.com
            if let credOut = self.runHelperSubprocess(
                executablePath: "/usr/bin/git",
                arguments: ["credential-osxkeychain", "get"],
                stdinText: "protocol=https\nhost=github.com\n\n",
                timeout: 4.0
            ) {
                for line in credOut.components(separatedBy: .newlines) where line.hasPrefix("password=") {
                    let pw = String(line.dropFirst("password=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !pw.isEmpty {
                        reply(pw)
                        return
                    }
                }
            }

            reply(nil)
        }
    }

    // MARK: - AI Coding Agent Phase 3 Helpers (Unsandboxed Tail Probe & Claude Code Hooks)

    private func readTailLines(at path: String, maxBytes: Int = 6144) -> [String] {
        guard let fh = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? fh.close() }
        let fileSize = (try? fh.seekToEnd()) ?? 0
        let start = fileSize > UInt64(maxBytes) ? fileSize - UInt64(maxBytes) : 0
        try? fh.seek(toOffset: start)
        let data = fh.readDataToEndOfFile()
        let text = String(decoding: data, as: UTF8.self)
        var lines = text.components(separatedBy: .newlines)
        // If we sought into the middle of the file, drop the potentially truncated first line
        if start > 0 && !lines.isEmpty {
            lines.removeFirst()
        }
        return lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    private func mapCodingToolAction(_ rawName: String) -> String {
        let lower = rawName.lowercased()
        if lower.contains("run_command") || lower.contains("bash") || lower.contains("exec") || lower.contains("shell") {
            return "执行终端命令"
        }
        if lower.contains("edit") || lower.contains("write") || lower.contains("patch") || lower.contains("replace") {
            return "编辑代码中"
        }
        if lower.contains("read") || lower.contains("grep") || lower.contains("find") || lower.contains("list") {
            return "检索代码库"
        }
        if lower.contains("search_web") || lower.contains("browser") || lower.contains("fetch") {
            return "检索资料中"
        }
        return "思考处理中"
    }

    // Event delivery and probes share a serial queue. Never cache raw transcript lines.
    private let probeQueue = DispatchQueue(label: "LingYu.agent.sessions", qos: .utility)
    private var sessionIndexes: [URL: SessionIndex] = [:]
    private var lastProbe = Date.distantPast

    private final class SessionIndex {
        final class Changes {
            var paths = Set<String>()
            var rebuild = true
        }
        let changes = Changes()
        var stream: FSEventStreamRef?
        var newest: (url: URL, mtime: Date)?
        var recent: [String: Date] = [:]
        var scanned = Date.distantPast

        // Reuse only the small display payload per path until a write, status deadline, or host-liveness change.
        private var cachedByPath: [String: (date: Date, phase: Int, hostAlive: Bool, item: [String: Any]?)] = [:]

        func activity(for file: (url: URL, mtime: Date), age: TimeInterval, hostAlive: Bool = false,
                      parse: () -> [String: Any]?) -> [String: Any]? {
            let maxAge: TimeInterval = hostAlive ? 1800 : 130
            guard age <= maxAge else {
                cachedByPath.removeValue(forKey: file.url.path)
                return nil
            }
            let phase = age < 4 ? 0 : age <= 12 ? 1 : age <= 30 ? 2 : age <= 120 ? 3 : 4
            if let cached = cachedByPath[file.url.path],
               cached.date == file.mtime,
               cached.phase == phase,
               cached.hostAlive == hostAlive {
                return cached.item
            }
            let item = parse()
            cachedByPath[file.url.path] = (file.mtime, phase, hostAlive, item)
            if cachedByPath.count > 24 {
                let keepPaths = Set(recent.keys)
                cachedByPath = cachedByPath.filter { keepPaths.contains($0.key) || $0.key == file.url.path }
            }
            return item
        }

        init(root: URL, queue: DispatchQueue) {
            var context = FSEventStreamContext(
                version: 0, info: Unmanaged.passUnretained(changes).toOpaque(),
                retain: { UnsafeRawPointer(Unmanaged<Changes>.fromOpaque($0!).retain().toOpaque()) },
                release: { Unmanaged<Changes>.fromOpaque($0!).release() }, copyDescription: nil)
            let flags = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes
            guard let stream = FSEventStreamCreate(nil, { _, info, count, paths, flags, _ in
                guard let info else { return }
                let changes = Unmanaged<Changes>.fromOpaque(info).takeUnretainedValue()
                let names = unsafeBitCast(paths, to: NSArray.self)
                for i in 0..<count {
                    let flag = Int(flags[i])
                    if flag & (kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped |
                               kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagEventIdsWrapped) != 0 ||
                       (flag & kFSEventStreamEventFlagItemIsDir != 0 &&
                        flag & (kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed) != 0) ||
                       changes.paths.count >= 256 {
                        changes.rebuild = true
                        break
                    }
                    if let name = names[i] as? String { changes.paths.insert(name) }
                }
            }, &context, [root.path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
               0.25, FSEventStreamCreateFlags(flags)) else { return }
            FSEventStreamSetDispatchQueue(stream, queue)
            guard FSEventStreamStart(stream) else {
                FSEventStreamInvalidate(stream)
                FSEventStreamRelease(stream)
                return
            }
            self.stream = stream
        }

        deinit {
            if let stream {
                FSEventStreamStop(stream)
                FSEventStreamInvalidate(stream)
                FSEventStreamRelease(stream)
            }
        }
    }

    private func findRecentFiles(
        under root: URL,
        matchingFileName exactName: String?,
        pathExtension ext: String?,
        maxDepth: Int = 4,
        maxCount: Int = 4,
        maxAge: TimeInterval = 1800
    ) -> [(url: URL, mtime: Date)] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else {
            sessionIndexes[root] = nil
            return []
        }
        let index = sessionIndexes[root] ?? SessionIndex(root: root, queue: probeQueue)
        sessionIndexes[root] = index
        let changes = index.changes
        defer { changes.paths.removeAll(keepingCapacity: true) }
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]
        let now = Date()
        func modified(_ url: URL) -> Date? {
            if let exactName, url.lastPathComponent != exactName { return nil }
            if let ext, url.pathExtension.lowercased() != ext { return nil }
            guard let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true, values.isSymbolicLink == false else { return nil }
            return values.contentModificationDate
        }
        func consider(_ url: URL) {
            if let date = modified(url) {
                if date > (index.newest?.mtime ?? .distantPast) {
                    index.newest = (url, date)
                }
                if now.timeIntervalSince(date) <= maxAge {
                    index.recent[url.path] = date
                }
            }
        }
        // Refresh tracked active files even when their latest write is still being coalesced.
        var removedTracked = false
        for (path, _) in index.recent {
            let url = URL(fileURLWithPath: path)
            if let date = modified(url) {
                if now.timeIntervalSince(date) <= maxAge {
                    index.recent[path] = date
                } else {
                    index.recent.removeValue(forKey: path)
                }
                if date > (index.newest?.mtime ?? .distantPast) || index.newest?.url.path == path {
                    index.newest = (url, date)
                }
            } else {
                index.recent.removeValue(forKey: path)
                if index.newest?.url.path == path {
                    removedTracked = true
                }
            }
        }
        if let last = index.newest, index.recent[last.url.path] == nil {
            let url = URL(fileURLWithPath: last.url.path)
            if let date = modified(url), date >= last.mtime {
                index.newest = (url, date)
                if now.timeIntervalSince(date) <= maxAge {
                    index.recent[url.path] = date
                }
            } else {
                removedTracked = true
            }
        }
        if removedTracked {
            changes.rebuild = true
        }
        if changes.rebuild || index.stream == nil || now.timeIntervalSince(index.scanned) >= 300 {
            guard let files = fm.enumerator(at: root, includingPropertiesForKeys: Array(keys),
                                            options: [.skipsPackageDescendants]) else { return [] }
            index.newest = nil
            index.recent.removeAll(keepingCapacity: true)
            for case let url as URL in files {
                if files.level >= maxDepth { files.skipDescendants() }
                if files.level <= maxDepth { consider(url) }
            }
            index.scanned = now
            changes.rebuild = false
        } else if !changes.paths.isEmpty {
            let prefix = root.path + "/"
            let resolvedPrefix = root.resolvingSymlinksInPath().path + "/"
            for path in changes.paths where path.hasPrefix(prefix) {
                guard path.dropFirst(prefix.count).split(separator: "/").count <= maxDepth else { continue }
                let url = URL(fileURLWithPath: path)
                guard url.resolvingSymlinksInPath().path == resolvedPrefix + path.dropFirst(prefix.count) else { continue }
                consider(url)
            }
        }
        // Keep only the top recent candidates to bound memory and stat work.
        let sortedRecent = index.recent
            .filter { now.timeIntervalSince($0.value) <= maxAge }
            .sorted { $0.value > $1.value }
        let kept = Array(sortedRecent.prefix(max(maxCount, 12)))
        index.recent = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        if let top = kept.first, (index.newest == nil || top.value >= index.newest!.mtime) {
            index.newest = (URL(fileURLWithPath: top.key), top.value)
        }
        return kept.prefix(maxCount).map { (URL(fileURLWithPath: $0.key), $0.value) }
    }

    private func findNewestFile(under root: URL, matchingFileName exactName: String?, pathExtension ext: String?, maxDepth: Int = 4) -> (url: URL, mtime: Date)? {
        _ = findRecentFiles(under: root, matchingFileName: exactName, pathExtension: ext, maxDepth: maxDepth, maxCount: 4, maxAge: 1800)
        return sessionIndexes[root]?.newest
    }

    private func parseISO8601Date(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        let frac = ISO8601DateFormatter()
        frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = frac.date(from: raw) { return d }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: raw)
    }

    private var cachedProcessNames: (at: Date, names: [String])?

    private func isAnyProcessRunning(matching keywords: [String], now: Date) -> Bool {
        let names: [String]
        if let cached = cachedProcessNames, now.timeIntervalSince(cached.at) < 6 {
            names = cached.names
        } else {
            var collected: [String] = []
            let count = proc_listallpids(nil, 0)
            if count > 0 {
                var pids = [pid_t](repeating: 0, count: Int(count) + 32)
                let bytes = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
                let actual = max(0, Int(bytes) / MemoryLayout<pid_t>.stride)
                var nameBuf = [CChar](repeating: 0, count: 128)
                for i in 0..<actual {
                    let pid = pids[i]
                    guard pid > 0 else { continue }
                    let len = proc_name(pid, &nameBuf, UInt32(nameBuf.count))
                    if len > 0 {
                        collected.append(String(cString: nameBuf).lowercased())
                    }
                }
            }
            cachedProcessNames = (now, collected)
            names = collected
        }
        for kw in keywords {
            let lower = kw.lowercased()
            if names.contains(where: { $0.contains(lower) }) {
                return true
            }
        }
        return false
    }

    private func sanitizedSessionToken(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let s = String(cleaned)
        return s.isEmpty ? "default" : String(s.prefix(40))
    }

    @objc func probeCodingAgentSessions(with reply: @escaping (String?) -> Void) {
        probeQueue.async {
            let realHome = self.realUserHomeDirectoryURL()
            let now = Date()
            self.lastProbe = now
            self.probeQueue.asyncAfter(deadline: .now() + 12) { [weak self] in
                guard let self, Date().timeIntervalSince(self.lastProbe) >= 11 else { return }
                self.sessionIndexes.removeAll()
                self.cachedProcessNames = nil
            }
            var detected: [[String: Any]] = []

            // 1. Antigravity (~/.gemini/antigravity/brain/*/.system_generated/logs/transcript.jsonl) — multi-session
            let agRoot = realHome.appendingPathComponent(".gemini/antigravity/brain", isDirectory: true)
            let agFiles = self.findRecentFiles(under: agRoot, matchingFileName: "transcript.jsonl", pathExtension: nil, maxDepth: 4, maxCount: 4, maxAge: 1800)
            var agHostAliveCache: Bool? = nil
            for agFile in agFiles {
                let age = now.timeIntervalSince(agFile.mtime)
                let hostAlive: Bool = {
                    guard age > 120 else { return false }
                    if let cached = agHostAliveCache { return cached }
                    let alive = self.isAnyProcessRunning(matching: ["antigravity", "language_server"], now: now)
                    agHostAliveCache = alive
                    return alive
                }()
                if let item = self.sessionIndexes[agRoot]?.activity(for: agFile, age: age, hostAlive: hostAlive, parse: {
                    let lines = self.readTailLines(at: agFile.url.path, maxBytes: 131_072)
                    var status = "running"
                    var action = "思考处理中"
                    var summary = ""
                    var taskStartedAt: Double = 0
                    var lastToolAction: String? = nil
                    var explicitFallback: Double?

                    // Walk backwards to anchor the overall turn start (most recent USER_INPUT) and latest tool call
                    for rawLine in lines.reversed() {
                        guard let data = rawLine.data(using: .utf8),
                              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                        else { continue }

                        let t = (obj["type"] as? String) ?? ""
                        let src = (obj["source"] as? String) ?? ""
                        if lastToolAction == nil,
                           let tc = obj["tool_calls"] as? [[String: Any]],
                           let first = tc.first,
                           let name = first["name"] as? String {
                            lastToolAction = self.mapCodingToolAction(name)
                        }
                        // Tool approvals can also carry USER_EXPLICIT. Prefer a real user turn.
                        if t.isEmpty && src == "USER_EXPLICIT" && explicitFallback == nil {
                            explicitFallback = self.parseISO8601Date(obj["created_at"] as? String)?.timeIntervalSince1970
                        }
                        if t == "USER_INPUT" {
                            if let ts = self.parseISO8601Date(obj["created_at"] as? String) {
                                taskStartedAt = ts.timeIntervalSince1970
                            }
                            break
                        }
                    }

                    if taskStartedAt == 0 { taskStartedAt = explicitFallback ?? 0 }

                    if let last = lines.last,
                       let data = last.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        let typeStr = (obj["type"] as? String) ?? ""
                        let stepStatus = (obj["status"] as? String) ?? ""
                        let toolCalls = obj["tool_calls"] as? [Any]
                        let content = (obj["content"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

                        if let toolCalls, !toolCalls.isEmpty {
                            if age <= 30 || stepStatus.uppercased() == "RUNNING" {
                                status = "running"
                            } else if age <= 120 {
                                status = "quiet"
                            } else {
                                status = "unknown"
                            }
                            if let first = toolCalls.first as? [String: Any], let name = first["name"] as? String {
                                action = self.mapCodingToolAction(name)
                            } else {
                                action = "调用工具中"
                            }
                        } else if stepStatus.uppercased() == "FAILED" || stepStatus.uppercased() == "ERROR" {
                            status = "error"
                            action = "执行失败"
                            let cleaned = content.replacingOccurrences(of: "\n", with: " ")
                            summary = String(cleaned.prefix(24))
                        } else if typeStr == "PLANNER_RESPONSE" && stepStatus.uppercased() != "RUNNING" && !content.isEmpty && age >= 4 {
                            status = "success"
                            action = "已完成回复"
                            let cleaned = content.replacingOccurrences(of: "\n", with: " ")
                            summary = String(cleaned.prefix(24))
                        } else if stepStatus.uppercased() == "RUNNING" || age <= 30 {
                            status = "running"
                            action = lastToolAction ?? (typeStr.isEmpty ? "处理任务中" : self.mapCodingToolAction(typeStr))
                        } else if age <= 120 {
                            status = "quiet"
                            action = lastToolAction ?? "暂无新输出"
                        } else {
                            status = "unknown"
                            action = "状态未知"
                        }
                    }

                    let sessionKey = agFile.url
                        .deletingLastPathComponent()
                        .deletingLastPathComponent()
                        .deletingLastPathComponent()
                        .lastPathComponent
                    let safeToken = self.sanitizedSessionToken(sessionKey)

                    if status == "running" || status == "quiet" || status == "unknown" || ((status == "success" || status == "error") && age <= 15) {
                        return [
                            "id": "agent.antigravity.\(safeToken)",
                            "agent": "antigravity",
                            "label": "Antigravity",
                            "status": status,
                            "action": action,
                            "summary": summary,
                            "sessionKey": sessionKey,
                            "taskStartedAt": taskStartedAt,
                            "updatedAt": agFile.mtime.timeIntervalSince1970,
                            "appIdentifier": "Antigravity"
                        ]
                    }
                    return nil
                }) {
                    detected.append(item)
                }
            }

            // 2. Codex CLI (~/.codex/sessions/**/*.jsonl) — multi-session
            let codexRoot = realHome.appendingPathComponent(".codex/sessions", isDirectory: true)
            let cxFiles = self.findRecentFiles(under: codexRoot, matchingFileName: nil, pathExtension: "jsonl", maxDepth: 5, maxCount: 4, maxAge: 1800)
            var cxHostAliveCache: Bool? = nil
            for cxFile in cxFiles {
                let age = now.timeIntervalSince(cxFile.mtime)
                let hostAlive: Bool = {
                    guard age > 120 else { return false }
                    if let cached = cxHostAliveCache { return cached }
                    let alive = self.isAnyProcessRunning(matching: ["codex"], now: now)
                    cxHostAliveCache = alive
                    return alive
                }()
                if let item = self.sessionIndexes[codexRoot]?.activity(for: cxFile, age: age, hostAlive: hostAlive, parse: {
                    let lines = self.readTailLines(at: cxFile.url.path, maxBytes: 131_072)
                    var status = "running"
                    var action = "执行任务中"
                    var summary = ""
                    var taskStartedAt: Double = 0
                    var latestActionHint: String? = nil

                    // Walk backwards to anchor overall Codex task_started timestamp (never reset on intermediate sub-commands!)
                    for rawLine in lines.reversed() {
                        guard let data = rawLine.data(using: .utf8),
                              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                        else { continue }
                        let payload = obj["payload"] as? [String: Any]
                        let topType = (obj["type"] as? String ?? "").lowercased()
                        let pType = ((payload?["type"] as? String) ?? topType).lowercased()

                        if latestActionHint == nil {
                            if let fnName = payload?["name"] as? String, !fnName.isEmpty {
                                latestActionHint = self.mapCodingToolAction(fnName)
                            } else if pType.contains("exec") || pType.contains("shell") || pType.contains("command") || pType.contains("patch") || pType.contains("edit") {
                                latestActionHint = self.mapCodingToolAction(pType)
                            }
                        }

                        if pType == "task_started" || pType == "user_message" || topType == "turn_context" {
                            if let ts = self.parseISO8601Date(obj["timestamp"] as? String) {
                                taskStartedAt = ts.timeIntervalSince1970
                            }
                            if pType == "task_started" || pType == "user_message" {
                                break
                            }
                        }
                    }

                    if let last = lines.last,
                       let data = last.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        let payload = obj["payload"] as? [String: Any]
                        let pType = ((payload?["type"] as? String) ?? (obj["type"] as? String) ?? "").lowercased()
                        let msg = (payload?["last_agent_message"] as? String) ?? (payload?["message"] as? String) ?? ""

                        // Distinguish explicit success vs explicit error/abort vs quiet (>30s) vs unknown (>120s)
                        if pType == "turn_aborted" || pType == "task_failed" || pType == "error" {
                            status = "error"
                            action = "任务已中断"
                            let cleaned = msg.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
                            summary = String(cleaned.prefix(24))
                        } else if pType == "task_complete" || pType == "turn_complete" {
                            status = "success"
                            action = "任务已完成"
                            let cleaned = msg.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
                            summary = String(cleaned.prefix(24))
                        } else if age <= 30 {
                            status = "running"
                            action = latestActionHint ?? self.mapCodingToolAction(pType)
                        } else if age <= 120 {
                            status = "quiet"
                            action = latestActionHint ?? "暂无新输出"
                        } else {
                            status = "unknown"
                            action = "状态未知"
                        }
                    }

                    let stem = cxFile.url.deletingPathExtension().lastPathComponent
                    let safeToken = self.sanitizedSessionToken(stem)

                    if status == "running" || status == "quiet" || status == "unknown" || ((status == "success" || status == "error") && age <= 15) {
                        return [
                            "id": "agent.codex.\(safeToken)",
                            "agent": "codex",
                            "label": "Codex",
                            "status": status,
                            "action": action,
                            "summary": summary,
                            "sessionKey": cxFile.url.lastPathComponent,
                            "taskStartedAt": taskStartedAt,
                            "updatedAt": cxFile.mtime.timeIntervalSince1970,
                            "appIdentifier": "com.apple.Terminal"
                        ]
                    }
                    return nil
                }) {
                    detected.append(item)
                }
            }

            if let data = try? JSONSerialization.data(withJSONObject: detected, options: []),
               let json = String(data: data, encoding: .utf8) {
                reply(json)
            } else {
                reply("[]")
            }
        }
    }

    @objc func getClaudeCodeHooksStatus(with reply: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            let settingsURL = self.realUserHomeDirectoryURL()
                .appendingPathComponent(".claude/settings.json")
            guard let text = try? String(contentsOf: settingsURL, encoding: .utf8) else {
                reply(false)
                return
            }
            reply(text.contains("claude-hook.sh"))
        }
    }

    @objc func installClaudeCodeHooks(_ includePermissionHook: Bool, with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            let realHome = self.realUserHomeDirectoryURL()
            let lingyuDir = realHome.appendingPathComponent(".lingyu", isDirectory: true)
            let hookScriptURL = lingyuDir.appendingPathComponent("claude-hook.sh")
            let claudeDir = realHome.appendingPathComponent(".claude", isDirectory: true)
            let settingsURL = claudeDir.appendingPathComponent("settings.json")

            do {
                try fm.createDirectory(at: lingyuDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try fm.createDirectory(at: claudeDir, withIntermediateDirectories: true)

                let scriptContent = """
                #!/usr/bin/env bash
                # LingYu Live Activity Hook for Claude Code (managed by LingYu)
                set -u
                EVENT="${1:-PreToolUse}"
                CFG="$HOME/.lingyu/api.json"
                [ -f "$CFG" ] || exit 0
                python3 - "$EVENT" "$CFG" 3<&0 <<'PYEOF'
                import json, os, sys, time, urllib.request

                event, cfg_path = sys.argv[1:3]
                try:
                    cfg = json.load(open(cfg_path))
                    port, tok = cfg["port"], cfg["token"]
                except Exception:
                    sys.exit(0)

                try:
                    with os.fdopen(3, encoding="utf-8") as stream:
                        data = json.load(stream)
                except Exception:
                    data = {}

                tool = str(data.get("tool_name") or data.get("tool") or "")
                session = str(data.get("session_id") or "default")[:64]
                act_id = f"agent.claude.{session}"

                def post(path, body, timeout=2.5):
                    req = urllib.request.Request(
                        f"http://127.0.0.1:{port}{path}",
                        data=json.dumps(body).encode("utf-8"),
                        headers={"Authorization": f"Bearer {tok}", "Content-Type": "application/json"},
                        method="POST",
                    )
                    with urllib.request.urlopen(req, timeout=timeout) as r:
                        return json.loads(r.read().decode("utf-8", errors="ignore") or "{}")

                try:
                    if event == "PermissionRequest":
                        title = f"Claude 待确认：{tool or '执行操作'}"
                        res = post("/v1/approvals", {
                            "id": f"approval.claude.{session}",
                            "title": title,
                            "compactText": "待审批",
                            "timeoutSeconds": 55,
                        }, timeout=58)
                        dec = res.get("decision")
                        if dec in ("allow", "deny"):
                            print(json.dumps({
                                "hookSpecificOutput": {
                                    "hookEventName": "PermissionRequest",
                                    "decision": {"behavior": dec}
                                }
                            }))
                    elif event == "Stop":
                        msg = str(data.get("message") or data.get("last_assistant_message") or "本轮任务已完成").replace("\\n", " ")[:18]
                        post("/v1/activities", {
                            "id": act_id, "source": "ai_agent", "priority": 64, "status": "success",
                            "title": f"Claude 完成 · {msg}", "compactText": "✓",
                            "icon": "claude", "accentHex": "#22C55E", "ttlSeconds": 6, "dismissible": True
                        })
                    elif event == "Notification":
                        msg = str(data.get("message") or "需要你的注意").replace("\\n", " ")[:24]
                        post("/v1/activities", {
                            "id": act_id, "source": "ai_agent", "priority": 96, "status": "waiting",
                            "title": f"Claude · {msg}", "compactText": "待确认",
                            "icon": "claude", "accentHex": "#F59E0B", "ttlSeconds": 45, "dismissible": True
                        })
                    else:
                        label = f"使用 {tool}" if tool else "处理任务中"
                        post("/v1/activities", {
                            "id": act_id, "source": "ai_agent", "priority": 60, "status": "running",
                            "isIndeterminate": True, **({"startedAt": time.time()} if event == "UserPromptSubmit" else {}),
                            "title": f"Claude · {label}", "compactText": tool[:10] if tool else "运行中",
                            "icon": "claude", "accentHex": "#A855F7", "ttlSeconds": 90, "dismissible": True
                        })
                except Exception:
                    pass
                PYEOF
                """
                var rootObj: [String: Any] = [:]
                if fm.fileExists(atPath: settingsURL.path) {
                    let data = try Data(contentsOf: settingsURL)
                    guard let parsed = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                          parsed["hooks"] == nil || parsed["hooks"] is [String: Any] else {
                        reply("Claude 配置无法解析，已保留原文件")
                        return
                    }
                    rootObj = parsed
                }

                var hooksObj = (rootObj["hooks"] as? [String: Any]) ?? [:]
                let events = includePermissionHook
                    ? ["UserPromptSubmit", "PreToolUse", "PostToolUse", "Notification", "Stop", "PermissionRequest"]
                    : ["UserPromptSubmit", "PreToolUse", "PostToolUse", "Notification", "Stop"]

                // Remove any prior LingYu hooks cleanly first
                for evName in ["UserPromptSubmit", "PreToolUse", "PostToolUse", "Notification", "Stop", "PermissionRequest"] {
                    if let arr = hooksObj[evName] as? [[String: Any]] {
                        let filtered = arr.filter { entry in
                            guard let data = try? JSONSerialization.data(withJSONObject: entry),
                                  let str = String(data: data, encoding: .utf8) else { return true }
                            return !str.contains("claude-hook.sh")
                        }
                        hooksObj[evName] = filtered
                    }
                }

                for evName in events {
                    guard hooksObj[evName] == nil || hooksObj[evName] is [[String: Any]] else {
                        reply("Claude Hooks 配置格式异常，已保留原文件")
                        return
                    }
                    var arr = (hooksObj[evName] as? [[String: Any]]) ?? []
                    let hookEntry: [String: Any] = [
                        "matcher": "",
                        "hooks": [
                            [
                                "type": "command",
                                "command": "\"\(hookScriptURL.path)\" \(evName)"
                            ]
                        ]
                    ]
                    arr.append(hookEntry)
                    hooksObj[evName] = arr
                }

                rootObj["hooks"] = hooksObj
                let outData = try JSONSerialization.data(withJSONObject: rootObj, options: [.prettyPrinted, .sortedKeys])
                try scriptContent.write(to: hookScriptURL, atomically: true, encoding: .utf8)
                try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hookScriptURL.path)

                try outData.write(to: settingsURL, options: .atomic)
                reply(nil)
            } catch {
                reply("安装失败：\(error.localizedDescription)")
            }
        }
    }

    @objc func uninstallClaudeCodeHooks(with reply: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            let realHome = self.realUserHomeDirectoryURL()
            let hookScriptURL = realHome.appendingPathComponent(".lingyu/claude-hook.sh")
            let settingsURL = realHome.appendingPathComponent(".claude/settings.json")

            try? fm.removeItem(at: hookScriptURL)

            if let existingData = try? Data(contentsOf: settingsURL),
               var rootObj = (try? JSONSerialization.jsonObject(with: existingData)) as? [String: Any],
               var hooksObj = rootObj["hooks"] as? [String: Any] {
                for evName in Array(hooksObj.keys) {
                    if let arr = hooksObj[evName] as? [[String: Any]] {
                        let filtered = arr.filter { entry in
                            guard let data = try? JSONSerialization.data(withJSONObject: entry),
                                  let str = String(data: data, encoding: .utf8) else { return true }
                            return !str.contains("claude-hook.sh")
                        }
                        if filtered.isEmpty {
                            hooksObj.removeValue(forKey: evName)
                        } else {
                            hooksObj[evName] = filtered
                        }
                    }
                }
                if hooksObj.isEmpty {
                    rootObj.removeValue(forKey: "hooks")
                } else {
                    rootObj["hooks"] = hooksObj
                }
                if let outData = try? JSONSerialization.data(withJSONObject: rootObj, options: [.prettyPrinted, .sortedKeys]) {
                    try? outData.write(to: settingsURL, options: .atomic)
                }
            }
            reply(true)
        }
    }

    // MARK: - Phase 5: Anomaly-Aware Network & High-Load Rescue (Unsandboxed)

    private static let criticalSystemProcessBlacklist: Set<String> = [
        "kernel_task", "launchd", "windowserver", "loginwindow", "finder", "dock",
        "systemuiserver", "controlcenter", "coreservicesuiagent", "mds", "mds_stores",
        "spotlight", "cfprefsd", "distnoted", "syslogd", "configd", "powerd",
        "lingyu", "boringnotchxpchelper", "lingyuwidgetextension"
    ]

    @objc func sampleLingYuProcesses(with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .utility).async { reply(ProcessFootprint.snapshot()) }
    }

    @objc func sampleSystemAnomalyMetrics(includeProcesses: Bool, with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            let (rxBytes, txBytes) = ProcessFootprint.networkTotals() ?? (0, 0)

            // 2. Host normalized CPU tick counters (host_statistics)
            var cpuActive: UInt64 = 0
            var cpuTotal: UInt64 = 0
            var cpuInfo = host_cpu_load_info()
            var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)
            let krCpu = withUnsafeMutablePointer(to: &cpuInfo) { ptr in
                ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                    host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, intPtr, &count)
                }
            }
            if krCpu == KERN_SUCCESS {
                let user = UInt64(cpuInfo.cpu_ticks.0)
                let sys = UInt64(cpuInfo.cpu_ticks.1)
                let idle = UInt64(cpuInfo.cpu_ticks.2)
                let nice = UInt64(cpuInfo.cpu_ticks.3)
                cpuActive = user &+ sys &+ nice
                cpuTotal = cpuActive &+ idle
            }

            // 3. System memory utilization via host_statistics64
            var memPercent: Double = 0
            var vmStats = vm_statistics64()
            var vmCount = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
            let krVm = withUnsafeMutablePointer(to: &vmStats) { ptr in
                ptr.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) { intPtr in
                    host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &vmCount)
                }
            }
            let totalMem = ProcessInfo.processInfo.physicalMemory
            if krVm == KERN_SUCCESS && totalMem > 0 {
                let pageSize = UInt64(vm_kernel_page_size)
                let used = (UInt64(vmStats.active_count) &+ UInt64(vmStats.wire_count) &+ UInt64(vmStats.compressor_page_count)) &* pageSize
                memPercent = min(100.0, max(0.0, (Double(used) / Double(totalMem)) * 100.0))
            }

            // 4. Lightweight top user process scan (only when memory >= 85% or caller requests; cheap ps)
            var topPid: Int32 = 0
            var topName = ""
            var topCpuRaw: Double = 0
            var topMemPct: Double = 0

            if includeProcesses,
               let psOut = self.runHelperSubprocess(executablePath: "/bin/ps", arguments: ["-axo", "pid=,uid=,pcpu=,pmem=,comm="], timeout: 1.5) {
                let myPid = ProcessInfo.processInfo.processIdentifier
                for rawLine in psOut.components(separatedBy: .newlines) {
                    let parts = rawLine.trimmingCharacters(in: .whitespaces).split(maxSplits: 4, omittingEmptySubsequences: true, whereSeparator: { $0.isWhitespace })
                    guard parts.count == 5,
                          let pid = Int32(parts[0]),
                          let uid = UInt32(parts[1]),
                          let pcpu = Double(parts[2]),
                          let pmem = Double(parts[3]),
                          pid > 1, pid != myPid, uid > 0
                    else { continue }

                    let commPath = String(parts[4]).trimmingCharacters(in: .whitespaces)
                    let baseName = URL(fileURLWithPath: commPath).lastPathComponent
                    if Self.criticalSystemProcessBlacklist.contains(baseName.lowercased()) { continue }

                    let score = (memPercent >= 88.0) ? (pmem * 3.0 + pcpu * 0.2) : pcpu
                    let bestScore = (memPercent >= 88.0) ? (topMemPct * 3.0 + topCpuRaw * 0.2) : topCpuRaw
                    if score > bestScore {
                        topPid = pid
                        topName = baseName
                        topCpuRaw = pcpu
                        topMemPct = pmem
                    }
                }
            }

            let payload: [String: Any] = [
                "rxBytes": rxBytes,
                "txBytes": txBytes,
                "cpuActive": cpuActive,
                "cpuTotal": cpuTotal,
                "memPercent": memPercent,
                "cpuCores": max(1, ProcessInfo.processInfo.processorCount),
                "topPid": topPid,
                "topName": topName,
                "topCpuRaw": topCpuRaw,
                "topMemPct": topMemPct
            ]
            if let data = try? JSONSerialization.data(withJSONObject: payload),
               let json = String(data: data, encoding: .utf8) {
                reply(json)
            } else {
                reply(nil)
            }
        }
    }

    @objc func terminateUserProcess(_ pid: Int32, expectedName: String, with reply: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let myPid = ProcessInfo.processInfo.processIdentifier
            let parentPid = getppid()
            guard pid > 1, pid != myPid, pid != parentPid else {
                reply(false)
                return
            }
            let lowerExpected = expectedName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !lowerExpected.isEmpty, !Self.criticalSystemProcessBlacklist.contains(lowerExpected) else {
                reply(false)
                return
            }

            // Verify UID > 0 and process name matches expectedName (prevent PID reuse races or root kills)
            guard let psOut = self.runHelperSubprocess(executablePath: "/bin/ps", arguments: ["-p", "\(pid)", "-o", "uid=,comm="], timeout: 1.5) else {
                reply(false)
                return
            }
            let line = psOut.trimmingCharacters(in: .whitespacesAndNewlines)
            let parts = line.split(maxSplits: 1, omittingEmptySubsequences: true, whereSeparator: { $0.isWhitespace })
            guard parts.count == 2,
                  let uid = UInt32(parts[0]),
                  uid > 0
            else {
                reply(false)
                return
            }
            let actualName = URL(fileURLWithPath: String(parts[1]).trimmingCharacters(in: .whitespaces)).lastPathComponent.lowercased()
            guard actualName == lowerExpected, !Self.criticalSystemProcessBlacklist.contains(actualName) else {
                reply(false)
                return
            }

            let rc = Darwin.kill(pid, SIGTERM)
            reply(rc == 0)
        }
    }

    // MARK: - NetEase Cloud Music Exact Local SongId Resolver (Unsandboxed Read-Only SQLite)

    @objc func resolveNetEaseSongId(_ title: String, duration: Double, with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let candidatePaths = [
                "\(home)/Library/Application Support/com.netease.163music/Documents/storage/sqlite_storage.sqlite3",
                "\(home)/Library/Containers/com.netease.163music/Data/Documents/storage/sqlite_storage.sqlite3"
            ]

            let existing = candidatePaths.compactMap { path -> (String, Date)? in
                guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                      let mtime = attrs[.modificationDate] as? Date else { return nil }
                return (path, mtime)
            }
            guard let newestPath = existing.max(by: { $0.1 < $1.1 })?.0 else {
                reply(nil)
                return
            }

            var db: OpaquePointer?
            guard sqlite3_open_v2(newestPath, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
                  let db else {
                if let db { sqlite3_close(db) }
                reply(nil)
                return
            }
            defer { sqlite3_close(db) }

            var stmt: OpaquePointer?
            let sql = "SELECT id, jsonStr FROM historyTracks ORDER BY playtime DESC LIMIT 6;"
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                reply(nil)
                return
            }
            defer { sqlite3_finalize(stmt) }

            struct Row {
                let id: String
                let name: String
                let durationSec: Double
            }

            var rows: [Row] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let idCStr = sqlite3_column_text(stmt, 0) else { continue }
                let id = String(cString: idCStr).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !id.isEmpty else { continue }

                var name = ""
                var durSec: Double = 0
                if let jsonCStr = sqlite3_column_text(stmt, 1) {
                    let jsonStr = String(cString: jsonCStr)
                    if let data = jsonStr.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        name = (obj["name"] as? String) ?? ""
                        if let dMs = obj["duration"] as? Double {
                            durSec = dMs / 1000.0
                        } else if let dMsInt = obj["duration"] as? Int {
                            durSec = Double(dMsInt) / 1000.0
                        }
                    }
                }
                rows.append(Row(id: id, name: name, durationSec: durSec))
            }

            func cleanKey(_ s: String) -> String {
                s.lowercased()
                    .replacingOccurrences(of: "\\([^)]*\\)", with: "", options: .regularExpression)
                    .replacingOccurrences(of: "（[^）]*）", with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }

            // 1. Exact raw name match + duration agreement (handles invisible Unicode titles like U+2062!)
            for row in rows {
                if row.name == title && (duration <= 10 || row.durationSec <= 10 || abs(row.durationSec - duration) <= 4.0) {
                    reply(row.id)
                    return
                }
            }
            // 2. Normalized title match + duration agreement
            let normTarget = cleanKey(title)
            if !normTarget.isEmpty {
                for row in rows {
                    let normCand = cleanKey(row.name)
                    if !normCand.isEmpty && (normCand == normTarget || normCand.contains(normTarget) || normTarget.contains(normCand)) {
                        if duration <= 10 || row.durationSec <= 10 || abs(row.durationSec - duration) <= 5.0 {
                            reply(row.id)
                            return
                        }
                    }
                }
            }
            // 3. Most recently played row with tight duration match (within 2.5s)
            if let top = rows.first, duration > 10, top.durationSec > 10, abs(top.durationSec - duration) <= 2.5 {
                reply(top.id)
                return
            }
            reply(nil)
        }
    }

    // MARK: - Targeted Background Media App Menu-Bar Control (AXUIElement by PID)

    /// Triggers a playback command directly on a specific app PID's macOS menu bar
    /// (e.g. NetEase Cloud Music's "控制 -> 暂停/播放/下一个/上一个/随机播放/循环播放")
    /// without stealing focus or sending MediaRemote commands to macOS's system active client (e.g. Douyin).
    func triggerMediaMenuCommand(_ ownerPID: Int32, action: String, with reply: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            guard ownerPID > 0, AXIsProcessTrusted() else {
                reply(false)
                return
            }

            let appElem = AXUIElementCreateApplication(ownerPID)
            var menuBarRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(appElem, kAXMenuBarAttribute as CFString, &menuBarRef) == .success,
                  let menuBarRef,
                  CFGetTypeID(menuBarRef) == AXUIElementGetTypeID() else {
                reply(false)
                return
            }
            let menuBar = unsafeBitCast(menuBarRef, to: AXUIElement.self)

            var topItemsRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(menuBar, kAXChildrenAttribute as CFString, &topItemsRef) == .success,
                  let topItems = topItemsRef as? [AXUIElement], !topItems.isEmpty else {
                reply(false)
                return
            }

            func titleOf(_ el: AXUIElement) -> String {
                var val: CFTypeRef?
                guard AXUIElementCopyAttributeValue(el, kAXTitleAttribute as CFString, &val) == .success,
                      let s = val as? String else { return "" }
                return s.trimmingCharacters(in: .whitespacesAndNewlines)
            }

            func isEnabled(_ el: AXUIElement) -> Bool {
                var val: CFTypeRef?
                guard AXUIElementCopyAttributeValue(el, kAXEnabledAttribute as CFString, &val) == .success,
                      let b = val as? Bool else { return true }
                return b
            }

            // Priority menus first ("控制", "播放", "Controls", "Playback"), then remaining non-system menus
            let priorityMenuTokens = ["控制", "播放", "control", "playback", "music", "音乐"]
            let excludedMenuTokens = ["apple", "编辑", "edit", "窗口", "window", "帮助", "help", "文件", "file", "显示", "view"]

            var orderedTopItems: [AXUIElement] = []
            var secondaryTopItems: [AXUIElement] = []
            for item in topItems {
                let t = titleOf(item).lowercased()
                if t.isEmpty || excludedMenuTokens.contains(where: { t == $0 }) { continue }
                if priorityMenuTokens.contains(where: { t.contains($0) }) {
                    orderedTopItems.append(item)
                } else {
                    secondaryTopItems.append(item)
                }
            }
            orderedTopItems.append(contentsOf: secondaryTopItems)

            let exactCandidates: [String]
            let prefixCandidates: [String]
            switch action {
            case "play":
                exactCandidates = ["播放", "继续播放", "播放/暂停", "play", "resume", "play/pause", "play / pause"]
                prefixCandidates = ["播放", "play"]
            case "pause":
                exactCandidates = ["暂停", "暂停播放", "播放/暂停", "pause", "play/pause", "play / pause"]
                prefixCandidates = ["暂停", "pause"]
            case "togglePlay":
                exactCandidates = ["暂停", "播放", "播放/暂停", "暂停/播放", "pause", "play", "play/pause", "play / pause"]
                prefixCandidates = ["暂停", "播放", "pause", "play"]
            case "next":
                exactCandidates = ["下一个", "下一首", "下一曲", "切歌", "next", "next track", "next song"]
                prefixCandidates = ["下一个", "下一首", "下一曲", "next track", "next song"]
            case "previous":
                exactCandidates = ["上一个", "上一首", "上一曲", "previous", "previous track", "previous song"]
                prefixCandidates = ["上一个", "上一首", "上一曲", "previous track", "previous song"]
            case "shuffle":
                exactCandidates = ["随机播放", "开启随机播放", "关闭随机播放", "shuffle", "toggle shuffle"]
                prefixCandidates = ["随机播放", "shuffle"]
            case "repeat":
                exactCandidates = ["循环播放", "列表循环", "单曲循环", "repeat", "toggle repeat"]
                prefixCandidates = ["循环播放", "repeat"]
            default:
                reply(false)
                return
            }

            func findMatchingItem(in topBarItem: AXUIElement) -> AXUIElement? {
                var childrenRef: CFTypeRef?
                guard AXUIElementCopyAttributeValue(topBarItem, kAXChildrenAttribute as CFString, &childrenRef) == .success,
                      let subMenus = childrenRef as? [AXUIElement], let menu = subMenus.first else {
                    return nil
                }
                var menuItemsRef: CFTypeRef?
                guard AXUIElementCopyAttributeValue(menu, kAXChildrenAttribute as CFString, &menuItemsRef) == .success,
                      let menuItems = menuItemsRef as? [AXUIElement] else {
                    return nil
                }

                // Pass 1: exact title match
                for mi in menuItems {
                    let raw = titleOf(mi).lowercased()
                    guard !raw.isEmpty, isEnabled(mi) else { continue }
                    if exactCandidates.contains(raw) {
                        return mi
                    }
                }
                // Pass 2: prefix match (excluding unrelated items like "播放列表", "播放历史", "播放队列")
                let blockedWords = ["列表", "历史", "队列", "歌词", "窗口", "模式", "设置", "音量", "playlist", "history", "queue", "lyrics", "volume"]
                for mi in menuItems {
                    let raw = titleOf(mi).lowercased()
                    guard !raw.isEmpty, isEnabled(mi) else { continue }
                    if blockedWords.contains(where: { raw.contains($0) }) { continue }
                    if prefixCandidates.contains(where: { raw.hasPrefix($0) }) {
                        return mi
                    }
                }
                return nil
            }

            for topItem in orderedTopItems {
                if let targetItem = findMatchingItem(in: topItem) {
                    let err = AXUIElementPerformAction(targetItem, kAXPressAction as CFString)
                    if err == .success {
                        reply(true)
                        return
                    }
                }
            }

            reply(false)
        }
    }
}
