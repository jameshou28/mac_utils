import AppKit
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
    static var colorHex: String { d.string(forKey: "awake.color") ?? "#30D158" }
    static var allowDisplaySleep: Bool { d.bool(forKey: "awake.allowDisplaySleep") }
    static var onLaunch: Bool { d.bool(forKey: "awake.onLaunch") }
    static var jiggle: Bool { d.bool(forKey: "awake.jiggle") }
    static var jiggleInterval: Double { d.object(forKey: "awake.jiggleInterval") as? Double ?? 60 }
    static var lid: Bool { d.bool(forKey: "awake.lid") }
}

/// Next time the clock shows `t`'s hour:minute, strictly after `now` (rolls to tomorrow if it's passed).
func nextOccurrence(of t: Date, after now: Date, cal: Calendar = .current) -> Date {
    cal.nextDate(after: now, matching: cal.dateComponents([.hour, .minute], from: t), matchingPolicy: .nextTime) ?? now
}

func timeLeft(_ t: TimeInterval) -> String { t < 60 ? "\(max(0, Int(t)))s" : duration(t) }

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
    var active: Bool { chip != nil }
    var onChange: () -> Void = {}

    private var assertion: IOPMAssertionID = 0
    private var heldDisplay: Bool?  // assertion held: true = display stays on, false = system only, nil = none
    private var lidOn = Prefs.d.bool(forKey: "awake.lidApplied")
    private var tick: Timer?
    private var lastJiggle = Date.distantPast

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
    func start(_ chip: String, until: Date?) { self.chip = chip; endsAt = until; apply() }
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
                                               "MenubarAI Keep Awake" as CFString, &assertion) == kIOReturnSuccess {
                    heldDisplay = want
                }
            }
        }
        if (active && Awake.lid) != lidOn { setLid(!lidOn) }
        if active && tick == nil {
            tick = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.onTick() }
        } else if !active {
            tick?.invalidate()
            tick = nil
        }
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
        guard let endsAt else { return "Awake until you turn it off" }
        return "Awake \(timeLeft(endsAt.timeIntervalSince(now))) more · until \(endsAt.formatted(date: .omitted, time: .shortened))"
    }

    /// One admin prompt: installs /etc/sudoers.d/menubarai-pmset allowing only `pmset -a disablesleep 0|1`.
    static func installLidHelper() -> Bool {
        if runQuiet("/usr/bin/sudo", ["-n", "/usr/bin/pmset", "-a", "disablesleep", "0"]) { return true }
        let user = NSUserName()
        guard user.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil else { return false }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("menubarai-pmset")
        let rule = "\(user) ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1\n"
        guard (try? rule.write(to: tmp, atomically: true, encoding: .utf8)) != nil else { return false }
        let sh = "/usr/sbin/visudo -cf '\(tmp.path)' && /usr/bin/install -m 0440 -o root -g wheel '\(tmp.path)' /etc/sudoers.d/menubarai-pmset"
        let script = "do shell script \"\(sh)\" with prompt \"MenubarAI needs permission to keep your Mac awake with the lid closed.\" with administrator privileges"
        return runQuiet("/usr/bin/osascript", ["-e", script])
            && runQuiet("/usr/bin/sudo", ["-n", "/usr/bin/pmset", "-a", "disablesleep", "0"])
    }
}

// MARK: - Menu bar icon + popover

final class KeepAwakeItem: NSObject {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let popover = NSPopover()

    override init() {
        super.init()
        let host = NSHostingController(rootView: KeepAwakeView(awake: .shared))
        host.sizingOptions = .preferredContentSize
        popover.contentViewController = host
        popover.behavior = .transient
        item.button?.target = self
        item.button?.action = #selector(click)
        KeepAwake.shared.onChange = { [weak self] in self?.updateIcon() }
        if Awake.onLaunch { KeepAwake.shared.start("∞", until: nil) }
        updateIcon()
    }

    @objc func click() {
        guard let b = item.button else { return }
        if popover.isShown { return popover.performClose(nil) }
        NSApp.activate(ignoringOtherApps: true)  // so the time picker gets keystrokes
        popover.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
    }

    func updateIcon() {
        let a = KeepAwake.shared
        var img = NSImage(systemSymbolName: Awake.icon + (a.active ? ".fill" : ""), accessibilityDescription: "Keep Awake")
        if a.active, let c = NSColor(hex: Awake.colorHex) {
            img = img?.withSymbolConfiguration(.init(paletteColors: [c]))
            img?.isTemplate = false
        } else {
            img?.isTemplate = true
        }
        item.button?.image = img
        item.button?.toolTip = a.status()
    }
}

// MARK: - Popover UI

struct KeepAwakeView: View {
    @ObservedObject var awake: KeepAwake
    @AppStorage("awake.icon") private var icon = Awake.icons[0]
    @AppStorage("awake.color") private var color = "#30D158"
    @AppStorage("awake.allowDisplaySleep") private var allowDisplaySleep = false
    @AppStorage("awake.onLaunch") private var onLaunch = false
    @AppStorage("awake.jiggle") private var jiggle = false
    @AppStorage("awake.jiggleInterval") private var interval = 60.0
    @AppStorage("awake.lid") private var lid = false
    @AppStorage("awake.optionsOpen") private var optionsOpen = false
    @State private var pickingUntil = false
    @State private var until = Date().addingTimeInterval(3600)
    @State private var installing = false

