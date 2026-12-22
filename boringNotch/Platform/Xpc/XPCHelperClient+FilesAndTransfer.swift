import Foundation
import Cocoa
import AsyncXPCConnection

extension XPCHelperClient {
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

}
