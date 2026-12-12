// Vitrets helper: runs as root (LaunchDaemon), owns the fan loop.
// Reads chip temperatures, filters and smooths them, follows a continuous curve
// with a soft (acceleration-limited) ramp, and hands the fans back to macOS on
// sleep, exit, sensor loss, a stale app heartbeat or any write failure.
//
// --dry-run --dir <path> [--seconds N]: read-only rehearsal as a normal user;
// computes the same commands but never writes to the SMC.
import Foundation
import IOKit
import IOKit.pwr_mgt

let tick = 0.5

struct Tuning {
    static let riseTau = 5.0          // s, temperature smoothing when heating
    static let fallTau = 30.0         // s, when cooling (slow → no hunting)
    static let holdBeforeLower = 10.0 // s the curve must stay lower before we slow down
    static let upRate = 120.0         // rpm/s, normal ramp up
    static let upRateHot = 600.0      // rpm/s, when close to the top of the curve
    static let downRate = 35.0        // rpm/s, ramp down
    static let accel = 60.0           // rpm/s², how fast the ramp itself may change
    static let knobFastFor = 15.0     // s after the knob moves: no hold, quick ramp both ways
    static let knobRate = 250.0
    static let accelHot = 600.0
    static let writeStep = 8.0        // rpm, smaller changes are not written
    static let fan1Ratio = 1.07       // keep the fans apart so they do not beat ("wow-wow")
    static let heartbeatTimeout = 30.0
    static let maxReclaims = 5        // take the fans back this many times per window before giving up
    static let reclaimWindow = 300.0
    static let sensorTimeout = 5.0
    static let emergencyHotspot = 120.0 // raw hotspot °C for 2 s → full speed at once
    static let engageAbove = 0.02     // share of the range; below it macOS keeps the fans (silent idle)
    static let idleHandBack = 90.0    // s at the bottom of the curve before macOS gets the fans back
}

final class Controller {
    struct Fan { let index: Int; let actual: SMC.Key; let target: SMC.Key; let mode: SMC.Key; let min: Double; let max: Double }

    let smc: SMC
    let dryRun: Bool
    let settingsPath: String
    let outDir: String
    var fans: [Fan] = []
    var ftst: SMC.Key?
    var tempKeys: [SMC.Key] = []
    var filter = SensorFilter()
    let die = DieSensors()
    var lastBias: Int?
    var knobUntil = 0.0
    var knobBoost = false            // the last knob move entered or left forced airflow

    var smoothed: Double?
    var lastTick = ProcessInfo.processInfo.systemUptime
    var cmd: Double?
    var vel = 0.0
    var lowerSince: Double?
    var lastWritten: Double = -1
    var lastWriteAt = 0.0
    var lastVerifyAt = 0.0
    var active = false
    var reclaims: [Double] = []      // when macOS took the fans away from us
    var errorUntil = 0.0
    var message = ""
    var sleeping = false
    var pausedUntil = 0.0
    var sensorsLostAt: Double?
    var hotTicks = 0
    var idleSince: Double?
    var logHandle: FileHandle?
    var lastLogAt = 0.0
    var hog = HogGuard()
    var hogClosedAt: Double?
    var hogBytes: Double?

    init(smc: SMC, dryRun: Bool, settingsPath: String, outDir: String) {
        self.smc = smc; self.dryRun = dryRun; self.settingsPath = settingsPath; self.outDir = outDir
        let count = smc.key("FNum").flatMap { smc.double($0) }.map(Int.init) ?? 0
        for i in 0..<min(count, 4) {
            guard let ac = smc.key("F\(i)Ac"), let tg = smc.key("F\(i)Tg"),
                  let md = smc.key("F\(i)Md") ?? smc.key("F\(i)md"), md.size == 1, tg.type == "flt ",
                  let mn = smc.key("F\(i)Mn").flatMap({ smc.double($0) }),
                  let mx = smc.key("F\(i)Mx").flatMap({ smc.double($0) }),
                  mn >= 0, mx > mn + 500, mx < 20000 else { continue }
            fans.append(Fan(index: i, actual: ac, target: tg, mode: md, min: mn, max: mx))
        }
        if let k = smc.key("Ftst"), k.size == 1 { ftst = k }
        tempKeys = smc.keys { SensorFilter.isChipKey($0) }.filter { $0.type == "flt " }
        openLog()
        log("start dryRun=\(dryRun) die=\(die.count) fans=\(fans.map { "\($0.index):\(Int($0.min))-\(Int($0.max))" }) sensors=\(tempKeys.count)")
    }

