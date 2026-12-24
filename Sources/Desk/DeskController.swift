import AppKit
import SwiftUI

// Desktop widgets: one borderless glass window per widget per screen, on a 180 pt grid.
// They can be dragged while Mac Utils' Settings window is open (that's "Edit Widgets").

let defaults = UserDefaults.standard
/// Just above the desktop icons (where Apple's desktop widgets sit, so right-click reaches them), below every app window.
let deskLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
let gridMargin: CGFloat = 20

func sizeOf(_ k: Kind) -> WSize {
    WSize(rawValue: defaults.string(forKey: "size.\(k.rawValue)") ?? "") ?? (k == .clock || k == .weather ? .small : .medium)
}

/// Whether one widget window is on screen: not covered by other windows, not on another Space, display awake.
final class DeskWindowState: ObservableObject {
    @Published var visible = true
    static let always = DeskWindowState()  // previews and snapshots outside a widget window
}
private struct DeskWindowKey: EnvironmentKey { static let defaultValue = DeskWindowState.always }
extension EnvironmentValues {
    var deskWindow: DeskWindowState {
        get { self[DeskWindowKey.self] }
        set { self[DeskWindowKey.self] = newValue }
    }
}

/// What DeskTimeline hands its content (`ctx.date`, like TimelineView's context).
struct DeskTick { let date: Date }

/// TimelineView that ticks every `every` seconds only while its widget window is visible; nil = only redraw on data
/// changes. Widgets usually sit under app windows, so this is most of their idle cost.
struct DeskTimeline<Content: View>: View {
    @Environment(\.deskWindow) private var win
    var from: Date = .now
    let every: TimeInterval?
    @ViewBuilder let content: (DeskTick) -> Content
    var body: some View { Ticker(win: win, from: from, every: every, content: content) }

    private struct Ticker: View {
        @ObservedObject var win: DeskWindowState
        let from: Date, every: TimeInterval?
        let content: (DeskTick) -> Content
        var body: some View {
            // one TimelineView whose schedule changes (not two branches), so the content keeps its identity and state
            TimelineView(.periodic(from: from, by: win.visible ? every ?? 86400 : 86400)) { content(DeskTick(date: $0.date)) }
        }
    }
}

/// Borderless windows can't take keyboard focus by default; the Notes widget needs it.
final class KeyWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}
/// The user's own on/off for a widget. Unset = hidden: new installs start with an empty desktop.
func widgetOff(_ k: Kind) -> Bool { defaults.object(forKey: "hidden.\(k.rawValue)") as? Bool ?? true }
func isHidden(_ k: Kind) -> Bool {
    widgetOff(k) || !Feature.widgets.on || !Feature.shows(Feature.of(k))
}

/// Widgets used to default to shown. Installs from before that (they have saved positions) keep what they had on screen.
func migrateWidgetsHiddenDefault() {
    guard !defaults.bool(forKey: "desk.hiddenDefault") else { return }
    defaults.set(true, forKey: "desk.hiddenDefault")
    guard Kind.allCases.contains(where: { defaults.object(forKey: "cell.\($0.rawValue)") != nil }) else { return }
    for k in Kind.allCases where defaults.object(forKey: "hidden.\(k.rawValue)") == nil { defaults.set(false, forKey: "hidden.\(k.rawValue)") }
}
var glassStyle: String { defaults.string(forKey: "glass") ?? "clear" }

/// Hosts the widget. Only draggable while editing; snaps to the grid on release.
final class DragHost: NSHostingView<AnyView> {
    var onDrop: (() -> Void)?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func rightMouseDown(with e: NSEvent) {
        if let menu { NSMenu.popUpContextMenu(menu, with: e, for: self) }  // don't depend on SwiftUI forwarding it
    }
    private var grab: NSPoint?  // cursor offset from the window origin while dragging
    override func mouseDown(with e: NSEvent) {
        guard desk.editing, let w = window else { return super.mouseDown(with: e) }
        grab = NSPoint(x: NSEvent.mouseLocation.x - w.frame.minX, y: NSEvent.mouseLocation.y - w.frame.minY)
    }
    override func mouseDragged(with e: NSEvent) {
        guard let grab, let w = window else { return super.mouseDragged(with: e) }
        w.setFrameOrigin(NSPoint(x: NSEvent.mouseLocation.x - grab.x, y: NSEvent.mouseLocation.y - grab.y))
    }
    override func mouseUp(with e: NSEvent) {
        guard grab != nil else { return super.mouseUp(with: e) }
        grab = nil
        onDrop?()
    }
}

final class Box: NSObject {
    let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
}

