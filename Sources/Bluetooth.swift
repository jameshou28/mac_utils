import AppKit
import IOBluetooth
import SwiftUI

// Bluetooth menu bar item: power, paired devices (connect/disconnect), and device batteries
// (AirPods L/R/case, Magic Mouse/Keyboard/Trackpad). The list comes from `system_profiler SPBluetoothDataType -json`
// (~0.2 s, includes batteries); connecting goes through IOBluetooth.

// Private but stable since 10.x (blueutil uses the same pair).
@_silgen_name("IOBluetoothPreferenceGetControllerPowerState") func btPowerState() -> Int32
@_silgen_name("IOBluetoothPreferenceSetControllerPowerState") func btSetPowerState(_ on: Int32)

struct BTDevice: Identifiable, Equatable {
    var id: String { address }
    let name: String, address: String, kind: String, connected: Bool
    var batteries: [(label: String, pct: Int)] = []
    static func == (a: BTDevice, b: BTDevice) -> Bool {
        a.address == b.address && a.connected == b.connected && a.name == b.name && a.batteries.map(\.pct) == b.batteries.map(\.pct)
    }
    var lowest: Int? { batteries.map(\.pct).min() }
    var icon: String {
        let k = kind.lowercased(), n = name.lowercased()
        if n.contains("airpods max") { return "airpodsmax" }
        if n.contains("airpods pro") { return "airpodspro" }
        if n.contains("airpods") { return "airpods" }
        if k.contains("mouse") { return "magicmouse.fill" }
        if k.contains("keyboard") { return "keyboard.fill" }
        if k.contains("trackpad") { return "rectangle.and.hand.point.up.left.fill" }
        if k.contains("head") { return "headphones" }
        if k.contains("speaker") { return "hifispeaker.fill" }
        if n.contains("iphone") { return "iphone" }
        if n.contains("ipad") { return "ipad" }
        if k.contains("game") { return "gamecontroller.fill" }
        return "dot.radiowaves.left.and.right"
    }
}

/// system_profiler JSON → (power on, accessories: connected first, then by name, Continuity phones by name).
func parseBluetooth(_ data: Data) -> (on: Bool, devices: [BTDevice], phones: [String]) {
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let bt = (root["SPBluetoothDataType"] as? [[String: Any]])?.first else { return (false, [], []) }
    var phones: [String] = []
    let on = ((bt["controller_properties"] as? [String: Any])?["controller_state"] as? String) == "attrib_on"
    var out: [BTDevice] = []
    for (section, connected) in [("device_connected", true), ("device_not_connected", false)] {
        for entry in bt[section] as? [[String: Any]] ?? [] {
            for (name, v) in entry {
                // phones/Macs paired for Continuity or Hotspot have no device type; Apple's menu leaves them out too
                guard let p = v as? [String: Any], let addr = p["device_address"] as? String else { continue }
                guard let kind = p["device_minorType"] as? String else { phones.append(name); continue }
                var d = BTDevice(name: name, address: addr, kind: kind, connected: connected)
                for (k, label) in [("device_batteryLevelMain", ""), ("device_batteryLevelLeft", "L"), ("device_batteryLevelRight", "R"),
                                   ("device_batteryLevelCase", "Case"), ("device_batteryLevel", "")] {
                    if let s = p[k] as? String, let n = Int(s.replacingOccurrences(of: "%", with: "")) { d.batteries.append((label, n)) }
                }
                out.append(d)
            }
        }
    }
    return (on, out.sorted { ($0.connected ? 0 : 1, $0.name) < ($1.connected ? 0 : 1, $1.name) }, phones.sorted())
}

final class Bluetooth: ObservableObject {
    static let shared = Bluetooth()
    @Published private(set) var power = false
    @Published private(set) var devices: [BTDevice] = []
    @Published private(set) var phones: [String] = []  // Continuity phones (their Personal Hotspot shows in the Wi-Fi menu)
    @Published private(set) var busy: Set<String> = []  // addresses connecting/disconnecting; others stay clickable
    @Published private(set) var loaded = false
    @Published var error: String?
    /// Called with a device that just dropped under the low-battery line (the island shows a banner).
    var onLow: (BTDevice, Int) -> Void = { _, _ in }
    private var timer: Timer?, loading = false
    private var warned: Set<String> = []
    private lazy var menu = ViewMenu(page: .bluetooth) { AnyView(BluetoothMenu(bt: .shared)) }

    static var showLowest: Bool { Prefs.d.bool(forKey: "bt.lowest") }
    static var lowAlert: Int { Prefs.d.object(forKey: "bt.lowAlert") as? Int ?? 20 }  // 0 = off

