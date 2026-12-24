import AppKit
import Charts
import SwiftUI

// One menu bar item per shown metric (cmd-drag to reorder; macOS remembers via autosaveName).
// Click → dropdown with a live graph and top processes. Each metric has its own Settings page,
// all built from the same StatsPage view.

let statsStyles = [("value", "Value"), ("graph", "Graph"), ("bar", "Bar"), ("graph+value", "Graph + value"), ("bar+value", "Bar + value")]
let statsLabels = [("icon", "Icon"), ("name", "Name"), ("stacked", "Name above value"), ("none", "None")]
let statsIntervals: [(Double, String)] = [(1, "1 second"), (2, "2 seconds"), (5, "5 seconds"), (10, "10 seconds")]
let statsRanges: [(Double, String)] = [(60, "1m"), (300, "5m"), (900, "15m"), (3600, "1h")]

func sysctlString(_ name: String) -> String {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "" }
    var b = [CChar](repeating: 0, count: size)
    return sysctlbyname(name, &b, &size, nil, 0) == 0 ? String(cString: b) : ""
}
let cpuName = sysctlString("machdep.cpu.brand_string")

/// 0…1 series for the tiny menu bar graph (disk: I/O scaled to the window's peak).
func graphSeries(_ m: Metric, _ h: [Sample]) -> [Double] {
    switch m {
    case .cpu: return h.map { ($0.cpuUser + $0.cpuSys) / 100 }
    case .gpu: return h.map { $0.gpu / 100 }
    case .memory: return h.map { $0.mem / 100 }
    case .network:
        let v = h.map { $0.netIn + $0.netOut }
        let peak = max(v.max() ?? 0, 131_072.0)  // ≥128 KB/s so background chatter stays flat
        return v.map { $0 / peak }
    case .disk:
        let v = h.map { $0.read + $0.write }
        let peak = max(v.max() ?? 0, 1_048_576.0)  // ≥1 MB/s so idle noise stays flat
        return v.map { $0 / peak }
    }
}

// MARK: - Menu bar image

