//
//  BoringNotchXPCHelper.swift
//  BoringNotchXPCHelper
//
//  Created by Alexander on 2025-11-16.
//

import Foundation
import ApplicationServices
import IOKit
import CoreGraphics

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
            guard AXIsProcessTrusted() else {
                reply(false)
                return
            }

            let pt = CGPoint(x: screenX, y: screenY)
            if moveCursor {
                CGWarpMouseCursorPosition(pt)
                CGAssociateMouseAndMouseCursorPosition(1)
                if let moveEv = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left) {
                    moveEv.post(tap: .cghidEventTap)
                }
                usleep(22_000)
            }

            let total = Int(deltaLines)
            guard total != 0 else {
                reply(true)
                return
            }

            // Split into smooth micro-pulses so WebKit/Chromium/Electron/AppKit scroll views advance evenly
            let sign = total < 0 ? -1 : 1
            var remaining = abs(total)
            while remaining > 0 {
                let step = min(2, remaining) * sign
                remaining -= abs(step)
                if let ev = CGEvent(
                    scrollWheelEvent2Source: nil,
                    units: .line,
                    wheelCount: 1,
                    wheel1: Int32(step),
                    wheel2: 0,
                    wheel3: 0
                ) {
                    ev.location = pt
                    ev.post(tap: .cghidEventTap)
                }
                if remaining > 0 {
                    usleep(16_000)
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

    @objc func readGitHubCliToken(with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            let candidates = [
                "/opt/homebrew/bin/gh",
                "/usr/local/bin/gh",
                "/usr/bin/gh"
            ]
            guard let ghPath = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
                reply(nil)
                return
            }

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: ghPath)
            proc.arguments = ["auth", "token"]
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
            env["HOME"] = self.realUserHomeDirectoryURL().path
            proc.environment = env

            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe

            do {
                try proc.run()
            } catch {
                reply(nil)
                return
            }

            let deadline = Date().addingTimeInterval(4.5)
            while proc.isRunning && Date() < deadline {
                usleep(40_000)
            }
            if proc.isRunning {
                proc.terminate()
                reply(nil)
                return
            }

            guard proc.terminationStatus == 0 else {
                reply(nil)
                return
            }
            let raw = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            reply(token.isEmpty ? nil : token)
        }
    }
}
