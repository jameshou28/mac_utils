import AppKit
import ServiceManagement
import SwiftUI
import UserNotifications

// MARK: - Preferences (UserDefaults; SwiftUI reads the same keys via @AppStorage)

enum Prefs {
    static let d = UserDefaults.standard
    static let states: [(key: String, label: String, sym: String, hex: String)] = [
        ("waiting", "Needs you", "✳", "#FF3B30"),
        ("working", "Working", "✳", "#0A84FF"),
        ("idle", "Idle", "✳", "#CC6600"),
    ]
    static func symbol(_ k: String) -> String {
        let v = d.string(forKey: "sym.\(k)") ?? ""
        return v.isEmpty ? states.first { $0.key == k }!.sym : v
    }
    static func color(_ k: String) -> NSColor {
        NSColor(hex: d.string(forKey: "color.\(k)") ?? "") ?? NSColor(hex: states.first { $0.key == k }!.hex)!
    }
    static var style: String { d.string(forKey: "style") ?? "compact" }
    static let sources = ["Claude", "Codex"]
    /// Hidden providers aren't fetched or shown.
    static func shows(_ source: String) -> Bool { d.object(forKey: "show.\(source)") as? Bool ?? true }
    /// "Source|Limit" shown next to the symbol, "" = none. Falls back to the old on/off `showPercent` key.
    static var menuPercent: String {
        d.string(forKey: "menuPercent") ?? (d.object(forKey: "showPercent") as? Bool == false ? "" : "Claude|5-hour")
    }
    static let percentChoices = [("", "None")] + ["Claude|5-hour", "Claude|Weekly", "Codex|5-hour", "Codex|Weekly", "Codex|Monthly"]
        .map { ($0, $0.replacingOccurrences(of: "|", with: " · ")) }
    static var notifyDone: Bool { d.object(forKey: "notifyDone") as? Bool ?? true }
    static var notifyWaiting: Bool { d.object(forKey: "notifyWaiting") as? Bool ?? true }
    static var notifyStyle: String { d.string(forKey: "notifyStyle") ?? "notch" }
    /// How long notch banners stay up; 0 = until clicked.
    static var bannerSeconds: Double { d.object(forKey: "notify.bannerSecs") as? Double ?? 5 }
    static var muteWhenFocused: Bool { d.object(forKey: "muteWhenFocused") as? Bool ?? true }
}

enum AppearanceMode: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var name: NSAppearance.Name? {
        switch self {
        case .system: return nil
        case .light: return .aqua
        case .dark: return .darkAqua
        }
    }

    static func stored(_ raw: String?) -> AppearanceMode { raw.flatMap(AppearanceMode.init(rawValue:)) ?? .system }
}

/// Appearance for Mac Utils' own windows and menus. The island and Quick Panel stay dark.
enum AppAppearance {
    static let key = "appearance.mode"
    static var mode: AppearanceMode { .stored(Prefs.d.string(forKey: key)) }
    static var current: NSAppearance? { mode.name.flatMap(NSAppearance.init(named:)) }
    private static var last = mode
    private static var observer: NSObjectProtocol?

    static func start() {
        apply()
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { _ in
            let now = mode
            guard now != last else { return }
            last = now
            apply()
        }
    }

    static func apply() {
        let appearance = current
        NSApp.windows.filter(manages).forEach { $0.appearance = appearance }
        MenuBar.shared.applyAppearance()
    }

    /// Status-item windows stay in the menu bar's appearance; the island and Quick Panel are always dark.
    static func manages(_ window: NSWindow) -> Bool {
        if window is IslandPanel || window is RingPanel { return false }
        return window is NSPanel || window is KeyWindow || window.title == "Mac Utils Settings"
    }

    static func apply(to menu: NSMenu) {
        menu.appearance = current
        menu.items.compactMap(\.submenu).forEach { apply(to: $0) }
    }
}