    // MARK: loop

    func step() {
        let now = ProcessInfo.processInfo.systemUptime
        let dt = max(0.05, min(5, now - lastTick)); lastTick = now

        filter.feed(tempKeys.map { ($0.name, smc.double($0)) }, now: now)
        let fresh = filter.fresh(now: now)
        let hotspot = SensorFilter.hotspot(fresh)
        let dieValues = die.read()
        let hot: Double? = dieValues.count >= 4 ? dieValues.reduce(0, +) / Double(dieValues.count)
                                                : fresh.isEmpty ? nil : fresh.reduce(0, +) / Double(fresh.count)
        let actuals = fans.map { smc.double($0.actual) ?? 0 }

        // Sensors gone → give the fans back.
        guard fresh.count >= 4 || dieValues.count >= 4, let hot else {
            if sensorsLostAt == nil { sensorsLostAt = now }
            if now - sensorsLostAt! > Tuning.sensorTimeout {
                release(reason: "датчики температури мовчать")
                publish(state: "error", hot: nil, curve: nil, actuals: actuals, sensors: fresh.count)
            }
            return
        }
        sensorsLostAt = nil

        if let s = smoothed {
            let tau = hot > s ? Tuning.riseTau : Tuning.fallTau
            smoothed = s + (hot - s) * (1 - exp(-dt / tau))
        } else { smoothed = hot }
        let t = smoothed!
        hotTicks = (hotspot ?? 0) >= Tuning.emergencyHotspot || (dieValues.max() ?? 0) >= 100 ? hotTicks + 1 : 0

        let settings = loadSettings()
        if let lb = lastBias, lb != settings.bias {
            knobUntil = now + Tuning.knobFastFor
            knobBoost = max(lb, settings.bias) > 2
        }
        lastBias = settings.bias
        let knob = now < knobUntil
        let heartbeatOK = dryRun || Date().timeIntervalSince1970 - settings.heartbeat < Tuning.heartbeatTimeout
        let want = (dryRun || settings.mode == "smooth") && heartbeatOK && !sleeping && now >= pausedUntil && now >= errorUntil

        guard want, let f0 = fans.first else {
            if active { release(reason: !heartbeatOK ? "програма не відповідає" : "режим «Система»") }
            cmd = nil; vel = 0; lowerSince = nil
            let state = sleeping ? "system" : (now < pausedUntil ? "waking" : (now < errorUntil ? "error" : "system"))
            publish(state: state, hot: hot, curve: nil, actuals: actuals, sensors: fresh.count)
            return
        }

        let points = Curve.validated(loadCurve()) ?? Curve.points
        let frac = Curve.fraction(t, bias: settings.bias, points: points)
        let curve = f0.min + frac * (f0.max - f0.min)
        let emergency = hotTicks >= Int(2 / tick)

        // Calm: macOS keeps the fans (it can stop them completely, which is quieter than any curve).
        if !active && !emergency && frac <= Tuning.engageAbove {
            cmd = nil; vel = 0; lowerSince = nil; idleSince = nil; message = ""
            publish(state: "idle", hot: hot, curve: curve, actuals: actuals, sensors: fresh.count)
            return
        }
        if active, !emergency, frac == 0, let c = cmd, c <= f0.min + 1 {
            if idleSince == nil { idleSince = now }
            if now - idleSince! >= Tuning.idleHandBack {
                release(reason: "спокій"); message = ""
                publish(state: "idle", hot: hot, curve: curve, actuals: actuals, sensors: fresh.count)
                return
            }
        } else { idleSince = nil }

        // Someone else (e.g. Vorssaint) already drives the fans → stay out.
        if !active && !dryRun, fans.contains(where: { smc.bytes($0.mode) == [1] }) || (ftst.flatMap { smc.bytes($0) } ?? [0]) != [0] {
            message = "вентилятори вже веде інша програма — увімкніть у ній режим «Система»"
            publish(state: "busy", hot: hot, curve: curve, actuals: actuals, sensors: fresh.count)
            return
        }

        if cmd == nil { cmd = min(f0.max, max(f0.min, actuals.first ?? f0.min)); vel = 0 }   // seamless start
        var c = cmd!

        var goal = curve
        if emergency { goal = f0.max }

        // Do not start slowing down until the curve has stayed lower for a while.
        if goal < c - Tuning.writeStep {
            if lowerSince == nil { lowerSince = now }
            if now - lowerSince! < Tuning.holdBeforeLower && !knob { goal = c }
        } else { lowerSince = nil }

        // Forced airflow is asked for by hand: answer in seconds, both ways.
        let fast = knob && knobBoost
        let nearTop = frac > 0.6 || emergency || fast
        let upRate = nearTop ? Tuning.upRateHot : (knob ? Tuning.knobRate : Tuning.upRate)
        let downRate = fast ? Tuning.upRateHot : (knob ? Tuning.knobRate : Tuning.downRate)
        let accel = nearTop ? Tuning.accelHot : (knob ? Tuning.knobRate : Tuning.accel)
        let wantVel = max(-downRate, min(upRate, (goal - c) / 2.0))
        vel += max(-accel * dt, min(accel * dt, wantVel - vel))
        // Never overshoot the goal.
        c += vel * dt
        if (vel > 0 && c > goal) || (vel < 0 && c < goal) { c = goal; vel = 0 }
        c = max(f0.min, min(f0.max, c))
        cmd = c

        if !dryRun {
            if !active { engage(rpm: c) }
            if active { hold(rpm: c, now: now) }
        } else {
            active = true
        }
        publish(state: dryRun ? "dry" : (active ? (emergency ? "max" : "smooth") : "error"),
                hot: hot, curve: curve, actuals: actuals, sensors: fresh.count)
    }

