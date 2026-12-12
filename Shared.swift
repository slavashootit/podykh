// Shared by the menu bar app and the root helper: SMC access, file formats, fan curve.
import Foundation
import IOKit

enum Paths {
    static let helperLabel = "ua.slava.vitrets.helper"
    static let helperBinary = "/Library/PrivilegedHelperTools/ua.slava.vitrets.helper"
    static let daemonPlist = "/Library/LaunchDaemons/ua.slava.vitrets.helper.plist"
    static let sharedDir = "/Library/Application Support/Vitrets"   // root-owned, world-readable
    static let marker = "/var/run/ua.slava.vitrets.active"          // exists while we hold the fans
    static var status: String { sharedDir + "/status.json" }
    static var log: String { sharedDir + "/log.csv" }
    /// Settings live in the user's own Library; the helper only reads them.
    static func settings(home: String) -> String { home + "/Library/Application Support/Vitrets/settings.json" }
    static func curve(home: String) -> String { home + "/Library/Application Support/Vitrets/curve.json" }
}

/// Written by the app, read by the helper. Anything invalid falls back to "system".
struct Settings: Codable, Equatable {
    var mode: String = "system"      // "system" | "smooth"
    var bias: Int = 0                // -2 (quieter) ... +2 (cooler), +3...+5 = forced airflow
    var heartbeat: Double = 0        // Date().timeIntervalSince1970 of the app's last sign of life
    var closeHog: Bool?              // end a swollen macOS energy journal (nil = yes)
}

struct FanState: Codable {
    var actual: Double
    var target: Double
    var manual: Bool
}

/// Written by the helper every tick, read by the app.
struct Status: Codable {
    var time: Double
    var state: String                // system | smooth | max | waking | busy | error | dry
    var message: String
    var hottest: Double?             // instant, filtered hotspot temperature
    var smoothed: Double?            // what the curve actually follows
    var curveRPM: Double?            // where the curve wants fan 0
    var commandRPM: Double?          // what we write for fan 0 (ramped)
    var sensors: Int
    var fanMin: Double
    var fanMax: Double
    var fans: [FanState]
    var hogClosedAt: Double?         // when the helper last ended the swollen service
    var hogBytes: Double?
}

// MARK: - Fan curve

enum Curve {
    /// Temperature (°C, the smoothed hotspot signal) → share of the fan range (min…max).
    /// Continuous, no steps: the fans follow a slope, never a staircase.
    /// Follows the AVERAGE die temperature (PMU tdie, the value Stats / TG Pro show), not hotspots.
    /// Calibrated 2026-11-30 on Mac16,8 (M4 Pro): at ~72–75 °C die average macOS itself holds
    /// ~4600–4950 rpm; at idle it stops the fans.
    static let points: [(Double, Double)] = [
        (62, 0.00), (68, 0.10), (74, 0.33), (80, 0.58), (86, 0.82), (90, 1.00),
    ]
    static let biasStep = 4.0        // °C per step of the quiet ↔ cool knob
    /// Knob positions +3, +4, +5 (2026-12-08): shifting the curve is inaudible on a cool chip, so these hold
    /// at least this share of the fan range whatever the temperature. +5 is full speed.
    static let boostFloors = [0.35, 0.65, 1.0]
    static let maxBias = 2 + boostFloors.count

    static func boostFloor(_ bias: Int) -> Double {
        bias > 2 ? boostFloors[min(bias, maxBias) - 3] : 0
    }

    static func levelName(_ bias: Int) -> String {
        ["Найтихіше", "Тихіше", "Звичайно", "Холодніше", "Ще холодніше", "Сильний обдув", "Дуже сильний", "На повну"][max(-2, min(maxBias, bias)) + 2]
    }

    /// Optional override from <home>/Library/Application Support/Vitrets/curve.json:
    /// [[temp, share], ...], 3–8 points, rising. Anything odd is ignored.
    static func validated(_ raw: [[Double]]?) -> [(Double, Double)]? {
        guard let raw, (3...8).contains(raw.count), raw.allSatisfy({ $0.count == 2 }) else { return nil }
        let pts = raw.map { ($0[0], $0[1]) }
        guard pts.allSatisfy({ (60...125).contains($0.0) && (0...1).contains($0.1) }),
              zip(pts, pts.dropFirst()).allSatisfy({ $0.0 < $1.0 && $0.1 <= $1.1 }),
              pts.last!.1 == 1, pts.last!.0 <= 120 else { return nil }
        return pts
    }

