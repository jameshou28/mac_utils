import AppKit
import SwiftUI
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

func limit(_ label: String, pct: Double?, resets: Double?, now: Date) -> Limit? {
    guard let pct, let resets else { return nil }
    let at = Date(timeIntervalSince1970: resets)
    // ponytail: data only refreshes while a session runs; a passed reset means 0% used
    return Limit(label: label, pct: at <= now ? 0 : pct, resetsAt: at)
}

func readUsage(now: Date = Date()) -> [Usage] {
    let claude: [Usage] = accounts.compactMap { acct in
        guard let j = json(acct.dir.appendingPathComponent("usage/latest.json")),
              let rl = j["rate_limits"] as? [String: Any] else { return nil }
        let five = rl["five_hour"] as? [String: Any], week = rl["seven_day"] as? [String: Any]
        return Usage(source: acct.name == "Personal" ? "Claude" : "Claude · \(acct.name)",
                     limits: [limit("5-hour", pct: five?["used_percentage"] as? Double, resets: five?["resets_at"] as? Double, now: now),
                              limit("Weekly", pct: week?["used_percentage"] as? Double, resets: week?["resets_at"] as? Double, now: now)].compactMap { $0 },
                     updated: Date(timeIntervalSince1970: j["ts"] as? Double ?? 0))
    }
    return claude + [readCodexUsage(now: now)].compactMap { $0 }
}

// Codex logs its rate limits into ~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl ("token_count" events).
let env = ProcessInfo.processInfo.environment
let codexRoot: URL? = env["MENUBARAI_CODEX"].map { URL(fileURLWithPath: $0) }
    ?? (env["MENUBARAI_DIRS"] == nil ? home.appendingPathComponent(".codex/sessions") : nil)

struct CodexRaw { var limits: [(label: String, pct: Double, resets: Double)]; var updated: Date }
var codexCache: (key: String, raw: CodexRaw?)?

func windowLabel(_ minutes: Int) -> String {
    switch minutes {
    case 300: return "5-hour"
    case 10080: return "Weekly"
    case 43200: return "Monthly"
    default: return minutes % 1440 == 0 ? "\(minutes / 1440)-day" : "\(minutes / 60)-hour"
    }
}

func newestRollouts(_ root: URL, limit: Int) -> [URL] {
    func desc(_ u: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: u, includingPropertiesForKeys: nil)) ?? [])
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }
    var out: [URL] = []
    for y in desc(root) { for m in desc(y) { for d in desc(m) {
        for f in desc(d) where f.pathExtension == "jsonl" { out.append(f); if out.count >= limit { return out } }
    } } }
    return out
}

/// Last rate_limits record in the tail of a rollout file (logs grow to MBs, so only the tail is read).
func codexLimits(in file: URL) -> CodexRaw? {
    guard let h = try? FileHandle(forReadingFrom: file) else { return nil }
    defer { try? h.close() }
    let size = (try? h.seekToEnd()) ?? 0
    try? h.seek(toOffset: size > 262_144 ? size - 262_144 : 0)
    guard let data = try? h.readToEnd(), let text = String(data: data, encoding: .utf8) else { return nil }
    let iso = ISO8601DateFormatter()
    iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    for line in text.split(separator: "\n").reversed() where line.contains("\"rate_limits\":{") {
        guard let j = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              let rl = (j["payload"] as? [String: Any])?["rate_limits"] as? [String: Any] else { continue }
        let limits = ["primary", "secondary"].compactMap { k -> (String, Double, Double)? in
            guard let w = rl[k] as? [String: Any], let pct = w["used_percent"] as? Double,
                  let mins = w["window_minutes"] as? Int, let r = w["resets_at"] as? Double else { return nil }
            return (windowLabel(mins), pct, r)
        }
        guard !limits.isEmpty else { continue }
        return CodexRaw(limits: limits.map { (label: $0.0, pct: $0.1, resets: $0.2) },
                        updated: (j["timestamp"] as? String).flatMap { iso.date(from: $0) } ?? .distantPast)
    }
    return nil
}

