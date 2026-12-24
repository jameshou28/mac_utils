import AppKit
import Carbon
import Combine
import SwiftUI
import UserNotifications

// MARK: - Data sources
// Claude Code keeps one JSON per live session in <config>/sessions/<pid>.json with
// status "busy" | "idle" | "waiting" (+ waitingFor) — the same state behind its ✳/◐ title icon.
// Usage comes from the official CLIs (see Accounts.swift).

let home = FileManager.default.homeDirectoryForCurrentUser
/// Claude Code config dirs in `home`: ~/.claude ("Claude Code") plus any ~/.claude-<name> with a sessions folder,
/// named after the suffix (~/.claude-work → "Work"). MACUTILS_DIRS=/a:/b overrides them (used for testing).
func claudeAccounts(in home: URL) -> [(name: String, dir: URL)] {
    let fm = FileManager.default
    let extra = ((try? fm.contentsOfDirectory(atPath: home.path)) ?? []).sorted()
        .filter { $0.hasPrefix(".claude-") && fm.fileExists(atPath: home.appendingPathComponent("\($0)/sessions").path) }
        .map { (String($0.dropFirst(8)).capitalized, home.appendingPathComponent($0)) }
    return [(defaultAccount, home.appendingPathComponent(".claude"))] + extra
}
let defaultAccount = "Claude Code"
let accounts: [(name: String, dir: URL)] = ProcessInfo.processInfo.environment["MACUTILS_DIRS"].map {
    $0.split(separator: ":").map { (URL(fileURLWithPath: String($0)).lastPathComponent, URL(fileURLWithPath: String($0))) }
} ?? claudeAccounts(in: home)

struct Session: Equatable {
    let id: String, pid: pid_t, name: String, cwd: String, account: String
    let status: String  // busy | idle | waiting | running (process detected, detailed state unknown)
    let waitingFor: String?
    let since: Date
    var agent: String = "Claude Code"
    var terminalTTY: String? = nil
}

struct Limit {
    let label: String, pct: Double, resetsAt: Date
    var remainingPercent: Double { pct.isFinite ? min(100, max(0, 100 - pct)) : 0 }
}
struct Usage { let source: String, limits: [Limit], updated: Date }

func json(_ url: URL) -> [String: Any]? {
    guard let d = try? Data(contentsOf: url) else { return nil }
    return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
}

func alive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 || errno == EPERM }

func readSessions() -> [Session] { AgentHub.shared.sessions }

func readNativeSessions() -> [Session] {
    var out: [Session] = []
    for acct in accounts {
        let dir = acct.dir.appendingPathComponent("sessions")
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        for f in files where f.pathExtension == "json" {
            guard let j = json(f), let pid = j["pid"] as? Int, let id = j["sessionId"] as? String,
                  alive(pid_t(pid)), (j["kind"] as? String ?? "interactive") == "interactive" else { continue }
            let cwd = j["cwd"] as? String ?? ""
            let ms = (j["statusUpdatedAt"] as? Double) ?? (j["startedAt"] as? Double) ?? 0
            out.append(Session(id: id, pid: pid_t(pid),
                               name: j["name"] as? String ?? URL(fileURLWithPath: cwd).lastPathComponent,
                               cwd: cwd, account: acct.name,
                               status: j["status"] as? String ?? "idle",
                               waitingFor: j["waitingFor"] as? String,
                               since: Date(timeIntervalSince1970: ms / 1000)))
        }
    }
    return out.sorted { $0.name < $1.name }
}

// MARK: - Pure logic (covered by --selftest)

enum Event: Equatable { case done, needsInput(String) }

/// Status changes worth a notification. Sessions seen for the first time never fire.
func events(previous: [String: String], current: [Session]) -> [(Session, Event)] {
    current.compactMap { s in
        guard let prev = previous[s.id], prev != s.status else { return nil }
        if s.status == "waiting" { return (s, .needsInput(s.waitingFor ?? "input")) }
        if s.status == "idle" && prev == "busy" { return (s, .done) }
        return nil
    }
}

func duration(_ t: TimeInterval) -> String {
    let m = max(0, Int(t) / 60)
    if m >= 1440 { return "\(m / 1440)d \(m % 1440 / 60)h" }
    if m >= 60 { return "\(m / 60)h \(m % 60)m" }
    return "\(m)m"
}


// MARK: - Process → terminal app

func parentPid(_ pid: pid_t) -> pid_t {
    var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    return sysctl(&mib, 4, &info, &size, nil, 0) == 0 ? info.kp_eproc.e_ppid : 0
}

/// Walks up from the claude process to the GUI app hosting it (Terminal, iTerm, VS Code…).
func hostApp(_ pid: pid_t) -> NSRunningApplication? {
    var p = pid
    for _ in 0..<30 where p > 1 {
        if let app = NSRunningApplication(processIdentifier: p), app.activationPolicy == .regular { return app }
        p = parentPid(p)
    }
    return nil  // ponytail: tmux/screen sessions detach from the GUI app; nothing to focus
}

// MARK: - App

