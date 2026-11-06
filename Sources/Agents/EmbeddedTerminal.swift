import AppKit
import SwiftUI
import SwiftTerm

final class EmbeddedTerminalView: LocalProcessTerminalView {
    override var needsPanelToBecomeKey: Bool { true }  // a click in the terminal takes the keyboard, even in the notch
    override func setFrameSize(_ newSize: NSSize) {
        // SwiftTerm repaints and recalculates the terminal even when SwiftUI repeats the same size.
        guard frame.size != newSize else { return }
        super.setFrameSize(newSize)
    }
}

final class EmbeddedSession: NSObject, ObservableObject, Identifiable, LocalProcessTerminalViewDelegate {
    let id = UUID()
    let name: String
    let directory: URL
    let terminal = EmbeddedTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 480))
    @Published var viewerID: UUID?
    @Published private(set) var status = "Running"
    @Published private(set) var running = true

    init(name: String, executable: String, args: [String] = [], directory: URL) {
        self.name = name
        self.directory = directory
        super.init()
        terminal.processDelegate = self
        terminal.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        terminal.setAccessibilityLabel("\(name) terminal in \(directory.lastPathComponent)")
        var environment = ProcessInfo.processInfo.environment
        environment["TERM"] = "xterm-256color"
        environment["COLORTERM"] = "truecolor"
        environment["LANG"] = environment["LANG"] ?? "en_US.UTF-8"
        environment["PATH"] = [home.appendingPathComponent(".local/bin").path, "/opt/homebrew/bin", "/usr/local/bin", environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"].joined(separator: ":")
        terminal.startProcess(executable: executable, args: args, environment: environment.map { "\($0.key)=\($0.value)" }, currentDirectory: directory.path)
    }
    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: SwiftTerm.TerminalView, directory: String?) {}
    func processTerminated(source: SwiftTerm.TerminalView, exitCode: Int32?) {
        running = false
        status = exitCode.map { "Exited (\($0))" } ?? "Stopped"
    }
    func processFailedToStart(source: SwiftTerm.TerminalView, error: LocalProcessError) {
        running = false
        status = "Couldn't start: \(error)"
    }
}

@MainActor
final class EmbeddedTerminals: ObservableObject {
    static let shared = EmbeddedTerminals()
    @Published var sessions: [EmbeddedSession] = []
    @Published var selection: UUID?
    @Published var error: String?
    let defaults: UserDefaults
    init(defaults: UserDefaults = Prefs.d) { self.defaults = defaults }
    var defaultFolder: URL {
        URL(fileURLWithPath: defaults.string(forKey: "terminal.defaultFolder") ?? home.path, isDirectory: true)
    }
    func chooseDefaultFolder() {
        let picker = NSOpenPanel()
        picker.title = "Default terminal folder"
        picker.directoryURL = defaultFolder
        picker.canChooseFiles = false; picker.canChooseDirectories = true
        picker.prompt = "Choose"
        Island.shared.present(picker) { response in
            guard response == .OK, let folder = picker.url else { return }
            self.defaults.set(folder.path, forKey: "terminal.defaultFolder")
            self.error = nil
            self.objectWillChange.send()
        }
    }
    @discardableResult func start(_ provider: AgentProvider? = nil, viewerID: UUID? = nil) -> EmbeddedSession? {
        let executable: String
        if let provider {
            guard let path = findTool(provider.rawValue) else {
                error = "\(provider.title) isn't installed."
                return nil
            }
            executable = path
        } else { executable = "/bin/zsh" }
        let directory = defaultFolder
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue,
              FileManager.default.isReadableFile(atPath: directory.path) else {
            error = "That folder isn't available. Pick another."
            return nil
        }
        error = nil
        let session = EmbeddedSession(name: provider?.title ?? "Shell", executable: executable, args: provider == nil ? ["-l"] : [], directory: directory)
        session.viewerID = viewerID
        sessions.append(session)
        selection = session.id
        return session
    }
    func close(_ session: EmbeddedSession) {
        session.terminal.terminate()
        sessions.removeAll { $0.id == session.id }
        if selection == session.id { selection = sessions.last?.id }
    }
    func stopAll() { for session in sessions { session.terminal.terminate() } }
}