func readCodexUsage(now: Date) -> Usage? {
    guard let root = codexRoot else { return nil }
    let files = newestRollouts(root, limit: 8)
    guard let newest = files.first else { return nil }
    let mtime = (try? newest.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    let key = "\(newest.path)|\(mtime.timeIntervalSince1970)"
    if codexCache?.key != key { codexCache = (key, files.lazy.compactMap(codexLimits).first) }
    guard let raw = codexCache?.raw else { return nil }
    return Usage(source: "Codex", limits: raw.limits.compactMap { limit($0.label, pct: $0.pct, resets: $0.resets, now: now) },
                 updated: raw.updated)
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

    func applicationDidFinishLaunching(_ n: Notification) {
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        item.button?.title = "✳"
        // Settings changes (symbols, colors, % toggle) show up immediately.
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { _ in
            self.updateTitle()
        }
        // Start polling only once permission is known, so launch-time alerts use real notifications.
        center.requestAuthorization(options: [.alert, .sound]) { ok, _ in
            DispatchQueue.main.async {
                self.notificationsAllowed = ok
                self.refresh()
                Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { _ in self.refresh() }
            }
        }
    }

    func refresh() {
        sessions = readSessions()
        usage = readUsage()
        for (s, e) in events(previous: lastStatus, current: sessions) { notify(s, e) }
        lastStatus = Dictionary(sessions.map { ($0.id, $0.status) }, uniquingKeysWith: { a, _ in a })
        updateTitle()
    }

    func updateTitle() {
        // color/symbol = most urgent state (customizable in Settings): needs you > working > idle
        let state = sessions.contains { $0.status == "waiting" } ? "waiting"
            : sessions.contains { $0.status == "busy" } ? "working" : "idle"
        let glyph = Prefs.symbol(state)
        let title = NSMutableAttributedString(string: glyph, attributes: [.foregroundColor: Prefs.color(state)])
        if Prefs.showPercent, let five = usage.first(where: { $0.source == "Claude" })?.limits.first(where: { $0.label == "5-hour" }) {
            let pctColor = UsagePalette.current.nsColor(used: five.pct)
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
        let now = Date(), style = Prefs.style
        if usage.isEmpty {
            menu.addItem(view(Text("No usage data yet. Open Settings to set up usage sync.").font(.system(size: 12)).foregroundStyle(.secondary)))
        }
        for u in usage { menu.addItem(view(UsageSection(usage: u, style: style, now: now))) }
        menu.addItem(.separator())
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
    assert(limit("5-hour", pct: 50, resets: 1, now: Date())?.pct == 0, "passed reset reads as 0%")
    assert(windowLabel(300) == "5-hour" && windowLabel(10080) == "Weekly" && windowLabel(43200) == "Monthly")
    // usage sync: install wraps the original statusline, the helper saves rate_limits + runs it, remove restores it
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("menubarai-sync-\(getpid())")
    try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let orig = "echo 'my status' $(cat | wc -c | tr -d ' ')"
    try! JSONSerialization.data(withJSONObject: ["model": "opus", "statusLine": ["type": "command", "command": orig, "refreshInterval": 3]])
        .write(to: UsageSync.settingsURL(tmp))
    assert(UsageSync.state(tmp) == .off)
    try! UsageSync.install(tmp, exe: CommandLine.arguments[0])
    assert(UsageSync.state(tmp) == .ours)
    let line = json(UsageSync.settingsURL(tmp))!["statusLine"] as! [String: Any]
    assert(line["refreshInterval"] as? Int == 3 && json(UsageSync.settingsURL(tmp))!["model"] as? String == "opus", "other settings kept")
    let p = Process(), inPipe = Pipe(), outPipe = Pipe()
    p.executableURL = URL(fileURLWithPath: "/bin/sh"); p.arguments = ["-c", line["command"] as! String]
    p.standardInput = inPipe; p.standardOutput = outPipe
    try! p.run()
    let sample = #"{"rate_limits":{"five_hour":{"used_percentage":12,"resets_at":4102444800}}}"#
    inPipe.fileHandleForWriting.write(Data(sample.utf8)); try! inPipe.fileHandleForWriting.close()
    let printed = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)!
    p.waitUntilExit()
    assert(printed == "my status \(sample.utf8.count)\n", "original statusline got stdin + printed: \(printed)")
    let saved = json(tmp.appendingPathComponent("usage/latest.json"))
    assert(((saved?["rate_limits"] as? [String: Any])?["five_hour"] as? [String: Any])?["used_percentage"] as? Int == 12, "rate_limits saved")
    try! UsageSync.remove(tmp)
    assert(UsageSync.command(tmp) == orig && UsageSync.state(tmp) == .external, "original restored")
    // render the real title + menu against live data
    _ = NSApplication.shared
    let a = App(), m = NSMenu()
    a.menuNeedsUpdate(m)
    print("title: \(a.item.button?.attributedTitle.string ?? "")")
    m.items.forEach { print($0.isSeparatorItem ? "  ———" : $0.view != nil ? "  [view \(Int($0.view!.frame.width))x\(Int($0.view!.frame.height))]" : "  " + $0.title) }
    print("usage: \(a.usage.map { "\($0.source): " + $0.limits.map { "\($0.label) \(Int($0.pct))%" }.joined(separator: ", ") })")
    print("selftest ok")
}

if let i = CommandLine.arguments.firstIndex(of: "--statusline") {
    exit(UsageSync.runHelper(Array(CommandLine.arguments[(i + 1)...])))
}
if CommandLine.arguments.contains("--selftest") { selftest(); exit(0) }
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
    let live = readUsage(), ses = readSessions()
    for dark in [true, false] {
        for page in SettingsPage.allCases {
            shot(SettingsPageView(page: page).frame(width: 720, height: 1000).background(Color(nsColor: .windowBackgroundColor)),
                 "settings-\(page.rawValue.replacingOccurrences(of: " ", with: ""))", dark: dark)
        }
        shot(SettingsView(), "settings-window", dark: dark)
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
