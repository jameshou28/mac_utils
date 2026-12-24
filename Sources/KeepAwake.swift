import AppKit
import Combine
import IOKit.pwr_mgt
import SwiftUI

// Keep Awake: a second menu bar icon (same app) that holds an IOKit power assertion,
// like Amphetamine / Vorssaint. "Lid closed" uses `pmset -a disablesleep`, which needs root:
// a one-time admin prompt installs a sudoers rule allowing exactly that command.

enum Awake {
    static let icons = ["cup.and.saucer", "eye", "moon", "lightbulb", "bolt"]
    static let colors: [(name: String, hex: String)] = [
        ("Orange", "#FF9F0A"), ("Green", "#30D158"), ("Blue", "#0A84FF"),
        ("Purple", "#BF5AF2"), ("Red", "#FF375F"), ("None", ""),
    ]
    static let chips: [(label: String, secs: TimeInterval?)] = [
        ("15m", 900), ("30m", 1800), ("1h", 3600), ("2h", 7200),
        ("4h", 14400), ("8h", 28800), ("∞", nil),
    ]
    static let intervals: [(secs: Double, label: String)] = [(30, "30 sec"), (60, "1 min"), (120, "2 min"), (300, "5 min"), (600, "10 min")]
    static var d: UserDefaults { Prefs.d }
    static var icon: String { d.string(forKey: "awake.icon") ?? icons[0] }
    static var colorHex: String { d.string(forKey: "awake.color") ?? accentNS.hex }  // own color, else the app accent
    static var allowDisplaySleep: Bool { d.bool(forKey: "awake.allowDisplaySleep") }
    static var onLaunch: Bool { d.bool(forKey: "awake.onLaunch") }
    static var jiggle: Bool { d.bool(forKey: "awake.jiggle") }
    static var jiggleInterval: Double { d.object(forKey: "awake.jiggleInterval") as? Double ?? 60 }
    static var lid: Bool { d.bool(forKey: "awake.lid") }
    /// Right-click links to Claude (default) or starts the default duration.
    static var rightClickClaude: Bool { d.object(forKey: "awake.rightClaude") as? Bool ?? true }
    /// How long Claude mode stays on after the last session stopped working.
    static var claudeGrace: Double { d.object(forKey: "awake.claudeGrace") as? Double ?? 120 }
    static let claudeChip = "Claude"
    static var defaultChip: (label: String, secs: TimeInterval?) {
        chips.first { $0.label == d.string(forKey: "awake.default") } ?? chips[2]  // 1h
    }
}

/// Next time the clock shows `t`'s hour:minute, strictly after `now` (rolls to tomorrow if it's passed).
func nextOccurrence(of t: Date, after now: Date, cal: Calendar = .current) -> Date {
    cal.nextDate(after: now, matching: cal.dateComponents([.hour, .minute], from: t), matchingPolicy: .nextTime) ?? now
}

/// Claude mode: on while any session is busy or waiting; after that, on for `grace` more.
/// Returns whether to stay on and the updated "last working" time.
func claudeLink(statuses: [String], lastWorking: Date, now: Date, grace: TimeInterval) -> (keep: Bool, lastWorking: Date) {
    if statuses.contains(where: { $0 == "busy" || $0 == "waiting" }) { return (true, now) }
    return (now.timeIntervalSince(lastWorking) < grace, lastWorking)
}

func timeLeft(_ t: TimeInterval) -> String { t < 60 ? "\(max(0, Int(t)))s" : duration(t) }

/// One admin prompt: installs /etc/sudoers.d/<file> letting this user run exactly `commands` (full argv) with `sudo -n`.
/// Already allowed (a NOPASSWD line in `sudo -l`) → no prompt.
func installSudoRule(file: String, commands: [String], why: String) -> Bool {
    // `sudo -l <cmd>` succeeds for any admin even when a password is needed, so look for each command on a NOPASSWD line.
    let test = { () -> Bool in
        let nopasswd = output("/usr/bin/sudo", ["-n", "-l"]).split(separator: "\n").filter { $0.contains("NOPASSWD:") }
        return commands.allSatisfy { c in nopasswd.contains { $0.contains(c) } }
    }
    if test() { return true }
    let user = NSUserName()
    guard user.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil else { return false }
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(file)
    let rule = "\(user) ALL=(root) NOPASSWD: \(commands.joined(separator: ", "))\n"
    guard (try? rule.write(to: tmp, atomically: true, encoding: .utf8)) != nil else { return false }
    let sh = "/usr/sbin/visudo -cf '\(tmp.path)' && /usr/bin/install -m 0440 -o root -g wheel '\(tmp.path)' /etc/sudoers.d/\(file)"
    let script = "do shell script \"\(sh)\" with prompt \"Mac Utils needs permission to \(why).\" with administrator privileges"
    return runQuiet("/usr/bin/osascript", ["-e", script]) && test()
}

