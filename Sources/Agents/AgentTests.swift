import Foundation
import AppKit
import SwiftUI
import SwiftTerm

/// A disposable echo process verifies native input without touching real agent sessions.
func terminalFixtureTest() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mac-utils-terminal-fixture-\(UUID().uuidString)")
    try AgentBridge.prepare(dir)
    let executable = dir.appendingPathComponent("codex")
    let source = dir.appendingPathComponent("fixture.c")
    try "#include <stdio.h>\nint main(void) { char b[4096]; while (fgets(b, sizeof(b), stdin)) { fputs(b, stdout); fflush(stdout); } return 0; }\n".write(to: source, atomically: true, encoding: .utf8)
    let compiler = Process()
    compiler.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    compiler.arguments = ["clang", source.path, "-o", executable.path]
    compiler.standardOutput = FileHandle.nullDevice
    try compiler.run(); compiler.waitUntilExit()
    guard compiler.terminationStatus == 0 else { throw AgentBridge.failure("Couldn't compile the disposable terminal fixture.") }
    var fixture: Session?
    var windowID: Int32 = 0
    defer {
        if let fixture, TerminalAgents.executable(fixture.pid).map({ URL(fileURLWithPath: $0).resolvingSymlinksInPath() }) == executable.resolvingSymlinksInPath() { kill(fixture.pid, SIGTERM) }
        if windowID > 0 { var error: NSDictionary?; _ = NSAppleScript(source: "tell application \"Terminal\" to close window id \(windowID) saving no")?.executeAndReturnError(&error) }
        try? FileManager.default.removeItem(at: dir)
    }
    let command = "'" + executable.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    let escaped = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    var error: NSDictionary?
    let result = NSAppleScript(source: "tell application \"Terminal\"\ndo script \"\(escaped)\"\nreturn id of front window\nend tell")?.executeAndReturnError(&error)
    guard error == nil, let result else { throw AgentBridge.failure("Couldn't open the disposable terminal fixture.") }
    windowID = result.int32Value
    let deadline = Date().addingTimeInterval(5)
    while Date() < deadline, fixture == nil {
        fixture = TerminalAgents.read().first { session in
            TerminalAgents.executable(session.pid).map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() } == executable.resolvingSymlinksInPath()
        }
        if fixture == nil { usleep(50_000) }
    }
    guard let fixture else { throw AgentBridge.failure("The disposable terminal fixture wasn't detected.") }
    let target = try TerminalControl.target(fixture)
    var replaced = target
    replaced.started = .distantPast
    do { try TerminalControl.validate(replaced); throw AgentBridge.failure("Reused identity was accepted.") }
    catch { guard error.localizedDescription.contains("ended or changed") else { throw error } }
    replaced = target; replaced.tty = "/dev/nonexistent-mac-utils-fixture"
    do { try TerminalControl.validate(replaced); throw AgentBridge.failure("Wrong TTY was accepted.") }
    catch { guard error.localizedDescription.contains("ended or changed") else { throw error } }
    let message = "mac-utils-fixture-\(UUID().uuidString) \"café\""
    _ = try TerminalControl.perform("send", text: message, target: target)
    var received = false
    while Date() < deadline, !received {
        received = try TerminalControl.perform("read", target: target).contains(message)
        if !received { usleep(50_000) }
    }
    guard received, alive(fixture.pid) else { throw AgentBridge.failure("The disposable terminal didn't receive the exact reply.") }
    // the in-terminal gate: a different foreground program than the target's agent must refuse, typing nothing
    var otherAgent = target; otherAgent.agent = "claude"
    let blocked = "mac-utils-blocked-\(UUID().uuidString)"
    do { _ = try TerminalControl.perform("send", text: blocked, target: otherAgent); throw AgentBridge.failure("Sent while the agent wasn't in the foreground.") }
    catch { guard error.localizedDescription.contains("isn't running") else { throw error } }
    usleep(300_000)
    guard try !TerminalControl.perform("read", target: target).contains(blocked) else { throw AgentBridge.failure("Blocked text reached the terminal.") }
    if accessibilityTrusted() {
        try TerminalControl.press(.interrupt, target: target)
        let exitDeadline = Date().addingTimeInterval(2)
        while alive(fixture.pid), Date() < exitDeadline { usleep(20_000) }
        guard !alive(fixture.pid) else { throw AgentBridge.failure("The disposable terminal didn't receive Ctrl+C.") }
        print("Disposable terminal text, output and Ctrl+C checks passed")
    } else {
        print("Disposable terminal text/output checks passed; key delivery requires Accessibility consent")
    }
}

