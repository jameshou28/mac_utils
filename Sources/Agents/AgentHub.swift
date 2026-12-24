import AppKit
import SwiftUI

/// Shared across the workspace, menu, notch, desktop widget and Keep Awake.
final class AgentHub: ObservableObject {
    static let shared = AgentHub()
    @Published var records: [AgentRecord] = []
    @Published var requests: [AgentRequest] = []
    @Published var error: String?
    @Published var notice: String?
    @Published var filter = "All"
    @Published var selection: String?
    @Published var nativeSessions: [Session] = []
    @Published var terminalSessions: [Session] = []
    private var discovering = false
    private var lastDiscovery = Date.distantPast
    private var hooksConnected = false
    private var timer: Timer?
    var frozen = false
    var sessions: [Session] {
        let native = nativeSessions + terminalSessions.filter { terminal in !nativeSessions.contains { $0.pid == terminal.pid } }
        let hooked = records.map(\.session)
        // Claude's own session files and hooks can report the same CLI process.
        return (hooked + native.filter { n in !hooked.contains { $0.pid == n.pid } }).sorted {
            let a = $0.status == "waiting" ? 0 : $0.status == "busy" ? 1 : 2
            let b = $1.status == "waiting" ? 0 : $1.status == "busy" ? 1 : 2
            return a == b ? $0.name.localizedStandardCompare($1.name) == .orderedAscending : a < b
        }
    }
    func start() {
        guard timer == nil, !frozen else { return }
        do {
            if FileManager.default.fileExists(atPath: AgentSetup.executable.path) { try AgentSetup.refreshExecutable() }
            hooksConnected = AgentProvider.allCases.contains { AgentSetup.installed($0) }
        } catch { self.error = "Couldn't refresh agent hooks: \(error.localizedDescription)" }
        tick()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.tick() }
        timer?.tolerance = 0.5
        HotKey.agents.action = { Island.shared.toggleAgents() }
        if Feature.claude.on && !HotKey.agents.registerSaved() { notice = "The agents shortcut is taken. Pick another in Connections." }
    }
    func tick() {
        guard !frozen else { return }
        guard Feature.claude.on else {
            // assign only when non-empty: every @Published set wakes all subscribers, even with an equal value
            if !records.isEmpty { records = [] }
            if !requests.isEmpty { requests = [] }
            if !nativeSessions.isEmpty { nativeSessions = [] }
            if !terminalSessions.isEmpty { terminalSessions = [] }
            try? FileManager.default.removeItem(at: AgentBridge.root.appendingPathComponent("listener.json"))
            return
        }
        if Date().timeIntervalSince(lastDiscovery) >= 60 { discoverTerminals() }  // spawns ps; Refresh scans right away
        do {
            if hooksConnected {
                try AgentBridge.write(JSONSerialization.data(withJSONObject: ["pid": Int(getpid()), "time": Date().timeIntervalSince1970]), to: AgentBridge.root.appendingPathComponent("listener.json"))
            }
            let r = AgentBridge.records().sorted { $0.updated > $1.updated }
            let q = AgentBridge.files("requests").compactMap { AgentBridge.load(AgentRequest.self, from: $0) }.filter(\.pending).sorted { $0.created < $1.created }
            let native = readNativeSessions()
            if native != nativeSessions { nativeSessions = native }
            if r != records { records = r }
            if q != requests { requests = q }
            if error?.hasPrefix("Couldn't read agent activity:") == true { error = nil }
        } catch { self.error = "Couldn't read agent activity: \(error.localizedDescription)" }
    }
    func discoverTerminals() {
        guard !frozen, Feature.claude.on, !discovering else { return }
        discovering = true
        lastDiscovery = Date()
        DispatchQueue.global(qos: .utility).async {
            let found = TerminalAgents.read()
            DispatchQueue.main.async {
                self.discovering = false
                guard Feature.claude.on else { self.terminalSessions = []; return }
                if found != self.terminalSessions { self.terminalSessions = found }
            }
        }
    }
    func respond(_ request: AgentRequest, allow: Bool, answers: [String: String] = [:], feedback: String = "") {
        do {
            guard request.pending else { throw AgentBridge.failure("This request expired. Answer it in the terminal.") }
            try AgentBridge.write(AgentBridge.decision(request, allow: allow, answers: answers, feedback: feedback), to: AgentBridge.responseURL(request.id))
            notice = allow ? "Sent to \(request.provider.title)." : "Denied."
            error = nil
            requests.removeAll { $0.id == request.id }
        } catch { self.error = error.localizedDescription }
    }
    func connect(_ provider: AgentProvider, on: Bool) {
        do {
            try AgentSetup.set(provider, connect: on)
            hooksConnected = AgentProvider.allCases.contains { AgentSetup.installed($0) }
            if !hooksConnected { try? FileManager.default.removeItem(at: AgentBridge.root.appendingPathComponent("listener.json")) }
            tick()
            notice = on ? "Notch controls on for \(provider.title). Restart its sessions.\(provider == .codex ? " Then trust the hooks in Codex." : "")" : "Notch controls off for \(provider.title). Restart its sessions."
            error = nil
        } catch { self.error = "Couldn't update \(provider.title): \(error.localizedDescription)" }
        objectWillChange.send()
    }
    func focus(_ session: Session) {
        guard alive(session.pid), let app = hostApp(session.pid) else {
            error = "\(session.name)'s terminal is gone."
            return
        }
        let record = records.first { $0.id == session.id }
        var script: String?
        var targetID = ""
        if app.bundleIdentifier == "com.googlecode.iterm2", let id = record?.terminalID {
            targetID = id
            script = """
            on run argv
                tell application "iTerm2"
                    repeat with w in windows
                        repeat with t in tabs of w
                            repeat with s in sessions of t
                                if unique ID of s is item 1 of argv then
                                    select s
                                    select t
                                    select w
                                    activate
                                    return
                                end if
                            end repeat
                        end repeat
                    end repeat
                end tell
                error "Session not found"
            end run
            """
        } else if app.bundleIdentifier == "com.apple.Terminal", let tty = record?.terminalTTY ?? session.terminalTTY, !tty.isEmpty {
            targetID = tty
            script = """
            on run argv
                tell application "Terminal"
                    repeat with w in windows
                        repeat with t in tabs of w
                            if tty of t is item 1 of argv then
                                set selected of t to true
                                set index of w to 1
                                activate
                                return
                            end if
                        end repeat
                    end repeat
                end tell
                error "Session not found"
            end run
            """
        }
        if let script {
            DispatchQueue.global().async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                p.arguments = ["-e", script, targetID]; p.standardError = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice
                var succeeded = false
                do {
                    try p.run()
                    let timeout = DispatchWorkItem { if p.isRunning { p.terminate() } }
                    DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: timeout)
                    p.waitUntilExit(); timeout.cancel()
                    succeeded = p.terminationStatus == 0
                } catch { }
                DispatchQueue.main.async {
                    app.activate()
                    if !succeeded { self.notice = "Opened \(app.localizedName ?? "terminal"). Allow Automation to jump straight to the tab." }
                }
            }
        } else {
            app.activate()
            notice = "Opened \(app.localizedName ?? "terminal")."
        }
    }
}