/// Frame for a widget at grid cell (col, row) counted from the top-left of `vf`, pulled in so it stays fully on screen.
func gridFrame(col: Int, row: Int, size: CGSize, in vf: NSRect) -> NSRect {
    let maxCol = max(0, Int((vf.width - 2 * gridMargin - size.width) / gridPitch))
    let maxRow = max(0, Int((vf.height - 2 * gridMargin - size.height) / gridPitch))
    let c = CGFloat(min(max(col, 0), maxCol)), r = CGFloat(min(max(row, 0), maxRow))
    return NSRect(x: vf.minX + gridMargin + c * gridPitch, y: vf.maxY - gridMargin - r * gridPitch - size.height,
                  width: size.width, height: size.height)
}

/// Nearest grid cell to a frame's top-left corner on `vf`.
func gridCell(of f: NSRect, in vf: NSRect) -> (col: Int, row: Int) {
    (max(0, Int(((f.minX - vf.minX - gridMargin) / gridPitch).rounded())), max(0, Int(((vf.maxY - gridMargin - f.maxY) / gridPitch).rounded())))
}

/// A widget's footprint on the grid, in cells.
struct Slot: Equatable { var id: String, col: Int, row: Int, w: Int, h: Int
    func overlaps(_ o: Slot) -> Bool { col < o.col + o.w && o.col < col + w && row < o.row + o.h && o.row < row + h }
}

/// No stacking: `moved` keeps its spot; anything it lands on is pushed down (cascading, so a whole row moves),
/// and anything pushed off the bottom goes to the first free spot to its right.
func resolveOverlaps(_ slots: [Slot], moved: String, cols: Int, rows: Int) -> [Slot] {
    guard let m = slots.first(where: { $0.id == moved }) else { return slots }
    var placed = [m]
    for var o in slots.filter({ $0.id != moved }).sorted(by: { ($0.row, $0.col) < ($1.row, $1.col) }) {
        let start = o
        while let blocker = placed.first(where: { $0.overlaps(o) }) { o.row = blocker.row + blocker.h }
        if o.row + o.h > rows {
            o = start
            search: for c in (start.col + 1)..<max(start.col + 2, cols - o.w + 1) {
                for r in 0...max(0, rows - o.h) {
                    let t = Slot(id: o.id, col: c, row: r, w: o.w, h: o.h)
                    if !placed.contains(where: { $0.overlaps(t) }) { o = t; break search }
                }
            }
        }
        placed.append(o)
    }
    return placed
}

final class Desk: NSObject, NSMenuDelegate {
    /// One window per widget per screen ("clock@69733382"): every widget is mirrored on every monitor at the same grid cell.
    var windows: [String: NSWindow] = [:]
    /// On-screen state per window (same keys), read by DeskTimeline and the widgets' data sources.
    var states: [String: DeskWindowState] = [:]
    var shown: Set<Kind>?  // visible widgets as of the last layout, to catch ones just turned back on
    var editing = false
    /// Opens Mac Utils' Settings on a page (set by App).
    var openSettings: (SettingsPage) -> Void = { _ in }
    var closeSettings: () -> Void = {}

