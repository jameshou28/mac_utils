import AppKit
import SwiftUI

// Focus menu bar item. macOS has no public API to read or switch Focus, so:
//  - reading: ~/Library/DoNotDisturb/DB/{ModeConfigurations,Assertions}.json (needs Full Disk Access)
//  - switching: one Shortcut per mode ("MenubarAI Focus · <name>", a single Set Focus action) that MenubarAI
//    generates, signs with `shortcuts sign` and hands to Shortcuts to import (one "Add Shortcut" click each, once).

struct FocusMode: Identifiable, Equatable {
    let id: String, name: String, symbol: String
    var shortcut: String { "MenubarAI Focus · " + name }
}
let focusOffShortcut = "MenubarAI Focus · Off"

/// ModeConfigurations.json → modes, Do Not Disturb first, then by name.
func parseFocusModes(_ data: Data) -> [FocusMode] {
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let cfgs = ((root["data"] as? [[String: Any]])?.first?["modeConfigurations"]) as? [String: Any] else { return [] }
    let modes = cfgs.values.compactMap { v -> FocusMode? in
        guard let m = (v as? [String: Any])?["mode"] as? [String: Any], let id = m["modeIdentifier"] as? String,
              let name = m["name"] as? String else { return nil }
        // some mode symbols (e.g. Work's person.lanyardcard.fill) aren't in every SF Symbols version
        let sym = (m["symbolImageName"] as? String).flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) != nil ? $0 : nil }
        return FocusMode(id: id, name: name, symbol: sym ?? (id.contains("work") ? "briefcase.fill" : "moon.fill"))
    }
    return modes.sorted { ($0.id == "com.apple.donotdisturb.mode.default" ? 0 : 1, $0.name) < ($1.id == "com.apple.donotdisturb.mode.default" ? 0 : 1, $1.name) }
}

/// Assertions.json → the active mode's id (nil = no Focus on).
func parseActiveFocus(_ data: Data) -> String? {
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let recs = (root["data"] as? [[String: Any]])?.first?["storeAssertionRecords"] as? [[String: Any]] else { return nil }
    return recs.compactMap { ($0["assertionDetails"] as? [String: Any])?["assertionDetailsModeIdentifier"] as? String }.last
}

/// The unsigned shortcut (a binary plist): one Set Focus action. `mode` nil = turn Focus off.
func focusShortcut(_ mode: FocusMode?) -> Data {
    var params: [String: Any] = ["Enabled": mode == nil ? 0 : 1]
    if let mode { params["FocusModes"] = ["Identifier": mode.id, "DisplayString": mode.name] }
    let wf: [String: Any] = [
        "WFWorkflowMinimumClientVersion": 900, "WFWorkflowClientVersion": "2302.0.4",
        "WFWorkflowIcon": ["WFWorkflowIconStartColor": 4_282_601_983, "WFWorkflowIconGlyphNumber": 59511],
        "WFWorkflowTypes": [String](), "WFWorkflowInputContentItemClasses": [String](), "WFWorkflowImportQuestions": [String](),
        "WFWorkflowActions": [["WFWorkflowActionIdentifier": "is.workflow.actions.dnd.set", "WFWorkflowActionParameters": params]],
    ]
    return (try? PropertyListSerialization.data(fromPropertyList: wf, format: .binary, options: 0)) ?? Data()
}

final class Focus: ObservableObject {
    static let shared = Focus()
    @Published private(set) var modes: [FocusMode] = []
    @Published private(set) var active: String?
    @Published private(set) var readable = true
    @Published private(set) var installed: Set<String> = []  // shortcut names that exist
    @Published private(set) var setting: String?
    @Published var status: String?
    private var timer: Timer?
    private lazy var menu = ViewMenu(page: .focus) { AnyView(FocusMenu(focus: .shared)) }
    private let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/DoNotDisturb/DB")

    var activeMode: FocusMode? { modes.first { $0.id == active } }

    func registerMenuBar() {
        MenuBar.shared.register(.focus) { [weak self] it in
            guard let self else { return }
            it.menu = self.menu.menu
            self.menu.onOpen = { self.refresh(); self.loadShortcuts() }
            self.start()
        }
    }

