//
//  MediaDeckManager.swift
//  boringNotch
//
//  Main-app coordinator for the dual-pane External Display (DDC/Gamma/KeepAwake)
//  and Core Audio (Output Switcher + Zero-Idle 0%–100% Per-App Volume) Media Deck.
//  Zero background polling: refreshes strictly while the Media Deck panel is visible.
//

import AppKit
import Combine
import Defaults
import Foundation
import SwiftUI

// MARK: - Models

enum DisplayInputSource: Int, CaseIterable, Identifiable {
    case hdmi1 = 0x11
    case hdmi2 = 0x12
    case dp1 = 0x0F

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .hdmi1: return "HDMI 1"
        case .hdmi2: return "HDMI 2"
        case .dp1: return "DP"
        }
    }
}

enum NightEyeCarePreset: String, CaseIterable, Identifiable {
    case warmCare
    case deepNight
    case pureDim

    var id: String { rawValue }

    var label: String {
        switch self {
        case .warmCare: return "暖护眼"
        case .deepNight: return "深夜暗"
        case .pureDim: return "纯暗光"
        }
    }

    var warmth: Double {
        switch self {
        case .warmCare: return 0.45
        case .deepNight: return 0.55
        case .pureDim: return 0.0
        }
    }

    var dimming: Double {
        switch self {
        case .warmCare: return 0.86
        case .deepNight: return 0.56
        case .pureDim: return 0.62
        }
    }

    var next: NightEyeCarePreset {
        switch self {
        case .warmCare: return .deepNight
        case .deepNight: return .pureDim
        case .pureDim: return .warmCare
        }
    }
}

struct MediaDeckDisplayState: Codable, Equatable {
    var displayName: String = "外接显示器"
    var supportsDDC: Bool = false
    var brightness: Int = 50
    var contrast: Int = 50
    var inputSource: Int = 0x11
    var ddcVolume: Int = 100
    var nightModeEnabled: Bool = false
    var nightWarmth: Double = 0.45
    var nightDimming: Double = 0.86
    var keepAwakeEnabled: Bool = false
}

struct MediaDeckOutputDevice: Codable, Identifiable, Equatable {
    var id: String { uid }
    let uid: String
    let name: String
    let transport: String
    let isDefault: Bool
    let supportsNativeVolume: Bool
    let usesDDCVolume: Bool

    var symbolName: String {
        switch transport {
        case "bluetooth": return "headphones"
        case "builtin": return "macmini.fill"
        case "hdmi": return "display"
        case "usb": return "cable.connector"
        case "airplay": return "airplayaudio"
        default: return "hifispeaker.fill"
        }
    }

    var shortName: String {
        if name.contains("Mac mini") { return "Mac mini" }
        if name.count > 12 { return String(name.prefix(11)) + "…" }
        return name
    }
}

struct MediaDeckAudioApp: Codable, Identifiable, Equatable {
    var id: String { appKey }
    let appKey: String
    let displayName: String
    let bundleID: String
    let appPath: String
    var volume: Double
    var isMuted: Bool
    var isTapped: Bool
    let isRunningOutput: Bool
}

struct MediaDeckAudioState: Codable, Equatable {
    var devices: [MediaDeckOutputDevice] = []
    var defaultDeviceUID: String = ""
    var masterVolume: Double = 1.0
    var masterMuted: Bool = false
    var masterUsesDDC: Bool = false
    var apps: [MediaDeckAudioApp] = []
    var activeTapCount: Int = 0
    var processTapSupported: Bool = true
    var lastTapError: String = ""
}

// MARK: - Main Manager

@MainActor
final class MediaDeckManager: ObservableObject {
    static let shared = MediaDeckManager()

    @Published var displayState = MediaDeckDisplayState()
    @Published var audioState = MediaDeckAudioState()
    @Published var nightPreset: NightEyeCarePreset = .warmCare
    @Published var isLoadingDisplay: Bool = false

    // Prevent poll refreshes from fighting active slider drags
    var isDraggingBrightness: Bool = false
    var isDraggingContrast: Bool = false
    var isDraggingMasterVolume: Bool = false
    var draggingAppKey: String?

