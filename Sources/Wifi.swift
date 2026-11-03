import AppKit
import CoreLocation
import CoreWLAN
import Combine
import SwiftUI
import SystemConfiguration

// Wi-Fi switcher (CoreWLAN). macOS hides network names unless the app has Location access.
// One WifiView, shown in Settings › Wi-Fi, an optional menu bar icon, the island and the quick panel.

struct WifiNet: Identifiable, Equatable {
    var id: String { ssid }
    let ssid: String, rssi: Int, secure: Bool, known: Bool
}

/// IPv4 address of an interface ("en0"), nil if none.
func ipv4(_ ifname: String) -> String? {
    var head: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&head) == 0 else { return nil }
    defer { freeifaddrs(head) }
    var p = head
    while let a = p?.pointee {
        defer { p = a.ifa_next }
        guard String(cString: a.ifa_name) == ifname, let sa = a.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
            return String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
    }
    return nil
}

/// Default IPv4 router from the system configuration store.
func defaultRouter() -> String? {
    guard let store = SCDynamicStoreCreate(nil, "MenubarAI" as CFString, nil, nil) else { return nil }
    return (SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any])?["Router"] as? String
}

/// Connection details shown under the network list.
struct WifiDetails: Equatable { var ip: String?, router: String?, noise = 0, txRate = 0.0, channel = "" }

/// Hotspot fallback: join `hotspot` when Wi-Fi is on but disconnected while an agent session is working.
func shouldJoinHotspot(enabled: Bool, power: Bool, connected: Bool, agentActive: Bool, hotspot: String) -> Bool {
    enabled && power && !connected && agentActive && !hotspot.trimmingCharacters(in: .whitespaces).isEmpty
}

/// 0–3 signal bars from RSSI (dBm).
func wifiBars(_ rssi: Int) -> Int { rssi >= -55 ? 3 : rssi >= -67 ? 2 : rssi >= -80 ? 1 : 0 }

/// Strongest entry per name, current first, then known, then by signal.
func wifiList(_ raw: [WifiNet], current: String?) -> [WifiNet] {
    var best: [String: WifiNet] = [:]
    for n in raw where !n.ssid.isEmpty { if (best[n.ssid]?.rssi ?? -999) < n.rssi { best[n.ssid] = n } }
    return best.values.sorted {
        ($0.ssid == current ? 0 : 1, $0.known ? 0 : 1, -$0.rssi) < ($1.ssid == current ? 0 : 1, $1.known ? 0 : 1, -$1.rssi)
    }
}

final class Wifi: NSObject, ObservableObject, CLLocationManagerDelegate, CWEventDelegate {
    static let shared = Wifi()
    @Published private(set) var current: String?
    @Published private(set) var rssi = 0
    @Published private(set) var power = false
    @Published private(set) var networks: [WifiNet] = []
    @Published private(set) var scanning = false
    @Published private(set) var joining: String?
    @Published var needsPassword: String?
    @Published var error: String?
    @Published private(set) var location: CLAuthorizationStatus = .notDetermined
    @Published private(set) var details = WifiDetails()

    private let client = CWWiFiClient.shared()
    private let lm = CLLocationManager()
    private var raw: [String: CWNetwork] = [:]
    private var started = false
    private var iface: CWInterface? { client.interface() }

    func start() {
        guard !started else { return refresh() }
        started = true
        lm.delegate = self
        location = lm.authorizationStatus
        client.delegate = self
        for e in [CWEventType.ssidDidChange, .powerDidChange, .linkDidChange] { try? client.startMonitoringEvent(with: e) }
        refresh()
        scan()
    }

