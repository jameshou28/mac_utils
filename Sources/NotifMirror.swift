import AppKit
import SQLite3

/// Shows every app's notifications as notch banners by reading macOS's own notification database
/// (needs Full Disk Access). macOS still shows its banner unless the app's alert style is None.
final class NotifMirror: ObservableObject {
    static let shared = NotifMirror()
    static var enabled: Bool { Prefs.d.bool(forKey: "notify.mirror") }  // off by default: needs Full Disk Access
    static let dbPath = NSHomeDirectory() + "/Library/Group Containers/group.com.apple.usernoted/db2/db"
    static let focusPath = NSHomeDirectory() + "/Library/DoNotDisturb/DB/Assertions.json"

    @Published private(set) var blocked = false
    private var lastID: Int64?
    private var timer: Timer?
    private var source: DispatchSourceFileSystemObject?
    private var pending = false

    /// usernoted appends each notification to the database's write-ahead log, so a watcher on db-wal reads new ones as
    /// they land instead of opening the database every second. A 30 s poll covers missed events, a replaced log, no
    /// Full Disk Access (the watcher can't open the file then) and turning the mirror on.
    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.watch(); self?.poll() }
        timer?.tolerance = 5
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in self?.watch() }
        watch()
    }

    /// Arms the watcher while the mirror is on (and the island exists), tears it down otherwise. Idempotent.
    private func watch() {
        guard Self.enabled, Island.enabled else {
            source?.cancel(); source = nil; lastID = nil  // re-arm on return: no backlog flood
            return
        }
        guard source == nil else { return }
        let fd = open(Self.dbPath + "-wal", O_EVTONLY)
        guard fd >= 0 else { return poll() }  // no access (or no log yet): the 30 s poll keeps trying and shows the status
        let s = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename, .revoke], queue: .main)
        s.setEventHandler { [weak self, weak s] in
            guard let self, let s else { return }
            if !s.data.isDisjoint(with: [.delete, .rename, .revoke]) { s.cancel(); self.source = nil; self.watch() }  // log replaced
            self.soon()
        }
        s.setCancelHandler { close(fd) }
        source = s
        s.resume()
        poll()
    }

    /// One read per burst of log writes.
    private func soon() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.pending = false; self?.poll() }
    }

    func poll() {
        guard Self.enabled, Island.enabled else { lastID = nil; return }  // re-arm: no backlog flood when turned back on
        var db: OpaquePointer?
        defer { sqlite3_close(db) }  // open per tick: never hold the db across usernoted's checkpoints
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql = "SELECT r.rec_id, r.data, a.identifier FROM record r JOIN app a USING(app_id) WHERE r.rec_id > ? ORDER BY r.rec_id"
        guard sqlite3_open_v2("file:\(Self.dbPath)?mode=ro", &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return setBlocked(true) }
        sqlite3_bind_int64(stmt, 1, lastID ?? 0)
        var newest: (text: (title: String, subtitle: String?), app: String)?
        var maxID = lastID ?? 0
        var rc: Int32
        while true {
            rc = sqlite3_step(stmt)
            guard rc == SQLITE_ROW else { break }
            maxID = sqlite3_column_int64(stmt, 0)
            guard lastID != nil, let blob = sqlite3_column_blob(stmt, 1), let idC = sqlite3_column_text(stmt, 2) else { continue }
            let app = String(cString: idC)
            let data = Data(bytes: blob, count: Int(sqlite3_column_bytes(stmt, 1)))
            guard app != Bundle.main.bundleIdentifier,  // our own posts already get notch banners
                  let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let text = mirrorBanner(plist, appName: appName(app)) else { continue }
            newest = (text, app)
        }
        // without Full Disk Access the error only shows up here, at the first step
        guard rc == SQLITE_DONE else { return setBlocked(true) }
        setBlocked(false)
        if let last = lastID, maxID == last {  // nothing new: clearing Notification Center lets SQLite reuse ids below ours
            var top: OpaquePointer?
            defer { sqlite3_finalize(top) }
            if sqlite3_prepare_v2(db, "SELECT ifnull(max(rec_id), 0) FROM record", -1, &top, nil) == SQLITE_OK,
               sqlite3_step(top) == SQLITE_ROW { maxID = min(last, sqlite3_column_int64(top, 0)) }
        }
        lastID = maxID  // first read only arms: nothing from before is shown
        guard let n = newest, !focusOn else { return }
        NSLog("%@", "notify mirror: \(n.app) · \(n.text.title)")
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: n.app)
        IslandState.shared.show(IslandBanner(icon: "bell.fill", tint: .white, title: n.text.title, subtitle: n.text.subtitle,
                                             action: { if let url { NSWorkspace.shared.open(url) } },
                                             image: url.map { NSWorkspace.shared.icon(forFile: $0.path) }))
    }

    private func setBlocked(_ b: Bool) { if blocked != b { blocked = b; NSLog("notify mirror: %@", b ? "no access to the notification db" : "reading the notification db") } }

    private func appName(_ id: String) -> String {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: id).map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") } ?? id
    }
}

/// A Focus (Do Not Disturb, Sleep, a schedule…) is on right now, so macOS holds banners back and so do we.
/// Reading it needs Full Disk Access; without it this is false and banners show as before.
var focusOn: Bool { focusActive(FileManager.default.contents(atPath: NotifMirror.focusPath)) }

/// Active Focus assertions, manual or scheduled; ended ones move to `storeInvalidationRecords`.
/// ponytail: any Focus mutes all apps; per-Focus allowed apps and time-sensitive breakthrough are ignored.
func focusActive(_ assertions: Data?) -> Bool {
    guard let d = assertions, let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
          let stores = j["data"] as? [[String: Any]] else { return false }
    return stores.contains { !($0["storeAssertionRecords"] as? [Any] ?? []).isEmpty }
}

/// Banner text from a usernoted record plist: title (or the app name), then "subtitle · body". Nil when it has no text.
func mirrorBanner(_ plist: [String: Any], appName: String) -> (title: String, subtitle: String?)? {
    let req = plist["req"] as? [String: Any] ?? [:]
    func s(_ k: String) -> String? { (req[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
    let title = s("titl"), body = [s("subt"), s("body")].compactMap { $0 }.joined(separator: " · ")
    if title == nil && body.isEmpty { return nil }
    return (title ?? appName, body.isEmpty ? nil : body)
}
