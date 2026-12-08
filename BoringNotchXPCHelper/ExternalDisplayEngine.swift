//
//  ExternalDisplayEngine.swift
//  BoringNotchXPCHelper
//
//  Unsandboxed Apple Silicon IOAVService DDC/CI hardware display controller
//  (brightness, contrast, input source, monitor speaker volume),
//  software Gamma night eye-care / ultra-dimming (auto-fallback for non-DDC displays),
//  and zero-idle IOPMAssertion keep-awake toggle.
//

import CoreGraphics
import Darwin
import Foundation
import IOKit
import IOKit.pwr_mgt

final class ExternalDisplayEngine {
    static let shared = ExternalDisplayEngine()

    struct DisplayStateSnapshot: Codable {
        let displayName: String
        let supportsDDC: Bool
        let brightness: Int          // 0...100 (DDC or software fallback)
        let contrast: Int            // 0...100
        let inputSource: Int         // VCP 0x60: 0x11=HDMI1, 0x12=HDMI2, 0x0F=DP
        let ddcVolume: Int           // 0...100 (VCP 0x62)
        let nightModeEnabled: Bool
        let nightWarmth: Double      // 0.0...1.0
        let nightDimming: Double     // 0.35...1.0 (1.0 = no extra dim)
        let keepAwakeEnabled: Bool
    }

    // MARK: - Dynamic IOKit IOAVService symbols

    private typealias CreateWithServiceFn = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    private typealias WriteI2CFn = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn
    private typealias ReadI2CFn = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn

    private let fnCreate: CreateWithServiceFn?
    private let fnWrite: WriteI2CFn?
    private let fnRead: ReadI2CFn?

    private let ddcQueue = DispatchQueue(label: "boringNotch.externalDisplay.ddc", qos: .userInitiated)
    private let stateLock = NSLock()

    // Cached hardware / software state
    private var cachedAVService: CFTypeRef?
    private var supportsDDC: Bool = false
    private var displayName: String = "外接显示器"
    private var brightness: Int = 50
    private var brightnessMax: Int = 100
    private var contrast: Int = 50
    private var contrastMax: Int = 100
    private var inputSource: Int = 0x11
    private var ddcVolume: Int = 100
    private var ddcVolumeMax: Int = 100

    private var nightModeEnabled: Bool = false
    private var nightWarmth: Double = 0.42
    private var nightDimming: Double = 0.78
    private var softwareFallbackBrightness: Double = 1.0

    private var keepAwakeEnabled: Bool = false
    private var sleepAssertionID: IOPMAssertionID = 0

    // Coalesced pending write work items to prevent flooding monitor I2C bus while dragging sliders
    private var pendingBrightnessWork: DispatchWorkItem?
    private var pendingContrastWork: DispatchWorkItem?
    private var pendingVolumeWork: DispatchWorkItem?
    private var hasInitialRead: Bool = false

    private static let vcpBrightness: UInt8 = 0x10
    private static let vcpContrast: UInt8 = 0x12
    private static let vcpInputSource: UInt8 = 0x60
    private static let vcpVolume: UInt8 = 0x62

