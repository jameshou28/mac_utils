import AppKit
import Security

/// Self-update from GitHub Releases (same idea as Vorssaint's UpdateService, no framework):
/// check `releases/latest` at launch and hourly; a newer tag with a `.zip` asset → prompt;
/// Update downloads it, checks the new bundle is signed by the same identity as this one,
/// then a detached shell swaps it in after we quit and relaunches it.
/// Publish with `./release.sh <version>`.
@MainActor final class Updater: ObservableObject {
    static let shared = Updater()
    struct Release: Equatable { var version: String, notes: String, zip: URL, bytes: Int }
    @Published private(set) var available: Release?
    @Published private(set) var status = ""  // shown in Settings: "Checking…", "Up to date", errors
    private var timer: Timer?, prompted: String?

    /// nil for `swift run` / selftest builds (no Info.plist): those never update.
    nonisolated static var current: String? { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String }
    nonisolated static var feed: URL {
        URL(string: ProcessInfo.processInfo.environment["MACUTILS_UPDATE_URL"]
            ?? "https://api.github.com/repos/jameshou28/mac_utils/releases/latest")!
    }
    nonisolated static func isNewer(_ tag: String, than current: String) -> Bool {
        tag.trimmingCharacters(in: CharacterSet(charactersIn: "vV")).compare(current, options: .numeric) == .orderedDescending
    }

    func start() {
        guard Self.current != nil, timer == nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { self.check(manual: false) }
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { _ in Task { @MainActor in Updater.shared.check(manual: false) } }
        timer?.tolerance = 300
    }

    func check(manual: Bool) {
        guard let current = Self.current else { status = "Development build"; return }
        status = "Checking…"
        Task {
            do {
                available = try await Self.latest(newerThan: current)
                status = available.map { "Version \($0.version) is available" } ?? "Up to date"
                // during a Focus, wait: the hourly check offers it again afterwards
                if let r = available, manual || (prompted != r.version && !focusOn) { prompted = r.version; announce(r, manual: manual) }
            } catch { status = "Couldn't check: \(error.localizedDescription)" }
        }
    }

    nonisolated static func latest(newerThan current: String) async throws -> Release? {
        var req = URLRequest(url: feed)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, resp) = try await URLSession.shared.data(for: req)
        if let http = resp as? HTTPURLResponse {
            if http.statusCode == 404 { return nil }  // no releases yet
            if let problem = feedProblem(http, data) { throw fail(problem) }
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String else { throw URLError(.cannotParseResponse) }
        let assets = json["assets"] as? [[String: Any]] ?? []
        guard isNewer(tag, than: current),
              let asset = assets.first(where: { ($0["name"] as? String)?.hasSuffix(".zip") == true }),
              let zip = (asset["browser_download_url"] as? String).flatMap(URL.init(string:)) else { return nil }
        return Release(version: tag.trimmingCharacters(in: CharacterSet(charactersIn: "vV")),
                       notes: json["body"] as? String ?? "", zip: zip, bytes: asset["size"] as? Int ?? 0)
    }

    /// Why GitHub sent no release. Its limits are per IP address, easy to hit on shared networks and VPNs: the hourly one
    /// (nothing remaining, a reset time) or a short one (Retry-After). Any other 403 is a refusal, e.g. a network that blocks GitHub.
    nonisolated static func feedProblem(_ r: HTTPURLResponse, _ body: Data) -> String? {
        if r.statusCode == 200 { return nil }
        let num = { (h: String) in r.value(forHTTPHeaderField: h).flatMap(Double.init) }
        let message = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["message"] as? String ?? ""
        let spent = num("X-RateLimit-Remaining") == 0, wait = num("Retry-After")
        guard r.statusCode == 429 || r.statusCode == 403 && (spent || wait != nil || message.localizedCaseInsensitiveContains("rate limit"))
        else { return "GitHub returned an error (\(r.statusCode)). Try again later." }
        let until = wait.map { Date().addingTimeInterval($0) } ?? (spent ? num("X-RateLimit-Reset").map(Date.init(timeIntervalSince1970:)) : nil)
        return "GitHub is limiting requests from this network. Try again " + (until.map { "after \($0.formatted(date: .omitted, time: .shortened))." } ?? "later.")
    }

    /// Notch banner (tap → prompt) when the island is on, else straight to the prompt.
    private func announce(_ r: Release, manual: Bool) {
        if Island.enabled && !manual {
            IslandState.shared.show(IslandBanner(icon: "arrow.down.circle.fill", tint: .blue, title: "Mac Utils \(r.version) is available",
                                                 subtitle: "Click to update", action: { Updater.shared.prompt() }), seconds: 0)
        } else { prompt() }
    }

    func prompt() {
        guard let r = available else { return }
        let alert = NSAlert()
        alert.messageText = "Update to Mac Utils \(r.version)?"
        let notes = r.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        let terminals = EmbeddedTerminals.shared.sessions.filter(\.running).count
        alert.informativeText = [String(notes.prefix(600)), "You have \(Self.current ?? "?"). Mac Utils restarts to finish"
            + (terminals > 0 ? "; \(terminals) notch terminal\(terminals == 1 ? "" : "s") will stop." : ".")]
            .filter { !$0.isEmpty }.joined(separator: "\n\n")
        alert.addButton(withTitle: "Update"); alert.addButton(withTitle: "Later")
        NSApp.activate()
        if alert.runModal() == .alertFirstButtonReturn { install(r) }
    }

    func install(_ r: Release) {
        status = "Downloading \(r.version)…"
        IslandState.shared.dismissBanner()
        Task {
            do {
                let app = try await Self.download(r)
                status = "Restarting…"
                try Self.swap(in: app, over: Bundle.main.bundleURL, relaunch: true)
                NSApp.terminate(nil)
            } catch {
                status = "Update failed: \(error.localizedDescription)"
                let alert = NSAlert(); alert.messageText = "Couldn't update Mac Utils"; alert.informativeText = error.localizedDescription
                NSApp.activate(); alert.runModal()
            }
        }
    }

