import AppKit
import Carbon.HIToolbox
import SwiftUI

// Radial quick panel: a three-finger trackpad click (or an optional shortcut) opens a ring of tiles around the pointer.
// Finger count comes from the private MultitouchSupport framework (loaded at runtime; the feature just stays off if
// it's missing); the click itself is caught and swallowed by a CGEvent tap, which needs Accessibility.

/// Tile centres on a circle, first one at the top, going clockwise. (SwiftUI coordinates: y grows downward.)
func ringPositions(_ n: Int, radius r: CGFloat) -> [CGPoint] {
    (0..<n).map { i in
        let a = -Double.pi / 2 + Double(i) * 2 * .pi / Double(max(1, n))
        return CGPoint(x: r * cos(a), y: r * sin(a))
    }
}

/// Three-finger click → open the panel. Two or four fingers, or no recent touch frame, pass through.
func isQuickClick(fingers: Int32, frameAge: Double) -> Bool { fingers == 3 && frameAge < 0.25 }

// MARK: - Multitouch (private framework, C callbacks → globals)

private var mtFingers: Int32 = 0
private var mtLastFrame: Double = 0
/// The device list must stay alive: if it's released, the devices go with it and the callbacks silently stop
/// (MiddleClick keeps its list in a long-lived property for the same reason).
private var mtDevices: [AnyObject] = []

private typealias MTContactCallback = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32
private let mtCallback: MTContactCallback = { _, _, n, _, _ in
    mtFingers = n
    mtLastFrame = ProcessInfo.processInfo.systemUptime
    return 0
}

/// Starts the touch callback on every trackpad. False if the private framework or its symbols aren't there.
private func startMultitouch() -> Bool {
    guard let h = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_NOW),
          let createList = dlsym(h, "MTDeviceCreateList"), let register = dlsym(h, "MTRegisterContactFrameCallback"),
          let start = dlsym(h, "MTDeviceStart") else { return false }
    typealias CreateList = @convention(c) () -> Unmanaged<CFArray>?
    typealias Register = @convention(c) (UnsafeMutableRawPointer, MTContactCallback) -> Void
    typealias Start = @convention(c) (UnsafeMutableRawPointer, Int32) -> Void
    guard let list = unsafeBitCast(createList, to: CreateList.self)()?.takeRetainedValue() as? [AnyObject], !list.isEmpty else { return false }
    mtDevices = list
    for d in list {
        let dev = Unmanaged.passUnretained(d).toOpaque()
        unsafeBitCast(register, to: Register.self)(dev, mtCallback)
        unsafeBitCast(start, to: Start.self)(dev, 0)
    }
    return true
}

// MARK: - Controller

final class QuickPanel: NSObject, ObservableObject {
    static let shared = QuickPanel()
    @Published private(set) var touchOK = false
    @Published private(set) var tapOK = false
    private var tap: CFMachPort?
    private var swallowUp = false
    private var panel: RingPanel?
    private var outsideMonitors: [Any] = []
    var openSettings: () -> Void = {}

    static var enabled: Bool { Prefs.d.object(forKey: "quick.enabled") as? Bool ?? true }
    static var radius: Double { Prefs.d.object(forKey: "quick.radius") as? Double ?? 100 }