    func start() {
        migrateDeskletsDefaults()
        migrateWidgetsHiddenDefault()
        layout()
        // monitors plugged in, unplugged or rearranged
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            self?.layout()
        }
    }

    func screenID(_ s: NSScreen) -> String {
        "\((s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.intValue ?? 0)"
    }

    /// The widget's grid cell, shared by every screen.
    func cell(_ k: Kind) -> (col: Int, row: Int)? {
        let p = (defaults.string(forKey: "cell.\(k.rawValue)") ?? "").split(separator: ",").compactMap { Int($0) }
        return p.count == 2 ? (p[0], p[1]) : nil
    }
    func setCell(_ k: Kind, _ c: (col: Int, row: Int)) { defaults.set("\(c.col),\(c.row)", forKey: "cell.\(k.rawValue)") }

    func layout(animate: Bool = false) {
        let visible = Set(Kind.allCases.filter { !isHidden($0) })
        if let before = shown { visible.subtracting(before).forEach(resolve) }  // widgets turned back on may land on others
        shown = visible
        let screens = NSScreen.screens, live = Set(screens.map(screenID))
        for (key, w) in windows where !live.contains(String(key.split(separator: "@").last ?? "")) {
            w.orderOut(nil)
            windows[key] = nil; states[key] = nil
        }
        for k in Kind.allCases {
            if cell(k) == nil { setCell(k, startingCell(k)) }
            for s in screens {
                let key = "\(k.rawValue)@\(screenID(s))"
                if isHidden(k) { windows[key]?.orderOut(nil) } else { show(k, on: s, key: key, animate: animate) }
            }
        }
    }

    func show(_ k: Kind, on screen: NSScreen, key: String, animate: Bool) {
        let c = cell(k)!, f = gridFrame(col: c.col, row: c.row, size: sizeOf(k).size, in: screen.visibleFrame)
        let w = windows[key] ?? makeWindow(k, key: key, frame: f)
        let glass = w.contentView as! NSGlassEffectView
        (glass.contentView as! DragHost).rootView = AnyView(WidgetView(kind: k, size: sizeOf(k), editing: editing)
            .environment(\.deskWindow, states[key] ?? .always))
        glass.style = glassStyle == "clear" ? .clear : .regular
        if w.frame != f { w.setFrame(f, display: true, animate: animate) }
        styleForEditing(w)
        w.orderFrontRegardless()
    }

    func makeWindow(_ k: Kind, key: String, frame: NSRect) -> NSWindow {
        let w = KeyWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        w.isOpaque = false
        w.appearance = AppAppearance.current
        w.backgroundColor = .clear
        w.hasShadow = false
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]  // stationary: stay put during Show Desktop / Mission Control
        w.isReleasedWhenClosed = false
        let glass = NSGlassEffectView()
        glass.cornerRadius = 22
        let host = DragHost(rootView: AnyView(EmptyView()))
        host.sizingOptions = []  // fixed frame: skip re-measuring the SwiftUI size on every update (was most of the idle CPU)
        host.onDrop = { [weak self, weak w] in if let w { self?.dropped(k, w) } }
        host.wantsLayer = true
        host.layer?.cornerRadius = 22
        let menu = NSMenu()
        AppAppearance.apply(to: menu)
        menu.title = k.rawValue
        menu.delegate = self
        host.menu = menu
        glass.contentView = host
        w.contentView = glass
        windows[key] = w
        states[key] = DeskWindowState()
        // covered, on another Space, or the display asleep: its timelines stop and data sources can pause
        NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: w, queue: .main) { [weak self, weak w] _ in
            guard let self, let w else { return }
            let on = w.isVisible && w.occlusionState.contains(.visible)
            if self.states[key]?.visible != on { self.states[key]?.visible = on }
            self.visibilityChanged()
        }
        return w
    }

    /// Kinds with at least one window on screen; data sources that only feed a widget run while theirs is visible.
    func visibilityChanged() {
        let on = Set(windows.compactMap { key, _ in states[key]?.visible == true ? Kind(rawValue: String(key.split(separator: "@")[0])) : nil })
        DeskStats.shared.setVisible(on.contains(.stats))
        Bluetooth.shared.setWidgetVisible(on.contains(.bluetooth))
    }

    /// Dragged on any screen: that grid cell becomes the widget's cell everywhere.
    func dropped(_ k: Kind, _ w: NSWindow) {
        guard let vf = (w.screen ?? NSScreen.main)?.visibleFrame else { return }
        setCell(k, gridCell(of: w.frame, in: vf))
        settle(k)
    }

    /// After `k` moves, resizes or comes back: push whatever it now covers out of the way, then lay out.
    func settle(_ k: Kind) {
        resolve(k)
        layout(animate: true)
    }

    func resolve(_ k: Kind) {
        let vf = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let cols = Int((vf.width - 2 * gridMargin + gutter) / gridPitch), rows = Int((vf.height - 2 * gridMargin + gutter) / gridPitch)
        let slots = Kind.allCases.filter { !isHidden($0) }.compactMap { o in
            cell(o).map { Slot(id: o.rawValue, col: $0.col, row: $0.row, w: sizeOf(o).cells.w, h: sizeOf(o).cells.h) }
        }
        for s in resolveOverlaps(slots, moved: k.rawValue, cols: cols, rows: rows) { setCell(Kind(rawValue: s.id)!, (s.col, s.row)) }
    }

    /// Where a widget starts: its old saved position if it had one, else the first free cell (columns from the top-left).
    func startingCell(_ k: Kind) -> (col: Int, row: Int) {
        let main = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let old = (defaults.string(forKey: "NSWindow Frame desklet.\(k.rawValue)") ?? "").split(separator: " ").compactMap { Double($0) }
        if old.count >= 4 {
            let f = NSRect(x: old[0], y: old[1], width: old[2], height: old[3])
            let vf = NSScreen.screens.first { $0.frame.contains(NSPoint(x: f.midX, y: f.midY)) }?.visibleFrame ?? main
            return gridCell(of: f, in: vf)
        }
        let me = sizeOf(k).cells
        let taken = Kind.allCases.filter { $0 != k && !isHidden($0) }.compactMap { o in cell(o).map { (o, $0) } }
        func free(_ c: Int, _ r: Int) -> Bool {
            !taken.contains { o, oc in
                let s = sizeOf(o).cells
                return c < oc.col + s.w && oc.col < c + me.w && r < oc.row + s.h && oc.row < r + me.h
            }
        }
        let cols = Int((main.width - 2 * gridMargin + gutter) / gridPitch), rows = Int((main.height - 2 * gridMargin + gutter) / gridPitch)
        for c in 0...max(0, cols - me.w) { for r in 0...max(0, rows - me.h) where free(c, r) { return (c, r) } }
        return (0, 0)
    }

    // MARK: Settings (while open, widgets can be dragged)

    /// On while the Settings window is open: widgets get a border and can be dragged.
    func setEditing(_ on: Bool) {
        guard on != editing else { return }
        editing = on
        layout()  // rebuild widgets so Notes switches between typing and dragging
    }

    func styleForEditing(_ w: NSWindow) {
        w.level = deskLevel
        let layer = (w.contentView as? NSGlassEffectView)?.contentView?.layer
        layer?.borderWidth = editing ? 2 : 0
        layer?.borderColor = accentNS.withAlphaComponent(0.9).cgColor
    }

    // MARK: Right-click menu

    func item(_ title: String, on: Bool = false, _ run: @escaping () -> Void) -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: #selector(fire(_:)), keyEquivalent: "")
        mi.target = self
        mi.representedObject = Box(run)
        mi.state = on ? .on : .off
        return mi
    }
    @objc func fire(_ mi: NSMenuItem) { (mi.representedObject as? Box)?.run() }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard let k = Kind(rawValue: menu.title) else { return }
        AppAppearance.apply(to: menu)
        menu.removeAllItems()
        for s in WSize.allCases {
            menu.addItem(item(s.title, on: sizeOf(k) == s) { defaults.set(s.rawValue, forKey: "size.\(k.rawValue)"); self.settle(k) })
        }
        if k == .clock {
            menu.addItem(.separator())
            menu.addItem(item("24-Hour Time", on: defaults.bool(forKey: "clock.24h")) { defaults.set(!defaults.bool(forKey: "clock.24h"), forKey: "clock.24h") })
            menu.addItem(item("Show Seconds", on: defaults.bool(forKey: "clock.seconds")) { defaults.set(!defaults.bool(forKey: "clock.seconds"), forKey: "clock.seconds") })
        }
        menu.addItem(.separator())
        let accentMenu = NSMenuItem(title: "Accent Color", action: nil, keyEquivalent: "")
        accentMenu.submenu = NSMenu()
        let current = accentNS.hex
        for p in accentPresets {
            let mi = item(p.name, on: current == p.hex) { self.setAccent(p.hex) }
            mi.image = swatch(NSColor(hex: p.hex)!)
            accentMenu.submenu!.addItem(mi)
        }
        accentMenu.submenu!.addItem(.separator())
        accentMenu.submenu!.addItem(item("Custom…", on: !accentPresets.contains { $0.hex == current }) {
            let panel = NSColorPanel.shared
            panel.appearance = AppAppearance.current
            panel.color = accentNS
            panel.showsAlpha = false
            panel.setTarget(self)
            panel.setAction(#selector(self.pickedColor(_:)))
            panel.level = .floating
            NSApp.activate(ignoringOtherApps: true)
            panel.orderFront(nil)
        })
        menu.addItem(accentMenu)
        menu.addItem(item(editing ? "Close Settings" : "Widget Settings…") { self.editing ? self.closeSettings() : self.openSettings(.widgets) })
        menu.addItem(item("Remove \(k.title)") { defaults.set(true, forKey: "hidden.\(k.rawValue)"); self.layout() })
    }
}

