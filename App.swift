// «Подих» — menu bar app. Shows temperature and fan speed, switches System ↔ Smooth,
// and keeps a heartbeat in the settings file. The root helper does the actual fan work.
import AppKit
import ServiceManagement
import SwiftUI
import UserNotifications

// MARK: - Model

final class Model: ObservableObject {
    @Published var status: Status?
    @Published var helperInstalled = false
    @Published var history: [(hot: Double, smooth: Double, rpm: Double)] = []
    @Published var mode: String { didSet { UserDefaults.standard.set(mode, forKey: "mode"); writeSettings() } }
    @Published var bias: Int { didSet { UserDefaults.standard.set(bias, forKey: "bias"); writeSettings() } }
    @Published var launchAtLogin = SMAppService.mainApp.status == .enabled
    @Published var busyInstalling = false
    @Published var showSettings = false
    @AppStorage("showChart") var showChart = true
    @AppStorage("showGPU") var showGPU = true
    @AppStorage("showMemory") var showMemory = true
    @AppStorage("appsCount") var appsCount = 5
    @AppStorage("memoryAlerts") var memoryAlerts = true
    @AppStorage("closeHog") var closeHog = true
    @Published var helperOutdated = false
    private var memoryWatch = MemoryWatch()
    private var memoryTimer: Timer?
    @Published var gpu: Double?
    @Published var memory: MemoryInfo?
    @Published var apps = AppList()
    private var loadingApps = false
    // «Детальніше»: the ten biggest processes
    @Published var showDetails = false
    @Published var processes: [ProcRow] = []
    @Published var smallServices = (count: 0, bytes: 0.0)
    @Published var confirming: ProcRow?
    @Published var ending: [pid_t: (row: ProcRow, since: Date)] = [:]
    var panelVisible = false { didSet { if panelVisible { refreshSystem() } } }
    private let gpuTemp = GPUTemp()
    private var ticks = 0
    private var timer: Timer?
    private var lastHeartbeat = 0.0

