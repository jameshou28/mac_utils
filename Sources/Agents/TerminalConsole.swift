import AppKit
import Carbon
import SwiftUI

enum TerminalKey: String, CaseIterable, Identifiable {
    case enter = "Enter", escape = "Esc", up = "↑", down = "↓", left = "←", right = "→", tab = "Tab", backspace = "Backspace", interrupt = "Ctrl+C"
    var id: String { rawValue }
    var code: CGKeyCode {
        switch self {
        case .enter: return CGKeyCode(kVK_Return)
        case .escape: return CGKeyCode(kVK_Escape)
        case .up: return CGKeyCode(kVK_UpArrow)
        case .down: return CGKeyCode(kVK_DownArrow)
        case .left: return CGKeyCode(kVK_LeftArrow)
        case .right: return CGKeyCode(kVK_RightArrow)
        case .tab: return CGKeyCode(kVK_Tab)
        case .backspace: return CGKeyCode(kVK_Delete)
        case .interrupt: return CGKeyCode(kVK_ANSI_C)
        }
    }
    var accessibleName: String {
        switch self { case .up: return "Up arrow"; case .down: return "Down arrow"; case .left: return "Left arrow"; case .right: return "Right arrow"; default: return rawValue }
    }
}

enum TerminalControl {
    struct Target: Equatable {
        var pid: Int32
        var tty: String
        var started: Date
        var appPID: Int32
        var bundleID: String
        var agent = ""  // "claude" / "codex": the program that must be in the tab's foreground before typing
    }
    private static let scriptLock = NSLock()
    private static var compiledScripts: [String: NSAppleScript] = [:]
    static func target(_ session: Session) throws -> Target {
        guard let current = TerminalAgents.read().first(where: { $0.pid == session.pid }),
              !session.id.hasPrefix("terminal:") || current.since == session.since,
              let identity = TerminalAgents.identity(session.pid), identity.started == current.since, let app = hostApp(session.pid),
              let bundle = app.bundleIdentifier, ["com.apple.Terminal", "com.googlecode.iterm2"].contains(bundle) else {
            throw AgentBridge.failure("Control works with Claude Code or Codex in Terminal or iTerm2. Use Open for other apps.")
        }
        let agent = AgentProvider.allCases.first { $0.title == session.agent }?.rawValue ?? ""
        guard !agent.isEmpty else { throw AgentBridge.failure("Control works with Claude Code or Codex in Terminal or iTerm2. Use Open for other apps.") }
        let target = Target(pid: session.pid, tty: identity.tty, started: identity.started, appPID: app.processIdentifier, bundleID: bundle, agent: agent)
        try validate(target)
        return target
    }
    static func matches(_ target: Target, sessions: [Session]) -> Bool {
        sessions.contains { $0.pid == target.pid && $0.terminalTTY == target.tty && $0.since == target.started }
    }
    static func validate(_ target: Target) throws {
        guard Feature.claude.on, let identity = TerminalAgents.identity(target.pid),
              identity.tty == target.tty, identity.started == target.started,
              hostApp(target.pid)?.processIdentifier == target.appPID else {
            throw AgentBridge.failure("This session ended or changed. Pick it again.")
        }
    }
    static func script(bundleID: String) -> String {
        // send/check refuse unless the agent is still the tab's foreground program, checked inside the terminal
        // right before typing, so a reply can't land in a bare shell after the agent exits.
        if bundleID == "com.apple.Terminal" {
            return """
            on controlterminal(theTTY, operation, inputText, agentName)
                with timeout of 3 seconds
                    tell application id "com.apple.Terminal"
                        repeat with wi from 1 to count of windows
                            repeat with ti from 1 to count of tabs of window wi
                                if tty of tab ti of window wi is theTTY then
                                    if operation is "read" then return (get contents of tab ti of window wi)
                                    if operation is "select" then
                                        set selected of tab ti of window wi to true
                                        set index of window wi to 1
                                        activate
                                        return "Selected"
                                    end if
                                    set procs to processes of tab ti of window wi
                                    if (count of procs) is 0 then error "The agent isn't running in that tab anymore. Nothing was sent."
                                    if (last item of procs) does not contain agentName then error "The agent isn't running in that tab anymore. Nothing was sent."
                                    if operation is "send" then
                                        do script inputText in tab ti of window wi
                                        return "Sent"
                                    end if
                                    return "Checked"
                                end if
                            end repeat
                        end repeat
                    end tell
                end timeout
                error "The selected terminal tab is no longer available."
            end controlterminal
            """
        }
        return """
        on controlterminal(theTTY, operation, inputText, agentName)
            with timeout of 3 seconds
                tell application id "com.googlecode.iterm2"
                    repeat with wi from 1 to count of windows
                        repeat with ti from 1 to count of tabs of window wi
                            repeat with si from 1 to count of sessions of tab ti of window wi
                                if tty of session si of tab ti of window wi is theTTY then
                                    if operation is "read" then return (get contents of session si of tab ti of window wi)
                                    if operation is "select" then
                                        select session si of tab ti of window wi
                                        select tab ti of window wi
                                        select window wi
                                        activate
                                        return "Selected"
                                    end if
                                    tell session si of tab ti of window wi to set job to (variable named "jobName")
                                    if job is missing value then error "The agent isn't running in that tab anymore. Nothing was sent."
                                    if job does not contain agentName then error "The agent isn't running in that tab anymore. Nothing was sent."
                                    if operation is "send" then
                                        tell session si of tab ti of window wi to write text inputText
                                        return "Sent"
                                    end if
                                    return "Checked"
                                end if
                            end repeat
                        end repeat
                    end repeat
                end tell
            end timeout
            error "The selected terminal session is no longer available."
        end controlterminal
        """
    }
    static func arguments(tty: String, operation: String, text: String, agent: String = "") -> NSAppleEventDescriptor {
        let list = NSAppleEventDescriptor.list()
        for (index, value) in [tty, operation, text, agent].enumerated() { list.insert(NSAppleEventDescriptor(string: value), at: index + 1) }
        return list
    }
    static func validReply(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.utf8.count <= 1_000_000 &&
        !text.unicodeScalars.contains { ($0.value < 32 && $0.value != 9 && $0.value != 10) || $0.value == 127 }
    }
    static func perform(_ operation: String, text: String = "", target: Target) throws -> String {
        if operation == "send", !validReply(text) { throw AgentBridge.failure("Replies can't be empty or contain control characters. Use the key buttons to navigate.") }
        try validate(target)
        scriptLock.lock()
        defer { scriptLock.unlock() }
        var error: NSDictionary?
        let script: NSAppleScript
        if let cached = compiledScripts[target.bundleID] { script = cached }
        else {
            guard let prepared = NSAppleScript(source: self.script(bundleID: target.bundleID)), prepared.compileAndReturnError(&error) else {
                throw AgentBridge.failure(error?[NSAppleScript.errorMessage] as? String ?? "Couldn't compile terminal controls.")
            }
            compiledScripts[target.bundleID] = prepared
            script = prepared
        }
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kASAppleScriptSuite), eventID: AEEventID(kASSubroutineEvent),
                                           targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(NSAppleEventDescriptor(string: "controlterminal"), forKeyword: AEKeyword(keyASSubroutineName))
        // Data stays in an AppleEvent parameter, never interpolated into script source or process arguments.
        event.setParam(arguments(tty: target.tty, operation: operation, text: text, agent: target.agent), forKeyword: AEKeyword(keyDirectObject))
        try validate(target)
        // The script re-checks the tab's foreground program right before typing; only the terminal's own handling time remains.
        let result = script.executeAppleEvent(event, error: &error)
        if let error {
            let number = error[NSAppleScript.errorNumber] as? Int ?? 0
            if number == -1743 { throw AgentBridge.failure("Allow Mac Utils in System Settings › Privacy & Security › Automation, then try again.") }
            throw AgentBridge.failure(error[NSAppleScript.errorMessage] as? String ?? "The terminal didn't respond. Try again.")
        }
        guard let value = result.stringValue else {
            throw AgentBridge.failure("Couldn't read the terminal. Try again.")
        }
        return value
    }
    static func press(_ key: TerminalKey, target: Target) throws {
        guard accessibilityTrusted() else { throw AgentBridge.failure("Key buttons need Accessibility access.") }
        _ = try perform("select", target: target)
        _ = try perform("check", target: target)  // agent still in the foreground, checked inside the terminal
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: key.code, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: key.code, keyDown: false) else { throw AgentBridge.failure("Couldn't create the terminal key event.") }
        down.flags = key == .interrupt ? .maskControl : []
        up.flags = down.flags
        down.postToPid(target.appPID); up.postToPid(target.appPID)
    }
}

