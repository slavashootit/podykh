// The one macOS service the root helper may end on its own. Nothing else, ever.
import Darwin
import Foundation

/// PerfPowerServicesSignpostReader is an on-demand Apple helper that tallies the system log for energy
/// statistics. It sometimes loops and swells (19 GB on 2026-12-07). macOS starts a fresh one when it needs it,
/// so ending a swollen one loses only some statistics. Matched by name AND the SIP-protected /System/ folder.
struct HogGuard {
    var name = "PerfPowerServicesSignpostReader"
    var prefix = "/System/"
    var limit: UInt64 = 2 << 30       // bytes of footprint
    var hold = 30.0                   // seconds it has to stay above the limit
    private var over: [pid_t: Double] = [:]
    private var asked: Set<pid_t> = []

    /// Call now and then. Returns the footprint of a process it has just asked to quit.
    mutating func check(now: Double) -> UInt64? {
        let found = Set(Self.pids(name: name, prefix: prefix))
        over = over.filter { found.contains($0.key) }
        asked.formIntersection(found)
        var ended: UInt64?
        for pid in found {
            guard let bytes = Self.footprint(pid), bytes > limit else { over[pid] = nil; asked.remove(pid); continue }
            let since = over[pid] ?? now
            over[pid] = since
            guard now - since >= hold else { continue }
            // politely first; one that ignores it is forced on the next check
            let again = asked.contains(pid)
            if kill(pid, again ? SIGKILL : SIGTERM) == 0, !again { ended = bytes; asked.insert(pid) }
        }
        return ended
    }

    static func pids(name: String, prefix: String) -> [pid_t] {
        var all = [pid_t](repeating: 0, count: 8192)
        let n = proc_listallpids(&all, Int32(all.count * MemoryLayout<pid_t>.size))
        guard n > 0 else { return [] }
        var buf = [CChar](repeating: 0, count: 4096)
        return all.prefix(Int(n)).filter { pid in
            guard pid > 1, proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return false }
            let path = String(cString: buf)
            return path.hasPrefix(prefix) && (path as NSString).lastPathComponent == name
        }
    }

    /// Memory as Activity Monitor counts it, compressed and swapped pages included.
    static func footprint(_ pid: pid_t) -> UInt64? {
        var info = rusage_info_v4()
        let r = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return r == 0 ? info.ri_phys_footprint : nil
    }
}
