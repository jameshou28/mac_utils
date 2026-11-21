import AppKit
import Combine

/// Settings › Widgets › "Weather in the Dock": runs the bundled "Dock Weather" helper (DockTiles/main.swift) and feeds it
/// the current weather through a JSON file. Mac Utils has no Dock icon of its own (LSUIElement), hence the helper.
enum DockWeather {
    static let key = "dock.weather"
    static var on: Bool { Prefs.d.bool(forKey: key) }
    static let file = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Mac Utils/dock-weather.json")
    static var helper: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/Dock Weather.app") }
    private static var sub: AnyCancellable?

    static func setUp() { if on && Feature.widgets.on { set(true) } }

    static func set(_ enabled: Bool) {
        Prefs.d.set(enabled, forKey: key)
        if enabled {
            Weather.shared.start()
            sub = Weather.shared.$data.combineLatest(Weather.shared.$place).sink { d, place in write(d, place) }
            guard FileManager.default.fileExists(atPath: helper.path) else { NSLog("dock weather: no helper at \(helper.path)"); return }
            let c = NSWorkspace.OpenConfiguration(); c.activates = false
            NSWorkspace.shared.openApplication(at: helper, configuration: c)
        } else {
            sub = nil
            NSRunningApplication.runningApplications(withBundleIdentifier: "com.jameshou.macutils.dock.weather").forEach { $0.terminate() }
        }
    }

    private static func write(_ d: WeatherData?, _ place: String) {
        guard let d else { return }
        let look = weatherLook(d.code, day: d.isDay)
        let json: [String: Any] = ["symbol": look.symbol, "text": "\(Int(d.temp.rounded()))°", "sub": place.isEmpty ? look.text : place]
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONSerialization.data(withJSONObject: json).write(to: file, options: .atomic)
        DistributedNotificationCenter.default().postNotificationName(.init("com.jameshou.macutils.dock"), object: nil, deliverImmediately: true)
    }
}