/// The whole item drawn as one image: label, graph/bar, value. Drawn lazily so labelColor
/// resolves against the menu bar's light/dark appearance.
func statsImage(_ m: Metric, _ s: Snapshot, _ history: [Sample],
                style: String? = nil, label: String? = nil, choice: String? = nil) -> NSImage {
    let style = style ?? m.style, label = label ?? m.label, choice = choice ?? m.choice
    let pct = s.percent(m)
    let alert = m.alertAt > 0 && pct >= Double(m.alertAt)
    let tint = alert ? m.alertColor : m.color
    let h: CGFloat = 22, gap: CGFloat = 4
    var parts: [(w: CGFloat, draw: (CGFloat) -> Void)] = []

    func text(_ str: String, _ size: CGFloat, _ weight: NSFont.Weight, _ color: NSColor) -> NSAttributedString {
        NSAttributedString(string: str, attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight), .foregroundColor: color])
    }

    if label == "icon", let sym = NSImage(systemSymbolName: m.icon, accessibilityDescription: m.title)?
        .withSymbolConfiguration(.init(pointSize: 13, weight: .medium)) {
        parts.append((sym.size.width, { x in
            let r = NSRect(x: x, y: (h - sym.size.height) / 2, width: sym.size.width, height: sym.size.height)
            sym.draw(in: r)
            NSColor.labelColor.set()
            r.fill(using: .sourceAtop)  // tint the template symbol
        }))
    } else if label == "name" {
        let t = text(m.short, 10, .semibold, .labelColor)
        parts.append((t.size().width, { x in t.draw(at: NSPoint(x: x, y: (h - t.size().height) / 2)) }))
    }

    if style.hasPrefix("graph") {
        let w: CGFloat = 32, gh: CGFloat = 15
        let pts = graphSeries(m, Array(history.filter { $0.on.contains(m) }.suffix(Int(w))))
        parts.append((w, { x in
            let box = NSRect(x: x, y: (h - gh) / 2, width: w, height: gh)
            NSColor.labelColor.withAlphaComponent(0.12).setFill()
            NSBezierPath(roundedRect: box, xRadius: 2.5, yRadius: 2.5).fill()
            guard pts.count > 1 else { return }
            let path = NSBezierPath()
            let step = w / CGFloat(Int(w) - 1), x0 = box.maxX - step * CGFloat(pts.count - 1)
            path.move(to: NSPoint(x: x0, y: box.minY))
            for (i, v) in pts.enumerated() { path.line(to: NSPoint(x: x0 + step * CGFloat(i), y: box.minY + gh * CGFloat(min(1, max(0, v))))) }
            path.line(to: NSPoint(x: box.maxX, y: box.minY))
            path.close()
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(roundedRect: box, xRadius: 2.5, yRadius: 2.5).addClip()
            tint.setFill()
            path.fill()
            NSGraphicsContext.restoreGraphicsState()
        }))
    } else if style.hasPrefix("bar") {
        let w: CGFloat = 6, bh: CGFloat = 15
        parts.append((w, { x in
            let box = NSRect(x: x, y: (h - bh) / 2, width: w, height: bh)
            NSColor.labelColor.withAlphaComponent(0.15).setFill()
            NSBezierPath(roundedRect: box, xRadius: 1.5, yRadius: 1.5).fill()
            tint.setFill()
            NSBezierPath(roundedRect: NSRect(x: x, y: box.minY, width: w, height: bh * CGFloat(min(1, pct / 100))), xRadius: 1.5, yRadius: 1.5).fill()
        }))
    }

    if style.hasSuffix("value") || style == "value" {
        let str = valueText(m, choice, s)
        let valueColor: NSColor = alert ? m.alertColor : .labelColor
        // fixed width per kind of value, so the item doesn't jiggle as digits change
        let tmpl = str.contains("\n") ? "W 88.8M" : str.hasSuffix("%") ? "100%" : choice == "load" ? "88.88" : "88.8G"
        if str.contains("\n") || label == "stacked" {
            let lines = str.contains("\n") ? str.components(separatedBy: "\n") : [m.short, str]
            let top = text(lines[0], 9, label == "stacked" && !str.contains("\n") ? .semibold : .medium,
                           str.contains("\n") ? valueColor : .secondaryLabelColor)
            let bottom = text(lines[1], 9, .medium, valueColor)
            let w = max(top.size().width, bottom.size().width, text(tmpl, 9, .medium, .labelColor).size().width)
            parts.append((ceil(w), { x in
                top.draw(at: NSPoint(x: x + w - top.size().width, y: h / 2 - 0.5))
                bottom.draw(at: NSPoint(x: x + w - bottom.size().width, y: h / 2 - bottom.size().height + 1))
            }))
        } else {
            let t = text(str, 12, .medium, valueColor)
            let w = ceil(max(t.size().width, text(tmpl, 12, .medium, .labelColor).size().width))
            parts.append((w, { x in t.draw(at: NSPoint(x: x + w - t.size().width, y: (h - t.size().height) / 2)) }))
        }
    }

    if parts.isEmpty {  // label "none" + graph-less style can't happen, but never draw an empty item
        let t = text(m.short, 10, .semibold, .labelColor)
        parts.append((t.size().width, { x in t.draw(at: NSPoint(x: x, y: (h - t.size().height) / 2)) }))
    }
    let width = ceil(parts.map(\.w).reduce(0, +) + gap * CGFloat(parts.count - 1))
    let img = NSImage(size: NSSize(width: width, height: h), flipped: false) { _ in
        var x: CGFloat = 0
        for p in parts { p.draw(x); x += p.w + gap }
        return true
    }
    img.accessibilityDescription = "\(m.title) \(valueText(m, choice, s))"
    return img
}

// MARK: - Status items

final class StatsItems: NSObject, NSMenuDelegate {
    private var menus: [NSMenu: Metric] = [:]
    let openSettings: () -> Void

