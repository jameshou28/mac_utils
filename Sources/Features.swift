import AppKit
import SwiftUI

/// Every top-level Mac Utils feature, each with an on/off switch (Settings › Features).
/// Off hides it everywhere (Settings pages, menu bar item, island module, Quick Panel tile, desktop widget) and stops
/// its own work, but leaves its settings alone, so turning it back on restores everything as it was.
/// Features that already had a switch keep their key.
enum Feature: String, CaseIterable, Identifiable {
    case claude, fileTools, keepAwake, notepad, clipboard, textGrab, dictation, island, quickPanel, mixer, wifi, bluetooth, battery, stats, widgets
    var id: String { rawValue }

    var title: String {
        switch self {
        case .claude: return "Agents"
        case .fileTools: return "File Tools"
        case .keepAwake: return "Keep Awake"
        case .notepad: return "Notepad"
        case .clipboard: return "Clipboard"
        case .textGrab: return "OCR"
        case .dictation: return "Dictation"
        case .island: return "Island"
        case .quickPanel: return "Quick Panel"
        case .mixer: return "Volume Mixer"
        case .wifi: return "Wi-Fi"
        case .bluetooth: return "Bluetooth"
        case .battery: return "Battery"
        case .stats: return "System Stats"
        case .widgets: return "Desktop Widgets"
        }
    }
    var detail: String {
        switch self {
        case .claude: return "Sessions, permissions and usage"
        case .fileTools: return "Convert images and PDFs, shrink videos"
        case .keepAwake: return "Stop the Mac from sleeping"
        case .notepad: return "Markdown notes from a shortcut"
        case .clipboard: return "Clipboard history"
        case .textGrab: return "Copy text from anywhere on screen"
        case .dictation: return "Hold Fn to type by voice"
        case .island: return "Live activities around the notch"
        case .quickPanel: return "Three-finger click ring"
        case .mixer: return "Per-app volume and output"
        case .wifi: return "Networks and Personal Hotspot"
        case .bluetooth: return "Devices and low-battery alerts"
        case .battery: return "Battery menu and Energy Mode"
        case .stats: return "CPU, GPU, memory, disk and network"
        case .widgets: return "Widgets on the desktop"
        }
    }
    var icon: String {
        switch self {
        case .claude: return "terminal"
        case .stats: return "cpu"
        case .widgets: return "square.grid.2x2"
        default: return pages.first!.icon
        }
    }

    var key: String {
        switch self {
        case .island: return "island.enabled"
        case .clipboard: return "clip.enabled"
        case .quickPanel: return "quick.enabled"
        case .textGrab: return "grab.enabled"
        case .dictation: return "dictation.enabled"
        default: return "feature." + rawValue
        }
    }
    var defaultOn: Bool { self != .dictation }  // dictation needs the mic: opt in
    var on: Bool { Prefs.d.object(forKey: key) as? Bool ?? defaultOn }

    var pages: [SettingsPage] {
        switch self {
        case .claude: return [.agents, .dropdown, .menuBar]
        case .fileTools: return [.fileTools]
        case .keepAwake: return [.keepAwake]
        case .notepad: return [.notepad]
        case .clipboard: return [.clipboard]
        case .textGrab: return [.textGrab]
        case .dictation: return [.dictation]
        case .island: return [.island]
        case .quickPanel: return [.quickPanel]
        case .mixer: return [.mixer]
        case .wifi: return [.wifi]
        case .bluetooth: return [.bluetooth]
        case .battery: return [.battery]
        case .stats: return Metric.allCases.map(\.page)
        case .widgets: return [.widgets]
        }
    }

    // What each feature owns elsewhere. nil = not tied to a feature (always shown).
    static func of(_ p: SettingsPage) -> Feature? { allCases.first { $0.pages.contains(p) } }
    static func of(_ b: BarItem) -> Feature? {
        switch b {
        case .claude: return .claude
        case .keepAwake: return .keepAwake
        case .battery: return .battery
        case .sound: return .mixer
        case .cpu, .gpu, .memory, .disk, .network: return .stats
        }
    }
    static func of(_ t: QuickTile) -> Feature? {
        guard case .builtin(let b) = t else { return nil }
        switch b {
        case .notepad: return .notepad
        case .clipboard: return .clipboard
        case .mixer: return .mixer
        case .wifi: return .wifi
        case .keepAwake: return .keepAwake
        case .textGrab: return .textGrab
        default: return nil
        }
    }
    static func of(_ m: IslandModule) -> Feature? {
        switch m {
        case .claude: return .claude
        case .keepAwake: return .keepAwake
        case .mixer: return .mixer
        case .battery: return .battery
        default: return nil
        }
    }
    static func of(_ k: Kind) -> Feature? {
        switch k {
        case .claude: return .claude
        case .stats: return .stats
        case .bluetooth: return .bluetooth
        default: return nil
        }
    }

    /// Shown unless its feature (if any) is off.
    static func shows(_ f: Feature?) -> Bool { f?.on ?? true }

    // MARK: Runtime

    /// Stops/starts the work features own that doesn't already follow its own switch (island, clipboard, quick panel,
    /// text grab and dictation do). Menu bar items, tiles, modules and widgets follow `shows` when they're next drawn.
    static func observe() {
        var last = Dictionary(uniqueKeysWithValues: allCases.map { ($0, $0.on) })
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { _ in
            for f in allCases where f.on != last[f] {
                last[f] = f.on
                f.apply()
            }
        }
        for f in allCases where !f.on { f.apply() }  // launch: features set up above that are off stop again (e.g. Notepad's shortcut)
    }

    private func apply() {
        switch self {
        case .fileTools: if on { FileDropWheel.shared.start() } else { FileDropWheel.shared.stop() }
        case .keepAwake: if !on { KeepAwake.shared.stop() }
        case .notepad: on ? HotKey.notepad.registerSaved() : HotKey.notepad.register(.none)
        case .mixer: if on { Mixer.shared.start(); Mixer.shared.refresh() } else { Mixer.shared.stopAll() }  // listeners stay; refresh no-ops while off
        case .bluetooth: if on, Bluetooth.lowAlert > 0 { Bluetooth.shared.start() } else if !on { Bluetooth.shared.stop() }
        case .claude:
            if !on { TerminalConsole.shared.close() }
            on ? HotKey.agents.registerSaved() : HotKey.agents.register(.none)
            AgentHub.shared.tick()
            desk.layout()
        case .stats, .widgets: desk.layout()
        default: break
        }
    }
}

struct FeaturesPage: View {
    @State private var tick = 0  // redraw when any switch changes elsewhere

    var body: some View {
        Form {
            Section {
                ForEach(Feature.allCases) { f in
                    Toggle(isOn: Binding(get: { _ = tick; return f.on }, set: { Prefs.d.set($0, forKey: f.key) })) {
                        Label {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(f.title)
                                Text(f.detail).font(.caption).foregroundStyle(.secondary)
                            }
                        } icon: { Image(systemName: f.icon).frame(width: 22) }
                    }
                }
            } footer: {
                Text("Off hides a feature and stops it. Its settings are kept.")
            }
        }
        .formStyle(.grouped)
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in tick += 1 }
    }
}