/// Paused while any reason holds. Lock and display sleep overlap, so one flag isn't enough.
struct PauseReasons {
    private var why = Set<String>()
    var paused: Bool { !why.isEmpty }
    /// True when this cleared the last reason (time to resume).
    mutating func set(_ reason: String, _ on: Bool) -> Bool {
        let was = paused
        if on { why.insert(reason) } else { why.remove(reason) }
        return was && !paused
    }
}

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    var item: NSStatusItem? { MenuBar.shared[.claude] }  // see MenuBar.swift
    let menu = NSMenu()
    var lastStatus: [String: String] = [:]
    var sessions: [Session] = []
    private var hubSub: AnyCancellable?
    private var lastTitle: NSAttributedString?
    private var usagePause = PauseReasons()  // screens asleep or session locked: nobody can see the numbers
    var usage: [Usage] = []
    var settingsWindow: NSWindow?
    var lastFetch = Date.distantPast
    var fetching = false
    var keepAwake: KeepAwakeItem?
    var statsItems: StatsItems?

    func applicationDidFinishLaunching(_ n: Notification) {
        AppAppearance.start()
        AppAppearance.apply(to: menu)
        menu.delegate = self
        MenuBar.shared.register(.claude, length: NSStatusItem.variableLength) { [weak self] it in
            guard let self else { return }
            it.menu = self.menu
            self.updateTitle()
        }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        desk.openSettings = { openSettingsPage($0) }
        // stats views that are on screen decide what gets sampled (see Stats.visiblePage)
        Stats.shared.visiblePage = { [weak self] in
            guard self?.settingsWindow?.isVisible == true else { return nil }
            let m = SettingsPage(rawValue: Prefs.d.string(forKey: "settingsPage") ?? "")?.metric
            return m?.enabled == true ? m : nil  // not tracked: the page only shows its toggle
        }
        Mixer.shared.viewers.append { [weak self] in
            self?.settingsWindow?.isVisible == true && Prefs.d.string(forKey: "settingsPage") == SettingsPage.mixer.rawValue
        }
        openSettingsPage = { [weak self] page in
            Prefs.d.set(page.rawValue, forKey: "settingsPage")
            self?.openSettings()
        }
        desk.closeSettings = { [weak self] in self?.settingsWindow?.close() }
        ClaudeStore.shared.refreshUsage = { [weak self] in self?.fetchUsage() }
        AgentHub.shared.start()
        Updater.shared.start()  // GitHub Releases → update prompt, see Updater.swift
        desk.start()  // desktop widgets, see Sources/Desk
        Notepad.shared.setUp()  // global shortcut, see Notepad.swift
        Clipboard.shared.setUp()  // history + ⌃⌥⌘V, see Clipboard.swift
        Dictation.shared.setUp()  // hold Fn → on-device speech to text, see Dictation.swift
        TextGrab.setUp()  // screen region → on-device OCR → clipboard, see TextGrab.swift
        if Feature.mixer.on { Mixer.shared.start() }  // per-app volume/output, see Mixer.swift
        Island.shared.setUp(openSettings: { [weak self] in self?.openSettings() })  // notch island, see Sources/Island
        if Feature.fileTools.on { FileDropWheel.shared.start() }  // Shift-drag targets; global mouse monitor only while on
        QuickPanel.shared.setUp(openSettings: { [weak self] in self?.openSettings() })  // three-finger click ring, see QuickPanel.swift
        if Wifi.hotspotOn { Wifi.shared.start() }  // hotspot fallback watches link changes, see Wifi.swift
        BatteryMonitor.shared.registerMenuBar()  // see Battery.swift
        Onboarding.showIfNeeded()  // first launch walkthrough, see Onboarding.swift
        if Bluetooth.lowAlert > 0, Feature.bluetooth.on { Bluetooth.shared.start() }  // low-battery notch alerts, see Bluetooth.swift
        Bluetooth.shared.onLow = { d, pct in
            IslandState.shared.alert(IslandBanner(icon: d.icon, tint: .red, title: "\(d.name) battery low", subtitle: "\(pct)% left"))
        }
        Mixer.shared.registerMenuBar()  // Sound icon → mixer panel, see Mixer.swift
        keepAwake = KeepAwakeItem(openSettings: { [weak self] in self?.openSettings() })  // second menu bar icon, see KeepAwake.swift
        statsItems = StatsItems(openSettings: { [weak self] in self?.openSettings() })  // CPU/GPU/Memory/Disk, see StatsUI.swift
        Feature.observe()  // Settings › Features on/off, see Features.swift
        MenuBar.shared.start()  // creates every registered item in the user's order
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {  // ask until "Not Now"; once the items show again, a later hide asks again
            let hidden = MenuBar.shared.hiddenBySystem, notNow = Prefs.d.bool(forKey: MenuBar.hiddenNotNowKey)
            if !hidden, notNow { Prefs.d.removeObject(forKey: MenuBar.hiddenNotNowKey) } else if hidden, !notNow { MenuBar.shared.offerToUnhide() }
        }
        // Settings changes (symbols, colors, % toggle) show up immediately.
        var shownSources = Prefs.sources.filter(Prefs.shows)
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { _ in
            self.updateTitle()
            // a provider was just turned on: fetch it now instead of waiting for the next 5-minute round
            let now = Prefs.sources.filter(Prefs.shows)
            if now != shownSources { shownSources = now; self.fetchUsage() }
        }
        // Start polling only once permission is known, so launch-time alerts use real notifications.
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in
            DispatchQueue.main.async {
                self.refresh()
                self.fetchUsage()
                // sessions: follow AgentHub's changes (it reads them every 2 s) instead of polling it
                self.hubSub = AgentHub.shared.objectWillChange.debounce(for: .milliseconds(100), scheduler: DispatchQueue.main)
                    .sink { [weak self] _ in self?.refresh() }
                // usage: every 5 min, paused while the screens sleep or the session is locked, refreshed on return
                let usage = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { _ in if !self.usagePause.paused { self.fetchUsage() } }
                usage.tolerance = 30
                let pause = { (why: String, on: Bool) in
                    { (_: Notification) in if self.usagePause.set(why, on) { self.fetchUsage() } }
                }
                let ws = NSWorkspace.shared.notificationCenter, dn = DistributedNotificationCenter.default()
                ws.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main, using: pause("asleep", true))
                ws.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main, using: pause("asleep", false))
                dn.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main, using: pause("locked", true))
                dn.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main, using: pause("locked", false))
            }
        }
    }

    /// Opening the app again (Finder, Spotlight) is the only way in when its menu bar items are gone: offer the fix,
    /// then open Settings unless the user went to System Settings to make it.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !MenuBar.shared.hiddenBySystem || !MenuBar.shared.offerToUnhide() { openSettings() }
        return false
    }

    func applicationWillTerminate(_ n: Notification) { EmbeddedTerminals.shared.stopAll(); KeepAwake.shared.stop(); Mixer.shared.stopAll() }  // release assertion, undo lid setting

    func refresh() {
        guard Feature.claude.on else { return }
        sessions = readSessions()
        for (s, e) in events(previous: lastStatus, current: sessions) { notify(s, e) }
        lastStatus = Dictionary(sessions.map { ($0.id, $0.status) }, uniquingKeysWith: { a, _ in a })
        updateTitle()
    }

    /// Usage from `claude /usage` and the Codex app-server, off the main thread (each takes ~1s).
    func fetchUsage() {
        guard !fetching, Feature.claude.on else { return }
        fetching = true
        ClaudeStore.shared.loading = true
        let group = DispatchGroup()
        for source in Prefs.sources.filter(Prefs.shows) {
            group.enter()
            DispatchQueue.global().async {
                let fresh = source == "Claude" ? fetchClaudeUsage() : fetchCodex()?.usage
                DispatchQueue.main.async {
                    // Publish each account as it arrives; retain the last good limits on a failed refresh.
                    if let fresh {
                        self.usage.removeAll { $0.source == source }
                        self.usage.append(fresh)
                    }
                    self.usage = Prefs.sources.filter(Prefs.shows).compactMap { src in self.usage.first { $0.source == src } }
                    ClaudeStore.shared.usage = self.usage
                    self.updateTitle()
                    group.leave()
                }
            }
        }
        group.notify(queue: .main) {
            self.fetching = false
            self.lastFetch = Date()
            ClaudeStore.shared.loading = false
        }
    }

    func updateTitle() {
        guard let item else { return }
        let title = menuTitle()
        // every change re-snapshots the item for the menu bar on all displays: skip identical titles
        if let lastTitle, lastTitle.isEqual(to: title), item.button?.attributedTitle.isEqual(to: title) == true { return }
        lastTitle = title
        item.button?.attributedTitle = title
        // ponytail: variableLength pads a text title ~11.5pt per side; fix the width to the text
        item.length = ceil(title.size().width) + 0
    }

    func menuTitle() -> NSAttributedString {
        // color/symbol = most urgent state (customizable in Settings): needs you > working > idle
        let state = sessions.contains { $0.status == "waiting" } ? "waiting"
            : sessions.contains { $0.status == "busy" } ? "working" : "idle"
        let glyph = Prefs.symbol(state)
        let title = NSMutableAttributedString(string: glyph, attributes: [.foregroundColor: Prefs.color(state)])
        let pick = Prefs.menuPercent.split(separator: "|").map(String.init)
        if pick.count == 2, Prefs.shows(pick[0]),
           let lim = usage.first(where: { $0.source == pick[0] })?.limits.first(where: { $0.label == pick[1] }) {
            let pctColor = UsagePalette.current.nsColor(used: lim.pct)
            title.append(NSAttributedString(string: "  \(Int(lim.pct))%", attributes: [.foregroundColor: pctColor]))
        }
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        title.addAttribute(.font, value: font, range: NSRange(location: 0, length: title.length))
        // glyph is the at-a-glance signal: draw it larger, nudged down to sit centered with the text
        title.addAttributes([.font: NSFont.systemFont(ofSize: 17, weight: .bold), .baselineOffset: -1.5],
                            range: NSRange(location: 0, length: (glyph as NSString).length))
        return title
    }

    // MARK: Menu (rebuilt each time it opens)

    func menuNeedsUpdate(_ menu: NSMenu) {
        AppAppearance.apply(to: menu)
        refresh()
        if Date().timeIntervalSince(lastFetch) > 60 { fetchUsage() }
        menu.removeAllItems()
        let now = Date(), style = Prefs.style
        let shown = usage.filter { Prefs.shows($0.source) }
        if Prefs.sources.contains(where: Prefs.shows) {
            if shown.isEmpty {
                menu.addItem(view(Text(fetching ? "Loading usage…" : "No usage yet. Sign in to Claude or Codex in Settings.")
                    .font(.system(size: 12)).foregroundStyle(.secondary)))
            }
            for u in shown { menu.addItem(view(UsageSection(usage: u, style: style, now: now))) }
            menu.addItem(.separator())
        }
        menu.addItem(view(SectionHeader(title: sessions.isEmpty ? "No agent sessions" : "Sessions")))
        for s in sessions {
            let (glyph, text): (String, String) = switch s.status {
            case "busy": ("◐", "working \(duration(now.timeIntervalSince(s.since)))")
            case "waiting": ("●", "needs you — \(s.waitingFor ?? "input")")
            case "running": ("◯", "running in terminal")
            default: ("✳", "ready")
            }
            let acct = s.account != defaultAccount ? s.account : nil
            // drawn at the menu's fixed width (long names truncate in the middle) so it's as wide as the other menus
            let row = HoverRow(action: { [weak self] in self?.menu.cancelTracking(); AgentHub.shared.focus(s) }) {
                HStack(spacing: 8) {
                    Text(glyph).font(.system(size: 13)).frame(width: 14)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(s.name).font(.system(size: 13)).lineLimit(1).truncationMode(.middle)
                        Text([acct, text].compactMap { $0 }.joined(separator: " · ")).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
            .help(s.cwd)
            let host = NSHostingView(rootView: row.padding(.horizontal, 6).frame(width: menuWidth).tint(accent))
            host.frame.size = host.fittingSize
            let mi = NSMenuItem()
            mi.view = host
            menu.addItem(mi)
        }
        menu.addItem(.separator())
        let settings = NSMenuItem(title: "Agents Settings…", action: #selector(openClaudeSettings), keyEquivalent: "")
        settings.target = self
        menu.addItem(settings)
    }

    /// Non-clickable menu row drawn with SwiftUI (full color, not greyed out like disabled items).
    func view<V: View>(_ content: V) -> NSMenuItem {
        // menuWidth is the minimum; the row stretches when other items make the menu wider.
        let host = NSHostingView(rootView: content.padding(.horizontal, 14).padding(.vertical, 5)
            .frame(minWidth: menuWidth, maxWidth: .infinity, alignment: .leading))
        host.frame.size = host.fittingSize
        host.autoresizingMask = [.width]
        let mi = NSMenuItem()
        mi.view = host
        return mi
    }

    @objc func openClaudeSettings() { openSettingsPage(.agents) }


    @objc func openSettings() {
        if settingsWindow == nil {
            NotificationCenter.default.addObserver(forName: .accountsChanged, object: nil, queue: .main) { [weak self] _ in self?.fetchUsage() }
            let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView()))
            w.title = "Mac Utils Settings"
            w.appearance = AppAppearance.current
            w.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
            w.toolbarStyle = .unified
            w.isReleasedWhenClosed = false
            settingsWindow = w
            // widgets can be dragged only while Settings is open
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { _ in desk.setEditing(false) }
        }
        if let w = settingsWindow, !w.isVisible {
            // size from the SwiftUI content first: centering before that left it hanging off the screen under the menu bar item
            if let v = w.contentViewController?.view { w.setContentSize(v.fittingSize) }
            let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
            if let vf = screen?.visibleFrame { w.setFrameOrigin(centeredOrigin(w.frame.size, in: vf)) }
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
        desk.setEditing(true)
    }



    // MARK: Notifications

    func notify(_ s: Session, _ e: Event) {
        if case .done = e, !Prefs.notifyDone { return }
        if case .needsInput = e, !Prefs.notifyWaiting { return }
        let app = hostApp(s.pid)
        if Prefs.muteWhenFocused, let app, app.isActive { return }
        let to = notifyTargets(style: Prefs.notifyStyle, islandOn: Island.enabled)
        if to.notch {
            var b: IslandBanner
            switch e {
            case .done: b = IslandBanner(icon: "sparkle", tint: .orange, title: "\(s.name) is ready", subtitle: s.account)
            case .needsInput(let why):
                b = IslandBanner(icon: "exclamationmark.bubble.fill", tint: .red, title: "\(s.name) needs you", subtitle: why.isEmpty ? s.account : why)
            }
            b.action = {
                if AgentHub.shared.requests.contains(where: { $0.sessionID == s.id }) {
                    AgentHub.shared.selection = s.id
                    AgentHub.shared.filter = "All"
                    openSettingsPage(.agents)
                } else { AgentHub.shared.focus(s) }
            }
            IslandState.shared.alert(b)  // system notifications below follow Focus on their own
        }
        guard to.system else { return }
        switch e {
        case .done: post(title: "✳ \(s.name) is ready", pid: s.pid)
        case .needsInput: post(title: "● \(s.name) needs you", pid: s.pid)
        }
    }

    func post(title: String, pid: pid_t) {
        // asked each time: it can be turned on or off in System Settings while we run
        UNUserNotificationCenter.current().getNotificationSettings { s in
            let ok = s.authorizationStatus == .authorized || s.authorizationStatus == .provisional
            DispatchQueue.main.async { self.post(title: title, pid: pid, allowed: ok) }
        }
    }
    private func post(title: String, pid: pid_t, allowed: Bool) {
        NSLog("%@", "notify: \(title) [system notifications: \(allowed)]")
        guard allowed else {
            // ponytail: unsigned builds can be refused by UNUserNotificationCenter; osascript always works
            let esc = { (s: String) in s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", "display notification \"\(esc(title))\" sound name \"Glass\""]
            try? p.run()
            return
        }
        let c = UNMutableNotificationContent()
        c.title = title
        c.sound = .default
        c.userInfo = ["pid": Int(pid)]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }

    func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .sound])
    }
    func userNotificationCenter(_ c: UNUserNotificationCenter, didReceive r: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        if let pid = r.notification.request.content.userInfo["pid"] as? Int, pid > 0 {
            DispatchQueue.main.async { hostApp(pid_t(pid))?.activate() }
        }
        done()
    }
}

