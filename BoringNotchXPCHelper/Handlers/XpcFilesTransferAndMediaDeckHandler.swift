import Foundation
import Darwin
import CoreServices
import ApplicationServices
import IOKit
import CoreGraphics
import SQLite3

extension BoringNotchXPCHelper {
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

}