    init() {
        mode = UserDefaults.standard.string(forKey: "mode") ?? "system"
        bias = UserDefaults.standard.object(forKey: "bias") as? Int ?? 0
        try? FileManager.default.createDirectory(atPath: (settingsPath as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true)
        writeSettings()
        refresh()
        checkHelperVersion()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.refresh(); self?.checkAlerts() }
        memoryTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.watchMemory() }
    }

    /// Once a minute, panel open or not: is something eating half of the memory?
    func watchMemory() {
        guard memoryAlerts else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let list = Memory.topApps(Memory.processes(), 3)
            DispatchQueue.main.async {
                guard let self, let alert = self.memoryWatch.check(list.top, total: Double(ProcessInfo.processInfo.physicalMemory),
                                                                  now: Date().timeIntervalSince1970) else { return }
                self.notify(alert.title, alert.body)
            }
        }
    }

    var settingsPath: String { Paths.settings(home: NSHomeDirectory()) }

    func writeSettings(effectiveMode: String? = nil) {
        let s = Settings(mode: effectiveMode ?? mode, bias: bias, heartbeat: Date().timeIntervalSince1970, closeHog: closeHog)
        if let d = try? JSONEncoder().encode(s) { try? d.write(to: URL(fileURLWithPath: settingsPath), options: .atomic) }
        lastHeartbeat = Date().timeIntervalSince1970
    }

    /// GPU, memory and top apps — only while the panel is open (apps every 3 s).
    func refreshSystem() {
        gpu = gpuTemp.read()
        memory = Memory.info()
        if ticks % 5 == 0 || apps.top.isEmpty { loadApps() }
        ticks += 1
    }

    func loadApps() {
        guard !loadingApps else { return }
        loadingApps = true
        let count = appsCount
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let rows = Memory.processes()
            let list = Memory.topApps(rows, count)
            let small = rows.filter { $0.name == Memory.otherMac }
            DispatchQueue.main.async {
                guard let self else { return }
                self.loadingApps = false
                self.apps = list
                self.smallServices = (small.count, small.reduce(0) { $0 + $1.bytes })
                self.ending = self.ending.filter { Memory.isAlive($0.value.row) }
                // the list must not move under the pointer while a question is open
                if self.confirming == nil { self.processes = Array(rows.prefix(10)) }
            }
        }
    }

    func end(_ row: ProcRow) {
        confirming = nil
        Memory.end(row, force: stuck(row))
        ending[row.pid] = (row, Date())
        for delay in [1.0, 6.0] { DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.loadApps() } }
    }

    /// Was asked to quit and is still here after five seconds: the next press is the forced one.
    func stuck(_ row: ProcRow) -> Bool {
        guard let e = ending[row.pid], e.row.started == row.started else { return false }
        return Date().timeIntervalSince(e.since) > 5
    }

    func refresh() {
        if panelVisible { refreshSystem() }
        if Date().timeIntervalSince1970 - lastHeartbeat >= 5 { writeSettings() }
        helperInstalled = FileManager.default.fileExists(atPath: Paths.daemonPlist)
        guard let d = Files.readSmall(Paths.status, limit: 65536),
              let s = try? JSONDecoder().decode(Status.self, from: d),
              Date().timeIntervalSince1970 - s.time < 5 else { status = nil; return }
        status = s
        // the helper ended the swollen macOS service: say so, at most once an hour
        if let at = s.hogClosedAt, at - UserDefaults.standard.double(forKey: "hogNotified") > 3600 {
            UserDefaults.standard.set(at, forKey: "hogNotified")
            notify("Закрив зависну службу macOS",
                   "Журнал енергії тримав \(Memory.format(s.hogBytes ?? 0)) пам\u{2019}яті. Твої програми не зачеплено, macOS запустить його знову сама.")
        }
        let rpm = s.fans.first?.actual ?? 0
        history.append((s.hottest ?? 0, s.smoothed ?? 0, rpm))
        if history.count > 120 { history.removeFirst(history.count - 120) }
    }

    // MARK: notifications — tell Slava when the fans went back to macOS against his choice (memory: MemoryWatch)

    private var problem: String?
    private var problemSince = 0.0
    private var okSince = 0.0
    private var notified: String?
    private var lastSent: [String: Double] = [:]

    func checkAlerts() {
        let now = Date().timeIntervalSince1970
        var key: String?
        var title = "", body = ""
        if mode == "smooth" && helperInstalled {
            if let s = status {
                switch s.state {
                case "error":
                    key = "error"; title = "Подих віддав вентилятори системі"
                    body = s.message.isEmpty ? "Спробую підхопити знову за хвилину." : "Причина: \(s.message). Спробую підхопити знову за хвилину."
                case "busy":
                    key = "busy"; title = "Вентилятори веде інша програма"
                    body = "Мабуть, увімкнено Vorssaint. Переведи його в «Систему» — Подих підхопить сам."
                case "max":
                    key = "max"; title = "Дуже гаряче"
                    body = "Вентилятори на максимумі, доки чип не охолоне."
                default: break
                }
            } else {
                key = "gone"; title = "Помічник Подиху не відповідає"
                body = "Вентилятори веде система. Якщо не мине — перезапусти Подих."
            }
        }
        if key != problem { problem = key; problemSince = now; okSince = now }
        if let k = key {
            let wait = k == "gone" ? 15.0 : 3.0          // ignore short blips
            if k != notified, now - problemSince >= wait {
                if now - (lastSent[k] ?? 0) >= 600 { notify(title, body); lastSent[k] = now }   // same problem at most every 10 min
                notified = k
            }
        } else if let was = notified {
            if mode != "smooth" { notified = nil }
            else if now - okSince >= 20 {                // back to normal for a while
                if was != "max" { notify("Подих знову веде вентилятори", "Усе гаразд, плавний режим працює.") }
                notified = nil
            }
        }
    }

    func notify(_ title: String, _ body: String) {
        let c = UNMutableNotificationContent()
        c.title = title; c.body = body; c.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }

    var headline: String {
        guard helperInstalled else { return "Помічник не встановлено" }
        guard let s = status else { return "Помічник не відповідає" }
        switch s.state {
        case "smooth": return "Плавно: веду вентилятори"
        case "max": return "Дуже гаряче — вентилятори на максимум"
        case "idle": return "Плавно: спокій — вентилятори веде система"
        case "waking": return "Після сну — даю системі кілька секунд"
        case "busy": return "Вентилятори вже веде інша програма"
        case "error": return "Повернув вентилятори системі"
        default: return mode == "smooth" ? "Вентилятори веде система" : "Система керує сама"
        }
    }

    // MARK: helper install / remove (macOS asks for the password itself)

    /// The running helper is a copy made at install time: after a rebuild it has to be installed again.
    func checkHelperVersion() {
        guard let bundled = Bundle.main.path(forResource: "VitretsHelper", ofType: nil),
              FileManager.default.fileExists(atPath: Paths.helperBinary) else { helperOutdated = false; return }
        // Compare the code, not the bytes: every build is signed anew, so identical helpers differ by the signing time
        guard let new = Self.codeHash(bundled), let old = Self.codeHash(Paths.helperBinary) else {
            helperOutdated = !FileManager.default.contentsEqual(atPath: bundled, andPath: Paths.helperBinary); return
        }
        helperOutdated = new != old
    }

    private static func codeHash(_ path: String) -> Data? {
        var code: SecStaticCode?, info: CFDictionary?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, [], &info) == errSecSuccess else { return nil }
        return (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data
    }

    func runPrivileged(_ script: String) {
        guard let path = Bundle.main.path(forResource: script, ofType: "sh") else { return }
        func q(_ s: String) -> String { "quoted form of \"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
        let src = "do shell script \"/bin/sh \" & \(q(path)) & \" \" & \(q(Bundle.main.bundlePath)) & \" \" & \(q(NSHomeDirectory())) with administrator privileges"
        busyInstalling = true
        DispatchQueue.global().async {
            var err: NSDictionary?
            NSAppleScript(source: src)?.executeAndReturnError(&err)
            DispatchQueue.main.async { self.busyInstalling = false; self.refresh(); self.checkHelperVersion() }
        }
    }

    func setLaunchAtLogin(_ on: Bool) {
        do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } } catch {}
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }
}

