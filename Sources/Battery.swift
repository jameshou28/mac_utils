import AppKit
import Charts
import IOKit
import IOKit.ps
import SwiftUI

// Battery menu bar item: Apple's (%, power source, time left, Energy Mode, apps using significant energy)
// plus a 24 h charge chart. Health/cycles/temperature/charger live on Settings › Battery.
// Everything comes from the AppleSmartBattery registry entry (no root); Energy Mode via `pmset` + a sudoers rule.

struct BatteryInfo: Equatable {
    var pct = 0, charging = false, plugged = false, full = false
    var minutesLeft: Int?  // to full while charging, to empty on battery; nil = calculating / n/a
    var cycles = 0, tempC = 0.0, designMAh = 0, maxMAh = 0, nowMAh = 0, adapterW = 0, watts = 0.0
    var present = false
    var health: Int { designMAh > 0 ? Int((Double(maxMAh) / Double(designMAh) * 100).rounded()) : 0 }
}

/// AppleSmartBattery properties → model. 65535 minutes means "still calculating".
func batteryInfo(_ r: [String: Any]) -> BatteryInfo {
    func i(_ k: String) -> Int? { (r[k] as? NSNumber)?.intValue }
    func b(_ k: String) -> Bool { (r[k] as? NSNumber)?.boolValue ?? false }
    var x = BatteryInfo()
    x.present = r["CurrentCapacity"] != nil
    x.pct = i("CurrentCapacity") ?? 0
    x.charging = b("IsCharging")
    x.plugged = b("ExternalConnected")
    x.full = b("FullyCharged") || (x.plugged && x.pct >= 100)
    let t = x.charging ? i("AvgTimeToFull") : x.plugged ? nil : i("AvgTimeToEmpty") ?? i("TimeRemaining")
    x.minutesLeft = t.flatMap { $0 > 0 && $0 < 65535 ? $0 : nil }
    x.cycles = i("CycleCount") ?? 0
    x.tempC = Double(i("Temperature") ?? 0) / 100
    x.designMAh = i("DesignCapacity") ?? 0
    x.maxMAh = i("NominalChargeCapacity") ?? i("AppleRawMaxCapacity") ?? 0
    x.nowMAh = i("AppleRawCurrentCapacity") ?? 0
    x.adapterW = ((r["AdapterDetails"] as? [String: Any])?["Watts"] as? NSNumber)?.intValue ?? 0
    // InstantAmperage is a signed value that can come back as a huge unsigned number
    var amps = (r["InstantAmperage"] as? NSNumber)?.int64Value ?? 0
    if amps > Int64(Int32.max) { amps -= Int64(UInt64(1) << 32) }  // ponytail: 32-bit two's complement wrap
    x.watts = abs(Double(amps) / 1000 * Double(i("Voltage") ?? 0) / 1000)
    return x
}

/// "1:05" style, like Apple's menu.
func hmm(_ minutes: Int) -> String { String(format: "%d:%02d", minutes / 60, minutes % 60) }

func batteryStatus(_ b: BatteryInfo) -> String {
    if b.full { return "Fully charged" }
    if b.charging { return b.minutesLeft.map { "Charging · \(hmm($0)) until full" } ?? "Charging · calculating…" }
    if b.plugged { return "Not charging" }
    return b.minutesLeft.map { "\(hmm($0)) remaining" } ?? "Calculating time remaining…"
}

func batterySymbol(_ b: BatteryInfo) -> String {
    if b.charging || b.full && b.plugged { return "battery.100percent.bolt" }
    let steps = [0, 25, 50, 75, 100]
    return "battery.\(steps.min { abs($0 - b.pct) < abs($1 - b.pct) }!)percent"
}

/// pmset Energy Mode values.
enum EnergyMode: Int, CaseIterable { case automatic = 0, low = 1, high = 2
    var title: String { ["Automatic", "Low Power", "High Power"][rawValue] }
}

/// The `powermode` line of `pmset -g` (current power source's setting).
func parsePowerMode(_ pmset: String) -> EnergyMode? {
    for line in pmset.split(separator: "\n") {
        let f = line.split(separator: " ", omittingEmptySubsequences: true)
        if f.count == 2, f[0] == "powermode", let v = Int(f[1]) { return EnergyMode(rawValue: v) }
    }
    return nil
}

/// Keep 24 h of (time, %) samples, at most one per 5 min.
func appendHistory(_ h: [[Double]], t: Double, pct: Double) -> [[Double]] {
    var h = h.filter { t - $0[0] < 86400 }
    if let last = h.last, t - last[0] < 300 { h[h.count - 1] = [last[0], pct] } else { h.append([t, pct]) }
    return h
}

func output(_ exe: String, _ args: [String]) -> String {
    let p = Process(), pipe = Pipe()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return "" }
    let d = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(decoding: d, as: UTF8.self)
}

