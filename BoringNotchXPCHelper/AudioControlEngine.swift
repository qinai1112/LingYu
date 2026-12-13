//
//  AudioControlEngine.swift
//  BoringNotchXPCHelper
//
//  Unsandboxed CoreAudio output-device switcher (with automatic HDMI DDC volume bridge)
//  and zero-idle per-app volume mixer (0%–100%) built on native Core Audio Process Taps
//  (macOS 14.2+, zero virtual audio drivers).
//
//  Zero-idle guarantee:
//  - When all apps are at 100% and unmuted, ZERO Process Taps / Aggregate Devices exist (0% CPU).
//  - A tap is created strictly on demand when an app is dimmed below 100% or muted,
//    and destroyed immediately when restored to 100% or when the app exits.
//

import AppKit
import AudioToolbox
import CoreAudio
import Darwin
import Foundation

final class AudioControlEngine {
    static let shared = AudioControlEngine()

    // MARK: - Serializable XPC Snapshots

    struct OutputDeviceSnapshot: Codable {
        let uid: String
        let name: String
        let transport: String    // bluetooth, builtin, hdmi, usb, airplay, other
        let isDefault: Bool
        let supportsNativeVolume: Bool
        let usesDDCVolume: Bool
    }

    struct AudioAppSnapshot: Codable {
        let appKey: String       // Stable owning bundleID or .app path
        let displayName: String
        let bundleID: String
        let appPath: String
        let volume: Double       // 0.0 ... 1.0
        let isMuted: Bool
        let isTapped: Bool
        let isRunningOutput: Bool
    }

    struct AudioStateSnapshot: Codable {
        let devices: [OutputDeviceSnapshot]
        let defaultDeviceUID: String
        let masterVolume: Double         // 0.0 ... 1.0
        let masterMuted: Bool
        let masterUsesDDC: Bool
        let apps: [AudioAppSnapshot]
        let activeTapCount: Int
        let processTapSupported: Bool
        let lastTapError: String
    }

    // MARK: - Internal State

    private let lock = NSLock()
    private var activeTaps: [String: AppAudioTap] = [:]
    private var appSettings: [String: (volume: Float, muted: Bool)] = [:]
    private var lastTapError: String = ""
    private var preMuteDDCVolume: Int = 50
    private var ddcMuted: Bool = false
    private var defaultDeviceListenerInstalled: Bool = false
    private var processListListenerInstalled: Bool = false

    private static let privateAggregatePrefix = "com.boringnotch.tap."
    private static let ignoredBundlePrefixes = [
        "theboringteam.boringnotch",
        "com.apple.audio.",
        "com.apple.systemsoundserver",
        "com.apple.accessibility.",
        "com.apple.siri"
    ]

    private init() {}

    // MARK: - Public XPC API

    func getAudioStateJSON() -> String? {
        let devices = enumerateOutputDevices()
        let defaultID = getDefaultOutputDeviceID()
        let defaultUID = getDeviceUID(defaultID) ?? ""
        let currentDevice = devices.first(where: { $0.uid == defaultUID })

        let masterUsesDDC = currentDevice?.usesDDCVolume ?? false
        let (masterVol, masterMuted): (Double, Bool) = {
            if masterUsesDDC {
                let ddcV = ExternalDisplayEngine.shared.getDDCVolumePercent()
                lock.lock()
                let muted = ddcMuted || ddcV == 0
                lock.unlock()
                return (Double(ddcV) / 100.0, muted)
            } else {
                let v = Double(getNativeDeviceVolume(defaultID) ?? 1.0)
                let m = getNativeDeviceMute(defaultID) ?? false
                return (v, m)
            }
        }()

        let apps = enumerateAndReconcileApps()

        lock.lock()
        let tapCount = activeTaps.count
        let tapErr = lastTapError
        lock.unlock()

        let supported: Bool
        if #available(macOS 14.2, *) {
            supported = true
        } else {
            supported = false
        }