final class TerminalConsole: ObservableObject {
    static let shared = TerminalConsole()
    @Published private(set) var session: Session?
    @Published var output = ""
    @Published var draft = ""
    @Published private(set) var busy = false
    @Published private(set) var ready = false
    @Published private(set) var error: String?
    @Published private(set) var notice: String?
    private var target: TerminalControl.Target?
    private var drafts: [String: String] = [:]
    private var timer: Timer?
    private var reading = false
    private var viewers = 0
    private let queue = DispatchQueue(label: "MacUtils.terminal-control", qos: .userInitiated)
    init(session: Session? = nil, output: String = "") {
        self.session = session
        self.output = output
        self.ready = session != nil && !output.isEmpty
    }

    func open(_ session: Session) {
        guard !busy else { return }
        close()
        self.session = session
        draft = drafts[session.id] ?? ""
        error = nil; notice = nil; output = ""
        refresh()
        if viewers > 0 { startRefreshing() }
        Island.shared.focusForInput()
    }
    func watch(_ visible: Bool) {
        viewers = max(0, viewers + (visible ? 1 : -1))
        if viewers > 0 { startRefreshing() }
        else { timer?.invalidate(); timer = nil }
    }
    private func startRefreshing() {
        guard session != nil, timer == nil else { return }
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.refresh() }
        timer?.tolerance = 0.5
    }
    func close() {
        timer?.invalidate(); timer = nil
        if let session { drafts[session.id] = draft }
        session = nil; target = nil; ready = false
    }
    func refresh() {
        guard let session, !reading, !busy else { return }
        reading = true
        let existingTarget = target
        queue.async {
            let result = Result { () -> (TerminalControl.Target, String) in
                let target = try existingTarget ?? TerminalControl.target(session)
                return (target, try TerminalControl.perform("read", target: target))
            }
            DispatchQueue.main.async {
                self.reading = false
                guard self.session?.id == session.id else { return }
                switch result {
                case .success(let (target, text)):
                    self.target = target
                    if self.output != text { self.output = text }
                    if self.error != nil { self.error = nil }
                    if !self.ready { self.ready = true }
                case .failure(let error): self.error = error.localizedDescription; self.ready = false; self.timer?.invalidate(); self.timer = nil
                }
            }
        }
    }
    func send() {
        guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let text = draft
        act { target in _ = try TerminalControl.perform("send", text: text, target: target) } completion: {
            if self.draft == text { self.draft = "" }
            self.notice = "Sent."
        }
    }
    func press(_ key: TerminalKey) {
        act { target in try TerminalControl.press(key, target: target) } completion: { self.notice = "Sent \(key.accessibleName)." }
    }
    private func act(_ action: @escaping (TerminalControl.Target) throws -> Void, completion: @escaping () -> Void) {
        guard let session, !busy, ready else { return }
        busy = true; error = nil
        let existingTarget = target
        let returnWindow = NSApp.keyWindow
        queue.async {
            let result = Result { try action(existingTarget ?? TerminalControl.target(session)) }
            DispatchQueue.main.async {
                self.busy = false
                guard self.session?.id == session.id else { return }
                if let window = returnWindow, window.isVisible {
                    if window is IslandPanel { window.makeKey() }
                    else { NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil) }
                }
                switch result { case .success: completion(); self.refresh(); case .failure(let error): self.error = error.localizedDescription }
            }
        }
    }
}

