import SwiftUI

/// Modules the open island can show, in the user's order (`island.modules`, comma-separated).
enum IslandModule: String, CaseIterable, Identifiable {
    case nowPlaying, calendar, claude, keepAwake, weather, mixer, battery, shelf
    var id: String { rawValue }
    var title: String {
        switch self {
        case .nowPlaying: return "Now Playing"
        case .calendar: return "Calendar"
        case .claude: return "Agents"
        case .keepAwake: return "Keep Awake"
        case .weather: return "Weather"
        case .mixer: return "Volume"
        case .battery: return "Battery"
        case .shelf: return "Shelf"
        }
    }
    var icon: String {
        switch self {
        case .nowPlaying: return "music.note"
        case .calendar: return "calendar"
        case .claude: return "terminal"
        case .keepAwake: return "cup.and.saucer"
        case .weather: return "cloud.sun"
        case .mixer: return "speaker.wave.2"
        case .battery: return "battery.75percent"
        case .shelf: return "tray"
        }
    }
    /// Small or full, per module (`island.size.<module>`).
    var small: Bool {
        get { Prefs.d.string(forKey: "island.size." + rawValue) == "small" }
        nonmutating set { Prefs.d.set(newValue ? "small" : "full", forKey: "island.size." + rawValue) }
    }
    /// Agents only: the Workspace size (sessions and a built-in terminal; taller, takes the keyboard).
    var workspace: Bool { self == .claude && Prefs.d.string(forKey: "island.size.claude") == "workspace" }
    /// Width it takes in the open island right now (height is fixed).
    var width: CGFloat { workspace ? 560 : small ? smallWidth : fullWidth }
    var smallWidth: CGFloat {
        switch self {
        case .nowPlaying: return 200
        case .calendar: return 150
        case .claude: return 140
        case .keepAwake: return 120
        case .mixer: return 140
        case .weather, .battery: return 90
        case .shelf: return 110
        }
    }
    var fullWidth: CGFloat {
        switch self {
        case .nowPlaying: return 330
        case .calendar: return 215
        case .claude: return 220
        case .keepAwake, .mixer: return 200
        case .weather, .battery: return 130
        case .shelf: return 180
        }
    }

    static let defaults: [IslandModule] = [.nowPlaying, .calendar, .claude]
    /// The user's modules minus those whose feature is off.
    static var shown: [IslandModule] { enabled.filter { Feature.shows(Feature.of($0)) } }
    static func visible(_ modules: [IslandModule], musicPlaying: Bool) -> [IslandModule] {
        modules.filter { $0 != .nowPlaying || musicPlaying }
    }
    static var enabled: [IslandModule] {
        get {
            guard let s = Prefs.d.string(forKey: "island.modules") else { return defaults }
            return s.split(separator: ",").compactMap { IslandModule(rawValue: String($0)) }
        }
        set { Prefs.d.set(newValue.map(\.rawValue).joined(separator: ","), forKey: "island.modules") }
    }
}

/// Toggle that adds/removes one module from the island (used on other features' settings pages).
struct ModuleToggle: View {
    let title: String, key: String
    @AppStorage("island.modules") private var raw = IslandModule.defaults.map(\.rawValue).joined(separator: ",")
    var body: some View {
        Toggle(title, isOn: Binding(
            get: { raw.split(separator: ",").contains(Substring(key)) },
            set: { on in
                var l = raw.split(separator: ",").map(String.init).filter { $0 != key && !$0.isEmpty }
                if on { l.append(key) }
                raw = l.joined(separator: ",")
            }))
    }
}