    static func fraction(_ t: Double, bias: Int, points: [(Double, Double)] = Curve.points) -> Double {
        max(boostFloor(bias), shifted(t, bias: bias, points: points))
    }

    private static func shifted(_ t: Double, bias: Int, points: [(Double, Double)]) -> Double {
        let x = t + Double(max(-2, min(2, bias))) * biasStep
        if x <= points[0].0 { return points[0].1 }
        for i in 1..<points.count where x <= points[i].0 {
            let (t0, f0) = points[i - 1], (t1, f1) = points[i]
            return f0 + (f1 - f0) * (x - t0) / (t1 - t0)
        }
        return points[points.count - 1].1
    }
}

// MARK: - Sensor filter

/// Apple Silicon temperature keys return junk while they refresh: exactly 40.0,
/// or small values like 0, -4, 1.5, 2.2, 5.2 — often for every core at once.
/// Each sensor therefore keeps its last real value, so the set never flickers.
struct SensorFilter {
    struct Entry { var value: Double; var at: Double }
    private(set) var last: [String: Entry] = [:]
    let freshFor = 5.0

    static func isReal(_ v: Double) -> Bool {
        v.isFinite && v >= 30 && v <= 130 && abs(v - 40.0) > 0.001
    }

    mutating func feed(_ readings: [(String, Double?)], now: Double) {
        for (name, v) in readings {
            if let v, Self.isReal(v) { last[name] = Entry(value: v, at: now) }
        }
    }

    func fresh(now: Double) -> [Double] {
        last.values.filter { now - $0.at <= freshFor }.map(\.value)
    }

    /// Mean of the 8 hottest sensors: follows real hotspots, ignores a single rogue core,
    /// and does not jump when core clusters power up or down (the sensor count changes).
    static func hotspot(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let top = values.sorted(by: >).prefix(8)
        return top.reduce(0, +) / Double(top.count)
    }

    /// Key families that carry chip temperatures on M-series Macs.
    static func isChipKey(_ name: String) -> Bool {
        name.hasPrefix("Tp") || name.hasPrefix("Tg") || name.hasPrefix("Te")
    }
}

// MARK: - HID die temperatures (PMU tdie*)

@_silgen_name("IOHIDEventSystemClientCreate") private func IOHIDEventSystemClientCreate(_ a: CFAllocator?) -> Unmanaged<AnyObject>?
@_silgen_name("IOHIDEventSystemClientSetMatching") private func IOHIDEventSystemClientSetMatching(_ c: AnyObject, _ m: CFDictionary) -> Int32
@_silgen_name("IOHIDEventSystemClientCopyServices") private func IOHIDEventSystemClientCopyServices(_ c: AnyObject) -> Unmanaged<CFArray>?
@_silgen_name("IOHIDServiceClientCopyProperty") private func IOHIDServiceClientCopyProperty(_ s: AnyObject, _ k: CFString) -> Unmanaged<AnyObject>?
@_silgen_name("IOHIDServiceClientCopyEvent") private func IOHIDServiceClientCopyEvent(_ s: AnyObject, _ t: Int64, _ a: Int32, _ b: Int64) -> Unmanaged<AnyObject>?
@_silgen_name("IOHIDEventGetFloatValue") private func IOHIDEventGetFloatValue(_ e: AnyObject, _ f: Int32) -> Double

/// Average die temperature from the PMU sensors — smooth, no junk values.
final class DieSensors {
    private let client: AnyObject?
    private var services: [AnyObject] = []

    init() {
        client = IOHIDEventSystemClientCreate(kCFAllocatorDefault)?.takeRetainedValue()
        guard let client else { return }
        _ = IOHIDEventSystemClientSetMatching(client, ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5] as CFDictionary)
        let all = (IOHIDEventSystemClientCopyServices(client)?.takeRetainedValue() as? [AnyObject]) ?? []
        services = all.filter {
            ((IOHIDServiceClientCopyProperty($0, "Product" as CFString)?.takeRetainedValue() as? String) ?? "").hasPrefix("PMU tdie")
        }
    }

    var count: Int { services.count }

    func read() -> [Double] {
        services.compactMap { s in
            guard let e = IOHIDServiceClientCopyEvent(s, 15, 0, 0)?.takeRetainedValue() else { return nil }
            let v = IOHIDEventGetFloatValue(e, 15 << 16)
            return v.isFinite && v > 20 && v < 130 ? v : nil
        }
    }
}

// MARK: - SMC

final class SMC {
    struct Key { let code: UInt32; let name: String; let size: UInt32; let type: String }

