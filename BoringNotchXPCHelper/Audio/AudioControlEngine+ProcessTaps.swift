import AppKit
import AudioToolbox
import CoreAudio
import Darwin
import Foundation

extension AudioControlEngine {
    // MARK: - Process Tap Creation & Output Hot-Rebind

    struct TapCreationError: Error {
        let message: String
    }

    @available(macOS 14.2, *)
    func createTap(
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

    func rebindActiveTapsToCurrentDefaultOutput() {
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

    func updateDefaultDeviceListenerState() {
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

    func reconcileActiveTapsProcessList() {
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

    struct GroupedAudioApp {
        let appKey: String
        var displayName: String
        var bundleID: String
        var appPath: String
        var objectIDs: [AudioObjectID]
        var isRunningOutput: Bool
    }

    func enumerateAndReconcileApps() -> [AudioAppSnapshot] {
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
    func collectGroupedAudioProcesses() -> [String: GroupedAudioApp] {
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
    func getAudioProcessBundleID(_ objectID: AudioObjectID) -> String? {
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

    func resolveOwningApplication(pid: pid_t, fallbackBundleID: String) -> (appKey: String, displayName: String, bundleID: String, appPath: String) {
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

}
