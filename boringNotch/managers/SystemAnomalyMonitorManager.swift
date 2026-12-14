//
//  SystemAnomalyMonitorManager.swift
//  boringNotch
//
//  Phase 5: Anomaly-Aware Network Speed & High-Load Rescue.
//  - Completely invisible during normal lightweight usage (zero permanent HUD clutter).
//  - Samples NIC byte delta every 2s; surfaces download/upload capsule ONLY after >=3s sustained above threshold
//    and hides automatically after 5s below threshold.
//  - Surfaces high-load rescue ONLY when normalized system CPU > 85% sustained 30s or RAM > 90% sustained 10s
//    for non-whitelisted user processes, with 10-minute per-process cooldown and confirmation before SIGTERM.
//

import AppKit
import Combine
import Defaults
import Foundation

@MainActor
final class SystemAnomalyMonitorManager: ObservableObject {
    static let shared = SystemAnomalyMonitorManager()

    @Published private(set) var lastStatusSummary: String = "静默守护中（异常时自动露头）"

    private var pollTask: Task<Void, Never>?
    private var isScreenAsleep: Bool = false
    private var cancellables: Set<AnyCancellable> = []
    private var sleepObservers: [NSObjectProtocol] = []

    // Network throughput state
    private var prevRxBytes: UInt64?
    private var prevTxBytes: UInt64?
    private var prevSampleDate: Date?
    private var netHighSince: Date?
    private var netLowSince: Date?
    private var isNetBannerShowing: Bool = false

    // High load state
    private var prevCpuActive: UInt64?
    private var prevCpuTotal: UInt64?
    private var highCpuSince: Date?
    private var highMemSince: Date?
    private var lastProcessLookup: Date?
    private var cooldownUntilByProcess: [String: Date] = [:]

    private init() {
        registerCallbacks()

        Publishers.Merge(
            Defaults.publisher(.anomalyNetMonitorEnabled).dropFirst().map { _ in () },
            Defaults.publisher(.anomalyHighLoadEnabled).dropFirst().map { _ in () }
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] _ in
            self?.refreshRunningState()
        }
        .store(in: &cancellables)