    func requestLocation() {
        if lm.authorizationStatus == .notDetermined { lm.requestWhenInUseAuthorization() }
        else { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices")!) }
    }
    func locationManagerDidChangeAuthorization(_ m: CLLocationManager) {
        location = m.authorizationStatus
        refresh(); scan()
    }

    func refresh() {
        let i = iface
        current = i?.ssid()
        rssi = i?.rssiValue() ?? 0
        power = i?.powerOn() ?? false
        var d = WifiDetails()
        if let i, rssi != 0 {
            d.ip = i.interfaceName.flatMap(ipv4)
            d.router = defaultRouter()
            d.noise = i.noiseMeasurement()
            d.txRate = i.transmitRate()
            if let c = i.wlanChannel() {
                let band = c.channelBand == .band2GHz ? "2.4 GHz" : c.channelBand == .band5GHz ? "5 GHz" : c.channelBand == .band6GHz ? "6 GHz" : ""
                d.channel = "\(c.channelNumber)\(band.isEmpty ? "" : " · " + band)"
            }
        }
        if d != details { details = d }
        updateIcon()
    }

    func scan(then done: (() -> Void)? = nil) {
        guard let i = iface, i.powerOn(), !scanning else { return }
        scanning = true
        let known = Set((i.configuration()?.networkProfiles.array as? [CWNetworkProfile] ?? []).compactMap(\.ssid))
        DispatchQueue.global(qos: .userInitiated).async {
            let found = (try? i.scanForNetworks(withName: nil)) ?? []
            DispatchQueue.main.async {
                self.scanning = false
                self.raw = Dictionary(found.compactMap { n in n.ssid.map { ($0, n) } }, uniquingKeysWith: { $0.rssiValue >= $1.rssiValue ? $0 : $1 })
                let nets = found.compactMap { n -> WifiNet? in
                    guard let s = n.ssid else { return nil }
                    return WifiNet(ssid: s, rssi: n.rssiValue, secure: !n.supportsSecurity(.none), known: known.contains(s))
                }
                self.networks = wifiList(nets, current: self.current)
                done?()
            }
        }
    }

    func setPower(_ on: Bool) {
        do { try iface?.setPower(on) } catch { self.error = error.localizedDescription }
        refresh()
        if on { DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.scan() } }
    }

    /// Known or open networks join straight away; otherwise (or if that fails) ask for the password.
    /// `fromMenu`: there's no inline field, so ask for a password in a dialog.
    func join(_ n: WifiNet, password: String? = nil, fromMenu: Bool = false) {
        guard let i = iface, let net = raw[n.ssid] else { return joinNamed(n.ssid, fromMenu: fromMenu) }
        if n.secure && !n.known && password == nil {
            needsPassword = n.ssid
            if fromMenu { askPassword(n) }
            return
        }
        joining = n.ssid
        error = nil
        DispatchQueue.global(qos: .userInitiated).async {
            var err: Error?
            do { try i.associate(to: net, password: password) } catch { err = error }
            DispatchQueue.main.async {
                if self.joining == n.ssid { self.joining = nil }  // a later click may already be joining another network
                if let err {
                    if n.secure { self.needsPassword = n.ssid; if fromMenu { self.askPassword(n) } }
                    self.error = "Couldn't join \(n.ssid): \(err.localizedDescription)"
                } else { self.needsPassword = nil }
                self.refresh()
                self.networks = wifiList(self.networks, current: self.current)
            }
        }
    }

