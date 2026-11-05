import Foundation

enum AgentSetup {
    static var executable: URL { AgentBridge.root.appendingPathComponent("bin/agent-bridge") }
    static func command(_ provider: AgentProvider) -> String {
        "'" + executable.path.replacingOccurrences(of: "'", with: "'\\''") + "' --agent-hook " + provider.rawValue
    }
    static func config(at url: URL) throws -> [String: Any] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        let data = try Data(contentsOf: url)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw AgentBridge.failure("\(url.lastPathComponent) must contain a JSON object. Fix it before connecting.") }
        return obj
    }
    static func installed(_ provider: AgentProvider, at url: URL? = nil) -> Bool {
        guard let root = try? config(at: url ?? provider.config), let hooks = root["hooks"] as? [String: Any] else { return false }
        return provider.events.allSatisfy { event in
            (hooks[event] as? [[String: Any]] ?? []).contains { group in
                (group["hooks"] as? [[String: Any]] ?? []).contains { ($0["command"] as? String) == command(provider) }
            }
        }
    }
    static func merged(_ root: [String: Any], provider: AgentProvider, connect: Bool) throws -> [String: Any] {
        var root = root
        if let value = root["hooks"], !(value is [String: Any]) { throw AgentBridge.failure("The hooks section isn't a JSON object. Existing settings were left unchanged.") }
        var hooks = root["hooks"] as? [String: Any] ?? [:]
        for event in provider.events {
            if let value = hooks[event], !(value is [[String: Any]]) { throw AgentBridge.failure("The \(event) hooks aren't a list. Existing settings were left unchanged.") }
            var groups: [[String: Any]] = []
            for var group in hooks[event] as? [[String: Any]] ?? [] {
                guard let handlers = group["hooks"] as? [[String: Any]] else { throw AgentBridge.failure("A \(event) hook is malformed. Existing settings were left unchanged.") }
                let kept = handlers.filter { ($0["command"] as? String) != command(provider) }
                if kept.count == handlers.count { groups.append(group) }
                else if !kept.isEmpty { group["hooks"] = kept; groups.append(group) }
            }
            if connect {
                // Gemini uses milliseconds; Claude and Codex use seconds. SessionEnd must finish quickly.
                let seconds = event == "SessionEnd" || event == "Interrupt" ? 3 : 130
                var handler: [String: Any] = ["type": "command", "command": command(provider), "timeout": provider == .gemini ? seconds * 1000 : seconds]
                if provider == .gemini { handler["name"] = "mac-utils-" + event.lowercased() }
                groups.append(["hooks": [handler]])
            }
            if groups.isEmpty { hooks.removeValue(forKey: event) } else { hooks[event] = groups }
        }
        root["hooks"] = hooks
        return root
    }
    static func set(_ provider: AgentProvider, connect: Bool, at url: URL? = nil, copyExecutable: Bool = true) throws {
        let url = url ?? provider.config
        let original = try config(at: url)
        let updated = try merged(original, provider: provider, connect: connect)
        if connect && copyExecutable {
            let source = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
            guard source.path != executable.path else { throw AgentBridge.failure("Connect agents from the Mac Utils app.") }
            try AgentBridge.write(Data(contentsOf: source), to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        }
        let data = try JSONSerialization.data(withJSONObject: updated, options: [.prettyPrinted, .sortedKeys])
        // Refuse an intervening edit instead of replacing another tool's changes.
        let current = try config(at: url)
        guard NSDictionary(dictionary: current).isEqual(to: original) else { throw AgentBridge.failure("Settings changed during setup. Retry connecting.") }
        if FileManager.default.fileExists(atPath: url.path) {
            let backup = url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + ".mac-utils-\(UUID().uuidString).bak")
            try AgentBridge.write(Data(contentsOf: url), to: backup)
        }
        try AgentBridge.write(data, to: url)
    }
}