extension NSColor {
    convenience init?(hex: String) {
        let h = hex.trimmingCharacters(in: CharacterSet(charactersIn: "# "))
        guard h.count == 6, let v = UInt32(h, radix: 16) else { return nil }
        self.init(srgbRed: CGFloat(v >> 16 & 0xFF) / 255, green: CGFloat(v >> 8 & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }
    var hex: String {
        let c = usingColorSpace(.sRGB) ?? self
        return String(format: "#%02X%02X%02X", Int((c.redComponent * 255).rounded()),
                      Int((c.greenComponent * 255).rounded()), Int((c.blueComponent * 255).rounded()))
    }
}

/// Usage color coding, editable in Settings > Dropdown. Default: normal text color,
/// yellow under 40% left, red under 20% left.
struct UsagePalette: Equatable {
    var normalHex = ""  // "" = system text color (white in dark mode)
    var warnLeft = 40, warnHex = "#FFCC00"
    var critLeft = 20, critHex = "#FF3B30"

    static let keys = ["usage.normal", "usage.warnLeft", "usage.warn", "usage.critLeft", "usage.crit"]
    static var current: UsagePalette {
        let d = Prefs.d, def = UsagePalette()
        return UsagePalette(normalHex: d.string(forKey: "usage.normal") ?? def.normalHex,
                            warnLeft: d.object(forKey: "usage.warnLeft") as? Int ?? def.warnLeft,
                            warnHex: d.string(forKey: "usage.warn") ?? def.warnHex,
                            critLeft: d.object(forKey: "usage.critLeft") as? Int ?? def.critLeft,
                            critHex: d.string(forKey: "usage.crit") ?? def.critHex)
    }
    func nsColor(used: Double) -> NSColor {
        let left = 100 - used
        if left < Double(critLeft) { return NSColor(hex: critHex) ?? .systemRed }
        if left < Double(warnLeft) { return NSColor(hex: warnHex) ?? .systemYellow }
        return NSColor(hex: normalHex) ?? .labelColor
    }
    func color(used: Double) -> Color { Color(nsColor: nsColor(used: used)) }
}

// MARK: - Dropdown pieces (used live in the menu and as the previews in Settings)

let menuWidth: CGFloat = 300

struct SectionHeader: View {
    let title: String
    var detail: String = ""
    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.system(size: 13, weight: .bold))
            Spacer()
            Text(detail).font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }
}

/// 10-segment bar for the compact layout (drawn, so every bar is the same width).
struct SegmentBar: View {
    let pct: Double
    var palette = UsagePalette.current
    var body: some View {
        let filled = min(10, max(0, Int((pct / 10).rounded())))
        HStack(spacing: 2) {
            ForEach(0..<10, id: \.self) { i in
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(i < filled ? palette.color(used: pct) : Color.primary.opacity(0.18))
                    .frame(width: 6, height: 9)
            }
        }
    }
}

struct UsageSection: View {
    let usage: Usage
    let style: String
    var now = Date()
    var palette = UsagePalette.current

    var body: some View {
        VStack(alignment: .leading, spacing: style == "full" ? 10 : 4) {
            SectionHeader(title: usage.source, detail: "updated \(duration(now.timeIntervalSince(usage.updated))) ago")
            ForEach(usage.limits, id: \.label) { l in
                if style == "full" { full(l) } else { compact(l) }
            }
        }
    }

    /// "3h 20m", or "reset" once the window has rolled over without fresh data.
    func resetText(_ l: Limit) -> String {
        l.resetsAt <= now ? "reset" : duration(l.resetsAt.timeIntervalSince(now))
    }

    func compact(_ l: Limit) -> some View {
        HStack(spacing: 8) {
            Text(l.label).frame(width: 64, alignment: .leading)
            SegmentBar(pct: l.pct, palette: palette)
            Text("\(Int(l.pct))%").foregroundStyle(palette.color(used: l.pct)).frame(width: 38, alignment: .trailing)
            Text(resetText(l))
        }
        .font(.system(size: 13).monospacedDigit())
    }

    func full(_ l: Limit) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(l.label).font(.system(size: 13, weight: .medium))
                Spacer()
                Text("\(Int(l.pct))% used").font(.system(size: 13).monospacedDigit()).foregroundStyle(palette.color(used: l.pct))
            }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.15))
                    if l.pct > 0 {
                        Capsule().fill(palette.color(used: l.pct)).frame(width: max(6, g.size.width * min(1, l.pct / 100)))
                    }
                }
            }
            .frame(height: 6)
            Text(l.resetsAt <= now ? "Window reset since last update" : "Resets in \(resetText(l))")
                .font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }
}

/// Mock of the whole dropdown for the Settings previews.
struct DropdownPreview: View {
    let style: String
    var palette = UsagePalette.current
    static let sample: [Usage] = [
        Usage(source: "Claude", limits: [Limit(label: "5-hour", pct: 34, resetsAt: Date().addingTimeInterval(3 * 3600 + 1200)),
                                         Limit(label: "Weekly", pct: 66, resetsAt: Date().addingTimeInterval(4 * 86400))],
              updated: Date()),
        Usage(source: "Codex", limits: [Limit(label: "Weekly", pct: 85, resetsAt: Date().addingTimeInterval(2 * 86400))],
              updated: Date().addingTimeInterval(-300)),
    ]
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Self.sample, id: \.source) { UsageSection(usage: $0, style: style, palette: palette) }
            Divider()
            SectionHeader(title: "Sessions")
            VStack(alignment: .leading, spacing: 5) {
                Text("◐  web-app — working 4m")
                Text("●  api — needs you — permission prompt")
                Text("✳  notes — ready")
            }
            .font(.system(size: 13))
        }
        .padding(14)
        .frame(width: menuWidth)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .windowBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.15)))
    }
}

// MARK: - Settings window

extension Notification.Name { static let accountsChanged = Notification.Name("menubarai.accountsChanged") }

struct StateStyleRow: View {
    let key: String, label: String, defSym: String, defHex: String
    @AppStorage private var sym: String
    @AppStorage private var hex: String