    /// Network that wasn't in the last scan (e.g. an iPhone hotspot that only broadcasts on demand): look for it, then join.
    func joinNamed(_ ssid: String, fromMenu: Bool = false) {
        guard let i = iface else { return }
        joining = ssid
        error = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let found = (try? i.scanForNetworks(withName: ssid))?.max { $0.rssiValue < $1.rssiValue }
            DispatchQueue.main.async {
                guard let found else {
                    if self.joining == ssid { self.joining = nil }
                    self.error = "\(ssid) isn't broadcasting. Open Settings › Personal Hotspot on the phone, then try again."
                    if fromMenu { IslandState.shared.show(IslandBanner(icon: "personalhotspot", tint: .orange, title: "\(ssid) not found",
                                                                        subtitle: "Open Personal Hotspot on the phone, then try again")) }
                    return
                }
                self.raw[ssid] = found
                let known = Set(self.knownNetworks)
                self.join(WifiNet(ssid: ssid, rssi: found.rssiValue, secure: !found.supportsSecurity(.none), known: known.contains(ssid)), fromMenu: fromMenu)
            }
        }
    }

    /// Dialog with a password field (used from the menu, which can't hold a text field).
    func askPassword(_ n: WifiNet) {
        DispatchQueue.main.async {
            let a = NSAlert()
            a.messageText = "Enter the password for “\(n.ssid)”"
            a.addButton(withTitle: "Join")
            a.addButton(withTitle: "Cancel")
            let f = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
            a.accessoryView = f
            a.window.initialFirstResponder = f
            NSApp.activate(ignoringOtherApps: true)
            if a.runModal() == .alertFirstButtonReturn, !f.stringValue.isEmpty { self.join(n, password: f.stringValue, fromMenu: true) }
            else { self.needsPassword = nil }
        }
    }

    // CWEventDelegate (called off the main thread)
    func ssidDidChangeForWiFiInterface(withName interfaceName: String) { DispatchQueue.main.async { self.refresh() } }
    func powerStateDidChangeForWiFiInterface(withName interfaceName: String) { DispatchQueue.main.async { self.refresh() } }
    func linkDidChangeForWiFiInterface(withName interfaceName: String) { DispatchQueue.main.async { self.refresh(); self.checkHotspot() } }

    // MARK: hotspot fallback (Settings › Wi-Fi only)

    static var hotspotOn: Bool { Prefs.d.bool(forKey: "wifi.hotspot.auto") }
    static var hotspotName: String { Prefs.d.string(forKey: "wifi.hotspot.name") ?? "" }
    private var hotspotTry: DispatchWorkItem?
    var knownNetworks: [String] { (iface?.configuration()?.networkProfiles.array as? [CWNetworkProfile] ?? []).compactMap(\.ssid) }

    /// Called when the link changes: wait 5 s for Wi-Fi to come back by itself, then try the hotspot (4 tries, 15 s apart).
    func checkHotspot(attempt: Int = 0) {
        hotspotTry?.cancel()
        guard Wifi.hotspotOn, current == nil, power else { return }
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.refresh()
            let agents = readSessions().contains { $0.status == "busy" || $0.status == "waiting" }
            guard shouldJoinHotspot(enabled: Wifi.hotspotOn, power: self.power, connected: self.current != nil || self.rssi != 0,
                                    agentActive: agents, hotspot: Wifi.hotspotName) else { return }
            let name = Wifi.hotspotName
            self.scan {
                if let n = self.networks.first(where: { $0.ssid == name }) {
                    self.join(n)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                        if self.current == name || self.rssi != 0 {
                            IslandState.shared.show(IslandBanner(icon: "personalhotspot", tint: .green, title: "Switched to \(name)",
                                                                 subtitle: "Wi-Fi dropped while an agent was working"))
                        } else if attempt < 3 { self.checkHotspot(attempt: attempt + 1) }
                    }
                } else if attempt < 3 { self.checkHotspot(attempt: attempt + 1) }
            }
        }
        hotspotTry = w
        DispatchQueue.main.asyncAfter(deadline: .now() + (attempt == 0 ? 5 : 15), execute: w)
    }

    // MARK: menu (Apple's layout) + optional menu bar icon

    private lazy var menu = WifiMenu(wifi: self)
    /// Opens the Wi-Fi menu under the icon, or at the pointer (quick panel tile, or the icon is hidden).
    func togglePanel() {
        if let b = item?.button, b.window != nil { return b.performClick(nil) }
        menu.menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    private var item: NSStatusItem? { MenuBar.shared[.wifi] }
    func registerMenuBar() {
        MenuBar.shared.register(.wifi) { [weak self] it in
            guard let self else { return }
            it.menu = self.menu.menu
            self.start()
            self.updateIcon()
        }
    }
    private func updateIcon() {
        let name = !power ? "wifi.slash" : current == nil ? "wifi.exclamationmark" : "wifi"
        item?.button?.image = NSImage(systemSymbolName: name, accessibilityDescription: "Wi-Fi")
        item?.button?.toolTip = current ?? (power ? "Not connected" : "Wi-Fi off")
    }
}

// MARK: - Menu

