import Foundation
import Darwin

// Only inspect the three executables belonging to the running copy of LingYu.
enum ProcessFootprint {
    static func snapshot() -> String? {
        let contents = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        let paths = ["MacOS/LingYu": "主程序",
                     "XPCServices/BoringNotchXPCHelper.xpc/Contents/MacOS/BoringNotchXPCHelper": "XPC 助手",
                     "PlugIns/LingYuWidgetExtension.appex/Contents/MacOS/LingYuWidgetExtension": "桌面小组件"]
        let known = Dictionary(uniqueKeysWithValues: paths.map { (contents.appendingPathComponent($0.key).resolvingSymlinksInPath().path, $0.value) })
        var ticks = mach_timebase_info_data_t()
        guard mach_timebase_info(&ticks) == 0, ticks.denom != 0 else { return nil }
        var pids = [pid_t](repeating: 0, count: max(32, Int(proc_listallpids(nil, 0)) + 64))
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard count > 0 else { return nil }
        var path = [CChar](repeating: 0, count: 4096)
        var rows = [[String: Any]]()
        for pid in pids.prefix(Int(count)) where pid > 1 {
            guard proc_pidpath(pid, &path, 4096) > 0, let label = known[String(cString: path)] else { continue }
            var r = rusage_info_v4()
            let ok = withUnsafeMutablePointer(to: &r) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
            }
            guard ok == 0 else { continue }
            let seconds = Double(r.ri_user_time + r.ri_system_time) * Double(ticks.numer) / Double(ticks.denom) / 1e9
            rows.append(["name": label, "pid": pid, "seconds": seconds, "bytes": r.ri_phys_footprint])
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