    private var refreshTask: Task<Void, Never>?
    private var appIconCache: [String: NSImage] = [:]
    private var lastAppSendTime: [String: Date] = [:]

    var hasAnyActiveBackgroundFeature: Bool {
        displayState.nightModeEnabled || displayState.keepAwakeEnabled || audioState.activeTapCount > 0
    }

    private init() {}

    // MARK: - Zero-Idle Lifecycle (Polls ONLY while panel is visible)

    func startLiveRefresh() {
        stopLiveRefresh()
        isLoadingDisplay = true
        refreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.refreshDisplay(forceHardwareRead: true)
            self.isLoadingDisplay = false
            await self.refreshAudio()

            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(1400))
                guard !Task.isCancelled else { break }
                await self.refreshAudio()
            }
        }
    }

    func stopLiveRefresh() {
        refreshTask?.cancel()
        refreshTask = nil
    }

    func cleanupSynchronouslyOnTerminate() {
        stopLiveRefresh()
        XPCHelperClient.shared.cleanupMediaDeckSynchronously()
    }

    // MARK: - Refresh Helpers

    func refreshDisplay(forceHardwareRead: Bool) async {
        guard let json = await XPCHelperClient.shared.getExternalDisplayState(forceHardwareRead: forceHardwareRead),
              let data = json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(MediaDeckDisplayState.self, from: data) else {
            return
        }
        var merged = decoded
        if isDraggingBrightness { merged.brightness = displayState.brightness }
        if isDraggingContrast { merged.contrast = displayState.contrast }
        displayState = merged
    }

    func refreshAudio() async {
        guard let json = await XPCHelperClient.shared.getAudioControlState(),
              let data = json.data(using: .utf8),
              var decoded = try? JSONDecoder().decode(MediaDeckAudioState.self, from: data) else {
            return
        }
        if isDraggingMasterVolume {
            decoded.masterVolume = audioState.masterVolume
        }
        if let dragKey = draggingAppKey,
           let localApp = audioState.apps.first(where: { $0.appKey == dragKey }),
           let idx = decoded.apps.firstIndex(where: { $0.appKey == dragKey }) {
            decoded.apps[idx].volume = localApp.volume
            decoded.apps[idx].isMuted = localApp.isMuted
        }
        audioState = decoded
        if decoded.masterUsesDDC && !isDraggingMasterVolume {
            VolumeManager.shared.syncFromExternalDDC(volume: decoded.masterVolume, muted: decoded.masterMuted)
        }
    }

    // MARK: - Display Actions

    func setBrightness(_ percent: Int) {
        let clamped = max(0, min(100, percent))
        displayState.brightness = clamped
        Task.detached {
            _ = await XPCHelperClient.shared.setExternalDisplayBrightness(clamped)
        }
    }

    func setContrast(_ percent: Int) {
        let clamped = max(0, min(100, percent))
        displayState.contrast = clamped
        Task.detached {
            _ = await XPCHelperClient.shared.setExternalDisplayContrast(clamped)
        }
    }

    func selectInputSource(_ source: DisplayInputSource) {
        guard displayState.supportsDDC else { return }
        displayState.inputSource = source.rawValue
        KvmManager.shared.handleDisplayInputSelected(source.rawValue)
        Task { @MainActor in
            _ = await XPCHelperClient.shared.setExternalDisplayInputSource(source.rawValue)
        }
    }

    func toggleNightMode() {
        let nextEnabled = !displayState.nightModeEnabled
        displayState.nightModeEnabled = nextEnabled
        let preset = nightPreset
        Task.detached {
            _ = await XPCHelperClient.shared.setExternalDisplayNightMode(
                enabled: nextEnabled,
                warmth: preset.warmth,
                dimming: preset.dimming
            )
        }
    }

    func cycleNightPreset() {
        nightPreset = nightPreset.next
        displayState.nightModeEnabled = true
        let preset = nightPreset
        Task.detached {
            _ = await XPCHelperClient.shared.setExternalDisplayNightMode(
                enabled: true,
                warmth: preset.warmth,
                dimming: preset.dimming
            )
        }
    }

    func toggleKeepAwake() {
        let next = !displayState.keepAwakeEnabled
        displayState.keepAwakeEnabled = next
        Task { @MainActor in
            let ok = await XPCHelperClient.shared.setExternalDisplayKeepAwake(next)
            if !ok {
                self.displayState.keepAwakeEnabled = !next
            }
        }
    }

    // MARK: - Audio Actions

    func selectOutputDevice(_ device: MediaDeckOutputDevice) {
        guard !device.isDefault else { return }
        Task { @MainActor in
            _ = await XPCHelperClient.shared.setDefaultAudioOutputDevice(uid: device.uid)
            try? await Task.sleep(for: .milliseconds(120))
            await self.refreshAudio()
        }
    }

    func setMasterVolume(_ volume: Double) {
        let clamped = max(0.0, min(1.0, volume))
        audioState.masterVolume = clamped
        if clamped > 0.005 { audioState.masterMuted = false }
        if audioState.masterUsesDDC {
            VolumeManager.shared.syncFromExternalDDC(volume: clamped, muted: audioState.masterMuted)
        }
        Task.detached {
            _ = await XPCHelperClient.shared.setAudioMasterVolume(Float(clamped))
        }
    }

    func toggleMasterMute() {
        let nextMuted = !audioState.masterMuted
        audioState.masterMuted = nextMuted
        if audioState.masterUsesDDC {
            VolumeManager.shared.syncFromExternalDDC(volume: nextMuted ? 0 : audioState.masterVolume, muted: nextMuted)
        }
        Task { @MainActor in
            _ = await XPCHelperClient.shared.setAudioMasterMute(nextMuted)
            try? await Task.sleep(for: .milliseconds(80))
            await self.refreshAudio()
        }
    }

    func syncMasterVolumeFromKeyboard(volume: Double, muted: Bool) {
        let clamped = max(0.0, min(1.0, volume))
        if !muted && clamped > 0.005 {
            audioState.masterVolume = clamped
        } else if muted {
            audioState.masterVolume = 0
        }
        audioState.masterMuted = muted
    }

    func setAppVolume(appKey: String, volume: Double, muted: Bool, forceSend: Bool = false) {
        let clamped = max(0.0, min(1.0, volume))
        if let idx = audioState.apps.firstIndex(where: { $0.appKey == appKey }) {
            audioState.apps[idx].volume = clamped
            audioState.apps[idx].isMuted = muted
            audioState.apps[idx].isTapped = muted || clamped < 0.995
        }

        let now = Date()
        if !forceSend, let last = lastAppSendTime[appKey], now.timeIntervalSince(last) < 0.035 {
            return
        }
        lastAppSendTime[appKey] = now

        Task { @MainActor in
            let ok = await XPCHelperClient.shared.setAudioAppVolume(appKey: appKey, volume: Float(clamped), muted: muted)
            if forceSend || !ok {
                await self.refreshAudio()
            }
        }
    }

    func resetAllAppVolumes() {
        Task { @MainActor in
            _ = await XPCHelperClient.shared.resetAllAudioAppVolumes()
            await self.refreshAudio()
        }
    }

    func openAudioCaptureSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - App Icons

    func icon(for app: MediaDeckAudioApp) -> NSImage {
        if let cached = appIconCache[app.appKey] {
            return cached
        }
        let img: NSImage
        if !app.appPath.isEmpty && FileManager.default.fileExists(atPath: app.appPath) {
            img = NSWorkspace.shared.icon(forFile: app.appPath)
        } else if !app.bundleID.isEmpty,
                  let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.bundleID) {
            img = NSWorkspace.shared.icon(forFile: url.path)
        } else {
            img = NSImage(systemSymbolName: "app.fill", accessibilityDescription: nil) ?? NSImage()
        }
        img.size = NSSize(width: 18, height: 18)
        appIconCache[app.appKey] = img
        return img
    }
}