/// Apple's sections: Personal Hotspot (Continuity phones + the auto-hotspot name), Known Networks, Other Networks.
struct WifiSections: Equatable { var hotspots: [String], known: [WifiNet], other: [WifiNet] }
func wifiSections(_ nets: [WifiNet], current: String?, currentRSSI: Int, phones: [String], hotspotPref: String) -> WifiSections {
    var hot: [String] = []
    for n in phones + [hotspotPref.trimmingCharacters(in: .whitespaces)] where !n.isEmpty && !hot.contains(n) { hot.append(n) }
    var nets = nets.filter { !hot.contains($0.ssid) }
    if let c = current, !hot.contains(c), !nets.contains(where: { $0.ssid == c }) {
        nets.insert(WifiNet(ssid: c, rssi: currentRSSI, secure: true, known: true), at: 0)  // connected but not in the last scan
    }
    return WifiSections(hotspots: hot, known: nets.filter { $0.known || $0.ssid == current }, other: nets.filter { !$0.known && $0.ssid != current })
}

/// Native NSMenu like Apple's: header with the switch, section headers, a real "Other Networks" submenu, "Wi-Fi Settings…".
/// Rebuilt when it opens and again when a scan finishes while it's open.
final class WifiMenu: NSObject, NSMenuDelegate {
    let menu = NSMenu(), other = NSMenu()
    let wifi: Wifi
    private var open = false
    private var bag: [NSObjectProtocol] = []
    private var sub: Any?

    init(wifi: Wifi) {
        self.wifi = wifi
        super.init()
        menu.delegate = self
        sub = wifi.objectWillChange.sink { [weak self] in DispatchQueue.main.async { if self?.open == true { self?.build() } } }
    }

    func menuWillOpen(_ m: NSMenu) {
        guard m === menu else { return }
        open = true
        wifi.start(); wifi.scan()
        Bluetooth.shared.refresh()
        build()
    }
    func menuDidClose(_ m: NSMenu) { if m === menu { open = false } }