    /// Downloads + unzips the release, and refuses it unless it's the promised version signed like this app.
    nonisolated static func download(_ r: Release, signedLike reference: URL = Bundle.main.bundleURL) async throws -> URL {
        let (tmp, resp) = try await URLSession.shared.download(from: r.zip)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw fail("Download failed") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mac-utils-update-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try run("/usr/bin/ditto", "-x", "-k", tmp.path, dir.path)
        guard let app = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .first(where: { $0.pathExtension == "app" }) else { throw fail("The download has no app in it") }
        try? run("/usr/bin/xattr", "-cr", app.path)
        guard Bundle(url: app)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String == r.version else {
            throw fail("The download isn't version \(r.version)")
        }
        try verifySignature(app, matches: reference)
        return app
    }

    /// The new bundle must satisfy the running app's designated requirement (same bundle id + signing certificate),
    /// so permissions carry over and nobody can swap in a build they signed.
    nonisolated static func verifySignature(_ app: URL, matches reference: URL) throws {
        var mine: SecStaticCode?, theirs: SecStaticCode?, req: SecRequirement?
        guard SecStaticCodeCreateWithPath(reference as CFURL, [], &mine) == errSecSuccess, let mine,
              SecCodeCopyDesignatedRequirement(mine, [], &req) == errSecSuccess, let req,
              SecStaticCodeCreateWithPath(app as CFURL, [], &theirs) == errSecSuccess, let theirs,
              SecStaticCodeCheckValidity(theirs, SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode), req) == errSecSuccess
        else { throw fail("The download isn't signed by the same developer") }
    }

    /// After this process exits: old bundle aside, new one in, relaunch; the old one comes back if the move fails.
    nonisolated static func swap(in new: URL, over app: URL, relaunch: Bool, waitFor pid: Int32 = getpid()) throws {
        let script = """
        while kill -0 "$3" 2>/dev/null; do sleep 0.2; done
        rm -rf "$1.old"
        if mv "$1" "$1.old" && mv "$2" "$1"; then rm -rf "$1.old"; else [ -d "$1" ] || mv "$1.old" "$1"; fi
        [ "$4" = 1 ] && open "$1"
        rm -rf "$(dirname "$2")"
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script, "mac-utils-update", app.path, new.path, "\(pid)", relaunch ? "1" : "0"]
        try p.run()  // ponytail: no admin prompt, so ~/Applications (or any folder you can write) only
    }

    nonisolated private static func run(_ tool: String, _ args: String...) throws {
        let p = Process(); p.executableURL = URL(fileURLWithPath: tool); p.arguments = args
        try p.run(); p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw fail("\((tool as NSString).lastPathComponent) failed") }
    }
    nonisolated private static func fail(_ s: String) -> NSError { NSError(domain: "Updater", code: 1, userInfo: [NSLocalizedDescriptionKey: s]) }
}

/// `--update-selftest`: version compare. With MACUTILS_UPDATE_URL + MACUTILS_UPDATE_TARGET (an app copy) it also
/// downloads, verifies and swaps the real feed's release over that copy; MACUTILS_UPDATE_EXPECT=refuse wants the download rejected.
/// Run from inside a signed bundle (scripts/update-test.sh), since the signature check compares against it.
func updateSelftests() {
    precondition(Updater.isNewer("v1.10.0", than: "1.9.2") && Updater.isNewer("1.0.1", than: "1.0"))
    precondition(!Updater.isNewer("v1.0.0", than: "1.0.0") && !Updater.isNewer("0.9", than: "1.0"))
    func problem(_ code: Int, _ headers: [String: String] = [:], _ body: String = "") -> String? {
        Updater.feedProblem(HTTPURLResponse(url: Updater.feed, statusCode: code, httpVersion: nil, headerFields: headers)!, Data(body.utf8))
    }
    let soon = Date().addingTimeInterval(1800), clock = soon.formatted(date: .omitted, time: .shortened)
    precondition(problem(200) == nil && problem(500)!.contains("(500)") && problem(403, [:], "<html>Blocked</html>")!.contains("(403)"))
    precondition(problem(403, ["X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "\(Int(soon.timeIntervalSince1970))"])!.contains("after \(clock)"))
    precondition(problem(403, ["Retry-After": "60", "X-RateLimit-Remaining": "42"])!.contains("limiting") && problem(429)!.hasSuffix("again later."))
    precondition(problem(403, ["X-RateLimit-Remaining": "42"], #"{"message":"You have exceeded a secondary rate limit."}"#)!.contains("limiting"))
    let env = ProcessInfo.processInfo.environment
    guard let target = env["MACUTILS_UPDATE_TARGET"], let current = Updater.current else { print("update selftests ok: version compare"); return }
    var result: Result<String, Error>?
    Task.detached {
        do {
            guard let r = try await Updater.latest(newerThan: current) else { throw URLError(.zeroByteResource) }
            let app = try await Updater.download(r)
            try Updater.swap(in: app, over: URL(fileURLWithPath: target), relaunch: false)
            result = .success(r.version)
        } catch { result = .failure(error) }
    }
    while result == nil { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    switch (result!, env["MACUTILS_UPDATE_EXPECT"] == "refuse") {
    case (.success(let v), false): print("update selftests ok: \(current) → \(v) swapping in after exit")
    case (.failure(let e), true): print("update selftests ok: refused (\(e.localizedDescription))")
    case (let r, _): print("update selftest FAILED: \(r)"); exit(1)
    }
}
