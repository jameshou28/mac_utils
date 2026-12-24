import AppKit
import Combine
import SwiftUI

// Dynamic island: a black notch-shaped panel at the top centre of each screen. Closed it hugs the notch
// (widening for a live activity: music, Claude working, Keep Awake); hovered it springs open to a row of modules.
// The window spans the screen's top strip but ignores the mouse except over the drawn island, so the menu bar keeps working.

enum IslandActivity: Equatable { case music, claude(Int), agentsWaiting(Int), agentsRunning(Int), awake, dictation(recording: Bool) }

/// What the closed island shows, by priority. Music lingers 3 s after playback stops.
/// Agent mode puts agents ahead of music, and paused music disappears immediately.
func islandActivity(hasTrack: Bool, lastPlaying: Date, now: Date, claudeBusy: Int, awake: Bool,
                    showMusic: Bool, showClaude: Bool, showAwake: Bool,
                    agentMode: Bool = false, agentsWaiting: Int = 0, agentsRunning: Int = 0) -> IslandActivity? {
    let music = showMusic && hasTrack && now.timeIntervalSince(lastPlaying) <= (agentMode ? 0 : 3)
    if agentMode, showClaude {
        if agentsWaiting > 0 { return .agentsWaiting(agentsWaiting) }
        if claudeBusy > 0 { return .claude(claudeBusy) }
        if agentsRunning > 0 { return .agentsRunning(agentsRunning) }
    }
    if music { return .music }
    if showClaude, claudeBusy > 0 { return .claude(claudeBusy) }
    if showAwake, awake { return .awake }
    return nil
}

/// Closed notch size: the real notch (between the menu bar's two halves) or a 185×32 pill without one.
func islandClosedSize(screenWidth: CGFloat, leftAux: CGFloat?, rightAux: CGFloat?, safeTop: CGFloat) -> CGSize {
    guard safeTop > 0, let l = leftAux, let r = rightAux else { return CGSize(width: 185, height: 32) }
    return CGSize(width: screenWidth - l - r + 4, height: safeTop)
}

enum IslandMetrics {
    static let openHeight: CGFloat = 190
    static let closedRadii = (top: CGFloat(6), bottom: CGFloat(14))
    static let openRadii = (top: CGFloat(19), bottom: CGFloat(24))
    static let inset: CGFloat = 12, spacing: CGFloat = 14
    static let heightRange: ClosedRange<Double> = 150...400, agentHeightRange: ClosedRange<Double> = 300...800
    /// Open height (Settings › Island). Agent mode has its own, larger one.
    static var height: CGFloat { CGFloat(Prefs.d.object(forKey: "island.height") as? Double ?? Double(openHeight)) }
    static var agentHeight: CGFloat { CGFloat(Prefs.d.object(forKey: "island.agentHeight") as? Double ?? 560) }
    /// Tall enough for the open island plus the files view; the panel ignores the mouse outside the drawn shape.
    /// Only as tall as the open island needs: the Files view's room only while it's showing.
    static var windowHeight: CGFloat { max(Island.agentMode ? agentHeight : height, Island.shared.filesOpen ? 620 : 0) + 70 }
}

/// Open width: as wide as its modules need (no fixed cap), at least room for the header, at most the screen − 40.
func islandOpenWidth(_ modules: [IslandModule], closedWidth: CGFloat, screenWidth: CGFloat) -> CGFloat {
    let content = modules.map(\.width).reduce(0, +) + CGFloat(max(0, modules.count - 1)) * IslandMetrics.spacing
    let chrome = 2 * (IslandMetrics.openRadii.top + IslandMetrics.inset)
    return min(screenWidth - 40, max(closedWidth + 260, content + chrome))
}

/// Closed width with a live activity: room for a (h−12)² item on each side of the notch.
func islandLiveWidth(closedWidth: CGFloat, height: CGFloat) -> CGFloat { closedWidth + 2 * (height - 12) + 20 }

/// A notification dropped out of the notch (NotchNotification-style): icon left of the notch, a dot right of it,
/// the message underneath. Click runs `action` (e.g. focus the Claude session's terminal).
struct IslandBanner: Equatable {
    let id = UUID()
    var icon: String, tint: Color, title: String, subtitle: String? = nil
    var action: (() -> Void)? = nil
    var image: NSImage? = nil  // an app icon in place of `icon`
    static func == (a: IslandBanner, b: IslandBanner) -> Bool { a.id == b.id }
}