    init(openSettings: @escaping () -> Void) {
        self.openSettings = openSettings
        super.init()
        Stats.shared.onUpdate = { [weak self] in self?.redraw() }
        for m in Metric.allCases {
            let menu = NSMenu()
            menu.delegate = self
            menus[menu] = m
            MenuBar.shared.register(BarItem(rawValue: m.rawValue)!, length: NSStatusItem.variableLength) { [weak self] it in
                it.menu = menu
                self?.redraw()
            }
        }
    }

    func redraw() {
        let st = Stats.shared
        for m in Metric.allCases {
            guard let it = MenuBar.shared[BarItem(rawValue: m.rawValue)!] else { continue }
            it.button?.image = statsImage(m, st.snap, st.history)
            it.button?.toolTip = "\(m.title): \(valueText(m, m.choices[0].key, st.snap))"
        }
    }

    func menuWillOpen(_ menu: NSMenu) { if let m = menus[menu] { Stats.shared.watch(m, true) } }
    func menuDidClose(_ menu: NSMenu) { if let m = menus[menu] { Stats.shared.watch(m, false) } }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard let m = menus[menu] else { return }
        menu.removeAllItems()
        let host = NSHostingView(rootView: StatsMenu(metric: m, stats: .shared))
        host.frame.size = host.fittingSize
        let mi = NSMenuItem()
        mi.view = host
        menu.addItem(mi)
        menu.addItem(.separator())
        let s = NSMenuItem(title: "\(m.title) Settings…", action: #selector(settings(_:)), keyEquivalent: "")
        s.target = self
        s.representedObject = m.rawValue
        menu.addItem(s)
        let am = NSMenuItem(title: "Open Activity Monitor", action: #selector(activityMonitor), keyEquivalent: "")
        am.target = self
        menu.addItem(am)
    }

    @objc func settings(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let m = Metric(rawValue: raw) {
            Prefs.d.set(m.page.rawValue, forKey: "settingsPage")
        }
        openSettings()
    }

    @objc func activityMonitor() {
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"),
                                           configuration: .init())
    }
}

extension Metric {
    var page: SettingsPage { SettingsPage.allCases.first { $0.metric == self }! }
    var swiftColor: Color { Color(nsColor: color) }
}

// MARK: - Shared pieces (dropdown + settings page)

/// Big number + one line of context for the top of the dropdown and the page.
func headline(_ m: Metric, _ s: Snapshot) -> (value: String, detail: String) {
    switch m {
    case .cpu: return ("\(Int(s.cpu.rounded()))%", "\(cpuName.isEmpty ? "CPU" : cpuName) · \(s.cores.count) cores")
    case .gpu: return ("\(Int(s.gpuUtil.rounded()))%", s.gpuName.isEmpty ? "GPU" : s.gpuName)
    case .memory: return ("\(Int(s.memPct.rounded()))%", "\(bytes(s.memUsed)) of \(bytes(s.memTotal)) used")
    case .disk:
        guard let r = s.root else { return ("–", "No volume") }
        return ("\(Int(s.diskPct.rounded()))%", "\(diskBytes(r.free)) free of \(diskBytes(r.total))")
    case .network:
        return ("↓ \(shortBytes(s.netIn))/s", "↑ \(shortBytes(s.netOut))/s" + (s.netIface.isEmpty ? " · offline" : " · \(s.netIface)") + (s.netIP.map { " · \($0)" } ?? ""))
    }
}

