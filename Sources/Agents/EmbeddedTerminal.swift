import AppKit
import SwiftUI
import SwiftTerm

final class EmbeddedSession: NSObject, ObservableObject, Identifiable, LocalProcessTerminalViewDelegate {
    let id = UUID()
    let name: String
    let directory: URL
    let terminal = LocalProcessTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 480))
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
    func start(_ provider: AgentProvider? = nil) {
        let executable: String
        if let provider {
            guard let path = findTool(provider.rawValue) else {
                AgentHub.shared.error = "Install \(provider.title)'s CLI, then retry New terminal."
                return
            }
            executable = path
        } else { executable = "/bin/zsh" }
        let picker = NSOpenPanel()
        picker.title = "Choose the terminal's project folder"
        picker.canChooseFiles = false; picker.canChooseDirectories = true
        picker.prompt = "Start terminal"
        NSApp.activate()  // accessory app: bring the folder picker to the front (also when started from the notch)
        guard picker.runModal() == .OK, let directory = picker.url else { return }
        let session = EmbeddedSession(name: provider?.title ?? "Shell", executable: executable, args: provider == nil ? ["-l"] : [], directory: directory)
        sessions.append(session)
        selection = session.id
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
    func makeNSView(context: Context) -> NSView { session.terminal }
    func updateNSView(_ view: NSView, context: Context) {}
}

struct EmbeddedTerminalPane: View {
    @ObservedObject var session: EmbeddedSession
    @State private var confirmClose = false
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(session.directory.path).font(.caption).lineLimit(1).truncationMode(.middle).help(session.directory.path)
                Spacer()
                Text(session.status).font(.caption).foregroundStyle(.secondary)
                Button("Close terminal") {
                    if session.running { confirmClose = true } else { EmbeddedTerminals.shared.close(session) }
                }
            }
            EmbeddedTerminalSurface(session: session).id(session.id)
        }
        .confirmationDialog("Stop \(session.name) in \(session.directory.lastPathComponent)?", isPresented: $confirmClose) {
            Button("Stop and close terminal", role: .destructive) { EmbeddedTerminals.shared.close(session) }
        } message: { Text("The running terminal process will be stopped. Any unsaved work in it may be lost.") }
    }
}

struct EmbeddedTerminalsView: View {
    @ObservedObject var terminals = EmbeddedTerminals.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Menu("New terminal") {
                    Button("Shell…") { terminals.start() }
                    Button("Claude Code…") { terminals.start(.claude) }
                    Button("Codex…") { terminals.start(.codex) }
                }.fixedSize()
                if !terminals.sessions.isEmpty {
                    Picker("Terminal", selection: $terminals.selection) {
                        ForEach(terminals.sessions) { session in
                            Text(session.name + " · " + session.directory.lastPathComponent).tag(Optional(session.id))
                        }
                    }.labelsHidden().fixedSize()
                }
                Spacer()
            }
            if let session = terminals.sessions.first(where: { $0.id == terminals.selection }) {
                EmbeddedTerminalPane(session: session)
            } else {
                ContentUnavailableView("No terminals", systemImage: "terminal", description: Text("Start a shell, Claude Code or Codex from New terminal. Quitting Mac Utils stops them."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)  // centered in the space below, not in its own ideal width
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