/// Origin that centers a window of `size` in `area` (a screen's visible frame), kept fully on screen.
func centeredOrigin(_ size: NSSize, in area: NSRect) -> NSPoint {
    NSPoint(x: max(area.minX, area.midX - size.width / 2).rounded(), y: min(max(area.minY, area.midY - size.height / 2), area.maxY - size.height).rounded())
}

// MARK: - Rename migration

/// Old settings to copy: everything the new app hasn't set itself (window frames, status item positions included).
func renamedDefaults(old: [String: Any], new: [String: Any]) -> [String: Any] { old.filter { new[$0.key] == nil } }

/// Runs once in the installed app: copies com.jameshou.menubarai's settings and moves the clipboard history folder.
func migrateFromMenubarAI() {
    let d = UserDefaults.standard, oldID = "com.jameshou.menubarai"
    guard Bundle.main.bundleIdentifier == "com.jameshou.macutils", !d.bool(forKey: "rename.migrated") else { return }
    if let old = d.persistentDomain(forName: oldID) {
        for (k, v) in renamedDefaults(old: old, new: d.dictionaryRepresentation()) { d.set(v, forKey: k) }
    }
    let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    let from = support.appendingPathComponent("MenubarAI"), to = support.appendingPathComponent("Mac Utils")
    if FileManager.default.fileExists(atPath: from.path), !FileManager.default.fileExists(atPath: to.path) {
        try? FileManager.default.moveItem(at: from, to: to)
    }
    d.set(true, forKey: "rename.migrated")
}