func details(_ m: Metric, _ s: Snapshot) -> [(String, String)] {
    func pct(_ v: Double) -> String { String(format: "%.1f%%", v) }
    func rate(_ v: Double) -> String { shortBytes(v) + "/s" }
    switch m {
    case .cpu:
        let e = s.cores.count - s.pCores
        return [("User", pct(s.cpuUser)), ("System", pct(s.cpuSys)), ("Idle", pct(max(0, 100 - s.cpu))),
                ("Load average", s.load.map { String(format: "%.2f", $0) }.joined(separator: "  ")),
                ("Cores", s.pCores > 0 && e > 0 ? "\(s.cores.count) (\(s.pCores) performance, \(e) efficiency)" : "\(s.cores.count)"),
                ("Uptime", duration(ProcessInfo.processInfo.systemUptime))]
    case .gpu:
        return [("Utilization", pct(s.gpuUtil)), ("Renderer", pct(s.gpuRenderer)), ("Tiler", pct(s.gpuTiler)),
                ("Memory in use", bytes(s.gpuMem)), ("Model", s.gpuName)]
    case .memory:
        return [("Pressure", s.pressureText), ("App memory", bytes(s.memApp)), ("Wired", bytes(s.memWired)),
                ("Compressed", bytes(s.memCompressed)), ("Cached files", bytes(s.memCached)),
                ("Swap used", "\(bytes(s.swapUsed)) of \(bytes(s.swapTotal))")]
    case .disk:
        return [("Read", rate(s.diskRead)), ("Write", rate(s.diskWrite)),
                ("Read since boot", diskBytes(Int64(s.diskReadTotal))), ("Written since boot", diskBytes(Int64(s.diskWriteTotal)))]
    case .network:
        return [("Download", rate(s.netIn)), ("Upload", rate(s.netOut)),
                ("Total down", diskBytes(Int64(s.netInTotal))), ("Total up", diskBytes(Int64(s.netOutTotal))),
                ("Interface", s.netIface.isEmpty ? "Offline" : s.netIface), ("IP address", s.netIP ?? "–"), ("Router", s.netRouter ?? "–")]
    }
}

func procValue(_ m: Metric, _ p: Proc) -> String {
    switch m {
    case .cpu: return String(format: "%.1f%%", p.cpu)
    case .gpu: return String(format: "%.1f%%", p.gpu)
    case .memory: return bytes(p.mem)
    case .disk: return "↓\(shortBytes(p.read))  ↑\(shortBytes(p.write))"
    case .network: return "↓\(shortBytes(p.netIn))  ↑\(shortBytes(p.netOut))"
    }
}

struct ProcRow: View {
    let metric: Metric
    let proc: Proc?
    var body: some View {
        HStack(spacing: 6) {
            if let proc, let icon = NSRunningApplication(processIdentifier: proc.pid)?.icon {
                Image(nsImage: icon).resizable().frame(width: 16, height: 16)
            } else {
                Image(systemName: "gearshape").foregroundStyle(.secondary).frame(width: 16, height: 16)
            }
            Text(proc?.name ?? "–").lineLimit(1).truncationMode(.middle)
            Spacer()
            Text(proc.map { procValue(metric, $0) } ?? "").monospacedDigit().foregroundStyle(.secondary)
        }
        .font(.system(size: 12))
        .frame(height: 18)
        .opacity(proc == nil ? 0.4 : 1)
    }
}

struct ChartPoint: Identifiable {
    let t: Date, v: Double, series: String, run: Int
    var line: String { "\(series) \(run)" }  // one line per uninterrupted run, so gaps stay empty
    var id: String { "\(series)\(t.timeIntervalSinceReferenceDate)" }
}

struct StatsChart: View {
    let metric: Metric
    let samples: [Sample]
    let range: TimeInterval
    var height: CGFloat = 160
    var axes = true

    var series: [String] {
        switch metric {
        case .cpu: return ["System", "User"]
        case .gpu: return ["GPU"]
        case .memory: return ["Used"]
        case .disk: return ["Read", "Write"]
        case .network: return ["Download", "Upload"]
        }
    }