    init(_ s: (key: String, label: String, sym: String, hex: String)) {
        key = s.key; label = s.label; defSym = s.sym; defHex = s.hex
        _sym = AppStorage(wrappedValue: s.sym, "sym.\(s.key)")
        _hex = AppStorage(wrappedValue: s.hex, "color.\(s.key)")
    }

    var body: some View {
        HStack {
            Text(label)
            Spacer()
            Text(sym.isEmpty ? defSym : sym)
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(Color(nsColor: NSColor(hex: hex) ?? .labelColor))
                .frame(width: 28)
            TextField("", text: $sym, prompt: Text(defSym))
                .help("Type any symbol or emoji (up to 2 characters)")
                .frame(width: 44)
                .multilineTextAlignment(.center)
                .onChange(of: sym) { v in if v.count > 2 { sym = String(v.prefix(2)) } }
            ColorPicker("", selection: Binding(
                get: { Color(nsColor: NSColor(hex: hex) ?? .labelColor) },
                set: { hex = NSColor($0).hex }
            ), supportsOpacity: false)
            .labelsHidden()
        }
    }
}

struct StyleCard: View {
    let value: String, title: String
    @Binding var selection: String
    var palette = UsagePalette.current
    static let scale: CGFloat = 0.8
    /// Natural preview heights, measured once so the scaled preview gets an exact frame.
    static let heights: [String: CGFloat] = Dictionary(uniqueKeysWithValues: ["compact", "full"].map {
        ($0, NSHostingView(rootView: DropdownPreview(style: $0)).fittingSize.height)
    })
    var body: some View {
        let on = selection == value
        VStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: on ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(on ? accent : .secondary)
                Text(title).font(.headline)
            }
            DropdownPreview(style: value, palette: palette)
                .scaleEffect(Self.scale, anchor: .top)
                .frame(width: menuWidth * Self.scale, height: (Self.heights[value] ?? 300) * Self.scale, alignment: .top)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(RoundedRectangle(cornerRadius: 12).fill(on ? accent.opacity(0.08) : .clear))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(on ? accent : Color.primary.opacity(0.15), lineWidth: on ? 2 : 1))
        .contentShape(Rectangle())
        .onTapGesture { selection = value }
    }
}

/// Binding from a hex string in UserDefaults to a ColorPicker color.
func hexBinding(_ hex: Binding<String>, fallback: NSColor) -> Binding<Color> {
    Binding(get: { Color(nsColor: NSColor(hex: hex.wrappedValue) ?? fallback) },
            set: { hex.wrappedValue = NSColor($0).hex })
}

// MARK: Pages

enum SettingsPage: String, CaseIterable, Identifiable {
    case agents = "Agents", fileTools = "File Tools", home = "Home", features = "Features", menuBarItems = "Menu Bar", notifications = "Notifications", dropdown = "Dropdown", menuBar = "Claude Icon", keepAwake = "Keep Awake", notepad = "Notepad", clipboard = "Clipboard", wifi = "Wi-Fi", battery = "Battery", bluetooth = "Bluetooth", mixer = "Volume Mixer", island = "Island", quickPanel = "Quick Panel", dictation = "Dictation", textGrab = "OCR"
    case cpu = "CPU", gpu = "GPU", memory = "Memory", disk = "Disk", network = "Network"
    case widgets = "Widgets"
    var id: String { rawValue }
    /// Sidebar groups; nil title = top, ungrouped.
    static let groups: [(title: String?, pages: [SettingsPage])] = [
        (nil, [.home, .features, .menuBarItems, .notifications]),
        ("Agents", [.agents, .dropdown, .menuBar]),
        ("Keep Awake", [.keepAwake]),
        ("Notepad", [.notepad]),
        ("Dictation", [.dictation]),
        ("OCR", [.textGrab]),
        ("File Tools", [.fileTools]),
        ("Island", [.island]),
        ("Quick Panel", [.quickPanel]),
        ("Volume Mixer", [.mixer]),
        ("Clipboard", [.clipboard]),
        ("Wi-Fi", [.wifi]),
        ("Bluetooth", [.bluetooth]),
        ("Battery", [.battery]),
        ("System Stats", [.cpu, .gpu, .memory, .disk, .network]),
        ("Widgets", [.widgets]),
    ]
    /// System stats pages ("CPU" → .cpu); nil for the others.
    var metric: Metric? { Metric(rawValue: rawValue.lowercased()) }
    var icon: String {
        switch self {
        case .fileTools: return "doc.on.doc"
        case .agents: return "terminal"
        case .home: return "house"
        case .features: return "switch.2"
        case .notifications: return "bell.badge"
        case .widgets: return "square.grid.2x2"
        case .dropdown: return "list.bullet.rectangle"
        case .menuBar: return "sparkle"
        case .menuBarItems: return "menubar.rectangle"
        case .keepAwake: return "cup.and.saucer"
        case .notepad: return "note.text"
        case .clipboard: return "doc.on.clipboard"
        case .wifi: return "wifi"
        case .battery: return "battery.75percent"
        case .bluetooth: return "dot.radiowaves.left.and.right"
        case .mixer: return "slider.vertical.3"
        case .island: return "capsule.tophalf.filled"
        case .quickPanel: return "circle.circle"
        case .dictation: return "mic"
        case .textGrab: return "text.viewfinder"
        default: return metric!.icon
        }
    }
}