/// Banner size: room for an icon square on each side of the notch, at least 380 wide; one line of text under it.
func islandBannerSize(closed: CGSize, subtitle: Bool) -> CGSize {
    CGSize(width: max(380, closed.width + 2 * (closed.height + 24)), height: closed.height + (subtitle ? 50 : 34))
}

/// Where a Claude notification goes: `notifyStyle` notch | system | both. No island → system.
func notifyTargets(style: String, islandOn: Bool) -> (notch: Bool, system: Bool) {
    let notch = islandOn && style != "system"
    return (notch, !notch || style == "both")
}

/// Shared live-activity state (one for all screens).
final class IslandState: ObservableObject {
    static let shared = IslandState()
    @Published private(set) var activity: IslandActivity?
    @Published private(set) var banner: IslandBanner?
    private var bannerTimer: DispatchWorkItem?
    private var lastPlaying = Date.distantPast, wasPlaying = false
    private var inputs: AnyCancellable?, linger: DispatchWorkItem?

    func start() {
        guard inputs == nil else { return }
        NowPlaying.shared.start()
        ClaudeStore.shared.start()
        NotifMirror.shared.start()
        // recompute when an input changes instead of every 0.5 s (dictation calls update() itself); @Published fires
        // before the value lands, so read it on the next main-queue turn
        inputs = Publishers.MergeMany(
            NowPlaying.shared.$track.map { _ in () }.eraseToAnyPublisher(),
            ClaudeStore.shared.$sessions.map { _ in () }.eraseToAnyPublisher(),
            KeepAwake.shared.$chip.map { _ in () }.eraseToAnyPublisher(),
            NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification).map { _ in () }.eraseToAnyPublisher()
        ).receive(on: DispatchQueue.main).sink { [weak self] in self?.update() }
        update()
    }

    /// Shows a banner for `seconds` (Settings › Notifications; longer while the pointer is over it; 0 = until clicked).
    /// Replaces the current one.
    func show(_ b: IslandBanner, seconds: Double = Prefs.bannerSeconds) {
        withAnimation(.interactiveSpring(duration: 0.5, extraBounce: 0.25)) { banner = b }
        bannerTimer?.cancel()
        if seconds > 0 { scheduleDismiss(b.id, after: seconds) }
    }
    /// A banner nobody asked for (agent ready, low battery, update, hotspot switch): skipped during a Focus, like macOS's own.
    /// Banners answering something you just did (export, OCR, dictation) use `show`.
    func alert(_ b: IslandBanner, seconds: Double = Prefs.bannerSeconds) { if !focusOn { show(b, seconds: seconds) } }
    func dismissBanner() {
        bannerTimer?.cancel()
        withAnimation(.spring(response: 0.4, dampingFraction: 1)) { banner = nil }
    }
    private func scheduleDismiss(_ id: UUID, after s: Double) {
        bannerTimer?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, self.banner?.id == id else { return }
            if Island.shared.hovering { return self.scheduleDismiss(id, after: 1.5) }
            self.dismissBanner()
        }
        bannerTimer = w
        DispatchQueue.main.asyncAfter(deadline: .now() + s, execute: w)
    }

    func update() {
        let np = NowPlaying.shared.track, now = Date()
        // music stays up 3 s after playback stops: note when it stopped, and check once more when that runs out
        if np?.playing == true { lastPlaying = now; wasPlaying = true; linger?.cancel() } else if wasPlaying {
            wasPlaying = false
            lastPlaying = now
            let w = DispatchWorkItem { [weak self] in self?.update() }
            linger = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.1, execute: w)
        }
        let d = Prefs.d
        let a = Dictation.shared.activity ?? islandActivity(  // dictating outranks everything
                               hasTrack: np != nil, lastPlaying: lastPlaying, now: now,
                               claudeBusy: ClaudeStore.shared.sessions.filter { $0.status == "busy" }.count,
                               awake: KeepAwake.shared.active,
                               showMusic: d.object(forKey: "island.live.music") as? Bool ?? true,
                               showClaude: d.object(forKey: "island.live.claude") as? Bool ?? true,
                               showAwake: d.bool(forKey: "island.live.awake"),
                               agentMode: Island.agentMode,
                               agentsWaiting: ClaudeStore.shared.sessions.filter { $0.status == "waiting" }.count,
                               agentsRunning: ClaudeStore.shared.sessions.filter { $0.status == "running" }.count)
        if a != activity { withAnimation(.spring(response: 0.42, dampingFraction: 0.8)) { activity = a } }
    }
}

