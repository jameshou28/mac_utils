import AppKit
import SwiftUI

// Every Mac Utils menu bar item, in one user-ordered list (`menubar.items`, comma-separated, left → right).
// MenuBar owns the NSStatusItems; each feature registers how to set its item up and looks it up to redraw.
// Settings › Menu Bar reorders/adds/removes; a ⌘-drag in the real menu bar is written back to the list.

enum BarItem: String, CaseIterable, Identifiable {
    case claude, keepAwake, cpu, gpu, memory, disk, network, battery, sound
    var id: String { rawValue }
    var title: String {
        switch self {
        case .claude: return "Agents"
        case .keepAwake: return "Keep Awake"
        case .cpu, .gpu, .memory, .disk, .network: return metric!.title
        case .battery: return "Battery"
        case .sound: return "Sound"
        }
    }
    var icon: String {
        switch self {
        case .claude: return "terminal"
        case .keepAwake: return "cup.and.saucer"
        case .cpu, .gpu, .memory, .disk, .network: return metric!.icon
        case .battery: return "battery.75percent"
        case .sound: return "speaker.wave.2.fill"
        }
    }
    var metric: Metric? { Metric(rawValue: rawValue) }
    var page: SettingsPage {
        switch self {
        case .claude: return .menuBar
        case .keepAwake: return .keepAwake
        case .cpu, .gpu, .memory, .disk, .network: return metric!.page
        case .battery: return .battery
        case .sound: return .mixer
        }
    }
    /// Which of Apple's own items this replaces (for the "hide Apple's" hint).
    var replacesApple: Bool { [.battery, .sound].contains(self) }
    var autosave: String { "menubarai.bar." + rawValue }
}

/// "a,b,c" → items, dropping unknown names and duplicates.
func parseBarItems(_ s: String) -> [BarItem] {
    var seen = Set<BarItem>()
    return s.split(separator: ",").compactMap { BarItem(rawValue: String($0)) }.filter { seen.insert($0).inserted }
}

/// First run: what was showing before this list existed (Wi-Fi was opt-in, stats opt-out).
func migratedBarItems(statsShown: [Metric]) -> [BarItem] {
    statsShown.compactMap { BarItem(rawValue: $0.rawValue) } + [.keepAwake, .claude]
}

/// Preferred positions (points from the right edge) for items listed right → left with these widths:
/// each one starts where the items to its right end. macOS reorders items whose positions overlap, so the
/// widths have to be real.
func barPositions(widthsRightToLeft w: [Double], base: Double) -> [Double] {
    var x = base
    return w.map { width in defer { x += width }; return x }
}
/// Keep our block where its rightmost item sat; first run → near the right, left of Control Center & the clock.
func barPositionBase(_ saved: [Double]) -> Double { saved.min() ?? 300 }

final class MenuBar {
    static let shared = MenuBar()
    static let key = "menubar.items"

    static var order: [BarItem] {
        get {
            if let s = Prefs.d.string(forKey: key) { return parseBarItems(s) }
            return migratedBarItems(statsShown: Metric.allCases.filter { $0 != .network && $0.shows })
        }
        set { Prefs.d.set(newValue.map(\.rawValue).joined(separator: ","), forKey: key) }
    }

    private struct Reg { let length: CGFloat; let configure: (NSStatusItem) -> Void; let remove: () -> Void }
    private var regs: [BarItem: Reg] = [:]
    private var items: [BarItem: NSStatusItem] = [:]
    private var applied: [BarItem] = []
    private var rebuiltAt = Date.distantPast
    private var started = false
    private var widths: [BarItem: Double] = [:]  // last on-screen width of each item
    private var written: [BarItem: Double] = [:]  // positions we saved (a different value = the user dragged)
    static let pos = "NSStatusItem Preferred Position "

    subscript(_ b: BarItem) -> NSStatusItem? { items[b] }

    /// `configure` runs each time the item is (re)created: set its menu/action and draw it.
    /// `remove` runs when it's taken out of the menu bar (stop polling etc.).
    func register(_ b: BarItem, length: CGFloat = NSStatusItem.squareLength, remove: @escaping () -> Void = {},
                  configure: @escaping (NSStatusItem) -> Void) {
        regs[b] = Reg(length: length, configure: configure, remove: remove)
        if started { rebuild() }
    }

