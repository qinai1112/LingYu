//
//  RuntimeDiagnostics.swift
//  boringNotch
//
//  LingYu 5.2.0: Shared display visibility / motion-policy coordinator (Mac mini safe:
//  zero battery polling) + lightweight runtime telemetry for PerformancePanel.
//

import AppKit
import Combine
import Darwin
import Foundation
import QuartzCore

// MARK: - Display Visibility & System Motion Policy (No Battery Polling)

@MainActor
final class SystemDisplayVisibilityMonitor: ObservableObject {
    static let shared = SystemDisplayVisibilityMonitor()

    @Published private(set) var isScreenSleeping: Bool = false
    @Published private(set) var isScreenLocked: Bool = false
    @Published private(set) var reduceMotionEnabled: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    @Published private(set) var isLowPowerModeEnabled: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled
    @Published private(set) var wakeRevision: Int = 0

    /// Unified Core Animation phase anchor so multiple HUD orbital rings & breathing dots
    /// stay phase-aligned and adding/removing an Agent never resets existing animations.
    let sharedAnimationEpoch: CFTimeInterval = CACurrentMediaTime()

    var shouldPauseVisibleAnimations: Bool {
        isScreenSleeping || isScreenLocked
    }

    var activePolicyLabel: String {
        if shouldPauseVisibleAnimations { return "休眠/锁屏暂停" }
        if reduceMotionEnabled { return "系统减少动效" }
        if isLowPowerModeEnabled { return "低电量优化" }
        return "正常"
    }

    private var workspaceObservers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []
    private var defaultObservers: [NSObjectProtocol] = []

    private init() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(
            wsCenter.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isScreenSleeping = true
                }
            }
        )
        workspaceObservers.append(
            wsCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isScreenSleeping = false
                    self?.wakeRevision &+= 1
                }
            }
        )
        workspaceObservers.append(
            wsCenter.addObserver(forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.reduceMotionEnabled = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                }
            }
        )

        let distCenter = DistributedNotificationCenter.default()
        distributedObservers.append(
            distCenter.addObserver(forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isScreenLocked = true
                }
            }
        )
        distributedObservers.append(
            distCenter.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isScreenLocked = false
                    self?.wakeRevision &+= 1
                }
            }
        )

        let nc = NotificationCenter.default
        defaultObservers.append(
            nc.addObserver(forName: Notification.Name.NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isLowPowerModeEnabled = ProcessInfo.processInfo.isLowPowerModeEnabled
                }
            }
        )
    }

    /// Compute phase-aligned CAAnimation `timeOffset` for a repeating cycle duration.
    nonisolated func alignedTimeOffset(forDuration duration: CFTimeInterval) -> CFTimeInterval {
        guard duration > 0 else { return 0 }
        let elapsed = max(0, CACurrentMediaTime() - sharedAnimationEpoch)
        return elapsed.truncatingRemainder(dividingBy: duration)
    }
}

// MARK: - Lightweight Runtime Telemetry (Zero Idle Timers, Lock-Protected)

struct ModuleExecutionSummary: Identifiable, Sendable {
    let id: String
    let displayName: String
    let countLastMinute: Int
    let avgLocalMs: Double?
    let avgTotalMs: Double
    let p95TotalMs: Double
    let maxTotalMs: Double
    let includesExternalWait: Bool
}

struct RuntimeDiagnosticsSnapshot: Sendable {
    let activeDecorativeAnimationCount: Int
    let activeDecorativeAnimationNames: [String]
    let timerCallbacksPerSecond: Double
    let lastQuotaRefreshAt: Date?
    let lastQuotaRefreshSummary: String
    let moduleSummaries: [ModuleExecutionSummary]
}

final class RuntimeDiagnostics: @unchecked Sendable {
    static let shared = RuntimeDiagnostics()

    private struct ModuleSample {
        let timestamp: TimeInterval // systemUptime
        let localMs: Double?
        let totalMs: Double
    }

    private struct ModuleBucket {
        let displayName: String
        let includesExternalWait: Bool
        var samples: [ModuleSample] = []
    }

    private let lock = NSLock()
    private var activeAnimations = Set<String>()
    private var timerTickTimestamps: [TimeInterval] = []
    private var modules: [String: ModuleBucket] = [:]
    private var lastQuotaRefreshAt: Date?
    private var lastQuotaRefreshSummary: String = "尚未刷新"