    private var lastKey = ""
    func build() {
        let sec = wifiSections(wifi.networks, current: wifi.current, currentRSSI: wifi.rssi, phones: Bluetooth.shared.phones, hotspotPref: Wifi.hotspotName)
        // rebuilding the items while the menu is open flickers; only do it when what's shown changed
        let key = "\(wifi.power)|\(wifi.current ?? "")|\(wifi.joining ?? "")|\(wifi.error ?? "")|\(wifi.location.rawValue)|" + (sec.hotspots + (sec.known + sec.other).map { "\($0.ssid)\(wifiBars($0.rssi))" }).joined(separator: ",")
        guard key != lastKey || menu.items.isEmpty else { return }
        lastKey = key
        menu.removeAllItems()
        menu.addItem(view(WifiMenuHeader(wifi: wifi)))
        if wifi.power {
            if wifi.location != .authorized && wifi.location != .authorizedAlways {
                menu.addItem(view(HStack {
                    Text("Network names need Location access.").font(.system(size: 11)).foregroundStyle(.secondary)
                    Spacer()
                    Button("Allow…") { self.wifi.requestLocation() }.controlSize(.small)
                }.padding(.horizontal, 14)))
            }
            if let e = wifi.error { menu.addItem(view(Text(e).font(.system(size: 11)).foregroundStyle(.red).padding(.horizontal, 14).fixedSize(horizontal: false, vertical: true))) }
            if !sec.hotspots.isEmpty {
                menu.addItem(.separator())
                menu.addItem(.sectionHeader(title: "Personal Hotspot"))
                for h in sec.hotspots {
                    let n = wifi.networks.first { $0.ssid == h }
                    menu.addItem(view(WifiMenuRow(wifi: wifi, ssid: h, rssi: n?.rssi, secure: false, hotspot: true) { [weak self] in self?.pick(h, n) }))
                }
            }
            if !sec.known.isEmpty {
                menu.addItem(.separator())
                menu.addItem(.sectionHeader(title: "Known Networks"))
                for n in sec.known { menu.addItem(view(WifiMenuRow(wifi: wifi, ssid: n.ssid, rssi: n.rssi, secure: n.secure, hotspot: false) { [weak self] in self?.pick(n.ssid, n) })) }
            }
            menu.addItem(.separator())
            other.removeAllItems()
            for n in sec.other { other.addItem(view(WifiMenuRow(wifi: wifi, ssid: n.ssid, rssi: n.rssi, secure: n.secure, hotspot: false) { [weak self] in self?.pick(n.ssid, n) })) }
            if sec.other.isEmpty { other.addItem(NSMenuItem(title: wifi.scanning ? "Scanning…" : "No other networks", action: nil, keyEquivalent: "")) }
            let o = NSMenuItem(title: "Other Networks", action: nil, keyEquivalent: "")
            o.submenu = other
            menu.addItem(o)
        }
        menu.addItem(.separator())
        let s = NSMenuItem(title: "Wi-Fi Settings…", action: #selector(settings), keyEquivalent: "")
        s.target = self
        menu.addItem(s)
    }

    /// Closes the menu like Apple's does, then joins (asking for a password in a dialog when needed).
    private func pick(_ ssid: String, _ n: WifiNet?) {
        guard ssid != wifi.current else { return }
        menu.cancelTracking()
        if let n { wifi.join(n, fromMenu: true) } else { wifi.joinNamed(ssid, fromMenu: true) }
    }

    @objc func settings() { openSettingsPage(.wifi) }

    private func view<V: View>(_ v: V) -> NSMenuItem {
        let host = NSHostingView(rootView: v.padding(.horizontal, 6).frame(width: menuWidth, alignment: .leading))
        host.frame.size = host.fittingSize
        let mi = NSMenuItem()
        mi.view = host
        return mi
    }
}

struct WifiMenuHeader: View {
    @ObservedObject var wifi: Wifi
    var body: some View {
        HStack {
            Text("Wi-Fi").font(.system(size: 13, weight: .bold))
            Spacer()
            if wifi.scanning { ProgressView().controlSize(.mini) }
            Toggle("", isOn: Binding(get: { wifi.power }, set: { wifi.setPower($0) })).toggleStyle(.switch).labelsHidden().controlSize(.small)
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
    }
}

struct WifiMenuRow: View {
    @ObservedObject var wifi: Wifi
    let ssid: String, rssi: Int?, secure: Bool, hotspot: Bool
    let action: () -> Void
    var body: some View {
        let on = ssid == wifi.current
        HoverRow(action: action) {
            HStack(spacing: 8) {
                Group {
                    if hotspot { Image(systemName: "personalhotspot") }
                    else { Image(systemName: "wifi", variableValue: Double(wifiBars(rssi ?? -90)) / 3) }
                }
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 26, height: 26)
                .background(Circle().fill(on ? Color.accentColor : Color.primary.opacity(0.12)))
                .foregroundStyle(on ? Color.white : .primary)
                Text(ssid).font(.system(size: 13)).lineLimit(1)
                Spacer(minLength: 6)
                if wifi.joining == ssid { ProgressView().controlSize(.mini) }
                else if hotspot, let rssi { WifiBars(rssi: rssi).font(.system(size: 11)).foregroundStyle(.secondary) }
                if secure { Image(systemName: "lock.fill").font(.system(size: 11)).foregroundStyle(.secondary) }
            }
        }
    }
}

// MARK: - View

struct WifiBars: View {
    let rssi: Int
    var body: some View {
        let b = wifiBars(rssi)
        Image(systemName: "wifi", variableValue: Double(b) / 3).symbolRenderingMode(.hierarchical)
    }
}

struct WifiView: View {
    @ObservedObject var wifi: Wifi
    var compact = false
    @State private var password = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: wifi.power ? "wifi" : "wifi.slash").font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(wifi.power ? Color.accentColor : .secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Wi-Fi").font(.system(size: 13, weight: .bold))
                    Text(status).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if wifi.scanning { ProgressView().controlSize(.small) }
                else { Button { wifi.scan() } label: { Image(systemName: "arrow.clockwise") }.buttonStyle(.plain).foregroundStyle(.secondary).help("Scan again") }
                Toggle("", isOn: Binding(get: { wifi.power }, set: { wifi.setPower($0) })).toggleStyle(.switch).labelsHidden().controlSize(.small)
            }
            if wifi.location != .authorized && wifi.location != .authorizedAlways {
                HStack {
                    Text("Network names need Location access.").font(.system(size: 11)).foregroundStyle(.secondary)
                    Spacer()
                    Button("Allow…") { wifi.requestLocation() }.controlSize(.small)
                }
            }
            if let e = wifi.error { Text(e).font(.system(size: 11)).foregroundStyle(.red).lineLimit(2) }
            if wifi.power, wifi.rssi != 0 { detailsView }
            if wifi.power {
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(wifi.networks) { n in row(n) }
                        if wifi.networks.isEmpty && !wifi.scanning {
                            Text("No networks found").font(.system(size: 12)).foregroundStyle(.secondary).padding(.vertical, 12)
                        }
                    }
                }
            }
        }
        .onAppear { wifi.start() }
    }

    var detailsView: some View {
        let d = wifi.details
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text("IP \(d.ip ?? "–")").textSelection(.enabled)
                if let ip = d.ip {
                    Button { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(ip, forType: .string) } label: {
                        Image(systemName: "doc.on.doc")
                    }.buttonStyle(.plain).foregroundStyle(.secondary).help("Copy IP address")
                }
                Spacer()
                Text("Router \(d.router ?? "–")")
            }
            HStack {
                Text("Signal \(wifi.rssi) dBm · Noise \(d.noise) dBm")
                Spacer()
                Text("\(Int(d.txRate)) Mbps\(d.channel.isEmpty ? "" : " · Ch " + d.channel)")
            }
        }
        .font(.system(size: 10)).foregroundStyle(.secondary).monospacedDigit()
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05)))
    }

    var status: String {
        if !wifi.power { return "Off" }
        guard let c = wifi.current else { return wifi.rssi != 0 ? "Connected · name hidden without Location" : "Not connected" }
        return "\(c) · \(["Weak", "Fair", "Good", "Excellent"][wifiBars(wifi.rssi)])"
    }

    func row(_ n: WifiNet) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HoverRow(action: { if n.ssid != wifi.current { wifi.join(n) } }) {
                HStack(spacing: 8) {
                    WifiBars(rssi: n.rssi).frame(width: 18)
                    Text(n.ssid).font(.system(size: 13, weight: n.ssid == wifi.current ? .semibold : .regular)).lineLimit(1)
                    Spacer()
                    if wifi.joining == n.ssid { ProgressView().controlSize(.mini) }
                    if n.ssid == wifi.current { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
                    if n.secure { Image(systemName: "lock.fill").font(.system(size: 10)).foregroundStyle(.secondary) }
                }
                .padding(.vertical, 2)
            }
            if wifi.needsPassword == n.ssid {
                HStack {
                    SecureField("Password", text: $password).textFieldStyle(.roundedBorder).onSubmit { submit(n) }
                    Button("Join") { submit(n) }.disabled(password.isEmpty)
                    Button { wifi.needsPassword = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
                }
                .padding(.horizontal, 8).padding(.bottom, 4)
            }
        }
    }

    func submit(_ n: WifiNet) { wifi.join(n, password: password); password = "" }
}