struct TerminalConsoleView: View {
    @ObservedObject var console = TerminalConsole.shared
    @State private var trusted = accessibilityTrusted()
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let session = console.session {
                HStack {
                    VStack(alignment: .leading) {
                        Text(session.name).font(.headline).lineLimit(1).help(session.cwd)
                        Text("\(session.agent) · \(session.terminalTTY ?? "existing terminal")").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Done") { console.close(); Island.shared.finishInput() }.disabled(console.busy)
                }
                ScrollView([.horizontal, .vertical]) {
                    Text(console.output.isEmpty ? "Reading terminal…" : console.output)
                        .font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).accessibilityLabel("Selected terminal output").accessibilityValue(console.output)
                }.frame(minHeight: 100, maxHeight: .infinity)
                if let error = console.error {
                    Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                    Button("Try Again") { console.refresh() }
                }
                Text("Reply").font(.caption)
                TextEditor(text: $console.draft).font(.system(size: 13)).frame(height: 54)
                    .accessibilityLabel("Reply to \(session.name)").overlay(RoundedRectangle(cornerRadius: 4).stroke(.secondary.opacity(0.4)))
                HStack {
                    ForEach([TerminalKey.enter, .escape, .up, .down], id: \.self) { key in
                        Button(key.rawValue) { console.press(key) }.accessibilityLabel(key.accessibleName).disabled(!trusted || console.busy || !console.ready)
                    }
                    Menu("More keys") {
                        ForEach([TerminalKey.left, .right, .tab, .backspace, .interrupt], id: \.self) { key in
                            Button(key.accessibleName) { console.press(key) }
                        }
                    }.disabled(!trusted || console.busy || !console.ready)
                }
                if !trusted {
                    HStack {
                        Text("Key buttons need Accessibility access.").font(.caption).foregroundStyle(.secondary)
                        Button("Allow") { _ = accessibilityTrusted(prompt: true); trusted = accessibilityTrusted() }
                    }
                }
                if !console.ready { Text("Replies turn on once the terminal can be read.").font(.caption).foregroundStyle(.secondary) }
                HStack {
                    Text(console.busy ? "Sending…" : console.notice ?? (console.draft.isEmpty ? "Type a reply." : "Goes only to this session.")).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Send") { console.send() }.buttonStyle(.borderedProminent)
                        .disabled(console.busy || !console.ready || console.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .keyboardShortcut(.return, modifiers: .command)
                }
            }
        }
        .onAppear { console.watch(true) }
        .onDisappear { console.watch(false) }
        .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in trusted = accessibilityTrusted() }
        .onExitCommand { if !console.busy { console.close(); Island.shared.finishInput() } }
    }
}