    func start() {
        guard !started else { return }
        started = true
        if Prefs.d.string(forKey: MenuBar.key) == nil { MenuBar.order = MenuBar.order }  // freeze the migrated list
        rebuild()
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.sync()
        }
    }

    /// Settings changed the list → rebuild; otherwise a ⌘-drag may have moved items → write the on-screen order back.
    private func sync() {
        let want = MenuBar.order.filter { regs[$0] != nil && Feature.shows(Feature.of($0)) }
        if want != applied { return rebuild() }
        guard Date().timeIntervalSince(rebuiltAt) > 2.5 else { return }  // positions settle (and may be fixed) after a rebuild
        // macOS rewrites an item's saved position only when you ⌘-drag it; anything else is layout, not your intent
        let dragged = applied.contains { Prefs.d.object(forKey: MenuBar.pos + $0.autosave) as? Double != written[$0] }
        guard dragged else { return }
        for b in applied { written[b] = Prefs.d.object(forKey: MenuBar.pos + b.autosave) as? Double }
        let onScreen = self.onScreen()
        if onScreen != applied, !onScreen.contains(where: { x($0) == .infinity }) {
            applied = onScreen
            let hidden = MenuBar.order.filter { !onScreen.contains($0) }  // keep entries for features not registered yet or turned off
            MenuBar.order = onScreen + hidden
        }
    }

    private func onScreen() -> [BarItem] { applied.sorted { x($0) < x($1) } }
    private var retried = false
    private func x(_ b: BarItem) -> CGFloat { items[b]?.button?.window?.frame.minX ?? .infinity }

    /// Order comes from each item's saved "Preferred Position" (points from the screen's right edge, bigger = further
    /// left). Creation order alone isn't reliable on macOS 26, so write positions for the wanted order first, then create
    /// right → left. Base = where our items already sit, so they stay in the same part of the menu bar.
    private func rebuild() {
        for (b, it) in items {
            if let w = it.button?.window?.frame.width, w > 0 { widths[b] = Double(w) }
            NSStatusBar.system.removeStatusItem(it)
            if !MenuBar.order.contains(b) || !Feature.shows(Feature.of(b)) { regs[b]?.remove() }
        }
        items = [:]
        applied = MenuBar.order.filter { regs[$0] != nil && Feature.shows(Feature.of($0)) }
        let pos = MenuBar.pos
        let base = barPositionBase(applied.compactMap { Prefs.d.object(forKey: pos + $0.autosave) as? Double })
        let rtl = Array(applied.reversed())
        let at = barPositions(widthsRightToLeft: rtl.map { widths[$0] ?? (regs[$0]!.length == NSStatusItem.squareLength ? 30 : 60) }, base: base)
        for (b, p) in zip(rtl, at) {
            Prefs.d.removeObject(forKey: "NSStatusItem Visible " + b.autosave)
            Prefs.d.set(p, forKey: pos + b.autosave)
            written[b] = p
            let it = NSStatusBar.system.statusItem(withLength: regs[b]!.length)
            it.autosaveName = b.autosave
            it.isVisible = true  // a removed item with an autosaveName can come back hidden
            items[b] = it
            regs[b]!.configure(it)
            if let menu = it.menu { AppAppearance.apply(to: menu) }
        }
        rebuiltAt = Date()
        // first-run widths are guesses; if macOS shuffled anything, go again with the measured widths (once)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self else { return }
            if self.onScreen() != self.applied, !self.retried { self.retried = true; self.rebuild() } else { self.retried = false }
        }
    }

    /// macOS 26: dragging our icons out of the menu bar turns Mac Utils off in System Settings › Menu Bar. The items still
    /// exist in AppKit, but no menu bar window sits where they think they are, and with no Dock icon there's no way back.
    /// (Control Center owns every item's window on macOS 26, so match by frame, not by our pid.)
    var hiddenBySystem: Bool {
        let ours = items.values.compactMap { $0.button?.window?.frame }.filter { $0.width > 0 }
        guard !ours.isEmpty else { return false }
        let level = Int(CGWindowLevelForKey(.statusWindow))
        let bar = (CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] ?? []).compactMap { w -> CGRect? in
            guard w[kCGWindowLayer as String] as? Int == level, let b = w[kCGWindowBounds as String] as? NSDictionary else { return nil }
            return CGRect(dictionaryRepresentation: b)
        }
        return !ours.contains { f in bar.contains { abs($0.minX - f.minX) < 1 && abs($0.width - f.width) < 1 } }
    }

    /// "Not Now" on the alert below: launch stops asking until the items are visible again.
    static let hiddenNotNowKey = "menubar.hiddenNotNow"

    /// Point at the switch only macOS can flip back. True if the user went to Menu Bar settings.
    @discardableResult func offerToUnhide() -> Bool {
        let a = NSAlert()
        a.messageText = "Mac Utils is hidden from the menu bar"
        a.informativeText = "macOS turns an app off when its icons are dragged out of the menu bar. Turn Mac Utils back on under System Settings › Menu Bar › Allow in the Menu Bar."
        a.addButton(withTitle: "Open Menu Bar Settings")
        a.addButton(withTitle: "Not Now")
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { Prefs.d.set(true, forKey: Self.hiddenNotNowKey); return false }
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.ControlCenter-Settings.extension")!)
        return true
    }

    /// A menu that belongs to one of our menu bar items (or one of its submenus).
    func ownsMenu(_ m: NSMenu) -> Bool {
        var top = m
        while let s = top.supermenu { top = s }
        return items.values.contains { $0.menu === top } || ownMenus.contains { $0 === top }
    }
    /// Menus attached to an item only while it's clicked (Keep Awake) register here.
    var ownMenus: [NSMenu] = []

    func applyAppearance() {
        items.values.compactMap(\.menu).forEach { AppAppearance.apply(to: $0) }
        ownMenus.forEach { AppAppearance.apply(to: $0) }
    }

    static func contains(_ b: BarItem) -> Bool { order.contains(b) }
    static func set(_ b: BarItem, _ on: Bool) {
        if on, let m = b.metric, !m.enabled { Prefs.d.set(true, forKey: m.key("enabled")) }  // re-adding a turned-off metric tracks it again
        var o = order.filter { $0 != b }
        if on { o.insert(b, at: 0) }  // new items go leftmost, like macOS does
        if !o.isEmpty { order = o }
    }
}

