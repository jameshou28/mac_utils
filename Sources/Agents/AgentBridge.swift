import AppKit
import CryptoKit
import Darwin
import Foundation

enum AgentProvider: String, CaseIterable, Codable, Identifiable {
    case claude, codex, agy
    var id: String { rawValue }
    var title: String { switch self { case .claude: "Claude Code"; case .codex: "Codex"; case .agy: "Antigravity" } }
    var config: URL {
        let env = ProcessInfo.processInfo.environment
        switch self {
        case .claude: return URL(fileURLWithPath: env["CLAUDE_CONFIG_DIR"] ?? home.appendingPathComponent(".claude").path).appendingPathComponent("settings.json")
        case .codex: return URL(fileURLWithPath: env["CODEX_HOME"] ?? home.appendingPathComponent(".codex").path).appendingPathComponent("hooks.json")
        case .agy: return home.appendingPathComponent(".gemini/config/hooks.json")
        }
    }
    var events: [String] {
        switch self {
        case .claude: return ["SessionStart", "SessionEnd", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PostToolUseFailure", "PermissionRequest", "Notification", "Stop"]
        case .codex: return ["SessionStart", "SessionEnd", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PermissionRequest", "Stop", "Interrupt"]
        // Antigravity has no session-end or permission events; dead or day-old records are cleaned up instead.
        case .agy: return ["SessionStart", "PreInvocation", "PostToolUse", "Stop"]
        }
    }
}

struct AgentActivity: Codable, Identifiable, Equatable {
    var id = UUID().uuidString
    var date = Date()
    var title: String
    var detail: String
}

struct AgentRecord: Codable, Equatable {
    var id: String
    var provider: AgentProvider
    var pid: Int32
    var cwd: String
    var updated = Date()
    var status = "idle"
    var summary = "Ready"
    var terminalID: String?
    var terminalTTY: String?
    var history: [AgentActivity] = []
    var session: Session {
        Session(id: id, pid: pid, name: URL(fileURLWithPath: cwd).lastPathComponent, cwd: cwd,
                account: provider.title, status: status, waitingFor: status == "waiting" ? summary : nil,
                since: updated, agent: provider.title)
    }
}

struct AgentQuestion: Codable, Equatable {
    struct Option: Codable, Equatable { var label: String; var description: String? }
    var question: String
    var options: [Option]
    var multiSelect: Bool?
}

struct AgentRequest: Codable, Identifiable, Equatable {
    var id = UUID().uuidString
    var sessionID: String
    var provider: AgentProvider
    var hookPID: Int32
    var event: String
    var tool: String
    var input: String
    var created = Date()
    var expires = Date().addingTimeInterval(15)  // then the CLI shows its own prompt
    var questions: [AgentQuestion] {
        guard provider == .claude, tool == "AskUserQuestion",
              let data = input.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let q = obj["questions"], let d = try? JSONSerialization.data(withJSONObject: q) else { return [] }
        return (try? JSONDecoder().decode([AgentQuestion].self, from: d)) ?? []
    }
    var plan: String? {
        guard tool == "ExitPlanMode", let data = input.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj["plan"] as? String
    }
    var pending: Bool {
        UUID(uuidString: id) != nil && hookPID > 1 && expires > Date() && expires.timeIntervalSince(created) <= 20 &&
        alive(hookPID) && !FileManager.default.fileExists(atPath: AgentBridge.responseURL(id).path)
    }
}

enum AgentBridge {
    static var root: URL {
        ProcessInfo.processInfo.environment["MACUTILS_AGENT_DIR"].map { URL(fileURLWithPath: $0) }
        ?? home.appendingPathComponent("Library/Application Support/Mac Utils/Agents")
    }
    static func prepare(_ dir: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let attrs = try FileManager.default.attributesOfItem(atPath: dir.path)
        guard attrs[.type] as? FileAttributeType == .typeDirectory,
              (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == getuid() else { throw failure("Agent storage must be a directory owned by your account.") }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
    }
    static func failure(_ text: String) -> NSError { NSError(domain: "MacUtils.Agents", code: 1, userInfo: [NSLocalizedDescriptionKey: text]) }
    static func key(_ id: String) -> String { SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined() }
    static func recordURL(_ id: String) -> URL { root.appendingPathComponent("sessions/\(key(id)).json") }
    static func requestURL(_ id: String) -> URL { root.appendingPathComponent("requests/\(id).json") }
    static func responseURL(_ id: String) -> URL { root.appendingPathComponent("responses/\(id).json") }

    /// Set permissions before rename so commands and prompts are never briefly world-readable.
    static func write(_ data: Data, to url: URL) throws {
        try prepare(url.deletingLastPathComponent())
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard FileManager.default.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else { throw failure("Couldn't save agent data.") }
        guard rename(tmp.path, url.path) == 0 else { throw failure("Couldn't replace \(url.lastPathComponent): \(String(cString: strerror(errno)))") }
    }
    static func save<T: Encodable>(_ value: T, to url: URL) throws { try write(JSONEncoder().encode(value), to: url) }
    static func load<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let d = try? Data(contentsOf: url), d.count <= 2_000_000 else { return nil }
        return try? JSONDecoder().decode(type, from: d)
    }
    static func files(_ name: String) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: root.appendingPathComponent(name), includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "json" }
    }
    /// Live sessions. Dead or day-old records (prompts and commands included) are deleted, not just hidden.
    static func records() -> [AgentRecord] {
        files("sessions").compactMap { url in
            guard let record = load(AgentRecord.self, from: url) else { return nil }
            if alive(record.pid) && Date().timeIntervalSince(record.updated) < 86400 { return record }
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(atPath: url.path + ".lock")
            return nil
        }
    }
    static func tty(_ pid: Int32) -> String {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-p", String(pid), "-o", "tty="]
        p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let value = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.hasPrefix("ttys") ? "/dev/" + value : ""
    }
    static var appAvailable: Bool {
        guard let info = json(root.appendingPathComponent("listener.json")), let pid = info["pid"] as? Int,
              let time = info["time"] as? Double else { return false }
        let age = Date().timeIntervalSince1970 - time
        return pid > 1 && alive(Int32(clamping: pid)) && age >= 0 && age < 5
    }