/// One island per screen.
final class IslandVM: ObservableObject {
    let screenFrame: NSRect, closed: CGSize, hasNotch: Bool
    @Published var open = false
    @Published var hovering = false
    @Published var filesMode = false { didSet { if filesMode != oldValue { Island.shared.filesModeChanged() } } }
    @Published var filesHeight: CGFloat = 320  // measured from the Files view, so the notch hugs it
    @Published var modules = Island.modules()
    let state = IslandState.shared
    var openSettings: () -> Void = {}

    init(screen: NSScreen) {
        screenFrame = screen.frame
        closed = islandClosedSize(screenWidth: screen.frame.width, leftAux: screen.auxiliaryTopLeftArea?.width,
                                  rightAux: screen.auxiliaryTopRightArea?.width, safeTop: screen.safeAreaInsets.top)
        hasNotch = screen.safeAreaInsets.top > 0
    }

    var radii: (top: CGFloat, bottom: CGFloat) {
        open ? IslandMetrics.openRadii : state.banner != nil ? (IslandMetrics.closedRadii.top, 20) : IslandMetrics.closedRadii
    }

    /// The drawn shape's size, flares included.
    var size: CGSize {
        if open && filesMode {  // header + spacing + the Files view + bottom inset
            return CGSize(width: min(760, screenFrame.width - 40), height: min(max(24, closed.height) + 8 + filesHeight + IslandMetrics.inset, screenFrame.height - 60))
        }
        if open {
            let h = Island.agentMode && modules.contains(.claude) ? IslandMetrics.agentHeight : IslandMetrics.height
            return CGSize(width: islandOpenWidth(modules, closedWidth: closed.width, screenWidth: screenFrame.width), height: min(h, screenFrame.height - 60))
        }
        if let b = state.banner { return islandBannerSize(closed: closed, subtitle: b.subtitle != nil) }
        // closed content (boringNotch): an empty closedW − 20 spacer, or the live activity, plus 14 pt padding each side
        let w = state.activity == nil ? closed.width - 20 + 2 * IslandMetrics.closedRadii.bottom
                                      : islandLiveWidth(closedWidth: closed.width, height: closed.height)
        return CGSize(width: w, height: closed.height)
    }

    /// Where the island is on screen (for hover hit-testing). Reaches past the screen's top edge: NSRect.contains
    /// excludes maxY, and the pointer pinned at the very top sits exactly there.
    var hitRect: NSRect {
        let s = size
        return NSRect(x: screenFrame.midX - s.width / 2, y: screenFrame.maxY - s.height - 4, width: s.width, height: s.height + 12)
    }
}

final class IslandPanel: NSPanel {
    weak var vm: IslandVM?
    /// Only agent mode (typing into terminals) and the files view take the keyboard; otherwise clicks never steal focus.
    /// Takes the keyboard only while open in Workspace or Files; a closed island must never hold focus
    /// (Mission Control treats a key-capable panel like a normal window).
    override var canBecomeKey: Bool { vm?.open == true && (Island.agentMode || vm?.filesMode == true) }
    override var canBecomeMain: Bool { false }
}

final class Island {
    static let shared = Island()
    fileprivate var islands: [(panel: IslandPanel, vm: IslandVM)] = []
    private var monitors: [Any] = []
    private var pending: [ObjectIdentifier: DispatchWorkItem] = [:]
    private var bag = Set<AnyCancellable>()
    private(set) var presentingPanel = false
    var openSettings: () -> Void = {}

    static var enabled: Bool { Prefs.d.object(forKey: "island.enabled") as? Bool ?? true }
    static var allScreens: Bool { Prefs.d.object(forKey: "island.allScreens") as? Bool ?? true }
    static var hoverOpen: Bool { Prefs.d.object(forKey: "island.hoverOpen") as? Bool ?? true }
    static var hoverDelay: Double { Prefs.d.object(forKey: "island.hoverDelay") as? Double ?? 0.1 }
    /// The Agents module is shown at Workspace size: a terminal workspace that takes the keyboard,
    /// ranks agents above music and hides paused music. Any other size, or no Agents module, is the regular island.
    static var agentMode: Bool { IslandModule.claude.workspace && IslandModule.shown.contains(.claude) }
    /// Modules to show: agent mode hides Now Playing while nothing plays.
    static func modules(musicPlaying: Bool = NowPlaying.shared.track?.playing == true) -> [IslandModule] {
        agentMode ? IslandModule.visible(IslandModule.shown, musicPlaying: musicPlaying) : IslandModule.shown
    }

