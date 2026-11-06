import AppKit
import SwiftUI

/// Deterministic UI fixtures; no hook installation, CLI calls, microphone, or preference changes.
func agentPreview(directory: String) {
    _ = NSApplication.shared
    let dir = URL(fileURLWithPath: directory)
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let hub = AgentHub.shared
    hub.frozen = true
    ClaudeStore.shared.frozen = true
    ClaudeStore.shared.loading = false
    ClaudeStore.shared.usage = [
        Usage(source: "Claude", limits: [Limit(label: "5-hour", pct: 37, resetsAt: Date().addingTimeInterval(9300)), Limit(label: "Weekly", pct: 18, resetsAt: Date().addingTimeInterval(234000))], updated: .now),
        Usage(source: "Codex", limits: [Limit(label: "5-hour", pct: 56, resetsAt: Date().addingTimeInterval(4400)), Limit(label: "Weekly", pct: 13, resetsAt: Date().addingTimeInterval(310000))], updated: .now)
    ]
    func shot<V: View>(_ content: V, _ name: String, dark: Bool, width: CGFloat = 900, height: CGFloat = 660) {
        let host = NSHostingView(rootView: content)
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.contentView = host
        window.setContentSize(NSSize(width: width, height: height))
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: rep)
        try! rep.representation(using: .png, properties: [:])!.write(to: dir.appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
        window.orderOut(nil)
    }
    for dark in [false, true] {
        let files = FileTools.shared
        files.files = []; files.error = nil; files.message = ""; files.output = nil
        shot(FileToolsView().background(Color(nsColor: .windowBackgroundColor)), "files-empty", dark: dark, width: 760, height: 570)
        files.files = [URL(fileURLWithPath: "/tmp/Invoice November.pdf"), URL(fileURLWithPath: "/tmp/Design reference with a long descriptive filename for testing truncation.pdf")]
        files.format = .png; files.destination = URL(fileURLWithPath: "/tmp/Exports")
        shot(FileToolsView().background(Color(nsColor: .windowBackgroundColor)), "files-ready", dark: dark, width: 760, height: 570)
        files.error = "Invoice November.pdf is locked or restricts copying. Use an authorized, unlocked copy."
        shot(FileToolsView().background(Color(nsColor: .windowBackgroundColor)), "files-error", dark: dark, width: 760, height: 570)
        files.error = nil; files.message = "Exported 2 files. Originals unchanged."; files.output = URL(fileURLWithPath: "/tmp/Exports/Mac Utils Export Preview")
        shot(FileToolsView().background(Color(nsColor: .windowBackgroundColor)), "files-success", dark: dark, width: 760, height: 570)
        hub.records = []; hub.requests = []
        shot(AgentWorkspace().background(Color(nsColor: .windowBackgroundColor)), "agents-empty", dark: dark)
        shot(AgentWorkspace(tab: "Connections").background(Color(nsColor: .windowBackgroundColor)), "agents-connections", dark: dark)
        hub.records = [
            AgentRecord(id: "claude:preview", provider: .claude, pid: getpid(), cwd: "/Users/jake/Projects/mac-utils", status: "waiting", summary: "Needs you: Bash", history: [
                AgentActivity(title: "UserPromptSubmit", detail: "Fix the clipboard shortcut and verify the native build."),
                AgentActivity(title: "PreToolUse: Edit", detail: "Sources/Clipboard.swift"),
                AgentActivity(title: "PermissionRequest: Bash", detail: "swift test --filter ClipboardTests")]),
            AgentRecord(id: "codex:preview", provider: .codex, pid: getpid(), cwd: "/Users/jake/Projects/novix/backend", status: "busy", summary: "Running validation"),
            AgentRecord(id: "gemini:preview", provider: .gemini, pid: getpid(), cwd: "/Users/jake/Projects/a-project-with-a-long-name-for-testing-session-truncation", status: "idle", summary: "Ready")
        ]
        hub.requests = [AgentRequest(sessionID: "claude:preview", provider: .claude, hookPID: getpid(), event: "PermissionRequest", tool: "Bash", input: "{\n  \"command\": \"swift test --filter ClipboardTests\",\n  \"description\": \"Verify clipboard shortcuts\"\n}")]
        hub.selection = "claude:preview"
        shot(AgentWorkspace().background(Color(nsColor: .windowBackgroundColor)), "agents-request", dark: dark)
        shot(IslandAgents().padding(20).frame(width: 460, height: 320).background(.black).environment(\.colorScheme, .dark), "agents-notch", dark: true)
        hub.requests = [AgentRequest(sessionID: "claude:preview", provider: .claude, hookPID: getpid(), event: "PreToolUse", tool: "AskUserQuestion", input: """
        {"questions":[{"question":"Which release channel should receive this build?","options":[{"label":"Preview","description":"Try it locally first"},{"label":"Stable","description":"Use the current release"}],"multiSelect":false}]}
        """)]
        shot(AgentWorkspace().background(Color(nsColor: .windowBackgroundColor)), "agents-question", dark: dark)
        hub.requests = [AgentRequest(sessionID: "claude:preview", provider: .claude, hookPID: getpid(), event: "PreToolUse", tool: "ExitPlanMode", input: "{\"plan\":\"# Clipboard shortcut fix\\n\\n## Change\\nKeep the existing key binding and release the event listener when disabled.\\n\\n## Verify\\n- Run the native build\\n- Check the shortcut while another app is focused\\n\\n```swift\\nguard enabled else { return }\\n```\"}")]
        shot(AgentWorkspace().background(Color(nsColor: .windowBackgroundColor)), "agents-plan", dark: dark)
        let session = Session(id: "terminal:preview", pid: getpid(), name: "mac-utils", cwd: "/Users/jake/Projects/mac-utils", account: "Codex", status: "running", waitingFor: nil, since: .now, agent: "Codex", terminalTTY: "/dev/ttys003")
        let console = TerminalConsole(session: session, output: "Codex\n\n› Fix the clipboard shortcut and check the native build.\n\n• Updated Sources/Clipboard.swift\n• Build passed. Ready for your next prompt.\n")
        console.frozen = true
        console.draft = "Please check the empty-state layout as well."
        shot(VStack(alignment: .leading, spacing: 12) {
            AccountUsageView(compact: true)
            Divider()
            TerminalConsoleView(console: console)
        }.padding(20).frame(width: 460, height: 600).background(dark ? Color.black : Color(nsColor: .windowBackgroundColor)), "agents-terminal", dark: dark)
    }
    print("Agent previews: \(dir.path)")
}