/// Individual settings searchable from the sidebar: (label, page).
/// ponytail: hand-kept list of the pages' Toggle/Picker labels; add a row when you add a setting.
let settingIndex: [(label: String, page: SettingsPage)] = [
    ("Launch at login", .home), ("Appearance", .home), ("Widget glass", .home), ("Accent color", .home), ("Replay onboarding", .home),
    ("Notify when a prompt finishes", .notifications), ("Notify when a session needs you", .notifications),
    ("Mute when its terminal is focused", .notifications), ("Show as", .notifications), ("Banner stays for", .notifications),
    ("Show all app notifications in the notch", .notifications), ("Full Disk Access", .notifications),
    ("Dropdown layout", .dropdown), ("Use system text color", .dropdown),
    ("Usage % next to the symbol", .menuBar),
    ("Default duration", .keepAwake), ("Right-click", .keepAwake), ("After Claude stops", .keepAwake), ("Keep Awake icon", .keepAwake),
    ("Active icon color", .keepAwake), ("Allow the display to sleep", .keepAwake), ("Keep Awake when Mac Utils opens", .keepAwake),
    ("Move pointer slightly while you're idle", .keepAwake), ("Keep going with the lid closed", .keepAwake),
    ("Pinned notepad", .notepad), ("Notepad folder", .notepad), ("Obsidian", .notepad), ("Text size", .notepad), ("Monospaced", .notepad),
    ("Keep clipboard history", .clipboard), ("Keep the last", .clipboard), ("Paste the item when picked", .clipboard),
    ("Join my hotspot if Wi-Fi drops while Claude works", .wifi),
    ("Show battery percentage", .battery), ("Energy Mode", .battery), ("Maximum capacity", .battery), ("Cycle count", .battery),
    ("Low battery alert in the notch", .bluetooth),
    ("Hide inactive apps", .mixer), ("Lower volume when headphones disconnect", .mixer), ("Per-app output device", .mixer),
    ("Show the island", .island), ("Island screens", .island), ("Open on hover", .island), ("Hover delay", .island),
    ("Island height", .island), ("Workspace height", .island), ("Music (album art and bars)", .island), ("Agent indicator and count", .island),
    ("Open with a three-finger click", .quickPanel), ("Ring size", .quickPanel), ("Quick panel tiles", .quickPanel),
    ("Hold Fn to dictate", .dictation), ("Microphone", .dictation),
    ("Image format", .fileTools), ("Max size", .fileTools), ("PDF resolution", .fileTools), ("Video size", .fileTools), ("Fit under", .fileTools),
    ("24-hour time", .widgets), ("Show seconds", .widgets), ("Weather city", .widgets),
    ("Per core", .cpu), ("Graph color", .cpu), ("Highlight above", .cpu), ("Update every", .cpu), ("Disk volumes", .disk),
]

func settingMatches(_ q: String) -> [(label: String, page: SettingsPage)] {
    let words = q.split(separator: " ")
    guard !words.isEmpty else { return [] }
    return settingIndex.filter { s in Feature.shows(Feature.of(s.page)) && words.allSatisfy { s.label.localizedCaseInsensitiveContains($0) } }
}

struct SettingsView: View {
    @AppStorage("settingsPage") private var page = SettingsPage.home  // remembered; Keep Awake menu jumps here
    @AppStorage("accent") private var accentHex = accentPresets[0].hex
    @State private var query = ""
    @State private var tick = 0  // a feature switched on/off: re-filter the sidebar