extension Desk {
    func setAccent(_ hex: String) { defaults.set(hex, forKey: "accent"); layout() }
    @objc func pickedColor(_ p: NSColorPanel) { setAccent(p.color.hex) }
    func swatch(_ c: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 12, height: 12), flipped: false) { r in
            c.setFill()
            NSBezierPath(ovalIn: r).fill()
            return true
        }
    }
}

let desk = Desk()

/// Widget settings and layout lived in the standalone Desklets app (com.jameshou.desklets); bring them over once.
func migrateDeskletsDefaults() {
    guard !defaults.bool(forKey: "desk.migrated"), let old = UserDefaults(suiteName: "com.jameshou.desklets")?.persistentDomain(forName: "com.jameshou.desklets") else { return }
    for (k, v) in deskletsKeys(old) where defaults.object(forKey: k) == nil { defaults.set(v, forKey: k) }
    defaults.set(true, forKey: "desk.migrated")
}

/// The Desklets settings worth keeping: layout, sizes, accent, glass, clock, timer, weather city, open notes.
func deskletsKeys(_ old: [String: Any]) -> [String: Any] {
    let prefixes = ["accent", "cell.", "clock.", "glass", "hidden.", "notes.open", "notes.current", "NSWindow Frame desklet.", "size.", "timer.", "weather."]
    return old.filter { k, _ in prefixes.contains(where: k.hasPrefix) }
}