    var points: [ChartPoint] {
        let cut = Date().addingTimeInterval(-range)
        // A run ends where the metric wasn't read, or where nothing was sampled for a while (30 s+ so timer jitter or a
        // changed interval doesn't split it).
        let gap = max(30, Stats.intervalPref * 3)
        var recent: [(s: Sample, run: Int)] = [], run = 0, last: Date?
        for s in samples where s.t >= cut {
            guard s.on.contains(metric) else { last = nil; continue }
            if last.map({ s.t.timeIntervalSince($0) > gap }) ?? true { run += 1 }
            last = s.t
            recent.append((s, run))
        }
        // ponytail: plot at most ~300 samples; Charts gets slow redrawing thousands every tick
        let stride = max(1, recent.count / 300)
        return Swift.stride(from: 0, to: recent.count, by: stride).flatMap { i -> [ChartPoint] in
            let (s, run) = recent[i]
            switch metric {
            case .cpu: return [ChartPoint(t: s.t, v: s.cpuSys, series: "System", run: run), ChartPoint(t: s.t, v: s.cpuUser, series: "User", run: run)]
            case .gpu: return [ChartPoint(t: s.t, v: s.gpu, series: "GPU", run: run)]
            case .memory: return [ChartPoint(t: s.t, v: s.mem, series: "Used", run: run)]
            case .disk: return [ChartPoint(t: s.t, v: s.read, series: "Read", run: run), ChartPoint(t: s.t, v: s.write, series: "Write", run: run)]
            case .network: return [ChartPoint(t: s.t, v: s.netIn, series: "Download", run: run), ChartPoint(t: s.t, v: s.netOut, series: "Upload", run: run)]
            }
        }
    }

    var body: some View {
        let c = metric.swiftColor, now = Date()
        Chart(points) { p in
            if metric.isRate {
                LineMark(x: .value("Time", p.t), y: .value("Bytes/s", p.v), series: .value("Run", p.line))
                    .foregroundStyle(by: .value("Series", p.series))
                    .interpolationMethod(.monotone)
            } else {
                AreaMark(x: .value("Time", p.t), y: .value("%", p.v), series: .value("Run", p.line), stacking: .standard)
                    .foregroundStyle(by: .value("Series", p.series))
                    .interpolationMethod(.monotone)
            }
        }
        .chartForegroundStyleScale(domain: series, range: series.count == 2 ? [c.opacity(metric.isRate ? 1 : 0.5), metric.isRate ? Color.secondary : c] : [c.opacity(0.75)])
        .chartXScale(domain: now.addingTimeInterval(-range)...now)
        .modifier(PercentDomain(on: !metric.isRate))
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { v in
                AxisGridLine()
                AxisValueLabel {
                    if let d = v.as(Double.self) { Text(metric.isRate ? shortBytes(d) + "/s" : "\(Int(d))%") }
                }
            }
        }
        .chartXAxis(axes ? .automatic : .hidden)
        .chartLegend(series.count > 1 && axes ? .visible : .hidden)
        .frame(height: height)
    }
}

/// Percent charts always span 0–100.
struct PercentDomain: ViewModifier {
    let on: Bool
    func body(content: Content) -> some View {
        if on { content.chartYScale(domain: 0...100) } else { content }
    }
}

// MARK: - Dropdown

struct StatsMenu: View {
    let metric: Metric
    @ObservedObject var stats: Stats

    var body: some View {
        let s = stats.snap, head = headline(metric, s)
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Label(metric.title, systemImage: metric.icon).font(.system(size: 13, weight: .bold))
                Spacer()
                Text(head.value).font(.system(size: 15, weight: .semibold)).monospacedDigit()
            }
            Text(head.detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            StatsChart(metric: metric, samples: stats.history, range: 120, height: 64, axes: false)
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) {
                let d = Array(details(metric, s).prefix(4))
                ForEach(0..<2, id: \.self) { r in
                    GridRow {
                        ForEach(0..<2, id: \.self) { c in
                            let i = r * 2 + c
                            if i < d.count {
                                Text(d[i].0).foregroundStyle(.secondary)
                                Text(d[i].1).monospacedDigit().lineLimit(1)
                            }
                        }
                    }
                }
            }
            .font(.system(size: 11))
            Divider()
            SectionHeader(title: "Top processes")
            let top = stats.top(metric, 5)
            VStack(spacing: 2) {
                ForEach(0..<5, id: \.self) { i in ProcRow(metric: metric, proc: i < top.count ? top[i] : nil) }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 6)
        .frame(width: menuWidth)
    }
}

