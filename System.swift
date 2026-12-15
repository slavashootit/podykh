// System info for the panel: GPU temperature, memory use, and which apps hold the memory.
// Read by the app itself (no root needed), only while the panel is open.
import AppKit
import Darwin

// MARK: - GPU temperature

/// Mean of the SMC GPU keys (Tg*), smoothed. Apple Silicon has no labelled GPU sensor in HID;
/// the Tg keys are what Stats / Vorssaint show, and unlike the Tp hotspots they stay sane.
final class GPUTemp {
    private let smc = SMC()
    private lazy var keys: [SMC.Key] = smc?.keys(where: { $0.hasPrefix("Tg") }) ?? []
    private var filter = SensorFilter()
    private var smoothed: Double?

    func read() -> Double? {
        guard let smc else { return nil }
        let now = Date().timeIntervalSince1970
        filter.feed(keys.map { ($0.name, smc.double($0)) }, now: now)
        let v = filter.fresh(now: now)
        guard !v.isEmpty else { return smoothed }
        let mean = v.reduce(0, +) / Double(v.count)
        smoothed = smoothed.map { $0 + 0.3 * (mean - $0) } ?? mean
        return smoothed
    }
}

// MARK: - Memory

struct MemoryInfo {
    var used: Double        // bytes: app memory + wired + compressed (as Activity Monitor counts it)
    var total: Double
    var pressure: Int       // 1 normal, 2 warning, 4 critical
    var app: Double         // the three parts of `used`
    var wired: Double
    var compressed: Double
    var swap: Double        // on disk, not part of `used`
}

struct AppMemory: Identifiable {
    var id: String { name }
    var name: String
    var bytes: Double
    var appPath: String?    // for the icon
    var system = false      // macOS process (another user's), gear icon
    var peak = 0.0          // the biggest single process of the row
}

struct AppList {
    var top: [AppMemory] = []
    var rest: Double = 0    // everything below the top, summed
}

/// One running process, named the way a person would recognise it.
struct ProcRow: Identifiable {
    var id: pid_t { pid }
    var pid: pid_t
    var started: UInt64     // with the pid it names exactly this process (pids get reused)
    var name: String        // the row of the short list it belongs to
    var detail: String      // which part of that app it is
    var bytes: Double
    var appPath: String?
    var system: Bool
    var canEnd: Bool
}

