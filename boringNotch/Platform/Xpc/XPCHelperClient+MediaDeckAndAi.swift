import Foundation
import Cocoa
import AsyncXPCConnection

extension XPCHelperClient {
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
