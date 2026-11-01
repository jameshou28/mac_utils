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
    static var showPercent: Bool { d.object(forKey: "showPercent") as? Bool ?? true }
    static var notifyDone: Bool { d.object(forKey: "notifyDone") as? Bool ?? true }
    static var notifyWaiting: Bool { d.object(forKey: "notifyWaiting") as? Bool ?? true }
    static var muteWhenFocused: Bool { d.object(forKey: "muteWhenFocused") as? Bool ?? true }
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

// MARK: - Accounts (status from the official CLIs; login runs them in Terminal)

func findTool(_ name: String) -> String? {
    ["\(home.path)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
        .map { "\($0)/\(name)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
}

func runTool(_ name: String, _ args: [String]) -> String? {
    guard let path = findTool(name) else { return nil }
    let p = Process(), pipe = Pipe()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    p.standardOutput = pipe
    p.standardError = pipe
    guard (try? p.run()) != nil else { return nil }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(data: data, encoding: .utf8)
}

/// Opens the user's Terminal running `command` (a .command file needs no Automation permission).
func openInTerminal(_ command: String) {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("menubarai-\(UUID().uuidString.prefix(8)).command")
    let script = "#!/bin/zsh\n\(command)\necho\necho 'Done. You can close this window.'\n"
    try? script.write(to: url, atomically: true, encoding: .utf8)
    try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    NSWorkspace.shared.open(url)
}

final class AccountStatus: ObservableObject {
    @Published var claude = "Checking…"
    @Published var codex = "Checking…"
    @Published var claudeOK = false
    @Published var codexOK = false

    func refresh() {
        DispatchQueue.global().async {
            var claude = "Claude Code not found", claudeOK = false
            if let out = runTool("claude", ["auth", "status", "--json"]),
               let j = try? JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any] {
                claudeOK = j["loggedIn"] as? Bool ?? false
                let plan = (j["subscriptionType"] as? String).map { " · " + $0.capitalized } ?? ""
                claude = claudeOK ? "Signed in as \(j["email"] as? String ?? "?")\(plan)" : "Not signed in"
            }
            var codex = "Codex CLI not found", codexOK = false
            if let out = runTool("codex", ["login", "status"]) {
                codex = out.trimmingCharacters(in: .whitespacesAndNewlines)
                codexOK = codex.lowercased().hasPrefix("logged in")
            }
            DispatchQueue.main.async {
                self.claude = claude; self.claudeOK = claudeOK
                self.codex = codex; self.codexOK = codexOK
            }
        }
    }
}

// MARK: - Settings window

/// Claude config dir whose usage drives the menu bar (~/.claude, or the first MENUBARAI_DIRS entry).
var accounts_first: URL { accounts[0].dir }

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
            TextField("", text: $sym)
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
                    .foregroundStyle(on ? Color.accentColor : .secondary)
                Text(title).font(.headline)
            }
            DropdownPreview(style: value, palette: palette)
                .scaleEffect(Self.scale, anchor: .top)
                .frame(width: menuWidth * Self.scale, height: (Self.heights[value] ?? 300) * Self.scale, alignment: .top)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(RoundedRectangle(cornerRadius: 12).fill(on ? Color.accentColor.opacity(0.08) : .clear))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(on ? Color.accentColor : Color.primary.opacity(0.15), lineWidth: on ? 2 : 1))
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
    case home = "Home", dropdown = "Dropdown", menuBar = "Menu bar"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .home: return "house"
        case .dropdown: return "list.bullet.rectangle"
        case .menuBar: return "menubar.rectangle"
        }
    }
}

struct SettingsView: View {
    @State var page: SettingsPage? = .home

    var body: some View {
        NavigationSplitView {
            List(SettingsPage.allCases, selection: $page) { p in
                Label(p.rawValue, systemImage: p.icon).tag(p)
            }
            .navigationSplitViewColumnWidth(180)
        } detail: {
            SettingsPageView(page: page ?? .home)
        }
        .frame(width: 900, height: 660)
    }
}

struct SettingsPageView: View {
    let page: SettingsPage
    var body: some View {
        switch page {
        case .home: HomePage()
        case .dropdown: DropdownPage()
        case .menuBar: MenuBarPage()
        }
    }
}

struct HomePage: View {
    @AppStorage("notifyDone") private var notifyDone = true
    @AppStorage("notifyWaiting") private var notifyWaiting = true
    @AppStorage("muteWhenFocused") private var mute = true
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var notificationsBlocked = false
    @StateObject private var accounts = AccountStatus()
    @State private var sync = UsageSync.state(accounts_first)
    @State private var syncError = ""

