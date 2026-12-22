import Foundation
import Cocoa
import AsyncXPCConnection

extension XPCHelperClient {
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
}
