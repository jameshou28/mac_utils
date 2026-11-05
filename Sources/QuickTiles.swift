import AppKit
import SwiftUI

/// Something the radial quick panel can do. Stored as JSON in `quick.tiles`.
enum QuickTile: Codable, Hashable, Identifiable {
    enum Builtin: String, Codable, CaseIterable {
        case notepad, clipboard, mixer, wifi, keepAwake, playPause, next, previous, settings, lock, screenshot, missionControl, textGrab
        var title: String {
            switch self {
            case .notepad: return "Notepad"
            case .clipboard: return "Clipboard"
            case .mixer: return "Volume Mixer"
            case .wifi: return "Wi-Fi"
            case .keepAwake: return "Keep Awake"
            case .playPause: return "Play / Pause"
            case .next: return "Next Track"
            case .previous: return "Previous Track"
            case .settings: return "Settings"
            case .lock: return "Lock Screen"
            case .screenshot: return "Screenshot"
            case .missionControl: return "Mission Control"
            case .textGrab: return "Text Grab"
            }
        }
        var icon: String {
            switch self {
            case .notepad: return "note.text"
            case .clipboard: return "doc.on.clipboard"
            case .mixer: return "slider.vertical.3"
            case .wifi: return "wifi"
            case .keepAwake: return "cup.and.saucer.fill"
            case .playPause: return "playpause.fill"
            case .next: return "forward.fill"
            case .previous: return "backward.fill"
            case .settings: return "gearshape.fill"
            case .lock: return "lock.fill"
            case .screenshot: return "camera.viewfinder"
            case .missionControl: return "rectangle.3.group"
            case .textGrab: return "text.viewfinder"
            }
        }
    }
    case builtin(Builtin)
    case app(path: String)
    case url(String)

    var id: String {
        switch self {
        case .builtin(let b): return "b:" + b.rawValue
        case .app(let p): return "a:" + p
        case .url(let u): return "u:" + u
        }
    }
    var title: String {
        switch self {
        case .builtin(let b): return b.title
        case .app(let p): return FileManager.default.displayName(atPath: p).replacingOccurrences(of: ".app", with: "")
        case .url(let u): return URL(string: u)?.host() ?? u
        }
    }

    static let defaults: [QuickTile] = [.builtin(.notepad), .builtin(.clipboard), .builtin(.mixer), .builtin(.wifi),
                                        .builtin(.keepAwake), .builtin(.playPause), .builtin(.screenshot), .builtin(.settings)]
    static var saved: [QuickTile] {
        get {
            guard let d = Prefs.d.data(forKey: "quick.tiles"), let t = try? JSONDecoder().decode([QuickTile].self, from: d) else { return defaults }
            return t
        }
        set { Prefs.d.set(try? JSONEncoder().encode(newValue), forKey: "quick.tiles") }
    }
}

/// Toggle that adds/removes one tile from the quick panel (used on other features' settings pages).
struct TileToggle: View {
    let title: String, tile: QuickTile
    @State private var on = false
    var body: some View {
        Toggle(title, isOn: Binding(get: { on }, set: { v in
            var t = QuickTile.saved.filter { $0 != tile }
            if v { t.append(tile) }
            QuickTile.saved = t
            on = v
        }))
        .onAppear { on = QuickTile.saved.contains(tile) }
    }
}