/// Anchor rect (screen coordinates) of a status item's button, for panels that open under it.
func anchorRect(_ item: NSStatusItem?) -> NSRect? {
    guard let b = item?.button, let w = b.window else { return nil }
    return w.convertToScreen(b.convert(b.bounds, to: nil))
}

/// Status item whose left click opens an NSMenu holding a SwiftUI view (+ a "<Feature> Settings…" row),
/// like Apple's Control Center items. Rebuilt each time it opens, so it's always current.
final class ViewMenu: NSObject, NSMenuDelegate {
    let menu = NSMenu()
    private let content: () -> AnyView
    private let page: SettingsPage
    var onOpen: () -> Void = {}
    var onClose: () -> Void = {}

    init(page: SettingsPage, _ content: @escaping () -> AnyView) {
        self.page = page
        self.content = content
        super.init()
        AppAppearance.apply(to: menu)
        menu.delegate = self
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let host = NSHostingView(rootView: content().tint(accent))
        host.frame.size = host.fittingSize
        let mi = NSMenuItem()
        mi.view = host
        menu.addItem(mi)
        menu.addItem(.separator())
        let s = NSMenuItem(title: "\(page.rawValue) Settings…", action: #selector(settings), keyEquivalent: "")
        s.target = self
        menu.addItem(s)
    }
    func menuWillOpen(_ menu: NSMenu) { onOpen() }
    func menuDidClose(_ menu: NSMenu) { onClose() }
    @objc func settings() { openSettingsPage(page) }
}

/// Jumps Settings to a page (set by App at launch).
var openSettingsPage: (SettingsPage) -> Void = { _ in }

/// Toggle that adds/removes one item from the menu bar (used on features' own settings pages).
struct BarToggle: View {
    let item: BarItem
    var title = "Show in the menu bar"
    @AppStorage(MenuBar.key) private var raw = ""
    var body: some View {
        Toggle(title, isOn: Binding(get: { _ = raw; return MenuBar.contains(item) }, set: { MenuBar.set(item, $0) }))
    }
}

// MARK: - Settings › Menu Bar

struct MenuBarItemsPage: View {
    @AppStorage(MenuBar.key) private var raw = ""

    var body: some View {
        let order = { _ = raw; return MenuBar.order }()
        let hidden = BarItem.allCases.filter { !order.contains($0) }
        Form {
            Section {
                List {
                    ForEach(order) { b in row(b, shown: true, canRemove: order.count > 1) }
                        .onMove { from, to in
                            var o = order
                            o.move(fromOffsets: from, toOffset: to)
                            MenuBar.order = o
                        }
                }
                .frame(minHeight: CGFloat(order.count) * 29)
            } header: { Text("In the menu bar, left to right") } footer: {
                Text("Drag to reorder, or ⌘-drag icons in the menu bar.")
            }
            if !hidden.isEmpty {
                Section("Add") { ForEach(hidden) { b in row(b, shown: false, canRemove: false) } }
            }
            Section {
                Text("To avoid duplicates, hide Apple's Battery and Sound in System Settings › Control Center.")
                    .font(.callout).foregroundStyle(.secondary)
                Button("Open Control Center Settings…") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.ControlCenter-Settings.extension")!)
                }
            } header: { Text("Apple's menu bar items") }
        }
        .formStyle(.grouped)
    }

    func row(_ b: BarItem, shown: Bool, canRemove: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: b.icon).frame(width: 20).foregroundStyle(shown ? accent : .secondary)
            Text(b.title)
            if b.replacesApple { Text("replaces Apple's").font(.caption).foregroundStyle(.tertiary) }
            Spacer()
            Button { openSettingsPage(b.page) } label: { Image(systemName: "gearshape") }
                .buttonStyle(.borderless).help("\(b.title) settings")
            if shown {
                Button { MenuBar.set(b, false) } label: { Image(systemName: "minus.circle.fill").foregroundStyle(.red) }
                    .buttonStyle(.borderless).disabled(!canRemove).help(canRemove ? "Remove" : "Keep at least one item")
            } else {
                Button { MenuBar.set(b, true) } label: { Image(systemName: "plus.circle.fill").foregroundStyle(.green) }
                    .buttonStyle(.borderless).help("Add to the menu bar")
            }
        }
        .padding(.vertical, 2)
    }
}

/// Apple-style menu row: a full-width rounded highlight while the pointer is over it.
struct HoverRow<Content: View>: View {
    let action: () -> Void
    @ViewBuilder let content: Content
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            content
                .padding(.horizontal, 8).padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 7).fill(hover ? Color.primary.opacity(0.1) : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}