    func registerMenuBar() {
        MenuBar.shared.register(.bluetooth, length: NSStatusItem.variableLength) { [weak self] it in
            guard let self else { return }
            it.menu = self.menu.menu
            self.menu.onOpen = { self.refresh() }
            self.start()
            self.updateIcon()
        }
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in self?.updateIcon() }
    }

    func start() {
        guard timer == nil else { return refresh() }
        let t = Timer(timeInterval: 60, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        refresh()
    }

    func refresh() {
        guard !loading else { return }
        loading = true
        DispatchQueue.global(qos: .userInitiated).async {
            let r = parseBluetooth(Data(output("/usr/sbin/system_profiler", ["SPBluetoothDataType", "-json"]).utf8))
            DispatchQueue.main.async {
                self.loading = false
                self.loaded = true
                self.power = r.on
                if r.devices != self.devices { self.devices = r.devices }
                if r.phones != self.phones { self.phones = r.phones }
                self.checkLow()
                self.updateIcon()
            }
        }
    }

    private func checkLow() {
        let line = Bluetooth.lowAlert
        guard line > 0 else { return }
        for d in devices where d.connected {
            guard let low = d.lowest else { continue }
            if low <= line, !warned.contains(d.address) { warned.insert(d.address); onLow(d, low) }
            if low > line + 5 { warned.remove(d.address) }  // charged again → warn next time
        }
    }

    func setPower(_ on: Bool) {
        btSetPowerState(on ? 1 : 0)
        power = on
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.refresh() }
    }

    func toggle(_ d: BTDevice) {
        guard !busy.contains(d.address), let dev = IOBluetoothDevice(addressString: d.address) else { return }
        busy.insert(d.address)
        error = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let r = d.connected ? dev.closeConnection() : dev.openConnection()
            DispatchQueue.main.async {
                self.busy.remove(d.address)
                if r != kIOReturnSuccess { self.error = "Couldn't \(d.connected ? "disconnect" : "connect") \(d.name)." }
                self.refresh()
            }
        }
    }

    private func updateIcon() {
        guard let btn = MenuBar.shared[.bluetooth]?.button else { return }
        let connected = devices.filter(\.connected)
        btn.image = NSImage(systemSymbolName: power ? "dot.radiowaves.left.and.right" : "dot.radiowaves.left.and.right.slash"
                            , accessibilityDescription: "Bluetooth")
        // ponytail: there's no "bluetooth" SF Symbol; the radio waves are the closest public one
        let low = connected.compactMap(\.lowest).min()
        btn.imagePosition = .imageLeft
        btn.title = Bluetooth.showLowest && low != nil ? " \(low!)%" : ""
        btn.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        btn.toolTip = !power ? "Bluetooth off" : connected.isEmpty ? "Bluetooth on · nothing connected"
            : connected.map { d in d.name + (d.lowest.map { " \($0)%" } ?? "") }.joined(separator: "\n")
    }
}

// MARK: - Views

struct BTBatteries: View {
    let d: BTDevice
    var body: some View {
        HStack(spacing: 8) {
            ForEach(Array(d.batteries.enumerated()), id: \.offset) { _, b in
                HStack(spacing: 3) {
                    Text((b.label.isEmpty ? "" : b.label + " ") + "\(b.pct)%").monospacedDigit()
                    Image(systemName: "battery.\([0, 25, 50, 75, 100].min { abs($0 - b.pct) < abs($1 - b.pct) }!)percent")
                        .foregroundStyle(b.pct <= 20 ? .red : .secondary)
                }
            }
        }
        .font(.system(size: 12)).foregroundStyle(.secondary)
    }
}

/// Same layout as Apple's Bluetooth menu: title + switch, divider, one list (connected first), battery on the right.
struct BluetoothMenu: View {
    @ObservedObject var bt: Bluetooth
    var width: CGFloat? = menuWidth  // nil = fill (settings page)

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text("Bluetooth").font(.system(size: 13, weight: .bold))
                Spacer()
                Toggle("", isOn: Binding(get: { bt.power }, set: { bt.setPower($0) })).toggleStyle(.switch).labelsHidden().controlSize(.small)
            }
            .padding(.horizontal, 8).padding(.vertical, 4)
            if bt.power {
                Divider().padding(.horizontal, 8).padding(.vertical, 3)
                ForEach(bt.devices) { d in row(d) }
                if bt.devices.isEmpty { Text("No paired devices").font(.system(size: 12)).foregroundStyle(.secondary).padding(8) }
            }
            if let e = bt.error { Text(e).font(.system(size: 11)).foregroundStyle(.red).padding(.horizontal, 8) }
        }
        .padding(.horizontal, 6).padding(.vertical, 4)
        .frame(width: width)
        .frame(maxWidth: width == nil ? .infinity : nil, alignment: .leading)
    }

    func row(_ d: BTDevice) -> some View {
        HoverRow(action: { bt.toggle(d) }) {
            HStack(spacing: 8) {
                Image(systemName: d.icon).font(.system(size: 12))
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(d.connected ? Color.white : Color.primary.opacity(0.12)))
                    .foregroundStyle(d.connected ? Color.accentColor : .primary)
                Text(d.name).font(.system(size: 13)).lineLimit(1)
                Spacer(minLength: 6)
                if bt.busy.contains(d.address) { ProgressView().controlSize(.mini) }
                else if d.connected, !d.batteries.isEmpty { BTBatteries(d: d) }
            }
        }
        .help(d.connected ? "Disconnect" : "Connect")
    }
}

struct BluetoothPage: View {
    @ObservedObject var bt = Bluetooth.shared
    @AppStorage("bt.lowest") private var lowest = false
    @AppStorage("bt.lowAlert") private var lowAlert = 20

    var body: some View {
        Form {
            Section { BluetoothMenu(bt: bt, width: nil) }
            Section {
                BarToggle(item: .bluetooth)
                Toggle("Show the lowest device battery next to the icon", isOn: $lowest)
                Picker("Low battery alert in the notch", selection: $lowAlert) {
                    Text("Off").tag(0)
                    ForEach([10, 15, 20, 30], id: \.self) { Text("At \($0)%").tag($0) }
                }
            } header: { Text("Menu bar") } footer: {
                Text("Batteries show for AirPods and Magic Mouse/Keyboard/Trackpad while connected. Click a device to connect or disconnect it.")
            }
        }
        .formStyle(.grouped)
        .onAppear { bt.start() }
    }
}
