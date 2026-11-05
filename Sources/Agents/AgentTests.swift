import Foundation

func agentSelftests() {
    let previous = ProcessInfo.processInfo.environment["MACUTILS_AGENT_DIR"]
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mac-utils-agents-test-\(UUID().uuidString)")
    setenv("MACUTILS_AGENT_DIR", dir.path, 1)
    defer {
        try? FileManager.default.removeItem(at: dir)
        if let previous { setenv("MACUTILS_AGENT_DIR", previous, 1) } else { unsetenv("MACUTILS_AGENT_DIR") }
    }
    do {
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
        let hit = NSRect(x: 400, y: 700, width: 300, height: 110)
        let hover = islandHoverRect(hitRect: hit, screenTop: 800, expanded: false)
        assert(hover.contains(NSPoint(x: 500, y: 800)) && hover.contains(NSPoint(x: 500, y: 795)))
        assert(!hover.contains(NSPoint(x: 500, y: 793)) && !hover.contains(NSPoint(x: 300, y: 800)))
        assert(islandHoverRect(hitRect: hit, screenTop: 800, expanded: true) == hit, "Expanded island remains interactive below the trigger strip")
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
        for n in 0..<45 {
            _ = try AgentBridge.update(provider: .claude, input: traversal, pid: getpid(), summary: "Event \(n)")
        }
        assert(AgentBridge.records().first?.history.count == 40)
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
        let gemini = AgentRequest(sessionID: "gemini:x", provider: .gemini, hookPID: getpid(), event: "BeforeTool", tool: "read_file", input: "{}")
        do { _ = try AgentBridge.decision(gemini, allow: true); assertionFailure("Unsupported approval must fail") } catch { }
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
        assert(IslandModule.defaults.first == .claude)
        assert(SettingsPage.groups.first?.pages.first == .agents)
        assert(islandActivity(hasTrack: true, lastPlaying: .now, now: .now, claudeBusy: 2, awake: true,
                              showMusic: true, showClaude: true, showAwake: true, agentsWaiting: 1) == .agentsWaiting(1))
        assert(islandActivity(hasTrack: true, lastPlaying: .now, now: .now, claudeBusy: 2, awake: true,
                              showMusic: true, showClaude: true, showAwake: true) == .claude(2))
        let voiceSetting = Prefs.d.object(forKey: "dictation.enabled")
        Prefs.d.set(false, forKey: "dictation.enabled")
        Dictation.shared.start()
        assert(Dictation.shared.phase == nil, "Disabled voice typing cannot start microphone capture")
        if let voiceSetting { Prefs.d.set(voiceSetting, forKey: "dictation.enabled") }
        else { Prefs.d.removeObject(forKey: "dictation.enabled") }
        print("agent selftests ok: setup preservation, permissions, lifecycle, history, questions, decisions, expiry, defaults")
    } catch { fatalError("Agent selftest failed: \(error)") }
}