        let snap = AudioStateSnapshot(
            devices: devices,
            defaultDeviceUID: defaultUID,
            masterVolume: max(0.0, min(1.0, masterVol)),
            masterMuted: masterMuted,
            masterUsesDDC: masterUsesDDC,
            apps: apps,
            activeTapCount: tapCount,
            processTapSupported: supported,
            lastTapError: tapErr
        )
        guard let data = try? JSONEncoder().encode(snap) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func setDefaultOutputDevice(uid: String) -> Bool {
        guard let targetID = findDeviceID(forUID: uid) else { return false }
        var devID = targetID
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            UInt32(MemoryLayout<AudioObjectID>.size),
            &devID
        )
        if status == noErr {
            // Also switch system alert output if possible so UI sounds follow cleanly
            var sysAddr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectSetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &sysAddr,
                0,
                nil,
                UInt32(MemoryLayout<AudioObjectID>.size),
                &devID
            )
            rebindActiveTapsToCurrentDefaultOutput()
            return true
        }
        return false
    }

    func setMasterVolume(_ volume: Float) -> Bool {
        let clamped = max(0.0, min(1.0, volume))
        let defaultID = getDefaultOutputDeviceID()
        let devices = enumerateOutputDevices()
        let defaultUID = getDeviceUID(defaultID) ?? ""
        let usesDDC = devices.first(where: { $0.uid == defaultUID })?.usesDDCVolume ?? false

        if usesDDC {
            let pct = Int(round(clamped * 100.0))
            lock.lock()
            ddcMuted = (pct == 0)
            if pct > 0 { preMuteDDCVolume = pct }
            lock.unlock()
            return ExternalDisplayEngine.shared.setDDCVolumePercent(pct)
        }

        if clamped > 0.001, getNativeDeviceMute(defaultID) == true {
            _ = setNativeDeviceMute(defaultID, muted: false)
        }
        return setNativeDeviceVolume(defaultID, volume: clamped)
    }

    func setMasterMute(_ muted: Bool) -> Bool {
        let defaultID = getDefaultOutputDeviceID()
        let devices = enumerateOutputDevices()
        let defaultUID = getDeviceUID(defaultID) ?? ""
        let usesDDC = devices.first(where: { $0.uid == defaultUID })?.usesDDCVolume ?? false

        if usesDDC {
            lock.lock()
            if muted {
                let current = ExternalDisplayEngine.shared.getDDCVolumePercent()
                if current > 0 { preMuteDDCVolume = current }
                ddcMuted = true
                lock.unlock()
                return ExternalDisplayEngine.shared.setDDCVolumePercent(0)
            } else {
                ddcMuted = false
                let restore = max(10, preMuteDDCVolume)
                lock.unlock()
                return ExternalDisplayEngine.shared.setDDCVolumePercent(restore)
            }
        }

        return setNativeDeviceMute(defaultID, muted: muted)
    }

    func setAppVolume(appKey: String, volume: Float, muted: Bool) -> Bool {
        let clamped = max(0.0, min(1.0, volume))

        // Zero-idle rule: when restored to 100% and unmuted, destroy the Process Tap immediately
        if !muted && clamped >= 0.995 {
            lock.lock()
            appSettings.removeValue(forKey: appKey)
            let existing = activeTaps.removeValue(forKey: appKey)
            if activeTaps.isEmpty {
                lastTapError = ""
            }
            lock.unlock()
            existing?.stopAndDestroy()
            updateDefaultDeviceListenerState()
            return true
        }

        guard #available(macOS 14.2, *) else {
            lock.lock()
            lastTapError = "分应用音量需要 macOS 14.2 及以上系统"
            lock.unlock()
            return false
        }

        let perceptualGain: Float = muted ? 0.0 : powf(clamped, 1.8)

        lock.lock()
        appSettings[appKey] = (clamped, muted)
        if let existing = activeTaps[appKey] {
            existing.setTargetGain(perceptualGain)
            lock.unlock()
            return true
        }
        lock.unlock()

        // Create a fresh on-demand tap strictly for this app's process objects
        let grouped = collectGroupedAudioProcesses()
        guard let group = grouped[appKey], !group.objectIDs.isEmpty else {
            return false
        }
        let defaultID = getDefaultOutputDeviceID()
        guard let outputUID = getDeviceUID(defaultID), !outputUID.isEmpty else {
            return false
        }

        let result = createTap(
            appKey: appKey,
            processObjectIDs: group.objectIDs,
            outputDeviceUID: outputUID,
            initialGain: perceptualGain
        )

        switch result {
        case .success(let tap):
            lock.lock()
            let previous = activeTaps.updateValue(tap, forKey: appKey)
            lastTapError = ""
            lock.unlock()
            previous?.stopAndDestroy()
            updateDefaultDeviceListenerState()
            return true

        case .failure(let err):
            lock.lock()
            appSettings.removeValue(forKey: appKey)
            lastTapError = err.message
            lock.unlock()
            return false
        }
    }

    func resetAllAppVolumes() -> Bool {
        lock.lock()
        let taps = Array(activeTaps.values)
        activeTaps.removeAll()
        appSettings.removeAll()
        lastTapError = ""
        lock.unlock()

        for tap in taps {
            tap.stopAndDestroy()
        }
        updateDefaultDeviceListenerState()
        return true
    }

    func cleanupOnTerminate() {
        _ = resetAllAppVolumes()
    }

    // MARK: - Process Tap Creation & Output Hot-Rebind

    private struct TapCreationError: Error {
        let message: String
    }

    @available(macOS 14.2, *)
    private func createTap(
        appKey: String,
        processObjectIDs: [AudioObjectID],
        outputDeviceUID: String,
        initialGain: Float
    ) -> Result<AppAudioTap, TapCreationError> {
        let desc = CATapDescription(stereoMixdownOfProcesses: processObjectIDs)
        desc.name = "BoringNotch-\(appKey)"
        desc.isPrivate = true
        desc.isExclusive = false
        desc.muteBehavior = .mutedWhenTapped

        var tapID: AudioObjectID = kAudioObjectUnknown
        let tapStatus = AudioHardwareCreateProcessTap(desc, &tapID)
        guard tapStatus == noErr, tapID != kAudioObjectUnknown else {
            if tapStatus == kAudioHardwareIllegalOperationError || tapStatus == -50 || tapStatus == 560947818 {
                return .failure(TapCreationError(message: "需要「系统音频录制」权限，请在系统设置中授权灵屿"))
            }
            return .failure(TapCreationError(message: "创建音频 Tap 失败 (OSStatus \(tapStatus))"))
        }

        let tapUUID = desc.uuid.uuidString
        let aggUID = Self.privateAggregatePrefix + UUID().uuidString
        let aggDict: [String: Any] = [
            kAudioAggregateDeviceNameKey: "BoringNotch Tap",
            kAudioAggregateDeviceUIDKey: aggUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceMainSubDeviceKey: outputDeviceUID,
            kAudioAggregateDeviceSubDeviceListKey: [
                [
                    kAudioSubDeviceUIDKey: outputDeviceUID,
                    kAudioSubDeviceDriftCompensationKey: false
                ]
            ],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapUUID,
                    kAudioSubTapDriftCompensationKey: true
                ]
            ]
        ]

        var aggregateID: AudioObjectID = kAudioObjectUnknown
        let aggStatus = AudioHardwareCreateAggregateDevice(aggDict as CFDictionary, &aggregateID)
        guard aggStatus == noErr, aggregateID != kAudioObjectUnknown else {
            AudioHardwareDestroyProcessTap(tapID)
            return .failure(TapCreationError(message: "创建聚合输出设备失败 (OSStatus \(aggStatus))"))
        }

        let tap = AppAudioTap(
            appKey: appKey,
            processObjectIDs: processObjectIDs,
            outputDeviceUID: outputDeviceUID,
            tapID: tapID,
            aggregateDeviceID: aggregateID,
            initialGain: initialGain
        )

        if tap.start() {
            return .success(tap)
        } else {
            tap.stopAndDestroy()
            return .failure(TapCreationError(message: "启动音频处理回调失败"))
        }
    }

    private func rebindActiveTapsToCurrentDefaultOutput() {
        guard #available(macOS 14.2, *) else { return }
        let defaultID = getDefaultOutputDeviceID()
        guard let newOutputUID = getDeviceUID(defaultID), !newOutputUID.isEmpty else { return }

        lock.lock()
        let keys = Array(activeTaps.keys)
        let settingsCopy = appSettings
        lock.unlock()
        guard !keys.isEmpty else { return }

        let grouped = collectGroupedAudioProcesses()
        for appKey in keys {
            guard let setting = settingsCopy[appKey],
                  let group = grouped[appKey],
                  !group.objectIDs.isEmpty else {
                lock.lock()
                let dead = activeTaps.removeValue(forKey: appKey)
                appSettings.removeValue(forKey: appKey)
                lock.unlock()
                dead?.stopAndDestroy()
                continue
            }

            lock.lock()
            let existing = activeTaps[appKey]
            lock.unlock()
            if existing?.outputDeviceUID == newOutputUID { continue }

            existing?.stopAndDestroy()
            let gain: Float = setting.muted ? 0.0 : powf(setting.volume, 1.8)
            if case .success(let fresh) = createTap(
                appKey: appKey,
                processObjectIDs: group.objectIDs,
                outputDeviceUID: newOutputUID,
                initialGain: gain
            ) {
                lock.lock()
                activeTaps[appKey] = fresh
                lock.unlock()
            } else {
                lock.lock()
                activeTaps.removeValue(forKey: appKey)
                appSettings.removeValue(forKey: appKey)
                lock.unlock()
            }
        }
        updateDefaultDeviceListenerState()
    }

    private func updateDefaultDeviceListenerState() {
        lock.lock()
        let shouldListen = !activeTaps.isEmpty
        let alreadyInstalledDefault = defaultDeviceListenerInstalled
        let alreadyInstalledProcessList = processListListenerInstalled
        lock.unlock()

        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        if shouldListen && !alreadyInstalledDefault {
            let status = AudioObjectAddPropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &addr,
                DispatchQueue.global(qos: .userInitiated),
                defaultDeviceChangedBlock
            )
            if status == noErr {
                lock.lock()
                defaultDeviceListenerInstalled = true
                lock.unlock()
            }
        } else if !shouldListen && alreadyInstalledDefault {
            _ = AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &addr,
                DispatchQueue.global(qos: .userInitiated),
                defaultDeviceChangedBlock
            )
            lock.lock()
            defaultDeviceListenerInstalled = false
            lock.unlock()
        }

        if #available(macOS 14.2, *) {
            var procAddr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyProcessObjectList,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            if shouldListen && !alreadyInstalledProcessList {
                let status = AudioObjectAddPropertyListenerBlock(
                    AudioObjectID(kAudioObjectSystemObject),
                    &procAddr,
                    DispatchQueue.global(qos: .userInitiated),
                    processListChangedBlock
                )
                if status == noErr {
                    lock.lock()
                    processListListenerInstalled = true
                    lock.unlock()
                }
            } else if !shouldListen && alreadyInstalledProcessList {
                _ = AudioObjectRemovePropertyListenerBlock(
                    AudioObjectID(kAudioObjectSystemObject),
                    &procAddr,
                    DispatchQueue.global(qos: .userInitiated),
                    processListChangedBlock
                )
                lock.lock()
                processListListenerInstalled = false
                lock.unlock()
            }
        }
    }

    private lazy var defaultDeviceChangedBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        self?.rebindActiveTapsToCurrentDefaultOutput()
    }

    private lazy var processListChangedBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        self?.reconcileActiveTapsProcessList()
    }

    private func reconcileActiveTapsProcessList() {
        guard #available(macOS 14.2, *) else { return }
        lock.lock()
        let keys = Array(activeTaps.keys)
        let settingsCopy = appSettings
        lock.unlock()
        guard !keys.isEmpty else { return }

        let grouped = collectGroupedAudioProcesses()
        let defaultID = getDefaultOutputDeviceID()
        guard let outputUID = getDeviceUID(defaultID), !outputUID.isEmpty else { return }

        var changedAny = false
        for appKey in keys {
            guard let setting = settingsCopy[appKey] else { continue }
            guard let group = grouped[appKey], !group.objectIDs.isEmpty else {
                lock.lock()
                let dead = activeTaps.removeValue(forKey: appKey)
                appSettings.removeValue(forKey: appKey)
                lock.unlock()
                dead?.stopAndDestroy()
                changedAny = true
                continue
            }

            lock.lock()
            let existing = activeTaps[appKey]
            lock.unlock()
            guard let existing else { continue }

            // If the app spawned or recreated audio process objects (e.g. track switch / new renderer), hot-rebind the tap
            if Set(existing.processObjectIDs) != Set(group.objectIDs) {
                let gain: Float = setting.muted ? 0.0 : powf(setting.volume, 1.8)
                if case .success(let fresh) = createTap(
                    appKey: appKey,
                    processObjectIDs: group.objectIDs,
                    outputDeviceUID: outputUID,
                    initialGain: gain
                ) {
                    lock.lock()
                    let old = activeTaps.updateValue(fresh, forKey: appKey)
                    lock.unlock()
                    old?.stopAndDestroy()
                    changedAny = true
                }
            }
        }
        if changedAny {
            updateDefaultDeviceListenerState()
        }
    }

    // MARK: - Active Audio Process Enumeration & Grouping

    private struct GroupedAudioApp {
        let appKey: String
        var displayName: String
        var bundleID: String
        var appPath: String
        var objectIDs: [AudioObjectID]
        var isRunningOutput: Bool
    }

    private func enumerateAndReconcileApps() -> [AudioAppSnapshot] {
        guard #available(macOS 14.2, *) else { return [] }
        reconcileActiveTapsProcessList()
        let grouped = collectGroupedAudioProcesses()

        // Clean up any taps whose owning app has completely exited
        lock.lock()
        var staleTaps: [AppAudioTap] = []
        for (key, tap) in activeTaps where grouped[key] == nil {
            staleTaps.append(tap)
            activeTaps.removeValue(forKey: key)
            appSettings.removeValue(forKey: key)
        }
        let currentTaps = activeTaps
        let currentSettings = appSettings
        lock.unlock()

        for tap in staleTaps {
            tap.stopAndDestroy()
        }
        if !staleTaps.isEmpty {
            updateDefaultDeviceListenerState()
        }

        // Only surface apps that are actively producing audio OR currently tapped by user
        var snapshots: [AudioAppSnapshot] = []
        for (appKey, group) in grouped {
            let isTapped = currentTaps[appKey] != nil
            guard group.isRunningOutput || isTapped else { continue }
            let setting = currentSettings[appKey]
            snapshots.append(
                AudioAppSnapshot(
                    appKey: appKey,
                    displayName: group.displayName,
                    bundleID: group.bundleID,
                    appPath: group.appPath,
                    volume: Double(setting?.volume ?? 1.0),
                    isMuted: setting?.muted ?? false,
                    isTapped: isTapped,
                    isRunningOutput: group.isRunningOutput
                )
            )
        }

        snapshots.sort { a, b in
            if a.isRunningOutput != b.isRunningOutput { return a.isRunningOutput }
            if a.isTapped != b.isTapped { return a.isTapped }
            return a.displayName.localizedCaseInsensitiveCompare(b.displayName) == .orderedAscending
        }
        return snapshots
    }

    @available(macOS 14.2, *)
    private func collectGroupedAudioProcesses() -> [String: GroupedAudioApp] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize) == noErr,
              dataSize > 0 else {
            return [:]
        }

        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.size
        var processIDs = Array(repeating: AudioObjectID(0), count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize, &processIDs) == noErr else {
            return [:]
        }

        let selfPID = ProcessInfo.processInfo.processIdentifier
        var grouped: [String: GroupedAudioApp] = [:]

        for objID in processIDs {
            var pid: pid_t = 0
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            var pidAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyPID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            guard AudioObjectGetPropertyData(objID, &pidAddr, 0, nil, &pidSize, &pid) == noErr,
                  pid > 0, pid != selfPID else {
                continue
            }

            var isRunningRaw: UInt32 = 0
            var runSize = UInt32(MemoryLayout<UInt32>.size)
            var runAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyIsRunningOutput,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectGetPropertyData(objID, &runAddr, 0, nil, &runSize, &isRunningRaw)
            let isRunning = (isRunningRaw != 0)

            let rawBundleID = getAudioProcessBundleID(objID) ?? ""
            let resolved = resolveOwningApplication(pid: pid, fallbackBundleID: rawBundleID)

            // Skip self and invisible low-level system audio daemons
            if Self.ignoredBundlePrefixes.contains(where: { resolved.bundleID.lowercased().hasPrefix($0) }) {
                continue
            }
            if resolved.appPath.isEmpty && resolved.bundleID.hasPrefix("com.apple.") && !isRunning {
                continue
            }

            if var existing = grouped[resolved.appKey] {
                if !existing.objectIDs.contains(objID) {
                    existing.objectIDs.append(objID)
                }
                existing.isRunningOutput = existing.isRunningOutput || isRunning
                if existing.appPath.isEmpty && !resolved.appPath.isEmpty {
                    existing.appPath = resolved.appPath
                }
                grouped[resolved.appKey] = existing
            } else {
                grouped[resolved.appKey] = GroupedAudioApp(
                    appKey: resolved.appKey,
                    displayName: resolved.displayName,
                    bundleID: resolved.bundleID,
                    appPath: resolved.appPath,
                    objectIDs: [objID],
                    isRunningOutput: isRunning
                )
            }
        }

        return grouped
    }

    @available(macOS 14.2, *)
    private func getAudioProcessBundleID(_ objectID: AudioObjectID) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyBundleID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &cfStr) == noErr,
              let str = cfStr?.takeRetainedValue() as String? else {
            return nil
        }
        return str
    }

    private func resolveOwningApplication(pid: pid_t, fallbackBundleID: String) -> (appKey: String, displayName: String, bundleID: String, appPath: String) {
        // 1. Inspect executable path via proc_pidpath to roll up browser/Electron helpers into their outermost .app
        var pathBuffer = [CChar](repeating: 0, count: 4096)
        let len = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
        if len > 0 {
            let execPath = String(cString: pathBuffer)
            if let range = execPath.range(of: ".app/") ?? execPath.range(of: ".app", options: .backwards) {
                let outerAppPath = String(execPath[..<range.lowerBound]) + ".app"
                if let bundle = Bundle(path: outerAppPath) {
                    let bid = bundle.bundleIdentifier ?? fallbackBundleID
                    let name = (bundle.localizedInfoDictionary?["CFBundleDisplayName"] as? String)
                        ?? (bundle.localizedInfoDictionary?["CFBundleName"] as? String)
                        ?? (bundle.infoDictionary?["CFBundleDisplayName"] as? String)
                        ?? (bundle.infoDictionary?["CFBundleName"] as? String)
                        ?? URL(fileURLWithPath: outerAppPath).deletingPathExtension().lastPathComponent
                    let key = bid.isEmpty ? outerAppPath : bid
                    return (key, name, bid, outerAppPath)
                }
            }
        }

        // 2. Fallback to NSRunningApplication
        if let app = NSRunningApplication(processIdentifier: pid) {
            let bid = app.bundleIdentifier ?? fallbackBundleID
            let name = app.localizedName ?? (bid.isEmpty ? "PID \(pid)" : bid)
            let path = app.bundleURL?.path ?? ""
            let key = bid.isEmpty ? "pid-\(pid)" : bid
            return (key, name, bid, path)
        }

        // 3. Bare process fallback
        let name = fallbackBundleID.components(separatedBy: ".").last ?? "音频进程 \(pid)"
        let key = fallbackBundleID.isEmpty ? "pid-\(pid)" : fallbackBundleID
        return (key, name, fallbackBundleID, "")
    }

    // MARK: - CoreAudio Output Device Helpers

    private func enumerateOutputDevices() -> [OutputDeviceSnapshot] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize) == noErr,
              dataSize > 0 else {
            return []
        }

        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.size
        var deviceIDs = Array(repeating: AudioObjectID(0), count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize, &deviceIDs) == noErr else {
            return []
        }

        let defaultID = getDefaultOutputDeviceID()
        var results: [OutputDeviceSnapshot] = []

        for devID in deviceIDs {
            guard hasOutputChannels(devID),
                  let uid = getDeviceUID(devID),
                  !uid.hasPrefix(Self.privateAggregatePrefix) else {
                continue
            }
            let name = getDeviceName(devID) ?? "音频输出"
            let transport = getDeviceTransportString(devID)
            let nativeVol = isNativeVolumeSettable(devID)
            let usesDDC = !nativeVol && transport == "hdmi"

            results.append(
                OutputDeviceSnapshot(
                    uid: uid,
                    name: name,
                    transport: transport,
                    isDefault: devID == defaultID,
                    supportsNativeVolume: nativeVol,
                    usesDDCVolume: usesDDC
                )
            )
        }

        results.sort { a, b in
            if a.isDefault != b.isDefault { return a.isDefault }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
        return results
    }

    private func getDefaultOutputDeviceID() -> AudioObjectID {
        var devID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devID)
        return devID
    }

    private func findDeviceID(forUID targetUID: String) -> AudioObjectID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize) == noErr,
              dataSize > 0 else { return nil }
        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.size
        var ids = Array(repeating: AudioObjectID(0), count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize, &ids) == noErr else {
            return nil
        }
        return ids.first { getDeviceUID($0) == targetUID }
    }

    private func hasOutputChannels(_ deviceID: AudioObjectID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr, size > 0 else {
            return false
        }
        let rawPtr = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawPtr.deallocate() }
        let ablPtr = rawPtr.assumingMemoryBound(to: AudioBufferList.self)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, ablPtr) == noErr else {
            return false
        }
        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) } > 0
    }

    private func getDeviceUID(_ deviceID: AudioObjectID) -> String? {
        getStringProperty(deviceID, selector: kAudioDevicePropertyDeviceUID)
    }

    private func getDeviceName(_ deviceID: AudioObjectID) -> String? {
        getStringProperty(deviceID, selector: kAudioObjectPropertyName)
    }

    private func getStringProperty(_ deviceID: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
        guard deviceID != kAudioObjectUnknown else { return nil }
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &cfStr) == noErr else {
            return nil
        }
        return cfStr?.takeRetainedValue() as String?
    }

    private func getDeviceTransportString(_ deviceID: AudioObjectID) -> String {
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &transport) == noErr else {
            return "other"
        }
        switch transport {
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            return "bluetooth"
        case kAudioDeviceTransportTypeBuiltIn:
            return "builtin"
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort:
            return "hdmi"
        case kAudioDeviceTransportTypeUSB:
            return "usb"
        case kAudioDeviceTransportTypeAirPlay:
            return "airplay"
        default:
            return "other"
        }
    }

    private func isNativeVolumeSettable(_ deviceID: AudioObjectID) -> Bool {
        var virtualAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var settable = DarwinBoolean(false)
        if AudioObjectHasProperty(deviceID, &virtualAddr),
           AudioObjectIsPropertySettable(deviceID, &virtualAddr, &settable) == noErr,
           settable.boolValue {
            return true
        }

        for ch: UInt32 in [0, 1] {
            var chAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: ch
            )
            if AudioObjectHasProperty(deviceID, &chAddr),
               AudioObjectIsPropertySettable(deviceID, &chAddr, &settable) == noErr,
               settable.boolValue {
                return true
            }
        }
        return false
    }

    private func getNativeDeviceVolume(_ deviceID: AudioObjectID) -> Float? {
        var virtualAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var vol: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        if AudioObjectHasProperty(deviceID, &virtualAddr),
           AudioObjectGetPropertyData(deviceID, &virtualAddr, 0, nil, &size, &vol) == noErr {
            return vol
        }

        for ch: UInt32 in [0, 1] {
            var chAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: ch
            )
            if AudioObjectHasProperty(deviceID, &chAddr),
               AudioObjectGetPropertyData(deviceID, &chAddr, 0, nil, &size, &vol) == noErr {
                return vol
            }
        }
        return nil
    }

    private func setNativeDeviceVolume(_ deviceID: AudioObjectID, volume: Float) -> Bool {
        var vol = Float32(max(0, min(1, volume)))
        let size = UInt32(MemoryLayout<Float32>.size)

        var virtualAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var settable = DarwinBoolean(false)
        if AudioObjectHasProperty(deviceID, &virtualAddr),
           AudioObjectIsPropertySettable(deviceID, &virtualAddr, &settable) == noErr,
           settable.boolValue {
            return AudioObjectSetPropertyData(deviceID, &virtualAddr, 0, nil, size, &vol) == noErr
        }

        var wroteAny = false
        for ch: UInt32 in [0, 1, 2] {
            var chAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: ch
            )
            if AudioObjectHasProperty(deviceID, &chAddr),
               AudioObjectIsPropertySettable(deviceID, &chAddr, &settable) == noErr,
               settable.boolValue,
               AudioObjectSetPropertyData(deviceID, &chAddr, 0, nil, size, &vol) == noErr {
                wroteAny = true
            }
        }
        return wroteAny
    }

    private func getNativeDeviceMute(_ deviceID: AudioObjectID) -> Bool? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var muted: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectHasProperty(deviceID, &addr),
              AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &muted) == noErr else {
            return nil
        }
        return muted != 0
    }

    private func setNativeDeviceMute(_ deviceID: AudioObjectID, muted: Bool) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var settable = DarwinBoolean(false)
        guard AudioObjectHasProperty(deviceID, &addr),
              AudioObjectIsPropertySettable(deviceID, &addr, &settable) == noErr,
              settable.boolValue else {
            return false
        }
        var val: UInt32 = muted ? 1 : 0
        return AudioObjectSetPropertyData(deviceID, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &val) == noErr
    }
}