@discardableResult
func runQuiet(_ exe: String, _ args: [String]) -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return false }
    p.waitUntilExit()
    return p.terminationStatus == 0
}

final class KeepAwake: ObservableObject {
    static let shared = KeepAwake()
    /// Which chip started it ("15m", "∞", "Until"); nil = off.
    @Published private(set) var chip: String?
    @Published private(set) var endsAt: Date?  // nil = until turned off
    /// Claude mode: sessions working right now, and when one last was.
    @Published private(set) var claudeWorking = 0
    private var claudeLastWorking = Date()
    var active: Bool { chip != nil }
    var onChange: () -> Void = {}

    private var assertion: IOPMAssertionID = 0
    private var heldDisplay: Bool?  // assertion held: true = display stays on, false = system only, nil = none
    private var lidOn = Prefs.d.bool(forKey: "awake.lidApplied")
    private var tick: Timer?, endTimer: Timer?, endTimerAt: Date?
    private var lastJiggle = Date.distantPast
    private var hub: AnyCancellable?

    init() {
        // disablesleep survives a crash or reboot; undo it if we left it on.
        if lidOn { setLid(false) }
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.apply()
        }
    }

    func toggle(_ chip: String, for secs: TimeInterval?) {
        if self.chip == chip { stop() } else { start(chip, until: secs.map { Date().addingTimeInterval($0) }) }
    }
    func start(_ chip: String, until: Date?) {
        self.chip = chip; endsAt = until
        if chip == Awake.claudeChip { claudeLastWorking = Date(); checkClaude() }
        apply()
    }
    func startClaude() { start(Awake.claudeChip, until: nil) }

    private func checkClaude() {
        let st = readSessions().map(\.status)
        claudeWorking = st.filter { $0 == "busy" || $0 == "waiting" }.count
        let r = claudeLink(statuses: st, lastWorking: claudeLastWorking, now: Date(), grace: Awake.claudeGrace)
        claudeLastWorking = r.lastWorking
        if !r.keep { stop() }
    }
    func stop() { chip = nil; endsAt = nil; apply() }

    /// Brings the assertion, lid setting and timer in line with the current state + prefs. Idempotent.
    func apply() {
        let want: Bool? = active ? !Awake.allowDisplaySleep : nil
        if want != heldDisplay {
            if heldDisplay != nil { IOPMAssertionRelease(assertion) }
            heldDisplay = nil
            if let want {
                let type = want ? kIOPMAssertionTypePreventUserIdleDisplaySleep : kIOPMAssertionTypePreventUserIdleSystemSleep
                if IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                               "Mac Utils Keep Awake" as CFString, &assertion) == kIOReturnSuccess {
                    heldDisplay = want
                }
            }
        }
        if (active && Awake.lid) != lidOn { setLid(!lidOn) }
        // timers only for what needs checking: a timed session ends on a one-shot timer; Claude mode and jiggle check
        // every 5 s ("∞" with neither needs nothing)
        let ends = active ? endsAt : nil
        if ends != endTimerAt {
            endTimer?.invalidate(); endTimer = nil; endTimerAt = ends
            if let ends {
                let t = Timer(fire: ends, interval: 0, repeats: false) { [weak self] _ in self?.stop() }
                RunLoop.main.add(t, forMode: .common)
                endTimer = t
            }
        }
        let claudeMode = active && chip == Awake.claudeChip
        if active && (claudeMode || Awake.jiggle) {
            if tick == nil {
                let t = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.onTick() }
                t.tolerance = 1
                tick = t
            }
        } else {
            tick?.invalidate()
            tick = nil
        }
        // Claude mode follows session changes as they happen; the 5 s tick only runs out the idle grace period
        if claudeMode, hub == nil {
            hub = AgentHub.shared.objectWillChange.receive(on: DispatchQueue.main)
                .sink { [weak self] _ in if self?.chip == Awake.claudeChip { self?.checkClaude() } }
        } else if !claudeMode { hub = nil }
        onChange()
    }

    private func setLid(_ on: Bool) {
        guard runQuiet("/usr/bin/sudo", ["-n", "/usr/bin/pmset", "-a", "disablesleep", on ? "1" : "0"]) else {
            return NSLog("keep awake: pmset disablesleep \(on) failed (helper not installed?)")
        }
        lidOn = on
        Prefs.d.set(on, forKey: "awake.lidApplied")
    }

    private func onTick() {
        if let endsAt, Date() >= endsAt { return stop() }
        if chip == Awake.claudeChip { checkClaude(); if !active { return } }
        let every = Awake.jiggleInterval
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        // only nudge while you're away, so it never fights your own mouse
        if Awake.jiggle, idle >= every, Date().timeIntervalSince(lastJiggle) >= every {
            lastJiggle = Date()
            guard let p = CGEvent(source: nil)?.location else { return }
            for q in [CGPoint(x: p.x + 1, y: p.y), p] {
                CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: q, mouseButton: .left)?.post(tap: .cghidEventTap)
            }
        }
    }

    func status(now: Date = Date()) -> String {
        guard active else { return "The Mac follows its normal energy rules" }
        if chip == Awake.claudeChip {
            return claudeWorking > 0 ? "Awake while Claude works · \(claudeWorking) working"
                : "Claude idle · stops in \(timeLeft(Awake.claudeGrace - now.timeIntervalSince(claudeLastWorking)))"
        }
        guard let endsAt else { return "Awake until you turn it off" }
        return "Awake \(timeLeft(endsAt.timeIntervalSince(now))) more · until \(endsAt.formatted(date: .omitted, time: .shortened))"
    }

    /// One admin prompt: installs /etc/sudoers.d/menubarai-pmset allowing only `pmset -a disablesleep 0|1`.
    static func installLidHelper() -> Bool {
        installSudoRule(file: "menubarai-pmset", commands: ["/usr/bin/pmset -a disablesleep 0", "/usr/bin/pmset -a disablesleep 1"],
                        why: "keep your Mac awake with the lid closed")
    }
}