// MARK: - Self-test & entry

func selftest() {
    agentSelftests()
    // quick panel donut: top=0, right=1, bottom=2, left=3 (y-down); boundaries round to nearest slot
    assert(ringSlice(angle: -.pi / 2, count: 4) == 0 && ringSlice(angle: 0, count: 4) == 1)
    assert(ringSlice(angle: .pi / 2, count: 4) == 2 && ringSlice(angle: .pi, count: 4) == 3 && ringSlice(angle: -.pi + 0.01, count: 4) == 3)
    assert(ringSlice(angle: -.pi / 2 - 0.3, count: 4) == 0 && ringSlice(angle: 1.2, count: 1) == 0)
    do {  // account detection: only .claude-* dirs Claude Code has written sessions into
        let h = FileManager.default.temporaryDirectory.appendingPathComponent("acct-\(UUID().uuidString)")
        for d in [".claude-work/sessions", ".claude-junk", ".claudex/sessions"] {
            try? FileManager.default.createDirectory(at: h.appendingPathComponent(d), withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: h) }
        assert(claudeAccounts(in: h).map(\.name) == [defaultAccount, "Work"])
    }
    func s(_ id: String, _ st: String, _ w: String? = nil) -> Session {
        Session(id: id, pid: 1, name: id, cwd: "", account: defaultAccount, status: st, waitingFor: w, since: Date())
    }
    let prev = ["a": "busy", "b": "busy", "c": "idle", "d": "busy", "e": "waiting"]
    let ev = events(previous: prev, current: [s("a", "idle"), s("b", "waiting", "dialog open"), s("c", "busy"),
                                              s("d", "busy"), s("e", "idle"), s("new", "idle")])
    assert(ev.map { $0.0.id } == ["a", "b"], "\(ev.map { $0.0.id })")
    assert(ev[0].1 == .done && ev[1].1 == .needsInput("dialog open"))
    assert(duration(59) == "0m" && duration(3 * 3600 + 20 * 60) == "3h 20m" && duration(2 * 86400 + 4 * 3600) == "2d 4h")
    // Claude `/usage` output → limits
    let now = ISO8601DateFormatter().date(from: "2026-11-01T12:00:00Z")!
    let sample = """
    You are currently using your subscription to power your Claude Code usage

    Current session: 35% used · resets Nov 1 at 12:20pm (America/New_York)
    Current week (all models): 25% used · resets Nov 5 at 2am (America/New_York)
    Current week (Sonnet only): 3% used · resets Nov 5 at 2am (America/New_York)
      78%  Start fresh when you switch tasks · run /clear
    """
    let cl = parseClaudeUsage(sample, now: now)
    assert(cl.map(\.label) == ["5-hour", "Weekly", "Weekly · Sonnet only"], "\(cl.map(\.label))")
    assert(cl.map(\.pct) == [35, 25, 3])
    assert(cl[0].resetsAt == ISO8601DateFormatter().date(from: "2026-11-01T17:20:00Z"), "12:20pm EST = 17:20Z: \(cl[0].resetsAt)")
    assert(cl[1].resetsAt == ISO8601DateFormatter().date(from: "2026-11-05T07:00:00Z"), "2am EST: \(cl[1].resetsAt)")
    assert(parseClaudeUsage("Current session: 0% used", now: now).first?.resetsAt == .distantFuture)
    let newer = parseClaudeUsage("""
    Current session: 8% used · 55m of 5h · resets Nov 1 at 12:20pm (America/New_York)
    Current week (all models): 39% used · day 6 of 7 · resets Nov 5 at 2am (America/New_York)
    """, now: now)
    assert(newer.map(\.label) == ["5-hour", "Weekly"] && newer.map(\.pct) == [8, 39], "\(newer)")
    assert(newer[0].resetsAt == cl[0].resetsAt && newer[1].resetsAt == cl[1].resetsAt, "progress segment skipped")
    assert(parseResetTime("Jan 2 at 9am", tz: "UTC", now: ISO8601DateFormatter().date(from: "2026-12-30T00:00:00Z")!)
           == ISO8601DateFormatter().date(from: "2027-01-02T09:00:00Z"), "rolls into next year")
    // Codex app-server rateLimits → limits
    let cx = parseCodexLimits(["rateLimits": ["primary": ["usedPercent": 12, "windowDurationMins": 300, "resetsAt": 1796132633],
                                              "secondary": ["usedPercent": 40.5, "windowDurationMins": 10080, "resetsAt": 1796132633]]])
    assert(cx.map(\.label) == ["5-hour", "Weekly"] && cx.map(\.pct) == [12, 40.5])
    assert(windowLabel(43200) == "Monthly")
    // Keep Awake "Until…" → next occurrence of that clock time
    var utc = Calendar(identifier: .gregorian); utc.timeZone = TimeZone(identifier: "UTC")!
    let iso = ISO8601DateFormatter()
    assert(nextOccurrence(of: iso.date(from: "2000-01-01T17:30:00Z")!, after: now, cal: utc) == iso.date(from: "2026-11-01T17:30:00Z"), "later today")
    assert(nextOccurrence(of: iso.date(from: "2000-01-01T09:15:00Z")!, after: now, cal: utc) == iso.date(from: "2026-11-02T09:15:00Z"), "already passed → tomorrow")
    assert(timeLeft(42) == "42s" && timeLeft(5400) == "1h 30m")
    // Notepad notes: create / rename / close in a temp folder
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("scratch-selftest-\(getpid())")
    try! FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    let store = NoteStore(dir: tmpDir, key: "selftest.scratch", base: "Notepad")
    assert(store.create() == "Notepad 1.md" && store.create() == "Notepad 2.md")
    store.select("Notepad 1.md"); store.select("Notepad 2.md")
    assert(store.rename("Notepad 2.md", to: "Ideas: v2"), "rename")
    assert(store.current == "Ideas- v2.md" && store.open == ["Notepad 1.md", "Ideas- v2.md"] && store.exists("Ideas- v2.md") && !store.exists("Notepad 2.md"))
    assert(!store.rename("Ideas- v2.md", to: "Notepad 1"), "name taken")
    assert(!store.rename("Ideas- v2.md", to: "  "), "empty")
    assert(store.rename("Ideas- v2.md", to: "ideas- V2") && store.exists("ideas- V2.md"), "case-only rename")
    store.close("ideas- V2.md")
    assert(store.open == ["Notepad 1.md"] && store.exists("ideas- V2.md"), "closing a tab keeps the file")
    try? FileManager.default.removeItem(at: tmpDir)
    ["open", "current"].forEach { Prefs.d.removeObject(forKey: "selftest.scratch.\($0)") }
    // switching folders reopens the new folder's notes
    let tmp2 = FileManager.default.temporaryDirectory.appendingPathComponent("scratch-selftest2-\(getpid())")
    try! FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    let mover = NoteStore(dir: tmpDir, key: "selftest.scratch", base: "Notepad")
    mover.use(tmp2)
    let until = Date().addingTimeInterval(3)
    while mover.open.isEmpty && Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    assert(mover.dir == tmp2 && mover.open == ["Notepad 1.md"] && FileManager.default.fileExists(atPath: tmp2.appendingPathComponent("Notepad 1.md").path), "use(): \(mover.open)")
    mover.use(tmp2)  // same folder: no-op
    assert(mover.open == ["Notepad 1.md"])
    try? FileManager.default.removeItem(at: tmp2); try? FileManager.default.removeItem(at: tmpDir)
    ["open", "current"].forEach { Prefs.d.removeObject(forKey: "selftest.scratch.\($0)") }
    // which Obsidian vault holds a folder
    let vaults = [URL(fileURLWithPath: "/u/Docs/Personal")]
    assert(vault(containing: URL(fileURLWithPath: "/u/Docs/Personal/Notepad"), in: vaults) == vaults[0])
    assert(vault(containing: URL(fileURLWithPath: "/u/Docs/Personal"), in: vaults) == vaults[0])
    assert(vault(containing: URL(fileURLWithPath: "/u/Docs/PersonalOld/Notepad"), in: vaults) == nil, "prefix of a different folder")
    assert(vault(containing: URL(fileURLWithPath: "/u/Docs/Notepad"), in: []) == nil, "no Obsidian")
    assert(keepsNotesDir(home.appendingPathComponent("Documents/Desktop Notes"), vaults: vaults), "a first vault doesn't move ~/Documents notes")
    assert(keepsNotesDir(URL(fileURLWithPath: "/u/Docs/Personal/Desktop Notes"), vaults: vaults))
    assert(!keepsNotesDir(URL(fileURLWithPath: "/u/Docs/Gone/Desktop Notes"), vaults: vaults), "its vault is gone")
    assert(!keepsNotesDir(URL(fileURLWithPath: "/u/Docs/Gone/Desktop Notes"), vaults: []), "its vault is gone and was the only one")
    assert(keepsNotesDir(FileManager.default.temporaryDirectory, vaults: []) && keepsNotesDir(home.appendingPathComponent("Documents/Desktop Notes"), vaults: []))
    assert(defaultNotepadDir.lastPathComponent == "Notepad")
    // shortcut recorder
    assert(Shortcut.from(code: 45, flags: [.control, .option], chars: "n")?.label == "⌃⌥N")
    assert(Shortcut.from(code: 49, flags: [.command, .shift], chars: " ")?.label == "⇧⌘Space")
    assert(Shortcut.from(code: 45, flags: [.shift], chars: "n") == nil, "needs ⌘/⌥/⌃")
    // desktop widgets (ported from the Desklets app)
    do {
        let a = deskCpuTicks()!
        usleep(300_000)
        let b = deskCpuTicks()!
        let cpu = cpuPercent(a, b)
        assert((0...100).contains(cpu), "cpu \(cpu)")
        let m = memory()!
        assert(m.used > 0 && m.used <= m.total, "mem \(m)")
        let dk = disk()!
        assert(dk.free > 0 && dk.free <= dk.total, "disk \(dk)")
        var g = Calendar(identifier: .gregorian)
        g.firstWeekday = 1
        let feb2028 = g.date(from: DateComponents(year: 2028, month: 2, day: 10))!
        let grid = monthGrid(feb2028, g)
        assert(grid.compactMap { $0 }.count == 29 && grid.prefix(while: { $0 == nil }).count == 2, "feb 2028 \(grid)")  // Feb 1 2028 is a Tuesday
        g.firstWeekday = 2
        assert(monthGrid(feb2028, g).prefix(while: { $0 == nil }).count == 1, "monday-first")
        assert(WSize.allCases.map(\.size) == [CGSize(width: 170, height: 170), CGSize(width: 350, height: 170),
                                              CGSize(width: 350, height: 350), CGSize(width: 710, height: 350)], "apple sizes")
        let wjson = #"{"timezone":"America/New_York","current":{"temperature_2m":52.7,"weather_code":2,"is_day":1},"hourly":{"time":["2026-11-01T17:00","2026-11-01T18:00","2026-11-01T19:00"],"temperature_2m":[55.1,53.0,51.2],"weather_code":[1,2,61]},"daily":{"time":["2026-11-01","2026-11-02"],"temperature_2m_max":[58.0,61.5],"temperature_2m_min":[44.0,47.2],"weather_code":[2,61]}}"#
        var nyc = Calendar(identifier: .gregorian)
        nyc.timeZone = TimeZone(identifier: "America/New_York")!
        let wnow = nyc.date(from: DateComponents(year: 2026, month: 11, day: 1, hour: 18, minute: 30))!
        let wd = parseWeather(Data(wjson.utf8), now: wnow)!
        assert(wd.temp == 52.7 && wd.code == 2 && wd.isDay && wd.days.count == 2 && wd.days[1].hi == 61.5, "weather \(wd)")
        assert(wd.hours.map(\.temp) == [53.0, 51.2], "hours from the current hour on: \(wd.hours)")  // 17:00 is over an hour ago
        assert(weatherLook(61).text == "Rain" && weatherLook(0, day: false).symbol == "moon.stars.fill")
        let bjson = #"{"SPBluetoothDataType":[{"controller_properties":{"controller_state":"attrib_on"},"device_connected":[{"Magic Keyboard":{"device_address":"AA","device_minorType":"Keyboard","device_batteryLevelMain":"62%"}},{"James’s AirPods":{"device_address":"BB","device_minorType":"Headphones","device_batteryLevelLeft":"80%","device_batteryLevelRight":"75%","device_batteryLevelCase":"40%"}}],"device_not_connected":[{"Old Mouse":{"device_address":"CC","device_minorType":"Mouse"}},{"James’s iPhone":{"device_address":"DD","device_rssi":"-61"}}]}]}"#
        let bt = parseBluetooth(Data(bjson.utf8))
        assert(bt.on && bt.devices.map(\.name) == ["James’s AirPods", "Magic Keyboard", "Old Mouse"], "bt names \(bt.devices.map(\.name))")
        let pods = bt.devices[0], kb = bt.devices[1]
        assert(pods.connected && pods.batteries.map(\.label) == ["L", "R", "Case"] && pods.batteries.map(\.pct) == [80, 75, 40] && pods.icon == "airpods")
        assert(pods.lowest == 40 && kb.batteries.map(\.pct) == [62] && kb.icon == "keyboard.fill" && !bt.devices[2].connected)
        assert(parseBluetooth(Data("{}".utf8)).devices.isEmpty && bt.phones == ["James’s iPhone"], "phones \(bt.phones)")
        let desc = NSAppleEventDescriptor.list()
        for (i, v) in ["Bloom", "The Paper Kites", "Woodland", "playing"].enumerated() { desc.insert(NSAppleEventDescriptor(string: v), at: i + 1) }
        desc.insert(NSAppleEventDescriptor(double: 42.5), at: 5)
        desc.insert(NSAppleEventDescriptor(double: 215), at: 6)
        desc.insert(NSAppleEventDescriptor(string: "https://i.scdn.co/image/x"), at: 7)
        let tr = parseTrack(app: "Spotify", desc)!
        assert(tr.title == "Bloom" && tr.playing && tr.position == 42.5 && tr.duration == 215, "track \(tr)")
        assert(parseTrack(app: "Music", NSAppleEventDescriptor.list()) == nil)
        let md = NSTextStorage(string: "# Title\n**bold** and *it* and `code`\n- [x] done\n- item")
        styleMarkdown(md, accent: .systemGreen)
        func fontAt(_ i: Int) -> NSFont { md.attribute(.font, at: i, effectiveRange: nil) as! NSFont }
        assert(fontAt(2).pointSize == 22 && fontAt(2).fontDescriptor.symbolicTraits.contains(.bold), "heading")
        assert(fontAt(10).fontDescriptor.symbolicTraits.contains(.bold), "bold")
        assert(fontAt(22).fontDescriptor.symbolicTraits.contains(.italic), "italic")
        assert(fontAt(31).isFixedPitch, "code")
        let doneAt = (md.string as NSString).range(of: "done").location
        assert(md.attribute(.strikethroughStyle, at: doneAt, effectiveRange: nil) != nil, "checked item struck through")
        assert(md.attribute(.foregroundColor, at: (md.string as NSString).range(of: "- item").location, effectiveRange: nil) as? NSColor == .systemGreen, "bullet")
        assert(fontAt(0).pointSize < 1 && fontAt(8).pointSize < 1, "# and ** hidden away from the cursor")
        let itemAt = (md.string as NSString).range(of: "- item").location
        assert(md.attribute(.mdBullet, at: itemAt, effectiveRange: nil) != nil, "- renders as a bullet")
        let rule = NSTextStorage(string: "above\n---\nbelow\n- - -")
        styleMarkdown(rule, accent: .systemGreen)
        assert(rule.attribute(.mdRule, at: 6, effectiveRange: nil) != nil && rule.attribute(.mdRule, at: 0, effectiveRange: nil) == nil, "--- is a rule")
        assert(rule.attribute(.mdRule, at: 16, effectiveRange: nil) != nil && rule.attribute(.mdBullet, at: 16, effectiveRange: nil) == nil, "- - - is a rule, not a bullet")
        styleMarkdown(rule, accent: .systemGreen, reveal: NSRange(location: 6, length: 4))
        assert(rule.attribute(.mdRule, at: 6, effectiveRange: nil) == nil, "--- shown as text on the cursor's line")
        styleMarkdown(md, accent: .systemGreen, reveal: NSRange(location: 0, length: 8))
        assert(fontAt(0).pointSize > 1 && fontAt(8).pointSize < 1, "# shown on the cursor's line only")
        let vf = NSRect(x: 0, y: 0, width: 1512, height: 949)
        let gf = gridFrame(col: 1, row: 2, size: WSize.medium.size, in: vf)
        assert(gf == NSRect(x: 200, y: 949 - 20 - 360 - 170, width: 350, height: 170), "grid frame \(gf)")
        assert(gridCell(of: gf, in: vf) == (1, 2), "grid cell round trip")
        let small = NSRect(x: 0, y: 0, width: 800, height: 600)  // a cell past a smaller screen's edge is pulled back on
        assert(gridFrame(col: 9, row: 9, size: WSize.large.size, in: small).maxX <= 800 - gridMargin + 1, "clamped onto smaller screen")
        // no stacking: dropping X onto B pushes B down, which pushes C down (whole column cascades)
        let before = [Slot(id: "A", col: 0, row: 0, w: 1, h: 1), Slot(id: "B", col: 0, row: 1, w: 2, h: 1),
                      Slot(id: "C", col: 0, row: 2, w: 1, h: 1), Slot(id: "X", col: 0, row: 1, w: 1, h: 1)]
        let after = Dictionary(uniqueKeysWithValues: resolveOverlaps(before, moved: "X", cols: 6, rows: 5).map { ($0.id, ($0.col, $0.row)) })
        assert(after["X"]! == (0, 1) && after["A"]! == (0, 0) && after["B"]! == (0, 2) && after["C"]! == (0, 3), "push down \(after)")
        // pushed past the bottom → first free spot to the right
        let tight = Dictionary(uniqueKeysWithValues: resolveOverlaps(before, moved: "X", cols: 6, rows: 3).map { ($0.id, ($0.col, $0.row)) })
        assert(tight["B"]! == (0, 2) && tight["C"]! == (1, 0), "overflow moves right \(tight)")
        let untouched = [Slot(id: "A", col: 0, row: 0, w: 1, h: 1), Slot(id: "B", col: 3, row: 3, w: 1, h: 1)]
        assert(resolveOverlaps(untouched, moved: "A", cols: 6, rows: 5) == untouched, "no overlap, nothing moves")

        let old: [String: Any] = ["accent": "#6BCC87", "cell.clock": "0,0", "size.notes": "large", "notes.open": ["a.md"], "SomethingElse": 1, "NSWindow Frame desklet.clock": "1 2 3 4"]
        assert(Set(deskletsKeys(old).keys) == ["accent", "cell.clock", "size.notes", "notes.open", "NSWindow Frame desklet.clock"], "migration picks widget keys only")
    }
    // Keep Awake assertion actually registers with powerd
    let ka = KeepAwake()
    // only this process's assertion: the installed app may be holding its own
    func held() -> Bool { (runTool("pmset", ["-g", "assertions"]) ?? "").split(separator: "\n").contains { $0.contains("pid \(getpid())(") && $0.contains("Mac Utils Keep Awake") } }
    ka.start("1h", until: Date().addingTimeInterval(3600))
    assert(held() && ka.active, "assertion held while active")
    ka.stop()
    assert(!held() && !ka.active, "assertion released on stop")

    // Usage pause: waking to the lock screen stays paused, unlocking resumes once
    var pr = PauseReasons()
    assert(!pr.set("locked", true) && !pr.set("asleep", true) && pr.paused)
    assert(!pr.set("asleep", false) && pr.paused, "still locked")
    assert(pr.set("locked", false) && !pr.paused && !pr.set("locked", false), "resumes once")

    // System stats: pure helpers
    let u = cpuUsage(prev: [[100, 50, 800, 0], [UInt32.max - 9, 0, 0, 0]], cur: [[160, 70, 900, 20], [10, 0, 0, 0]])
    assert(u[0].user == 40 && u[0].sys == 10, "50% busy core: \(u[0])")
    assert(u[1].user == 100, "tick counter wrap: \(u[1])")
    assert(shortBytes(512 * 1024) == "512K" && shortBytes(3.4 * 1048576) == "3.4M" && shortBytes(12 * 1073741824) == "12G"
           && shortBytes(1.5 * 1073741824) == "1.5G", "\(shortBytes(1.5 * 1073741824))")
    for m in Metric.allCases {
        assert(NSImage(systemSymbolName: m.icon, accessibilityDescription: nil) != nil, "symbol \(m.icon)")
        assert(m.page.metric == m)
    }
    // live sample: two passes so rates and per-process deltas have a baseline
    let sm = Sampler()
    _ = sm.sample(procs: true)
    Thread.sleep(forTimeInterval: 1)
    let (snap, smp, ps) = sm.sample(procs: true)
    assert((0...100).contains(snap.cpu) && snap.cores.count == ProcessInfo.processInfo.processorCount, "cpu \(snap.cpu) cores \(snap.cores.count)")
    assert(snap.memUsed > 0 && snap.memUsed < snap.memTotal && (0...100).contains(snap.memPct), "mem \(snap.memUsed)")
    assert(snap.root.map { $0.total > $0.free && $0.free > 0 } == true, "root volume \(String(describing: snap.root))")
    assert(!snap.gpuName.isEmpty && (0...100).contains(snap.gpuUtil), "gpu \(snap.gpuName) \(snap.gpuUtil)")
    assert(smp.read >= 0 && smp.write >= 0)
    // a hidden metric isn't read: it must leave a gap in its chart, not a 0
    let cpuOnly = sm.sample(procs: false, metrics: [.cpu]).1
    _ = sm.sample(procs: false, metrics: [.memory])
    assert(!sm.sample(procs: false, metrics: [.cpu]).1.on.contains(.cpu), "CPU's first read after being hidden has no baseline")
    // disk and network rates need a baseline too: none on first display, after being hidden, or after sampling stopped
    let rates: Set<Metric> = [.disk, .network], rs = Sampler()
    func rated() -> Set<Metric> { Thread.sleep(forTimeInterval: 0.05); return rs.sample(procs: false, metrics: rates).1.on }
    assert(rated().isEmpty && rated() == rates, "first display")
    _ = rs.sample(procs: false, metrics: [.memory])
    assert(rated().isEmpty && rated() == rates, "hidden, then shown")
    rs.forget()
    assert(rated().isEmpty && rated() == rates, "stopped, then started")
    // the chart breaks its line where the metric wasn't read, or nothing was sampled for a while
    func at(_ ago: Double, _ on: Set<Metric>) -> Sample { Sample(t: Date().addingTimeInterval(-ago), on: on, cpuUser: 0, cpuSys: 0, gpu: 0, mem: 50, read: 0, write: 0, netIn: 0, netOut: 0) }
    let runs = StatsChart(metric: .memory, samples: [at(200, [.memory]), at(198, [.memory]), at(196, [.cpu]), at(194, [.memory]), at(100, [.memory]), at(98, [.memory])], range: 300).points.map(\.run)
    assert(runs == [1, 1, 2, 3, 3], "chart runs \(runs)")
    func pts(_ m: Metric) -> Int { StatsChart(metric: m, samples: [smp, cpuOnly], range: 120).points.count }
    assert(pts(.memory) == 1 && pts(.gpu) == 1 && pts(.cpu) == 4, "chart points \(pts(.memory)) \(pts(.gpu)) \(pts(.cpu))")
    let procs = ps ?? []
    assert(procs.count > 50 && procs.contains { $0.name == "WindowServer" }, "processes \(procs.count)")
    for m in Metric.allCases {
        for style in statsStyles.map(\.0) { for label in statsLabels.map(\.0) {
            assert(statsImage(m, snap, [], style: style, label: label).size.width > 0)
        } }
        print("\(m.title): \(valueText(m, m.choices[0].key, snap))  \(headline(m, snap).detail)  top: "
              + procs.sorted { $0.sortKey(m) > $1.sortKey(m) }.prefix(3).map { "\($0.name) \(procValue(m, $0))" }.joined(separator: ", "))
    }

    featureSelftests()  // Sources/FeatureTests.swift

    // render the real title + menu against live data
    _ = NSApplication.shared
    let a = App(), m = NSMenu()
    a.usage = [fetchClaudeUsage(), fetchCodex()?.usage].compactMap { $0 }  // live, through the real CLIs
    a.lastFetch = Date()
    a.menuNeedsUpdate(m)
    print("title: \(a.menuTitle().string)")
    print("menu width: \(Int(m.size.width))")
    let nativeMenuChrome: CGFloat = 8
    assert(m.size.width <= menuWidth + nativeMenuChrome + 1, "Claude menu as wide as the others, including native chrome (\(m.size.width))")
    m.items.forEach { print($0.isSeparatorItem ? "  ———" : $0.view != nil ? "  [view \(Int($0.view!.frame.width))x\(Int($0.view!.frame.height))]" : "  " + $0.title) }
    print("usage: \(a.usage.map { "\($0.source): " + $0.limits.map { "\($0.label) \(Int($0.pct))%" }.joined(separator: ", ") })")
    print("selftest ok")
}

