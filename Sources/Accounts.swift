import AppKit
import Foundation

// Accounts and usage go through the official CLIs only: no keychain reads, no private web APIs,
// no edits to Claude Code's settings.
//   Sign-in:  `claude auth login --claudeai` / `codex login --device-auth`, run in a hidden PTY;
//             the app shows the link (and Codex's one-time code, or a box for Claude's paste-back code).
//   Usage:    `claude -p /usage` (local command, no model call) and the Codex app-server's
//             `account/rateLimits/read` JSON-RPC.

func findTool(_ name: String) -> String? {
    if let path = ["\(home.path)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
        .map({ "\($0)/\(name)" }).first(where: { FileManager.default.isExecutableFile(atPath: $0) }) { return path }
    if name == "codex", let session = TerminalAgents.read().first(where: { $0.agent == "Codex" }) {
        return TerminalAgents.executable(session.pid)
    }
    return nil
}

/// Runs a CLI and returns its combined output, killing it after `timeout` seconds.
func runTool(_ name: String, _ args: [String], timeout: TimeInterval = 20) -> String? {
    guard let path = findTool(name) else { return nil }
    let p = Process(), pipe = Pipe()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    p.currentDirectoryURL = FileManager.default.temporaryDirectory
    p.standardOutput = pipe
    p.standardError = pipe
    guard (try? p.run()) != nil else { return nil }
    let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    killer.cancel()
    return String(data: data, encoding: .utf8)
}

// MARK: - Claude usage: `claude -p /usage`

/// Flags keep the poll invisible: no saved transcript, no user settings (so no hooks/plugins), no MCP servers.
let claudeUsageArgs = ["-p", "/usage", "--no-session-persistence", "--setting-sources", "", "--strict-mcp-config"]

/// Parses lines like `Current session: 35% used · resets Nov 1 at 12:20pm (America/New_York)`.
func parseClaudeUsage(_ text: String, now: Date = Date()) -> [Limit] {
    let re = try! NSRegularExpression(pattern: #"^\s*(.+?):\s*(\d+(?:\.\d+)?)% used(?:\s*·\s*resets (.+?)(?: \(([^)]+)\))?)?\s*$"#,
                                      options: .anchorsMatchLines)
    return re.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { m in
        func g(_ i: Int) -> String? { Range(m.range(at: i), in: text).map { String(text[$0]) } }
        guard let name = g(1), let pct = g(2).flatMap(Double.init) else { return nil }
        let label: String
        switch name.lowercased() {
        case "current session": label = "5-hour"
        case "current week (all models)", "current week": label = "Weekly"
        default:
            label = name.replacingOccurrences(of: "Current week ", with: "Weekly ")
                .replacingOccurrences(of: "(", with: "· ").replacingOccurrences(of: ")", with: "")
        }
        let resets = g(3).flatMap { parseResetTime($0, tz: g(4), now: now) } ?? .distantFuture
        return Limit(label: label, pct: pct, resetsAt: resets)
    }
}

/// "Nov 1 at 12:20pm", "Nov 5 at 2am", or just "3pm" (today/tomorrow), in the given time zone.
func parseResetTime(_ s: String, tz: String?, now: Date) -> Date? {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = tz.flatMap(TimeZone.init(identifier:)) ?? .current
    f.defaultDate = now
    f.amSymbol = "am"
    f.pmSymbol = "pm"
    let cal = { var c = Calendar(identifier: .gregorian); c.timeZone = f.timeZone; return c }()
    for fmt in ["MMM d 'at' h:mma", "MMM d 'at' ha"] {
        f.dateFormat = fmt
        if var d = f.date(from: s) {
            if d < now.addingTimeInterval(-86400) { d = cal.date(byAdding: .year, value: 1, to: d)! }  // "Jan 2" seen in December
            return d
        }
    }
    for fmt in ["h:mma", "ha"] {
        f.dateFormat = fmt
        if let t = f.date(from: s) {
            let hm = cal.dateComponents([.hour, .minute], from: t)
            var d = cal.date(bySettingHour: hm.hour!, minute: hm.minute!, second: 0, of: now)!
            if d < now { d = cal.date(byAdding: .day, value: 1, to: d)! }
            return d
        }
    }
    return nil
}

func fetchClaudeUsage() -> Usage? {
    guard let status = runTool("claude", ["auth", "status", "--json"], timeout: 5),
          let account = try? JSONSerialization.jsonObject(with: Data(status.utf8)) as? [String: Any],
          account["loggedIn"] as? Bool == true else { return nil }
    guard let out = runTool("claude", claudeUsageArgs, timeout: 30) else { return nil }
    let limits = parseClaudeUsage(out)
    return limits.isEmpty ? nil : Usage(source: "Claude", limits: limits, updated: Date())
}

// MARK: - Codex: app-server JSON-RPC

func windowLabel(_ minutes: Int) -> String {
    switch minutes {
    case 300: return "5-hour"
    case 10080: return "Weekly"
    case 43200: return "Monthly"
    default: return minutes % 1440 == 0 ? "\(minutes / 1440)-day" : "\(minutes / 60)-hour"
    }
}

/// `account/rateLimits/read` result → limits.
func parseCodexLimits(_ result: [String: Any]) -> [Limit] {
    let rl = result["rateLimits"] as? [String: Any] ?? [:]
    return ["primary", "secondary"].compactMap { k in
        guard let w = rl[k] as? [String: Any], let pct = (w["usedPercent"] as? NSNumber)?.doubleValue,
              let mins = (w["windowDurationMins"] as? NSNumber)?.intValue else { return nil }
        let resets = (w["resetsAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) } ?? .distantFuture
        return Limit(label: windowLabel(mins), pct: pct, resetsAt: resets)
    }
}

struct CodexInfo { var signedIn: Bool; var status: String; var usage: Usage? }

/// One short-lived `codex app-server`: initialize, read the account, read rate limits, quit.
func fetchCodex(timeout: TimeInterval = 15) -> CodexInfo? {
    guard let path = findTool("codex") else { return nil }
    let p = Process(), input = Pipe(), output = Pipe()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = ["app-server"]
    p.standardInput = input
    p.standardOutput = output
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return nil }
    let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
    defer { killer.cancel(); if p.isRunning { p.terminate() } }

    // Strictly one request at a time: a rate-limit read sent before the account has loaded
    // fails with "authentication required".
    var buffer = Data(), replies: [Int: [String: Any]] = [:]
    func send(_ m: [String: Any]) {
        input.fileHandleForWriting.write(try! JSONSerialization.data(withJSONObject: m) + Data("\n".utf8))
    }
    func await_(_ id: Int) -> [String: Any]? {
        while replies[id] == nil {
            let chunk = output.fileHandleForReading.availableData
            if chunk.isEmpty { return nil }  // exited or killed by the timeout
            buffer.append(chunk)
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer[..<nl]
                buffer.removeSubrange(...nl)
                if let j = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let rid = j["id"] as? Int { replies[rid] = j }
            }
        }
        return replies[id]
    }
    send(["id": 1, "method": "initialize", "params": ["clientInfo": ["name": "macutils", "title": "Mac Utils", "version": "1.0"]]])
    guard await_(1) != nil else { return nil }
    send(["method": "initialized", "params": [:]])
    send(["id": 2, "method": "account/read", "params": ["refreshToken": false]])
    _ = await_(2)
    if (replies[2]?["result"] as? [String: Any])?["account"] is [String: Any] {
        send(["id": 3, "method": "account/rateLimits/read", "params": [:]])
        _ = await_(3)
    }
    let account = (replies[2]?["result"] as? [String: Any])?["account"] as? [String: Any]
    let signedIn = account != nil
    let plan = (account?["planType"] as? String).map { " · " + $0.capitalized } ?? ""
    let status = signedIn ? "Signed in with \(account?["type"] as? String == "chatgpt" ? "ChatGPT" : "an API key")\(plan)" : "Not signed in"
    let limits = (replies[3]?["result"] as? [String: Any]).map(parseCodexLimits) ?? []
    return CodexInfo(signedIn: signedIn, status: status,
                     usage: limits.isEmpty ? nil : Usage(source: "Codex", limits: limits, updated: Date()))
}

// MARK: - Account status (Settings)

final class AccountStatus: ObservableObject {
    @Published var claude = "Checking…"
    @Published var codex = "Checking…"
    @Published var claudeOK = false
    @Published var codexOK = false

    func refresh() {
        DispatchQueue.global().async {
            var claude = "Claude Code isn't installed", claudeOK = false
            if let out = runTool("claude", ["auth", "status", "--json"]),
               let j = try? JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any] {
                claudeOK = j["loggedIn"] as? Bool ?? false
                let plan = (j["subscriptionType"] as? String).map { " · " + $0.capitalized } ?? ""
                claude = claudeOK ? "Signed in as \(j["email"] as? String ?? "?")\(plan)" : "Not signed in"
            }
            let codexInfo = fetchCodex()
            DispatchQueue.main.async {
                self.claude = claude; self.claudeOK = claudeOK
                self.codex = codexInfo?.status ?? "Codex isn't installed"; self.codexOK = codexInfo?.signedIn ?? false
            }
        }
    }
}