    static func status(event: String, notification: String?) -> String {
        switch event {
        case "PermissionRequest", "Question": return "waiting"
        case "Notification": return ["permission_prompt", "idle_prompt"].contains(notification ?? "") ? "waiting" : "idle"
        case "SessionStart", "SessionEnd", "Stop", "Interrupt": return "idle"
        default: return "busy"
        }
    }

    static func update(provider: AgentProvider, input: [String: Any], pid: Int32, summary: String? = nil) throws -> AgentRecord {
        guard let sid = input["session_id"] as? String, !sid.isEmpty, sid.utf8.count < 512,
              let event = input["hook_event_name"] as? String, provider.events.contains(event) else { throw failure("Unrecognized agent event.") }
        let id = provider.rawValue + ":" + sid
        let url = recordURL(id)
        try prepare(url.deletingLastPathComponent())
        let lock = open(url.path + ".lock", O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw failure("Couldn't lock agent session.") }
        defer { flock(lock, LOCK_UN); close(lock) }
        guard flock(lock, LOCK_EX) == 0 else { throw failure("Couldn't lock agent session.") }
        var record = load(AgentRecord.self, from: url) ?? AgentRecord(id: id, provider: provider, pid: pid, cwd: input["cwd"] as? String ?? "")
        record.pid = pid
        if let cwd = input["cwd"] as? String { record.cwd = String(cwd.prefix(4096)) }
        record.updated = Date()
        record.status = status(event: event, notification: input["notification_type"] as? String)
        if summary?.hasPrefix("Needs you:") == true || summary?.hasPrefix("Continue in terminal:") == true { record.status = "waiting" }
        let tool = input["tool_name"] as? String
        record.summary = summary ?? tool ?? (input["message"] as? String) ?? (input["prompt"] as? String) ?? event
        record.summary = String(record.summary.prefix(240))
        record.terminalID = ProcessInfo.processInfo.environment["ITERM_SESSION_ID"]?.components(separatedBy: ":").last ?? record.terminalID
        if record.terminalTTY == nil { record.terminalTTY = tty(pid) }
        let details = (input["tool_input"] as? [String: Any]) ?? [:]
        let text = ["command", "file_path", "path", "prompt", "plan"].compactMap { details[$0] as? String }.first ?? record.summary
        record.history.append(AgentActivity(title: summary ?? (tool.map { "\(event): \($0)" } ?? event), detail: String(text.prefix(12000))))
        record.history = Array(record.history.suffix(40))
        if event == "SessionEnd" { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(atPath: url.path + ".lock") }
        else { try save(record, to: url) }
        return record
    }

