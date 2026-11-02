import AppKit
import SwiftUI
import UserNotifications

// MARK: - Data sources
// Claude Code keeps one JSON per live session in <config>/sessions/<pid>.json with
// status "busy" | "idle" | "waiting" (+ waitingFor) — the same state behind its ✳/◐ title icon.
// Usage comes from the official CLIs (see Accounts.swift).

let home = FileManager.default.homeDirectoryForCurrentUser
// MENUBARAI_DIRS=/a:/b overrides the config dirs (used for testing).
let accounts: [(name: String, dir: URL)] = ProcessInfo.processInfo.environment["MENUBARAI_DIRS"].map {
    $0.split(separator: ":").map { (URL(fileURLWithPath: String($0)).lastPathComponent, URL(fileURLWithPath: String($0))) }
} ?? [
    ("Personal", home.appendingPathComponent(".claude")),
    ("Work", home.appendingPathComponent(".claude-work")),
]

struct Session {
    let id: String, pid: pid_t, name: String, cwd: String, account: String
    let status: String  // busy | idle | waiting
    let waitingFor: String?
    let since: Date
}

struct Limit { let label: String, pct: Double, resetsAt: Date }
struct Usage { let source: String, limits: [Limit], updated: Date }

func json(_ url: URL) -> [String: Any]? {
    guard let d = try? Data(contentsOf: url) else { return nil }
    return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
}

func alive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 || errno == EPERM }