// MARK: - Menu bar icon + menu

/// Left click opens a real NSMenu (closes on any outside click, same look as the main dropdown);
/// right click links to Claude sessions (or starts the default duration), or stops if already on.
final class KeepAwakeItem: NSObject, NSMenuDelegate {
    var item: NSStatusItem? { MenuBar.shared[.keepAwake] }
    let menu = NSMenu()
    let openSettings: () -> Void

    init(openSettings: @escaping () -> Void) {
        self.openSettings = openSettings
        super.init()
        AppAppearance.apply(to: menu)
        menu.delegate = self
        MenuBar.shared.ownMenus.append(menu)
        MenuBar.shared.register(.keepAwake) { [weak self] it in
            it.button?.target = self
            it.button?.action = #selector(KeepAwakeItem.click)
            it.button?.sendAction(on: [.leftMouseDown, .rightMouseUp])
            self?.updateIcon()
        }
        KeepAwake.shared.onChange = { [weak self] in self?.updateIcon() }
        if Awake.onLaunch { KeepAwake.shared.start("∞", until: nil) }
        updateIcon()
    }

    @objc func click() {
        if NSApp.currentEvent?.type == .rightMouseUp {
            let a = KeepAwake.shared, c = Awake.defaultChip
            if a.active { return a.stop() }
            return Awake.rightClickClaude ? a.startClaude() : a.start(c.label, until: c.secs.map { Date().addingTimeInterval($0) })
        }
        // ponytail: attach the menu only for this click, so right click can do something else
        item?.menu = menu
        item?.button?.performClick(nil)
        item?.menu = nil
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let host = NSHostingView(rootView: KeepAwakeMenu(awake: .shared))
        host.frame.size = host.fittingSize
        let mi = NSMenuItem()
        mi.view = host
        menu.addItem(mi)
        menu.addItem(.separator())
        let s = NSMenuItem(title: "Keep Awake Settings…", action: #selector(settings), keyEquivalent: "")
        s.target = self
        menu.addItem(s)
    }

    @objc func settings() {
        Prefs.d.set(SettingsPage.keepAwake.rawValue, forKey: "settingsPage")
        openSettings()
    }

    private var iconKey = ""
    func updateIcon() {
        let a = KeepAwake.shared
        item?.button?.toolTip = a.status() + "\nRight-click: " + (a.active ? "stop" : Awake.rightClickClaude ? "sync to agent sessions" : "start \(Awake.defaultChip.label)")
        // runs on every settings change: rebuild the image (which re-snapshots the menu bar item) only when it differs
        let key = "\(Awake.icon)|\(a.active)|\(Awake.colorHex)"
        if key == iconKey, item?.button?.image != nil { return }
        iconKey = key
        var img = NSImage(systemSymbolName: Awake.icon + (a.active ? ".fill" : ""), accessibilityDescription: "Keep Awake")
        if a.active, let c = NSColor(hex: Awake.colorHex) {
            img = img?.withSymbolConfiguration(.init(paletteColors: [c]))
            img?.isTemplate = false
        } else {
            img?.isTemplate = true
        }
        item?.button?.image = img
    }
}

// MARK: - Dropdown

var awakeTint: Color { Color(nsColor: NSColor(hex: Awake.colorHex) ?? .controlAccentColor) }

struct KeepAwakeMenu: View {
    @ObservedObject var awake: KeepAwake
    @AppStorage("awake.color") private var color = accentNS.hex
    /// Time for the Until… chip; starts at the next half hour, 1h+ out.
    @State private var until = Date(timeIntervalSinceReferenceDate: ((Date().timeIntervalSinceReferenceDate + 3600) / 1800).rounded(.up) * 1800)