// MARK: - Views

struct Sparkline: View {
    let history: [(hot: Double, smooth: Double, rpm: Double)]
    let fanMax: Double
    var body: some View {
        GeometryReader { g in
            let n = max(2, history.count)
            let x = { (i: Int) in g.size.width * CGFloat(i) / CGFloat(n - 1) }
            let ty = { (t: Double) in g.size.height * (1 - CGFloat((min(115, max(45, t)) - 45) / 70)) }
            let ry = { (r: Double) in g.size.height * (1 - CGFloat(min(1, max(0, r / max(1, fanMax))))) }
            ZStack {
                Path { p in for (i, h) in history.enumerated() { let pt = CGPoint(x: x(i), y: ty(h.hot)); i == 0 ? p.move(to: pt) : p.addLine(to: pt) } }
                    .stroke(Color.orange.opacity(0.45), lineWidth: 1)
                Path { p in for (i, h) in history.enumerated() { let pt = CGPoint(x: x(i), y: ry(h.rpm)); i == 0 ? p.move(to: pt) : p.addLine(to: pt) } }
                    .stroke(Color.accentColor, lineWidth: 2)
            }
        }
    }
}

struct PanelView: View {
    @ObservedObject var m: Model
    var body: some View {
        Group { if m.showSettings { SettingsView(m: m) } else if m.showDetails { DetailsView(m: m) } else { main } }
            .padding(16)
            .frame(width: 300)
    }