    // MARK: SMC writes

    func targets(for rpm: Double) -> [Double] {
        fans.enumerated().map { i, f in
            let share = (rpm - fans[0].min) / (fans[0].max - fans[0].min)
            let v = f.min + share * (f.max - f.min)
            return min(f.max, max(f.min, i == 0 ? v : v * Tuning.fan1Ratio))
        }
    }

    func writePair(_ f: Fan, _ rpm: Double) -> Bool {
        smc.write(f.mode, [1])
        return smc.writeFloat(f.target, rpm)
    }

    func modesManual() -> Bool { fans.allSatisfy { smc.bytes($0.mode) == [1] } }

    /// Manual mode is ours and the force-test flag (if this Mac has one) is still up.
    func holding() -> Bool { modesManual() && (ftst.map { smc.bytes($0) == [1] } ?? true) }

    func engage(rpm: Double) {
        let tg = targets(for: rpm)
        FileManager.default.createFile(atPath: Paths.marker, contents: Data("v1\n".utf8))
        // Always raise the force-test flag first: it tells thermalmonitord to stay out. A plain mode write
        // also succeeds, but then macOS may take the fans back within a minute (5 times in the log, 12-05…12-08).
        if let ftst { for _ in 0..<20 where smc.bytes(ftst) != [1] { smc.write(ftst, [1]); Thread.sleep(forTimeInterval: 0.05) } }
        let deadline = ProcessInfo.processInfo.systemUptime + 8
        repeat {
            for (f, v) in zip(fans, tg) { _ = writePair(f, v) }
            Thread.sleep(forTimeInterval: 0.25)
        } while !holding() && ProcessInfo.processInfo.systemUptime < deadline
        if holding() {
            for (f, v) in zip(fans, tg) { smc.writeFloat(f.target, v) }
            active = true; lastWritten = rpm; lastWriteAt = lastTick; message = ""
            log("engaged at \(Int(rpm)) rpm")
        } else {
            release(reason: "Мак не дав керувати вентиляторами")
            errorUntil = ProcessInfo.processInfo.systemUptime + 60
        }
    }

