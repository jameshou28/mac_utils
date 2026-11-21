import AppKit
import SwiftUI

// "Dock Weather": a tiny app whose only job is its Dock icon. Mac Utils is a menu bar app (LSUIElement), so it
// can't draw in the Dock itself; it writes ~/Library/Application Support/Mac Utils/dock-weather.json and this redraws from it.
// ponytail: one tile; for more (CPU, battery…) bundle this same binary again under another id and pick the file by bundle id.

struct Tile: Decodable { let symbol: String, text: String, sub: String? }

let file = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/Mac Utils/dock-weather.json")

struct TileView: View {
    let tile: Tile?
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .fill(LinearGradient(colors: [Color(red: 0.25, green: 0.55, blue: 0.95), Color(red: 0.1, green: 0.3, blue: 0.75)],
                                     startPoint: .top, endPoint: .bottom))
                .padding(10)
            VStack(spacing: 2) {
                Image(systemName: tile?.symbol ?? "cloud").symbolRenderingMode(.multicolor).font(.system(size: 34))
                Text(tile?.text ?? "--").font(.system(size: 30, weight: .bold, design: .rounded))
                if let s = tile?.sub { Text(s).font(.system(size: 13, weight: .medium)).lineLimit(1) }
            }
            .foregroundStyle(.white).padding(16)
        }
        .frame(width: 128, height: 128)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var last: Data?
    func applicationDidFinishLaunching(_ n: Notification) {
        redraw()
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.redraw() }
        DistributedNotificationCenter.default().addObserver(forName: .init("com.jameshou.macutils.dock"), object: nil, queue: .main) { [weak self] _ in self?.redraw() }
    }
    func redraw() {
        let d = try? Data(contentsOf: file)
        guard d != last || last == nil else { return }
        last = d
        let tile = d.flatMap { try? JSONDecoder().decode(Tile.self, from: $0) }
        let v = NSHostingView(rootView: TileView(tile: tile))
        v.frame = NSRect(x: 0, y: 0, width: 128, height: 128)
        NSApp.dockTile.contentView = v
        NSApp.dockTile.display()
    }
    // click the Dock icon → the Weather app
    func applicationShouldHandleReopen(_ s: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.weather") { NSWorkspace.shared.openApplication(at: u, configuration: .init()) }
        return false
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