// MARK: - In-app sign-in (the CLI's own login, in a hidden PTY)

final class LoginSession: ObservableObject, Identifiable {
    enum Provider: String { case claude = "Claude", codex = "Codex" }
    enum State: Equatable { case starting, waiting, verifying, connected, failed(String), cancelled }

    let provider: Provider
    @Published var state: State = .starting
    @Published var url: URL?
    @Published var userCode: String?    // Codex one-time code to type on the website
    @Published var needsCode = false     // Claude: the approval page may show a code to paste back
    var onFinish: (() -> Void)?
    var extraEnv: [String: String] = [:]  // tests set BROWSER=/usr/bin/true

    private var process: Process?
    private var master: FileHandle?
    private var output = ""

    init(_ provider: Provider) { self.provider = provider }

    var active: Bool { state == .starting || state == .waiting || state == .verifying }

    func start() {
        let tool = provider == .claude ? "claude" : "codex"
        guard let path = findTool(tool) else { state = .failed("\(provider.rawValue) CLI isn't installed."); return }
        var m: Int32 = 0, s: Int32 = 0
        var size = winsize(ws_row: 48, ws_col: 1000, ws_xpixel: 0, ws_ypixel: 0)  // wide, so links never wrap
        guard openpty(&m, &s, nil, nil, &size) == 0 else { state = .failed("Couldn't start the sign-in."); return }
        let slave = FileHandle(fileDescriptor: s, closeOnDealloc: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = provider == .claude ? ["auth", "login", "--claudeai"] : ["login", "--device-auth"]
        p.currentDirectoryURL = home
        p.environment = ProcessInfo.processInfo.environment.merging(["TERM": "xterm-256color", "NO_COLOR": "1"].merging(extraEnv) { $1 }) { $1 }
        p.standardInput = slave
        p.standardOutput = slave
        p.standardError = slave
        p.terminationHandler = { [weak self] _ in DispatchQueue.main.async { self?.exited() } }
        do { try p.run() } catch { state = .failed("Couldn't start the sign-in: \(error.localizedDescription)"); return }
        try? slave.close()
        process = p
        let mh = FileHandle(fileDescriptor: m, closeOnDealloc: true)
        master = mh
        mh.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            let text = String(decoding: d, as: UTF8.self)
            DispatchQueue.main.async { self?.received(text) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 15 * 60) { [weak self] in
            guard let self, self.active else { return }
            self.finish(.failed("The sign-in expired. Start again."))
        }
    }

    private func received(_ chunk: String) {
        output = String((output + chunk).suffix(65536))
        let clean = output.replacingOccurrences(of: #"\x1B\[[0-9;?]*[A-Za-z]|\x1B\][^\x07]*\x07|\r"#, with: "", options: .regularExpression)
        if url == nil {
            let pattern = provider == .claude ? #"https://\S+/oauth/authorize\?\S+"# : #"https://auth\.openai\.com/\S+"#
            url = clean.range(of: pattern, options: .regularExpression).flatMap { URL(string: String(clean[$0])) }
        }
        if provider == .codex, userCode == nil,
           let r = clean.range(of: #"one-time code[^\n]*\n\s*([A-Z0-9]{3,}(?:-[A-Z0-9]{3,})+)"#, options: .regularExpression) {
            userCode = String(clean[r]).components(separatedBy: .whitespacesAndNewlines).last
        }
        if provider == .claude, clean.localizedCaseInsensitiveContains("paste code") { needsCode = true }
        if state == .starting, url != nil, provider == .claude || userCode != nil { state = .waiting }
    }

    /// Claude: the code shown on the approval page, typed into the waiting CLI.
    func submit(code: String) {
        let c = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !c.isEmpty, let master else { return }
        state = .verifying
        master.write(Data((c + "\r").utf8))
    }

    func cancel() { finish(.cancelled) }

    /// Note: `codex login` deletes the existing Codex login as soon as it starts, so a cancelled
    /// Codex sign-in leaves Codex signed out. The UI confirms before re-signing in and says so after.

    private func exited() {
        guard active else { return }
        state = .verifying
        // The CLI exits once sign-in completes or fails; its own status is the source of truth.
        DispatchQueue.global().async { [provider, output] in
            let ok: Bool
            if provider == .claude {
                let j = runTool("claude", ["auth", "status", "--json"]).flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
                ok = j?["loggedIn"] as? Bool ?? false
            } else {
                ok = fetchCodex()?.signedIn ?? false
            }
            let tail = output.split(separator: "\n").last.map(String.init) ?? ""
            DispatchQueue.main.async { self.finish(ok ? .connected : .failed(tail.isEmpty ? "Sign-in didn't complete." : tail)) }
        }
    }

    private func finish(_ s: State) {
        guard active else { return }
        state = s
        master?.readabilityHandler = nil
        if let p = process, p.isRunning { p.terminate() }
        onFinish?()
    }
}