    var tint: Color { Color(nsColor: NSColor(hex: color) ?? .controlAccentColor) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("KEEP AWAKE").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary).padding(.leading, 4)
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        Text(awake.status(now: ctx.date)).font(.system(size: 13)).monospacedDigit()
                    }
                    Spacer()
                    Toggle("", isOn: Binding(get: { awake.active }, set: { $0 ? awake.start("∞", until: nil) : awake.stop() }))
                        .toggleStyle(.switch).labelsHidden().tint(tint)
                }
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
                    ForEach(Awake.chips, id: \.label) { c in
                        chip(Text(c.label), on: awake.chip == c.label) { awake.toggle(c.label, for: c.secs) }
                    }
                    chip(Text("\(Image(systemName: "clock")) Until…"), on: awake.chip == "Until" || pickingUntil) {
                        if awake.chip == "Until" { awake.stop() } else { pickingUntil.toggle() }
                    }
                }
                if pickingUntil {
                    HStack {
                        Text("Until")
                        DatePicker("", selection: $until, displayedComponents: .hourAndMinute).labelsHidden()
                        Spacer()
                        Button("Start") {
                            awake.start("Until", until: nextOccurrence(of: until, after: Date()))
                            pickingUntil = false
                        }
                        .keyboardShortcut(.defaultAction)
                    }
                }
                Text("Click a chip to start. Click it again to stop.").font(.caption).foregroundStyle(.secondary)
                DisclosureGroup("Options", isExpanded: $optionsOpen) { options.padding(.top, 8) }
                    .font(.system(size: 13, weight: .semibold))
                Divider()
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Keep going with the lid closed")
                        Text(installing ? "Waiting for your password…" : "Applied whenever Keep Awake is on")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("", isOn: $lid).toggleStyle(.switch).labelsHidden().tint(tint).disabled(installing)
                        .onChange(of: lid) { on in
                            guard on else { return }
                            installing = true
                            DispatchQueue.global().async {
                                let ok = KeepAwake.installLidHelper()
                                DispatchQueue.main.async {
                                    installing = false
                                    if ok { awake.apply() } else { lid = false }
                                }
                            }
                        }
                }
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.05)))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.1)))
        }
        .font(.system(size: 13))
        .padding(12)
        .frame(width: 340)
    }

    func chip(_ label: Text, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            label.font(.system(size: 13, weight: .semibold)).lineLimit(1)
                .frame(maxWidth: .infinity, minHeight: 26)
                .background(Capsule().fill(on ? tint.opacity(0.85) : Color.primary.opacity(0.08)))
                .foregroundStyle(on ? Color.white : Color.primary)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    var options: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 8) {
                HStack { Text("Active icon"); Spacer() }
                HStack(spacing: 6) {
                    ForEach(Awake.icons, id: \.self) { name in
                        Button { icon = name } label: {
                            Image(systemName: name + ".fill").foregroundStyle(tint)
                                .frame(maxWidth: .infinity, minHeight: 28)
                                .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(icon == name ? 0.12 : 0.05)))
                                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(icon == name ? tint : .clear, lineWidth: 1.5))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                HStack {
                    Text("Active icon color")
                    Spacer()
                    Text(Awake.colors.first { $0.hex == color }?.name ?? "").foregroundStyle(.secondary)
                }
                HStack(spacing: 6) {
                    ForEach(Awake.colors, id: \.hex) { c in
                        Button { color = c.hex } label: {
                            Group {
                                if let ns = NSColor(hex: c.hex) { Circle().fill(Color(nsColor: ns)).frame(width: 16, height: 16) }
                                else { Image(systemName: "circle.slash").font(.system(size: 15)) }
                            }
                            .frame(maxWidth: .infinity, minHeight: 26)
                            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(color == c.hex ? tint : .clear, lineWidth: 1.5))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(c.name)
                    }
                }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.05)))
            .font(.system(size: 13, weight: .regular))

            row("Allow the display to sleep", "display", $allowDisplaySleep)
            row("Keep Awake when MenubarAI opens", "play.circle", $onLaunch)
            row("Move pointer slightly", "cursorarrow.motionlines", $jiggle)
                .onChange(of: jiggle) { on in if on { _ = CGRequestPostEventAccess() } }
            if jiggle {
                HStack {
                    Text("Interval").foregroundStyle(.secondary).padding(.leading, 28)
                    Spacer()
                    Picker("", selection: $interval) {
                        ForEach(Awake.intervals, id: \.secs) { Text($0.label).tag($0.secs) }
                    }
                    .labelsHidden().fixedSize()
                }
            }
        }
        .font(.system(size: 13, weight: .regular))
    }

    func row(_ title: String, _ symbol: String, _ on: Binding<Bool>) -> some View {
        HStack {
            Image(systemName: symbol).frame(width: 20).foregroundStyle(.secondary)
            Text(title)
            Spacer()
            Toggle("", isOn: on).toggleStyle(.switch).labelsHidden().tint(tint)
        }
    }
}
