import CoreGraphics
import Foundation

// MARK: - Domain-Scoped XPC Bridge Protocols
//
// Narrow protocols over XPCHelperClient so Features can depend on domain-specific
// interfaces instead of coupling to the full monolithic XPC client surface.

protocol AiQuotaXpcBridge: AnyObject {
    func fetchAiQuotas(requestJSON: String) async -> String?
    func startAntigravityOAuthLogin() async -> String?
    func importCodexBarAntigravityAccounts() async -> String?
    func startProviderOAuthLogin(providerId: String) async -> String?
    func exchangeProviderOAuthCode(providerId: String, code: String, verifier: String, state: String) async -> String?
    func importLocalProviderAccount(providerId: String) async -> String?
    func fetchAiBillingSummary(forceRescan: Bool) async -> String?
}

protocol TransferXpcBridge: AnyObject {
    func startLanTransferServer(preferredPort: Int) async -> [String: String]?
    func stopLanTransferServer() async -> Bool
    func stopLanTransferServerSynchronously()
    func getLanTransferState() async -> String?
    func lanTransferShareFiles(_ filePaths: [String]) async -> Bool
    func lanTransferAddText(_ text: String) async -> Bool
    func lanTransferRemoveItem(_ itemId: String) async -> Bool
    func lanTransferClearItems() async -> Bool
    func getLanTransferSaveDirectory() async -> String?
    func lanTransferProbePeers() async -> Bool
    func lanTransferSendFilesToPeer(baseURL: String, peerName: String, filePaths: [String]) async -> Bool
    func lanTransferSendTextToPeer(baseURL: String, peerName: String, text: String) async -> Bool
    func lanTransferUpdateSecurityConfig(onlyPairedPeers: Bool, selfPeerId: String, trustedSecretsJSON: String) async -> Bool
    func lanTransferCancelActive() async -> Bool
    func lanTransferRefreshNetwork() async -> Bool
    func lanTransferOpenPath(_ path: String, revealInFinder: Bool) async -> Bool
}

protocol ArchiveXpcBridge: AnyObject {
    func getArchiveEngineStatus() async -> String?
    func startArchiveInstall7zz(jobId: String) async -> Bool
    func inspectArchivePaths(_ paths: [String]) async -> String?
    func startArchiveCompress(jobId: String, optionsJSON: String) async -> Bool
    func startArchiveExtract(jobId: String, optionsJSON: String) async -> Bool
    func getArchiveJobStatus(jobId: String) async -> [String: String]?
    func cancelArchiveJob(jobId: String) async -> Bool
    func prepareArchiveDragPath(sourcePath: String, destDir: String) async -> String?
    func listArchiveEntries(archivePath: String, password: String) async -> String?
    func extractSingleArchiveEntry(archivePath: String, password: String, entryPath: String, destDir: String) async -> String?
    func startArchiveExtractSelected(jobId: String, optionsJSON: String) async -> Bool
}

protocol MediaDeckXpcBridge: AnyObject {
    func getExternalDisplayState(forceHardwareRead: Bool) async -> String?
    func setExternalDisplayBrightness(_ percent: Int) async -> Bool
    func setExternalDisplayContrast(_ percent: Int) async -> Bool
    func setExternalDisplayInputSource(_ vcpValue: Int) async -> Bool
    func setExternalDisplayNightMode(enabled: Bool, warmth: Double, dimming: Double) async -> Bool
    func setExternalDisplayKeepAwake(_ enabled: Bool) async -> Bool
    func getAudioControlState() async -> String?
    func setDefaultAudioOutputDevice(uid: String) async -> Bool
    func setAudioMasterVolume(_ volume: Float) async -> Bool
    func setAudioMasterMute(_ muted: Bool) async -> Bool
    func setAudioAppVolume(appKey: String, volume: Float, muted: Bool) async -> Bool
    func resetAllAudioAppVolumes() async -> Bool
    func cleanupMediaDeckSynchronously()
}

protocol CaptureAndInputXpcBridge: AnyObject {
    func enableScreenshotCapture(_ enable: Bool) async -> Bool
    func restoreScreenshotCaptureSynchronously()
    func waitForCaptureChange() async -> Bool
    func listPendingScreenshots() async -> [String]
    func readPendingScreenshot(_ fileName: String) async -> Data?
    func removePendingScreenshot(_ fileName: String) async -> Bool
    func saveScreenshotToDesktop(fileName: String, data: Data) async -> String?
    func saveFileNearSource(sourcePath: String, fileName: String, data: Data) async -> String?
    func captureInteractiveScreenshot() async -> Data?
    func readFocusedSelectedText() async -> String?
    func simulateCommandC() async -> Bool
    func getFocusedCaretBounds() async -> CGRect?
    func getActiveBrowserDomain(ownerPID: Int32) async -> (domain: String, title: String)?
    func sendSmoothScrollWheel(screenX: Double, screenY: Double, deltaLines: Int32, moveCursor: Bool) async -> Bool
}

extension XPCHelperClient: AiQuotaXpcBridge,
                           TransferXpcBridge,
                           ArchiveXpcBridge,
                           MediaDeckXpcBridge,
                           CaptureAndInputXpcBridge {}
