//
//  LocalLiveActivityServer.swift
//  boringNotch
//
//  Loopback-only (127.0.0.1) HTTP/1.1 Live Activity API server using Apple Network.framework.
//  Security hardening:
//  - Bound strictly to 127.0.0.1 (port 19388..19398 fallback)
//  - Bearer random 32-byte token written to ~/.lingyu/api.json (0600) via unsandboxed XPC Helper
//  - Rejects non-loopback Host headers (DNS Rebinding protection) & any Origin header (CSRF protection)
//  - Max request body 16 KB; whitelisted actions only (zero arbitrary shell execution)
//

import AppKit
import Combine
import Defaults
import Foundation
import Network
import Security

@MainActor
final class LocalLiveActivityServer: ObservableObject {
    static let shared = LocalLiveActivityServer()

    static let defaultPort: UInt16 = 19388
    static let maxPortOffset: UInt16 = 10
    static let maxBodyBytes: Int = 16 * 1024
    static let maxRawRequestBytes: Int = 20 * 1024

    @Published private(set) var isRunning: Bool = false
    @Published private(set) var activePort: Int = Int(defaultPort)
    @Published private(set) var lastError: String? = nil
    @Published private(set) var discoveryFileWritten: Bool = false

    private(set) var authToken: String = ""

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.lingyu.liveactivity.http", qos: .utility)
    private var defaultsCancellable: AnyCancellable?
    private var startedAtISO: String = ""
    private var pendingApprovals: [String: (conn: NWConnection, activityId: String, timeoutTask: Task<Void, Never>)] = [:]