    /// When false, module samples still record lightweight aggregate counts/durations
    /// capped at 120 samples per module so there is never unbounded growth or log churn.
    private var detailedSamplingActive: Bool = false

    private init() {}

    func setDetailedSampling(_ active: Bool) {
        lock.lock()
        detailedSamplingActive = active
        lock.unlock()
    }

    func registerDecorativeAnimation(_ id: String) {
        lock.lock()
        activeAnimations.insert(id)
        lock.unlock()
    }

    func unregisterDecorativeAnimation(_ id: String) {
        lock.lock()
        activeAnimations.remove(id)
        lock.unlock()
    }

    func recordTimerCallback() {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        timerTickTimestamps.append(now)
        if timerTickTimestamps.count > 600 {
            let cutoff = now - 10.0
            timerTickTimestamps.removeAll { $0 < cutoff }
        }
        lock.unlock()
    }

    func recordQuotaRefresh(succeeded: Bool, availableCount: Int, totalCount: Int) {
        let now = Date()
        let summary = succeeded
            ? "成功（\(availableCount)/\(totalCount) 平台可用）"
            : "部分或全部失败（\(availableCount)/\(totalCount)）"
        lock.lock()
        lastQuotaRefreshAt = now
        lastQuotaRefreshSummary = summary
        lock.unlock()
    }

    func recordModuleExecution(
        id: String,
        displayName: String,
        localMs: Double?,
        totalMs: Double? = nil,
        includesExternalWait: Bool = false
    ) {
        let now = ProcessInfo.processInfo.systemUptime
        let clampedLocal = localMs.map { max(0, $0) }
        guard let total = totalMs ?? clampedLocal else { return }
        let clampedTotal = max(clampedLocal ?? 0, total)
        lock.lock()
        var bucket = modules[id] ?? ModuleBucket(
            displayName: displayName,
            includesExternalWait: includesExternalWait,
            samples: []
        )
        bucket.samples.append(ModuleSample(timestamp: now, localMs: clampedLocal, totalMs: clampedTotal))
        let maxKeep = detailedSamplingActive ? 240 : 120
        if bucket.samples.count > maxKeep {
            bucket.samples.removeFirst(bucket.samples.count - maxKeep)
        }
        modules[id] = bucket
        lock.unlock()
    }

    func snapshot() -> RuntimeDiagnosticsSnapshot {
        let now = ProcessInfo.processInfo.systemUptime
        let tickCutoff = now - 10.0
        let modCutoff = now - 60.0

        lock.lock()
        timerTickTimestamps.removeAll { $0 < tickCutoff }
        let tickRate = Double(timerTickTimestamps.count) / 10.0
        let animNames = Array(activeAnimations).sorted()
        let animCount = animNames.count
        let qDate = lastQuotaRefreshAt
        let qSummary = lastQuotaRefreshSummary

        var summaries: [ModuleExecutionSummary] = []
        for key in modules.keys.sorted() {
            guard var bucket = modules[key] else { continue }
            bucket.samples.removeAll { $0.timestamp < modCutoff }
            modules[key] = bucket
            guard !bucket.samples.isEmpty else { continue }
            let count = bucket.samples.count
            let local = bucket.samples.compactMap(\.localMs)
            let avgLocal = local.isEmpty ? nil : local.reduce(0, +) / Double(local.count)
            let totals = bucket.samples.map(\.totalMs).sorted()
            let avgTotal = totals.reduce(0.0, +) / Double(count)
            let p95Index = min(totals.count - 1, max(0, Int(ceil(Double(totals.count) * 0.95)) - 1))
            let p95 = totals[p95Index]
            let maxVal = totals.last ?? 0
            summaries.append(
                ModuleExecutionSummary(
                    id: key,
                    displayName: bucket.displayName,
                    countLastMinute: count,
                    avgLocalMs: avgLocal,
                    avgTotalMs: avgTotal,
                    p95TotalMs: p95,
                    maxTotalMs: maxVal,
                    includesExternalWait: bucket.includesExternalWait
                )
            )
        }
        lock.unlock()

        summaries.sort { lhs, rhs in
            if lhs.countLastMinute != rhs.countLastMinute {
                return lhs.countLastMinute > rhs.countLastMinute
            }
            return lhs.maxTotalMs > rhs.maxTotalMs
        }

        return RuntimeDiagnosticsSnapshot(
            activeDecorativeAnimationCount: animCount,
            activeDecorativeAnimationNames: animNames,
            timerCallbacksPerSecond: tickRate,
            lastQuotaRefreshAt: qDate,
            lastQuotaRefreshSummary: qSummary,
            moduleSummaries: summaries
        )
    }

