import AppKit
import SwiftUI

// Settings › Widgets pages (were the Desklets app's own Settings window).

struct DeskWidgetsPage: View {
    @AppStorage("clock.24h") private var h24 = false
    @AppStorage("clock.seconds") private var seconds = false
    @AppStorage("weather.city") private var city = ""

    var body: some View {
        Form {
            Section {
                ForEach(Kind.allCases, id: \.self) { WidgetRow(kind: $0) }
            } header: { Text("On the desktop") } footer: {
                Text("While Settings is open, drag widgets to move them. Right-click one for size and options.")
            }
            Section("Clock") {
                Toggle("24-hour time", isOn: $h24)
                Toggle("Show seconds", isOn: $seconds)
            }
            Section {
                TextField("City", text: $city, prompt: Text("Current location"))
                    .onSubmit { Weather.shared.relocate() }
                Toggle("Weather in the Dock", isOn: Binding(get: { DockWeather.on }, set: { DockWeather.set($0) }))
            } header: { Text("Weather") } footer: {
                Text("Blank uses your location. Press Return to apply. The Dock tile is a small helper app; right-click it › Options › Keep in Dock to pin it.")
            }
            Section {
                LabeledContent("Folder") {
                    Text(notesDir.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")).lineLimit(1).truncationMode(.middle)
                }
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([notesDir]) }
            } header: { Text("Notes") }
        }
        .formStyle(.grouped)
        .navigationTitle("Widgets")
    }
}

struct WidgetRow: View {
    let kind: Kind
    @AppStorage private var hidden: Bool
    @AppStorage private var size: String

    init(kind: Kind) {
        self.kind = kind
        _hidden = AppStorage(wrappedValue: true, "hidden.\(kind.rawValue)")
        _size = AppStorage(wrappedValue: sizeOf(kind).rawValue, "size.\(kind.rawValue)")
    }

    var body: some View {
        HStack {
            Toggle(kind.title, isOn: Binding(get: { !hidden }, set: { hidden = !$0; desk.layout() }))
            Spacer()
            Picker("", selection: Binding(get: { size }, set: { size = $0; desk.settle(kind) })) {
                ForEach(WSize.allCases, id: \.self) { Text($0.short).tag($0.rawValue) }
            }
            .pickerStyle(.segmented).labelsHidden().frame(width: 200)
            .disabled(hidden)
        }
    }
}



/// The one app-wide accent: widgets, island, stats graphs, menus, sliders and switches, Keep Awake (unless it has its own).
struct AccentSection: View {
    @AppStorage("accent") private var accentHex = accentPresets[0].hex
    var body: some View {
        Section {
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(34), spacing: 10), count: 11), spacing: 10) {
                ForEach(accentPresets, id: \.hex) { p in
                    Circle().fill(Color(nsColor: NSColor(hex: p.hex)!))
                        .frame(width: 26, height: 26)
                        .overlay(Circle().strokeBorder(Color.primary.opacity(accentHex == p.hex ? 0.9 : 0), lineWidth: 2).padding(-4))
                        .help(p.name)
                        .onTapGesture { accentHex = p.hex; desk.layout() }
                }
            }
            .padding(.vertical, 6)
            ColorPicker("Custom color", selection: Binding(get: { accent }, set: { accentHex = NSColor($0).hex; desk.layout() }), supportsOpacity: false)
        } header: { Text("Accent color") } footer: {
            Text("Used across Mac Utils. Stats and Keep Awake can set their own.")
        }
    }
}
