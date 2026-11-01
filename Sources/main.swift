import AppKit
import ServiceManagement
import UserNotifications

// MARK: - Data sources
// Claude Code keeps one JSON per live session in <config>/sessions/<pid>.json with
// status "busy" | "idle" | "waiting" (+ waitingFor) — the same state behind its ✳/◐ title icon.
// Usage comes from <config>/usage/latest.json, written by the statusline from the
// rate_limits Claude Code gets back from your account on every request.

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

struct Limit { let pct: Double, resetsAt: Date }
struct Usage { let account: String, fiveHour: Limit?, weekly: Limit?, updated: Date }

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

func limit(_ j: Any?, now: Date) -> Limit? {
    guard let j = j as? [String: Any], let pct = j["used_percentage"] as? Double,
          let r = j["resets_at"] as? Double else { return nil }
    let resets = Date(timeIntervalSince1970: r)
    // ponytail: data only refreshes while a Claude Code session runs; a passed reset means 0% used
    return resets <= now ? Limit(pct: 0, resetsAt: resets) : Limit(pct: pct, resetsAt: resets)
}

func readUsage(now: Date = Date()) -> [Usage] {
    accounts.compactMap { acct in
        guard let j = json(acct.dir.appendingPathComponent("usage/latest.json")),
              let rl = j["rate_limits"] as? [String: Any] else { return nil }
        return Usage(account: acct.name, fiveHour: limit(rl["five_hour"], now: now),
                     weekly: limit(rl["seven_day"], now: now),
                     updated: Date(timeIntervalSince1970: j["ts"] as? Double ?? 0))
    }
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

/// Usage thresholds (percent) that fire a one-time alert per reset window.
let thresholds: [Double] = [80, 95]
func crossed(_ pct: Double, alreadyFired: Set<Double>) -> Double? {
    thresholds.filter { pct >= $0 && !alreadyFired.contains($0) }.max()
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
    var firedThresholds: [String: Set<Double>] = [:]  // key: account + reset time
    var sessions: [Session] = []
    var usage: [Usage] = []
    var tick = 0
    var notificationsAllowed = false
    let defaults = UserDefaults.standard

    var notifyDone: Bool {
        get { defaults.object(forKey: "notifyDone") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "notifyDone") }
    }
    var muteWhenFocused: Bool {
        get { defaults.object(forKey: "muteWhenFocused") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "muteWhenFocused") }
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { ok, _ in
            DispatchQueue.main.async { self.notificationsAllowed = ok }
        }
        refresh()
        Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { _ in self.refresh() }
    }

    func refresh() {
        tick += 1
        sessions = readSessions()
        usage = readUsage()
        for (s, e) in events(previous: lastStatus, current: sessions) { notify(s, e) }
        lastStatus = Dictionary(sessions.map { ($0.id, $0.status) }, uniquingKeysWith: { a, _ in a })
        checkThresholds()
        updateTitle()
    }

    func updateTitle() {
        let waiting = sessions.filter { $0.status == "waiting" }.count
        let busy = sessions.filter { $0.status == "busy" }.count
        let title = NSMutableAttributedString()
        // always ✳; color = most urgent state: red waiting > blue working > dark orange idle
        let glyph = "✳", color: NSColor
        if waiting > 0 { color = .systemRed }
        else if busy > 0 { color = .systemBlue }
        else { color = NSColor(srgbRed: 0.8, green: 0.4, blue: 0.0, alpha: 1) }
        title.append(NSAttributedString(string: glyph, attributes: [.foregroundColor: color]))
        if busy + waiting > 0 { title.append(NSAttributedString(string: " \(busy + waiting)")) }
        if let five = usage.first?.fiveHour {
            let pctColor: NSColor = five.pct >= 80 ? .systemRed : five.pct >= 60 ? .systemYellow : .labelColor
            title.append(NSAttributedString(string: "  \(Int(five.pct))%", attributes: [.foregroundColor: pctColor]))
        }
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        title.addAttribute(.font, value: font, range: NSRange(location: 0, length: title.length))
        // glyph is the at-a-glance signal: draw it larger, nudged down to sit centered with the text
        title.addAttributes([.font: NSFont.systemFont(ofSize: 17, weight: .bold), .baselineOffset: -1.5],
                            range: NSRange(location: 0, length: (glyph as NSString).length))
        item.button?.attributedTitle = title
    }

    // MARK: Menu (rebuilt each time it opens)

    func menuNeedsUpdate(_ menu: NSMenu) {
        refresh()
        menu.removeAllItems()
        let now = Date()
        if usage.isEmpty { menu.addItem(info("No usage data yet — open a Claude Code session")) }
        for u in usage {
            if usage.count > 1 { menu.addItem(header(u.account)) }
            for (label, l) in [("5-hour", u.fiveHour), ("Weekly", u.weekly)] {
                guard let l else { continue }
                let row = info("\(label)  \(bar(l.pct))  \(Int(l.pct))%   resets in \(duration(l.resetsAt.timeIntervalSince(now)))")
                menu.addItem(row)
            }
            menu.addItem(info("updated \(duration(now.timeIntervalSince(u.updated))) ago", small: true))
        }
        menu.addItem(.separator())
        menu.addItem(header(sessions.isEmpty ? "No Claude Code sessions" : "Sessions"))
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
        menu.addItem(toggle("Notify when a prompt finishes", notifyDone, #selector(toggleNotify)))
        menu.addItem(toggle("Mute when its terminal is focused", muteWhenFocused, #selector(toggleMute)))
        menu.addItem(toggle("Launch at login", SMAppService.mainApp.status == .enabled, #selector(toggleLogin)))
        if !notificationsAllowed {
            menu.addItem(info("Notifications off — using fallback alerts. Enable in System Settings", small: true))
        }
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
    }

    func bar(_ pct: Double) -> String {
        let filled = Int((pct / 10).rounded())
        return String(repeating: "▰", count: min(10, filled)) + String(repeating: "▱", count: max(0, 10 - filled))
    }
    func info(_ s: String, small: Bool = false) -> NSMenuItem {
        let mi = NSMenuItem(title: s, action: nil, keyEquivalent: "")
        mi.attributedTitle = NSAttributedString(string: s, attributes: [
            .font: small ? NSFont.systemFont(ofSize: 11) : NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular),
            .foregroundColor: small ? NSColor.secondaryLabelColor : NSColor.labelColor,
        ])
        return mi
    }
    func header(_ s: String) -> NSMenuItem {
        if #available(macOS 14, *) { return .sectionHeader(title: s) }
        let mi = NSMenuItem(title: s, action: nil, keyEquivalent: ""); mi.isEnabled = false; return mi
    }
    func toggle(_ title: String, _ on: Bool, _ sel: Selector) -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: sel, keyEquivalent: "")
        mi.target = self
        mi.state = on ? .on : .off
        return mi
    }

    @objc func focus(_ sender: NSMenuItem) { hostApp(pid_t(sender.tag))?.activate() }
    @objc func toggleNotify() { notifyDone.toggle() }
    @objc func toggleMute() { muteWhenFocused.toggle() }
    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch { NSLog("launch at login: \(error)") }
    }

    // MARK: Notifications

    func notify(_ s: Session, _ e: Event) {
        if case .done = e, !notifyDone { return }
        let app = hostApp(s.pid)
        if muteWhenFocused, let app, app.isActive { return }
        switch e {
        case .done: post(title: "✳ \(s.name) is ready", body: "Claude finished — your turn.", pid: s.pid)
        case .needsInput(let why): post(title: "● \(s.name) needs you", body: "Waiting on: \(why)", pid: s.pid)
        }
    }

    func checkThresholds() {
        for u in usage {
            for (label, l) in [("5-hour", u.fiveHour), ("Weekly", u.weekly)] {
                guard let l else { continue }
                let key = "\(u.account)|\(label)|\(Int(l.resetsAt.timeIntervalSince1970))"
                guard let t = crossed(l.pct, alreadyFired: firedThresholds[key] ?? []) else { continue }
                firedThresholds[key, default: []].formUnion(thresholds.filter { $0 <= t })
                post(title: "Claude \(label) limit: \(Int(l.pct))% used",
                     body: "Resets in \(duration(l.resetsAt.timeIntervalSinceNow)).", pid: 0)
            }
        }
    }

    func post(title: String, body: String, pid: pid_t) {
        NSLog("%@", "notify: \(title) — \(body) [system notifications: \(notificationsAllowed)]")
        guard notificationsAllowed else {
            // ponytail: unsigned builds can be refused by UNUserNotificationCenter; osascript always works
            let esc = { (s: String) in s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", "display notification \"\(esc(body))\" with title \"\(esc(title))\" sound name \"Glass\""]
            try? p.run()
            return
        }
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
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
    assert(crossed(85, alreadyFired: []) == 80 && crossed(97, alreadyFired: [80]) == 95 && crossed(85, alreadyFired: [80]) == nil)
    let past = limit(["used_percentage": 50.0, "resets_at": 1.0], now: Date())
    assert(past?.pct == 0)
    // render the real title + menu against live data
    _ = NSApplication.shared
    let a = App(), m = NSMenu()
    a.menuNeedsUpdate(m)
    print("title: \(a.item.button?.attributedTitle.string ?? "")")
    m.items.forEach { print($0.isSeparatorItem ? "  ———" : "  " + ($0.state == .on ? "✓ " : "") + $0.title) }
    print("selftest ok")
}

if CommandLine.arguments.contains("--selftest") { selftest(); exit(0) }
let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