    /// Estimate real bitmap bytes of an NSImage (bytesPerRow * height), deduplicating by CGImage object identity.
    static func estimatedBitmapBytes(of images: [NSImage]) -> UInt64 {
        var seen = Set<ObjectIdentifier>()
        var total: UInt64 = 0
        for img in images {
            var matchedBitmap = false
            for rep in img.representations {
                if let bmp = rep as? NSBitmapImageRep {
                    let key = ObjectIdentifier(bmp)
                    if seen.insert(key).inserted {
                        total &+= UInt64(max(0, bmp.bytesPerRow)) * UInt64(max(0, bmp.pixelsHigh))
                    }
                    matchedBitmap = true
                }
            }
            if !matchedBitmap, let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                let key = ObjectIdentifier(cg)
                if seen.insert(key).inserted {
                    total &+= UInt64(max(0, cg.bytesPerRow)) * UInt64(max(0, cg.height))
                }
            }
        }
        return total
    }
}

// MARK: - On-Demand Zero-Subprocess System Metrics Sampler (For Closed-Notch Micro-Widgets)

@MainActor
final class ClosedNotchMetricsSampler: ObservableObject {
    static let shared = ClosedNotchMetricsSampler()

    @Published private(set) var uploadBytesPerSec: Double = 0
    @Published private(set) var downloadBytesPerSec: Double = 0
    @Published private(set) var cpuPercent: Int = 0
    @Published private(set) var memoryPercent: Int = 0

    private var samplingTask: Task<Void, Never>?
    private var prevNetIn: UInt64 = 0
    private var prevNetOut: UInt64 = 0
    private var prevNetTime: TimeInterval = 0
    private var prevCpuTicks: (user: UInt64, sys: UInt64, idle: UInt64, nice: UInt64)?

    private var activeNeedsNet: Bool = false
    private var activeNeedsCpu: Bool = false
    private var activeNeedsMem: Bool = false

    private init() {}