    func start() {
        guard timer == nil else { return refresh() }
        let t = Timer(timeInterval: 5, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        refresh()
        loadShortcuts()
    }

    func refresh() {
        let cfg = try? Data(contentsOf: dir.appendingPathComponent("ModeConfigurations.json"))
        readable = cfg != nil
        if let cfg { let m = parseFocusModes(cfg); if m != modes { modes = m } }
        let a = (try? Data(contentsOf: dir.appendingPathComponent("Assertions.json"))).flatMap(parseActiveFocus)
        if a != active { active = a }
        updateIcon()
    }

    func loadShortcuts() {
        DispatchQueue.global().async {
            let names = Set(output("/usr/bin/shortcuts", ["list"]).split(separator: "\n").map(String.init))
            DispatchQueue.main.async { self.installed = names }
        }
    }

    /// Runs the mode's shortcut (or the Off one). Missing shortcut → offer to create it.
    func set(_ mode: FocusMode?) {
        let name = mode?.shortcut ?? focusOffShortcut
        guard installed.contains(name) else { return create([mode]) }
        setting = mode?.id ?? "off"
        DispatchQueue.global().async {
            let ok = runQuiet("/usr/bin/shortcuts", ["run", name])
            DispatchQueue.main.async {
                self.setting = nil
                self.status = ok ? nil : "Couldn't run “\(name)”."
                self.refresh()
            }
        }
    }

    /// Writes, signs and opens the shortcuts for these modes (nil = Off). Shortcuts asks "Add Shortcut" for each.
    func create(_ list: [FocusMode?]) {
        status = "Signing \(list.count) shortcut\(list.count == 1 ? "" : "s")… (about 25 s each)"
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("menubarai-focus")
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        DispatchQueue.global().async {
            var failed: [String] = []
            for m in list {
                let name = m?.shortcut ?? focusOffShortcut
                let raw = tmp.appendingPathComponent("raw.shortcut"), signed = tmp.appendingPathComponent(name + ".shortcut")
                try? focusShortcut(m).write(to: raw)
                try? FileManager.default.removeItem(at: signed)
                if runQuiet("/usr/bin/shortcuts", ["sign", "--mode", "anyone", "--input", raw.path, "--output", signed.path]) {
                    DispatchQueue.main.async { NSWorkspace.shared.open(signed) }
                } else { failed.append(name) }
            }
            DispatchQueue.main.async {
                self.status = failed.isEmpty ? "Click “Add Shortcut” in Shortcuts for each one." : "Couldn't sign: \(failed.joined(separator: ", "))"
                DispatchQueue.main.asyncAfter(deadline: .now() + 15) { self.loadShortcuts() }
            }
        }
    }

    var missing: [FocusMode?] {
        (modes.map { Optional($0) } + [nil]).filter { !installed.contains($0?.shortcut ?? focusOffShortcut) }
    }

    private func updateIcon() {
        guard let btn = MenuBar.shared[.focus]?.button else { return }
        let m = activeMode
        btn.image = NSImage(systemSymbolName: m?.symbol ?? "moon", accessibilityDescription: "Focus")
        btn.toolTip = m.map { "\($0.name) is on" } ?? "No Focus on"
    }
}

// MARK: - Views

struct FocusMenu: View {
    @ObservedObject var focus: Focus

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Focus").font(.system(size: 13, weight: .bold))
            if !focus.readable {
                Text("MenubarAI needs Full Disk Access to see your Focus modes.").font(.system(size: 11)).foregroundStyle(.secondary)
                Button("Open Full Disk Access…") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
                }.controlSize(.small)
            }
            ForEach(focus.modes) { m in row(m) }
            if !focus.missing.isEmpty, focus.readable {
                Button("Set up switching (\(focus.missing.count) shortcut\(focus.missing.count == 1 ? "" : "s"))…") { focus.create(focus.missing) }
                    .controlSize(.small)
            }
            if let s = focus.status { Text(s).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
        }
        .padding(.horizontal, 14).padding(.vertical, 6)
        .frame(width: menuWidth, alignment: .leading)
    }

    func row(_ m: FocusMode) -> some View {
        let on = focus.active == m.id
        return Button { focus.set(on ? nil : m) } label: {
            HStack(spacing: 8) {
                Image(systemName: m.symbol).font(.system(size: 12))
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(on ? Color.indigo : Color.primary.opacity(0.1)))
                    .foregroundStyle(on ? .white : .primary)
                Text(m.name).font(.system(size: 12))
                Spacer()
                if focus.setting == m.id || (on && focus.setting == "off") { ProgressView().controlSize(.mini) }
                else if on { Text("On").font(.system(size: 11)).foregroundStyle(.secondary) }
            }
            .padding(.vertical, 2).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(focus.setting != nil)
    }
}

struct FocusPage: View {
    @ObservedObject var focus = Focus.shared
    var body: some View {
        Form {
            Section { FocusMenu(focus: focus).frame(maxWidth: .infinity, alignment: .leading) }
            Section {
                BarToggle(item: .focus)
                Button("Recreate all Focus shortcuts…") { focus.create(focus.modes.map { Optional($0) } + [nil]) }
            } header: { Text("Menu bar") } footer: {
                Text("macOS doesn't let apps switch Focus directly, so MenubarAI makes one Shortcut per mode (“MenubarAI Focus · Work” etc.) and runs it. Shortcuts asks you to confirm each one once. Seeing which Focus is on needs Full Disk Access.")
            }
        }
        .formStyle(.grouped)
        .onAppear { focus.start(); focus.loadShortcuts() }
    }
}
