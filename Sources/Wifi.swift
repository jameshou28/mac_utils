import AppKit
import CoreLocation
import CoreWLAN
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
    private var panel: FloatPanel?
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
    func join(_ n: WifiNet, password: String? = nil) {
        guard let i = iface, let net = raw[n.ssid] else { return }
        if n.secure && !n.known && password == nil { needsPassword = n.ssid; return }
        joining = n.ssid
        error = nil
        DispatchQueue.global(qos: .userInitiated).async {
            var err: Error?
            do { try i.associate(to: net, password: password) } catch { err = error }
            DispatchQueue.main.async {
                self.joining = nil
                if let err {
                    if n.secure { self.needsPassword = n.ssid }
                    self.error = "Couldn't join \(n.ssid): \(err.localizedDescription)"
                } else { self.needsPassword = nil }
                self.refresh()
                self.networks = wifiList(self.networks, current: self.current)
            }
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

    // MARK: panel + optional menu bar icon

    /// Floating panel with the list; under `anchor` (screen rect) when given, else top-centre.
    func togglePanel(below anchor: NSRect? = nil) {
        if panel?.isVisible == true { return panel!.hide() }
        start()
        scan()
        let p = panel ?? FloatPanel(size: NSSize(width: 320, height: 520), WifiView(wifi: self, compact: true).padding(12))
        panel = p
        p.show(below: anchor)
    }

    private var item: NSStatusItem? { MenuBar.shared[.wifi] }
    func registerMenuBar() {
        MenuBar.shared.register(.wifi) { [weak self] it in
            guard let self else { return }
            it.button?.target = self
            it.button?.action = #selector(self.clickItem)
            self.start()
            self.updateIcon()
        }
    }
    @objc private func clickItem() { togglePanel(below: anchorRect(item)) }
    private func updateIcon() {
        let name = !power ? "wifi.slash" : current == nil ? "wifi.exclamationmark" : "wifi"
        item?.button?.image = NSImage(systemSymbolName: name, accessibilityDescription: "Wi-Fi")
        item?.button?.toolTip = current ?? (power ? "Not connected" : "Wi-Fi off")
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
            Button { wifi.join(n) } label: {
                HStack(spacing: 8) {
                    WifiBars(rssi: n.rssi).frame(width: 18)
                    Text(n.ssid).font(.system(size: 13, weight: n.ssid == wifi.current ? .semibold : .regular)).lineLimit(1)
                    Spacer()
                    if wifi.joining == n.ssid { ProgressView().controlSize(.mini) }
                    if n.ssid == wifi.current { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
                    if n.secure { Image(systemName: "lock.fill").font(.system(size: 10)).foregroundStyle(.secondary) }
                }
                .padding(.horizontal, 8).padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 6).fill(n.ssid == wifi.current ? Color.primary.opacity(0.08) : .clear))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(n.ssid == wifi.current || wifi.joining != nil)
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