    var body: some View {
        Form {
            Section("General") {
                Toggle("Launch at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { on in
                        do { try on ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister() }
                        catch { NSLog("launch at login: \(error)"); launchAtLogin = SMAppService.mainApp.status == .enabled }
                    }
            }
            Section {
                accountRow("Claude", accounts.claude, accounts.claudeOK, button: "Log in to Claude") {
                    openInTerminal("'\(findTool("claude") ?? "claude")' auth login")
                }
                usageSyncRow
                accountRow("Codex", accounts.codex, accounts.codexOK, button: "Log in to Codex") {
                    openInTerminal("'\(findTool("codex") ?? "codex")' login")
                }
            } header: {
                HStack {
                    Text("Accounts")
                    Spacer()
                    Button("Refresh") { accounts.refresh() }.buttonStyle(.link).font(.caption)
                }
            }
            Section {
                Toggle("Notify when a prompt finishes", isOn: $notifyDone)
                Toggle("Notify when a session needs you", isOn: $notifyWaiting)
                Toggle("Mute when its terminal is focused", isOn: $mute)
            } header: { Text("Notifications") } footer: {
                if notificationsBlocked {
                    Text("macOS notifications are off for MenubarAI, so plain alerts are used. Turn them on in System Settings › Notifications.")
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Home")
        .onAppear {
            accounts.refresh()
            UNUserNotificationCenter.current().getNotificationSettings { s in
                DispatchQueue.main.async { notificationsBlocked = s.authorizationStatus != .authorized }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            accounts.refresh()
            sync = UsageSync.state(accounts_first)
        }
    }

    @ViewBuilder var usageSyncRow: some View {
        HStack {
            Image(systemName: sync == .off ? "chart.bar" : "chart.bar.fill").foregroundStyle(sync == .off ? Color.secondary : .green)
            VStack(alignment: .leading, spacing: 2) {
                Text("Claude usage sync").font(.subheadline)
                Text(syncError.isEmpty ? syncText : syncError).font(.caption)
                    .foregroundStyle(syncError.isEmpty ? Color.secondary : .red).lineLimit(2)
            }
            Spacer()
            switch sync {
            case .off: Button("Set up usage sync") { changeSync { try UsageSync.install(accounts_first, exe: Bundle.main.executablePath!) } }
            case .ours: Button("Remove") { changeSync { try UsageSync.remove(accounts_first) } }
            case .external: EmptyView()
            }
        }
        .padding(.leading, 24)
    }

    var syncText: String {
        switch sync {
        case .off: return "Off. Adds MenubarAI to Claude Code's statusline to read your limits; your statusline keeps working."
        case .ours: return "On, via Claude Code's statusline. Your original statusline still shows."
        case .external: return "On. Your statusline already saves usage, nothing to set up."
        }
    }

    func changeSync(_ f: () throws -> Void) {
        do { try f(); syncError = "" } catch { syncError = "Couldn't update Claude settings: \(error.localizedDescription)" }
        sync = UsageSync.state(accounts_first)
    }

    func accountRow(_ name: String, _ status: String, _ ok: Bool, button: String, action: @escaping () -> Void) -> some View {
        HStack {
            Image(systemName: ok ? "checkmark.circle.fill" : "xmark.circle")
                .foregroundStyle(ok ? .green : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.headline)
                Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button(ok ? "Log in again" : button, action: action)
        }
    }
}

struct DropdownPage: View {
    @AppStorage("style") private var style = "compact"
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
                Text("Applies to the dropdown bars and percentages, and the % in the menu bar.")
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
    @AppStorage("showPercent") private var showPercent = true
    var body: some View {
        Form {
            Section {
                Toggle("Show 5-hour usage %", isOn: $showPercent)
            } footer: { Text("Colored with the Dropdown page's color coding.") }
            Section {
                ForEach(Prefs.states, id: \.key) { StateStyleRow($0) }
                Button("Reset symbols and colors") {
                    for s in Prefs.states {
                        Prefs.d.removeObject(forKey: "sym.\(s.key)")
                        Prefs.d.removeObject(forKey: "color.\(s.key)")
                    }
                }
            } header: { Text("Session indicator") } footer: {
                Text("The menu bar shows the most urgent state: needs you, then working, then idle.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Menu bar")
    }
}