// MARK: - Settings page

struct WifiPage: View {
    @ObservedObject var wifi = Wifi.shared
    @AppStorage("wifi.hotspot.auto") private var hotspotAuto = false
    @AppStorage("wifi.hotspot.name") private var hotspotName = ""

    var body: some View {
        Form {
            Section { WifiView(wifi: wifi).frame(minHeight: 320) }
            Section {
                BarToggle(item: .wifi)
                TileToggle(title: "Show in the quick panel", tile: QuickTile.builtin(.wifi))
            } header: { Text("Where it shows") } footer: {
                Text("Both show this same list. The quick panel tile can also be managed in Settings › Quick Panel.")
            }
            Section {
                Toggle("Switch to my hotspot when Wi-Fi drops during an agent session", isOn: $hotspotAuto)
                HStack {
                    TextField("Hotspot name", text: $hotspotName, prompt: Text("e.g. James’s iPhone"))
                    Menu("Known") { ForEach(wifi.knownNetworks, id: \.self) { n in Button(n) { hotspotName = n } } }.fixedSize()
                }
                .disabled(!hotspotAuto)
            } header: { Text("Automatic hotspot") } footer: {
                Text("While a Claude Code session is working or waiting, losing Wi-Fi for 5 s makes MenubarAI join this network (tries 4 times). Your iPhone's hotspot has to be in range; joining once by hand first saves its password.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Wi-Fi")
    }
}