// MARK: - Single Per-App Real-Time Audio Tap (Lock-Free Audio Thread)

private final class AppAudioTap {
    let appKey: String
    let processObjectIDs: [AudioObjectID]
    let outputDeviceUID: String

    private let tapID: AudioObjectID
    private let aggregateDeviceID: AudioObjectID
    private var ioProcID: AudioDeviceIOProcID?
    private let gainStorage: UnsafeMutablePointer<Float>
    private let smoothedStorage: UnsafeMutablePointer<Float>
    private var isDestroyed: Bool = false

    init(
        appKey: String,
        processObjectIDs: [AudioObjectID],
        outputDeviceUID: String,
        tapID: AudioObjectID,
        aggregateDeviceID: AudioObjectID,
        initialGain: Float
    ) {
        self.appKey = appKey
        self.processObjectIDs = processObjectIDs
        self.outputDeviceUID = outputDeviceUID
        self.tapID = tapID
        self.aggregateDeviceID = aggregateDeviceID

        self.gainStorage = UnsafeMutablePointer<Float>.allocate(capacity: 1)
        self.gainStorage.initialize(to: max(0.0, min(1.0, initialGain)))

        self.smoothedStorage = UnsafeMutablePointer<Float>.allocate(capacity: 1)
        self.smoothedStorage.initialize(to: max(0.0, min(1.0, initialGain)))
    }

