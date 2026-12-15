import SwiftUI
import AppKit
import Defaults

private struct ProcessReading: Decodable, Identifiable {
    let name: String
    let pid: Int32
    let seconds: Double
    let bytes: UInt64
    var id: Int32 { pid }
    var cpu: Double?
}

struct PerformancePanel: View {
    @Environment(\.scenePhase) private var phase
    @State private var awake = true
    @State private var unlocked = true
    @State private var visible = false
    @State private var rows = [ProcessReading]()
    @State private var trend = [Double]()
    @State private var started: Double?
    @State private var duration = 0.0
    @State private var cpuTime = 0.0
    @State private var report = ""
    @State private var cacheCount = 0
    @State private var status = "正在读取进程…"
    private var enabled: Bool { awake && unlocked && visible && phase != .background }
    private var total: Double { rows.reduce(0) { $0 + ($1.cpu ?? 0) } }
    private var memory: Double { Double(rows.reduce(UInt64(0)) { $0 + $1.bytes }) / 1048576 }
    var body: some View {
        Form {
            Section("灵屿进程 · 单核 100%") {
                Text(status).font(.caption).foregroundStyle(.secondary)
                ForEach(rows) { row in
                    HStack {
                        Text(row.name)
                        Spacer()
                        Text(row.cpu.map { String(format: "%.2f%%", $0) } ?? "采样中")
                        Text(String(format: "%.1f MiB", Double(row.bytes)/1048576)).frame(width: 110, alignment: .trailing)
                    }.monospacedDigit()
                }
                if !trend.isEmpty {
                    Text(String(format: "合计 %.2f%%   ·   %.1f MiB   ·   近一分钟 CPU", total, memory))
                    Canvas { ctx, size in
                        let scale = max(1, trend.max() ?? 1)
                        let w = size.width / 30
                        for (i, value) in trend.enumerated() {
                            let h = size.height * CGFloat(value / scale)
                            ctx.fill(Path(CGRect(x: CGFloat(i)*w, y: size.height-h, width: w*0.8, height: h)), with: .color(.cyan))
                        }
                    }.frame(height: 38)
                }
                HStack {
                    Button(started == nil ? "开始 120 秒采样" : "停止采样（\(Int(duration)) 秒）") {
                        if started != nil { started = nil } else {
                            report = ""; duration = 0; cpuTime = 0
                            started = ProcessInfo.processInfo.systemUptime
                        }
                    }.disabled(rows.isEmpty && started == nil)
                    if !report.isEmpty {
                        Button("复制报告") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(report, forType: .string)
                        }
                    }
                }
                if !report.isEmpty { Text(report).textSelection(.enabled) }
            }
            Section("服务与缓存") {
                LabeledContent("下载中心", value: DownloadCenter.shared.status)
                LabeledContent("局域网快传", value: QuickTransferManager.shared.isRunning ? (QuickTransferManager.shared.activeTransfer == nil ? "等待接收" : "传输中") : "未运行")
                LabeledContent("跨机键鼠", value: KvmManager.shared.isActiveSession ? "控制中" : (Defaults[.kvmEnabled] ? "已启用" : "已关闭"))
                LabeledContent("Agent 监控", value: Defaults[.codingAgentMonitorEnabled] ? "已启用" : "已关闭")
                Button("释放缩略图与歌词缓存（\(cacheCount) 项）") {
                    MusicManager.shared.purgeDerivedCache()
                    ScreenshotManager.shared.purgeDerivedCache()
                    ScreenRecorderManager.shared.purgeDerivedCache()
                    cacheCount = 0
                }.disabled(cacheCount == 0)
                Text("只统计可读取的灵屿进程。离开页面或锁屏后停止采样。缓存清理保留原件和历史记录。").font(.caption)
            }
        }
        .formStyle(.grouped)
        .onAppear { visible = SettingsWindowController.shared.window?.isVisible == true }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification, object: SettingsWindowController.shared.window)) { _ in visible = true }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didDeminiaturizeNotification, object: SettingsWindowController.shared.window)) { _ in visible = true }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didMiniaturizeNotification, object: SettingsWindowController.shared.window)) { _ in visible = false }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification, object: SettingsWindowController.shared.window)) { _ in visible = false }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidSleepNotification)) { _ in awake = false }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidWakeNotification)) { _ in awake = true }
        .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("com.apple.screenIsLocked"))) { _ in unlocked = false }
        .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("com.apple.screenIsUnlocked"))) { _ in unlocked = true }
        .onDisappear { started = nil; visible = false }
        .task(id: enabled) { if enabled { await sample() } else { started = nil } }
    }

    @MainActor private func sample() async {
        var previous = [ProcessReading]()
        var last = ProcessInfo.processInfo.systemUptime
        trend.removeAll()
        while !Task.isCancelled {
            let raw = await XPCHelperClient.shared.sampleLingYuProcesses()
            guard !Task.isCancelled, enabled else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let dt = now-last
            var current = raw.flatMap { try? JSONDecoder().decode([ProcessReading].self, from: Data($0.utf8)) } ?? []
            if dt > 0 && dt < 6 {
                for i in current.indices {
                    if let old = previous.first(where: { $0.pid == current[i].pid }) {
                        current[i].cpu = max(0, current[i].seconds - old.seconds) * 100 / dt
                    }
                }
            }
            rows = current.sorted { $0.pid < $1.pid }
            status = rows.isEmpty ? "暂无可用进程数据" : "每 2 秒刷新 · 内存为物理足迹"
            if rows.contains(where: { $0.cpu != nil }) {
                trend = Array((trend + [total]).suffix(30))
                if let start = started {
                    let period = max(0, now - max(last,start))
                    cpuTime += total * period
                    duration += period
                    if duration >= 120 {
                        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
                        report = "灵屿 \(version) · macOS · " + String(format: "%.0f 秒 · 平均 CPU %.2f%% · 期末 %.1f MiB",duration,cpuTime/duration,memory) + " · " + rows.map(\.name).joined(separator:"、")
                        started = nil
                    }
                }
            }
            previous = current
            last = now
            cacheCount = MusicManager.shared.cachedItemCount + ScreenshotManager.shared.cachedItemCount + ScreenRecorderManager.shared.cachedItemCount
            try? await Task.sleep(for: .seconds(2))
        }
    }
}