    var main: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("", selection: $m.mode) {
                Text("Система").tag("system")
                Text("Плавно").tag("smooth")
            }
            .pickerStyle(.segmented).labelsHidden()

            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Чип").font(.caption).foregroundStyle(.secondary)
                    Text(m.status?.smoothed.map { "\(Int($0.rounded())) °C" } ?? "—").font(.title2.monospacedDigit())
                }
                Spacer()
                if m.showGPU { VStack(alignment: .leading, spacing: 2) {
                    Text("GPU").font(.caption).foregroundStyle(.secondary)
                    Text(m.gpu.map { "\(Int($0.rounded())) °C" } ?? "—").font(.title2.monospacedDigit())
                }
                Spacer() }
                VStack(alignment: .trailing, spacing: 2) {
                    Text("Вентилятори, об/хв").font(.caption).foregroundStyle(.secondary)
                    Text(fansText).font(.title2.monospacedDigit())
                }
            }

            if m.showChart, m.history.count >= 2 { VStack(alignment: .leading, spacing: 4) {
                Sparkline(history: m.history, fanMax: m.status?.fanMax ?? 7800).frame(height: 48)
                HStack(spacing: 10) {
                    Label("температура", systemImage: "circle.fill").foregroundStyle(.orange.opacity(0.7))
                    Label("оберти", systemImage: "circle.fill").foregroundStyle(Color.accentColor)
                    Spacer()
                    Text("2 хв").foregroundStyle(.secondary)
                }
                .font(.caption2).labelStyle(DotLabel())
            } }

            VStack(alignment: .leading, spacing: 2) {
                Slider(value: Binding(get: { Double(m.bias) }, set: { m.bias = Int($0.rounded()) }), in: -2...Double(Curve.maxBias), step: 1)
                HStack { Text("Тихіше"); Spacer(); Text(levelText).foregroundStyle(.primary); Spacer(); Text("Максимум") }
                    .font(.caption).foregroundStyle(.secondary)
            }
            .disabled(m.mode != "smooth")
            .opacity(m.mode == "smooth" ? 1 : 0.45)

            Text(m.headline).font(.callout)
            if let msg = m.status?.message, !msg.isEmpty, m.status?.state != "system" || m.mode == "smooth" {
                Text(msg).font(.caption).foregroundStyle(.secondary)
            }

            if m.showMemory, let mem = m.memory { MemoryView(mem: mem, apps: m.apps) { m.showDetails = true } }

            if m.helperInstalled && m.helperOutdated {
                Button(m.busyInstalling ? "Оновлюю…" : "Оновити помічника…") { m.runPrivileged("install-helper") }
                    .disabled(m.busyInstalling)
                Text("Є нова версія. Без оновлення нові функції не працюють.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }

            if !m.helperInstalled {
                Button(m.busyInstalling ? "Встановлюю…" : "Встановити помічника…") { m.runPrivileged("install-helper") }
                    .disabled(m.busyInstalling)
                Text("Помічник працює з правами адміністратора — без нього macOS не дає керувати вентиляторами.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }

            Divider()
            HStack {
                Button { m.showSettings = true } label: { Label("Налаштування", systemImage: "gearshape") }
                Spacer()
                Button("Вийти") { NSApp.terminate(nil) }
            }
            .buttonStyle(.link).font(.caption)
        }
    }

    var levelText: String {
        let name = Curve.levelName(m.bias), floor = Curve.boostFloor(m.bias)
        guard floor > 0, let s = m.status else { return name }
        let rpm = Int(((s.fanMin + floor * (s.fanMax - s.fanMin)) / 10).rounded() * 10)
        return floor < 1 ? "\(name): від \(rpm)" : "\(name): \(rpm)"
    }

    var fansText: String {
        guard let f = m.status?.fans, !f.isEmpty else { return "—" }
        return f.map { $0.actual < 100 ? "0" : String(Int(($0.actual / 10).rounded() * 10)) }.joined(separator: " · ")
    }
}

struct SettingsView: View {
    @ObservedObject var m: Model
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button { m.showSettings = false } label: { Label("Назад", systemImage: "chevron.left") }
                .buttonStyle(.link)
            Text("Налаштування").font(.headline)

            VStack(alignment: .leading, spacing: 6) {
                Text("Показувати в панелі").font(.caption).foregroundStyle(.secondary)
                Toggle("Температуру GPU", isOn: $m.showGPU)
                Toggle("Графік за 2 хвилини", isOn: $m.showChart)
                Toggle("Пам\u{2019}ять і застосунки", isOn: $m.showMemory)
                Picker("Застосунків у списку", selection: Binding(get: { m.appsCount }, set: { m.appsCount = $0; m.loadApps() })) {
                    Text("3").tag(3); Text("5").tag(5); Text("8").tag(8)
                }
                .pickerStyle(.segmented)
                .disabled(!m.showMemory).opacity(m.showMemory ? 1 : 0.45)
            }

            Divider()
            Toggle("Попереджати про забиту пам\u{2019}ять", isOn: $m.memoryAlerts)
            Toggle("Закривати зависну службу macOS", isOn: $m.closeHog)
            Toggle("Запускати разом з Маком", isOn: Binding(get: { m.launchAtLogin }, set: { m.setLaunchAtLogin($0) }))

            if m.helperInstalled {
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    Button("Прибрати помічника…") { m.runPrivileged("uninstall-helper") }.disabled(m.busyInstalling)
                    Text("Вентилятори повернуться системі. Плавний режим запрацює знову, коли встановиш помічника.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

struct MemoryView: View {
    let mem: MemoryInfo
    let apps: AppList
    let details: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            HStack(alignment: .firstTextBaseline) {
                Text("Пам\u{2019}ять").font(.caption).foregroundStyle(.secondary)
                Text(pressureText).font(.caption.weight(.medium)).foregroundStyle(pressureColor)
                Spacer()
                Text("\(Memory.format(mem.used)) з \(Memory.format(mem.total))").font(.callout.monospacedDigit())
            }
            GeometryReader { g in
                let w = { (b: Double) in g.size.width * min(1, b / max(1, mem.total)) }
                ZStack(alignment: .leading) {
                    Color.primary.opacity(0.12)
                    HStack(spacing: 1) { ForEach(parts, id: \.0) { $0.2.frame(width: w($0.1)) } }
                }
                .clipShape(Capsule())
            }
            .frame(height: 5)
            HStack(spacing: 8) {
                ForEach(parts, id: \.0) { part in
                    HStack(spacing: 3) {
                        Circle().fill(part.2).frame(width: 6, height: 6)
                        Text("\(part.0) \(gb(part.1))").foregroundStyle(.secondary)
                    }
                }
            }
            .font(.caption2)

            if !apps.top.isEmpty {
                HStack {
                    Text("Хто тримає найбільше")
                    Spacer()
                    if mem.swap > 104_857_600 { Text("ще \(Memory.format(mem.swap)) на диску") }
                }
                .font(.caption).foregroundStyle(.secondary).padding(.top, 4)
                VStack(spacing: 3) {
                    ForEach(apps.top) { a in
                        let huge = Memory.isHog(a, total: mem.total)
                        HStack(spacing: 6) {
                            AppIcon(path: a.appPath, system: a.system).frame(width: 14, height: 14)
                            Text(a.name).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(Memory.format(a.bytes)).monospacedDigit()
                                .foregroundStyle(huge ? Color.orange : Color.secondary)
                        }
                        if huge, let hint = Memory.hint(a.name) {
                            Text(hint).font(.caption2).foregroundStyle(.orange)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 20)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    HStack(spacing: 6) {
                        Color.clear.frame(width: 14, height: 14)
                        Text("Усе інше")
                        Spacer()
                        Text(Memory.format(apps.rest)).monospacedDigit()
                    }
                    .foregroundStyle(.secondary)
                }
                .font(.caption)
                Button("Детальніше…", action: details).buttonStyle(.link).font(.caption)
                Text("У списку є й те, що macOS стиснула чи скинула на диск, тому сума буває більшою за зайняте.")
                    .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
    var parts: [(String, Double, Color)] {
        [("Програми", mem.app, .accentColor), ("macOS", mem.wired, .purple), ("Стиснуте", mem.compressed, .teal)]
    }
    func gb(_ b: Double) -> String { String(format: "%.1f", b / 1_073_741_824).replacingOccurrences(of: ".", with: ",") }
    var pressureText: String { mem.pressure >= 4 ? "критично" : mem.pressure >= 2 ? "напружено" : "норма" }
    var pressureColor: Color { mem.pressure >= 4 ? .red : mem.pressure >= 2 ? .orange : .green }
}

/// The ten biggest processes, each can be ended (after a question).
struct DetailsView: View {
    @ObservedObject var m: Model
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button { m.showDetails = false; m.confirming = nil } label: { Label("Назад", systemImage: "chevron.left") }
                .buttonStyle(.link)
            Text("10 найбільших процесів").font(.headline)
            VStack(spacing: 8) { ForEach(m.processes) { row($0) } }
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                if m.smallServices.count > 0 {
                    Text("«Інші служби macOS» — це дрібні служби системи: \(m.smallServices.count) шт., разом \(Memory.format(m.smallServices.bytes)).")
                }
                Text("Замок — частина macOS, її завершувати не можна.")
            }
            .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder func row(_ p: ProcRow) -> some View {
        let asked = m.ending[p.pid] != nil, stuck = m.stuck(p)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                AppIcon(path: p.appPath, system: p.system).frame(width: 18, height: 18)
                VStack(alignment: .leading, spacing: 0) {
                    Text(p.name).font(.caption).lineLimit(1).truncationMode(.middle)
                    Text(stuck ? "не закривається" : asked ? "завершую…" : p.detail)
                        .font(.caption2).foregroundStyle(stuck ? Color.orange : Color.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 4)
                Text(Memory.format(p.bytes)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                if p.canEnd {
                    Button { m.confirming = p } label: { Image(systemName: "xmark.circle.fill").frame(width: 22, height: 22).contentShape(Rectangle()) }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .disabled(asked && !stuck)
                        .help("Завершити").accessibilityLabel("Завершити \(p.name), \(p.detail)")
                } else {
                    Image(systemName: "lock.fill").font(.caption2).foregroundStyle(.tertiary).frame(width: 22, height: 22)
                        .accessibilityLabel("Завершити не можна")
                }
            }
            .help("\(p.detail) · № \(p.pid)")
            if m.confirming?.pid == p.pid {
                VStack(alignment: .leading, spacing: 6) {
                    Text(stuck ? "Закрити примусово? Незбережене зникне." : "Завершити? Незбережене може зникнути.")
                        .font(.caption).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("Скасувати") { m.confirming = nil }
                        Button(stuck ? "Примусово" : "Завершити", role: .destructive) { m.end(p) }.tint(.red).buttonStyle(.borderedProminent)
                    }
                    .controlSize(.small)
                }
                .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.07)))
            }
        }
    }
}

struct AppIcon: View {
    let path: String?
    var system = false
    var body: some View {
        if let path { Image(nsImage: AppIcon.cache(path)).resizable() }
        else { Image(systemName: system ? "gearshape" : "terminal").resizable().scaledToFit().foregroundStyle(.secondary) }
    }
    nonisolated(unsafe) static var icons: [String: NSImage] = [:]
    static func cache(_ p: String) -> NSImage {
        if let i = icons[p] { return i }
        let i = NSWorkspace.shared.icon(forFile: p); icons[p] = i; return i
    }
}

struct DotLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) { configuration.icon.font(.system(size: 6)); configuration.title.foregroundStyle(.secondary) }
    }
}