// MARK: - Settings page (same layout for every metric)

struct StatsPage: View {
    let metric: Metric
    @ObservedObject private var stats = Stats.shared
    @AppStorage("stats.range") private var range = 300.0
    @AppStorage("stats.procCount") private var procCount = 8
    @AppStorage("stats.interval") private var interval = 2.0
    @AppStorage private var style: String
    @AppStorage private var label: String
    @AppStorage private var choice: String
    @AppStorage private var hex: String
    @AppStorage private var alert: Int
    @AppStorage private var alertHex: String
    @AppStorage private var tracked: Bool

    init(metric: Metric) {
        self.metric = metric
        _style = AppStorage(wrappedValue: "value", metric.key("style"))
        _label = AppStorage(wrappedValue: "icon", metric.key("label"))
        _choice = AppStorage(wrappedValue: metric.choices[0].key, metric.key("value"))
        _hex = AppStorage(wrappedValue: accentNS.hex, metric.key("color"))
        _alert = AppStorage(wrappedValue: 90, metric.key("alert"))
        _alertHex = AppStorage(wrappedValue: "#FF3B30", metric.key("alertColor"))
        _tracked = AppStorage(wrappedValue: true, metric.key("enabled"))
    }

    var body: some View {
        if tracked { trackedBody } else { Form { trackSection }.formStyle(.grouped) }
    }

    /// On/off for sampling this metric at all. Off also takes its icon out of the menu bar.
    var trackSection: some View {
        Section {
            Toggle("Track \(metric.title)", isOn: Binding(get: { tracked }, set: { on in
                tracked = on
                if !on { MenuBar.set(BarItem(rawValue: metric.rawValue)!, false) }
                stats.tick()
            }))
        } footer: {
            Text(tracked ? "Off stops measuring \(metric.title) and removes its menu bar item."
                         : "\(metric.title) isn't being measured.")
        }
    }