func agentSelftests() {
    let previous = ProcessInfo.processInfo.environment["MACUTILS_AGENT_DIR"]
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mac-utils-agents-test-\(UUID().uuidString)")
    setenv("MACUTILS_AGENT_DIR", dir.path, 1)
    defer {
        try? FileManager.default.removeItem(at: dir)
        if let previous { setenv("MACUTILS_AGENT_DIR", previous, 1) } else { unsetenv("MACUTILS_AGENT_DIR") }
    }
    do {
        let quota = Limit(label: "5-hour", pct: 37, resetsAt: .distantFuture)
        assert(quota.remainingPercent == 63)
        assert(Limit(label: "Weekly", pct: 110, resetsAt: .distantFuture).remainingPercent == 0)
        assert(Limit(label: "Weekly", pct: -1, resetsAt: .distantFuture).remainingPercent == 100)
        let payload = "Quotes: \"hello\"; $HOME; `pwd`\nUnicode: café"
        assert(TerminalControl.validReply(payload) && !TerminalControl.validReply("\u{1b}[A") && !TerminalControl.validReply("  "))
        assert(!TerminalControl.validReply(String(repeating: "a", count: 1_000_001)))
        let args = TerminalControl.arguments(tty: "/dev/ttys000", operation: "send", text: payload)
        assert(args.atIndex(3)?.stringValue == payload, "Terminal text stays data, not script source")
        assert(!TerminalControl.script(bundleID: "com.apple.Terminal").contains(payload))
        let terminal = Session(id: "terminal:test", pid: 42, name: "test", cwd: "/tmp", account: "Codex", status: "running", waitingFor: nil,
                               since: Date(timeIntervalSince1970: 100), agent: "Codex", terminalTTY: "/dev/ttys000")
        let target = TerminalControl.Target(pid: 42, tty: "/dev/ttys000", started: terminal.since, appPID: 1, bundleID: "com.apple.Terminal")
        assert(TerminalControl.matches(target, sessions: [terminal]))
        var replaced = target; replaced.started = Date(timeIntervalSince1970: 101)
        assert(!TerminalControl.matches(replaced, sessions: [terminal]), "Never send input after PID reuse")
        replaced = target; replaced.tty = "/dev/ttys001"
        assert(!TerminalControl.matches(replaced, sessions: [terminal]), "Never send input to another tab")
        assert(!TerminalControl.matches(target, sessions: []), "Never send input to a shell after the agent exits")
        assert(IslandModule.visible([.claude, .nowPlaying, .calendar], musicPlaying: false) == [.claude, .calendar])
        assert(IslandModule.visible([.claude, .nowPlaying], musicPlaying: true) == [.claude, .nowPlaying])
        assert(IslandModule.visible([.claude], musicPlaying: true) == [.claude], "Playback never enables a module the user disabled")
        let processes = """
          11 1 501 ttys000 /usr/local/bin/codex
          12 11 501 ttys000 /opt/codex
          13 1 501 ?? /opt/codex
          14 1 502 ttys001 /opt/claude
          15 1 501 ttys002 codex --existing-terminal
          16 1 501 ttys003 /usr/local/bin/claude
          17 1 501 ttys003 /some/app-server-daemon/bin/codex
          18 1 501 ttys004 /usr/local/bin/codex-helper
          19 11 501 ttys005 /usr/local/bin/codex
        """
        assert(TerminalAgents.parse(processes, uid: 501).map(\.pid) == [11, 15, 16, 19], "Discover this user's terminal CLIs; keep different terminals, deduplicate wrappers and omit daemons")
        try AgentBridge.prepare(dir)
        let hookSource = dir.appendingPathComponent("source")
        let hookDestination = dir.appendingPathComponent("bin/refresh-test")
        try Data("old hook".utf8).write(to: hookSource)
        try AgentSetup.refreshExecutable(source: hookSource, destination: hookDestination)
        let installedDate = try hookDestination.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        try AgentSetup.refreshExecutable(source: hookSource, destination: hookDestination)
        let unchangedDate = try hookDestination.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        assert(unchangedDate == installedDate, "Unchanged hooks must not be rewritten")
        try Data("updated hook".utf8).write(to: hookSource)
        try AgentSetup.refreshExecutable(source: hookSource, destination: hookDestination)
        let refreshed = try Data(contentsOf: hookDestination)
        assert(refreshed == Data("updated hook".utf8), "App updates replace stale hook code")
        // The real binary, copied out of its bundle, still runs (hardened runtime kills an unsigned copy: exit 137)
        let realHook = dir.appendingPathComponent("bin/real-hook")
        try AgentSetup.refreshExecutable(source: URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath(), destination: realHook)
        let hookRun = Process(); hookRun.executableURL = realHook; hookRun.arguments = ["--agent-hook", "claude"]
        hookRun.standardInput = Pipe(); hookRun.standardOutput = FileHandle.nullDevice; hookRun.standardError = FileHandle.nullDevice
        try hookRun.run(); (hookRun.standardInput as! Pipe).fileHandleForWriting.closeFile(); hookRun.waitUntilExit()
        precondition(hookRun.terminationStatus == 0, "Copied hook executable runs (exit \(hookRun.terminationStatus))")
        let hookAttributes = try FileManager.default.attributesOfItem(atPath: hookDestination.path)
        assert((hookAttributes[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        assert(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("listener.json").path))
        let passiveHub = AgentHub()
        passiveHub.tick(); passiveHub.tick()
        assert(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("listener.json").path), "No heartbeat writes without connected hooks")
        let unrelated: [String: Any] = ["env": ["KEEP": "yes"], "hooks": ["Stop": [["matcher": "", "hooks": [["type": "command", "command": "echo keep"]]]]]]
        for provider in AgentProvider.allCases {
            let url = dir.appendingPathComponent("config/\(provider.rawValue).json")
            try AgentBridge.write(JSONSerialization.data(withJSONObject: unrelated), to: url)
            try AgentSetup.set(provider, connect: true, at: url, copyExecutable: false)
            assert(AgentSetup.installed(provider, at: url))
            let first = try AgentSetup.config(at: url)
            try AgentSetup.set(provider, connect: true, at: url, copyExecutable: false)
            let second = try AgentSetup.config(at: url)
            assert(NSDictionary(dictionary: first).isEqual(to: second), "Setup is idempotent")
            try AgentSetup.set(provider, connect: false, at: url, copyExecutable: false)
            let disconnected = try AgentSetup.config(at: url)
            assert(NSDictionary(dictionary: unrelated).isEqual(to: disconnected), "Disconnect preserves other hooks and settings")
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            assert((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        }
        do {
            _ = try AgentSetup.merged(["hooks": "broken"], provider: .claude, connect: true)
            assertionFailure("Malformed config must not be replaced")
        } catch { }
        let traversal: [String: Any] = ["session_id": "../../escape", "hook_event_name": "UserPromptSubmit", "cwd": "/tmp/an unusually long project name", "prompt": "Fix the request parser"]
        let record = try AgentBridge.update(provider: .claude, input: traversal, pid: getpid())
        assert(AgentBridge.recordURL(record.id).deletingLastPathComponent().lastPathComponent == "sessions")
        assert(record.status == "busy" && record.summary == "Fix the request parser")
        // A real Antigravity PostToolUse payload (agy 1.4.4): camelCase, no event name.
        let agyRaw: [String: Any] = ["conversationId": "f02331c7", "workspacePaths": ["/tmp/agy-project"], "lastUserInput": "Read notes.txt",
                                     "toolCall": ["name": "run_command", "args": ["CommandLine": "echo hi", "WaitMsBeforeAsync": 5000]]]
        let agyRecord = try AgentBridge.update(provider: .agy, input: AgentBridge.normalized(agyRaw, provider: .agy, event: "PostToolUse"), pid: getpid())
        assert(agyRecord.id == "agy:f02331c7" && agyRecord.cwd == "/tmp/agy-project" && agyRecord.status == "busy" && agyRecord.summary == "run_command")
        assert(agyRecord.history.last?.detail == "echo hi", "Antigravity commands show in the activity")
        let agyStop = try AgentBridge.update(provider: .agy, input: AgentBridge.normalized(["conversationId": "f02331c7"], provider: .agy, event: "Stop"), pid: getpid())
        assert(agyStop.status == "idle")
        assert(AgentSetup.command(.agy, event: "Stop").hasSuffix("--agent-hook agy Stop"))
        for n in 0..<45 {
            _ = try AgentBridge.update(provider: .claude, input: traversal, pid: getpid(), summary: "Event \(n)")
        }
        assert(AgentBridge.records().first { $0.provider == .claude }?.history.count == 40)
        assert(AgentBridge.status(event: "Notification", notification: "permission_prompt") == "waiting")
        assert(AgentBridge.status(event: "Stop", notification: nil) == "idle")
        assert(AgentBridge.status(event: "BeforeTool", notification: nil) == "busy")
        let input = """
        {"questions":[{"question":"Which target?","options":[{"label":"Staging"},{"label":"Production"}],"multiSelect":false}]}
        """
        let question = AgentRequest(sessionID: record.id, provider: .claude, hookPID: getpid(), event: "PreToolUse", tool: "AskUserQuestion", input: input)
        assert(question.questions.count == 1 && question.pending)
        do { _ = try AgentBridge.decision(question, allow: true); assertionFailure("Empty answers must not be submitted") } catch { }
        let reply = try AgentBridge.decision(question, allow: true, answers: ["Which target?": "Staging"])
        let out = try JSONSerialization.jsonObject(with: reply) as! [String: Any]
        let hook = out["hookSpecificOutput"] as! [String: Any]
        let updated = hook["updatedInput"] as! [String: Any]
        assert((updated["answers"] as? [String: String])?["Which target?"] == "Staging")
        assert(updated["questions"] != nil && hook["permissionDecision"] as? String == "allow")
        for provider in [AgentProvider.claude, .codex] {
            let request = AgentRequest(sessionID: record.id, provider: provider, hookPID: getpid(), event: "PermissionRequest", tool: "Bash", input: "{\"command\":\"pwd\"}")
            for allow in [true, false] {
                let data = try AgentBridge.decision(request, allow: allow)
                let obj = try JSONSerialization.jsonObject(with: data) as! [String: Any]
                let specific = obj["hookSpecificOutput"] as! [String: Any]
                let decision = specific["decision"] as! [String: Any]
                assert(decision["behavior"] as? String == (allow ? "allow" : "deny"))
                assert(decision["updatedPermissions"] == nil, "Never grants a persistent permission")
            }
        }
        var expired = question; expired.expires = .distantPast
        assert(!expired.pending)
        let agy = AgentRequest(sessionID: "agy:x", provider: .agy, hookPID: getpid(), event: "PostToolUse", tool: "view_file", input: "{}")
        do { _ = try AgentBridge.decision(agy, allow: true); assertionFailure("Unsupported approval must fail") } catch { }
        let missingPlan = AgentRequest(sessionID: record.id, provider: .claude, hookPID: getpid(), event: "PreToolUse", tool: "ExitPlanMode", input: "{}")
        do { _ = try AgentBridge.decision(missingPlan, allow: true); assertionFailure("Never approve a plan without its text") } catch { }
        var plan = missingPlan; plan.input = "{\"plan\":\"# Verify the build\",\"allowedPrompts\":[]}"
        let planOutput = try JSONSerialization.jsonObject(with: AgentBridge.decision(plan, allow: true)) as! [String: Any]
        let planHook = planOutput["hookSpecificOutput"] as! [String: Any]
        assert((planHook["updatedInput"] as? [String: Any])?["plan"] as? String == "# Verify the build")
        var invalidID = question; invalidID.id = "../../escape"
        assert(!invalidID.pending)
        try AgentBridge.write(JSONSerialization.data(withJSONObject: ["pid": Int(getpid()), "time": Date().timeIntervalSince1970]), to: dir.appendingPathComponent("listener.json"))
        assert(AgentBridge.appAvailable)
        try AgentBridge.write(JSONSerialization.data(withJSONObject: ["pid": Int(getpid()), "time": 0]), to: dir.appendingPathComponent("listener.json"))
        assert(!AgentBridge.appAvailable, "Stale app heartbeat cannot intercept prompts")
        assert(SettingsPage.groups.first { $0.title == "Agents" }?.pages.first == .agents)
        print("agent selftests ok: setup preservation, permissions, lifecycle, history, questions, decisions, expiry, defaults")
    } catch { fatalError("Agent selftest failed: \(error)") }
}

@MainActor
func embeddedTerminalSelftest() throws {
    _ = NSApplication.shared
    let session = EmbeddedSession(name: "Isolated shell", executable: "/bin/zsh", args: ["-f"], directory: URL(fileURLWithPath: "/tmp"))
    defer { session.terminal.terminate() }
    func waitFor(_ check: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(5)
        while !check(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        guard check() else { throw AgentBridge.failure("Embedded terminal fixture timed out.") }
    }
    try waitFor { !session.terminal.getBufferAsData().isEmpty && session.terminal.process.running }
    session.terminal.send(txt: "stty -echo; printf 'READY\\n'\r")
    try waitFor { String(decoding: session.terminal.getBufferAsData(), as: UTF8.self).contains("READY\n") }
    session.terminal.send(txt: "printf 'embedded caf\\303\\251\\n'\r")
    func occurrences() -> Int {
        String(decoding: session.terminal.getBufferAsData(), as: UTF8.self).components(separatedBy: "embedded café").count - 1
    }
    try waitFor { occurrences() == 1 }
    session.terminal.sendKeyUp()
    session.terminal.send(txt: "\r")
    try waitFor { occurrences() == 2 }
    let suite = "MacUtils.TerminalTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let terminals = EmbeddedTerminals(defaults: defaults)
    assert(terminals.sessions.isEmpty, "Opening the terminal view must not start a process")
    defaults.set("/tmp", forKey: "terminal.defaultFolder")
    assert(EmbeddedTerminals(defaults: defaults).defaultFolder.path == "/tmp", "Remember the default folder")
    defaults.set("/tmp/nonexistent-\(UUID().uuidString)", forKey: "terminal.defaultFolder")
    assert(terminals.start() == nil && terminals.sessions.isEmpty && terminals.error != nil, "Refuse unavailable folders without launching")
    defaults.set("/tmp", forKey: "terminal.defaultFolder"); terminals.error = nil
    terminals.sessions = [session]; terminals.selection = session.id
    let viewerID = UUID()
    assert(session.viewerID == nil, "Existing sessions stay detached until Open terminal is pressed")
    session.viewerID = viewerID
    for (dark, width, height) in [(false, CGFloat(620), CGFloat(600)), (true, CGFloat(620), CGFloat(600)), (true, CGFloat(420), CGFloat(300))] {
        session.viewerID = viewerID
        let host = NSHostingView(rootView: EmbeddedTerminalsView(terminals: terminals, viewerID: viewerID).padding(20)
            .background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, dark ? .dark : .light))
        host.sizingOptions = []
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.setContentSize(NSSize(width: width, height: height))
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        let terminalRect = session.terminal.convert(session.terminal.bounds, to: host)
        assert(host.bounds.contains(terminalRect), "The terminal must fit inside its host without shifting the controls")
        let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "/tmp/mac-utils-embedded-\(dark ? "dark" : "light")\(width < 600 ? "-compact" : "").png"))
        window.orderOut(nil)
    }
    let otherViewerID = UUID()
    let otherHost = NSHostingView(rootView: EmbeddedTerminalPane(session: session, viewerID: otherViewerID, close: {}))
    let otherWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
    otherWindow.contentView = otherHost
    otherHost.layoutSubtreeIfNeeded()
    RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    assert(session.terminal.window !== otherWindow, "Another view must not take a running terminal automatically")
    session.viewerID = otherViewerID
    RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    assert(session.terminal.window === otherWindow, "Open terminal transfers the single viewer")
    otherWindow.orderOut(nil)
    session.terminal.frame.size = NSSize(width: 640, height: 360)
    session.terminal.send(txt: "exit 0\r")
    try waitFor { !session.running }
    assert(session.status == "Exited (0)")
    print("Embedded PTY checks passed: shell launch, Unicode output, Enter, Up/history, resize and exit")
}

@MainActor
func terminalRenderSelftest() throws {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.regular)
    NSApp.finishLaunching()
    func cpuTime() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
    }
    func measure(_ view: LocalProcessTerminalView, name: String) -> Int {
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        window.center(); window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        view.suspendsRenderingWhenNotVisible = false
        view.feed(text: (0..<24).map { "Row \($0): " + String(repeating: "terminal output ", count: 5) }.joined(separator: "\r\n"))
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        view.resetDiagnostics()
        let cpu = cpuTime(), start = Date()
        for _ in 0..<60 {
            view.setFrameSize(view.frame.size)
            RunLoop.current.run(until: Date().addingTimeInterval(1.0 / 30))
        }
        let percent = 100 * (cpuTime() - cpu) / Date().timeIntervalSince(start)
        let draws = view.diagnostics.renders
        print(String(format: "%@ repeated layout: %.1f%% CPU, %d draws", name, percent, draws))
        view.suspendsRenderingWhenNotVisible = true
        window.orderOut(nil)
        return draws
    }
    let size = NSRect(x: 0, y: 0, width: 620, height: 480)
    let before = measure(LocalProcessTerminalView(frame: size), name: "Original")
    let view = EmbeddedTerminalView(frame: size)
    let after = measure(view, name: "Fixed")
    guard before > 0, after < before else { throw AgentBridge.failure("Redundant terminal redraws weren't reduced.") }
    RunLoop.current.run(until: Date().addingTimeInterval(0.3))
    view.resetDiagnostics()
    RunLoop.current.run(until: Date().addingTimeInterval(0.6))
    guard view.diagnostics.frames <= 2 else { throw AgentBridge.failure("Hidden terminal kept rendering.") }
    print("Redundant redraw check passed; hidden terminal rendering stopped")
}