    func setUp(openSettings: @escaping () -> Void) {
        self.openSettings = openSettings
        HotKey.quickPanel.action = { [weak self] in self?.toggle(at: NSEvent.mouseLocation) }
        HotKey.quickPanel.registerSaved()
        touchOK = startMultitouch()
        // after sleep the trackpad devices are recreated; register again (MiddleClick waits a few seconds too)
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self?.touchOK = startMultitouch() }
        }
        apply()
        Prefs.d.set("touch \(touchOK) tap \(tapOK)", forKey: "quick.status")  // readable with `defaults read`
        // ask once for Accessibility (needed to catch the click); the 5 s retry below picks it up when granted
        if QuickPanel.enabled, touchOK, !accessibilityTrusted(), !Prefs.d.bool(forKey: "quick.askedAX") {
            Prefs.d.set(true, forKey: "quick.askedAX")
            _ = accessibilityTrusted(prompt: true)
        }
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in self?.apply() }
        // Accessibility can be granted later: retry the tap now and then until it works
        Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            guard let self, self.tap == nil else { return }
            self.apply()
            Prefs.d.set("touch \(self.touchOK) tap \(self.tapOK)", forKey: "quick.status")
        }
    }

    func apply() {
        let want = QuickPanel.enabled && touchOK
        if want, tap == nil, accessibilityTrusted() { installTap() }
        if !want, let t = tap { CGEvent.tapEnable(tap: t, enable: false); tap = nil; tapOK = false }
    }

    private func installTap() {
        let mask = [CGEventType.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp].reduce(0) { $0 | (1 << $1.rawValue) }
        let me = Unmanaged.passUnretained(self).toOpaque()
        guard let t = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
                                        eventsOfInterest: CGEventMask(mask), callback: { _, type, event, info in
            let qp = Unmanaged<QuickPanel>.fromOpaque(info!).takeUnretainedValue()
            return qp.handle(type, event)
        }, userInfo: me) else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, t, 0), .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        tap = t
        tapOK = true
    }

    private func handle(_ type: CGEventType, _ e: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(e)
        }
        if type == .leftMouseDown || type == .rightMouseDown {
            let f = mtFingers, age = ProcessInfo.processInfo.systemUptime - mtLastFrame
            DispatchQueue.main.async { Prefs.d.set("fingers \(f) frame age \(String(format: "%.2f", age))s", forKey: "quick.lastClick") }
        }
        if type == .leftMouseUp || type == .rightMouseUp, swallowUp { swallowUp = false; return nil }
        // three fingers down can register as a right click when "click with two fingers" is on, so catch both
        if type == .leftMouseDown || type == .rightMouseDown, isQuickClick(fingers: mtFingers, frameAge: ProcessInfo.processInfo.systemUptime - mtLastFrame) {
            swallowUp = true
            DispatchQueue.main.async { self.toggle(at: NSEvent.mouseLocation) }
            return nil
        }
        return Unmanaged.passUnretained(e)
    }

    func toggle(at p: NSPoint) {
        if panel?.isVisible == true { return hide() }
        let tiles = QuickTile.saved.filter { Feature.shows(Feature.of($0)) }
        let r = CGFloat(QuickPanel.radius), side = 2 * (r + 50)
        let p0 = NSRect(x: p.x - side / 2, y: p.y - side / 2, width: side, height: side)
        let pan = panel ?? RingPanel()
        panel = pan
        pan.contentView = NSHostingView(rootView: RingView(tiles: tiles, radius: r, run: { [weak self] t in self?.hide(); self?.run(t) },
                                                           close: { [weak self] in self?.hide() }))
        pan.setFrame(p0, display: true)
        pan.makeKeyAndOrderFront(nil)
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown]
        // global = other apps; local = our own windows (Settings, Notepad…), which the global monitor never sees
        outsideMonitors = [NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in self?.hide() },
                           NSEvent.addLocalMonitorForEvents(matching: clicks) { [weak self] e in
                               if e.window !== self?.panel { self?.hide() }
                               return e
                           }].compactMap { $0 }
    }

    func hide() {
        panel?.orderOut(nil)
        outsideMonitors.forEach(NSEvent.removeMonitor)
        outsideMonitors = []
    }

    func run(_ t: QuickTile) {
        switch t {
        case .app(let path): NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: .init())
        case .url(let u): if let url = URL(string: u.contains("://") ? u : "https://" + u) { NSWorkspace.shared.open(url) }
        case .builtin(let b):
            switch b {
            case .notepad: Notepad.shared.show()
            case .clipboard: Clipboard.shared.toggle()
            case .mixer: Mixer.shared.togglePanel()
            case .wifi: Wifi.shared.togglePanel()
            case .keepAwake:
                let a = KeepAwake.shared, c = Awake.defaultChip
                a.active ? a.stop() : a.start(c.label, until: c.secs.map { Date().addingTimeInterval($0) })
            case .playPause: NowPlaying.shared.start(); NowPlaying.shared.command("playpause")
            case .next: NowPlaying.shared.start(); NowPlaying.shared.command("next track")
            case .previous: NowPlaying.shared.start(); NowPlaying.shared.command("previous track")
            case .settings: openSettings()
            case .lock: postKey(kVK_ANSI_Q, [.maskControl, .maskCommand])  // the system's own Lock Screen shortcut
            case .screenshot: NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Screenshot.app"))
            case .missionControl: NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Mission Control.app"))
            case .textGrab: TextGrab.start()
            }
        }
    }

    private func postKey(_ key: Int, _ flags: CGEventFlags) {
        let src = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(key), keyDown: down)
            e?.flags = flags
            e?.post(tap: .cghidEventTap)
        }
    }
}

final class RingPanel: NSPanel {
    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        appearance = NSAppearance(named: .darkAqua)
        backgroundColor = .clear
        hasShadow = false
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        hidesOnDeactivate = false
    }
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { QuickPanel.shared.hide() }
}

// MARK: - Ring UI

func tileIcon(_ t: QuickTile, size: CGFloat) -> some View {
    Group {
        switch t {
        case .builtin(let b): Image(systemName: b.icon).font(.system(size: size * 0.42, weight: .semibold))
        case .app(let p): Image(nsImage: NSWorkspace.shared.icon(forFile: p)).resizable().frame(width: size * 0.66, height: size * 0.66)
        case .url: Image(systemName: "globe").font(.system(size: size * 0.42, weight: .semibold))
        }
    }
}