    func updateDemand(isVisible: Bool, needsNet: Bool, needsCpu: Bool, needsMem: Bool) {
        let shouldRun = isVisible && (needsNet || needsCpu || needsMem) && !SystemDisplayVisibilityMonitor.shared.shouldPauseVisibleAnimations
        activeNeedsNet = needsNet
        activeNeedsCpu = needsCpu
        activeNeedsMem = needsMem

        if !shouldRun {
            samplingTask?.cancel()
            samplingTask = nil
            prevNetTime = 0
            prevCpuTicks = nil
            return
        }

        if samplingTask == nil {
            samplingTask = Task { @MainActor [weak self] in
                guard let self else { return }
                self.sampleOnce()
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(1600))
                    guard !Task.isCancelled else { break }
                    if SystemDisplayVisibilityMonitor.shared.shouldPauseVisibleAnimations {
                        break
                    }
                    RuntimeDiagnostics.shared.recordTimerCallback()
                    self.sampleOnce()
                }
                self.samplingTask = nil
            }
        }
    }

    private func sampleOnce() {
        if activeNeedsNet {
            sampleNetwork()
        }
        if activeNeedsCpu {
            sampleCpu()
        }
        if activeNeedsMem {
            sampleMemory()
        }
    }

    private func sampleNetwork() {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return }
        defer { freeifaddrs(ifaddr) }

        var physicalIn: UInt64 = 0
        var physicalOut: UInt64 = 0
        var tunnelIn: UInt64 = 0
        var tunnelOut: UInt64 = 0
        var hasPhysical = false
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isRunning = (flags & IFF_RUNNING) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            if isUp && isRunning && !isLoopback,
               let addr = current.pointee.ifa_addr,
               addr.pointee.sa_family == UInt8(AF_LINK),
               let data = current.pointee.ifa_data?.assumingMemoryBound(to: if_data.self) {
                let name = String(cString: current.pointee.ifa_name)
                if name.hasPrefix("en") || name.hasPrefix("pdp_ip") {
                    physicalIn &+= UInt64(data.pointee.ifi_ibytes)
                    physicalOut &+= UInt64(data.pointee.ifi_obytes)
                    hasPhysical = true
                } else if name.hasPrefix("utun") {
                    tunnelIn &+= UInt64(data.pointee.ifi_ibytes)
                    tunnelOut &+= UInt64(data.pointee.ifi_obytes)
                }
            }
            ptr = current.pointee.ifa_next
        }
        // Prefer physical NIC counters (en*) so TUN/VPN overlays don't double-count the same bytes
        let totalIn = hasPhysical ? physicalIn : tunnelIn
        let totalOut = hasPhysical ? physicalOut : tunnelOut

        let now = ProcessInfo.processInfo.systemUptime
        if prevNetTime > 0 && now > prevNetTime {
            let dt = now - prevNetTime
            let dIn = totalIn >= prevNetIn ? Double(totalIn - prevNetIn) : 0
            let dOut = totalOut >= prevNetOut ? Double(totalOut - prevNetOut) : 0
            downloadBytesPerSec = dIn / dt
            uploadBytesPerSec = dOut / dt
        }
        prevNetIn = totalIn
        prevNetOut = totalOut
        prevNetTime = now
    }

    private func sampleCpu() {
        var cpuLoad = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &cpuLoad) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return }
        let user = UInt64(cpuLoad.cpu_ticks.0)
        let sys = UInt64(cpuLoad.cpu_ticks.1)
        let idle = UInt64(cpuLoad.cpu_ticks.2)
        let nice = UInt64(cpuLoad.cpu_ticks.3)

        if let prev = prevCpuTicks {
            let dUser = user >= prev.user ? user - prev.user : 0
            let dSys = sys >= prev.sys ? sys - prev.sys : 0
            let dIdle = idle >= prev.idle ? idle - prev.idle : 0
            let dNice = nice >= prev.nice ? nice - prev.nice : 0
            let total = dUser + dSys + dIdle + dNice
            if total > 0 {
                let busy = Double(dUser + dSys + dNice) / Double(total) * 100.0
                cpuPercent = max(0, min(100, Int(round(busy))))
            }
        }
        prevCpuTicks = (user, sys, idle, nice)
    }

    private func sampleMemory() {
        var vmStats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &vmStats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return }
        let pageSize = UInt64(vm_kernel_page_size)
        let usedPages = UInt64(vmStats.active_count) + UInt64(vmStats.wire_count) + UInt64(vmStats.compressor_page_count)
        let usedBytes = usedPages * pageSize
        let totalBytes = ProcessInfo.processInfo.physicalMemory
        if totalBytes > 0 {
            let pct = Double(usedBytes) / Double(totalBytes) * 100.0
            memoryPercent = max(0, min(100, Int(round(pct))))
        }
    }

    static func formatCompactSpeed(_ bytesPerSec: Double) -> String {
        if bytesPerSec < 1024 {
            return "\(Int(max(0, bytesPerSec)))B"
        } else if bytesPerSec < 1024 * 1024 {
            let kb = bytesPerSec / 1024.0
            return kb >= 100 ? String(format: "%.0fK", kb) : String(format: "%.0fK", kb)
        } else if bytesPerSec < 1024 * 1024 * 1024 {
            let mb = bytesPerSec / (1024.0 * 1024.0)
            return mb >= 10 ? String(format: "%.0fM", mb) : String(format: "%.1fM", mb)
        } else {
            return String(format: "%.1fG", bytesPerSec / (1024.0 * 1024.0 * 1024.0))
        }
    }

    static func formatCompactTokens(_ count: Int) -> String {
        if count >= 1_000_000_000 {
            return String(format: "%.1fB", Double(count) / 1_000_000_000.0)
        } else if count >= 1_000_000 {
            let m = Double(count) / 1_000_000.0
            return m >= 100 ? String(format: "%.0fM", m) : String(format: "%.1fM", m)
        } else if count >= 1_000 {
            let k = Double(count) / 1_000.0
            return k >= 100 ? String(format: "%.0fK", k) : String(format: "%.1fK", k)
        }
        return "\(max(0, count))"
    }
}