    var body: some View {
        let _ = tick
        NavigationSplitView {
            VStack(spacing: 0) {
                List(selection: Binding<SettingsPage?>(get: { page }, set: { if let p = $0 { page = p } })) {
                    let hits = settingMatches(query)
                    if !hits.isEmpty {
                        Section("Settings") {
                            ForEach(hits, id: \.label) { h in
                                Button { page = h.page } label: {
                                    Label { VStack(alignment: .leading, spacing: 0) {
                                        Text(h.label).lineLimit(1)
                                        Text(h.page.rawValue).font(.caption).foregroundStyle(.secondary)
                                    } } icon: { Image(systemName: h.page.icon) }
                                }.buttonStyle(.plain)
                            }
                        }
                    }
                    ForEach(SettingsPage.groups, id: \.pages) { g in
                        let pages = g.pages.filter { $0.matches(query, group: g.title) && Feature.shows(Feature.of($0)) }
                        if !pages.isEmpty {
                            if let title = g.title {
                                Section(title) { ForEach(pages) { p in Label(p.rawValue, systemImage: p.icon).tag(p) } }
                            } else {
                                ForEach(pages) { p in Label(p.rawValue, systemImage: p.icon).tag(p) }
                            }
                        }
                    }
                }
                // Below the list, not a safe-area inset over it: rows stop above it instead of scrolling under.
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    UpdateButton()
                    Button { quitApp() } label: { Label("Quit Mac Utils", systemImage: "power").frame(maxWidth: .infinity, alignment: .leading) }
                }
                .buttonStyle(.borderless).padding(.horizontal, 16).padding(.vertical, 10)
            }
            .searchable(text: $query, placement: .sidebar, prompt: "Search settings")
            .onSubmit(of: .search) {  // ↩ jumps to the first match
                if let first = settingMatches(query).first?.page ?? SettingsPage.groups.flatMap({ g in g.pages.filter { $0.matches(query, group: g.title) } }).first { page = first }
            }
            .navigationSplitViewColumnWidth(200)
        } detail: {
            SettingsDetail(page: page).toolbar(removing: .title)
        }
        .frame(width: 900, height: 660)
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in tick += 1 }
        .tint(Color(nsColor: NSColor(hex: accentHex) ?? accentNS))  // sliders, selection follow the app accent
    }
}

/// Settings sidebar: "Update to X" when one is out, else "Check for Updates" with the result under it.
struct UpdateButton: View {
    @ObservedObject var updater = Updater.shared
    var body: some View {
        Button { updater.available == nil ? updater.check(manual: true) : updater.prompt() } label: {
            VStack(alignment: .leading, spacing: 2) {
                Label(updater.available.map { "Update to \($0.version)" } ?? "Check for Updates", systemImage: "arrow.down.circle")
                    .foregroundStyle(updater.available == nil ? Color.primary : Color.accentColor)
                Text(updater.status.isEmpty ? "Version \(Updater.current ?? "dev")" : updater.status)
                    .font(.caption).foregroundStyle(.tertiary).padding(.leading, 26)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Quit from the island or Settings. Running notch terminals stop with the app, so ask first when there are any.
@MainActor func quitApp() {
    let running = EmbeddedTerminals.shared.sessions.filter(\.running).count
    if running > 0 {
        let alert = NSAlert()
        alert.messageText = "Quit Mac Utils?"
        alert.informativeText = "\(running) terminal\(running == 1 ? "" : "s") in the notch will stop."
        alert.addButton(withTitle: "Quit"); alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return }
    }
    NSApp.terminate(nil)
}

/// App name big on top, the page's name under it, then the page.
struct SettingsDetail: View {
    let page: SettingsPage
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Mac Utils").font(.system(size: 28, weight: .bold))
                Label(page.rawValue, systemImage: page.icon).font(.system(size: 15, weight: .semibold)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 24).padding(.top, 14).padding(.bottom, 2)
            SettingsPageView(page: page)
        }
    }
}

extension SettingsPage {
    /// Extra words each page answers to in the sidebar search.
    var keywords: String {
        switch self {
        case .fileTools: return "convert images png jpeg heic tiff pdf merge export compress resize shrink file drag drop video movie mp4 mov 4k 1080p 720p mb size limit"
        case .agents: return "agent sessions monitor permissions approval questions plan connections hooks claude codex antigravity agy"
        case .home: return "login launch accounts sign in claude codex appearance system light dark theme glass widgets tinted clear"
        case .notifications: return "alerts ready needs you sound"
        case .dropdown: return "layout compact full colors thresholds usage"
        case .menuBar: return "symbol percent limit color claude icon"
        case .menuBarItems: return "order reorder add remove items icons status apple control center"
        case .keepAwake: return "caffeinate sleep lid display agent sessions claude amphetamine"
        case .notepad: return "notes scratchpad markdown obsidian shortcut"
        case .dictation: return "speech to text voice transcribe microphone fn globe whisper"
        case .textGrab: return "ocr text grab screen copy capture recognize"
        case .clipboard: return "paste history copy shortcut"
        case .wifi: return "network wireless ssid internet"
        case .battery: return "power energy low power mode charge health cycles"
        case .bluetooth: return "airpods mouse keyboard trackpad headphones devices battery connect"
        case .mixer: return "volume audio sound output speaker microphone mic per-app"
        case .island: return "notch dynamic boring now playing music calendar modules"
        case .features: return "enable disable turn on off hide features"
        case .quickPanel: return "radial ring three finger click trackpad tiles apps"
        case .widgets: return "desktop desklets clock weather"
        case .network: return "stats network internet bandwidth download upload speed ip router nettop"
        default: return "stats system usage graph processes"
        }
    }
    func matches(_ q: String, group: String?) -> Bool {
        let q = q.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return true }
        return q.split(separator: " ").allSatisfy { w in
            [rawValue, group ?? "", keywords, settingIndex.filter { $0.page == self }.map(\.label).joined(separator: " ")]
                .contains { $0.localizedCaseInsensitiveContains(w) }
        }
    }
}