struct EmbeddedTerminalSurface: NSViewRepresentable {
    let session: EmbeddedSession
    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        container.wantsLayer = true
        container.layer?.masksToBounds = true
        session.terminal.removeFromSuperview()
        session.terminal.frame = container.bounds
        session.terminal.autoresizingMask = [.width, .height]
        container.addSubview(session.terminal)
        DispatchQueue.main.async {
            if session.terminal.superview === container { container.window?.makeFirstResponder(session.terminal) }
        }
        return container
    }
    func updateNSView(_ view: NSView, context: Context) {}
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 400, height: proposal.height ?? 240)
    }
    static func dismantleNSView(_ view: NSView, coordinator: ()) {
        view.subviews.forEach { $0.removeFromSuperview() }
    }
}

struct EmbeddedTerminalPane: View {
    @ObservedObject var session: EmbeddedSession
    let viewerID: UUID
    var close: () -> Void
    @State private var confirmClose = false
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(session.directory.path).font(.caption).lineLimit(1).truncationMode(.middle).help(session.directory.path)
                Spacer()
                Text(session.status).font(.caption).foregroundStyle(.secondary).fixedSize()
                Button("Close") {
                    if session.running { confirmClose = true } else { close() }
                }.fixedSize()
            }
            if session.viewerID == viewerID {
                EmbeddedTerminalSurface(session: session).id(session.id)
                    .frame(maxWidth: .infinity, minHeight: 60, maxHeight: .infinity)
            } else {
                VStack(spacing: 12) {
                    Text(session.running ? "Running in another view." : "Stopped.")
                    Button("Open terminal") { session.viewerID = viewerID }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onDisappear {
            if !Island.shared.presentingPanel && session.viewerID == viewerID { session.viewerID = nil }
        }
        .confirmationDialog("Stop \(session.name) in \(session.directory.lastPathComponent)?", isPresented: $confirmClose) {
            Button("Stop", role: .destructive) { close() }
        } message: { Text("Anything running in it stops.") }
    }
}

@MainActor
struct EmbeddedTerminalsView: View {
    @ObservedObject var terminals = EmbeddedTerminals.shared
    @State private var provider: AgentProvider?
    @State private var viewerID: UUID
    init(terminals: EmbeddedTerminals? = nil, viewerID: UUID = UUID()) {
        self.terminals = terminals ?? .shared
        _viewerID = State(initialValue: viewerID)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Picker("New terminal", selection: $provider) {
                    Text("Shell").tag(Optional<AgentProvider>.none)
                    Text("Claude Code").tag(Optional(AgentProvider.claude))
                    Text("Codex").tag(Optional(AgentProvider.codex))
                }.labelsHidden().frame(width: 120)
                Button("Start") { terminals.start(provider, viewerID: viewerID) }.fixedSize()
                Spacer(minLength: 0)
            }
            HStack(spacing: 8) {
                Text("Default folder").font(.caption).foregroundStyle(.secondary).fixedSize()
                Text(terminals.defaultFolder.path).font(.caption).lineLimit(1).truncationMode(.middle).help(terminals.defaultFolder.path)
                Spacer(minLength: 0)
                Button("Choose…") { terminals.chooseDefaultFolder() }.fixedSize().accessibilityLabel("Choose default terminal folder")
            }
            if let error = terminals.error { Text(error).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            if !terminals.sessions.isEmpty {
                Picker("Terminal", selection: $terminals.selection) {
                    ForEach(terminals.sessions) { session in
                        Text(session.name + " · " + session.directory.lastPathComponent).tag(Optional(session.id))
                    }
                }.labelsHidden().frame(maxWidth: .infinity, alignment: .leading)
            }
            if let session = terminals.sessions.first(where: { $0.id == terminals.selection }) {
                EmbeddedTerminalPane(session: session, viewerID: viewerID) { terminals.close(session) }
            } else {
                VStack(spacing: 8) {
                    Text("No terminals").font(.headline)
                    Text("Pick a shell, Claude Code or Codex, then Start. Quitting Mac Utils stops them.")
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
