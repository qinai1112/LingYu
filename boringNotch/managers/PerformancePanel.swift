//
//  PerformancePanel.swift
//  boringNotch
//
//  LingYu 5.2.0: Upgraded Performance & Diagnostics Center with 3-process footprint,
//  60s CPU trend, read-only active feature status, real bitmap cache estimation,
//  collapsible per-module execution stats (local vs wait), instant snapshot & early-stop
//  redacted diagnostic reports, and low self-overhead (single batched 2s UI update).
//

import AppKit
import Defaults
import SwiftUI

private struct ProcessReading: Decodable, Identifiable, Equatable {
    let name: String
    let pid: Int32
    let seconds: Double
    let bytes: UInt64
    var id: Int32 { pid }
    var cpu: Double?
}

private struct FeatureStatusRow: Identifiable {
    let id: String
    let name: String
    let stateLabel: String
    let isWorking: Bool
    let isEnabled: Bool
}

private struct PerfPanelSnapshot {
    var rows: [ProcessReading] = []
    var trend: [Double] = []
    var diagnostics = RuntimeDiagnosticsSnapshot(
        activeDecorativeAnimationCount: 0,
        activeDecorativeAnimationNames: [],
        timerCallbacksPerSecond: 0,
        lastQuotaRefreshAt: nil,
        lastQuotaRefreshSummary: "尚未刷新",
        moduleSummaries: []
    )
    var imageCacheCount: Int = 0
    var imageCacheBytes: UInt64 = 0
    var lyricsCacheCount: Int = 0
    var policyLabel: String = "正常"
    var features: [FeatureStatusRow] = []
    var statusText: String = "正在读取进程…"

    var totalCpu: Double {
        rows.reduce(0) { $0 + ($1.cpu ?? 0) }
    }

    var totalMemoryMiB: Double {
        Double(rows.reduce(UInt64(0)) { $0 + $1.bytes }) / 1_048_576.0
    }
}

struct PerformancePanel: View {
    @State private var awake = true
    @State private var unlocked = true
    @State private var visible = false
    @State private var snap = PerfPanelSnapshot()

    // Active 120s sampling session state
    @State private var sampleStartedAt: Double? = nil
    @State private var sampleDuration: Double = 0
    @State private var sampleCpuArea: Double = 0
    @State private var samplePeakCpu: Double = 0
    @State private var sampleStartMemoryMiB: Double? = nil
    @State private var samplePeakMemoryMiB: Double = 0
    @State private var samplePerProcessCpuArea: [String: Double] = [:]
    @State private var samplePerProcessPeak: [String: Double] = [:]

    @State private var report: String = ""
    @State private var cacheNotice: String = ""
    @State private var copiedFeedback: Bool = false
    @State private var showModuleStats: Bool = false

    // Do NOT gate on @Environment(\.scenePhase): SettingsWindowController hosts this view in a custom
    // NSWindow/NSHostingView where macOS accessory apps report .background even while the window is on screen!
    private var enabled: Bool { awake && unlocked && visible }

    private func isSettingsWindow(_ notif: Notification) -> Bool {
        guard let target = SettingsWindowController.shared.window,
              let sender = notif.object as? NSWindow else { return false }
        return sender === target
    }