if let i = CommandLine.arguments.firstIndex(of: "--agent-hook"), i + 1 < CommandLine.arguments.count,
   let provider = AgentProvider(rawValue: CommandLine.arguments[i + 1]) {
    AgentBridge.runHook(provider, event: CommandLine.arguments.dropFirst(i + 2).first); exit(0)
}
if CommandLine.arguments.contains("--picker-selftest") {
    do { try MainActor.assumeIsolated { try pickerSelftest() } } catch { print(error.localizedDescription); exit(1) }; exit(0)
}
if CommandLine.arguments.contains("--terminal-render-selftest") {
    do { try MainActor.assumeIsolated { try terminalRenderSelftest() } } catch { print(error.localizedDescription); exit(1) }; exit(0)
}
if CommandLine.arguments.contains("--embedded-terminal-selftest") {
    do { try MainActor.assumeIsolated { try embeddedTerminalSelftest() } } catch { print(error.localizedDescription); exit(1) }; exit(0)
}
if CommandLine.arguments.contains("--agent-selftest") { agentSelftests(); exit(0) }
if CommandLine.arguments.contains("--update-selftest") { updateSelftests(); exit(0) }
if CommandLine.arguments.contains("--files-selftest") { fileToolSelftests(); exit(0) }
if CommandLine.arguments.contains("--terminal-control-selftest") {
    let pure = NSAppleScript(source: "on controlterminal(theTTY, operation, inputText, agentName)\nreturn inputText & agentName\nend controlterminal")!
    var pureError: NSDictionary?
    _ = pure.compileAndReturnError(&pureError)
    let event = NSAppleEventDescriptor(eventClass: AEEventClass(kASAppleScriptSuite), eventID: AEEventID(kASSubroutineEvent), targetDescriptor: nil,
                                      returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
    event.setParam(NSAppleEventDescriptor(string: "controlterminal"), forKeyword: AEKeyword(keyASSubroutineName))
    event.setParam(TerminalControl.arguments(tty: "test", operation: "test", text: "round", agent: "trip"), forKeyword: AEKeyword(keyDirectObject))
    let reply = pure.executeAppleEvent(event, error: &pureError)
    guard reply.stringValue == "roundtrip", pureError == nil else { print("Terminal argument round-trip failed"); exit(1) }
    var error: NSDictionary?
    guard NSAppleScript(source: TerminalControl.script(bundleID: "com.apple.Terminal"))?.compileAndReturnError(&error) == true else {
        print("Terminal script failed: \(String(describing: error))"); exit(1)
    }
    if CommandLine.arguments.contains("--live-fixture") {
        do { try terminalFixtureTest() } catch { print(error.localizedDescription); exit(1) }
    }
    print("Terminal native control script compiles"); exit(0)
}
if let i = CommandLine.arguments.firstIndex(of: "--terminal-read-check"), i + 1 < CommandLine.arguments.count,
   let pid = Int32(CommandLine.arguments[i + 1]) {
    do {
        guard let session = TerminalAgents.read().first(where: { $0.pid == pid }) else { throw AgentBridge.failure("No matching existing terminal agent.") }
        let text = try TerminalControl.perform("read", target: TerminalControl.target(session))
        print("Read selected TTY \(session.terminalTTY ?? ""): \(text.count) characters (content not printed)")
    } catch { print(error.localizedDescription); exit(1) }
    exit(0)
}
if CommandLine.arguments.contains("--agent-usage-diagnostics") {
    for source in Prefs.sources {
        let usage = source == "Claude" ? fetchClaudeUsage() : fetchCodex()?.usage
        print(source + ": " + (usage.map { $0.limits.map { "\($0.label) \(Int($0.remainingPercent))% left" }.joined(separator: ", ") } ?? "unavailable"))
    }
    exit(0)
}
if CommandLine.arguments.contains("--agent-list-terminals") {
    for session in TerminalAgents.read() {
        print("\(session.agent) · pid \(session.pid) · \(session.terminalTTY ?? "unknown terminal") · \(session.name)")
    }
    exit(0)
}
if CommandLine.arguments.contains("--selftest") { selftest(); exit(0) }
// `--dictate-test <seconds>`: record from the mic, transcribe, print (checks the dictation pipeline without Fn)
if let i = CommandLine.arguments.firstIndex(of: "--dictate-test") {
    let secs = CommandLine.arguments.count > i + 1 ? Double(CommandLine.arguments[i + 1]) ?? 4 : 4
    let d = Dictation.shared
    var done = false
    if CommandLine.arguments.count > i + 1, FileManager.default.fileExists(atPath: CommandLine.arguments[i + 1]) {
        Task { print("FILE TEXT: [\((try? await Dictation.transcribe(file: URL(fileURLWithPath: CommandLine.arguments[i + 1]))) ?? "error")]"); done = true }
        while !done { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
        exit(0)
    }
    d.onText = { print("TEXT: [\($0)]"); done = true }
    d.start()
    RunLoop.main.run(until: Date().addingTimeInterval(secs))
    print("level now \(d.level), phase \(String(describing: d.phase))")
    d.finish()
    let end = Date().addingTimeInterval(20)
    while !done, d.phase != nil || Date() < end, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
    exit(0)
}
// `--dictate-cancel-test`: cancel at points through startup (Fn turned out to be a shortcut); nothing may keep recording
if CommandLine.arguments.contains("--dictate-cancel-test") {
    let d = Dictation.shared
    // control: an uncancelled start must really record, or a pass below proves nothing (no mic access / no model)
    d.start()
    RunLoop.main.run(until: Date().addingTimeInterval(1.5))
    guard d.capturing else { print("FAIL: dictation never started recording (mic access or speech model missing)"); exit(2) }
    d.cancel()
    var leaked = false
    for delay in [0.0, 0.05, 0.1, 0.2, 0.3] {
        d.start()
        RunLoop.main.run(until: Date().addingTimeInterval(delay))
        d.cancel()
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))  // let a stray startup run to its end
        print("cancel after \(delay)s: recording \(d.capturing), phase \(String(describing: d.phase))")
        leaked = leaked || d.capturing
    }
    print(leaked ? "FAIL: mic still recording after cancel" : "ok: nothing left recording")
    exit(leaked ? 1 : 0)
}
// `--test-tap`: tap a short afplay loop at 20% for 2 s through the real engine, then tear down.
if CommandLine.arguments.contains("--test-tap") {
    testTap()
    exit(0)
}
// `--test-login claude|codex`: run the real in-app sign-in with the browser suppressed, check the link
// (and Codex code) are parsed, then cancel. Careful: a Codex sign-in signs Codex out when it starts.
if let i = CommandLine.arguments.firstIndex(of: "--test-login"), i + 1 < CommandLine.arguments.count {
    let session = LoginSession(CommandLine.arguments[i + 1] == "codex" ? .codex : .claude)
    session.extraEnv = ["BROWSER": "/usr/bin/true"]
    session.start()
    let end = Date().addingTimeInterval(25)
    while session.state == .starting && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.2)) }
    print("state: \(session.state)  link host: \(session.url?.host ?? "none")  code: \(session.userCode.map { _ in "found" } ?? "none")  needsCode: \(session.needsCode)")
    session.cancel()
    print("after cancel: \(session.state)")
    exit(session.url == nil ? 1 : 0)
}
// `--snapshot <dir>`: render Settings + both dropdown layouts (live data) to PNGs, for checking the UI.
if let i = CommandLine.arguments.firstIndex(of: "--snapshot"), i + 1 < CommandLine.arguments.count {
    _ = NSApplication.shared
    let dir = CommandLine.arguments[i + 1]
    let only = CommandLine.arguments.count > i + 2 ? CommandLine.arguments[i + 2] : nil  // `--snapshot <dir> island` renders only matching names
    func shot<V: View>(_ v: V, _ name: String, dark: Bool) {
        if let only, !name.localizedCaseInsensitiveContains(only) { return }
        let host = NSHostingView(rootView: v)
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let size = host.fittingSize
        let win = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
        win.contentView = host
        host.frame = CGRect(origin: .zero, size: size)
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: rep)
        try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(dir)/\(name)-\(dark ? "dark" : "light").png"))
    }
    let live = [fetchClaudeUsage(), fetchCodex()?.usage].compactMap { $0 }, ses = readSessions()
    Prefs.d.set(1.0, forKey: "stats.interval")
    Stats.shared.watch(.cpu, true)
    RunLoop.main.run(until: Date().addingTimeInterval(only == nil ? 8 : 0.5))  // a few seconds of history for the graphs
    Prefs.d.removeObject(forKey: "stats.interval")
    for dark in [true, false] {
        for page in SettingsPage.allCases {
            shot(SettingsPageView(page: page).frame(width: 720, height: page.metric == nil ? 1000 : 2100).background(Color(nsColor: .windowBackgroundColor)),
                 "settings-\(page.rawValue.replacingOccurrences(of: " ", with: ""))", dark: dark)
        }
        shot(SettingsView(), "settings-window", dark: dark)
        let demo = NoteStore(dir: notepadDir, key: "snapshot.scratch", base: "Notepad")
        demo.started = true; demo.open = ["Notepad 1.md", "Groceries.md", "Ideas.md"]; demo.current = "Groceries.md"
        demo.text = "# Groceries\n- oat milk\n- [x] eggs\n---\n**Call** `dentist` Tue, see [[Calendar]]"
        // the real panel (titled, full-size content), so title-bar insets show up as they do on screen
        let panel = Notepad.shared.makePanel(demo)
        panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        panel.setFrame(NSRect(x: 0, y: 0, width: 420, height: 300), display: true)
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        if let v = panel.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
            v.cacheDisplay(in: v.bounds, to: rep)
            try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(dir)/notepad-panel-\(dark ? "dark" : "light").png"))
        }
        shot(NotepadView(notes: demo).frame(width: 420, height: 300).background(Color(nsColor: .windowBackgroundColor)), "notepad", dark: dark)
        for k in Kind.allCases {
            shot(WidgetView(kind: k, size: .medium)
                    .background(LinearGradient(colors: dark ? [.indigo, .black] : [.cyan, .white], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .clipShape(RoundedRectangle(cornerRadius: 22)), "widget-\(k.rawValue)", dark: dark)
        }
        Clipboard.shared.setUp()
        shot(FileDropTargets(presets: DropPreset.video, count: 1, videos: true), "drop-ring-video", dark: dark)
        shot(FileDropTargets(presets: DropPreset.stills(pdfOnly: false), count: 2, videos: false), "drop-ring-files", dark: dark)
        shot(ClipboardView(store: .shared).frame(width: 640, height: 420).background(Color(nsColor: .windowBackgroundColor)), "clipboard-panel", dark: dark)
        featureShots { v, name in shot(v, name, dark: dark) }  // FeatureTests.swift
        shot(KeepAwakeMenu(awake: .shared).padding(.vertical, 6).background(Color(nsColor: .windowBackgroundColor)), "keep-awake-menu", dark: dark)
        for m in Metric.allCases {
            shot(StatsMenu(metric: m, stats: .shared).padding(.vertical, 6).background(Color(nsColor: .windowBackgroundColor)), "stats-menu-\(m.rawValue)", dark: dark)
            shot(HStack(spacing: 14) {
                ForEach(statsStyles, id: \.0) { st in Image(nsImage: statsImage(m, Stats.shared.snap, Stats.shared.history, style: st.0, label: st.0 == "value" ? "stacked" : "icon")) }
            }.padding(6).background(Color(nsColor: .windowBackgroundColor)), "stats-bar-\(m.rawValue)", dark: dark)
        }
        for style in ["compact", "full"] {
            shot(VStack(alignment: .leading, spacing: 10) {
                ForEach(live, id: \.source) { UsageSection(usage: $0, style: style) }
                Divider()
                SectionHeader(title: "Sessions")
                ForEach(ses, id: \.id) { Text("◐  \($0.name) — \($0.status)").font(.system(size: 13)) }
            }.padding(14).frame(width: menuWidth).background(Color(nsColor: .windowBackgroundColor)), "menu-\(style)", dark: dark)
        }
    }
    print("snapshots in \(dir)")
    exit(0)
}
migrateFromMenubarAI()  // Mac Utils was MenubarAI (com.jameshou.menubarai); bring its settings + clipboard over once
let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