    deinit {
        stopAndDestroy()
        gainStorage.deinitialize(count: 1)
        gainStorage.deallocate()
        smoothedStorage.deinitialize(count: 1)
        smoothedStorage.deallocate()
    }

    func setTargetGain(_ gain: Float) {
        gainStorage.pointee = max(0.0, min(1.0, gain))
    }

    func start() -> Bool {
        let targetPtr = gainStorage
        let smoothPtr = smoothedStorage

        var procID: AudioDeviceIOProcID?
        let createStatus = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateDeviceID, nil) { _, inInputData, _, outOutputData, _ in
            let targetGain = targetPtr.pointee
            var currentGain = smoothPtr.pointee

            let inList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
            let outList = UnsafeMutableAudioBufferListPointer(outOutputData)

            guard !inList.isEmpty, !outList.isEmpty else { return }

            let bufferPairs = min(inList.count, outList.count)
            for b in 0..<bufferPairs {
                let inBuf = inList[b]
                let outBuf = outList[b]
                guard let inRaw = inBuf.mData, let outRaw = outBuf.mData else { continue }

                let inFloats = inRaw.assumingMemoryBound(to: Float.self)
                let outFloats = outRaw.assumingMemoryBound(to: Float.self)
                let inSampleCount = Int(inBuf.mDataByteSize) / MemoryLayout<Float>.size
                let outSampleCount = Int(outBuf.mDataByteSize) / MemoryLayout<Float>.size
                let samples = min(inSampleCount, outSampleCount)

                // Smooth zipper-free gain ramp per sample
                var g = currentGain
                for i in 0..<samples {
                    g += (targetGain - g) * 0.008
                    outFloats[i] = inFloats[i] * g
                }
                if outSampleCount > samples {
                    for i in samples..<outSampleCount {
                        outFloats[i] = 0
                    }
                }
                if b == 0 {
                    currentGain = g
                }
            }

            // Silence any remaining output buffers
            if outList.count > bufferPairs {
                for b in bufferPairs..<outList.count {
                    if let outRaw = outList[b].mData {
                        memset(outRaw, 0, Int(outList[b].mDataByteSize))
                    }
                }
            }

            smoothPtr.pointee = currentGain
        }

        guard createStatus == noErr, let validProcID = procID else {
            return false
        }
        ioProcID = validProcID

        let startStatus = AudioDeviceStart(aggregateDeviceID, validProcID)
        return startStatus == noErr
    }

    func stopAndDestroy() {
        guard !isDestroyed else { return }
        isDestroyed = true

        if let procID = ioProcID {
            _ = AudioDeviceStop(aggregateDeviceID, procID)
            _ = AudioDeviceDestroyIOProcID(aggregateDeviceID, procID)
            ioProcID = nil
        }
        if aggregateDeviceID != kAudioObjectUnknown {
            _ = AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
        }
        if tapID != kAudioObjectUnknown {
            if #available(macOS 14.2, *) {
                _ = AudioHardwareDestroyProcessTap(tapID)
            }
        }
    }
}
