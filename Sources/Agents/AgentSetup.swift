import CryptoKit
import Foundation

enum AgentSetup {
    static var executable: URL { AgentBridge.root.appendingPathComponent("bin/agent-bridge") }
    static func command(_ provider: AgentProvider, event: String = "") -> String {
        // Antigravity doesn't name the event in its payload, so its command does.
        "'" + executable.path.replacingOccurrences(of: "'", with: "'\\''") + "' --agent-hook " + provider.rawValue + (provider == .agy ? " " + event : "")
    }
    /// Antigravity's hooks.json: one named hook ("mac-utils") holding every event; tool events wrap handlers in a matcher group.
    static let agyName = "mac-utils"
    static func agyHandlers(_ event: String, in spec: [String: Any]) -> [[String: Any]] {
        let list = spec[event] as? [[String: Any]] ?? []
        return event.hasSuffix("ToolUse") ? list.flatMap { $0["hooks"] as? [[String: Any]] ?? [] } : list
    }
    static func config(at url: URL) throws -> [String: Any] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        let data = try Data(contentsOf: url)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw AgentBridge.failure("\(url.lastPathComponent) must contain a JSON object. Fix it before connecting.") }
        return obj
    }
    static func installed(_ provider: AgentProvider, at url: URL? = nil) -> Bool {
        guard let root = try? config(at: url ?? provider.config) else { return false }
        if provider == .agy {
            guard let spec = root[agyName] as? [String: Any] else { return false }
            return provider.events.allSatisfy { e in agyHandlers(e, in: spec).contains { ($0["command"] as? String) == command(provider, event: e) } }
        }
        guard let hooks = root["hooks"] as? [String: Any] else { return false }
        return provider.events.allSatisfy { event in
            (hooks[event] as? [[String: Any]] ?? []).contains { group in
                (group["hooks"] as? [[String: Any]] ?? []).contains { ($0["command"] as? String) == command(provider) }
            }
        }
    }
    static func merged(_ root: [String: Any], provider: AgentProvider, connect: Bool) throws -> [String: Any] {
        var root = root
        if provider == .agy {
            if let value = root[agyName], !(value is [String: Any]) { throw AgentBridge.failure("hooks.json has a \"\(agyName)\" entry that isn't ours. Existing settings were left unchanged.") }
            root[agyName] = connect ? Dictionary(uniqueKeysWithValues: provider.events.map { e -> (String, Any) in
                let handler: [String: Any] = ["type": "command", "command": command(provider, event: e), "timeout": 5]
                return (e, e.hasSuffix("ToolUse") ? [["matcher": "*", "hooks": [handler]]] : [handler])
            }) : nil
            return root
        }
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
                // SessionEnd must finish quickly; requests wait 15 s, then fall back to the CLI.
                let seconds = event == "SessionEnd" || event == "Interrupt" ? 3 : 20
                groups.append(["hooks": [["type": "command", "command": command(provider), "timeout": seconds]]])
            }
            if groups.isEmpty { hooks.removeValue(forKey: event) } else { hooks[event] = groups }
        }
        root["hooks"] = hooks
        return root
    }
    /// Replace stale hook code on launch without changing CLI settings or reconnecting.
    static func refreshExecutable(source: URL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL,
                                  destination: URL = executable) throws {
        guard source.path != destination.path else { throw AgentBridge.failure("Connect agents from the Mac Utils app.") }
        let data = try Data(contentsOf: source, options: .mappedIfSafe)
        // The copy gets re-signed (below), so "unchanged" means the recorded source hash matches.
        let stamp = destination.appendingPathExtension("source"), hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        if (try? String(contentsOf: stamp, encoding: .utf8)) == hash,
           FileManager.default.isExecutableFile(atPath: destination.path) { return }
        try AgentBridge.prepare(destination.deletingLastPathComponent())
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o700]) else {
            throw AgentBridge.failure("Couldn't refresh the hook executable. Retry launching Mac Utils.")
        }
        // Mach-O 64 / fat magic as read little-endian. A hardened-runtime binary outside its bundle fails its signature (the seal names the bundle's Info.plist) and is killed; ad-hoc re-sign the copy.
        if [0xfeedfacf, 0xbebafeca].contains(data.prefix(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }) {
            let sign = Process()
            sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            sign.arguments = ["--force", "--sign", "-", "--identifier", "com.jameshou.macutils.agent-bridge", temporary.path]
            sign.standardError = FileHandle.nullDevice
            try sign.run(); sign.waitUntilExit()
            guard sign.terminationStatus == 0 else { throw AgentBridge.failure("Couldn't sign the hook executable. Retry launching Mac Utils.") }
        }
        guard rename(temporary.path, destination.path) == 0 else { throw AgentBridge.failure("Couldn't refresh the hook executable. Retry launching Mac Utils.") }
        try hash.write(to: stamp, atomically: true, encoding: .utf8)
    }
    static func set(_ provider: AgentProvider, connect: Bool, at url: URL? = nil, copyExecutable: Bool = true) throws {
        let url = url ?? provider.config
        let original = try config(at: url)
        let updated = try merged(original, provider: provider, connect: connect)
        if connect && copyExecutable {
            try refreshExecutable()
        }
        let data = try JSONSerialization.data(withJSONObject: updated, options: [.prettyPrinted, .sortedKeys])
        // Refuse an intervening edit instead of replacing another tool's changes.
        let current = try config(at: url)
        guard NSDictionary(dictionary: current).isEqual(to: original) else { throw AgentBridge.failure("Settings changed during setup. Retry connecting.") }
        if FileManager.default.fileExists(atPath: url.path) {
            let backup = url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + ".mac-utils.bak")  // one backup, replaced each time
            try AgentBridge.write(Data(contentsOf: url), to: backup)
        }
        try AgentBridge.write(data, to: url)
    }
}
