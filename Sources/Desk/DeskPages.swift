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
                Text("While Settings is open, drag widgets on the desktop to move them. They snap to the grid and push others out of the way. Every widget shows on every monitor, in the same spot. Right-click a widget for its size and options.")
            }
            Section("Clock") {
                Toggle("24-hour time", isOn: $h24)
                Toggle("Show seconds", isOn: $seconds)
            }
            Section {
                TextField("City", text: $city, prompt: Text("Current location"))
                    .onSubmit { Weather.shared.relocate() }
            } header: { Text("Weather") } footer: {
                Text("Leave blank to use your Mac's location. Press Return to apply.")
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
        _hidden = AppStorage(wrappedValue: false, "hidden.\(kind.rawValue)")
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

struct DeskAppearancePage: View {
    @AppStorage("glass") private var glass = "clear"

    var body: some View {
        Form {
            AccentSection()
            Section {
                Picker("Glass", selection: Binding(get: { glass }, set: { glass = $0; desk.layout() })) {
                    Text("Clear").tag("clear")
                    Text("Tinted").tag("regular")
                }
                .pickerStyle(.segmented)
            } header: { Text("Glass") } footer: {
                Text("Clear lets more of the wallpaper through; Tinted is darker and easier to read on busy wallpapers.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Widget appearance")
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
            Text("Used everywhere: widgets, the island, stats graphs, menus, sliders and switches. A stats metric or Keep Awake only differs if you give it its own color on its page.")
        }
    }
}