// MARK: - Menu bar look: temperature colour + fan-level wind icon

enum BarLook {
    /// Digits stay the normal menu bar colour while the chip is cool, then slide
    /// yellow → orange → red as the smoothed temperature climbs (same range the fan curve uses).
    static func tempColor(_ t: Double, dark: Bool) -> NSColor? {
        guard t >= 54 else { return nil }
        let neutral: (Double, Double, Double) = dark ? (1, 1, 1) : (0.1, 0.1, 0.1)
        let stops: [(Double, (Double, Double, Double))] = dark
            ? [(54, neutral), (62, (1.00, 0.83, 0.25)), (74, (1.00, 0.55, 0.18)), (88, (1.00, 0.30, 0.28))]
            : [(54, neutral), (62, (0.78, 0.58, 0.00)), (74, (0.88, 0.38, 0.00)), (88, (0.84, 0.14, 0.14))]
        for i in 1..<stops.count where t <= stops[i].0 {
            let (t0, a) = stops[i - 1], (t1, b) = stops[i]
            let f = (t - t0) / (t1 - t0)
            return NSColor(srgbRed: a.0 + (b.0 - a.0) * f, green: a.1 + (b.1 - a.1) * f, blue: a.2 + (b.2 - a.2) * f, alpha: 1)
        }
        let r = stops.last!.1
        return NSColor(srgbRed: r.0, green: r.1, blue: r.2, alpha: 1)
    }