    var trackedBody: some View {
        let s = stats.snap, head = headline(metric, s)
        return Form {
            trackSection
            Section {
                HStack(alignment: .firstTextBaseline) {
                    Text(head.value).font(.system(size: 30, weight: .semibold)).monospacedDigit()
                    Text(head.detail).foregroundStyle(.secondary)
                    Spacer()
                    Picker("", selection: $range) {
                        ForEach(statsRanges, id: \.0) { Text($0.1).tag($0.0) }
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                }
                StatsChart(metric: metric, samples: stats.history, range: range, height: 170)
                    .padding(.vertical, 4)
            }
            Section("Details") {
                ForEach(details(metric, s), id: \.0) { d in
                    LabeledContent(d.0) {
                        Text(d.1).monospacedDigit()
                            .foregroundStyle(d.0 == "Pressure" && s.pressure > 1 ? (s.pressure >= 4 ? Color.red : Color.yellow) : Color.primary)
                    }
                }
            }
            if metric == .cpu { Section("Per core") { CoreBars(cores: s.cores, pCores: s.pCores, tint: metric.swiftColor) } }
            if metric == .disk {
                Section("Volumes") { ForEach(s.volumes, id: \.self) { v in VolumeRow(volume: v, tint: metric.swiftColor) } }
            }
            Section {
                let top = stats.top(metric, procCount)
                ForEach(0..<procCount, id: \.self) { i in ProcRow(metric: metric, proc: i < top.count ? top[i] : nil) }
            } header: {
                HStack {
                    Text("Top processes")
                    Spacer()
                    Picker("", selection: $procCount) { ForEach([5, 8, 12, 20], id: \.self) { Text("\($0)").tag($0) } }
                        .labelsHidden().fixedSize()
                }
            } footer: {
                if metric == .disk { Text("Per-process disk speed covers only your own processes.") }
                if metric == .network { Text("Counts Wi-Fi, Ethernet and cellular, not VPNs. Per-app speeds appear after a few seconds.") }
            }
            Section {
                BarToggle(item: BarItem(rawValue: metric.rawValue)!)
                Group {
                    LabeledContent("Preview") {
                        HStack(spacing: 0) {
                            Image(nsImage: statsImage(metric, s, stats.history))
                        }
                        .padding(.horizontal, 8).padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.08)))
                    }
                    Picker("Display", selection: $style) { ForEach(statsStyles, id: \.0) { Text($0.1).tag($0.0) } }
                    Picker("Label", selection: $label) { ForEach(statsLabels, id: \.0) { Text($0.1).tag($0.0) } }
                    Picker("Value", selection: $choice) { ForEach(metric.choices, id: \.key) { Text($0.label).tag($0.key) } }
                        .disabled(!style.contains("value"))
                    LabeledContent("Graph color") {
                        ColorPicker("", selection: hexBinding($hex, fallback: accentNS), supportsOpacity: false).labelsHidden()
                    }
                    HStack {
                        Toggle("Highlight above", isOn: Binding(get: { alert > 0 }, set: { alert = $0 ? 90 : 0 }))
                        Spacer()
                        if alert > 0 {
                            TextField("", value: $alert, format: .number).frame(width: 44).multilineTextAlignment(.trailing)
                                .onChange(of: alert) { v in if v > 100 || v < 0 { alert = min(100, max(1, v)) } }
                            Stepper("", value: $alert, in: 1...100, step: 5).labelsHidden()
                            Text("%")
                            ColorPicker("", selection: hexBinding($alertHex, fallback: .systemRed), supportsOpacity: false).labelsHidden()
                        }
                    }
                }
                Button("Reset \(metric.title) menu bar settings") { Metric.prefKeys.forEach { Prefs.d.removeObject(forKey: metric.key($0)) } }
            } header: { Text("Menu bar") } footer: {
                Text("Highlight colors the value and graph when \(metric == .disk ? "disk use" : "usage") reaches that %.")
            }
            Section {
                Picker("Update every", selection: $interval) { ForEach(statsIntervals, id: \.0) { Text($0.1).tag($0.0) } }
            } footer: { Text("Applies to CPU, GPU, Memory and Disk.") }
        }
        .formStyle(.grouped)
        .navigationTitle(metric.title)
        .onAppear { stats.tick() }  // the page is noticed via Stats.visiblePage, so a missed onDisappear can't leak
    }
}

struct CoreBars: View {
    let cores: [Double], pCores: Int, tint: Color
    var body: some View {
        HStack(alignment: .bottom, spacing: 3) {
                ForEach(Array(cores.enumerated()), id: \.offset) { i, v in
                    VStack(spacing: 2) {
                        ZStack(alignment: .bottom) {
                            RoundedRectangle(cornerRadius: 2).fill(Color.primary.opacity(0.1))
                            RoundedRectangle(cornerRadius: 2).fill(tint.opacity(i < pCores ? 1 : 0.55))
                                .frame(height: 50 * min(1, v / 100))
                        }
                        .frame(height: 50)
                        Text(i < pCores || pCores == 0 ? "P" : "E").font(.system(size: 8)).foregroundStyle(.secondary)
                    }
                    .help(String(format: "Core %d: %.0f%%", i + 1, v))
                }
        }
        .frame(height: 64)
        .padding(.vertical, 2)
    }
}

struct VolumeRow: View {
    let volume: Volume, tint: Color
    var body: some View {
        let used = Double(volume.total - volume.free) / Double(max(1, volume.total))
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label(volume.name, systemImage: "internaldrive")
                Spacer()
                Text("\(diskBytes(volume.free)) free of \(diskBytes(volume.total))").foregroundStyle(.secondary).monospacedDigit()
            }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.12))
                    Capsule().fill(tint).frame(width: max(6, g.size.width * used))
                }
            }
            .frame(height: 6)
        }
    }
}
