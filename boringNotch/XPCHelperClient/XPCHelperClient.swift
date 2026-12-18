import Foundation
import Cocoa
import AsyncXPCConnection

final class XPCHelperClient: NSObject {
    nonisolated static let shared = XPCHelperClient()
    
    private let serviceName = "theboringteam.boringnotch.BoringNotchXPCHelper"
    
    private var remoteService: RemoteXPCService<BoringNotchXPCHelperProtocol>?
    private var connection: NSXPCConnection?
    private var lastKnownAuthorization: Bool?
    private let monitorLock = NSLock()
    private var monitoringTask: Task<Void, Never>?
    private var monitorRefCount: Int = 0
    
    deinit {
        connection?.invalidate()
        stopMonitoringAccessibilityAuthorization()
    }
    
    // MARK: - Connection Management (Main Actor Isolated)
    
    @MainActor
    private func ensureRemoteService() -> RemoteXPCService<BoringNotchXPCHelperProtocol> {
        if let existing = remoteService {
            return existing
        }
        
        let conn = NSXPCConnection(serviceName: serviceName)
        
        conn.interruptionHandler = { [weak self, weak conn] in
            conn?.invalidate()
            Task { @MainActor in
                if self?.connection === conn {
                    self?.connection = nil
                    self?.remoteService = nil
                }
            }
        }
        
        conn.invalidationHandler = { [weak self, weak conn] in
            Task { @MainActor in
                if self?.connection === conn {
                    self?.connection = nil
                    self?.remoteService = nil
                }
            }
        }
        
        conn.resume()
        
        let service = RemoteXPCService<BoringNotchXPCHelperProtocol>(
            connection: conn,
            remoteInterface: BoringNotchXPCHelperProtocol.self
        )
        
        connection = conn
        remoteService = service
        return service
    }
    
    @MainActor
    private func getRemoteService() -> RemoteXPCService<BoringNotchXPCHelperProtocol>? {
        remoteService
    }
    
    @MainActor
    private func notifyAuthorizationChange(_ granted: Bool) {
        guard lastKnownAuthorization != granted else { return }
        lastKnownAuthorization = granted
        NotificationCenter.default.post(
            name: .accessibilityAuthorizationChanged,
            object: nil,
            userInfo: ["granted": granted]
        )
    }

    // MARK: - Monitoring
    nonisolated func startMonitoringAccessibilityAuthorization(every interval: TimeInterval = 3.0) {
        monitorLock.lock()
        monitorRefCount += 1
        if monitoringTask != nil {
            monitorLock.unlock()
            return
        }
        monitoringTask = Task.detached { [weak self] in
            guard let self = self else { return }
            while !Task.isCancelled {
                _ = await self.isAccessibilityAuthorized()
                do {
                    try await Task.sleep(for: .seconds(interval))
                } catch { break }
            }
        }
        monitorLock.unlock()
    }

    nonisolated func stopMonitoringAccessibilityAuthorization() {
        monitorLock.lock()
        monitorRefCount = max(0, monitorRefCount - 1)
        if monitorRefCount == 0 {
            monitoringTask?.cancel()
            monitoringTask = nil
        }
        monitorLock.unlock()
    }

    // Expose whether the client is actively monitoring (useful for tests/debug)
    var isMonitoring: Bool {
        monitorLock.lock()
        defer { monitorLock.unlock() }
        return monitoringTask != nil
    }
    
    // MARK: - Accessibility
    
    nonisolated func requestAccessibilityAuthorization() {
        Task {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            try? await service.withService { service in
                service.requestAccessibilityAuthorization()
            }
        }
    }
    