    func setUp(openSettings: @escaping () -> Void) {
        self.openSettings = openSettings
        if Prefs.d.bool(forKey: "island.agentMode") {  // the old "Full agent notch" switch is now the Agents module's Workspace size
            Prefs.d.set("workspace", forKey: "island.size.claude")
            if !IslandModule.enabled.contains(.claude) { IslandModule.enabled += [.claude] }
        }
        Prefs.d.removeObject(forKey: "island.agentMode")
        NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { [weak self] note in
            if note.object is IslandPanel { self?.track(NSEvent.mouseLocation) }
        }
        Mixer.shared.viewers.append { [weak self] in self?.islands.contains { $0.vm.open && $0.vm.modules.contains(.mixer) } ?? false }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in self?.rebuild() }
        func layoutKey() -> String { IslandModule.shown.map { $0.rawValue + ($0.workspace ? "w" : $0.small ? "s" : "") }.joined(separator: ",") }
        func heights() -> [CGFloat] { [IslandMetrics.height, IslandMetrics.agentHeight, IslandMetrics.windowHeight] }
        var last = (Island.enabled, Island.allScreens, layoutKey(), Island.agentMode, heights())
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            let now = (Island.enabled, Island.allScreens, layoutKey(), Island.agentMode, heights())
            if now.0 != last.0 || now.1 != last.1 || now.3 != last.3 { self?.rebuild() }
            else {
                if now.2 != last.2 { self?.islands.forEach { $0.vm.modules = Island.modules() } }
                if now.4 != last.4 {  // a height slider moved: grow the window, redraw at the new size
                    self?.resize()
                    self?.islands.forEach { $0.vm.objectWillChange.send() }
                }
            }
            last = now
        }
        rebuild()
    }

    func rebuild() {
        islands.forEach { $0.panel.orderOut(nil) }
        islands = []
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        bag = []
        guard Island.enabled || Dictation.shared.phase != nil else { return }  // dictation shows it even when it's off
        IslandState.shared.start()
        if Island.agentMode {
            NowPlaying.shared.$track.map { $0?.playing == true }.removeDuplicates().sink { [weak self] playing in
                DispatchQueue.main.async { self?.islands.forEach { $0.vm.modules = Island.modules(musicPlaying: playing) } }
            }.store(in: &bag)
        }
        let notched = NSScreen.screens.first { $0.safeAreaInsets.top > 0 }
        let screens = Island.allScreens ? NSScreen.screens : [notched ?? NSScreen.main].compactMap { $0 }
        for s in screens {
            let vm = IslandVM(screen: s)
            vm.openSettings = openSettings
            let p = IslandPanel(contentRect: Island.frame(s.frame), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.isFloatingPanel = true
            p.becomesKeyOnlyIfNeeded = true  // buttons don't take the keyboard (or pin the notch open); text fields and the terminal do
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = false
            p.isMovable = false
            p.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)
            // transient: Mission Control hides it, so it never covers the desktop names along the top
            p.collectionBehavior = [.fullScreenAuxiliary, .transient, .canJoinAllSpaces, .ignoresCycle]
            p.appearance = NSAppearance(named: .darkAqua)
            p.ignoresMouseEvents = true
            p.acceptsMouseMovedEvents = true
            p.vm = vm
            let host = NSHostingView(rootView: IslandView(vm: vm))
            host.sizingOptions = []  // fixed full-width frame: no per-update size measuring
            p.contentView = host
            p.setFrame(Island.frame(s.frame), display: true)
            p.orderFrontRegardless()
            islands.append((p, vm))
            // the activity changes the closed width: re-check hover against the new shape
            IslandState.shared.$activity.sink { [weak self] _ in DispatchQueue.main.async { self?.track(NSEvent.mouseLocation) } }.store(in: &bag)
            IslandState.shared.$banner.sink { [weak self] _ in DispatchQueue.main.async { self?.track(NSEvent.mouseLocation) } }.store(in: &bag)
        }
        let events: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged]
        if let g = NSEvent.addGlobalMonitorForEvents(matching: events, handler: { [weak self] _ in self?.track(NSEvent.mouseLocation) }) { monitors.append(g) }
        if let l = NSEvent.addLocalMonitorForEvents(matching: events, handler: { [weak self] e in self?.track(NSEvent.mouseLocation); return e }) { monitors.append(l) }
        // two-finger swipe (or wheel) over a banner dismisses it; the panel only gets scrolls while the pointer is on it
        // (not `self?.swipe(e) ?? e`: optional chaining turns swipe's nil, "consume it", back into e)
        if let s = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel, handler: { [weak self] e in
            guard let self else { return e }
            return self.swipe(e)
        }) { monitors.append(s) }
    }

    private var swiped: CGFloat = 0
    private func swipe(_ e: NSEvent) -> NSEvent? {
        let p = NSEvent.mouseLocation
        guard IslandState.shared.banner != nil, islands.contains(where: { !$0.vm.open && $0.vm.hitRect.contains(p) }) else { return e }
        if e.phase == .began { swiped = 0 }
        swiped += abs(e.scrollingDeltaX) + abs(e.scrollingDeltaY) * (e.hasPreciseScrollingDeltas ? 1 : 10)
        if swiped > 30 { swiped = 0; IslandState.shared.dismissBanner() }  // ponytail: any direction; follow-the-finger drag if it feels abrupt
        return nil
    }

    static func frame(_ screen: NSRect) -> NSRect {
        NSRect(x: screen.minX, y: screen.maxY - IslandMetrics.windowHeight, width: screen.width, height: IslandMetrics.windowHeight)
    }
    func resize() { islands.forEach { $0.panel.setFrame(Island.frame($0.vm.screenFrame), display: true) } }

    /// Hover in → take the mouse (and open after the delay); hover out → let clicks through and close shortly after.
    func track(_ p: NSPoint) {
        guard !presentingPanel else { return }
        for (panel, vm) in islands {
            // most moves are nowhere near a notch: a closed, unhovered island skips the hit test (it reads settings)
            // unless the pointer is in the band at the top-middle of its screen
            let f = vm.screenFrame
            if !vm.hovering, !vm.open, !panel.isKeyWindow,
               p.y < f.maxY - 160 || p.y > f.maxY + 1 || abs(p.x - f.midX) > 520 {
                if !panel.ignoresMouseEvents { panel.ignoresMouseEvents = true }
                continue
            }
            let dragging = NSEvent.pressedMouseButtons & 1 != 0
            let inside = vm.hitRect.contains(p)
            if panel.ignoresMouseEvents == inside { panel.ignoresMouseEvents = !inside }
            // dragging images/PDFs onto the island opens it straight into Files; dropping anywhere there adds them
            if inside, dragging, !vm.filesMode, Feature.fileTools.on, FileDropWheel.shared.dragHasFiles() {
                pending[ObjectIdentifier(vm)]?.cancel()
                vm.hovering = true; vm.filesMode = true
                withAnimation(.spring(response: 0.42, dampingFraction: 0.8)) { vm.open = true }
                continue
            }
            if !inside && panel.isKeyWindow { continue }
            guard inside != vm.hovering else { continue }
            let key = ObjectIdentifier(vm)
            pending[key]?.cancel()
            withAnimation(.interactiveSpring(response: 0.38, dampingFraction: 0.8)) { vm.hovering = inside }
            let work = DispatchWorkItem { [weak vm, weak panel] in
                guard let vm, vm.hovering == inside else { return }
                if !inside && panel?.isKeyWindow == true { return }
                if inside && (!Island.hoverOpen || IslandState.shared.banner != nil) { return }  // hovering a banner keeps it, doesn't open
                vm.open = inside  // the view's own .animation(value: open) springs it, like boringNotch
                if !inside { vm.filesMode = false; if let panel { Island.shared.dropKey(panel) } }
            }
            pending[key] = work
            DispatchQueue.main.asyncAfter(deadline: .now() + (inside ? Island.hoverDelay : 0.1), execute: work)
        }
    }

    /// Hide the floating notch while a picker is open, keeping its view and selection intact.
    func present(_ picker: NSOpenPanel, completion: @escaping (NSApplication.ModalResponse) -> Void) {
        guard !presentingPanel else { return }
        presentingPanel = true
        pending.values.forEach { $0.cancel() }; pending.removeAll()
        let visible = islands.filter { $0.panel.isVisible }
        let returnWindow = NSApp.keyWindow ?? visible.first(where: { $0.vm.open })?.panel
        visible.forEach { $0.panel.orderOut(nil) }
        NSApp.activate()
        picker.begin { response in
            completion(response)
            self.presentingPanel = false
            visible.forEach { $0.panel.orderFrontRegardless() }
            if let returnWindow { returnWindow.makeKeyAndOrderFront(nil) }
        }
    }

    var hovering: Bool { islands.contains { $0.vm.hovering } }
    func openFiles() {
        guard Feature.fileTools.on else { return }
        guard let (panel, vm) = islands.first(where: { $0.vm.screenFrame.contains(NSEvent.mouseLocation) }) ?? islands.first else {
            openSettingsPage(.fileTools); return
        }
        vm.filesMode = true; vm.open = true
        panel.makeKey()
    }
    func toggleAgents() {
        guard let (panel, vm) = islands.first(where: { $0.vm.screenFrame.contains(NSEvent.mouseLocation) }) ?? islands.first else {
            openSettingsPage(.agents); return
        }
        if vm.open && panel.isKeyWindow {
            TerminalConsole.shared.close()
            finishInput()
        } else {
            vm.open = true
            vm.filesMode = false
            panel.makeKey()
        }
    }
    func focusForInput() {
        islands.first(where: { $0.vm.open && $0.vm.hovering })?.panel.makeKey()
    }
    func finishInput() {
        for (panel, vm) in islands where panel.isKeyWindow {
            vm.open = false
            vm.filesMode = false
            dropKey(panel)
        }
    }
    /// A nonactivating panel keeps key status after it closes (resignKey only notifies); ordering it out and back drops it.
    func dropKey(_ panel: IslandPanel) {
        guard panel.isKeyWindow else { return }
        panel.orderOut(nil); panel.orderFrontRegardless()
    }
    var filesOpen: Bool { islands.contains { $0.vm.filesMode } }
    /// Grow the window before the Files view opens; shrink it after the close animation.
    func filesModeChanged() {
        if filesOpen { resize() }
        else { DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { if !self.filesOpen { self.resize() } } }
    }

    /// Click on a closed island (when hover-open is off).
    func open(_ vm: IslandVM) {
        withAnimation(.interactiveSpring(response: 0.38, dampingFraction: 0.8, blendDuration: 0)) { vm.open = true }
    }
}