    static func decision(_ request: AgentRequest, allow: Bool, answers: [String: String] = [:], feedback: String = "") throws -> Data {
        guard request.provider != .agy else { throw failure("Antigravity decisions stay in its terminal.") }
        if request.event == "PermissionRequest" {
            let decision: [String: Any] = allow ? ["behavior": "allow"] : ["behavior": "deny", "message": feedback.isEmpty ? "Denied in Mac Utils." : feedback]
            return try JSONSerialization.data(withJSONObject: ["hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": decision]])
        }
        guard request.provider == .claude, request.event == "PreToolUse", ["AskUserQuestion", "ExitPlanMode"].contains(request.tool),
              let d = request.input.data(using: .utf8), var original = try JSONSerialization.jsonObject(with: d) as? [String: Any] else { throw failure("Unsupported request.") }
        if allow {
            if request.tool == "AskUserQuestion", request.questions.isEmpty { throw failure("Question details are missing. Answer in the terminal.") }
            if request.tool == "ExitPlanMode", request.plan?.isEmpty != false { throw failure("Plan text is missing. Review it in the terminal.") }
            guard request.questions.allSatisfy({ !(answers[$0.question] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { throw failure("Answer each question first.") }
            if request.tool == "AskUserQuestion" { original["answers"] = answers }
            return try JSONSerialization.data(withJSONObject: ["hookSpecificOutput": ["hookEventName": "PreToolUse", "permissionDecision": "allow", "updatedInput": original]])
        }
        return try JSONSerialization.data(withJSONObject: ["hookSpecificOutput": ["hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": feedback.isEmpty ? "Please revise the plan or question." : feedback]])
    }

    /// Runs before NSApplication is created. No server, extra runtime, keystroke injection, or network listener.
    /// Antigravity's payload is camelCase with no event name (it comes from the hook's command line): map it to the Claude/Codex shape.
    static func normalized(_ input: [String: Any], provider: AgentProvider, event: String?) -> [String: Any] {
        guard provider == .agy else { return input }
        var out = input
        out["hook_event_name"] = event
        out["session_id"] = input["conversationId"]
        out["cwd"] = (input["workspacePaths"] as? [String])?.first
        out["prompt"] = input["lastUserInput"]
        if let call = input["toolCall"] as? [String: Any] {
            out["tool_name"] = call["name"]
            let args = call["args"] as? [String: Any] ?? [:]
            out["tool_input"] = ["command": args["CommandLine"], "file_path": args["Path"] ?? args["AbsolutePath"] ?? args["TargetFile"]].compactMapValues { $0 }
        }
        return out
    }

    static func runHook(_ provider: AgentProvider, event: String? = nil) {
        if provider == .agy { FileHandle.standardOutput.write(Data("{}".utf8)) }  // Antigravity reads a JSON object; {} changes nothing
        do {
            var data = Data()
            while data.count <= 1_000_000 {
                guard let chunk = try FileHandle.standardInput.read(upToCount: min(65_536, 1_000_001 - data.count)), !chunk.isEmpty else { break }
                data.append(chunk)
            }
            guard data.count <= 1_000_000, let raw = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            let input = normalized(raw, provider: provider, event: event)
            var pid = getppid()
            // Hooks run under a shell: find the actual CLI process, rather than retaining a short-lived shell pid.
            for _ in 0..<12 where pid > 1 {
                var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
                proc_pidpath(pid, &path, UInt32(path.count))
                let name = URL(fileURLWithPath: String(cString: path)).lastPathComponent.lowercased()
                if name.contains(provider.rawValue) { break }
                let next = parentPid(pid)
                if next <= 1 { break }
                pid = next
            }
            let record = try update(provider: provider, input: input, pid: pid)
            let event = input["hook_event_name"] as? String ?? ""
            let tool = input["tool_name"] as? String ?? "Tool"
            let interactive = provider != .agy && (event == "PermissionRequest" || (provider == .claude && event == "PreToolUse" && ["AskUserQuestion", "ExitPlanMode"].contains(tool)))
            guard interactive, appAvailable else { return }
            let inputJSON = try JSONSerialization.data(withJSONObject: input["tool_input"] as? [String: Any] ?? [:], options: [.prettyPrinted, .sortedKeys])
            let request = AgentRequest(sessionID: record.id, provider: provider, hookPID: getpid(), event: event, tool: tool, input: String(decoding: inputJSON, as: UTF8.self))
            if tool == "AskUserQuestion", request.questions.isEmpty { return }
            try save(request, to: requestURL(request.id))
            defer {
                try? FileManager.default.removeItem(at: requestURL(request.id))
                try? FileManager.default.removeItem(at: responseURL(request.id))
            }
            _ = try update(provider: provider, input: input, pid: pid, summary: "Needs you: \(tool)")
            while Date() < request.expires && appAvailable {
                if let response = try? Data(contentsOf: responseURL(request.id)) {
                    FileHandle.standardOutput.write(response)
                    _ = try update(provider: provider, input: input.merging(["hook_event_name": "PostToolUse"], uniquingKeysWith: { _, b in b }), pid: pid, summary: "Response sent: \(tool)")
                    return
                }
                usleep(100_000)
            }
            _ = try update(provider: provider, input: input, pid: pid, summary: "Continue in terminal: \(tool)")
        } catch {
            // A broken integration must leave the CLI's native permission prompt in charge.
            FileHandle.standardError.write(Data("Mac Utils: \(error.localizedDescription)\n".utf8))
        }
    }
}