    nonisolated func isAccessibilityAuthorized() async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            let result: Bool = try await service.withContinuation { service, continuation in
                service.isAccessibilityAuthorized { authorized in
                    continuation.resume(returning: authorized)
                }
            }
            await MainActor.run {
                notifyAuthorizationChange(result)
            }
            return result
        } catch {
            return false
        }
    }
    
    nonisolated func ensureAccessibilityAuthorization(promptIfNeeded: Bool) async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            let result: Bool = try await service.withContinuation { service, continuation in
                service.ensureAccessibilityAuthorization(promptIfNeeded) { authorized in
                    continuation.resume(returning: authorized)
                }
            }
            await MainActor.run {
                notifyAuthorizationChange(result)
            }
            return result
        } catch {
            return false
        }
    }
    
    // MARK: - Keyboard Brightness
    
    nonisolated func isKeyboardBrightnessAvailable() async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.isKeyboardBrightnessAvailable { available in
                    continuation.resume(returning: available)
                }
            }
        } catch {
            return false
        }
    }
    
    nonisolated func currentKeyboardBrightness() async -> Float? {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            let result: NSNumber? = try await service.withContinuation { service, continuation in
                service.currentKeyboardBrightness { value in
                    continuation.resume(returning: value)
                }
            }
            return result?.floatValue
        } catch {
            return nil
        }
    }
    
    nonisolated func setKeyboardBrightness(_ value: Float) async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.setKeyboardBrightness(value) { success in
                    continuation.resume(returning: success)
                }
            }
        } catch {
            return false
        }
    }
    
    // MARK: - Screen Brightness
    
    nonisolated func isScreenBrightnessAvailable() async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.isScreenBrightnessAvailable { available in
                    continuation.resume(returning: available)
                }
            }
        } catch {
            return false
        }
    }
    
    nonisolated func currentScreenBrightness() async -> Float? {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            let result: NSNumber? = try await service.withContinuation { service, continuation in
                service.currentScreenBrightness { value in
                    continuation.resume(returning: value)
                }
            }
            return result?.floatValue
        } catch {
            return nil
        }
    }
    
    nonisolated func setScreenBrightness(_ value: Float) async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.setScreenBrightness(value) { success in
                    continuation.resume(returning: success)
                }
            }
        } catch {
            return false
        }
    }

    // MARK: - Screenshot Capture Management

    nonisolated func enableScreenshotCapture(_ enable: Bool) async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.enableScreenshotCapture(enable) { success in
                    continuation.resume(returning: success)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func restoreScreenshotCaptureSynchronously() {
        let conn = NSXPCConnection(serviceName: serviceName)
        conn.remoteObjectInterface = NSXPCInterface(with: (any BoringNotchXPCHelperProtocol).self)
        conn.resume()
        let semaphore = DispatchSemaphore(value: 0)
        if let proxy = conn.synchronousRemoteObjectProxyWithErrorHandler({ _ in
            semaphore.signal()
        }) as? BoringNotchXPCHelperProtocol {
            proxy.enableScreenshotCapture(false) { _ in
                semaphore.signal()
            }
            _ = semaphore.wait(timeout: .now() + 2.0)
        }
        conn.invalidate()
    }

    nonisolated func waitForCaptureChange() async -> Bool {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.waitForCaptureChange { continuation.resume(returning: $0) }
            }
        } catch { return false }
    }

    nonisolated func listPendingScreenshots() async -> [String] {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.listPendingScreenshots { names in
                    continuation.resume(returning: names)
                }
            }
        } catch {
            return []
        }
    }

    nonisolated func readPendingScreenshot(_ fileName: String) async -> Data? {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            let result: NSData? = try await service.withContinuation { service, continuation in
                service.readPendingScreenshot(fileName) { data in
                    continuation.resume(returning: data)
                }
            }
            return result as Data?
        } catch {
            return nil
        }
    }

    nonisolated func removePendingScreenshot(_ fileName: String) async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.removePendingScreenshot(fileName) { success in
                    continuation.resume(returning: success)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func saveScreenshotToDesktop(fileName: String, data: Data) async -> String? {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.saveScreenshotToDesktop(fileName, data: data as NSData) { savedPath in
                    continuation.resume(returning: savedPath)
                }
            }
        } catch {
            return nil
        }
    }

    nonisolated func saveFileNearSource(sourcePath: String, fileName: String, data: Data) async -> String? {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.saveFileNearSource(sourcePath, fileName: fileName, data: data as NSData) { savedPath in
                    continuation.resume(returning: savedPath)
                }
            }
        } catch {
            return nil
        }
    }

    nonisolated func captureInteractiveScreenshot() async -> Data? {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            let result: NSData? = try await service.withContinuation { service, continuation in
                service.captureInteractiveScreenshot { data in
                    continuation.resume(returning: data)
                }
            }
            return result as Data?
        } catch {
            return nil
        }
    }

    // MARK: - Selected Text Grabbing

    nonisolated func readFocusedSelectedText() async -> String? {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.readFocusedSelectedText { text in
                    continuation.resume(returning: text)
                }
            }
        } catch {
            return nil
        }
    }

    nonisolated func simulateCommandC() async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.simulateCommandC { ok in
                    continuation.resume(returning: ok)
                }
            }
        } catch {
            return false
        }
    }

    // MARK: - Universal File Format Conversion

    nonisolated func isFFmpegAvailable() async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.isFFmpegAvailable { available in
                    continuation.resume(returning: available)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func startFileConversion(jobId: String, inputPaths: [String], targetFormat: String) async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.startFileConversion(jobId, inputPaths: inputPaths, targetFormat: targetFormat) { started in
                    continuation.resume(returning: started)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func getFileConversionStatus(jobId: String) async -> [String: String]? {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.getFileConversionStatus(jobId) { snapshot in
                    continuation.resume(returning: snapshot)
                }
            }
        } catch {
            return nil
        }
    }

    nonisolated func cancelFileConversion(jobId: String) async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.cancelFileConversion(jobId) { ok in
                    continuation.resume(returning: ok)
                }
            }
        } catch {
            return false
        }
    }

    // MARK: - LAN Quick Transfer

    nonisolated func startLanTransferServer(preferredPort: Int = 18765) async -> [String: String]? {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.startLanTransferServer(preferredPort) { info in
                    continuation.resume(returning: info)
                }
            }
        } catch {
            return nil
        }
    }

    nonisolated func stopLanTransferServer() async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.stopLanTransferServer { ok in
                    continuation.resume(returning: ok)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func stopLanTransferServerSynchronously() {
        let conn = NSXPCConnection(serviceName: serviceName)
        conn.remoteObjectInterface = NSXPCInterface(with: (any BoringNotchXPCHelperProtocol).self)
        conn.resume()
        let semaphore = DispatchSemaphore(value: 0)
        if let proxy = conn.synchronousRemoteObjectProxyWithErrorHandler({ _ in
            semaphore.signal()
        }) as? BoringNotchXPCHelperProtocol {
            proxy.stopLanTransferServer { _ in
                semaphore.signal()
            }
            _ = semaphore.wait(timeout: .now() + 1.5)
        }
        conn.invalidate()
    }

    nonisolated func getLanTransferState() async -> String? {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.getLanTransferState { json in
                    continuation.resume(returning: json)
                }
            }
        } catch {
            return nil
        }
    }

    nonisolated func lanTransferShareFiles(_ filePaths: [String]) async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.lanTransferShareFiles(filePaths) { ok in
                    continuation.resume(returning: ok)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func lanTransferAddText(_ text: String) async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.lanTransferAddText(text) { ok in
                    continuation.resume(returning: ok)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func lanTransferRemoveItem(_ itemId: String) async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.lanTransferRemoveItem(itemId) { ok in
                    continuation.resume(returning: ok)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func lanTransferClearItems() async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.lanTransferClearItems { ok in
                    continuation.resume(returning: ok)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func getLanTransferSaveDirectory() async -> String? {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.getLanTransferSaveDirectory { path in
                    continuation.resume(returning: path)
                }
            }
        } catch {
            return nil
        }
    }

    nonisolated func lanTransferProbePeers() async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.lanTransferProbePeers { ok in
                    continuation.resume(returning: ok)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func lanTransferSendFilesToPeer(baseURL: String, peerName: String, filePaths: [String]) async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.lanTransferSendFilesToPeer(baseURL, peerName: peerName, filePaths: filePaths) { ok in
                    continuation.resume(returning: ok)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func lanTransferSendTextToPeer(baseURL: String, peerName: String, text: String) async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.lanTransferSendTextToPeer(baseURL, peerName: peerName, text: text) { ok in
                    continuation.resume(returning: ok)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func lanTransferUpdateSecurityConfig(onlyPairedPeers: Bool, selfPeerId: String, trustedSecretsJSON: String) async -> Bool {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.lanTransferUpdateSecurityConfig(onlyPairedPeers, selfPeerId: selfPeerId, trustedSecretsJSON: trustedSecretsJSON) { ok in
                    continuation.resume(returning: ok)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func lanTransferCancelActive() async -> Bool {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.lanTransferCancelActive { ok in
                    continuation.resume(returning: ok)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func lanTransferRefreshNetwork() async -> Bool {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.lanTransferRefreshNetwork { ok in
                    continuation.resume(returning: ok)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func lanTransferOpenPath(_ path: String, revealInFinder: Bool) async -> Bool {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.lanTransferOpenPath(path, revealInFinder: revealInFinder) { ok in
                    continuation.resume(returning: ok)
                }
            }
        } catch {
            return false
        }
    }

    // MARK: - Screen Recording Trim & Demo Export

    nonisolated func startVideoTrimExport(jobId: String, optionsJSON: String) async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.startVideoTrimExport(jobId, optionsJSON: optionsJSON) { ok in
                    continuation.resume(returning: ok)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func getVideoTrimExportStatus(jobId: String) async -> [String: String]? {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.getVideoTrimExportStatus(jobId) { status in
                    continuation.resume(returning: status)
                }
            }
        } catch {
            return nil
        }
    }

    nonisolated func cancelVideoTrimExport(jobId: String) async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.cancelVideoTrimExport(jobId) { ok in
                    continuation.resume(returning: ok)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func saveRecordingToDesktop(sourcePath: String, suggestedName: String) async -> String? {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.saveRecordingToDesktop(sourcePath, suggestedName: suggestedName) { path in
                    continuation.resume(returning: path)
                }
            }
        } catch {
            return nil
        }
    }

    // MARK: - Media Deck (External Display DDC/Gamma/KeepAwake & Core Audio Mixer)

    nonisolated func getExternalDisplayState(forceHardwareRead: Bool) async -> String? {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.getExternalDisplayState(forceHardwareRead) { json in
                    continuation.resume(returning: json)
                }
            }
        } catch {
            return nil
        }
    }

    nonisolated func setExternalDisplayBrightness(_ percent: Int) async -> Bool {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.setExternalDisplayBrightness(percent) { ok in
                    continuation.resume(returning: ok)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func setExternalDisplayContrast(_ percent: Int) async -> Bool {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.setExternalDisplayContrast(percent) { ok in
                    continuation.resume(returning: ok)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func setExternalDisplayInputSource(_ vcpValue: Int) async -> Bool {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.setExternalDisplayInputSource(vcpValue) { ok in
                    continuation.resume(returning: ok)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func setExternalDisplayNightMode(enabled: Bool, warmth: Double, dimming: Double) async -> Bool {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.setExternalDisplayNightMode(enabled, warmth: warmth, dimming: dimming) { ok in
                    continuation.resume(returning: ok)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func setExternalDisplayKeepAwake(_ enabled: Bool) async -> Bool {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.setExternalDisplayKeepAwake(enabled) { ok in
                    continuation.resume(returning: ok)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func getAudioControlState() async -> String? {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.getAudioControlState { json in
                    continuation.resume(returning: json)
                }
            }
        } catch {
            return nil
        }
    }

    nonisolated func setDefaultAudioOutputDevice(uid: String) async -> Bool {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.setDefaultAudioOutputDevice(uid) { ok in
                    continuation.resume(returning: ok)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func setAudioMasterVolume(_ volume: Float) async -> Bool {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.setAudioMasterVolume(volume) { ok in
                    continuation.resume(returning: ok)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func setAudioMasterMute(_ muted: Bool) async -> Bool {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.setAudioMasterMute(muted) { ok in
                    continuation.resume(returning: ok)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func setAudioAppVolume(appKey: String, volume: Float, muted: Bool) async -> Bool {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.setAudioAppVolume(appKey, volume: volume, muted: muted) { ok in
                    continuation.resume(returning: ok)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func resetAllAudioAppVolumes() async -> Bool {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.resetAllAudioAppVolumes { ok in
                    continuation.resume(returning: ok)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func cleanupMediaDeckSynchronously() {
        let conn = NSXPCConnection(serviceName: serviceName)
        conn.remoteObjectInterface = NSXPCInterface(with: (any BoringNotchXPCHelperProtocol).self)
        conn.resume()
        let sem = DispatchSemaphore(value: 0)
        if let proxy = conn.synchronousRemoteObjectProxyWithErrorHandler({ _ in
            sem.signal()
        }) as? BoringNotchXPCHelperProtocol {
            proxy.cleanupMediaDeckResources { _ in
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 1.5)
        }
        conn.invalidate()
    }

    // MARK: - Interactive Window Centering (Unsandboxed AXUIElement)

    nonisolated func centerAppWindow(
        ownerPID: Int32,
        hintRect: CGRect,
        visibleRect: CGRect,
        resizeToComfort: Bool
    ) async -> (ok: Bool, error: String) {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.centerAppWindow(
                    ownerPID,
                    hintX: Double(hintRect.origin.x),
                    hintY: Double(hintRect.origin.y),
                    hintW: Double(hintRect.size.width),
                    hintH: Double(hintRect.size.height),
                    visibleX: Double(visibleRect.origin.x),
                    visibleY: Double(visibleRect.origin.y),
                    visibleW: Double(visibleRect.size.width),
                    visibleH: Double(visibleRect.size.height),
                    resizeToComfort: resizeToComfort
                ) { ok, errMsg in
                    continuation.resume(returning: (ok, errMsg))
                }
            }
        } catch {
            return (false, "XPC 助手未响应，请重启灵屿重试")
        }
    }

    // MARK: - Archive Compression & Extraction (Unsandboxed)

    nonisolated func getArchiveEngineStatus() async -> String? {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.getArchiveEngineStatus { json in
                    continuation.resume(returning: json)
                }
            }
        } catch {
            return nil
        }
    }

    nonisolated func startArchiveInstall7zz(jobId: String) async -> Bool {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.startArchiveInstall7zz(jobId) { started in
                    continuation.resume(returning: started)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func inspectArchivePaths(_ paths: [String]) async -> String? {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.inspectArchivePaths(paths) { json in
                    continuation.resume(returning: json)
                }
            }
        } catch {
            return nil
        }
    }

    nonisolated func startArchiveCompress(jobId: String, optionsJSON: String) async -> Bool {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.startArchiveCompress(jobId, optionsJSON: optionsJSON) { started in
                    continuation.resume(returning: started)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func startArchiveExtract(jobId: String, optionsJSON: String) async -> Bool {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.startArchiveExtract(jobId, optionsJSON: optionsJSON) { started in
                    continuation.resume(returning: started)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func getArchiveJobStatus(jobId: String) async -> [String: String]? {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.getArchiveJobStatus(jobId) { snapshot in
                    continuation.resume(returning: snapshot)
                }
            }
        } catch {
            return nil
        }
    }

    nonisolated func cancelArchiveJob(jobId: String) async -> Bool {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.cancelArchiveJob(jobId) { ok in
                    continuation.resume(returning: ok)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func prepareArchiveDragPath(sourcePath: String, destDir: String) async -> String? {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.prepareArchiveDragPath(sourcePath, destDir: destDir) { stagedPath in
                    continuation.resume(returning: stagedPath)
                }
            }
        } catch {
            return nil
        }
    }

    nonisolated func listArchiveEntries(archivePath: String, password: String) async -> String? {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.listArchiveEntries(archivePath, password: password) { json in
                    continuation.resume(returning: json)
                }
            }
        } catch {
            return nil
        }
    }

    nonisolated func extractSingleArchiveEntry(archivePath: String, password: String, entryPath: String, destDir: String) async -> String? {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.extractSingleArchiveEntry(archivePath, password: password, entryPath: entryPath, destDir: destDir) { outPath in
                    continuation.resume(returning: outPath)
                }
            }
        } catch {
            return nil
        }
    }

    nonisolated func startArchiveExtractSelected(jobId: String, optionsJSON: String) async -> Bool {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.startArchiveExtractSelected(jobId, optionsJSON: optionsJSON) { started in
                    continuation.resume(returning: started)
                }
            }
        } catch {
            return false
        }
    }

    // MARK: - Smart Input Source Helpers (Unsandboxed AX Caret + Browser Domain)

    nonisolated func getFocusedCaretBounds() async -> CGRect? {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            guard let json = try await service.withContinuation({ service, continuation in
                service.getFocusedCaretBounds { payload in
                    continuation.resume(returning: payload)
                }
            }),
            let data = json.data(using: .utf8),
            let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Double],
            let x = dict["x"], let y = dict["y"], let w = dict["w"], let h = dict["h"] else {
                return nil
            }
            return CGRect(x: x, y: y, width: w, height: h)
        } catch {
            return nil
        }
    }

    nonisolated func getActiveBrowserDomain(ownerPID: Int32) async -> (domain: String, title: String)? {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            guard let json = try await service.withContinuation({ service, continuation in
                service.getActiveBrowserDomain(ownerPID) { payload in
                    continuation.resume(returning: payload)
                }
            }),
            let data = json.data(using: .utf8),
            let dict = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
                return nil
            }
            return (dict["domain"] ?? "", dict["title"] ?? "")
        } catch {
            return nil
        }
    }

    // MARK: - Scrolling Screenshot Smooth Wheel Pulse

    nonisolated func sendSmoothScrollWheel(screenX: Double, screenY: Double, deltaLines: Int32, moveCursor: Bool) async -> Bool {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.sendSmoothScrollWheel(screenX, screenY: screenY, deltaLines: deltaLines, moveCursor: moveCursor) { ok in
                    continuation.resume(returning: ok)
                }
            }
        } catch {
            return false
        }
    }
    // MARK: - Self-Contained AI Quota Collector

    nonisolated func fetchAiQuotas(requestJSON: String) async -> String? {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.fetchAiQuotas(requestJSON) { payload in
                    continuation.resume(returning: payload)
                }
            }
        } catch {
            return nil
        }
    }

    nonisolated func startAntigravityOAuthLogin() async -> String? {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.startAntigravityOAuthLogin { payload in
                    continuation.resume(returning: payload)
                }
            }
        } catch {
            return nil
        }
    }

    nonisolated func importCodexBarAntigravityAccounts() async -> String? {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.importCodexBarAntigravityAccounts { payload in
                    continuation.resume(returning: payload)
                }
            }
        } catch {
            return nil
        }
    }

    nonisolated func startProviderOAuthLogin(providerId: String) async -> String? {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.startProviderOAuthLogin(providerId) { payload in
                    continuation.resume(returning: payload)
                }
            }
        } catch {
            return nil
        }
    }

    nonisolated func exchangeProviderOAuthCode(providerId: String, code: String, verifier: String, state: String) async -> String? {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.exchangeProviderOAuthCode(providerId, code: code, verifier: verifier, state: state) { payload in
                    continuation.resume(returning: payload)
                }
            }
        } catch {
            return nil
        }
    }

    nonisolated func importLocalProviderAccount(providerId: String) async -> String? {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.importLocalProviderAccount(providerId) { payload in
                    continuation.resume(returning: payload)
                }
            }
        } catch {
            return nil
        }
    }

    nonisolated func fetchAiBillingSummary(forceRescan: Bool = false) async -> String? {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.fetchAiBillingSummary(forceRescan) { payload in
                    continuation.resume(returning: payload)
                }
            }
        } catch {
            return nil
        }
    }

    nonisolated func writeLiveActivityDiscoveryFile(_ jsonContent: String) async -> Bool {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.writeLiveActivityDiscoveryFile(jsonContent) { ok in
                    continuation.resume(returning: ok)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func removeLiveActivityDiscoveryFile() async -> Bool {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.removeLiveActivityDiscoveryFile { ok in
                    continuation.resume(returning: ok)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func readGitHubCliToken() async -> String? {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.readGitHubCliToken { token in
                    continuation.resume(returning: token)
                }
            }
        } catch {
            return nil
        }
    }

    nonisolated func probeCodingAgentSessions() async -> String? {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.probeCodingAgentSessions { payload in
                    continuation.resume(returning: payload)
                }
            }
        } catch {
            return nil
        }
    }

    nonisolated func getClaudeCodeHooksStatus() async -> Bool {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.getClaudeCodeHooksStatus { installed in
                    continuation.resume(returning: installed)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func installClaudeCodeHooks(includePermissionHook: Bool) async -> String? {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.installClaudeCodeHooks(includePermissionHook) { err in
                    continuation.resume(returning: err)
                }
            }
        } catch {
            return "XPC 连接失败"
        }
    }

    nonisolated func uninstallClaudeCodeHooks() async -> Bool {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.uninstallClaudeCodeHooks { ok in
                    continuation.resume(returning: ok)
                }
            }
        } catch {
            return false
        }
    }

    // MARK: - Phase 5: Anomaly-Aware Network & High-Load Rescue

    nonisolated func sampleLingYuProcesses() async -> String? {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.sampleLingYuProcesses { payload in
                    continuation.resume(returning: payload)
                }
            }
        } catch {
            return nil
        }
    }

    nonisolated func sampleSystemAnomalyMetrics(includeProcesses: Bool = false) async -> String? {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.sampleSystemAnomalyMetrics(includeProcesses: includeProcesses) { payload in
                    continuation.resume(returning: payload)
                }
            }
        } catch {
            return nil
        }
    }

    nonisolated func terminateUserProcess(pid: Int32, expectedName: String) async -> Bool {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.terminateUserProcess(pid, expectedName: expectedName) { ok in
                    continuation.resume(returning: ok)
                }
            }
        } catch {
            return false
        }
    }

    // MARK: - Long-Task CLI Wrapper

    nonisolated func getLongTaskWrapperStatus() async -> Bool {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.getLongTaskWrapperStatus { installed in
                    continuation.resume(returning: installed)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func installLongTaskWrapper() async -> String? {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.installLongTaskWrapper { err in
                    continuation.resume(returning: err)
                }
            }
        } catch {
            return "XPC 连接失败"
        }
    }

    nonisolated func uninstallLongTaskWrapper() async -> Bool {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.uninstallLongTaskWrapper { ok in
                    continuation.resume(returning: ok)
                }
            }
        } catch {
            return false
        }
    }

    // MARK: - Smart File Processing (Clop-style)

    nonisolated func startSmartFileProcess(jobId: String, optionsJSON: String) async -> Bool {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.startSmartFileProcess(jobId, optionsJSON: optionsJSON) { ok in
                    continuation.resume(returning: ok)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func getSmartFileProcessStatus(jobId: String) async -> [String: String]? {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.getSmartFileProcessStatus(jobId) { status in
                    continuation.resume(returning: status)
                }
            }
        } catch {
            return nil
        }
    }

    nonisolated func cancelSmartFileProcess(jobId: String) async -> Bool {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.cancelSmartFileProcess(jobId) { ok in
                    continuation.resume(returning: ok)
                }
            }
        } catch {
            return false
        }
    }

    // MARK: - Offline PDF Toolbox

    nonisolated func inspectPdfDocument(path: String, password: String) async -> String? {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.inspectPdfDocument(path, password: password) { payload in
                    continuation.resume(returning: payload)
                }
            }
        } catch {
            return nil
        }
    }

    nonisolated func detectBlankPdfPages(path: String, password: String) async -> String? {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.detectBlankPdfPages(path, password: password) { payload in
                    continuation.resume(returning: payload)
                }
            }
        } catch {
            return nil
        }
    }

    nonisolated func startPdfToolboxJob(jobId: String, optionsJSON: String) async -> Bool {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.startPdfToolboxJob(jobId, optionsJSON: optionsJSON) { ok in
                    continuation.resume(returning: ok)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func getPdfToolboxStatus(jobId: String) async -> [String: String]? {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.getPdfToolboxStatus(jobId) { status in
                    continuation.resume(returning: status)
                }
            }
        } catch {
            return nil
        }
    }

    // MARK: - Fast Global File Search (Spotlight)

    nonisolated func searchSpotlightFiles(query: String, category: String, limit: Int) async -> String? {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.searchSpotlightFiles(query, category: category, limit: limit) { payload in
                    continuation.resume(returning: payload)
                }
            }
        } catch {
            return nil
        }
    }

    nonisolated func resolveNetEaseSongId(title: String, duration: Double) async -> String? {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.resolveNetEaseSongId(title, duration: duration) { songId in
                    continuation.resume(returning: songId)
                }
            }
        } catch {
            return nil
        }
    }

    nonisolated func triggerMediaMenuCommand(ownerPID: Int32, action: String) async -> Bool {
        do {
            let service = await MainActor.run { ensureRemoteService() }
            return try await service.withContinuation { service, continuation in
                service.triggerMediaMenuCommand(ownerPID, action: action) { ok in
                    continuation.resume(returning: ok)
                }
            }
        } catch {
            return false
        }
    }
}

extension Notification.Name {
    static let accessibilityAuthorizationChanged = Notification.Name("accessibilityAuthorizationChanged")
}