    func hold(rpm: Double, now: Double) {
        // Check before writing, so that a takeover is noticed and logged rather than silently overwritten.
        if now - lastVerifyAt >= 2 {
            lastVerifyAt = now
            if !holding() {
                reclaims = reclaims.filter { now - $0 < Tuning.reclaimWindow } + [now]
                log("macOS took the fans (\(reclaims.count))")
                if reclaims.count <= Tuning.maxReclaims {
                    engage(rpm: rpm)
                } else {
                    reclaims = []
                    release(reason: "Мак забрав керування собі")
                    errorUntil = now + 60
                }
                return
            }
        }
        if abs(rpm - lastWritten) >= Tuning.writeStep || now - lastWriteAt >= 3 {
            let tg = targets(for: rpm)
            for (f, v) in zip(fans, tg) { _ = writePair(f, v) }
            lastWritten = rpm; lastWriteAt = now
        }
    }

    /// Hands every fan back to macOS. Safe to call any time, any number of times.
    func release(reason: String) {
        if !dryRun {
            for f in fans { for _ in 0..<20 where smc.bytes(f.mode) != [0] { smc.write(f.mode, [0]); Thread.sleep(forTimeInterval: 0.05) } }
            if let ftst { for _ in 0..<20 where smc.bytes(ftst) != [0] { smc.write(ftst, [0]); Thread.sleep(forTimeInterval: 0.05) } }
            let back = fans.allSatisfy { smc.bytes($0.mode).map { $0 != [1] } ?? false } && (ftst.map { smc.bytes($0) == [0] } ?? true)
            if back { unlink(Paths.marker) }
            if active || !back { log("released (\(reason)) ok=\(back)") }
        }
        active = false; cmd = nil; vel = 0; lowerSince = nil; lastWritten = -1
        message = reason
    }

    // MARK: power

    func willSleep() { sleeping = true; release(reason: "сон") }
    func didWake() {
        sleeping = false
        pausedUntil = ProcessInfo.processInfo.systemUptime + 10
        smoothed = nil
        log("wake")
    }

    // MARK: hung macOS service

    func checkHog() {
        guard !dryRun, loadSettings().closeHog ?? true,
              let bytes = hog.check(now: ProcessInfo.processInfo.systemUptime) else { return }
        hogClosedAt = Date().timeIntervalSince1970; hogBytes = Double(bytes)
        log("closed swollen \(hog.name), \(bytes >> 20) MB")
    }

    // MARK: files

    func loadSettings() -> Settings {
        guard let d = Files.readSmall(settingsPath), let s = try? JSONDecoder().decode(Settings.self, from: d),
              s.mode == "smooth" || s.mode == "system" else { return Settings() }
        return s
    }

    func loadCurve() -> [[Double]]? {
        let path = (settingsPath as NSString).deletingLastPathComponent + "/curve.json"
        guard let d = Files.readSmall(path) else { return nil }
        return try? JSONDecoder().decode([[Double]].self, from: d)
    }

    func publish(state: String, hot: Double?, curve: Double?, actuals: [Double], sensors: Int) {
        let st = Status(time: Date().timeIntervalSince1970, state: state,
                        message: state == "smooth" || state == "dry" || state == "max" ? "" : message,
                        hottest: hot, smoothed: smoothed, curveRPM: curve, commandRPM: cmd, sensors: sensors,
                        fanMin: fans.first?.min ?? 0, fanMax: fans.first?.max ?? 0,
                        fans: zip(fans, actuals).map { f, a in
                            FanState(actual: a, target: smc.double(f.target) ?? 0, manual: smc.bytes(f.mode) == [1]) },
                        hogClosedAt: hogClosedAt, hogBytes: hogBytes)
        if let d = try? JSONEncoder().encode(st) { Files.writeAtomic(d, to: outDir + "/status.json") }
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastLogAt >= 1 {
            lastLogAt = now
            let f = { (v: Double?) in v.map { String(format: "%.1f", $0) } ?? "" }
            let fanCols = st.fans.map { String(format: "%.0f,%.0f", $0.actual, $0.target) }.joined(separator: ",")
            writeLine("\(Self.stamp()),\(state),\(sensors),\(f(hot)),\(f(smoothed)),\(f(curve)),\(f(cmd)),\(fanCols)")
        }
    }