    private struct Vers { var a: UInt8 = 0, b: UInt8 = 0, c: UInt8 = 0, d: UInt8 = 0; var e: UInt16 = 0 }
    private struct PLimit { var v: UInt16 = 0, l: UInt16 = 0; var c: UInt32 = 0, g: UInt32 = 0, m: UInt32 = 0 }
    private struct Info { var size: UInt32 = 0, type: UInt32 = 0; var attr: UInt8 = 0 }
    private struct Param {
        var key: UInt32 = 0; var vers = Vers(); var plimit = PLimit(); var info = Info()
        var pad: UInt16 = 0; var result: UInt8 = 0, status: UInt8 = 0, cmd: UInt8 = 0; var data32: UInt32 = 0
        var bytes: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
    }

    private var conn: io_connect_t = 0

    init?() {
        let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard svc != 0 else { return nil }
        defer { IOObjectRelease(svc) }
        guard IOServiceOpen(svc, mach_task_self_, 0, &conn) == kIOReturnSuccess else { return nil }
    }
    deinit { if conn != 0 { IOServiceClose(conn) } }

    private func call(_ p: inout Param) -> Param? {
        var out = Param(); var n = MemoryLayout<Param>.stride
        let kr = IOConnectCallStructMethod(conn, 2, &p, MemoryLayout<Param>.stride, &out, &n)
        return kr == kIOReturnSuccess && out.result == 0 ? out : nil
    }

    static func fourCC(_ s: String) -> UInt32 { s.utf8.reduce(0) { ($0 << 8) | UInt32($1) } }
    static func name(_ v: UInt32) -> String {
        String(bytes: [24, 16, 8, 0].map { UInt8((v >> $0) & 0xff) }, encoding: .ascii) ?? "????"
    }

    func key(_ name: String) -> Key? {
        var p = Param(); p.key = Self.fourCC(name); p.cmd = 9
        guard let o = call(&p) else { return nil }
        return Key(code: p.key, name: name, size: o.info.size, type: Self.name(o.info.type))
    }

    func keys(where filter: (String) -> Bool) -> [Key] {
        var c = Param(); c.key = Self.fourCC("#KEY"); c.info.size = 4; c.cmd = 5
        guard let o = call(&c) else { return [] }
        let count = withUnsafeBytes(of: o.bytes) { UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self)) }
        var result: [Key] = []
        for i in 0..<count {
            var p = Param(); p.cmd = 8; p.data32 = i
            guard let k = call(&p) else { continue }
            let n = Self.name(k.key)
            guard filter(n), let key = key(n) else { continue }
            result.append(key)
        }
        return result
    }

    func bytes(_ k: Key) -> [UInt8]? {
        guard k.size > 0, k.size <= 32 else { return nil }
        var p = Param(); p.key = k.code; p.info.size = k.size; p.cmd = 5
        guard let o = call(&p) else { return nil }
        return withUnsafeBytes(of: o.bytes) { Array($0.prefix(Int(k.size))) }
    }

    func double(_ k: Key) -> Double? {
        guard let b = bytes(k) else { return nil }
        switch (k.type, b.count) {
        case ("flt ", 4):
            let bits = UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24
            return Double(Float(bitPattern: bits))
        case ("ui8 ", 1): return Double(b[0])
        case ("fpe2", 2): return Double(UInt16(b[0]) << 8 | UInt16(b[1])) / 4
        default: return nil
        }
    }

    @discardableResult
    func write(_ k: Key, _ data: [UInt8]) -> Bool {
        guard data.count == Int(k.size), k.size <= 32 else { return false }
        var p = Param(); p.key = k.code; p.info.size = k.size; p.cmd = 6
        withUnsafeMutableBytes(of: &p.bytes) { $0.copyBytes(from: data) }
        return call(&p) != nil
    }

    @discardableResult
    func writeFloat(_ k: Key, _ v: Double) -> Bool {
        guard k.type == "flt ", k.size == 4, v.isFinite, v >= 0 else { return false }
        let bits = Float(v).bitPattern
        return write(k, [UInt8(bits & 0xff), UInt8(bits >> 8 & 0xff), UInt8(bits >> 16 & 0xff), UInt8(bits >> 24)])
    }
}

// MARK: - Small file helpers

enum Files {
    /// Reads a small regular file without following symlinks (the helper runs as root).
    static func readSmall(_ path: String, limit: Int = 4096) -> Data? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size <= limit else { return nil }
        var buf = [UInt8](repeating: 0, count: Int(st.st_size))
        let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        return n == buf.count ? Data(buf) : nil
    }

    static func writeAtomic(_ data: Data, to path: String) {
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }
}
