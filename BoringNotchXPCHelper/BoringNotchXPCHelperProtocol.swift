//
//  BoringNotchXPCHelperProtocol.swift
//  BoringNotchXPCHelper
//
//  Created by Alexander on 2025-11-16.
//

import Foundation

/// The protocol that this service will vend as its API. This protocol will also need to be visible to the process hosting the service.
@objc protocol BoringNotchXPCHelperProtocol {
    func isAccessibilityAuthorized(with reply: @escaping (Bool) -> Void)
    func requestAccessibilityAuthorization()
    func ensureAccessibilityAuthorization(_ promptIfNeeded: Bool, with reply: @escaping (Bool) -> Void)
    // Keyboard backlight / CoreBrightness access (performed by the helper)
    func isKeyboardBrightnessAvailable(with reply: @escaping (Bool) -> Void)
    func currentKeyboardBrightness(with reply: @escaping (NSNumber?) -> Void)
    func setKeyboardBrightness(_ value: Float, with reply: @escaping (Bool) -> Void)
    // Screen brightness access (performed by the helper)
    func isScreenBrightnessAvailable(with reply: @escaping (Bool) -> Void)
    func currentScreenBrightness(with reply: @escaping (NSNumber?) -> Void)
    func setScreenBrightness(_ value: Float, with reply: @escaping (Bool) -> Void)
    // Screenshot capture management (unsandboxed helper)
    func enableScreenshotCapture(_ enable: Bool, with reply: @escaping (Bool) -> Void)
    func waitForCaptureChange(with reply: @escaping (Bool) -> Void)
    func listPendingScreenshots(with reply: @escaping ([String]) -> Void)
    func readPendingScreenshot(_ fileName: String, with reply: @escaping (NSData?) -> Void)
    func removePendingScreenshot(_ fileName: String, with reply: @escaping (Bool) -> Void)
    func saveScreenshotToDesktop(_ fileName: String, data: NSData, with reply: @escaping (String?) -> Void)
    func saveFileNearSource(_ sourcePath: String, fileName: String, data: NSData, with reply: @escaping (String?) -> Void)
    func captureInteractiveScreenshot(with reply: @escaping (NSData?) -> Void)
    // Selected text / translation helpers (unsandboxed helper)
    func readFocusedSelectedText(with reply: @escaping (String?) -> Void)
    func simulateCommandC(with reply: @escaping (Bool) -> Void)
    // Universal file format conversion (unsandboxed helper)
    func isFFmpegAvailable(with reply: @escaping (Bool) -> Void)
    func startFileConversion(_ jobId: String, inputPaths: [String], targetFormat: String, with reply: @escaping (Bool) -> Void)
    func getFileConversionStatus(_ jobId: String, with reply: @escaping ([String: String]?) -> Void)
    func cancelFileConversion(_ jobId: String, with reply: @escaping (Bool) -> Void)
    // LAN Quick Transfer (unsandboxed local HTTP server)
    func startLanTransferServer(_ preferredPort: Int, with reply: @escaping ([String: String]?) -> Void)
    func stopLanTransferServer(with reply: @escaping (Bool) -> Void)
    func getLanTransferState(with reply: @escaping (String?) -> Void)
    func lanTransferShareFiles(_ filePaths: [String], with reply: @escaping (Bool) -> Void)
    func lanTransferAddText(_ text: String, with reply: @escaping (Bool) -> Void)
    func lanTransferRemoveItem(_ itemId: String, with reply: @escaping (Bool) -> Void)
    func lanTransferClearItems(with reply: @escaping (Bool) -> Void)
    func getLanTransferSaveDirectory(with reply: @escaping (String?) -> Void)
    func lanTransferProbePeers(with reply: @escaping (Bool) -> Void)
    func lanTransferSendFilesToPeer(_ baseURL: String, peerName: String, filePaths: [String], with reply: @escaping (Bool) -> Void)
    func lanTransferSendTextToPeer(_ baseURL: String, peerName: String, text: String, with reply: @escaping (Bool) -> Void)
    func lanTransferUpdateSecurityConfig(_ onlyPairedPeers: Bool, selfPeerId: String, trustedSecretsJSON: String, with reply: @escaping (Bool) -> Void)
    func lanTransferCancelActive(with reply: @escaping (Bool) -> Void)
    func lanTransferRefreshNetwork(with reply: @escaping (Bool) -> Void)
    func lanTransferOpenPath(_ path: String, revealInFinder: Bool, with reply: @escaping (Bool) -> Void)
    // Screen recording trim & demo export (unsandboxed FFmpeg / VideoToolbox)
    func startVideoTrimExport(_ jobId: String, optionsJSON: String, with reply: @escaping (Bool) -> Void)
    func getVideoTrimExportStatus(_ jobId: String, with reply: @escaping ([String: String]?) -> Void)
    func cancelVideoTrimExport(_ jobId: String, with reply: @escaping (Bool) -> Void)
    func saveRecordingToDesktop(_ sourcePath: String, suggestedName: String, with reply: @escaping (String?) -> Void)
    // Media Deck: External Display DDC/Gamma/KeepAwake & Core Audio Output/Per-App Mixer
    func getExternalDisplayState(_ forceHardwareRead: Bool, with reply: @escaping (String?) -> Void)
    func setExternalDisplayBrightness(_ percent: Int, with reply: @escaping (Bool) -> Void)
    func setExternalDisplayContrast(_ percent: Int, with reply: @escaping (Bool) -> Void)
    func setExternalDisplayInputSource(_ vcpValue: Int, with reply: @escaping (Bool) -> Void)
    func setExternalDisplayNightMode(_ enabled: Bool, warmth: Double, dimming: Double, with reply: @escaping (Bool) -> Void)
    func setExternalDisplayKeepAwake(_ enabled: Bool, with reply: @escaping (Bool) -> Void)
    func getAudioControlState(with reply: @escaping (String?) -> Void)
    func setDefaultAudioOutputDevice(_ uid: String, with reply: @escaping (Bool) -> Void)
    func setAudioMasterVolume(_ volume: Float, with reply: @escaping (Bool) -> Void)
    func setAudioMasterMute(_ muted: Bool, with reply: @escaping (Bool) -> Void)
    func setAudioAppVolume(_ appKey: String, volume: Float, muted: Bool, with reply: @escaping (Bool) -> Void)
    func resetAllAudioAppVolumes(with reply: @escaping (Bool) -> Void)
    func cleanupMediaDeckResources(with reply: @escaping (Bool) -> Void)
    // Interactive window centering (unsandboxed AXUIElement control)
    func centerAppWindow(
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
    )
    // Archive compression & extraction (unsandboxed dual-layer engine: L1 native ZIP/TAR + L2 7zz)
    func getArchiveEngineStatus(with reply: @escaping (String?) -> Void)
    func startArchiveInstall7zz(_ jobId: String, with reply: @escaping (Bool) -> Void)
    func inspectArchivePaths(_ paths: [String], with reply: @escaping (String?) -> Void)
    func startArchiveCompress(_ jobId: String, optionsJSON: String, with reply: @escaping (Bool) -> Void)
    func startArchiveExtract(_ jobId: String, optionsJSON: String, with reply: @escaping (Bool) -> Void)
    func getArchiveJobStatus(_ jobId: String, with reply: @escaping ([String: String]?) -> Void)
    func cancelArchiveJob(_ jobId: String, with reply: @escaping (Bool) -> Void)
    func prepareArchiveDragPath(_ sourcePath: String, destDir: String, with reply: @escaping (String?) -> Void)
    func listArchiveEntries(_ archivePath: String, password: String, with reply: @escaping (String?) -> Void)
    func extractSingleArchiveEntry(_ archivePath: String, password: String, entryPath: String, destDir: String, with reply: @escaping (String?) -> Void)
    func startArchiveExtractSelected(_ jobId: String, optionsJSON: String, with reply: @escaping (Bool) -> Void)
    // Smart Input Source helpers (unsandboxed AX caret bounds + active browser domain)
    func getFocusedCaretBounds(with reply: @escaping (String?) -> Void)
    func getActiveBrowserDomain(_ ownerPID: Int32, with reply: @escaping (String?) -> Void)
    // Scrolling screenshot smooth wheel pulse (unsandboxed CGEvent)
    func sendSmoothScrollWheel(_ screenX: Double, screenY: Double, deltaLines: Int32, moveCursor: Bool, with reply: @escaping (Bool) -> Void)
    // Self-contained AI Quota collector (unsandboxed local OAuth / Antigravity / API balance probes)
    func fetchAiQuotas(_ requestJSON: String, with reply: @escaping (String?) -> Void)
    func startAntigravityOAuthLogin(with reply: @escaping (String?) -> Void)
    func importCodexBarAntigravityAccounts(with reply: @escaping (String?) -> Void)
    func startProviderOAuthLogin(_ providerId: String, with reply: @escaping (String?) -> Void)
    func exchangeProviderOAuthCode(_ providerId: String, code: String, verifier: String, state: String, with reply: @escaping (String?) -> Void)
    func importLocalProviderAccount(_ providerId: String, with reply: @escaping (String?) -> Void)
    func fetchAiBillingSummary(_ forceRescan: Bool, with reply: @escaping (String?) -> Void)
    // Live Activity Phase 2 helpers (unsandboxed ~/.lingyu/api.json & gh CLI token)
    func writeLiveActivityDiscoveryFile(_ jsonContent: String, with reply: @escaping (Bool) -> Void)
    func removeLiveActivityDiscoveryFile(with reply: @escaping (Bool) -> Void)
    func readGitHubCliToken(with reply: @escaping (String?) -> Void)
    // AI Coding Agent Phase 3 helpers (unsandboxed tail probe & Claude Code Hooks)
    func probeCodingAgentSessions(with reply: @escaping (String?) -> Void)
    func getClaudeCodeHooksStatus(with reply: @escaping (Bool) -> Void)
    func installClaudeCodeHooks(_ includePermissionHook: Bool, with reply: @escaping (String?) -> Void)
    func uninstallClaudeCodeHooks(with reply: @escaping (Bool) -> Void)
    // Phase 5: Anomaly-aware network throughput & high-load rescue (unsandboxed)
    func sampleLingYuProcesses(with reply: @escaping (String?) -> Void)
    func sampleSystemAnomalyMetrics(includeProcesses: Bool, with reply: @escaping (String?) -> Void)
    func terminateUserProcess(_ pid: Int32, expectedName: String, with reply: @escaping (Bool) -> Void)
    // Long-Task CLI Wrapper (zsh ~/.zshrc installer, strict zero-argument privacy)
    func getLongTaskWrapperStatus(with reply: @escaping (Bool) -> Void)
    func installLongTaskWrapper(with reply: @escaping (String?) -> Void)
    func uninstallLongTaskWrapper(with reply: @escaping (Bool) -> Void)
    // Smart File Processing (Clop-style target-size compression, EXIF strip, batch resize/rename/zip)
    func startSmartFileProcess(_ jobId: String, optionsJSON: String, with reply: @escaping (Bool) -> Void)
    func getSmartFileProcessStatus(_ jobId: String, with reply: @escaping ([String: String]?) -> Void)
    func cancelSmartFileProcess(_ jobId: String, with reply: @escaping (Bool) -> Void)
    // Offline PDF Toolbox (PDFKit + CoreGraphics: merge, page manager, compress, blank-page, watermark, decrypt)
    func inspectPdfDocument(_ path: String, password: String, with reply: @escaping (String?) -> Void)
    func detectBlankPdfPages(_ path: String, password: String, with reply: @escaping (String?) -> Void)
    func startPdfToolboxJob(_ jobId: String, optionsJSON: String, with reply: @escaping (Bool) -> Void)
    func getPdfToolboxStatus(_ jobId: String, with reply: @escaping ([String: String]?) -> Void)
    // Fast Global File Search (unsandboxed Spotlight mdfind, zero background index)
    func searchSpotlightFiles(_ query: String, category: String, limit: Int, with reply: @escaping (String?) -> Void)
    // NetEase Cloud Music exact songId resolver (reads unsandboxed local historyTracks SQLite read-only)
    func resolveNetEaseSongId(_ title: String, duration: Double, with reply: @escaping (String?) -> Void)
    // Targeted background media app menu-bar control (zero focus-steal AXUIElement dispatch by PID)
    func triggerMediaMenuCommand(_ ownerPID: Int32, action: String, with reply: @escaping (Bool) -> Void)
}

/*
 To use the service from an application or other process, use NSXPCConnection to establish a connection to the service by doing something like this:

     connectionToService = NSXPCConnection(serviceName: "theboringteam.boringnotch.BoringNotchXPCHelper")
     connectionToService.remoteObjectInterface = NSXPCInterface(with: (any BoringNotchXPCHelperProtocol).self)
     connectionToService.resume()

 Once you have a connection to the service, you can use it like this:

     if let proxy = connectionToService.remoteObjectProxy as? BoringNotchXPCHelperProtocol {
         proxy.performCalculation(firstNumber: 23, secondNumber: 19) { result in
             NSLog("Result of calculation is: \(result)")
         }
     }

 And, when you are finished with the service, clean up the connection like this:

     connectionToService.invalidate()
*/
