import Foundation

// Claude Code hands its statusline command a JSON blob that includes `rate_limits` (5-hour + weekly).
// Usage sync points the statusline at `MenubarAI --statusline <configDir> <original>`: it saves
// rate_limits to <configDir>/usage/latest.json, then runs the user's original statusline so it
// still shows. The original command rides along base64-encoded, so removal restores it exactly.

enum UsageSync {
    enum State: Equatable { case ours, external, off }

    static func settingsURL(_ dir: URL) -> URL { dir.appendingPathComponent("settings.json") }

    static func command(_ dir: URL) -> String? {
        ((json(settingsURL(dir))?["statusLine"] as? [String: Any])?["command"]) as? String
    }

    static func state(_ dir: URL) -> State {
        if command(dir)?.contains("--statusline") == true { return .ours }
        // Something else (e.g. a custom statusline script) already writes the usage file: leave it alone.
        return FileManager.default.fileExists(atPath: dir.appendingPathComponent("usage/latest.json").path) ? .external : .off
    }

    static func install(_ dir: URL, exe: String) throws {
        var settings = json(settingsURL(dir)) ?? [:]
        var line = settings["statusLine"] as? [String: Any] ?? [:]
        let original = line["command"] as? String ?? ""
        guard !original.contains("--statusline") else { return }
        let b64 = Data(original.utf8).base64EncodedString()
        line["type"] = "command"
        line["command"] = "'\(exe)' --statusline '\(dir.path)' \(b64.isEmpty ? "-" : b64)"
        settings["statusLine"] = line
        try write(settings, to: dir)
    }

    static func remove(_ dir: URL) throws {
        guard var settings = json(settingsURL(dir)), var line = settings["statusLine"] as? [String: Any],
              let cmd = line["command"] as? String, cmd.contains("--statusline") else { return }
        let original = cmd.split(separator: " ").last.flatMap { Data(base64Encoded: String($0)) }
            .flatMap { String(data: $0, encoding: .utf8) } ?? ""
        if original.isEmpty { settings["statusLine"] = nil } else { line["command"] = original; settings["statusLine"] = line }
        try write(settings, to: dir)
    }

    static func write(_ settings: [String: Any], to dir: URL) throws {
        let url = settingsURL(dir)
        if FileManager.default.fileExists(atPath: url.path) {  // one backup before the first edit
            let bak = dir.appendingPathComponent("settings.json.bak-menubarai")
            if !FileManager.default.fileExists(atPath: bak.path) { try FileManager.default.copyItem(at: url, to: bak) }
        }
        let data = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .withoutEscapingSlashes])
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    /// `MenubarAI --statusline <configDir> <base64 original|->`, run by Claude Code.
    static func runHelper(_ args: [String]) -> Int32 {
        guard args.count >= 2 else { return 1 }
        let dir = URL(fileURLWithPath: args[0])
        let input = FileHandle.standardInput.readDataToEndOfFile()
        if let j = try? JSONSerialization.jsonObject(with: input) as? [String: Any], let rl = j["rate_limits"],
           let out = try? JSONSerialization.data(withJSONObject: ["ts": Int(Date().timeIntervalSince1970), "rate_limits": rl]) {
            let usage = dir.appendingPathComponent("usage")
            try? FileManager.default.createDirectory(at: usage, withIntermediateDirectories: true)
            try? out.write(to: usage.appendingPathComponent("latest.json"), options: .atomic)
        }
        guard let original = Data(base64Encoded: args[1]).flatMap({ String(data: $0, encoding: .utf8) }), !original.isEmpty else {
            return 0  // no original statusline: print nothing
        }
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", original]
        p.standardInput = pipe  // stdout/stderr inherit, so Claude Code sees the original's output
        guard (try? p.run()) != nil else { return 1 }
        pipe.fileHandleForWriting.write(input)
        try? pipe.fileHandleForWriting.close()
        p.waitUntilExit()
        return p.terminationStatus
    }
}