    private init() {
        LiveActivityHub.shared.registerCallbackHandler(prefix: "approval:") { [weak self] callbackId, decision in
            guard let self else { return }
            self.resolvePendingApproval(callbackId: callbackId, decision: decision)
        }

        defaultsCancellable = Defaults.publisher(.liveActivityApiEnabled)
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] change in
                guard let self else { return }
                if change.newValue {
                    self.startIfEnabled()
                } else {
                    self.stop()
                }
            }
    }

    var tokenPreview: String {
        guard authToken.count >= 16 else { return "" }
        return "\(authToken.prefix(12))…\(authToken.suffix(4))"
    }

    func startIfEnabled() {
        guard Defaults[.liveActivityApiEnabled] else {
            stop()
            return
        }
        guard !isRunning, listener == nil else { return }

        if authToken.isEmpty {
            authToken = Self.generateSecureToken()
        }
        lastError = nil

        let preferred = UInt16(clamping: max(1024, min(65500, Defaults[.liveActivityApiPort])))
        tryStartListening(port: preferred, remainingAttempts: Int(Self.maxPortOffset) + 1)
    }

    func stop() {
        resolveAllPendingApprovalsAsFallback()
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil

        let wasRunning = isRunning || discoveryFileWritten
        isRunning = false
        discoveryFileWritten = false

        if wasRunning {
            LiveActivityHub.shared.removeAllExternal(for: .localApi)
            Task {
                _ = await XPCHelperClient.shared.removeLiveActivityDiscoveryFile()
            }
        }
    }

    func stopSynchronously() {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        isRunning = false
        discoveryFileWritten = false
        Task.detached(priority: .userInitiated) {
            _ = await XPCHelperClient.shared.removeLiveActivityDiscoveryFile()
        }
    }

    func sampleCurlCommand() -> String {
        return """
        CFG=~/.lingyu/api.json; PORT=$(jq -r .port "$CFG"); TOK=$(jq -r .token "$CFG"); \\
        curl -sS -X POST "http://127.0.0.1:$PORT/v1/notify" \\
          -H "Authorization: Bearer $TOK" \\
          -H "Content-Type: application/json" \\
          -d '{"title":"构建完成 · 测试通知","status":"success","icon":"check","durationSeconds":5}'
        """
    }

    func sendSelfTestActivity() {
        LiveActivityHub.shared.upsertExternal(LiveActivityItem(
            id: "local.selftest",
            source: .localApi,
            priority: 65,
            status: .running,
            progress: 0.72,
            title: "本地 API 测试 · 编译中",
            compactText: "72%",
            icon: "terminal",
            accentHex: "#38BDF8",
            actions: [
                LiveActivityAction(label: "关闭", type: .dismiss, accentHex: "#64748B")
            ],
            expiresAt: Date().addingTimeInterval(8),
            dismissible: true
        ))
    }

    // MARK: - Listener Setup with Port Fallback

    private func tryStartListening(port: UInt16, remainingAttempts: Int) {
        guard remainingAttempts > 0, let nwPort = NWEndpoint.Port(rawValue: port) else {
            lastError = "无法在 127.0.0.1:\(Self.defaultPort)–\(Self.defaultPort + Self.maxPortOffset) 绑定端口"
            isRunning = false
            return
        }

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)

        do {
            let newListener = try NWListener(using: params)
            self.listener = newListener

            newListener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor [weak self] in
                    guard let self, self.listener === newListener else { return }
                    switch state {
                    case .ready:
                        self.activePort = Int(port)
                        self.isRunning = true
                        self.lastError = nil
                        self.startedAtISO = ISO8601DateFormatter().string(from: Date())
                        await self.publishDiscoveryFile()
                    case .failed(let err):
                        newListener.cancel()
                        self.listener = nil
                        self.isRunning = false
                        if remainingAttempts > 1 && port < 65534 {
                            self.tryStartListening(port: port + 1, remainingAttempts: remainingAttempts - 1)
                        } else {
                            self.lastError = "监听失败: \(err.localizedDescription)"
                        }
                    case .cancelled:
                        self.isRunning = false
                    default:
                        break
                    }
                }
            }

            newListener.newConnectionHandler = { [weak self] conn in
                guard let self else {
                    conn.cancel()
                    return
                }
                self.handleIncomingConnection(conn)
            }

            newListener.start(queue: queue)
        } catch {
            if remainingAttempts > 1 && port < 65534 {
                tryStartListening(port: port + 1, remainingAttempts: remainingAttempts - 1)
            } else {
                lastError = "启动失败: \(error.localizedDescription)"
                isRunning = false
            }
        }
    }

    private func publishDiscoveryFile() async {
        let payload: [String: Any] = [
            "version": 1,
            "host": "127.0.0.1",
            "port": activePort,
            "token": authToken,
            "pid": Int(ProcessInfo.processInfo.processIdentifier),
            "startedAt": startedAtISO
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
              let json = String(data: data, encoding: .utf8)
        else { return }

        let ok = await XPCHelperClient.shared.writeLiveActivityDiscoveryFile(json)
        self.discoveryFileWritten = ok
        if !ok {
            self.lastError = "未能写入 ~/.lingyu/api.json"
        }
    }

    // MARK: - HTTP Connection Handling (Nonisolated Network Queue)

    nonisolated private func handleIncomingConnection(_ conn: NWConnection) {
        conn.start(queue: queue)
        receiveRequest(on: conn, buffer: Data())
    }

    nonisolated private func receiveRequest(on conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] chunk, _, isComplete, error in
            guard let self else {
                conn.cancel()
                return
            }
            if error != nil {
                conn.cancel()
                return
            }

            var acc = buffer
            if let chunk, !chunk.isEmpty {
                acc.append(chunk)
            }

            if acc.count > Self.maxRawRequestBytes {
                self.sendJSON(on: conn, status: 413, reason: "Payload Too Large", body: ["error": "request_too_large"])
                return
            }

            let separator = Data([13, 10, 13, 10]) // \r\n\r\n
            if let headerRange = acc.range(of: separator) {
                let headerData = acc[..<headerRange.lowerBound]
                let bodyStart = headerRange.upperBound
                let contentLength = Self.parseContentLength(from: headerData)

                if contentLength > Self.maxBodyBytes {
                    self.sendJSON(on: conn, status: 413, reason: "Payload Too Large", body: ["error": "body_too_large"])
                    return
                }

                let receivedBodyCount = acc.count - bodyStart
                if receivedBodyCount >= contentLength || isComplete {
                    let bodyData = acc.subdata(in: bodyStart..<min(acc.count, bodyStart + contentLength))
                    let req = Self.parseHTTPRequest(headerData: headerData, bodyData: bodyData)
                    Task { @MainActor [weak self] in
                        guard let self else {
                            conn.cancel()
                            return
                        }
                        self.routeRequest(req, on: conn)
                    }
                    return
                }
            } else if isComplete {
                self.sendJSON(on: conn, status: 400, reason: "Bad Request", body: ["error": "malformed_http"])
                return
            }

            self.receiveRequest(on: conn, buffer: acc)
        }
    }

    // MARK: - Security & Routing (MainActor)

    private func routeRequest(_ req: ParsedHTTPRequest?, on conn: NWConnection) {
        guard let req else {
            sendJSON(on: conn, status: 400, reason: "Bad Request", body: ["error": "invalid_request"])
            return
        }

        // 1. Reject cross-origin browser requests (CSRF / local port probe protection)
        if req.headers["origin"] != nil {
            sendJSON(on: conn, status: 403, reason: "Forbidden", body: ["error": "origin_not_allowed"])
            return
        }

        // 2. Validate Host header strictly against loopback (DNS Rebinding protection)
        guard let rawHost = req.headers["host"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              isAllowedLoopbackHost(rawHost)
        else {
            sendJSON(on: conn, status: 403, reason: "Forbidden", body: ["error": "invalid_host"])
            return
        }

        // 3. Validate Bearer Token in constant time
        guard let authHeader = req.headers["authorization"],
              authHeader.hasPrefix("Bearer ")
        else {
            sendJSON(on: conn, status: 401, reason: "Unauthorized", body: ["error": "missing_bearer_token"])
            return
        }
        let providedToken = String(authHeader.dropFirst("Bearer ".count)).trimmingCharacters(in: .whitespaces)
        guard Self.constantTimeEqual(providedToken, authToken) else {
            sendJSON(on: conn, status: 401, reason: "Unauthorized", body: ["error": "invalid_token"])
            return
        }

        // 4. Route endpoints
        let cleanPath = req.path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? req.path

        switch (req.method, cleanPath) {
        case ("GET", "/v1/health"):
            sendJSON(on: conn, status: 200, reason: "OK", body: [
                "ok": true,
                "port": activePort,
                "pid": Int(ProcessInfo.processInfo.processIdentifier),
                "activeExternalCount": LiveActivityHub.shared.externalActivities.count
            ])

        case ("GET", "/v1/activities"):
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let payload = ActivitiesListResponse(
                ok: true,
                pinnedPrimaryId: LiveActivityHub.shared.pinnedPrimaryId,
                activities: LiveActivityHub.shared.externalActivities
            )
            if let data = try? encoder.encode(payload) {
                sendRawJSON(on: conn, status: 200, reason: "OK", jsonData: data)
            } else {
                sendJSON(on: conn, status: 500, reason: "Internal Server Error", body: ["error": "encode_failed"])
            }

        case ("POST", "/v1/activities"):
            handlePostActivity(body: req.body, on: conn)

        case ("POST", "/v1/notify"):
            handlePostNotify(body: req.body, on: conn)

        case ("POST", "/v1/approvals"):
            handlePostApproval(body: req.body, on: conn)

        case ("POST", "/v1/ci/wake"):
            GitHubCiMonitorManager.shared.wakeNow(reason: "api")
            sendJSON(on: conn, status: 200, reason: "OK", body: ["ok": true])

        default:
            if req.method == "POST", cleanPath.hasPrefix("/v1/activities/"), cleanPath.hasSuffix("/renew") {
                let prefixLen = "/v1/activities/".count
                let suffixLen = "/renew".count
                let startIdx = cleanPath.index(cleanPath.startIndex, offsetBy: prefixLen)
                let endIdx = cleanPath.index(cleanPath.endIndex, offsetBy: -suffixLen)
                let rawId = String(cleanPath[startIdx..<endIdx])
                let decodedId = rawId.removingPercentEncoding ?? rawId
                guard !decodedId.isEmpty else {
                    sendJSON(on: conn, status: 400, reason: "Bad Request", body: ["error": "missing_id"])
                    return
                }
                let dto = try? JSONDecoder().decode(RenewActivityDTO.self, from: req.body)
                let ttl = min(LiveActivityHub.maxExternalTtlSeconds, max(1.0, dto?.ttlSeconds ?? 90.0))
                let renewed = LiveActivityHub.shared.renewExternal(id: decodedId, ttlSeconds: ttl)
                sendJSON(on: conn, status: renewed ? 200 : 404, reason: renewed ? "OK" : "Not Found", body: ["ok": renewed, "id": decodedId])
            } else if req.method == "DELETE", cleanPath.hasPrefix("/v1/activities/") {
                let rawId = String(cleanPath.dropFirst("/v1/activities/".count))
                let decodedId = rawId.removingPercentEncoding ?? rawId
                guard !decodedId.isEmpty else {
                    sendJSON(on: conn, status: 400, reason: "Bad Request", body: ["error": "missing_id"])
                    return
                }
                LiveActivityHub.shared.removeExternal(id: decodedId)
                sendJSON(on: conn, status: 200, reason: "OK", body: ["ok": true, "deleted": decodedId])
            } else {
                sendJSON(on: conn, status: 404, reason: "Not Found", body: ["error": "not_found"])
            }
        }
    }

    private func handlePostActivity(body: Data, on conn: NWConnection) {
        guard let dto = try? JSONDecoder().decode(UpsertActivityDTO.self, from: body) else {
            sendJSON(on: conn, status: 400, reason: "Bad Request", body: ["error": "invalid_json"])
            return
        }

        let trimmedId = dto.id.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTitle = dto.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedId.isEmpty, !trimmedTitle.isEmpty, !trimmedId.hasPrefix("builtin.") else {
            sendJSON(on: conn, status: 400, reason: "Bad Request", body: ["error": "invalid_id_or_title"])
            return
        }

        let source: LiveActivitySource = {
            switch dto.source?.lowercased() {
            case "githubci", "github_ci": return .githubCi
            case "aiagent", "ai_agent": return .aiAgent
            default: return .localApi
            }
        }()

        let status: LiveActivityStatus = {
            switch dto.status?.lowercased() {
            case "waiting": return .waiting
            case "quiet": return .quiet
            case "unknown": return .unknown
            case "success": return .success
            case "error": return .error
            default: return .running
            }
        }()

        let ttl = min(LiveActivityHub.maxExternalTtlSeconds, max(1.0, dto.ttlSeconds ?? LiveActivityHub.defaultExternalTtlSeconds))
        let safeActions: [LiveActivityAction] = (dto.actions ?? []).prefix(2).compactMap { act in
            let label = act.label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !label.isEmpty else { return nil }
            switch act.type.lowercased() {
            case "open_url":
                guard let urlStr = act.url?.trimmingCharacters(in: .whitespacesAndNewlines),
                      let url = URL(string: urlStr),
                      let scheme = url.scheme?.lowercased(),
                      scheme == "https" || scheme == "http"
                else { return nil }
                return LiveActivityAction(label: String(label.prefix(16)), type: .openUrl, url: urlStr, accentHex: act.accentHex)
            case "focus_app":
                guard let ident = act.appIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines), !ident.isEmpty else { return nil }
                return LiveActivityAction(label: String(label.prefix(16)), type: .focusApp, appIdentifier: ident, accentHex: act.accentHex)
            case "dismiss":
                return LiveActivityAction(label: String(label.prefix(16)), type: .dismiss, accentHex: act.accentHex)
            default:
                // Any unknown or shell action type is rejected cleanly
                return nil
            }
        }

        let explicitStartedAt: Date? = {
            guard let ts = dto.startedAt, ts > 1_000_000_000 else { return nil }
            return Date(timeIntervalSince1970: ts)
        }()

        let item = LiveActivityItem(
            id: trimmedId,
            source: source,
            builtinKind: nil,
            priority: min(94, max(1, dto.priority ?? LiveActivityPriority.localApiDefault)),
            status: status,
            progress: dto.progress,
            isIndeterminate: dto.isIndeterminate ?? false,
            title: trimmedTitle,
            compactText: dto.compactText ?? "",
            icon: dto.icon ?? "bolt",
            accentHex: dto.accentHex ?? "#38BDF8",
            actions: safeActions,
            startedAt: explicitStartedAt,
            updatedAt: Date(),
            expiresAt: Date().addingTimeInterval(ttl),
            dismissible: dto.dismissible ?? true
        )

        LiveActivityHub.shared.upsertExternal(item)
        if dto.playSound == true {
            let soundName = (status == .error) ? "Basso" : "Glass"
            NSSound(named: NSSound.Name(soundName))?.play()
        }
        sendJSON(on: conn, status: 200, reason: "OK", body: ["ok": true, "id": trimmedId])
    }

    private func handlePostNotify(body: Data, on conn: NWConnection) {
        guard let dto = try? JSONDecoder().decode(NotifyDTO.self, from: body) else {
            sendJSON(on: conn, status: 400, reason: "Bad Request", body: ["error": "invalid_json"])
            return
        }
        let title = dto.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else {
            sendJSON(on: conn, status: 400, reason: "Bad Request", body: ["error": "empty_title"])
            return
        }

        let status: LiveActivityStatus = {
            switch dto.status?.lowercased() {
            case "waiting": return .waiting
            case "quiet": return .quiet
            case "unknown": return .unknown
            case "error": return .error
            case "running": return .running
            default: return .success
            }
        }()

        let duration = min(15.0, max(1.0, dto.durationSeconds ?? 3.5))
        let id = "notify.\(UUID().uuidString.prefix(8))"
        let item = LiveActivityItem(
            id: id,
            source: .localApi,
            builtinKind: nil,
            priority: 85,
            status: status,
            progress: nil,
            isIndeterminate: false,
            title: title,
            compactText: dto.compactText ?? "",
            icon: dto.icon ?? (status == .error ? "error" : "bell"),
            accentHex: dto.accentHex ?? (status == .error ? "#EF4444" : "#22C55E"),
            actions: [],
            updatedAt: Date(),
            expiresAt: Date().addingTimeInterval(duration),
            dismissible: true
        )
        LiveActivityHub.shared.upsertExternal(item)
        sendJSON(on: conn, status: 200, reason: "OK", body: ["ok": true, "id": id])
    }

    private func handlePostApproval(body: Data, on conn: NWConnection) {
        guard let dto = try? JSONDecoder().decode(ApprovalDTO.self, from: body) else {
            sendJSON(on: conn, status: 400, reason: "Bad Request", body: ["error": "invalid_json"])
            return
        }
        let title = dto.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else {
            sendJSON(on: conn, status: 400, reason: "Bad Request", body: ["error": "empty_title"])
            return
        }

        let approvalKey = "approval:\(UUID().uuidString.prefix(10))"
        let activityId = (dto.id?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? dto.id!.trimmingCharacters(in: .whitespacesAndNewlines)
            : approvalKey
        let timeoutSec = min(115.0, max(5.0, dto.timeoutSeconds ?? 55.0))

        let item = LiveActivityItem(
            id: activityId,
            source: .aiAgent,
            builtinKind: nil,
            priority: LiveActivityPriority.urgentApproval,
            status: .waiting,
            progress: nil,
            isIndeterminate: true,
            title: title,
            compactText: dto.compactText ?? "待确认",
            icon: dto.icon ?? "claude",
            accentHex: "#F59E0B",
            actions: [
                LiveActivityAction(label: "允许", type: .callback, callbackId: approvalKey, decision: "allow", accentHex: "#22C55E"),
                LiveActivityAction(label: "拒绝", type: .callback, callbackId: approvalKey, decision: "deny", accentHex: "#EF4444")
            ],
            updatedAt: Date(),
            expiresAt: Date().addingTimeInterval(timeoutSec + 2),
            dismissible: true
        )
        LiveActivityHub.shared.upsertExternal(item)

        let timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(timeoutSec))
            guard !Task.isCancelled, let self else { return }
            self.resolvePendingApproval(callbackId: approvalKey, decision: "fallback")
        }
        pendingApprovals[approvalKey] = (conn: conn, activityId: activityId, timeoutTask: timeoutTask)
    }

    private func resolvePendingApproval(callbackId: String, decision: String) {
        guard let pending = pendingApprovals.removeValue(forKey: callbackId) else { return }
        pending.timeoutTask.cancel()
        LiveActivityHub.shared.removeExternal(id: pending.activityId)
        sendJSON(on: pending.conn, status: 200, reason: "OK", body: ["ok": true, "decision": decision])
    }

    private func resolveAllPendingApprovalsAsFallback() {
        let keys = Array(pendingApprovals.keys)
        for k in keys {
            resolvePendingApproval(callbackId: k, decision: "fallback")
        }
    }

    // MARK: - Helpers

    private func isAllowedLoopbackHost(_ host: String) -> Bool {
        host == "127.0.0.1"
            || host == "127.0.0.1:\(activePort)"
            || host == "localhost"
            || host == "localhost:\(activePort)"
    }

    nonisolated private static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ab.count == bb.count, !ab.isEmpty else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count {
            diff |= ab[i] ^ bb[i]
        }
        return diff == 0
    }

    private static func generateSecureToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        return "ly_live_\(hex)"
    }

    nonisolated private static func parseContentLength(from headerData: Data) -> Int {
        guard let str = String(data: headerData, encoding: .utf8) else { return 0 }
        for line in str.components(separatedBy: "\r\n").dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2 && parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "content-length" {
                return max(0, Int(parts[1].trimmingCharacters(in: .whitespaces)) ?? 0)
            }
        }
        return 0
    }

    nonisolated private static func parseHTTPRequest(headerData: Data, bodyData: Data) -> ParsedHTTPRequest? {
        guard let headerStr = String(data: headerData, encoding: .utf8) else { return nil }
        let lines = headerStr.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let tokens = requestLine.split(separator: " ")
        guard tokens.count >= 2 else { return nil }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2 {
                headers[parts[0].trimmingCharacters(in: .whitespaces).lowercased()] =
                    parts[1].trimmingCharacters(in: .whitespaces)
            }
        }

        return ParsedHTTPRequest(
            method: String(tokens[0]).uppercased(),
            path: String(tokens[1]),
            headers: headers,
            body: bodyData
        )
    }

    nonisolated private func sendJSON(on conn: NWConnection, status: Int, reason: String, body: [String: Any]) {
        let data = (try? JSONSerialization.data(withJSONObject: body, options: [])) ?? Data("{}".utf8)
        sendRawJSON(on: conn, status: status, reason: reason, jsonData: data)
    }

    nonisolated private func sendRawJSON(on conn: NWConnection, status: Int, reason: String, jsonData: Data) {
        let header = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(jsonData.count)\r\nConnection: close\r\n\r\n"
        var response = Data(header.utf8)
        response.append(jsonData)
        conn.send(content: response, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }
}

// MARK: - Private Wire DTOs

private struct ParsedHTTPRequest {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data
}

private struct ActivitiesListResponse: Encodable {
    let ok: Bool
    let pinnedPrimaryId: String?
    let activities: [LiveActivityItem]
}

private struct UpsertActionDTO: Decodable {
    let label: String
    let type: String
    let url: String?
    let appIdentifier: String?
    let accentHex: String?
}

private struct UpsertActivityDTO: Decodable {
    let id: String
    let source: String?
    let priority: Int?
    let status: String?
    let progress: Double?
    let isIndeterminate: Bool?
    let title: String
    let compactText: String?
    let icon: String?
    let accentHex: String?
    let ttlSeconds: Double?
    let startedAt: Double?
    let dismissible: Bool?
    let playSound: Bool?
    let actions: [UpsertActionDTO]?
}

private struct RenewActivityDTO: Decodable {
    let ttlSeconds: Double?
}

private struct NotifyDTO: Decodable {
    let title: String
    let status: String?
    let compactText: String?
    let icon: String?
    let accentHex: String?
    let durationSeconds: Double?
}

private struct ApprovalDTO: Decodable {
    let id: String?
    let title: String
    let compactText: String?
    let icon: String?
    let timeoutSeconds: Double?
}