    var body: some View {
        Form {
            overviewSection
            activeFeaturesSection
            backgroundAndCacheSection
            moduleStatsSection
        }
        .formStyle(.grouped)
        .navigationTitle("性能与诊断")
        .onAppear {
            visible = true
            // Populate read-only local diagnostics & feature statuses immediately so the UI is live on frame 1
            snap.diagnostics = RuntimeDiagnostics.shared.snapshot()
            snap.imageCacheCount = ScreenshotManager.shared.cachedItemCount + ScreenRecorderManager.shared.cachedItemCount
            snap.imageCacheBytes = ScreenshotManager.shared.estimatedCacheBytes + ScreenRecorderManager.shared.estimatedCacheBytes
            snap.lyricsCacheCount = MusicManager.shared.cachedItemCount
            snap.policyLabel = SystemDisplayVisibilityMonitor.shared.activePolicyLabel
            snap.features = collectReadOnlyFeatureStatuses()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notif in
            if isSettingsWindow(notif) { visible = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didDeminiaturizeNotification)) { notif in
            if isSettingsWindow(notif) { visible = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didMiniaturizeNotification)) { notif in
            if isSettingsWindow(notif) {
                handleSamplingInterrupted(reason: "窗口最小化")
                visible = false
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notif in
            if isSettingsWindow(notif) {
                handleSamplingInterrupted(reason: "设置窗口关闭")
                visible = false
            }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidSleepNotification)) { _ in
            handleSamplingInterrupted(reason: "显示器休眠")
            awake = false
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidWakeNotification)) { _ in
            awake = true
        }
        .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("com.apple.screenIsLocked"))) { _ in
            handleSamplingInterrupted(reason: "系统锁屏")
            unlocked = false
        }
        .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("com.apple.screenIsUnlocked"))) { _ in
            unlocked = true
        }
        .onDisappear {
            handleSamplingInterrupted(reason: "离开诊断页面")
            RuntimeDiagnostics.shared.setDetailedSampling(false)
            visible = false
        }
        .task(id: enabled) {
            if enabled {
                await sampleLoop()
            } else {
                RuntimeDiagnostics.shared.setDetailedSampling(false)
            }
        }
    }

    // MARK: - Section 1: Real-Time Overview + 60s Trend + Sampling Controls

    private var overviewSection: some View {
        Section("性能与诊断 · 单核 100%") {
            HStack(spacing: 16) {
                kpiTile(title: "CPU（合计）", value: String(format: "%.2f%%", snap.totalCpu), tint: snap.totalCpu > 12 ? .orange : .cyan)
                Divider().frame(height: 26)
                kpiTile(title: "物理内存", value: String(format: "%.1f MiB", snap.totalMemoryMiB), tint: .primary)
                Divider().frame(height: 26)
                kpiTile(title: "运行策略", value: snap.policyLabel, tint: .secondary)
                Spacer(minLength: 0)
            }
            .padding(.vertical, 2)

            if !snap.trend.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Canvas { ctx, size in
                        let scale = max(2.0, snap.trend.max() ?? 2.0)
                        let slotCount = max(30, snap.trend.count)
                        let w = size.width / CGFloat(slotCount)
                        let offset = slotCount - snap.trend.count
                        for (i, value) in snap.trend.enumerated() {
                            let h = max(2, size.height * CGFloat(value / scale))
                            let x = CGFloat(i + offset) * w
                            let barColor: Color = value > 12 ? .orange : .cyan
                            ctx.fill(
                                Path(roundedRect: CGRect(x: x, y: size.height - h, width: max(2, w * 0.76), height: h), cornerRadius: 1.5),
                                with: .color(barColor)
                            )
                        }
                    }
                    .frame(height: 40)

                    Text("最近 60 秒 CPU 趋势（\(snap.statusText)）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text(snap.statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            ForEach(snap.rows) { row in
                HStack {
                    Text(row.name)
                    Spacer()
                    Text(row.cpu.map { String(format: "%.2f%%", $0) } ?? "采样中")
                        .foregroundStyle(.secondary)
                    Text(String(format: "%.1f MiB", Double(row.bytes) / 1_048_576.0))
                        .frame(width: 96, alignment: .trailing)
                }
                .font(.callout)
                .monospacedDigit()
            }

            HStack(spacing: 8) {
                if sampleStartedAt == nil {
                    Button("开始 120 秒采样") {
                        beginSampling()
                    }
                    .disabled(snap.rows.isEmpty)
                } else {
                    Button("停止并生成报告（\(Int(sampleDuration))s）") {
                        finishSampling(reason: "手动提前结束")
                    }
                }

                Button("当前快照") {
                    report = buildSnapshotReport()
                }
                .disabled(snap.rows.isEmpty)

                if !report.isEmpty {
                    Button(copiedFeedback ? "已复制 ✓" : "复制报告") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(report, forType: .string)
                        copiedFeedback = true
                        Task {
                            try? await Task.sleep(for: .seconds(1.5))
                            copiedFeedback = false
                        }
                    }
                }
            }

            if !report.isEmpty {
                Text(report)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
            }
        }
    }

    // MARK: - Section 2: Active Features (Strictly Read-Only, Zero Service Side-Effects)

    private var activeFeaturesSection: some View {
        Section("活跃功能") {
            ForEach(snap.features) { feat in
                HStack(spacing: 8) {
                    Circle()
                        .fill(feat.isWorking ? Color.green : (feat.isEnabled ? Color.cyan.opacity(0.65) : Color.secondary.opacity(0.35)))
                        .frame(width: 7, height: 7)
                    Text(feat.name)
                    Spacer()
                    Text(feat.stateLabel)
                        .foregroundStyle(feat.isWorking ? .primary : .secondary)
                }
                .font(.callout)
            }
        }
    }

    // MARK: - Section 3: Background Activity & Cache Management

    private var backgroundAndCacheSection: some View {
        Section("后台活动与缓存") {
            LabeledContent("已登记装饰动画", value: "\(snap.diagnostics.activeDecorativeAnimationCount) 个")
            LabeledContent("已埋点定时器回调", value: String(format: "%.1f 次/秒", snap.diagnostics.timerCallbacksPerSecond))
            LabeledContent("缩略图缓存（估算）") {
                if snap.imageCacheBytes > 0 {
                    Text(String(format: "%.1f MiB · %d 项", Double(snap.imageCacheBytes) / 1_048_576.0, snap.imageCacheCount))
                        .monospacedDigit()
                } else {
                    Text("\(snap.imageCacheCount) 项")
                        .monospacedDigit()
                }
            }
            LabeledContent("歌词缓存", value: "\(snap.lyricsCacheCount) 首")
            LabeledContent("最近额度刷新") {
                if let date = snap.diagnostics.lastQuotaRefreshAt {
                    Text("\(relativeAgeText(since: date)) · \(snap.diagnostics.lastQuotaRefreshSummary)")
                        .foregroundStyle(.secondary)
                } else {
                    Text(snap.diagnostics.lastQuotaRefreshSummary)
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 10) {
                Button("清理可再生缓存") {
                    purgeCachesAndMeasure()
                }
                .disabled(snap.imageCacheCount == 0 && snap.lyricsCacheCount == 0)

                if !cacheNotice.isEmpty {
                    Text(cacheNotice)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Text("仅统计可读取的灵屿进程。装饰动画与定时器计数不等同于系统总唤醒或 GPU 帧率。清理缓存保留所有原件与历史记录。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Section 4: Collapsible Module Execution Statistics

    private var moduleStatsSection: some View {
        Section {
            DisclosureGroup("模块运行统计（近 60 秒）", isExpanded: $showModuleStats) {
                if snap.diagnostics.moduleSummaries.isEmpty {
                    Text("暂无数据（等待已埋点模块执行后自动汇总）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 4)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("模块").frame(maxWidth: .infinity, alignment: .leading)
                            Text("次数/分").frame(width: 52, alignment: .trailing)
                            Text("均值").frame(width: 56, alignment: .trailing)
                            Text("P95").frame(width: 56, alignment: .trailing)
                            Text("最大").frame(width: 56, alignment: .trailing)
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)

                        ForEach(snap.diagnostics.moduleSummaries) { mod in
                            HStack {
                                HStack(spacing: 4) {
                                    Text(mod.displayName)
                                        .lineLimit(1)
                                    if mod.includesExternalWait {
                                        Text("含等待")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                Text("\(mod.countLastMinute)")
                                    .frame(width: 52, alignment: .trailing)
                                Text(mod.includesExternalWait ? formatMs(mod.avgTotalMs) : (mod.avgLocalMs.map { formatMs($0) } ?? "—"))
                                    .frame(width: 56, alignment: .trailing)
                                Text(formatMs(mod.p95TotalMs))
                                    .frame(width: 56, alignment: .trailing)
                                Text(formatMs(mod.maxTotalMs))
                                    .frame(width: 56, alignment: .trailing)
                            }
                            .font(.caption)
                            .monospacedDigit()
                        }

                        Text("说明：标有「含等待」的模块耗时包含网络或 XPC 通信等待，不等同于本地 CPU 占用。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.top, 2)
                    }
                    .padding(.top, 4)
                }
            }
        }
    }

    // MARK: - Helpers & Sampling Loop

    private func kpiTile(title: String, value: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.title3.weight(.semibold))
                .foregroundStyle(tint)
                .monospacedDigit()
        }
    }

    private func formatMs(_ ms: Double) -> String {
        if ms >= 1000 { return String(format: "%.1fs", ms / 1000.0) }
        if ms >= 10 { return String(format: "%.0fms", ms) }
        return String(format: "%.1fms", ms)
    }

    private func relativeAgeText(since date: Date) -> String {
        let secs = max(0, Int(Date().timeIntervalSince(date)))
        if secs < 10 { return "刚刚" }
        if secs < 60 { return "\(secs) 秒前" }
        if secs < 3600 { return "\(secs / 60) 分钟前" }
        return "\(secs / 3600) 小时前"
    }

    private func beginSampling() {
        report = ""
        sampleDuration = 0
        sampleCpuArea = 0
        samplePeakCpu = 0
        sampleStartMemoryMiB = snap.totalMemoryMiB
        samplePeakMemoryMiB = snap.totalMemoryMiB
        samplePerProcessCpuArea = [:]
        samplePerProcessPeak = [:]
        sampleStartedAt = ProcessInfo.processInfo.systemUptime
        RuntimeDiagnostics.shared.setDetailedSampling(true)
    }

    private func handleSamplingInterrupted(reason: String) {
        guard sampleStartedAt != nil else { return }
        finishSampling(reason: "因\(reason)中止")
    }

    private func finishSampling(reason: String?) {
        let hadStart = sampleStartedAt != nil
        sampleStartedAt = nil
        RuntimeDiagnostics.shared.setDetailedSampling(false)
        guard hadStart else { return }
        if sampleDuration < 0.5 {
            report = "采样有效时长不足 1 秒（\(reason ?? "未采集到有效区间")），未生成平均值。"
            return
        }
        report = buildSamplingReport(reason: reason)
    }

    private func purgeCachesAndMeasure() {
        let beforeItems = snap.imageCacheCount + snap.lyricsCacheCount
        let beforeBytes = snap.imageCacheBytes
        MusicManager.shared.purgeDerivedCache()
        ScreenshotManager.shared.purgeDerivedCache()
        ScreenRecorderManager.shared.purgeDerivedCache()

        // Re-read real remaining amounts immediately
        let afterImgCount = ScreenshotManager.shared.cachedItemCount + ScreenRecorderManager.shared.cachedItemCount
        let afterImgBytes = ScreenshotManager.shared.estimatedCacheBytes + ScreenRecorderManager.shared.estimatedCacheBytes
        let afterLyrics = MusicManager.shared.cachedItemCount
        snap.imageCacheCount = afterImgCount
        snap.imageCacheBytes = afterImgBytes
        snap.lyricsCacheCount = afterLyrics

        let freedItems = max(0, beforeItems - (afterImgCount + afterLyrics))
        let freedMiB = Double(beforeBytes > afterImgBytes ? (beforeBytes - afterImgBytes) : 0) / 1_048_576.0
        if freedMiB >= 0.05 {
            cacheNotice = String(format: "已释放 %d 项（约 %.1f MiB）", freedItems, freedMiB)
        } else {
            cacheNotice = "已释放 \(freedItems) 项可再生缓存"
        }
    }

    @MainActor
    private func collectReadOnlyFeatureStatuses() -> [FeatureStatusRow] {
        let hudEnabled = Defaults[.aiQuotaEnabled] && Defaults[.aiEdgeHudEnabled]
        let hudAgents = LiveActivityHub.shared.externalActivities.filter { $0.source == .aiAgent }.count
        let hudVisible = AiEdgeHudController.shared.state.isRailVisuallyActive
        let hudState: String = !hudEnabled ? "已关闭" : (hudVisible ? (hudAgents > 0 ? "运行中 · \(hudAgents) Agent" : "可见 · 待机") : "已隐藏/暂停")

        let musicPlaying = MusicManager.shared.isPlaying
        let musicState = musicPlaying ? "播放中" : "待机"

        let kvmEnabled = Defaults[.kvmEnabled]
        let kvmActive = KvmManager.shared.isActiveSession
        let kvmState = kvmActive ? "控制中" : (kvmEnabled ? "待机" : "已关闭")

        let clipEnabled = Defaults[.enableClipboardHistory]
        let clipState = clipEnabled ? "正常" : "已关闭"

        let dlRunning = DownloadCenter.shared.items.filter(\.running).count
        let dlState = dlRunning > 0 ? "进行中 · \(dlRunning) 项" : DownloadCenter.shared.status

        let transferRunning = QuickTransferManager.shared.isRunning
        let transferBusy = QuickTransferManager.shared.activeTransfer != nil
        let transferState = !transferRunning ? "未运行" : (transferBusy ? "传输中" : "等待接收")

        return [
            FeatureStatusRow(id: "hud", name: "AI 悬浮 HUD", stateLabel: hudState, isWorking: hudEnabled && hudVisible && hudAgents > 0, isEnabled: hudEnabled),
            FeatureStatusRow(id: "music", name: "音乐与频谱", stateLabel: musicState, isWorking: musicPlaying, isEnabled: true),
            FeatureStatusRow(id: "kvm", name: "跨机键鼠", stateLabel: kvmState, isWorking: kvmActive, isEnabled: kvmEnabled),
            FeatureStatusRow(id: "clip", name: "剪贴板监控", stateLabel: clipState, isWorking: false, isEnabled: clipEnabled),
            FeatureStatusRow(id: "dl", name: "下载中心", stateLabel: dlState, isWorking: dlRunning > 0, isEnabled: true),
            FeatureStatusRow(id: "transfer", name: "局域网快传", stateLabel: transferState, isWorking: transferBusy, isEnabled: transferRunning)
        ]
    }

    /// Redacted one-shot snapshot report (strictly excludes file paths, API keys, clipboard, transcripts).
    private func buildSnapshotReport() -> String {
        let ver = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "5.4.1"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        let procLine = snap.rows.map { r in
            let cpuStr = r.cpu.map { String(format: "%.2f%%", $0) } ?? "--"
            let memStr = String(format: "%.1fMiB", Double(r.bytes) / 1_048_576.0)
            return "\(r.name) \(cpuStr) / \(memStr)"
        }.joined(separator: " | ")
        let activeFeats = snap.features.filter { $0.isWorking || $0.isEnabled }.map { "\($0.name):\($0.stateLabel)" }.joined(separator: "、")
        let modLine = snap.diagnostics.moduleSummaries.prefix(5).map {
            "\($0.displayName) \($0.countLastMinute)/m 均\(formatMs($0.avgTotalMs)) 峰\(formatMs($0.maxTotalMs))"
        }.joined(separator: "；")
        return """
        灵屿 \(ver) (\(build)) · macOS 即时诊断快照
        CPU 合计: \(String(format: "%.2f%%", snap.totalCpu)) · 物理内存: \(String(format: "%.1f MiB", snap.totalMemoryMiB)) · 策略: \(snap.policyLabel)
        进程明细: \(procLine)
        后台活动: 动画 \(snap.diagnostics.activeDecorativeAnimationCount) 个 · 回调 \(String(format: "%.1f", snap.diagnostics.timerCallbacksPerSecond))/s · 缩略图 \(String(format: "%.1f MiB", Double(snap.imageCacheBytes) / 1_048_576.0)) (\(snap.imageCacheCount)) · 歌词 \(snap.lyricsCacheCount) 首
        活跃模块: \(activeFeats)
        模块统计: \(modLine.isEmpty ? "暂无数据" : modLine)
        """
    }

    /// Redacted multi-second sampling report (strictly excludes PII, paths, keys, clipboard, transcripts).
    private func buildSamplingReport(reason: String?) -> String {
        let ver = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "5.4.1"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        let avgCpu = sampleDuration > 0 ? sampleCpuArea / sampleDuration : 0
        let startMem = sampleStartMemoryMiB ?? snap.totalMemoryMiB
        let endMem = snap.totalMemoryMiB
        let suffix = reason.map { "（\($0)）" } ?? "（完整 120s）"

        let perProc = snap.rows.map { r -> String in
            let avg = sampleDuration > 0 ? (samplePerProcessCpuArea[r.name] ?? 0) / sampleDuration : 0
            let peak = samplePerProcessPeak[r.name] ?? 0
            return "\(r.name) 均\(String(format: "%.2f%%", avg)) 峰\(String(format: "%.2f%%", peak))"
        }.joined(separator: " | ")

        let activeFeats = snap.features.filter { $0.isWorking }.map { "\($0.name)(\($0.stateLabel))" }.joined(separator: "、")
        let modLine = snap.diagnostics.moduleSummaries.prefix(5).map {
            "\($0.displayName) \($0.countLastMinute)/m 均\(formatMs($0.avgTotalMs)) P95 \(formatMs($0.p95TotalMs))"
        }.joined(separator: "；")

        return """
        灵屿 \(ver) (\(build)) · macOS 性能采样报告 \(suffix)
        有效时长: \(Int(round(sampleDuration))) 秒 · 策略: \(snap.policyLabel)
        CPU 合计: 平均 \(String(format: "%.2f%%", avgCpu)) · 峰值 \(String(format: "%.2f%%", samplePeakCpu))
        物理内存: 起 \(String(format: "%.1f", startMem)) MiB → 终 \(String(format: "%.1f", endMem)) MiB · 峰 \(String(format: "%.1f", samplePeakMemoryMiB)) MiB
        进程明细: \(perProc)
        活跃活动: \(activeFeats.isEmpty ? "静置空闲" : activeFeats)
        后台与缓存: 动画 \(snap.diagnostics.activeDecorativeAnimationCount) · 回调 \(String(format: "%.1f", snap.diagnostics.timerCallbacksPerSecond))/s · 缩略图 \(String(format: "%.1f MiB", Double(snap.imageCacheBytes) / 1_048_576.0)) · 歌词 \(snap.lyricsCacheCount) 首
        模块统计: \(modLine.isEmpty ? "暂无数据" : modLine)
        """
    }

    @MainActor
    private func sampleLoop() async {
        var previous = [ProcessReading]()
        var last = ProcessInfo.processInfo.systemUptime
        var localTrend = [Double]()

        while !Task.isCancelled {
            let raw = await XPCHelperClient.shared.sampleLingYuProcesses()
            guard !Task.isCancelled, enabled else { return }

            let now = ProcessInfo.processInfo.systemUptime
            let dt = now - last
            var current = raw.flatMap { try? JSONDecoder().decode([ProcessReading].self, from: Data($0.utf8)) } ?? []
            if dt > 0 && dt < 6 {
                for i in current.indices {
                    if let old = previous.first(where: { $0.pid == current[i].pid }) {
                        current[i].cpu = max(0, current[i].seconds - old.seconds) * 100.0 / dt
                    }
                }
            }
            let sortedRows = current.sorted { $0.pid < $1.pid }
            let hasCpu = sortedRows.contains(where: { $0.cpu != nil })
            let totalCpu = sortedRows.reduce(0.0) { $0 + ($1.cpu ?? 0) }
            let totalMemMiB = Double(sortedRows.reduce(UInt64(0)) { $0 + $1.bytes }) / 1_048_576.0

            if hasCpu {
                localTrend = Array((localTrend + [totalCpu]).suffix(30))
                if let start = sampleStartedAt {
                    let period = max(0, now - max(last, start))
                    if period > 0 {
                        sampleCpuArea += totalCpu * period
                        sampleDuration += period
                        samplePeakCpu = max(samplePeakCpu, totalCpu)
                        if sampleStartMemoryMiB == nil { sampleStartMemoryMiB = totalMemMiB }
                        samplePeakMemoryMiB = max(samplePeakMemoryMiB, totalMemMiB)
                        for r in sortedRows {
                            let c = r.cpu ?? 0
                            samplePerProcessCpuArea[r.name, default: 0] += c * period
                            samplePerProcessPeak[r.name] = max(samplePerProcessPeak[r.name] ?? 0, c)
                        }
                    }
                }
            }

            // Build merged single UI update so SwiftUI diffs once per 2s tick
            let nextSnap = PerfPanelSnapshot(
                rows: sortedRows,
                trend: localTrend,
                diagnostics: RuntimeDiagnostics.shared.snapshot(),
                imageCacheCount: ScreenshotManager.shared.cachedItemCount + ScreenRecorderManager.shared.cachedItemCount,
                imageCacheBytes: ScreenshotManager.shared.estimatedCacheBytes + ScreenRecorderManager.shared.estimatedCacheBytes,
                lyricsCacheCount: MusicManager.shared.cachedItemCount,
                policyLabel: SystemDisplayVisibilityMonitor.shared.activePolicyLabel,
                features: collectReadOnlyFeatureStatuses(),
                statusText: sortedRows.isEmpty ? "暂无可用进程数据" : "每 2 秒刷新 · 物理内存足迹"
            )
            snap = nextSnap

            if sampleStartedAt != nil && sampleDuration >= 120 {
                finishSampling(reason: nil)
            }

            previous = current
            last = now
            try? await Task.sleep(for: .seconds(2))
        }
    }
}