    /// 0 = fans stopped, 1…3 = low / medium / high share of the fan range.
    static func fanLevel(_ s: Status?) -> Int {
        guard let s, let rpm = s.fans.map({ $0.actual }).max() else { return 0 }
        if rpm < 300 { return 0 }
        let span = max(1, s.fanMax - s.fanMin)
        let share = (rpm - s.fanMin) / span
        return share < 0.34 ? 1 : (share < 0.67 ? 2 : 3)
    }

    /// Three wind streaks (template image: dim ones stay faint, lit ones solid).
    static func windIcon(level: Int) -> NSImage {
        let img = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            func streak(_ lit: Bool, _ build: (NSBezierPath) -> Void) {
                let p = NSBezierPath()
                p.lineWidth = 1.7; p.lineCapStyle = .round; p.lineJoinStyle = .round
                build(p)
                NSColor.black.withAlphaComponent(lit ? 1 : 0.3).setStroke()
                p.stroke()
            }
            streak(level >= 3) { p in   // top: short, curls up
                p.move(to: NSPoint(x: 2.5, y: 12.6)); p.line(to: NSPoint(x: 10.2, y: 12.6))
                p.appendArc(withCenter: NSPoint(x: 10.2, y: 14.6), radius: 2, startAngle: -90, endAngle: 160, clockwise: false)
            }
            streak(level >= 2) { p in   // middle: long, curls up
                p.move(to: NSPoint(x: 1.5, y: 8.8)); p.line(to: NSPoint(x: 13.6, y: 8.8))
                p.appendArc(withCenter: NSPoint(x: 13.6, y: 10.8), radius: 2, startAngle: -90, endAngle: 160, clockwise: false)
            }
            streak(level >= 1) { p in   // bottom: medium, curls down
                p.move(to: NSPoint(x: 3.5, y: 5.0)); p.line(to: NSPoint(x: 10.2, y: 5.0))
                p.appendArc(withCenter: NSPoint(x: 10.2, y: 3.0), radius: 2, startAngle: 90, endAngle: -160, clockwise: true)
            }
            return true
        }
        img.isTemplate = true
        img.accessibilityDescription = "Подих"
        return img
    }
}