        let ws = NSWorkspace.shared.notificationCenter
        sleepObservers.append(ws.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isScreenAsleep = true
                self?.stopLoopOnly()
            }
        })
        sleepObservers.append(ws.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isScreenAsleep = false
                self?.resetCounters()
                self?.refreshRunningState()
            }
        })
    }

    func startIfEnabled() {
        refreshRunningState()
    }

    func stop() {
        stopLoopOnly()
        clearActivities()
        resetCounters()
    }

    private func refreshRunningState() {
        let needNet = Defaults[.anomalyNetMonitorEnabled]
        let needLoad = Defaults[.anomalyHighLoadEnabled]

        if !needNet && isNetBannerShowing {
            LiveActivityHub.shared.removeExternal(id: "anomaly.net")
            isNetBannerShowing = false
        }
        if !needLoad {
            LiveActivityHub.shared.removeExternal(id: "anomaly.load")
            highCpuSince = nil
            highMemSince = nil
            lastProcessLookup = nil
        }

        guard (needNet || needLoad), !isScreenAsleep else {
            stopLoopOnly()
            return
        }
        guard pollTask == nil else { return }

        pollTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled && !self.isScreenAsleep &&
                    (Defaults[.anomalyNetMonitorEnabled] || Defaults[.anomalyHighLoadEnabled]) {
                await self.sampleOnce()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func stopLoopOnly() {
        pollTask?.cancel()
        pollTask = nil
    }

    private func resetCounters() {
        prevRxBytes = nil
        prevTxBytes = nil
        prevSampleDate = nil
        netHighSince = nil
        netLowSince = nil
        prevCpuActive = nil
        prevCpuTotal = nil
        highCpuSince = nil
        highMemSince = nil
        lastProcessLookup = nil
    }

    private func clearActivities() {
        LiveActivityHub.shared.removeExternal(id: "anomaly.net")
        LiveActivityHub.shared.removeExternal(id: "anomaly.load")
        isNetBannerShowing = false
    }

    private func parsedWhitelist() -> [String] {
        Defaults[.anomalyWhitelistProcesses]
            .split(whereSeparator: { $0 == "," || $0 == "，" || $0 == "\n" || $0 == ";" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
    }

    private func isWhitelisted(_ processName: String) -> Bool {
        let lower = processName.lowercased()
        for entry in parsedWhitelist() {
            if lower == entry || lower.contains(entry) {
                return true
            }
        }
        return false
    }

    private func sampleOnce() async {
        guard let raw = await XPCHelperClient.shared.sampleSystemAnomalyMetrics(),
              let data = raw.data(using: .utf8),
              let m = try? JSONDecoder().decode(AnomalySampleDTO.self, from: data), !Task.isCancelled
        else { return }

        let now = Date()

        // 1. High-throughput network speed detection
        if Defaults[.anomalyNetMonitorEnabled] {
            if let lastRx = prevRxBytes, let lastTx = prevTxBytes, let lastDate = prevSampleDate {
                let dt = now.timeIntervalSince(lastDate)
                if dt >= 0.5 && dt <= 10.0 && m.rxBytes >= lastRx && m.txBytes >= lastTx {
                    let downMBps = Double(m.rxBytes - lastRx) / dt / (1024.0 * 1024.0)
                    let upMBps = Double(m.txBytes - lastTx) / dt / (1024.0 * 1024.0)
                    let peak = max(downMBps, upMBps)
                    let threshold = max(0.5, Defaults[.anomalyNetThresholdMBps])

                    if peak >= threshold {
                        netLowSince = nil
                        if netHighSince == nil { netHighSince = now }
                        // Sustained >= 3s above threshold (2 consecutive 2s samples)
                        if let since = netHighSince, now.timeIntervalSince(since) >= 2.0 {
                            isNetBannerShowing = true
                            let isDown = downMBps >= upMBps
                            let arrow = isDown ? "↓" : "↑"
                            let speedStr = peak >= 100
                                ? String(format: "%.0f", peak)
                                : String(format: "%.1f", peak)
                            let compact = "\(arrow)\(speedStr)M"
                            let title = isDown
                                ? "高速下载 · ↓ \(speedStr) MB/s"
                                : "高速上传 · ↑ \(speedStr) MB/s"
                            let progress = min(1.0, max(0.08, peak / max(20.0, threshold * 10.0)))

                            LiveActivityHub.shared.upsertExternal(LiveActivityItem(
                                id: "anomaly.net",
                                source: .localApi,
                                priority: 48,
                                status: .running,
                                progress: progress,
                                title: title,
                                compactText: compact,
                                icon: isDown ? "download" : "upload",
                                accentHex: isDown ? "#38BDF8" : "#A855F7",
                                updatedAt: now,
                                expiresAt: now.addingTimeInterval(12),
                                dismissible: true
                            ))
                            lastStatusSummary = title
                        }
                    } else {
                        netHighSince = nil
                        if isNetBannerShowing {
                            if netLowSince == nil { netLowSince = now }
                            if let lowSince = netLowSince, now.timeIntervalSince(lowSince) >= 5.0 {
                                LiveActivityHub.shared.removeExternal(id: "anomaly.net")
                                isNetBannerShowing = false
                                netLowSince = nil
                                lastStatusSummary = "静默守护中（异常时自动露头）"
                            }
                        }
                    }
                }
            }
            prevRxBytes = m.rxBytes
            prevTxBytes = m.txBytes
            prevSampleDate = now
        }

        // 2. Normalized High CPU / Memory rescue alert
        if Defaults[.anomalyHighLoadEnabled] {
            var sysCpuPct: Double = 0
            if let lastAct = prevCpuActive, let lastTot = prevCpuTotal,
               m.cpuActive >= lastAct, m.cpuTotal > lastTot {
                sysCpuPct = Double(m.cpuActive - lastAct) / Double(m.cpuTotal - lastTot) * 100.0
            }
            prevCpuActive = m.cpuActive
            prevCpuTotal = m.cpuTotal

            let cpuOver = sysCpuPct >= 85.0
            let memOver = m.memPercent >= 90.0

            if cpuOver {
                if highCpuSince == nil { highCpuSince = now }
            } else {
                highCpuSince = nil
            }

            if memOver {
                if highMemSince == nil { highMemSince = now }
            } else {
                highMemSince = nil
            }

            let triggerCpu = (highCpuSince != nil && now.timeIntervalSince(highCpuSince!) >= 30.0)
            let triggerMem = (highMemSince != nil && now.timeIntervalSince(highMemSince!) >= 10.0)

            guard triggerCpu || triggerMem else { return }
            // Avoid repeated process scans when the top consumer is excluded or in cooldown.
            if let lastProcessLookup, now.timeIntervalSince(lastProcessLookup) < 10 { return }
            lastProcessLookup = now
            guard let json = await XPCHelperClient.shared.sampleSystemAnomalyMetrics(includeProcesses: true),
                  !Task.isCancelled, Defaults[.anomalyHighLoadEnabled],
                  let detail = try? JSONDecoder().decode(AnomalySampleDTO.self, from: Data(json.utf8))
            else { return }
            if detail.topPid > 1, !detail.topName.isEmpty, !isWhitelisted(detail.topName) {
                let procKey = detail.topName.lowercased()
                let inCooldown = cooldownUntilByProcess[procKey].map { $0 > now } ?? false
                if !inCooldown {
                    cooldownUntilByProcess[procKey] = now.addingTimeInterval(600) // 10 min cooldown
                    highCpuSince = nil
                    highMemSince = nil

                    let title: String
                    let compact: String
                    if triggerCpu {
                        let normProcCpu = min(100, Int(round(detail.topCpuRaw / Double(max(1, m.cpuCores)))))
                        let shown = max(normProcCpu, Int(round(sysCpuPct)))
                        title = "\(detail.topName) 负载过高 (\(shown)% CPU)"
                        compact = "\(shown)%"
                    } else {
                        let memInt = Int(round(m.memPercent))
                        title = "内存吃紧 \(memInt)% · \(detail.topName)"
                        compact = "\(memInt)%"
                    }

                    LiveActivityHub.shared.upsertExternal(LiveActivityItem(
                        id: "anomaly.load",
                        source: .localApi,
                        priority: 86,
                        status: .error,
                        isIndeterminate: true,
                        title: title,
                        compactText: compact,
                        icon: "warning",
                        accentHex: "#EF4444",
                        actions: [
                            LiveActivityAction(
                                label: "监视器",
                                type: .focusApp,
                                appIdentifier: "com.apple.ActivityMonitor",
                                accentHex: "#64748B"
                            ),
                            LiveActivityAction(
                                label: "结束进程",
                                type: .callback,
                                callbackId: "anomaly_kill:\(detail.topPid):\(detail.topName)",
                                decision: "kill",
                                accentHex: "#EF4444"
                            )
                        ],
                        updatedAt: now,
                        expiresAt: now.addingTimeInterval(45),
                        dismissible: true
                    ))
                    lastStatusSummary = title
                }
            }
        }
    }

    private func registerCallbacks() {
        LiveActivityHub.shared.registerCallbackHandler(prefix: "anomaly_kill:") { cbId, _ in
            let rest = String(cbId.dropFirst("anomaly_kill:".count))
            let parts = rest.split(separator: ":", maxSplits: 1)
            guard parts.count == 2, let pid = Int32(parts[0]) else { return }
            let name = String(parts[1])

            Task { @MainActor in
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "结束高占用进程「\(name)」？"
                alert.informativeText = "将向进程 \(name)（PID \(pid)）发送温和退出信号（SIGTERM）。未保存的数据可能会丢失。"
                alert.addButton(withTitle: "确认结束")
                alert.addButton(withTitle: "取消")
                NSApp.activate(ignoringOtherApps: true)
                let resp = alert.runModal()
                guard resp == .alertFirstButtonReturn else { return }

                let ok = await XPCHelperClient.shared.terminateUserProcess(pid: pid, expectedName: name)
                LiveActivityHub.shared.removeExternal(id: "anomaly.load")
                LiveActivityHub.shared.upsertExternal(LiveActivityItem(
                    id: "anomaly.load.result",
                    source: .localApi,
                    priority: 70,
                    status: ok ? .success : .error,
                    title: ok ? "已温和结束进程 \(name)" : "无法结束进程 \(name)（已受系统保护）",
                    compactText: ok ? "✓" : "!",
                    icon: ok ? "check" : "warning",
                    accentHex: ok ? "#22C55E" : "#EF4444",
                    expiresAt: Date().addingTimeInterval(4),
                    dismissible: true
                ))
            }
        }
    }
}

private struct AnomalySampleDTO: Decodable {
    let rxBytes: UInt64
    let txBytes: UInt64
    let cpuActive: UInt64
    let cpuTotal: UInt64
    let memPercent: Double
    let cpuCores: Int
    let topPid: Int32
    let topName: String
    let topCpuRaw: Double
    let topMemPct: Double
}