func readSessions() -> [Session] {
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

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    var lastStatus: [String: String] = [:]
    var sessions: [Session] = []
    var usage: [Usage] = []
    var notificationsAllowed = false
    var settingsWindow: NSWindow?
    var lastFetch = Date.distantPast
    var fetching = false
    var keepAwake: KeepAwakeItem?

    func applicationDidFinishLaunching(_ n: Notification) {
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        item.button?.title = "✳"
        keepAwake = KeepAwakeItem()  // second menu bar icon, see KeepAwake.swift
        // Settings changes (symbols, colors, % toggle) show up immediately.
        var shownSources = Prefs.sources.filter(Prefs.shows)
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { _ in
            self.updateTitle()
            // a provider was just turned on: fetch it now instead of waiting for the next 3-minute round
            let now = Prefs.sources.filter(Prefs.shows)
            if now != shownSources { shownSources = now; self.fetchUsage() }
        }
        // Start polling only once permission is known, so launch-time alerts use real notifications.
        center.requestAuthorization(options: [.alert, .sound]) { ok, _ in
            DispatchQueue.main.async {
                self.notificationsAllowed = ok
                self.refresh()
                self.fetchUsage()
                Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { _ in self.refresh() }
                Timer.scheduledTimer(withTimeInterval: 180, repeats: true) { _ in self.fetchUsage() }
            }
        }
    }

    func applicationWillTerminate(_ n: Notification) { KeepAwake.shared.stop() }  // release assertion, undo lid setting

    func refresh() {
        sessions = readSessions()
        for (s, e) in events(previous: lastStatus, current: sessions) { notify(s, e) }
        lastStatus = Dictionary(sessions.map { ($0.id, $0.status) }, uniquingKeysWith: { a, _ in a })
        updateTitle()
    }

    /// Usage from `claude /usage` and the Codex app-server, off the main thread (each takes ~1s).
    func fetchUsage() {
        guard !fetching else { return }
        fetching = true
        DispatchQueue.global().async {
            let fresh = [Prefs.shows("Claude") ? fetchClaudeUsage() : nil,
                         Prefs.shows("Codex") ? fetchCodex()?.usage : nil].compactMap { $0 }
            DispatchQueue.main.async {
                self.fetching = false
                self.lastFetch = Date()
                // keep the last good numbers for a source that failed this round
                self.usage = Prefs.sources.filter(Prefs.shows).compactMap { src in fresh.first { $0.source == src } ?? self.usage.first { $0.source == src } }
                self.updateTitle()
            }
        }
    }

    func updateTitle() {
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
        item.button?.attributedTitle = title
        // ponytail: variableLength pads a text title ~11.5pt per side; fix the width to the text + 4pt each side
        item.length = ceil(title.size().width) + 0
    }

    // MARK: Menu (rebuilt each time it opens)

    func menuNeedsUpdate(_ menu: NSMenu) {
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
        menu.addItem(view(SectionHeader(title: sessions.isEmpty ? "No Claude Code sessions" : "Sessions")))
        for s in sessions {
            let (glyph, text): (String, String) = switch s.status {
            case "busy": ("◐", "working \(duration(now.timeIntervalSince(s.since)))")
            case "waiting": ("●", "needs you — \(s.waitingFor ?? "input")")
            default: ("✳", "ready")
            }
            let acct = accounts.count > 1 && s.account != "Personal" ? " [\(s.account)]" : ""
            let mi = NSMenuItem(title: "\(glyph)  \(s.name)\(acct) — \(text)", action: #selector(focus(_:)), keyEquivalent: "")
            mi.target = self
            mi.tag = Int(s.pid)
            mi.toolTip = s.cwd
            menu.addItem(mi)
        }
        menu.addItem(.separator())
        let settings = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    /// Non-clickable menu row drawn with SwiftUI (full color, not greyed out like disabled items).
    func view<V: View>(_ content: V) -> NSMenuItem {
        // menuWidth is the minimum; the row stretches when other items (e.g. "Settings… ⌘,") make the menu wider.
        let host = NSHostingView(rootView: content.padding(.horizontal, 14).padding(.vertical, 5)
            .frame(minWidth: menuWidth, maxWidth: .infinity, alignment: .leading))
        host.frame.size = host.fittingSize
        host.autoresizingMask = [.width]
        let mi = NSMenuItem()
        mi.view = host
        return mi
    }

    @objc func openSettings() {
        NotificationCenter.default.addObserver(forName: .accountsChanged, object: nil, queue: .main) { [weak self] _ in self?.fetchUsage() }
        if settingsWindow == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView()))
            w.title = "MenubarAI Settings"
            w.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
            w.toolbarStyle = .unified
            w.isReleasedWhenClosed = false
            w.center()
            settingsWindow = w
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    @objc func focus(_ sender: NSMenuItem) { hostApp(pid_t(sender.tag))?.activate() }

    // MARK: Notifications

    func notify(_ s: Session, _ e: Event) {
        if case .done = e, !Prefs.notifyDone { return }
        if case .needsInput = e, !Prefs.notifyWaiting { return }
        let app = hostApp(s.pid)
        if Prefs.muteWhenFocused, let app, app.isActive { return }
        switch e {
        case .done: post(title: "✳ \(s.name) is ready", pid: s.pid)
        case .needsInput: post(title: "● \(s.name) needs you", pid: s.pid)
        }
    }

    func post(title: String, pid: pid_t) {
        NSLog("%@", "notify: \(title) [system notifications: \(notificationsAllowed)]")
        guard notificationsAllowed else {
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

// MARK: - Self-test & entry

func selftest() {
    func s(_ id: String, _ st: String, _ w: String? = nil) -> Session {
        Session(id: id, pid: 1, name: id, cwd: "", account: "Personal", status: st, waitingFor: w, since: Date())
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
    // Keep Awake assertion actually registers with powerd
    let ka = KeepAwake()
    func held() -> Bool { (runTool("pmset", ["-g", "assertions"]) ?? "").contains("MenubarAI Keep Awake") }
    ka.start("1h", until: Date().addingTimeInterval(3600))
    assert(held() && ka.active, "assertion held while active")
    ka.stop()
    assert(!held() && !ka.active, "assertion released on stop")

    // render the real title + menu against live data
    _ = NSApplication.shared
    let a = App(), m = NSMenu()
    a.usage = [fetchClaudeUsage(), fetchCodex()?.usage].compactMap { $0 }  // live, through the real CLIs
    a.lastFetch = Date()
    a.menuNeedsUpdate(m)
    print("title: \(a.item.button?.attributedTitle.string ?? "")")
    m.items.forEach { print($0.isSeparatorItem ? "  ———" : $0.view != nil ? "  [view \(Int($0.view!.frame.width))x\(Int($0.view!.frame.height))]" : "  " + $0.title) }
    print("usage: \(a.usage.map { "\($0.source): " + $0.limits.map { "\($0.label) \(Int($0.pct))%" }.joined(separator: ", ") })")
    print("selftest ok")
}

if CommandLine.arguments.contains("--selftest") { selftest(); exit(0) }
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
    func shot<V: View>(_ v: V, _ name: String, dark: Bool) {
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
    for dark in [true, false] {
        for page in SettingsPage.allCases {
            shot(SettingsPageView(page: page).frame(width: 720, height: 1000).background(Color(nsColor: .windowBackgroundColor)),
                 "settings-\(page.rawValue.replacingOccurrences(of: " ", with: ""))", dark: dark)
        }
        shot(SettingsView(), "settings-window", dark: dark)
        shot(KeepAwakeView(awake: .shared).background(Color(nsColor: .windowBackgroundColor)), "keep-awake", dark: dark)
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
let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