// MARK: - App shell

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate, NSPopoverDelegate {
    let model = Model()
    var item: NSStatusItem!
    let popover = NSPopover()
    var labelTimer: Timer?

    func applicationDidFinishLaunching(_ n: Notification) {
        let nc = UNUserNotificationCenter.current()
        nc.delegate = self
        nc.requestAuthorization(options: [.alert, .sound]) { ok, _ in
            // VITRETS_TEST_ALERT=1 (open --env): send one sample notification to check they arrive
            if ok, ProcessInfo.processInfo.environment["VITRETS_TEST_ALERT"] == "1" {
                DispatchQueue.main.async { self.model.notify("Подих: перевірка сповіщень", "Так виглядатиме повідомлення, якщо вентилятори повернуться системі.") }
            }
        }
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(toggle)
        item.button?.imagePosition = .imageLeading
        popover.behavior = .transient
        popover.delegate = self
        let host = NSHostingController(rootView: PanelView(m: model))
        host.sizingOptions = [.preferredContentSize]   // grows/shrinks with the content (e.g. when the chart appears)
        popover.contentViewController = host
        updateLabel()
        labelTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.updateLabel() }
    }

    func updateLabel() {
        guard let b = item.button else { return }
        let st = model.status
        let smooth = model.mode == "smooth" && ["smooth", "idle", "max"].contains(st?.state ?? "")
        let dark = b.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if smooth {
            // three wind streaks light up with the fan speed
            b.image = BarLook.windIcon(level: BarLook.fanLevel(st))
        } else {
            let img = NSImage(systemSymbolName: "fan", accessibilityDescription: "Подих")
            img?.isTemplate = true
            b.image = img
        }
        if let t = st?.smoothed {
            let text = " \(Int(t.rounded()))°"
            if let c = BarLook.tempColor(t, dark: dark) {
                b.attributedTitle = NSAttributedString(string: text, attributes: [
                    .foregroundColor: c, .font: NSFont.menuBarFont(ofSize: 0)])
            } else {
                b.attributedTitle = NSAttributedString(string: "")
                b.title = text
            }
        } else {
            b.attributedTitle = NSAttributedString(string: "")
            b.title = ""
        }
    }

    @objc func toggle() {
        if popover.isShown { popover.performClose(nil); return }
        model.panelVisible = true
        model.refresh()
        if let v = popover.contentViewController?.view {
            v.layoutSubtreeIfNeeded()
            popover.contentSize = v.fittingSize
        }
        popover.show(relativeTo: item.button!.bounds, of: item.button!, preferredEdge: .minY)
        NSApp.activate(ignoringOtherApps: true)
    }

    func popoverDidClose(_ n: Notification) { model.panelVisible = false; model.showSettings = false; model.showDetails = false; model.confirming = nil }

    func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .sound])   // show even while the panel is open
    }

    func applicationWillTerminate(_ n: Notification) {
        model.writeSettings(effectiveMode: "system")   // fans go back to macOS when the app quits
    }
}

func drawIcon(to path: String) {
    let size = 1024.0
    let img = NSImage(size: NSSize(width: size, height: size))
    img.lockFocus()
    let bg = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185)
    NSGradient(colors: [NSColor(red: 0.16, green: 0.42, blue: 0.52, alpha: 1), NSColor(red: 0.07, green: 0.16, blue: 0.24, alpha: 1)])!.draw(in: bg, angle: -90)
    let cfg = NSImage.SymbolConfiguration(pointSize: 440, weight: .semibold).applying(.init(paletteColors: [NSColor(red: 0.86, green: 0.96, blue: 1.0, alpha: 1)]))
    if let sym = NSImage(systemSymbolName: "wind", accessibilityDescription: nil)?.withSymbolConfiguration(cfg) {
        let s = sym.size
        sym.draw(in: NSRect(x: (size - s.width) / 2, y: (size - s.height) / 2, width: s.width, height: s.height))
    }
    img.unlockFocus()
    let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
}