final class BatteryMonitor: ObservableObject {
    static let shared = BatteryMonitor()
    @Published private(set) var info = BatteryInfo()
    @Published private(set) var mode: EnergyMode?
    @Published private(set) var history: [[Double]] = Prefs.d.array(forKey: "battery.history") as? [[Double]] ?? []
    @Published var error: String?
    @Published private(set) var setting: EnergyMode?  // being applied (pmset runs off the main thread)
    private var timer: Timer?, source: CFRunLoopSource?
    private lazy var menu = ViewMenu(page: .battery) { AnyView(BatteryMenu(battery: BatteryMonitor.shared, stats: .shared)) }

    static var showPercent: Bool { Prefs.d.object(forKey: "battery.percent") as? Bool ?? true }

    func registerMenuBar() {
        MenuBar.shared.register(.battery, length: NSStatusItem.variableLength) { [weak self] it in
            guard let self else { return }
            it.menu = self.menu.menu
            self.menu.onOpen = { Stats.shared.watch(.cpu, true); self.refresh(); self.readMode() }
            self.menu.onClose = { Stats.shared.watch(.cpu, false) }
            self.start()
            self.updateIcon()
        }
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in self?.updateIcon() }
    }

    /// Starts polling (also from the settings page, so history keeps building even without the icon).
    func start() {
        guard timer == nil else { return refresh() }
        let t = Timer(timeInterval: 60, repeats: true) { [weak self] _ in self?.refresh() }
        t.tolerance = 10
        RunLoop.main.add(t, forMode: .common)
        timer = t
        // power source changes (plug/unplug) arrive immediately
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        if let s = IOPSNotificationCreateRunLoopSource({ ctx in
            Unmanaged<BatteryMonitor>.fromOpaque(ctx!).takeUnretainedValue().refresh()
        }, ctx)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), s, .defaultMode)
            source = s
        }
        refresh()
        readMode()
    }

    func refresh() {
        let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        defer { IOObjectRelease(svc) }
        var props: Unmanaged<CFMutableDictionary>?
        guard svc != 0, IORegistryEntryCreateCFProperties(svc, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let r = props?.takeRetainedValue() as? [String: Any] else { return }
        info = batteryInfo(r)
        if info.present {
            // appendHistory adds a point every 5 min; writing defaults on every refresh woke all settings observers
            let h = appendHistory(history, t: Date().timeIntervalSince1970, pct: Double(info.pct))
            if h != history { history = h; Prefs.d.set(history, forKey: "battery.history") }
        }
        updateIcon()
    }

    func readMode() {
        DispatchQueue.global().async {
            let m = parsePowerMode(output("/usr/bin/pmset", ["-g"]))
            DispatchQueue.main.async { self.mode = m }
        }
    }

    /// Sets the mode for the current power source (like Apple's menu). First use asks once for admin rights.
    func setMode(_ m: EnergyMode) {
        let src = info.plugged ? "-c" : "-b"
        setting = m
        DispatchQueue.global().async {
            let cmds = ["-b", "-c"].flatMap { s in EnergyMode.allCases.map { "/usr/bin/pmset \(s) powermode \($0.rawValue)" } }
            var ok = runQuiet("/usr/bin/sudo", ["-n", "/usr/bin/pmset", src, "powermode", "\(m.rawValue)"])
            if !ok, installSudoRule(file: "menubarai-powermode", commands: cmds, why: "change the Energy Mode") {
                ok = runQuiet("/usr/bin/sudo", ["-n", "/usr/bin/pmset", src, "powermode", "\(m.rawValue)"])
            }
            DispatchQueue.main.async {
                if self.setting == m { self.setting = nil }
                self.error = ok ? nil : "Couldn't change Energy Mode\(m == .high ? " (this Mac may not support High Power)" : "")."
                self.readMode()
            }
        }
    }

    private var iconKey = ""
    private func updateIcon() {
        guard let it = MenuBar.shared[.battery], let btn = it.button else { return }
        let b = info
        btn.toolTip = "\(b.pct)% · \(batteryStatus(b))"
        // a new image or title re-snapshots the item for every display's menu bar: only when what it shows changes
        let title = BatteryMonitor.showPercent && b.present ? "\(b.pct)%" : ""
        let key = "\(batterySymbol(b))|\(!b.charging && !b.plugged && b.pct <= 20)|\(title)"
        if key == iconKey, btn.image != nil { return }
        iconKey = key
        var img = NSImage(systemSymbolName: batterySymbol(b), accessibilityDescription: "Battery")
        if !b.charging, !b.plugged, b.pct <= 20, let i = img {
            img = i.withSymbolConfiguration(.init(paletteColors: [.systemRed, .labelColor]))
            img?.isTemplate = false
        }
        btn.image = img
        btn.imagePosition = .imageRight
        btn.title = title
        btn.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
    }
}