enum Memory {
    static func info() -> MemoryInfo? {
        var s = vm_statistics64()
        var n = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &s) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &n) }
        }
        guard kr == KERN_SUCCESS else { return nil }
        let page = Double(vm_kernel_page_size)
        let app = Double(s.internal_page_count) - Double(s.purgeable_count)
        let used = (app + Double(s.wire_count) + Double(s.compressor_page_count)) * page
        var swap = xsw_usage(); var wsz = MemoryLayout<xsw_usage>.size
        sysctlbyname("vm.swapusage", &swap, &wsz, nil, 0)
        var total: UInt64 = 0; var sz = MemoryLayout<UInt64>.size
        sysctlbyname("hw.memsize", &total, &sz, nil, 0)
        var level: Int32 = 1; var lsz = MemoryLayout<Int32>.size
        sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &lsz, nil, 0)
        return MemoryInfo(used: used, total: Double(total), pressure: Int(level), app: app * page,
                          wired: Double(s.wire_count) * page, compressed: Double(s.compressor_page_count) * page,
                          swap: Double(swap.xsu_used))
    }

    /// Memory per app (phys_footprint, the "Memory" column of Activity Monitor).
    /// Helpers count under the app they live in; scripts under the app whose script they run;
    /// anything started by a Claude Code session (MCP servers, tools) under «Claude Code (чати)».
    /// macOS processes refuse proc_pid_rusage, so their numbers come from `top` (slow-ish: call off the main thread).
    static func processes() -> [ProcRow] {
        let n = proc_listallpids(nil, 0)
        guard n > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(n) + 64)
        let got = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        var buf = [CChar](repeating: 0, count: 4096)
        var paths: [pid_t: String] = [:], parents: [pid_t: pid_t] = [:], sizes: [pid_t: Double] = [:]
        var starts: [pid_t: UInt64] = [:], mine = Set<pid_t>()
        var denied: [pid_t] = []
        for pid in pids.prefix(Int(max(0, got))) where pid > 0 {
            var bsd = proc_bsdinfo()
            if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, Int32(MemoryLayout<proc_bsdinfo>.size)) > 0 {
                parents[pid] = pid_t(bsd.pbi_ppid)
                starts[pid] = startStamp(bsd)
                if bsd.pbi_uid == getuid() { mine.insert(pid) }
            }
            if proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 { paths[pid] = String(cString: buf) }
            var ri = rusage_info_v4()
            let r = withUnsafeMutablePointer(to: &ri) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
            }
            if r == 0, ri.ri_phys_footprint > 0 { sizes[pid] = Double(ri.ri_phys_footprint) }
            else if r != 0 { denied.append(pid) }
        }
        let fromTop = topFootprints()
        var system = Set<pid_t>()
        for pid in denied { if let b = fromTop[pid] { sizes[pid] = b; system.insert(pid) } }
        func isClaudeCode(_ p: String) -> Bool { p.contains("/Claude/claude-code") }   // also claude-code-fixed
        var rows: [ProcRow] = []
        for (pid, bytes) in sizes {
            guard let path = paths[pid] else { continue }
            var name = (path as NSString).lastPathComponent
            let process = name
            var app: String?
            var where_ = path
            let interpreter = name == "Python" || name.hasPrefix("python") || name == "node" || name == "uv"
            if interpreter, let a = args(pid).first(where: { $0.contains(".app/") && !$0.contains("/Python.app/") && $0 != path }) { where_ = a }
            var fromClaude = isClaudeCode(where_)
            if !fromClaude && (!where_.contains(".app/") || where_.contains("/Python.app/") || name == "ResolvePython") {   // bare tool: who started it?
                var p = parents[pid] ?? 0, hops = 0
                while p > 1, hops < 8 { if let pp = paths[p], isClaudeCode(pp) { fromClaude = true; break }; p = parents[p] ?? 0; hops += 1 }
            }
            // outermost bundle: helpers go to their app
            if !where_.contains("/Python.app/"), let range = where_.range(of: ".app/") { app = String(where_[..<range.lowerBound]) + ".app" }
            let bundle = app.map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension }
            let apple = ["/System/Library/", "/System/Cryptexes/", "/usr/libexec/", "/usr/sbin/", "/sbin/", "/Library/Apple/"]
                .contains { where_.hasPrefix($0) }
            var mac = false

            // A name a person recognises — an app, or what the Mac is busy with. Never a raw service name.
            if fromClaude {
                name = "Claude Code (чати)"; app = nil
            } else if let known = knownNames[name] {
                mac = apple; name = known
            } else if name.hasPrefix("com.apple.WebKit") {
                name = "Вебсторінки"; app = nil
            } else if where_.contains("io.tailscale") {
                name = "Tailscale"
            } else if apple && bundle != "Finder" {
                name = otherMac; app = nil; mac = true
            } else if let bundle {
                name = bundle
            } else if interpreter && name != "node" {
                // a venv says whose script it is: …/voltech-media/.venv/bin/python
                let venv = args(pid).first { $0.contains("/.venv/") }
                    .map { (($0.components(separatedBy: "/.venv/")[0]) as NSString).lastPathComponent }
                name = venv.map { $0 == "voltech-media" ? "Медіабаза Вольтеха" : "Скрипт «\($0)»" } ?? "Скрипти Python"
            } else if system.contains(pid) {
                name = "Фонові служби програм"
            } else if name == "node" {
                name = "Скрипти Node"
            }
            // Parts of macOS are never offered for ending: only web pages and ordinary windowed apps are
            let canEnd = mine.contains(pid) && pid != getpid() && starts[pid] != nil
                && (!apple || process == "com.apple.WebKit.WebContent"
                    || (bundle != "Finder" && NSRunningApplication(processIdentifier: pid)?.activationPolicy == .regular))
            var detail = process
            if isClaudeCode(path) { detail = folder(pid).map { "чат у теці «\($0)»" } ?? "чат" }
            else if interpreter { detail = script(pid) ?? process }
            else if process == "com.apple.WebKit.WebContent" { detail = "відкрита сторінка" }
            else if path.hasSuffix(".app/Contents/MacOS/\(process)"), path.components(separatedBy: ".app/").count == 2 { detail = "сама програма" }
            else if process.hasSuffix("Helper (Renderer)") { detail = "вікно програми" }
            else if process.contains(" Helper") { detail = "допоміжна частина програми" }
            rows.append(ProcRow(pid: pid, started: starts[pid] ?? 0, name: name, detail: detail, bytes: bytes,
                                appPath: app, system: mac || system.contains(pid), canEnd: canEnd))
        }
        return rows.sorted { $0.bytes > $1.bytes }
    }

    private static func startStamp(_ b: proc_bsdinfo) -> UInt64 { b.pbi_start_tvsec * 1_000_000 + b.pbi_start_tvusec }

    /// Is it still the very process the row was made from?
    static func isAlive(_ row: ProcRow) -> Bool {
        var bsd = proc_bsdinfo()
        guard proc_pidinfo(row.pid, PROC_PIDTBSDINFO, 0, &bsd, Int32(MemoryLayout<proc_bsdinfo>.size)) > 0 else { return false }
        return startStamp(bsd) == row.started
    }

    /// Asks to quit the normal way (an app may offer to save); `force` ends it at once.
    static func end(_ row: ProcRow, force: Bool) {
        guard row.canEnd, isAlive(row) else { return }
        if force { kill(row.pid, SIGKILL); return }
        if let app = NSRunningApplication(processIdentifier: row.pid), app.activationPolicy != .prohibited, app.terminate() { return }
        kill(row.pid, SIGTERM)
    }

    /// Folder a process works in, by its last name.
    private static func folder(_ pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, Int32(MemoryLayout<proc_vnodepathinfo>.size)) > 0 else { return nil }
        let path = withUnsafeBytes(of: &info.pvi_cdir.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let name = (path as NSString).lastPathComponent
        return name.isEmpty || name == "/" ? nil : name
    }

    /// The script an interpreter runs, with its folder: «mcp/server.mjs».
    private static func script(_ pid: pid_t) -> String? {
        guard let a = args(pid).dropFirst(2).first(where: { !$0.hasPrefix("-") && $0.contains("/") }) else { return nil }
        return a.split(separator: "/").suffix(2).joined(separator: "/")
    }

    static func topApps(_ rows: [ProcRow], _ count: Int = 5) -> AppList {
        var groups: [String: AppMemory] = [:]
        for r in rows {
            groups[r.name, default: AppMemory(name: r.name, bytes: 0, appPath: r.appPath, system: r.system)].bytes += r.bytes
            groups[r.name]!.peak = max(groups[r.name]!.peak, r.bytes)
        }
        let sorted = groups.values.sorted { $0.bytes > $1.bytes }
        return AppList(top: Array(sorted.prefix(count)), rest: sorted.dropFirst(count).reduce(0) { $0 + $1.bytes })
    }

    static let otherMac = "Інші служби macOS"
    private static let energyLog = "macOS: журнал енергії"
    private static let spotlight = "macOS: пошук Spotlight"

    private static let knownNames: [String: String] = [
        "PerfPowerServicesSignpostReader": energyLog, "PerfPowerServices": energyLog,
        "WindowServer": "macOS: вікна й екран",
        "UVFSService": "macOS: зовнішні диски",
        "mds": spotlight, "mds_stores": spotlight, "mdworker": spotlight, "mdworker_shared": spotlight,
        "mdbulkimport": spotlight, "corespotlightd": spotlight,
        "photoanalysisd": "macOS: аналіз фото й відео", "mediaanalysisd": "macOS: аналіз фото й відео",
        "cloudd": "macOS: синхронізація iCloud", "bird": "macOS: синхронізація iCloud",
        "backupd": "Time Machine (копія)",
        "softwareupdated": "macOS: оновлення",
        "XprotectService": "macOS: перевірка на віруси",
        "LogiPluginService": "Logitech (мишка)", "logioptionsplus_agent": "Logitech (мишка)",
        "ffmpeg": "ffmpeg (обробка відео)",
    ]

    /// Is the row unusually big? «Інші служби macOS» is the sum of ~640 small services and is 3–4 GB
    /// on a healthy Mac, so for it only one swollen service counts (the energy log once held 19 GB).
    static func isHog(_ a: AppMemory, total: Double) -> Bool {
        a.name == otherMac ? a.peak > 1.5 * 1_073_741_824 : a.bytes > total / 6
    }

    /// What to do about a row that holds unusually much.
    static func hint(_ name: String) -> String? {
        switch name {
        case energyLog: return "Збій самої macOS, твої програми ні до чого. Допоможе перезавантаження."
        case spotlight: return "Індексує файли, мине саме."
        case otherMac: return "Одна зі служб роздулась. Допоможе перезавантаження."
        default: return nil
        }
    }

    /// Footprint of every process as `top` sees it (it is setuid root, we are not).
    private static func topFootprints() -> [pid_t: Double] {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/top")
        p.arguments = ["-l", "1", "-stats", "pid,mem"]
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return [:] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        var out: [pid_t: Double] = [:]
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let f = line.split(separator: " ")
            guard f.count == 2, let pid = pid_t(f[0].prefix { $0.isNumber }) else { continue }
            let v = f[1].trimmingCharacters(in: CharacterSet(charactersIn: "+-"))
            guard let unit = v.last, let k = ["B": 1.0, "K": 1024, "M": 1_048_576, "G": 1_073_741_824][String(unit)],
                  let num = Double(v.dropLast()) else { continue }
            out[pid] = num * k
        }
        return out
    }

    /// Command-line arguments of a process (own user only).
    static func args(_ pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0 else { return [] }
        let argc = Int(buf.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        // exec path, then argv — the environment that follows is not ours to read
        return buf[4..<size].split(separator: 0).prefix(1 + min(argc, 8)).map { String(decoding: $0, as: UTF8.self) }
    }

    static func format(_ bytes: Double) -> String {
        let gb = bytes / 1_073_741_824
        let s = gb >= 1 ? String(format: "%.1f ГБ", gb) : String(format: "%.0f МБ", bytes / 1_048_576)
        return s.replacingOccurrences(of: ".0 ", with: " ").replacingOccurrences(of: ".", with: ",")
    }
}

// MARK: - Memory watch

/// Warns when one row holds over half of the memory for two minutes. Once per episode
/// (until it falls under 40 %), and at most every 3 hours for the same name.
struct MemoryWatch {
    private var since: [String: Double] = [:]
    private var lastSent: [String: Double] = [:]
    private var warned: Set<String> = []

    mutating func check(_ top: [AppMemory], total: Double, now: Double) -> (title: String, body: String)? {
        warned.formIntersection(top.filter { $0.bytes > total * 0.4 }.map(\.name))
        let big = top.filter { $0.bytes > total / 2 }
        since = since.filter { entry in big.contains { $0.name == entry.key } }
        for a in big {
            let start = since[a.name] ?? now
            since[a.name] = start
            guard now - start >= 120, !warned.contains(a.name), now - (lastSent[a.name] ?? 0) >= 3 * 3600 else { continue }
            warned.insert(a.name); lastSent[a.name] = now
            return ("«\(a.name)» тримає \(Memory.format(a.bytes)) пам\u{2019}яті",
                    Memory.hint(a.name) ?? "Це понад половину пам\u{2019}яті Мака. Якщо це не рендер, закрий програму й відкрий знову.")
        }
        return nil
    }
}
