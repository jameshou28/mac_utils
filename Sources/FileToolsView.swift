import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct FileToolsView: View {
    @ObservedObject var model = FileTools.shared
    var inset: CGFloat = 16  // 0 in the notch, which has its own padding
    @State private var targeted = false
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("File Tools").font(.title3.weight(.semibold))
                Spacer()
                if !model.files.isEmpty { Button("Clear") { model.files = []; model.error = nil; model.message = ""; model.output = [] }.disabled(model.busy) }
            }
            if let error = model.error { Label(error, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.red).textSelection(.enabled) }
            Group {
                if model.files.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "doc.on.doc").font(.system(size: 24)).foregroundStyle(.secondary)
                        Text("Drop files here to keep them").font(.headline)
                        Text("Drag them out when you need them.").font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }.frame(maxWidth: .infinity, minHeight: 120)
                } else {
                    List {
                        ForEach(model.files, id: \.self) { url in
                            HStack(spacing: 8) {
                                Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().frame(width: 18, height: 18)
                                Text(url.lastPathComponent).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle).help(url.path)
                                Spacer()
                                if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                                    Text(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                                }
                                Button { model.files.removeAll { $0 == url } } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                                    .buttonStyle(.plain).disabled(model.busy).help("Remove \(url.lastPathComponent) from the shelf")
                                    .accessibilityLabel("Remove \(url.lastPathComponent) from the shelf")
                            }
                            .itemProvider { NSItemProvider(contentsOf: url) }  // drag out to Finder/apps; List keeps onMove for reordering
                            .contextMenu {
                                Button("Open") { NSWorkspace.shared.open(url) }
                                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                            }
                        }
                        .onMove { from, to in if !model.busy { model.files.move(fromOffsets: from, toOffset: to) } }
                    }.frame(height: min(160, CGFloat(model.files.count) * 28 + 16))  // fixed so the notch can size to it
                }
            }
            .background(targeted ? accent.opacity(0.12) : Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(targeted ? accent : .secondary.opacity(0.3)))
            HStack(alignment: .top, spacing: 16) {
                field("Format") {
                    Picker("Format", selection: $model.format) {
                        ForEach(model.formats) { Text($0.rawValue).tag($0) }
                    }.labelsHidden().fixedSize()
                }
                field("Max size") {
                    Picker("Max size", selection: $model.maxEdge) {
                        Text("Original size").tag(0)
                        ForEach([1024, 1920, 2560, 4096, 8192], id: \.self) { Text("\($0) px").tag($0) }
                    }.labelsHidden().fixedSize()
                }
                if model.files.contains(where: FileConverter.isPDF), model.format.type != nil {
                    field("PDF resolution") {
                        Picker("PDF resolution", selection: $model.dpi) {
                            ForEach([72, 150, 300], id: \.self) { Text("\($0) DPI").tag($0) }
                        }.labelsHidden().fixedSize()
                    }
                }
            }.disabled(model.busy)
            if model.format == .jpeg || model.format == .heic {
                field("Image quality") {
                    HStack {
                        Slider(value: $model.quality, in: 0.1...1).accessibilityLabel("Image quality")
                        Text("\(Int(model.quality * 100))%").font(.callout).monospacedDigit().frame(width: 44, alignment: .trailing)
                    }
                }.disabled(model.busy)
            }
            HStack {
                field("Export to") {
                    Label((model.destination?.path).map { ($0 as NSString).abbreviatingWithTildeInPath } ?? "Not set", systemImage: "folder")
                        .font(.callout).lineLimit(1).truncationMode(.middle)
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
                    Spacer()
                    Button(model.busy ? "Exporting…" : model.format == .pdf ? "Create PDF" : "Convert files") { model.run() }
                        .buttonStyle(.borderedProminent).disabled(model.busy || model.convertible.isEmpty).keyboardShortcut(.return, modifiers: .command)
                }
            }
            if model.busy { ProgressView().progressViewStyle(.linear).accessibilityLabel("Export in progress") }
            if !model.message.isEmpty {
                HStack(spacing: 6) {
                    if !model.busy { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                    Text(model.message).foregroundStyle(.secondary).textSelection(.enabled)
                    if !model.output.isEmpty { Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(model.output) }.buttonStyle(.link) }
                }.font(.callout)
            }
            Spacer(minLength: 0)
        }
        .padding(inset)
        .contentShape(Rectangle())
        .onDrop(of: [.fileURL], isTargeted: $targeted) { model.receive($0) }  // the whole view takes drops, not just the list
        .onChange(of: model.files) { _, _ in
            if !model.formats.contains(model.format) { model.format = .png }
        }
    }
    /// A small grey caption over its control, like the island's module titles.
    func field<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) { islandCaption(title); content() }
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
    /// A drag that started after the last mouse-down is carrying files (the island opens Files, which is also the shelf).
    func dragHasFiles() -> Bool {
        let board = NSPasteboard(name: .drag), change = board.changeCount
        guard change != boardChange else { return false }
        if change == checked.change { return checked.files }  // drag events repeat many times a second: read each drag once
        let files = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        checked = (change, !files.isEmpty)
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
                let accepted = FileTools.shared.receive(providers, convertTo: format)  // converts right away; the notch opens only on errors
                FileDropWheel.shared.hide()
                return accepted
            }
    }
}