struct SettingsPageView: View {
    let page: SettingsPage
    var body: some View { content.toggleStyle(AccentSwitch()) }
    @ViewBuilder private var content: some View {
        switch page {
        case .fileTools: FileToolsView()
        case .agents: AgentWorkspace()
        case .home: HomePage()
        case .features: FeaturesPage()
        case .notifications: NotificationsPage()
        case .widgets: DeskWidgetsPage()
        case .dropdown: DropdownPage()
        case .menuBar: MenuBarPage()
        case .menuBarItems: MenuBarItemsPage()
        case .keepAwake: KeepAwakePage()
        case .notepad: NotepadPage()
        case .clipboard: ClipboardPage()
        case .wifi: WifiPage()
        case .battery: BatteryPage()
        case .bluetooth: BluetoothPage()
        case .mixer: MixerPage()
        case .island: IslandPage()
        case .quickPanel: QuickPanelPage()
        case .dictation: DictationPage()
        case .textGrab: TextGrabPage()
        default: StatsPage(metric: page.metric!).id(page)  // fresh view per metric so its @AppStorage keys switch
        }
    }
}

struct HomePage: View {
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @AppStorage(AppAppearance.key) private var appearance = AppearanceMode.system
    @AppStorage("glass") private var glass = "clear"
    @StateObject private var accounts = AccountStatus()
    @State private var login: LoginSession?
    @State private var confirmCodexRelogin = false

