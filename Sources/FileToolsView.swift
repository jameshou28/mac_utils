import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct FileToolsView: View {
    @ObservedObject var model = FileTools.shared
    @State private var targeted = false
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("File Tools").font(.title3.weight(.semibold))
                Spacer()
                Button("Choose files") { model.choose() }.disabled(model.busy)
                if !model.files.isEmpty { Button("Clear") { model.files = []; model.error = nil; model.message = ""; model.output = nil }.disabled(model.busy) }
            }
            if let error = model.error { Label(error, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.red).textSelection(.enabled) }
            Group {
                if model.files.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "doc.on.doc").font(.system(size: 24)).foregroundStyle(.secondary)
                        Text("Drop images or PDFs here").font(.headline)
                        Text("Or hold Shift while dragging anywhere.").font(.callout).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, minHeight: 120)
                } else {
                    List {
                        ForEach(model.files, id: \.self) { url in
                            HStack {
                                Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle).help(url.path)
                                Spacer()
                                Button { model.files.removeAll { $0 == url } } label: { Image(systemName: "xmark.circle") }
                                    .buttonStyle(.plain).disabled(model.busy).help("Remove \(url.lastPathComponent) from this export")
                                    .accessibilityLabel("Remove \(url.lastPathComponent) from export")
                            }
                        }
                        .onMove { from, to in if !model.busy { model.files.move(fromOffsets: from, toOffset: to) } }
                    }.frame(minHeight: 96, maxHeight: 160)
                }
            }
            .background(targeted ? accent.opacity(0.12) : Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(targeted ? accent : .secondary.opacity(0.3)))
            HStack {
                Picker("Format", selection: $model.format) {
                    ForEach(model.formats) { Text($0.rawValue).tag($0) }
                }
                Picker("Max size", selection: $model.maxEdge) {
                    Text("Original size").tag(0)
                    ForEach([1024, 1920, 2560, 4096, 8192], id: \.self) { Text("\($0) px").tag($0) }
                }
            }.disabled(model.busy)
            if model.format == .jpeg || model.format == .heic {
                HStack {
                    Text("Image quality")
                    Slider(value: $model.quality, in: 0.1...1).accessibilityLabel("Image quality")
                    Text("\(Int(model.quality * 100))%").monospacedDigit().frame(width: 44, alignment: .trailing)
                }.disabled(model.busy)
            }
            if model.files.contains(where: FileConverter.isPDF), model.format.type != nil {
                Picker("PDF resolution", selection: $model.dpi) {
                    ForEach([72, 150, 300], id: \.self) { Text("\($0) DPI").tag($0) }
                }.disabled(model.busy)
            }
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Export folder").font(.caption).foregroundStyle(.secondary)
                    Text(model.destination?.path ?? "Not set").font(.callout).lineLimit(1).truncationMode(.middle)
                        .help(model.destination?.path ?? "Originals are never changed.")
                }
                Spacer()
                Button("Choose…") { model.chooseDestination() }.disabled(model.busy)
            }
            if !model.files.isEmpty {
                HStack {
                    Button("Copy paths") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(model.files.map(\.path).joined(separator: "\n"), forType: .string)
                        model.message = "Copied."
                    }
                    Button("Add to shelf") {
                        for url in model.files where !IslandState.shared.shelf.contains(url) { IslandState.shared.shelf.append(url) }
                        model.message = "Added to the shelf."
                    }
                    Spacer()
                    Button(model.busy ? "Exporting…" : model.format == .pdf ? "Create PDF" : "Convert files") { model.run() }
                        .buttonStyle(.borderedProminent).disabled(model.busy).keyboardShortcut(.return, modifiers: .command)
                }
            }
            if model.busy { ProgressView().progressViewStyle(.linear).accessibilityLabel("Export in progress") }
            if !model.message.isEmpty { Text(model.message).font(.callout).textSelection(.enabled) }
            if let output = model.output { Button("Show in Finder") { NSWorkspace.shared.open(output) } }
            DisclosureGroup("Export details") {
                Text("Originals stay unchanged. Images use the first frame and omit metadata. JPEG fills transparency with white. PDFs follow the file order above.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.font(.caption)
            Spacer(minLength: 0)
        }
        .padding(16)
        .contentShape(Rectangle())
        .onDrop(of: [.fileURL], isTargeted: $targeted) { model.receive($0) }  // the whole view takes drops, not just the list
        .onChange(of: model.files) { _, _ in
            if !model.formats.contains(model.format) { model.format = .png }
        }
    }
}