@MainActor
func pickerSelftest() throws {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.regular)
    NSApp.finishLaunching()
    guard let screen = NSScreen.main else { throw AgentBridge.failure("No screen available for the picker check.") }
    let island = Island(), vm = IslandVM(screen: screen)
    let panel = IslandPanel(contentRect: Island.frame(screen.frame), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.vm = vm
    panel.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)
    island.islands = [(panel, vm)]
    defer { panel.orderOut(nil) }
    let interactive = CommandLine.arguments.contains("--interactive")
    for accept in (interactive ? [false, true] : [false]) {
        vm.open = true; vm.filesMode = true
        panel.makeKeyAndOrderFront(nil)
        let picker = NSOpenPanel()
        picker.title = "Mac Utils picker check"
        picker.canChooseFiles = false; picker.canChooseDirectories = true
        picker.directoryURL = URL(fileURLWithPath: "/tmp", isDirectory: true)
        var result: NSApplication.ModalResponse?
        island.present(picker) { result = $0 }
        guard island.presentingPanel, !panel.isVisible else { throw AgentBridge.failure("The notch covered its picker.") }
        island.track(NSPoint(x: -1000, y: -1000))
        guard vm.open, vm.filesMode else { throw AgentBridge.failure("The picker reset the notch view.") }
        if !accept { DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { picker.cancel(nil) } }
        else { print("Choose /tmp in the native picker to finish the accept check"); fflush(stdout) }
        let deadline = Date().addingTimeInterval(accept ? 120 : 5)
        while result == nil, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        guard result != nil else { picker.cancel(nil); throw AgentBridge.failure("Picker check timed out before a folder was chosen.") }
        guard result == (accept ? .OK : .cancel), !island.presentingPanel,
              panel.isVisible, vm.open, vm.filesMode else { throw AgentBridge.failure("The picker didn't restore the Files view.") }
    }
    print("Native folder picker checks passed: hidden notch, paused hover, \(interactive ? "accept/cancel" : "cancel"), Files view restored")
}
