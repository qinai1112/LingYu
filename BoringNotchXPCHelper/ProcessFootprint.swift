import Foundation
import Darwin

// Only inspect the three executables belonging to the running copy of LingYu.
// LingYu 5.2.0: Caches discovered PIDs with start-time verification so routine 2s
// sampling avoids scanning all OS processes via proc_listallpids.
enum ProcessFootprint {
    private struct CachedProcess {
        let path: String
        let label: String
        let pid: pid_t
        let startSec: UInt64
        let startUsec: UInt64
    }

    private static let cacheLock = NSLock()
    private static var cachedByPath: [String: CachedProcess] = [:]
    private static var lastFullScanUptime: TimeInterval = 0

    private static func readStartTime(pid: pid_t) -> (UInt64, UInt64)? {
        var bsd = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let res = withUnsafeMutablePointer(to: &bsd) {
            proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, $0, size)
        }
        guard res == size else { return nil }
        return (bsd.pbi_start_tvsec, bsd.pbi_start_tvusec)
    }

    private static func readPath(pid: pid_t) -> String? {
        var pathBuf = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &pathBuf, 4096) > 0 else { return nil }
        return String(cString: pathBuf)
    }

    private static func readUsage(pid: pid_t, ticks: mach_timebase_info_data_t) -> (seconds: Double, bytes: UInt64)? {
        var r = rusage_info_v4()
        let ok = withUnsafeMutablePointer(to: &r) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        guard ok == 0 else { return nil }
        let seconds = Double(r.ri_user_time + r.ri_system_time) * Double(ticks.numer) / Double(ticks.denom) / 1e9
        return (seconds, r.ri_phys_footprint)
    }

    static func snapshot() -> String? {
        let contents = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        let paths = [
            "MacOS/LingYu": "主程序",
            "XPCServices/BoringNotchXPCHelper.xpc/Contents/MacOS/BoringNotchXPCHelper": "XPC 助手",
            "PlugIns/LingYuWidgetExtension.appex/Contents/MacOS/LingYuWidgetExtension": "桌面小组件"
        ]
        let known = Dictionary(uniqueKeysWithValues: paths.map {
            (contents.appendingPathComponent($0.key).resolvingSymlinksInPath().path, $0.value)
        })
        var ticks = mach_timebase_info_data_t()
        guard mach_timebase_info(&ticks) == 0, ticks.denom != 0 else { return nil }

        let nowUptime = ProcessInfo.processInfo.systemUptime
        cacheLock.lock()
        var activeCache = cachedByPath
        let sinceFullScan = nowUptime - lastFullScanUptime
        cacheLock.unlock()

        // 1. Validate cached PIDs directly (verify process still exists, same start time & path -> prevents PID reuse bugs)
        var verified: [String: CachedProcess] = [:]
        var anyCachedInvalidated = false
        for (targetPath, entry) in activeCache {
            guard known[targetPath] != nil else { continue }
            if let (sec, usec) = readStartTime(pid: entry.pid),
               sec == entry.startSec,
               usec == entry.startUsec,
               readPath(pid: entry.pid) == targetPath {
                verified[targetPath] = entry
            } else {
                anyCachedInvalidated = true
            }
        }

        // 2. Rescan all PIDs only when:
        //    - core processes (主程序 / XPC 助手) are missing,
        //    - any previously cached PID disappeared/restarted, OR
        //    - optional widget extension is missing and >= 30s elapsed since last scan.
        let missingCount = known.count - verified.count
        let missingCore = known.contains { path, label in
            label != "桌面小组件" && verified[path] == nil
        }
        let shouldRescan = verified.isEmpty || anyCachedInvalidated || missingCore || (missingCount > 0 && sinceFullScan >= 30.0)

        if shouldRescan {
            var pids = [pid_t](repeating: 0, count: max(32, Int(proc_listallpids(nil, 0)) + 64))
            let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
            if count > 0 {
                for pid in pids.prefix(Int(count)) where pid > 1 {
                    guard let p = readPath(pid: pid), let label = known[p], verified[p] == nil else { continue }
                    if let (sec, usec) = readStartTime(pid: pid) {
                        verified[p] = CachedProcess(path: p, label: label, pid: pid, startSec: sec, startUsec: usec)
                    }
                    if verified.count == known.count { break }
                }
            }
            activeCache = verified
            cacheLock.lock()
            cachedByPath = activeCache
            lastFullScanUptime = nowUptime
            cacheLock.unlock()
        } else if verified.count != activeCache.count {
            cacheLock.lock()
            cachedByPath = verified
            cacheLock.unlock()
        }

        // 3. Read rusage strictly from the verified target PIDs (O(3) syscalls)
        var rows = [[String: Any]]()
        for entry in verified.values {
            if let usage = readUsage(pid: entry.pid, ticks: ticks) {
                rows.append([
                    "name": entry.label,
                    "pid": entry.pid,
                    "seconds": usage.seconds,
                    "bytes": usage.bytes
                ])
            }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: rows) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // if_data on macOS wraps at 4 GiB. NET_RT_IFLIST2 exposes 64-bit link counters.
    static func networkTotals() -> (UInt64, UInt64)? {
        var mib = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var size = 0
        guard sysctl(&mib, 6, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var data = Data(count: size)
        guard data.withUnsafeMutableBytes({ sysctl(&mib, 6, $0.baseAddress, &size, nil, 0) }) == 0 else { return nil }
        var pos = 0, rx: UInt64 = 0, tx: UInt64 = 0
        return data.withUnsafeBytes { raw in
            while pos + 4 <= size {
                let length = Int(raw.loadUnaligned(fromByteOffset: pos, as: UInt16.self))
                guard length >= 4, pos + length <= size else { return nil }
                defer { pos += length }
                guard raw[pos + 3] == RTM_IFINFO2, length >= MemoryLayout<if_msghdr2>.size else { continue }
                let info = raw.loadUnaligned(fromByteOffset: pos, as: if_msghdr2.self)
                var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
                guard info.ifm_flags & IFF_UP != 0, if_indextoname(UInt32(info.ifm_index), &name) != nil else { continue }
                let iface = String(cString: name)
                if iface.hasPrefix("en") || iface.hasPrefix("pdp_ip") {
                    rx &+= info.ifm_data.ifi_ibytes
                    tx &+= info.ifm_data.ifi_obytes
                }
            }
            return (rx, tx)
        }
    }
}
