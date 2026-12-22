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

    let lock = NSLock()
    var activeTaps: [String: AppAudioTap] = [:]
    var appSettings: [String: (volume: Float, muted: Bool)] = [:]
    var lastTapError: String = ""
    var preMuteDDCVolume: Int = 50
    var ddcMuted: Bool = false
    var defaultDeviceListenerInstalled: Bool = false
    var processListListenerInstalled: Bool = false

    static let privateAggregatePrefix = "com.boringnotch.tap."
    static let ignoredBundlePrefixes = [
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


    lazy var defaultDeviceChangedBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        self?.rebindActiveTapsToCurrentDefaultOutput()
    }

    lazy var processListChangedBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        self?.reconcileActiveTapsProcessList()
    }

}