struct RingView: View {
    let tiles: [QuickTile], radius: CGFloat
    var preview = false
    var run: (QuickTile) -> Void = { _ in }
    var close: () -> Void = {}
    @State private var shown = false
    @State private var hover: QuickTile?
    let tile: CGFloat = 54

    var body: some View {
        let pos = ringPositions(tiles.count, radius: radius)
        ZStack {
            // solid black disc between the centre and the ring of tiles
            Circle().fill(Color.black.opacity(0.92))
                .overlay(Circle().strokeBorder(Color.white.opacity(0.12), lineWidth: 1))
                .frame(width: 2 * radius, height: 2 * radius)  // edge runs through the tile centres, so tiles stick out halfway
                .shadow(color: .black.opacity(0.4), radius: 12, y: 4)
                .scaleEffect(shown ? 1 : 0.4).opacity(shown ? 1 : 0)
            // the whole donut is the hit area: each tile owns the wedge around it, not just its circle
            if let h = hover, let i = tiles.firstIndex(of: h), tiles.count > 1 {
                Wedge(index: i, count: tiles.count, inner: 36, outer: radius)  // stop at the disc edge
                    .fill(accent.opacity(0.22)).allowsHitTesting(false)
            }
            Color.clear.contentShape(Wedge(index: 0, count: 1, inner: 36, outer: radius + 50))
                .onContinuousHover { phase in
                    if case .active(let p) = phase { hover = slice(at: p) } else { hover = nil }
                }
                .onTapGesture { if let h = hover { run(h) } }
            ForEach(Array(tiles.enumerated()), id: \.element.id) { i, t in
                Button { run(t) } label: {
                    tileIcon(t, size: tile).foregroundStyle(.white)
                        .frame(width: tile, height: tile)
                        .background(Circle().fill(hover == t ? accent.opacity(0.7) : Color.black.opacity(0.45)))
                        .background(.ultraThinMaterial, in: Circle())
                        .overlay(Circle().strokeBorder(Color.white.opacity(0.22), lineWidth: 1))
                        .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
                }
                .buttonStyle(.plain)
                .allowsHitTesting(false)  // the donut layer above handles hover + click
                .scaleEffect(shown ? (hover == t ? 1.15 : 1) : 0.3)
                .offset(x: shown ? pos[i].x : 0, y: shown ? pos[i].y : 0)
                .opacity(shown ? 1 : 0)
                .animation(.spring(response: 0.34, dampingFraction: 0.72).delay(preview ? 0 : Double(i) * 0.018), value: shown)
                .animation(.spring(response: 0.25, dampingFraction: 0.7), value: hover)
            }
            // centre: shows the hovered tile's name; click to close
            Button(action: close) {
                VStack(spacing: 2) {
                    if let h = hover { Text(h.title).font(.system(size: 10, weight: .semibold)).lineLimit(2).multilineTextAlignment(.center) }
                    else { Image(systemName: "xmark").font(.system(size: 14, weight: .bold)) }
                }
                .foregroundStyle(.white).frame(width: 72, height: 72)
                .background(Circle().fill(Color.black.opacity(0.55)))
                .background(.ultraThinMaterial, in: Circle())
                .overlay(Circle().strokeBorder(Color.white.opacity(0.22), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .scaleEffect(shown ? 1 : 0.5).opacity(shown ? 1 : 0)
            .animation(.spring(response: 0.3, dampingFraction: 0.75), value: shown)
        }
        .frame(width: 2 * (radius + 50), height: 2 * (radius + 50))
        .preferredColorScheme(.dark)
        .onAppear { if preview { shown = true } else { DispatchQueue.main.async { shown = true } } }
    }

    /// Tile whose wedge contains `p` (view coords), or nil inside the centre button / outside the ring.
    private func slice(at p: CGPoint) -> QuickTile? {
        let c = radius + 50, dx = p.x - c, dy = p.y - c
        let d = (dx * dx + dy * dy).squareRoot()
        guard !tiles.isEmpty, d > 36, d < radius + 50 else { return nil }
        return tiles[ringSlice(angle: atan2(dy, dx), count: tiles.count)]
    }
}

/// Index of the ring slot nearest `angle` (radians, y-down, slot 0 at the top, clockwise) — matches `ringPositions`.
func ringSlice(angle: Double, count n: Int) -> Int {
    let step = 2 * Double.pi / Double(n)
    let a = (angle + Double.pi / 2).truncatingRemainder(dividingBy: 2 * .pi) + 2 * .pi
    return Int((a / step).rounded()) % n
}

/// Annular sector centred on ring slot `index` (a full annulus when count == 1).
struct Wedge: Shape {
    let index: Int, count: Int, inner: CGFloat, outer: CGFloat
    func path(in rect: CGRect) -> Path {
        let c = CGPoint(x: rect.midX, y: rect.midY), step = 2 * Double.pi / Double(count)
        let mid = -Double.pi / 2 + Double(index) * step
        var p = Path()
        if count == 1 {
            p.addEllipse(in: CGRect(x: c.x - outer, y: c.y - outer, width: 2 * outer, height: 2 * outer))
            p.addEllipse(in: CGRect(x: c.x - inner, y: c.y - inner, width: 2 * inner, height: 2 * inner))
            return p.normalized(eoFill: true)
        }
        p.addArc(center: c, radius: outer, startAngle: .radians(mid - step / 2), endAngle: .radians(mid + step / 2), clockwise: false)
        p.addArc(center: c, radius: inner, startAngle: .radians(mid + step / 2), endAngle: .radians(mid - step / 2), clockwise: true)
        p.closeSubpath()
        return p
    }
}

// MARK: - Settings page

struct QuickPanelPage: View {
    @ObservedObject var qp = QuickPanel.shared
    @AppStorage("quick.enabled") private var enabled = true
    @AppStorage("quick.radius") private var radius = 100.0
    @State private var tiles = QuickTile.saved
    @State private var url = ""
    @State private var trusted = accessibilityTrusted()

    var body: some View {
        Form {
            Section {
                Toggle("Open with a three-finger click", isOn: $enabled)
                if !qp.touchOK {
                    Text("No trackpad found. Use the shortcut instead.")
                        .font(.caption).foregroundStyle(.orange)
                } else if enabled && !trusted {
                    LabeledContent("Accessibility") { Button("Grant Access…") { _ = accessibilityTrusted(prompt: true) } }
                }
                ShortcutRecorder(hotKey: HotKey.quickPanel, title: "Or open with a shortcut")
            } footer: {
                Text("Three-finger click opens the ring at the pointer. Esc closes it. Needs Accessibility.")
            }
            Section("Preview") {
                HStack { Spacer(); RingView(tiles: tiles, radius: radius, preview: true).scaleEffect(0.8).frame(height: 2 * (radius + 50) * 0.8); Spacer() }
                    .padding(.vertical, 4).background(RoundedRectangle(cornerRadius: 12).fill(Color.black.opacity(0.85)))
                LabeledContent("Ring size") {
                    HStack { Slider(value: $radius, in: 80...160).frame(width: 200); Text("\(Int(radius))").monospacedDigit().frame(width: 30) }
                }
            }
            Section {
                List {
                    ForEach(tiles) { t in
                        HStack(spacing: 10) {
                            Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary)
                            tileIcon(t, size: 30).frame(width: 22)
                            Text(t.title)
                            Spacer()
                            Button { tiles.removeAll { $0 == t }; QuickTile.saved = tiles } label: { Image(systemName: "minus.circle.fill").foregroundStyle(.red) }
                                .buttonStyle(.plain).help("Remove")
                        }
                    }
                    .onMove { f, to in tiles.move(fromOffsets: f, toOffset: to); QuickTile.saved = tiles }
                }
                .frame(minHeight: CGFloat(max(1, tiles.count)) * 30)
                HStack {
                    Menu("Add Tile") {
                        ForEach(QuickTile.Builtin.allCases.filter { !tiles.contains(.builtin($0)) }, id: \.self) { b in
                            Button { add(.builtin(b)) } label: { Label(b.title, systemImage: b.icon) }
                        }
                        Divider()
                        Button("App…") { pickApp() }
                    }
                    .fixedSize()
                    Spacer()
                    TextField("Add a website (claude.ai)", text: $url).frame(width: 220).onSubmit(addURL)
                    Button("Add", action: addURL).disabled(url.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            } header: { Text("Tiles (\(tiles.count) of 12)") } footer: { Text("Drag to reorder. The first tile is at the top.") }
        }
        .formStyle(.grouped)
        .navigationTitle("Quick Panel")
        .onAppear { tiles = QuickTile.saved }
        .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in trusted = accessibilityTrusted() }
    }

    func add(_ t: QuickTile) {
        guard tiles.count < 12, !tiles.contains(t) else { return NSSound.beep() }
        tiles.append(t)
        QuickTile.saved = tiles
    }
    func addURL() {
        let u = url.trimmingCharacters(in: .whitespaces)
        guard !u.isEmpty else { return }
        add(.url(u)); url = ""
    }
    func pickApp() {
        let p = NSOpenPanel()
        p.appearance = AppAppearance.current
        p.directoryURL = URL(fileURLWithPath: "/Applications")
        p.allowedContentTypes = [.application]
        p.allowsMultipleSelection = true
        guard p.runModal() == .OK else { return }
        p.urls.forEach { add(.app(path: $0.path)) }
    }
}