    func openLog() {
        let path = outDir + "/log.csv"
        if let a = try? FileManager.default.attributesOfItem(atPath: path), (a[.size] as? Int ?? 0) > 5_000_000 {
            try? FileManager.default.removeItem(atPath: path + ".1")
            try? FileManager.default.moveItem(atPath: path, toPath: path + ".1")
        }
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: Data("time,state,sensors,dieavg,smoothed,curve,command,fan0,fan0target,fan1,fan1target\n".utf8))
        }
        logHandle = FileHandle(forWritingAtPath: path)
        logHandle?.seekToEndOfFile()
    }

    func writeLine(_ s: String) { logHandle?.write(Data((s + "\n").utf8)) }
    func log(_ s: String) { writeLine("\(Self.stamp()),# \(s)") }
    static func stamp() -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss.S"; return f.string(from: Date())
    }
}

// MARK: - main

nonisolated(unsafe) var controller: Controller!
nonisolated(unsafe) var rootPort: io_connect_t = 0

@main
enum HelperMain {
    static func main() {
        let args = CommandLine.arguments
        func arg(_ name: String) -> String? { args.firstIndex(of: name).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
        let dryRun = args.contains("--dry-run")
        let home = arg("--home") ?? NSHomeDirectory()
        let outDir = arg("--dir") ?? Paths.sharedDir
        try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o755])
        guard let smc = SMC() else { FileHandle.standardError.write(Data("no SMC\n".utf8)); exit(1) }
        controller = Controller(smc: smc, dryRun: dryRun, settingsPath: Paths.settings(home: home), outDir: outDir)
        guard !controller.fans.isEmpty else { controller.log("no controllable fans"); exit(1) }

        // A previous run that died while holding the fans left the marker: hand them back first.
        if !dryRun && FileManager.default.fileExists(atPath: Paths.marker) { controller.release(reason: "перезапуск") }

        for sig in [SIGTERM, SIGINT, SIGHUP, SIGQUIT] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { controller.release(reason: "вихід"); controller.log("exit signal \(sig)"); exit(0) }
            src.resume()
            signalSources.append(src)
        }

        if !dryRun {
            var notifier: io_object_t = 0
            var port: IONotificationPortRef?
            rootPort = IORegisterForSystemPower(nil, &port, { _, _, type, arg in
                switch type {
                case 0xe000_0270: IOAllowPowerChange(rootPort, Int(bitPattern: arg))               // can sleep?
                case 0xe000_0280: controller.willSleep(); IOAllowPowerChange(rootPort, Int(bitPattern: arg)) // will sleep
                case 0xe000_0300: controller.didWake()                                              // powered on
                default: break
                }
            }, &notifier)
            if let port { CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(port).takeUnretainedValue(), .defaultMode) }
        }

        let seconds = arg("--seconds").flatMap(Double.init)
        let started = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: tick, repeats: true) { _ in
            controller.step()
            if let seconds, ProcessInfo.processInfo.systemUptime - started > seconds { exit(0) }
        }
        RunLoop.main.add(timer, forMode: .common)

        // The log line proves the helper can read a root process's memory; nothing is ended by this probe.
        let probe = HogGuard.pids(name: "PerfPowerServices", prefix: "/usr/libexec/").first.flatMap(HogGuard.footprint)
        controller.log("guard on (probe \(probe.map { "ok, \($0 >> 20) MB" } ?? "failed"))")
        let hogTimer = Timer(timeInterval: 10, repeats: true) { _ in controller.checkHog() }
        RunLoop.main.add(hogTimer, forMode: .common)
        RunLoop.main.run()
    }
    nonisolated(unsafe) static var signalSources: [DispatchSourceSignal] = []
}