    private init() {
        if let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY) {
            fnCreate = dlsym(handle, "IOAVServiceCreateWithService").map { unsafeBitCast($0, to: CreateWithServiceFn.self) }
            fnWrite = dlsym(handle, "IOAVServiceWriteI2C").map { unsafeBitCast($0, to: WriteI2CFn.self) }
            fnRead = dlsym(handle, "IOAVServiceReadI2C").map { unsafeBitCast($0, to: ReadI2CFn.self) }
        } else {
            fnCreate = nil
            fnWrite = nil
            fnRead = nil
        }
    }

    // MARK: - Public API (XPC)

    func refreshAndGetStateJSON(forceHardwareRead: Bool = true) -> String? {
        ddcQueue.sync {
            ensureDisplayInfo(forceHardwareRead: forceHardwareRead || !hasInitialRead)
        }
        return encodeStateJSON()
    }

    func getCachedStateJSON() -> String? {
        encodeStateJSON()
    }

    func setBrightnessPercent(_ percent: Int) -> Bool {
        let clamped = max(0, min(100, percent))
        stateLock.lock()
        brightness = clamped
        let useDDC = supportsDDC
        stateLock.unlock()

        if !useDDC {
            stateLock.lock()
            softwareFallbackBrightness = max(0.15, Double(clamped) / 100.0)
            stateLock.unlock()
            applyCombinedGamma()
            return true
        }

        ddcQueue.async { [weak self] in
            guard let self else { return }
            self.pendingBrightnessWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.stateLock.lock()
                let maxV = max(1, self.brightnessMax)
                let curPct = self.brightness
                self.stateLock.unlock()
                let rawVal = UInt16(round(Double(curPct) * Double(maxV) / 100.0))
                if !self.writeVCP(code: Self.vcpBrightness, value: rawVal) {
                    // Refresh AVService handle once in case monitor woke from sleep
                    self.reacquireAVService()
                    _ = self.writeVCP(code: Self.vcpBrightness, value: rawVal)
                }
            }
            self.pendingBrightnessWork = work
            self.ddcQueue.asyncAfter(deadline: .now() + 0.025, execute: work)
        }
        return true
    }

    func setContrastPercent(_ percent: Int) -> Bool {
        let clamped = max(0, min(100, percent))
        stateLock.lock()
        contrast = clamped
        let useDDC = supportsDDC
        stateLock.unlock()
        guard useDDC else { return false }

        ddcQueue.async { [weak self] in
            guard let self else { return }
            self.pendingContrastWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.stateLock.lock()
                let maxV = max(1, self.contrastMax)
                let curPct = self.contrast
                self.stateLock.unlock()
                let rawVal = UInt16(round(Double(curPct) * Double(maxV) / 100.0))
                if !self.writeVCP(code: Self.vcpContrast, value: rawVal) {
                    self.reacquireAVService()
                    _ = self.writeVCP(code: Self.vcpContrast, value: rawVal)
                }
            }
            self.pendingContrastWork = work
            self.ddcQueue.asyncAfter(deadline: .now() + 0.025, execute: work)
        }
        return true
    }

    func setInputSource(_ vcpValue: Int) -> Bool {
        let val = UInt16(max(0, min(255, vcpValue)))
        var ok = false
        ddcQueue.sync {
            if self.cachedAVService == nil {
                self.reacquireAVService()
            }
            if self.writeVCP(code: Self.vcpInputSource, value: val) {
                ok = true
            } else {
                self.reacquireAVService()
                ok = self.writeVCP(code: Self.vcpInputSource, value: val)
            }
        }
        if ok {
            stateLock.lock()
            supportsDDC = true
            inputSource = Int(val)
            stateLock.unlock()
        }
        return ok
    }

    func getDDCVolumePercent() -> Int {
        ddcQueue.sync {
            if !hasInitialRead {
                ensureDisplayInfo(forceHardwareRead: true)
            }
        }
        stateLock.lock()
        defer { stateLock.unlock() }
        return ddcVolume
    }

    func setDDCVolumePercent(_ percent: Int) -> Bool {
        let clamped = max(0, min(100, percent))
        ddcQueue.sync {
            if !hasInitialRead {
                ensureDisplayInfo(forceHardwareRead: true)
            }
        }
        stateLock.lock()
        ddcVolume = clamped
        let useDDC = supportsDDC
        stateLock.unlock()
        guard useDDC else { return false }

        ddcQueue.async { [weak self] in
            guard let self else { return }
            self.pendingVolumeWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.stateLock.lock()
                let maxV = max(1, self.ddcVolumeMax)
                let curPct = self.ddcVolume
                self.stateLock.unlock()
                let rawVal = UInt16(round(Double(curPct) * Double(maxV) / 100.0))
                if !self.writeVCP(code: Self.vcpVolume, value: rawVal) {
                    self.reacquireAVService()
                    _ = self.writeVCP(code: Self.vcpVolume, value: rawVal)
                }
            }
            self.pendingVolumeWork = work
            self.ddcQueue.asyncAfter(deadline: .now() + 0.025, execute: work)
        }
        return true
    }

    func setNightMode(enabled: Bool, warmth: Double, dimming: Double) -> Bool {
        stateLock.lock()
        nightModeEnabled = enabled
        nightWarmth = max(0.0, min(1.0, warmth))
        nightDimming = max(0.35, min(1.0, dimming))
        stateLock.unlock()
        applyCombinedGamma()
        return true
    }

    func setKeepAwake(_ enabled: Bool) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }

        if enabled {
            if keepAwakeEnabled { return true }
            var assertionID: IOPMAssertionID = 0
            let reason = "灵屿视听台防休眠保持屏幕常亮" as CFString
            let kr = IOPMAssertionCreateWithName(
                kIOPMAssertionTypeNoDisplaySleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                reason,
                &assertionID
            )
            if kr == kIOReturnSuccess {
                sleepAssertionID = assertionID
                keepAwakeEnabled = true
                return true
            }
            return false
        } else {
            if keepAwakeEnabled {
                IOPMAssertionRelease(sleepAssertionID)
                sleepAssertionID = 0
                keepAwakeEnabled = false
            }
            return true
        }
    }

    func cleanupOnTerminate() {
        _ = setKeepAwake(false)
        stateLock.lock()
        nightModeEnabled = false
        softwareFallbackBrightness = 1.0
        stateLock.unlock()
        CGDisplayRestoreColorSyncSettings()
    }

    // MARK: - Bridge for Legacy BrightnessManager & HUD

    func isExternalBrightnessAvailable() -> Bool {
        ddcQueue.sync {
            if !hasInitialRead {
                ensureDisplayInfo(forceHardwareRead: true)
            }
        }
        return true
    }

    func currentNormalizedBrightness() -> Float? {
        ddcQueue.sync {
            if !hasInitialRead {
                ensureDisplayInfo(forceHardwareRead: true)
            }
        }
        stateLock.lock()
        defer { stateLock.unlock() }
        return Float(brightness) / 100.0
    }

    func setNormalizedBrightness(_ value: Float) -> Bool {
        let pct = Int(round(max(0, min(1, value)) * 100))
        return setBrightnessPercent(pct)
    }

    // MARK: - Software Gamma (Night Warmth + Ultra Dim + Non-DDC Fallback)

    private func applyCombinedGamma() {
        stateLock.lock()
        let nightOn = nightModeEnabled
        let warmth = nightWarmth
        let nightDim = nightDimming
        let useDDC = supportsDDC
        let fallbackDim = useDDC ? 1.0 : softwareFallbackBrightness
        stateLock.unlock()

        let effectiveDim = fallbackDim * (nightOn ? nightDim : 1.0)
        let effectiveWarmth = nightOn ? warmth : 0.0

        if effectiveDim >= 0.995 && effectiveWarmth <= 0.005 {
            CGDisplayRestoreColorSyncSettings()
            return
        }

        // Smooth hardware-safe gamma table shift (zero overlay windows, invisible to screen capture)
        let redMax = CGGammaValue(max(0.15, min(1.0, effectiveDim)))
        let greenMax = CGGammaValue(max(0.12, min(1.0, effectiveDim * (1.0 - effectiveWarmth * 0.20))))
        let blueMax = CGGammaValue(max(0.08, min(1.0, effectiveDim * (1.0 - effectiveWarmth * 0.52))))

        let mainID = CGMainDisplayID()
        CGSetDisplayTransferByFormula(
            mainID,
            0.0, redMax, 1.0,
            0.0, greenMax, 1.0,
            0.0, blueMax, 1.0
        )
    }

    // MARK: - Low-level Apple Silicon IOAVService DDC/CI

    private func ensureDisplayInfo(forceHardwareRead: Bool) {
        let resolvedName = queryMainDisplayName()
        if cachedAVService == nil {
            reacquireAVService()
        }

        guard let _ = cachedAVService else {
            stateLock.lock()
            displayName = resolvedName
            supportsDDC = false
            hasInitialRead = true
            stateLock.unlock()
            return
        }

        if forceHardwareRead {
            var bRes = readVCP(code: Self.vcpBrightness)
            var cRes = readVCP(code: Self.vcpContrast)
            var iRes = readVCP(code: Self.vcpInputSource)
            var vRes = readVCP(code: Self.vcpVolume)

            if bRes == nil && cRes == nil && iRes == nil && vRes == nil {
                // Stale AVService after sleep/hotplug — reacquire and retry once
                reacquireAVService()
                bRes = readVCP(code: Self.vcpBrightness)
                cRes = readVCP(code: Self.vcpContrast)
                iRes = readVCP(code: Self.vcpInputSource)
                vRes = readVCP(code: Self.vcpVolume)
            }

            stateLock.lock()
            displayName = resolvedName
            if let b = bRes {
                supportsDDC = true
                brightnessMax = max(1, Int(b.max))
                brightness = max(0, min(100, Int(round(Double(b.current) * 100.0 / Double(brightnessMax)))))
            } else if cRes != nil || iRes != nil {
                supportsDDC = true
            } else {
                supportsDDC = false
            }

            if let c = cRes {
                contrastMax = max(1, Int(c.max))
                contrast = max(0, min(100, Int(round(Double(c.current) * 100.0 / Double(contrastMax)))))
            }
            if let inp = iRes {
                inputSource = Int(inp.current)
            }
            if let vol = vRes {
                ddcVolumeMax = max(1, Int(vol.max))
                ddcVolume = max(0, min(100, Int(round(Double(vol.current) * 100.0 / Double(ddcVolumeMax)))))
            }
            hasInitialRead = true
            stateLock.unlock()
        } else {
            stateLock.lock()
            displayName = resolvedName
            stateLock.unlock()
        }
    }

    private func reacquireAVService() {
        cachedAVService = nil
        guard let fnCreate else { return }

        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &iterator) == kIOReturnSuccess else {
            return
        }
        defer { IOObjectRelease(iterator) }

        while case let svc = IOIteratorNext(iterator), svc != 0 {
            defer { IOObjectRelease(svc) }
            let loc = IORegistryEntryCreateCFProperty(svc, "Location" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
            if loc == "External", let av = fnCreate(kCFAllocatorDefault, svc)?.takeRetainedValue() {
                cachedAVService = av
                return
            }
        }
    }

    private func readVCP(code: UInt8) -> (current: UInt16, max: UInt16)? {
        guard let avService = cachedAVService, let fnWrite, let fnRead else { return nil }
        var sendBuf: [UInt8] = [0x82, 0x01, code, 0]
        var checksum: UInt8 = 0x6E ^ 0x51
        for i in 0..<3 { checksum ^= sendBuf[i] }
        sendBuf[3] = checksum

        for _ in 0..<3 {
            let w = sendBuf.withUnsafeMutableBytes { ptr -> IOReturn in
                guard let base = ptr.baseAddress else { return kIOReturnBadArgument }
                return fnWrite(avService, 0x37, 0x51, base, 4)
            }
            usleep(42_000)
            if w != kIOReturnSuccess {
                usleep(25_000)
                continue
            }

            var recv = [UInt8](repeating: 0, count: 12)
            let r = recv.withUnsafeMutableBytes { ptr -> IOReturn in
                guard let base = ptr.baseAddress else { return kIOReturnBadArgument }
                return fnRead(avService, 0x37, 0x51, base, 12)
            }
            if r == kIOReturnSuccess && recv[2] == 0x02 && recv[3] == 0x00 && recv[4] == code {
                var replyXor: UInt8 = 0x50
                for i in 0..<10 { replyXor ^= recv[i] }
                if recv[10] == replyXor || recv[10] == (replyXor ^ 0x6E ^ 0x50) {
                    let maxVal = (UInt16(recv[6]) << 8) | UInt16(recv[7])
                    let curVal = (UInt16(recv[8]) << 8) | UInt16(recv[9])
                    return (curVal, maxVal)
                }
            }
            usleep(30_000)
        }
        return nil
    }

    private func writeVCP(code: UInt8, value: UInt16) -> Bool {
        guard let avService = cachedAVService, let fnWrite else { return false }
        let hi = UInt8((value >> 8) & 0xFF)
        let lo = UInt8(value & 0xFF)
        var sendBuf: [UInt8] = [0x84, 0x03, code, hi, lo, 0]
        var checksum: UInt8 = 0x6E ^ 0x51
        for i in 0..<5 { checksum ^= sendBuf[i] }
        sendBuf[5] = checksum

        for _ in 0..<3 {
            let w = sendBuf.withUnsafeMutableBytes { ptr -> IOReturn in
                guard let base = ptr.baseAddress else { return kIOReturnBadArgument }
                return fnWrite(avService, 0x37, 0x51, base, 6)
            }
            usleep(40_000)
            if w == kIOReturnSuccess {
                return true
            }
            usleep(30_000)
        }
        return false
    }

    private func queryMainDisplayName() -> String {
        // Read localized product name from IORegistry DisplayAttributes / IODisplayConnect
        var iterator: io_iterator_t = 0
        if IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOMobileFramebufferShim"), &iterator) == kIOReturnSuccess {
            defer { IOObjectRelease(iterator) }
            while case let svc = IOIteratorNext(iterator), svc != 0 {
                defer { IOObjectRelease(svc) }
                if let attrs = IORegistryEntryCreateCFProperty(svc, "DisplayAttributes" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any],
                   let prod = attrs["ProductAttributes"] as? [String: Any],
                   let name = prod["ProductName"] as? String,
                   !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return name.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }
        return "外接显示器"
    }

    private func encodeStateJSON() -> String? {
        stateLock.lock()
        let snap = DisplayStateSnapshot(
            displayName: displayName,
            supportsDDC: supportsDDC,
            brightness: brightness,
            contrast: contrast,
            inputSource: inputSource,
            ddcVolume: ddcVolume,
            nightModeEnabled: nightModeEnabled,
            nightWarmth: nightWarmth,
            nightDimming: nightDimming,
            keepAwakeEnabled: keepAwakeEnabled
        )
        stateLock.unlock()

        guard let data = try? JSONEncoder().encode(snap) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