/// Regular apps (with a Dock icon) using real CPU, from the Stats process list. Apple's "significant energy" list is similar.
func energyApps(_ procs: [Proc], threshold: Double = 10) -> [(name: String, icon: NSImage?)] {
    procs.filter { $0.cpu >= threshold }.sorted { $0.cpu > $1.cpu }.compactMap { p in
        guard let app = NSRunningApplication(processIdentifier: p.pid), app.activationPolicy == .regular else { return nil }
        return (app.localizedName ?? p.name, app.icon)
    }
}

// MARK: - Views

/// Capsule choice with Apple's hover feedback.
struct ModeChip: View {
    let title: String, on: Bool, busy: Bool, action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Group { if busy { ProgressView().controlSize(.mini) } else { Text(title) } }
                .font(.system(size: 12, weight: .semibold))
                .frame(maxWidth: .infinity, minHeight: 24)
                .background(Capsule().fill(on ? accent : Color.primary.opacity(hover ? 0.18 : 0.1)))
                .foregroundStyle(on ? Color.white : Color.primary)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

struct BatteryChart: View {
    let history: [[Double]]
    var body: some View {
        Chart {
            ForEach(history, id: \.[0]) { s in
                AreaMark(x: .value("Time", Date(timeIntervalSince1970: s[0])), y: .value("%", s[1]))
                    .foregroundStyle(.linearGradient(colors: [accent.opacity(0.5), accent.opacity(0.05)], startPoint: .top, endPoint: .bottom))
                LineMark(x: .value("Time", Date(timeIntervalSince1970: s[0])), y: .value("%", s[1])).foregroundStyle(accent)
            }
        }
        .chartYScale(domain: 0...100)
        .chartXScale(domain: Date().addingTimeInterval(-86400)...Date())
        .chartYAxis { AxisMarks(values: [0, 50, 100]) { v in AxisGridLine(); AxisValueLabel { Text("\(v.as(Int.self) ?? 0)%") } } }
        .chartXAxis { AxisMarks(values: .stride(by: .hour, count: 6)) { _ in AxisGridLine(); AxisValueLabel(format: .dateTime.hour()) } }
        .font(.system(size: 9))
    }
}

struct BatteryMenu: View {
    @ObservedObject var battery: BatteryMonitor
    @ObservedObject var stats: Stats

    var body: some View {
        let b = battery.info
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Battery").font(.system(size: 13, weight: .bold))
                Spacer()
                Text("\(b.pct)%").font(.system(size: 13, weight: .semibold)).monospacedDigit()
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("Power Source: \(b.plugged ? "Power Adapter" : "Battery")").font(.system(size: 12))
                Text(batteryStatus(b)).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 5) {
                Text("Energy Mode").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    ForEach([EnergyMode.low, .automatic, .high], id: \.self) { m in
                        ModeChip(title: m == .automatic ? "Auto" : m == .low ? "Low" : "High", on: battery.mode == m,
                                 busy: battery.setting == m) { battery.setMode(m) }
                    }
                }
                if let e = battery.error { Text(e).font(.system(size: 11)).foregroundStyle(.red) }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Last 24 Hours").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                BatteryChart(history: battery.history).frame(height: 70)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Using Significant Energy").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                let apps = energyApps(stats.procs)
                if apps.isEmpty { Text("No Apps Using Significant Energy").font(.system(size: 12)).foregroundStyle(.secondary) }
                ForEach(apps.prefix(5), id: \.name) { a in
                    HStack(spacing: 6) {
                        if let i = a.icon { Image(nsImage: i).resizable().frame(width: 16, height: 16) }
                        Text(a.name).font(.system(size: 12))
                    }
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 6)
        .frame(width: menuWidth)
    }
}

struct BatteryPage: View {
    @ObservedObject var battery = BatteryMonitor.shared
    @AppStorage("battery.percent") private var percent = true

    var body: some View {
        let b = battery.info
        Form {
            Section {
                LabeledContent("Charge", value: "\(b.pct)% · \(batteryStatus(b))")
                LabeledContent("Energy Mode", value: battery.mode?.title ?? "–")
                BatteryChart(history: battery.history).frame(height: 120).padding(.vertical, 4)
            } header: { Text("Now") }
            Section {
                LabeledContent("Maximum capacity", value: b.designMAh > 0 ? "\(b.health)%" : "–")
                LabeledContent("Cycle count", value: "\(b.cycles)")
                LabeledContent("Temperature", value: String(format: "%.1f °C", b.tempC))
                LabeledContent("Capacity", value: "\(b.nowMAh) of \(b.maxMAh) mAh (design \(b.designMAh))")
                LabeledContent(b.charging ? "Charging at" : "Drawing", value: String(format: "%.1f W", b.watts))
                if b.plugged { LabeledContent("Charger", value: b.adapterW > 0 ? "\(b.adapterW) W" : "Connected") }
            } header: { Text("Health") }
            Section {
                BarToggle(item: .battery)
                Toggle("Show percentage", isOn: $percent)
            } header: { Text("Menu bar") } footer: {
                Text("Energy Mode asks for your admin password once.")
            }
        }
        .formStyle(.grouped)
        .onAppear { battery.start() }
    }
}