    var body: some View {
        let tint = awakeTint
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Keep Awake").font(.system(size: 13, weight: .bold))
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        Text(awake.status(now: ctx.date)).font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
                Spacer()
                Toggle("", isOn: Binding(get: { awake.active }, set: { $0 ? awake.start("∞", until: nil) : awake.stop() }))
                    .toggleStyle(AccentSwitch(tint: tint)).labelsHidden()
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
                ForEach(Awake.chips, id: \.label) { c in
                    chip(Text(c.label), on: awake.chip == c.label, tint: tint) { awake.toggle(c.label, for: c.secs) }
                }
                chip(Text("Until"), on: awake.chip == "Until", tint: tint) {
                    awake.chip == "Until" ? awake.stop() : startUntil()
                }
            }
            HStack(spacing: 6) {
                Text("Until time").foregroundStyle(.secondary)
                Spacer()
                stepButton("minus") { until.addTimeInterval(-900) }
                Text(until.formatted(date: .omitted, time: .shortened)).monospacedDigit().frame(minWidth: 64)
                stepButton("plus") { until.addTimeInterval(900) }
            }
            .font(.system(size: 12))
            HStack {
                Text("Sync to Agent Sessions").font(.system(size: 12))
                Spacer()
                Toggle("", isOn: Binding(get: { awake.chip == Awake.claudeChip },
                                         set: { $0 ? awake.startClaude() : awake.stop() }))
                    .toggleStyle(AccentSwitch(tint: tint)).labelsHidden().controlSize(.mini)
            }
            .help("Stay awake while Claude Code is working")
        }
        .padding(.horizontal, 14).padding(.vertical, 6)
        .frame(width: menuWidth)
    }

    func startUntil() { awake.start("Until", until: nextOccurrence(of: until, after: Date())) }

    func stepButton(_ sym: String, _ act: @escaping () -> Void) -> some View {
        Button {
            act()
            if awake.chip == "Until" { startUntil() }  // adjusting a running Until moves its end
        } label: {
            Image(systemName: sym).font(.system(size: 10, weight: .bold)).frame(width: 22, height: 20)
                .background(Capsule().fill(Color.primary.opacity(0.1))).contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    func chip(_ label: Text, on: Bool, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            label.font(.system(size: 12, weight: .semibold)).lineLimit(1)
                .frame(maxWidth: .infinity, minHeight: 24)
                .background(Capsule().fill(on ? tint : Color.primary.opacity(0.1)))
                .foregroundStyle(on ? Color.white : Color.primary)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Settings page

struct KeepAwakePage: View {
    @AppStorage("awake.default") private var defaultChip = "1h"
    @AppStorage("awake.icon") private var icon = Awake.icons[0]
    @AppStorage("awake.color") private var color = accentNS.hex
    @AppStorage("awake.allowDisplaySleep") private var allowDisplaySleep = false
    @AppStorage("awake.onLaunch") private var onLaunch = false
    @AppStorage("awake.jiggle") private var jiggle = false
    @AppStorage("awake.jiggleInterval") private var interval = 60.0
    @AppStorage("awake.lid") private var lid = false
    @AppStorage("awake.rightClaude") private var rightClaude = true
    @AppStorage("awake.claudeGrace") private var grace = 120.0
    @State private var installing = false

    var body: some View {
        let tint = awakeTint
        Form {
            Section {
                Picker("Default duration", selection: $defaultChip) {
                    ForEach(Awake.chips, id: \.label) { Text($0.label == "∞" ? "Until turned off" : $0.label).tag($0.label) }
                }
                Picker("Right-click", selection: $rightClaude) {
                    Text("Sync to agent sessions").tag(true)
                    Text("Start the default duration").tag(false)
                }
                Picker("After Claude stops", selection: $grace) {
                    ForEach([(60.0, "1 min"), (120.0, "2 min"), (300.0, "5 min"), (600.0, "10 min"), (1800.0, "30 min")], id: \.0) { Text($0.1).tag($0.0) }
                }
            } footer: {
                Text("Stays on while Claude Code is working or waiting on you.")
            }
            Section("Icon") {
                LabeledContent("Active icon") {
                    HStack(spacing: 6) {
                        ForEach(Awake.icons, id: \.self) { name in
                            pick(selected: icon == name, tint: tint) { icon = name } label: {
                                Image(systemName: name + ".fill").foregroundStyle(tint)
                            }
                        }
                    }
                }
                LabeledContent("Active icon color") {
                    HStack(spacing: 6) {
                        ForEach(Awake.colors, id: \.hex) { c in
                            pick(selected: color == c.hex, tint: tint) { color = c.hex } label: {
                                if let ns = NSColor(hex: c.hex) { Circle().fill(Color(nsColor: ns)).frame(width: 14, height: 14) }
                                else { Image(systemName: "circle.slash") }
                            }
                            .help(c.name)
                        }
                    }
                }
            }
            Section("Behavior") {
                Toggle("Allow the display to sleep", isOn: $allowDisplaySleep)
                Toggle("Keep Awake when Mac Utils opens", isOn: $onLaunch)
                Toggle("Move pointer slightly while you're idle", isOn: $jiggle)
                    .onChange(of: jiggle) { on in if on { _ = CGRequestPostEventAccess() } }
                if jiggle {
                    Picker("Interval", selection: $interval) {
                        ForEach(Awake.intervals, id: \.secs) { Text($0.label).tag($0.secs) }
                    }
                }
            }
            Section {
                Toggle("Keep going with the lid closed", isOn: $lid)
                    .disabled(installing)
                    .onChange(of: lid) { on in
                        guard on else { return }
                        installing = true
                        DispatchQueue.global().async {
                            let ok = KeepAwake.installLidHelper()
                            DispatchQueue.main.async {
                                installing = false
                                if ok { KeepAwake.shared.apply() } else { lid = false }
                            }
                        }
                    }
            } footer: {
                Text(installing ? "Waiting for your password…"
                     : "Applies while Keep Awake is on. Asks for your password once.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Keep Awake")
    }

    func pick<L: View>(selected: Bool, tint: Color, _ act: @escaping () -> Void, @ViewBuilder label: () -> L) -> some View {
        Button(action: act) {
            label().frame(width: 34, height: 26)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(selected ? 0.12 : 0.05)))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(selected ? tint : .clear, lineWidth: 1.5))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