// --snapshot <png>: render the panel with the live status (layout check without the menu bar)
func snapshot(to path: String) {
    _ = NSApplication.shared
    NSApp.appearance = NSAppearance(named: .darkAqua)
    let m = Model()
    m.panelVisible = true
    m.showSettings = CommandLine.arguments.contains("--settings")
    m.showDetails = CommandLine.arguments.contains("--details")
    for _ in 0..<3 { m.refresh(); RunLoop.main.run(until: Date().addingTimeInterval(1)) }
    if m.history.count < 3, let s = m.status {   // fake a short wiggly history for the chart
        var h: [(hot: Double, smooth: Double, rpm: Double)] = []
        for i in 0..<120 {
            let x = Double(i)
            let hot: Double = 95.0 + 8.0 * sin(x / 3.0)
            let sm: Double = 97.0 + sin(x / 20.0)
            let rpm: Double = 3000.0 + x * 8.0
            h.append((hot, sm, rpm))
        }
        m.history = h
        _ = s
    }
    if CommandLine.arguments.contains("--confirm") { m.confirming = m.processes.first { $0.canEnd } }
    let host = NSHostingView(rootView: PanelView(m: m))
    host.frame = NSRect(origin: .zero, size: host.fittingSize)
    let win = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
    win.contentView = host
    win.backgroundColor = NSColor(white: 0.16, alpha: 1)
    host.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
    host.cacheDisplay(in: host.bounds, to: rep)
    try? rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
}


// --bar-snapshot <png>: draw the menu bar widget in every state (dark and light bar)
func barSnapshot(to path: String) {
    _ = NSApplication.shared
    let temps: [Double] = [45, 56, 62, 68, 74, 80, 88, 95]
    let rowH = 30.0, w = 560.0
    let img = NSImage(size: NSSize(width: w, height: rowH * 2 * 1)) // placeholder, replaced below
    _ = img
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(w * 2), pixelsHigh: Int(rowH * 2 * 2), bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: w, height: rowH * 2)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    for (row, dark) in [true, false].enumerated() {
        let y = rowH * Double(1 - row)
        (dark ? NSColor(white: 0.12, alpha: 1) : NSColor(white: 0.93, alpha: 1)).setFill()
        NSRect(x: 0, y: y, width: w, height: rowH).fill()
        let base: NSColor = dark ? .white : NSColor(white: 0.1, alpha: 1)
        for (i, t) in temps.enumerated() {
            let x = 12 + Double(i) * 68
            let level = i < 2 ? 0 : (i < 4 ? 1 : (i < 6 ? 2 : 3))
            let icon = BarLook.windIcon(level: level)
            let tinted = NSImage(size: icon.size, flipped: false) { r in
                icon.draw(in: r); base.set(); r.fill(using: .sourceIn); return true }
            tinted.draw(in: NSRect(x: x, y: y + 6, width: 18, height: 18))
            let col = BarLook.tempColor(t, dark: dark) ?? base
            NSAttributedString(string: "\(Int(t))°", attributes: [.foregroundColor: col, .font: NSFont.menuBarFont(ofSize: 0)])
                .draw(at: NSPoint(x: x + 21, y: y + 7))
        }
    }
    NSGraphicsContext.restoreGraphicsState()
    try? rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
}

// --notif-test: print the notification permission state and send one sample (diagnostics)
func notifTest() {
    let nc = UNUserNotificationCenter.current()
    var done = false
    nc.requestAuthorization(options: [.alert, .sound]) { ok, err in
        print("authorization:", ok, err.map { "\($0)" } ?? "no error")
        nc.getNotificationSettings { st in
            print("status:", st.authorizationStatus.rawValue, "alert:", st.alertSetting.rawValue, "style:", st.alertStyle.rawValue)
            let c = UNMutableNotificationContent(); c.title = "Подих: перевірка сповіщень"; c.body = "Так виглядатиме повідомлення."; c.sound = .default
            nc.add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil)) { e in
                print("add:", e.map { "\($0)" } ?? "ok"); done = true
            }
        }
    }
    let end = Date().addingTimeInterval(20)
    while !done && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.2)) }
    RunLoop.main.run(until: Date().addingTimeInterval(2))
}

@main
enum Main {
    static func main() {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--icon"), i + 1 < args.count { drawIcon(to: args[i + 1]); return }
        if let i = args.firstIndex(of: "--bar-snapshot"), i + 1 < args.count { barSnapshot(to: args[i + 1]); return }
        if args.contains("--notif-test") { notifTest(); return }
        if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count { snapshot(to: args[i + 1]); return }
        let app = NSApplication.shared
        let d = AppDelegate()
        app.delegate = d
        app.setActivationPolicy(.accessory)
        // Ctrl-C / kill from a terminal also hands the fans back.
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            s.setEventHandler { NSApp.terminate(nil) }
            s.resume()
            sources.append(s)
        }
        app.run()
    }
    nonisolated(unsafe) static var sources: [DispatchSourceSignal] = []
}
