import Foundation
import Darwin
import CoreServices
import ApplicationServices
import IOKit
import CoreGraphics
import SQLite3

extension BoringNotchXPCHelper {
    // MARK: - Phase 5: Anomaly-Aware Network & High-Load Rescue (Unsandboxed)

    static let criticalSystemProcessBlacklist: Set<String> = [
        "kernel_task", "launchd", "windowserver", "loginwindow", "finder", "dock",
        "systemuiserver", "controlcenter", "coreservicesuiagent", "mds", "mds_stores",
        "spotlight", "cfprefsd", "distnoted", "syslogd", "configd", "powerd",
        "lingyu", "boringnotchxpchelper", "lingyuwidgetextension"
    ]

    @objc func sampleLingYuProcesses(with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .utility).async { reply(ProcessFootprint.snapshot()) }
    }

    @objc func sampleSystemAnomalyMetrics(includeProcesses: Bool, with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            let (rxBytes, txBytes) = ProcessFootprint.networkTotals() ?? (0, 0)

            // 2. Host normalized CPU tick counters (host_statistics)
            var cpuActive: UInt64 = 0
            var cpuTotal: UInt64 = 0
            var cpuInfo = host_cpu_load_info()
            var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)
            let krCpu = withUnsafeMutablePointer(to: &cpuInfo) { ptr in
                ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                    host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, intPtr, &count)
                }
            }
            if krCpu == KERN_SUCCESS {
                let user = UInt64(cpuInfo.cpu_ticks.0)
                let sys = UInt64(cpuInfo.cpu_ticks.1)
                let idle = UInt64(cpuInfo.cpu_ticks.2)
                let nice = UInt64(cpuInfo.cpu_ticks.3)
                cpuActive = user &+ sys &+ nice
                cpuTotal = cpuActive &+ idle
            }

            // 3. System memory utilization via host_statistics64
            var memPercent: Double = 0
            var vmStats = vm_statistics64()
            var vmCount = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
            let krVm = withUnsafeMutablePointer(to: &vmStats) { ptr in
                ptr.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) { intPtr in
                    host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &vmCount)
                }
            }
            let totalMem = ProcessInfo.processInfo.physicalMemory
            if krVm == KERN_SUCCESS && totalMem > 0 {
                let pageSize = UInt64(vm_kernel_page_size)
                let used = (UInt64(vmStats.active_count) &+ UInt64(vmStats.wire_count) &+ UInt64(vmStats.compressor_page_count)) &* pageSize
                memPercent = min(100.0, max(0.0, (Double(used) / Double(totalMem)) * 100.0))
            }

            // 4. Lightweight top user process scan (only when memory >= 85% or caller requests; cheap ps)
            var topPid: Int32 = 0
            var topName = ""
            var topCpuRaw: Double = 0
            var topMemPct: Double = 0

            if includeProcesses,
               let psOut = self.runHelperSubprocess(executablePath: "/bin/ps", arguments: ["-axo", "pid=,uid=,pcpu=,pmem=,comm="], timeout: 1.5) {
                let myPid = ProcessInfo.processInfo.processIdentifier
                for rawLine in psOut.components(separatedBy: .newlines) {
                    let parts = rawLine.trimmingCharacters(in: .whitespaces).split(maxSplits: 4, omittingEmptySubsequences: true, whereSeparator: { $0.isWhitespace })
                    guard parts.count == 5,
                          let pid = Int32(parts[0]),
                          let uid = UInt32(parts[1]),
                          let pcpu = Double(parts[2]),
                          let pmem = Double(parts[3]),
                          pid > 1, pid != myPid, uid > 0
                    else { continue }

                    let commPath = String(parts[4]).trimmingCharacters(in: .whitespaces)
                    let baseName = URL(fileURLWithPath: commPath).lastPathComponent
                    if Self.criticalSystemProcessBlacklist.contains(baseName.lowercased()) { continue }

                    let score = (memPercent >= 88.0) ? (pmem * 3.0 + pcpu * 0.2) : pcpu
                    let bestScore = (memPercent >= 88.0) ? (topMemPct * 3.0 + topCpuRaw * 0.2) : topCpuRaw
                    if score > bestScore {
                        topPid = pid
                        topName = baseName
                        topCpuRaw = pcpu
                        topMemPct = pmem
                    }
                }
            }

            let payload: [String: Any] = [
                "rxBytes": rxBytes,
                "txBytes": txBytes,
                "cpuActive": cpuActive,
                "cpuTotal": cpuTotal,
                "memPercent": memPercent,
                "cpuCores": max(1, ProcessInfo.processInfo.processorCount),
                "topPid": topPid,
                "topName": topName,
                "topCpuRaw": topCpuRaw,
                "topMemPct": topMemPct
            ]
            if let data = try? JSONSerialization.data(withJSONObject: payload),
               let json = String(data: data, encoding: .utf8) {
                reply(json)
            } else {
                reply(nil)
            }
        }
    }

    @objc func terminateUserProcess(_ pid: Int32, expectedName: String, with reply: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let myPid = ProcessInfo.processInfo.processIdentifier
            let parentPid = getppid()
            guard pid > 1, pid != myPid, pid != parentPid else {
                reply(false)
                return
            }
            let lowerExpected = expectedName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !lowerExpected.isEmpty, !Self.criticalSystemProcessBlacklist.contains(lowerExpected) else {
                reply(false)
                return
            }

            // Verify UID > 0 and process name matches expectedName (prevent PID reuse races or root kills)
            guard let psOut = self.runHelperSubprocess(executablePath: "/bin/ps", arguments: ["-p", "\(pid)", "-o", "uid=,comm="], timeout: 1.5) else {
                reply(false)
                return
            }
            let line = psOut.trimmingCharacters(in: .whitespacesAndNewlines)
            let parts = line.split(maxSplits: 1, omittingEmptySubsequences: true, whereSeparator: { $0.isWhitespace })
            guard parts.count == 2,
                  let uid = UInt32(parts[0]),
                  uid > 0
            else {
                reply(false)
                return
            }
            let actualName = URL(fileURLWithPath: String(parts[1]).trimmingCharacters(in: .whitespaces)).lastPathComponent.lowercased()
            guard actualName == lowerExpected, !Self.criticalSystemProcessBlacklist.contains(actualName) else {
                reply(false)
                return
            }

            let rc = Darwin.kill(pid, SIGTERM)
            reply(rc == 0)
        }
    }

    // MARK: - NetEase Cloud Music Exact Local SongId Resolver (Unsandboxed Read-Only SQLite)

    @objc func resolveNetEaseSongId(_ title: String, duration: Double, with reply: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let candidatePaths = [
                "\(home)/Library/Application Support/com.netease.163music/Documents/storage/sqlite_storage.sqlite3",
                "\(home)/Library/Containers/com.netease.163music/Data/Documents/storage/sqlite_storage.sqlite3"
            ]

            let existing = candidatePaths.compactMap { path -> (String, Date)? in
                guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                      let mtime = attrs[.modificationDate] as? Date else { return nil }
                return (path, mtime)
            }
            guard let newestPath = existing.max(by: { $0.1 < $1.1 })?.0 else {
                reply(nil)
                return
            }

            var db: OpaquePointer?
            guard sqlite3_open_v2(newestPath, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
                  let db else {
                if let db { sqlite3_close(db) }
                reply(nil)
                return
            }
            defer { sqlite3_close(db) }

            var stmt: OpaquePointer?
            let sql = "SELECT id, jsonStr FROM historyTracks ORDER BY playtime DESC LIMIT 6;"
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                reply(nil)
                return
            }
            defer { sqlite3_finalize(stmt) }

            struct Row {
                let id: String
                let name: String
                let durationSec: Double
            }

            var rows: [Row] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let idCStr = sqlite3_column_text(stmt, 0) else { continue }
                let id = String(cString: idCStr).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !id.isEmpty else { continue }

                var name = ""
                var durSec: Double = 0
                if let jsonCStr = sqlite3_column_text(stmt, 1) {
                    let jsonStr = String(cString: jsonCStr)
                    if let data = jsonStr.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        name = (obj["name"] as? String) ?? ""
                        if let dMs = obj["duration"] as? Double {
                            durSec = dMs / 1000.0
                        } else if let dMsInt = obj["duration"] as? Int {
                            durSec = Double(dMsInt) / 1000.0
                        }
                    }
                }
                rows.append(Row(id: id, name: name, durationSec: durSec))
            }

            func cleanKey(_ s: String) -> String {
                s.lowercased()
                    .replacingOccurrences(of: "\\([^)]*\\)", with: "", options: .regularExpression)
                    .replacingOccurrences(of: "（[^）]*）", with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }

            // 1. Exact raw name match + duration agreement (handles invisible Unicode titles like U+2062!)
            for row in rows {
                if row.name == title && (duration <= 10 || row.durationSec <= 10 || abs(row.durationSec - duration) <= 4.0) {
                    reply(row.id)
                    return
                }
            }
            // 2. Normalized title match + duration agreement
            let normTarget = cleanKey(title)
            if !normTarget.isEmpty {
                for row in rows {
                    let normCand = cleanKey(row.name)
                    if !normCand.isEmpty && (normCand == normTarget || normCand.contains(normTarget) || normTarget.contains(normCand)) {
                        if duration <= 10 || row.durationSec <= 10 || abs(row.durationSec - duration) <= 5.0 {
                            reply(row.id)
                            return
                        }
                    }
                }
            }
            // 3. Most recently played row with tight duration match (within 2.5s)
            if let top = rows.first, duration > 10, top.durationSec > 10, abs(top.durationSec - duration) <= 2.5 {
                reply(top.id)
                return
            }
            reply(nil)
        }
    }

    // MARK: - Targeted Background Media App Menu-Bar Control (AXUIElement by PID)

    /// Triggers a playback command directly on a specific app PID's macOS menu bar
    /// (e.g. NetEase Cloud Music's "控制 -> 暂停/播放/下一个/上一个/随机播放/循环播放")
    /// without stealing focus or sending MediaRemote commands to macOS's system active client (e.g. Douyin).
    func triggerMediaMenuCommand(_ ownerPID: Int32, action: String, with reply: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            guard ownerPID > 0, AXIsProcessTrusted() else {
                reply(false)
                return
            }

            let appElem = AXUIElementCreateApplication(ownerPID)
            var menuBarRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(appElem, kAXMenuBarAttribute as CFString, &menuBarRef) == .success,
                  let menuBarRef,
                  CFGetTypeID(menuBarRef) == AXUIElementGetTypeID() else {
                reply(false)
                return
            }
            let menuBar = unsafeBitCast(menuBarRef, to: AXUIElement.self)

            var topItemsRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(menuBar, kAXChildrenAttribute as CFString, &topItemsRef) == .success,
                  let topItems = topItemsRef as? [AXUIElement], !topItems.isEmpty else {
                reply(false)
                return
            }

            func titleOf(_ el: AXUIElement) -> String {
                var val: CFTypeRef?
                guard AXUIElementCopyAttributeValue(el, kAXTitleAttribute as CFString, &val) == .success,
                      let s = val as? String else { return "" }
                return s.trimmingCharacters(in: .whitespacesAndNewlines)
            }

            func isEnabled(_ el: AXUIElement) -> Bool {
                var val: CFTypeRef?
                guard AXUIElementCopyAttributeValue(el, kAXEnabledAttribute as CFString, &val) == .success,
                      let b = val as? Bool else { return true }
                return b
            }

            // Priority menus first ("控制", "播放", "Controls", "Playback"), then remaining non-system menus
            let priorityMenuTokens = ["控制", "播放", "control", "playback", "music", "音乐"]
            let excludedMenuTokens = ["apple", "编辑", "edit", "窗口", "window", "帮助", "help", "文件", "file", "显示", "view"]

            var orderedTopItems: [AXUIElement] = []
            var secondaryTopItems: [AXUIElement] = []
            for item in topItems {
                let t = titleOf(item).lowercased()
                if t.isEmpty || excludedMenuTokens.contains(where: { t == $0 }) { continue }
                if priorityMenuTokens.contains(where: { t.contains($0) }) {
                    orderedTopItems.append(item)
                } else {
                    secondaryTopItems.append(item)
                }
            }
            orderedTopItems.append(contentsOf: secondaryTopItems)

            let exactCandidates: [String]
            let prefixCandidates: [String]
            switch action {
            case "play":
                exactCandidates = ["播放", "继续播放", "播放/暂停", "play", "resume", "play/pause", "play / pause"]
                prefixCandidates = ["播放", "play"]
            case "pause":
                exactCandidates = ["暂停", "暂停播放", "播放/暂停", "pause", "play/pause", "play / pause"]
                prefixCandidates = ["暂停", "pause"]
            case "togglePlay":
                exactCandidates = ["暂停", "播放", "播放/暂停", "暂停/播放", "pause", "play", "play/pause", "play / pause"]
                prefixCandidates = ["暂停", "播放", "pause", "play"]
            case "next":
                exactCandidates = ["下一个", "下一首", "下一曲", "切歌", "next", "next track", "next song"]
                prefixCandidates = ["下一个", "下一首", "下一曲", "next track", "next song"]
            case "previous":
                exactCandidates = ["上一个", "上一首", "上一曲", "previous", "previous track", "previous song"]
                prefixCandidates = ["上一个", "上一首", "上一曲", "previous track", "previous song"]
            case "shuffle":
                exactCandidates = ["随机播放", "开启随机播放", "关闭随机播放", "shuffle", "toggle shuffle"]
                prefixCandidates = ["随机播放", "shuffle"]
            case "repeat":
                exactCandidates = ["循环播放", "列表循环", "单曲循环", "repeat", "toggle repeat"]
                prefixCandidates = ["循环播放", "repeat"]
            default:
                reply(false)
                return
            }

            func findMatchingItem(in topBarItem: AXUIElement) -> AXUIElement? {
                var childrenRef: CFTypeRef?
                guard AXUIElementCopyAttributeValue(topBarItem, kAXChildrenAttribute as CFString, &childrenRef) == .success,
                      let subMenus = childrenRef as? [AXUIElement], let menu = subMenus.first else {
                    return nil
                }
                var menuItemsRef: CFTypeRef?
                guard AXUIElementCopyAttributeValue(menu, kAXChildrenAttribute as CFString, &menuItemsRef) == .success,
                      let menuItems = menuItemsRef as? [AXUIElement] else {
                    return nil
                }

                // Pass 1: exact title match
                for mi in menuItems {
                    let raw = titleOf(mi).lowercased()
                    guard !raw.isEmpty, isEnabled(mi) else { continue }
                    if exactCandidates.contains(raw) {
                        return mi
                    }
                }
                // Pass 2: prefix match (excluding unrelated items like "播放列表", "播放历史", "播放队列")
                let blockedWords = ["列表", "历史", "队列", "歌词", "窗口", "模式", "设置", "音量", "playlist", "history", "queue", "lyrics", "volume"]
                for mi in menuItems {
                    let raw = titleOf(mi).lowercased()
                    guard !raw.isEmpty, isEnabled(mi) else { continue }
                    if blockedWords.contains(where: { raw.contains($0) }) { continue }
                    if prefixCandidates.contains(where: { raw.hasPrefix($0) }) {
                        return mi
                    }
                }
                return nil
            }

            for topItem in orderedTopItems {
                if let targetItem = findMatchingItem(in: topItem) {
                    let err = AXUIElementPerformAction(targetItem, kAXPressAction as CFString)
                    if err == .success {
                        reply(true)
                        return
                    }
                }
            }

            reply(false)
        }
    }
}