    var body: some View {
        Form {
            AccentSection()
            Section("General") {
                Toggle("Launch at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { on in
                        do { try on ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister() }
                        catch { NSLog("launch at login: \(error)"); launchAtLogin = SMAppService.mainApp.status == .enabled }
                    }
                LabeledContent("Onboarding") { Button("Replay onboarding") { Onboarding.show() } }
                Picker("Appearance", selection: $appearance) {
                    ForEach(AppearanceMode.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .onChange(of: appearance) { AppAppearance.apply() }
                Picker("Widget glass", selection: Binding(get: { glass }, set: { glass = $0; desk.layout() })) {
                    Text("Clear").tag("clear")
                    Text("Tinted").tag("regular")
                }
                .pickerStyle(.segmented)
                .help("Tinted is easier to read on busy wallpapers.")
            }
            Section {
                accountRow(.claude, accounts.claude, accounts.claudeOK)
                accountRow(.codex, accounts.codex, accounts.codexOK)
            } header: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text("Accounts")
                        Spacer()
                        Button("Refresh") { accounts.refresh() }.buttonStyle(.link).font(.caption)
                    }
                    Text("Refreshes every 5 minutes, and when you open it.")
                        .font(.caption).fontWeight(.regular).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Home")
        .onAppear { accounts.refresh() }
    }

    @ViewBuilder func accountRow(_ provider: LoginSession.Provider, _ status: String, _ ok: Bool) -> some View {
        HStack {
            Image(systemName: ok ? "checkmark.circle.fill" : "xmark.circle")
                .foregroundStyle(ok ? .green : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(provider.rawValue).font(.headline)
                Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if login?.provider == provider, login?.active == true {
                Button("Cancel") { login?.cancel() }
            } else {
                Button(ok ? "Sign in again" : "Sign in to \(provider.rawValue)") {
                    if provider == .codex && ok { confirmCodexRelogin = true } else { startLogin(provider) }
                }
                .disabled(login?.active == true)
                .confirmationDialog("Sign in to Codex again?", isPresented: $confirmCodexRelogin) {
                    Button("Sign in again") { startLogin(.codex) }
                } message: {
                    Text("A new Codex sign-in signs you out until it finishes.")
                }
            }
        }
        if let login, login.provider == provider { LoginPanel(session: login) }
    }

    func startLogin(_ provider: LoginSession.Provider) {
        let s = LoginSession(provider)
        s.onFinish = { [accounts] in
            accounts.refresh()
            NotificationCenter.default.post(name: .accountsChanged, object: nil)
        }
        login = s
        s.start()
    }
}

/// Shows the live state of a sign-in: the link, Codex's one-time code, or a box for Claude's code.
struct LoginPanel: View {
    @ObservedObject var session: LoginSession
    @State private var code = ""
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch session.state {
            case .starting:
                HStack { ProgressView().controlSize(.small); Text("Starting sign-in…") }
            case .waiting where session.provider == .codex:
                Text("Open the sign-in page and enter this code:")
                HStack(spacing: 12) {
                    Text(session.userCode ?? "").font(.system(size: 22, weight: .semibold, design: .monospaced)).textSelection(.enabled)
                    Button(copied ? "Copied" : "Copy code") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(session.userCode ?? "", forType: .string)
                        copied = true
                    }
                    if let url = session.url { Button("Open sign-in page") { NSWorkspace.shared.open(url) }.keyboardShortcut(.defaultAction) }
                }
                Text("Waiting for you to approve… The code expires in 15 minutes.").font(.caption).foregroundStyle(.secondary)
            case .waiting:
                Text("Approve the sign-in in your browser.")
                if let url = session.url { Button("Open the sign-in page again") { NSWorkspace.shared.open(url) }.buttonStyle(.link) }
                if session.needsCode {
                    HStack {
                        TextField("If the page shows a code, paste it here", text: $code).textFieldStyle(.roundedBorder)
                        Button("Submit") { session.submit(code: code) }.disabled(code.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            case .verifying:
                HStack { ProgressView().controlSize(.small); Text("Checking the new login…") }
            case .connected:
                Label("Signed in to \(session.provider.rawValue).", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            case .failed(let why):
                Label(why, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).lineLimit(3)
            case .cancelled:
                Text(session.provider == .codex ? "Sign-in cancelled. Codex is signed out." : "Sign-in cancelled.")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .padding(.leading, 28)
        .padding(.vertical, 4)
    }
}

struct DropdownPage: View {
    @AppStorage("style") private var style = "compact"
    @AppStorage("show.Claude") private var showClaude = true
    @AppStorage("show.Codex") private var showCodex = true
    // color coding (see UsagePalette)
    @AppStorage("usage.normal") private var normalHex = ""
    @AppStorage("usage.warnLeft") private var warnLeft = 40
    @AppStorage("usage.warn") private var warnHex = "#FFCC00"
    @AppStorage("usage.critLeft") private var critLeft = 20
    @AppStorage("usage.crit") private var critHex = "#FF3B30"

    var palette: UsagePalette {
        UsagePalette(normalHex: normalHex, warnLeft: warnLeft, warnHex: warnHex, critLeft: critLeft, critHex: critHex)
    }

    var body: some View {
        Form {
            Section {
                Toggle("Claude", isOn: $showClaude)
                Toggle("Codex", isOn: $showCodex)
            } header: { Text("Show") }
            Section("Layout") {
                HStack(alignment: .top, spacing: 14) {
                    StyleCard(value: "compact", title: "Compact", selection: $style, palette: palette)
                    StyleCard(value: "full", title: "Full", selection: $style, palette: palette)
                }
                .padding(.vertical, 4)
            }
            Section {
                HStack {
                    Text("Normal")
                    Spacer()
                    Toggle("Use system text color", isOn: Binding(get: { normalHex.isEmpty },
                                                                  set: { normalHex = $0 ? "" : "#FFFFFF" }))
                        .toggleStyle(.checkbox)
                    ColorPicker("", selection: hexBinding($normalHex, fallback: .labelColor), supportsOpacity: false)
                        .labelsHidden()
                        .disabled(normalHex.isEmpty)
                }
                thresholdRow("Warning", left: $warnLeft, range: (critLeft + 1)...99, hex: $warnHex, fallback: .systemYellow)
                thresholdRow("Critical", left: $critLeft, range: 1...(warnLeft - 1), hex: $critHex, fallback: .systemRed)
                HStack(spacing: 18) {
                    // one sample per level: normal, warning, critical
                    ForEach([min(99, warnLeft + 30), max(critLeft, warnLeft - 5), max(0, critLeft - 5)].map { 100.0 - Double($0) }, id: \.self) { used in
                        HStack(spacing: 6) {
                            SegmentBar(pct: used, palette: palette)
                            Text("\(Int(100 - used))% left").font(.caption.monospacedDigit()).foregroundStyle(palette.color(used: used))
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 4)
                Button("Reset color coding") { UsagePalette.keys.forEach { Prefs.d.removeObject(forKey: $0) } }
            } header: { Text("Color coding") } footer: {
                Text("Colors the dropdown bars and the menu bar %.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Dropdown")
    }

    func thresholdRow(_ name: String, left: Binding<Int>, range: ClosedRange<Int>, hex: Binding<String>, fallback: NSColor) -> some View {
        HStack {
            Text(name)
            Spacer()
            Text("under")
            TextField("", value: left, format: .number)
                .frame(width: 44)
                .multilineTextAlignment(.trailing)
                .onChange(of: left.wrappedValue) { v in left.wrappedValue = min(max(v, range.lowerBound), range.upperBound) }
            Stepper("", value: left, in: range).labelsHidden()
            Text("% left")
            ColorPicker("", selection: hexBinding(hex, fallback: fallback), supportsOpacity: false).labelsHidden()
        }
    }
}

struct MenuBarPage: View {
    @AppStorage("menuPercent") private var menuPercent = Prefs.menuPercent
    var body: some View {
        Form {
            Section {
                Picker("Usage % next to the symbol", selection: $menuPercent) {
                    ForEach(Prefs.percentChoices, id: \.0) { Text($0.1).tag($0.0) }
                }
            } footer: { Text("Shows % used, in the Dropdown colors.") }
            Section {
                ForEach(Prefs.states, id: \.key) { StateStyleRow($0) }
                Button("Reset symbols and colors") {
                    for s in Prefs.states {
                        Prefs.d.removeObject(forKey: "sym.\(s.key)")
                        Prefs.d.removeObject(forKey: "color.\(s.key)")
                    }
                }
            } header: { Text("Session indicator") }
        }
        .formStyle(.grouped)
    }
}

struct NotificationsPage: View {
    @AppStorage("notifyDone") private var notifyDone = true
    @AppStorage("notifyWaiting") private var notifyWaiting = true
    @AppStorage("muteWhenFocused") private var mute = true
    @AppStorage("notifyStyle") private var style = "notch"
    @AppStorage("notify.bannerSecs") private var bannerSecs = 5.0
    @AppStorage("notify.bannerCustom") private var bannerCustom = false  // custom seconds, even if they match a preset
    @State private var notificationsBlocked = false
    @AppStorage("notify.mirror") private var mirror = false
    @AppStorage("island.enabled") private var islandOn = true
    @ObservedObject private var mirrorState = NotifMirror.shared

    var body: some View {
        Form {
            Section {
                Toggle("Notify when a prompt finishes", isOn: $notifyDone)
                Toggle("Notify when a session needs you", isOn: $notifyWaiting)
                Toggle("Mute when its terminal is focused", isOn: $mute)
                Picker("Show as", selection: $style) {
                    Text("Notch banner").tag("notch")
                    Text("macOS notification").tag("system")
                    Text("Both").tag("both")
                }
                Picker("Banner stays for", selection: Binding(
                    get: { bannerCustom ? -1 : bannerSecs },
                    set: { v in bannerCustom = v < 0; if v >= 0 { bannerSecs = v } else if bannerSecs == 0 { bannerSecs = 10 } })) {
                    ForEach([3.0, 5, 8, 15, 30], id: \.self) { Text("\(Int($0)) seconds").tag($0) }
                    Text("Until clicked").tag(0.0)
                    Divider()
                    Text("Custom…").tag(-1.0)
                }
                .disabled(style == "system")
                if bannerCustom {
                    LabeledContent("Custom duration") {
                        HStack(spacing: 6) {
                            TextField("", value: Binding(get: { Int(bannerSecs) }, set: { bannerSecs = Double(min(600, max(1, $0))) }), format: .number)
                                .frame(width: 50).multilineTextAlignment(.trailing)
                            Stepper("", value: Binding(get: { Int(bannerSecs) }, set: { bannerSecs = Double($0) }), in: 1...600).labelsHidden()
                            Text("seconds").foregroundStyle(.secondary)
                        }
                    }
                    .disabled(style == "system")
                }
                Button("Preview banner") {
                    IslandState.shared.show(IslandBanner(icon: "sparkle", tint: .orange, title: "my-project is ready", subtitle: "Claude Code · Personal"))
                }
                .disabled(style == "system")
            } header: { Text("Claude Code sessions") } footer: {
                if notificationsBlocked {
                    Text("Notifications are off for Mac Utils, so plain alerts are used.")
                }
            }
            Section {
                Toggle("Show all app notifications in the notch", isOn: $mirror).disabled(!islandOn)
                if mirror && mirrorState.blocked {
                    LabeledContent("Needs Full Disk Access to read notifications") {
                        Button("Grant Full Disk Access…") {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
                        }
                    }
                }
            } header: { Text("Other apps") } footer: {
                Text(islandOn ? "macOS still shows its own banner. For the notch banner only, set each app's alert style to None in System Settings › Notifications."
                              : "Turn on the island to use this.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Notifications")
        .onAppear {
            UNUserNotificationCenter.current().getNotificationSettings { s in
                DispatchQueue.main.async { notificationsBlocked = s.authorizationStatus != .authorized }
            }
        }
    }
}

/// Switch whose track fills with the accent when on. ponytail: the system switch ignores `.tint` here and draws on/off both gray.
struct AccentSwitch: ToggleStyle {
    var tint: Color?  // nil = the app accent, live
    @AppStorage("accent") private var accentHex = accentPresets[0].hex
    @Environment(\.controlSize) private var size
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration c: Configuration) -> some View {
        let h: CGFloat = size == .mini ? 14 : size == .small ? 18 : 22
        let w = h * 1.75
        HStack {
            c.label
            Spacer(minLength: 0)
            Capsule()
                .fill(c.isOn ? tint ?? Color(nsColor: NSColor(hex: accentHex) ?? accentNS) : Color.primary.opacity(0.15))
                .overlay(alignment: c.isOn ? .trailing : .leading) {
                    Circle().fill(.white).shadow(color: .black.opacity(0.25), radius: 1, y: 0.5).padding(2)
                }
                .frame(width: w, height: h)
                .opacity(enabled ? 1 : 0.5)
                .animation(.snappy(duration: 0.15), value: c.isOn)
                .contentShape(Capsule())
                .onTapGesture { c.isOn.toggle() }
                .accessibilityElement().accessibilityLabel(Text("Switch")).accessibilityValue(c.isOn ? "On" : "Off")
                .accessibilityAddTraits(.isButton).accessibilityAction { c.isOn.toggle() }
        }
    }
}