/// Drag + Shift opens only after the drag pasteboard changes for the current mouse gesture.
final class FileDropWheel {
    static let shared = FileDropWheel()
    private var monitors: [Any] = []
    private var boardChange = 0
    private var latched = false
    private var panel: NSPanel?
    func start() {
        guard monitors.isEmpty else { return }
        let events: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
        if let monitor = NSEvent.addGlobalMonitorForEvents(matching: events, handler: { [weak self] in self?.handle($0) }) { monitors.append(monitor) }
        if let monitor = NSEvent.addLocalMonitorForEvents(matching: events, handler: { [weak self] event in self?.handle(event); return event }) { monitors.append(monitor) }
    }
    func stop() { hide(); monitors.forEach(NSEvent.removeMonitor); monitors = [] }
    func hide() { panel?.orderOut(nil); panel = nil }
    /// A drag that started after the last mouse-down is carrying image/PDF files (the island opens Files for it).
    func dragHasFiles() -> Bool {
        let board = NSPasteboard(name: .drag), change = board.changeCount
        guard change != boardChange else { return false }
        if change == checked.change { return checked.files }  // drag events repeat many times a second: read each drag once
        let files = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        checked = (change, !files.isEmpty && (try? FileConverter.validate(files)) != nil)
        return checked.files
    }
    private var checked = (change: -1, files: false)
    private func handle(_ event: NSEvent) {
        let board = NSPasteboard(name: .drag)
        if event.type == .leftMouseDown { boardChange = board.changeCount; latched = false; return }
        if event.type == .leftMouseUp {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { self.hide() }
            return
        }
        guard Feature.fileTools.on, !FileTools.shared.busy, !latched, event.modifierFlags.contains(.shift),
              board.changeCount != boardChange,
              let files = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
              !files.isEmpty, (try? FileConverter.validate(files)) != nil else { return }
        latched = true
        let point = NSEvent.mouseLocation
        let frame = NSScreen.screens.first(where: { $0.frame.contains(point) })?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero
        let origin = NSPoint(x: min(max(frame.minX, point.x - 130), frame.maxX - 260), y: min(max(frame.minY, point.y - 130), frame.maxY - 260))
        let panel = NSPanel(contentRect: NSRect(origin: origin, size: NSSize(width: 260, height: 260)), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = true
        panel.level = .popUpMenu
        panel.contentView = NSHostingView(rootView: FileDropTargets(formats: FileExport.available.filter { $0 != .text || files.allSatisfy(FileConverter.isPDF) }, count: files.count))
        panel.orderFrontRegardless()
        self.panel = panel
    }
}

private struct FileDropTargets: View {
    let formats: [FileExport]
    let count: Int
    var body: some View {
        let points = ringPositions(formats.count, radius: 86)
        ZStack {
            RoundedRectangle(cornerRadius: 18).fill(Color(nsColor: .windowBackgroundColor))
            VStack(spacing: 4) { Text("Drop to convert").font(.callout.weight(.semibold)); Text("\(count) file\(count == 1 ? "" : "s")").font(.caption).foregroundStyle(.secondary) }
            ForEach(Array(formats.enumerated()), id: \.element.id) { index, format in
                FileFormatTarget(format: format).frame(width: 72, height: 44).position(x: 130 + points[index].x, y: 130 + points[index].y)
            }
        }.frame(width: 260, height: 260)
    }
}

private struct FileFormatTarget: View {
    var format: FileExport
    @State private var targeted = false
    var body: some View {
        Button(format.rawValue) { FileTools.shared.format = format; FileDropWheel.shared.hide(); Island.shared.openFiles() }
            .buttonStyle(.bordered).tint(targeted ? accent : .secondary)
            .accessibilityLabel("Drop files to convert to \(format.rawValue)")
            .onDrop(of: [.fileURL], isTargeted: $targeted) { providers in
                let accepted = FileTools.shared.receive(providers, convertTo: format)
                FileDropWheel.shared.hide(); Island.shared.openFiles()
                return accepted
            }
    }
}
