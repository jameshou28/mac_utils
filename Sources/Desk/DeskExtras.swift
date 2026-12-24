import AppKit
import CoreLocation
import SwiftUI

// MARK: - Weather (Open-Meteo: free, no key; the Weather app has no API for other apps)

struct WeatherData: Equatable {
    struct Hour: Equatable { let time: Date, temp: Double, code: Int }
    struct Day: Equatable { let date: Date, hi: Double, lo: Double, code: Int }
    let temp: Double, code: Int, isDay: Bool
    let hours: [Hour], days: [Day]
}

/// Open-Meteo forecast JSON → WeatherData. Times are local to the forecast location.
func parseWeather(_ data: Data, now: Date = Date()) -> WeatherData? {
    guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let cur = j["current"] as? [String: Any], let temp = cur["temperature_2m"] as? Double, let code = cur["weather_code"] as? Int,
          let hourly = j["hourly"] as? [String: Any], let ht = hourly["time"] as? [String], let htemp = hourly["temperature_2m"] as? [Double],
          let hcode = hourly["weather_code"] as? [Int],
          let daily = j["daily"] as? [String: Any], let dt = daily["time"] as? [String], let hi = daily["temperature_2m_max"] as? [Double],
          let lo = daily["temperature_2m_min"] as? [Double], let dcode = daily["weather_code"] as? [Int] else { return nil }
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = (j["timezone"] as? String).flatMap(TimeZone.init(identifier:)) ?? .current
    f.dateFormat = "yyyy-MM-dd'T'HH:mm"
    let hours = zip(ht, zip(htemp, hcode)).compactMap { t, v in f.date(from: t).map { WeatherData.Hour(time: $0, temp: v.0, code: v.1) } }
        .filter { $0.time > now.addingTimeInterval(-3600) }
    f.dateFormat = "yyyy-MM-dd"
    let days = (0..<min(dt.count, hi.count, lo.count, dcode.count)).compactMap { i in
        f.date(from: dt[i]).map { WeatherData.Day(date: $0, hi: hi[i], lo: lo[i], code: dcode[i]) }
    }
    return WeatherData(temp: temp, code: code, isDay: (cur["is_day"] as? Int ?? 1) == 1, hours: Array(hours.prefix(12)), days: days)
}

/// WMO weather code → (SF Symbol, short description).
func weatherLook(_ code: Int, day: Bool = true) -> (symbol: String, text: String) {
    switch code {
    case 0: (day ? "sun.max.fill" : "moon.stars.fill", "Clear")
    case 1, 2: (day ? "cloud.sun.fill" : "cloud.moon.fill", code == 1 ? "Mostly Clear" : "Partly Cloudy")
    case 3: ("cloud.fill", "Cloudy")
    case 45, 48: ("cloud.fog.fill", "Fog")
    case 51...57: ("cloud.drizzle.fill", "Drizzle")
    case 61...67: ("cloud.rain.fill", "Rain")
    case 71...77, 85, 86: ("cloud.snow.fill", "Snow")
    case 80...82: ("cloud.heavyrain.fill", "Showers")
    case 95...99: ("cloud.bolt.rain.fill", "Thunderstorms")
    default: ("cloud.fill", "—")
    }
}

final class Weather: NSObject, ObservableObject, CLLocationManagerDelegate {
    static let shared = Weather()
    @Published var data: WeatherData?
    @Published var place = ""
    @Published var status = "Locating…"
    private let lm = CLLocationManager()
    private var coord: CLLocationCoordinate2D?
    private var started = false

    func start() {
        guard !started else { return }
        started = true
        lm.delegate = self
        lm.desiredAccuracy = kCLLocationAccuracyKilometer
        relocate()
        Timer.scheduledTimer(withTimeInterval: 900, repeats: true) { [weak self] _ in self?.fetch() }.tolerance = 90  // tolerance: macOS may batch wakeups
    }

    /// A city typed in Settings wins; otherwise the Mac's location.
    func relocate() {
        let city = defaults.string(forKey: "weather.city")?.trimmingCharacters(in: .whitespaces) ?? ""
        if city.isEmpty {
            // ask first; the location request happens once permission is decided (locationManagerDidChangeAuthorization)
            if lm.authorizationStatus == .notDetermined { lm.requestWhenInUseAuthorization() } else { lm.requestLocation() }
            return
        }
        CLGeocoder().geocodeAddressString(city) { marks, _ in
            DispatchQueue.main.async {
                guard let m = marks?.first, let loc = m.location else { self.status = "Couldn't find “\(city)”"; return }
                self.coord = loc.coordinate
                self.place = m.locality ?? m.name ?? city
                self.fetch()
            }
        }
    }

    func locationManagerDidChangeAuthorization(_ m: CLLocationManager) {
        switch m.authorizationStatus {
        case .denied, .restricted: status = "Allow Location, or type a city in Settings."
        case .notDetermined: break
        default: m.requestLocation()
        }
    }

    func locationManager(_ m: CLLocationManager, didUpdateLocations locs: [CLLocation]) {
        guard let loc = locs.last, defaults.string(forKey: "weather.city")?.isEmpty ?? true else { return }
        coord = loc.coordinate
        CLGeocoder().reverseGeocodeLocation(loc) { marks, _ in
            DispatchQueue.main.async { self.place = marks?.first?.locality ?? "" }
        }
        fetch()
    }

    func locationManager(_ m: CLLocationManager, didFailWithError error: Error) {
        guard data == nil, m.authorizationStatus != .notDetermined else { return }
        status = m.authorizationStatus == .denied ? "Allow Location, or type a city in Settings."
                                                  : "Location unavailable. Type a city in Settings."
    }

    func fetch() {
        guard let c = coord else { return }
        let unit = Locale.current.measurementSystem == .us ? "fahrenheit" : "celsius"
        let url = URL(string: "https://api.open-meteo.com/v1/forecast?latitude=\(c.latitude)&longitude=\(c.longitude)"
            + "&current=temperature_2m,weather_code,is_day&hourly=temperature_2m,weather_code"
            + "&daily=temperature_2m_max,temperature_2m_min,weather_code&forecast_days=6&timezone=auto&temperature_unit=\(unit)")!
        URLSession.shared.dataTask(with: url) { d, _, _ in
            let parsed = d.flatMap { parseWeather($0) }
            DispatchQueue.main.async {
                if let parsed { self.data = parsed } else if self.data == nil { self.status = "Weather unavailable" }
            }
        }.resume()
    }
}

struct WeatherWidget: View {
    let size: WSize
    @ObservedObject private var w = Weather.shared

    var body: some View {
        Group {
            if let d = w.data {
                let look = weatherLook(d.code, day: d.isDay), today = d.days.first
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(w.place.isEmpty ? "Weather" : w.place).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                            Text("\(Int(d.temp.rounded()))°").font(.system(size: size == .small ? 44 : 48, weight: .light, design: .rounded))
                        }
                        Spacer(minLength: 0)
                        if size != .small {
                            VStack(alignment: .trailing, spacing: 3) {
                                Image(systemName: look.symbol).symbolRenderingMode(.multicolor).font(.system(size: 22))
                                Text(look.text).font(.system(size: 13, weight: .semibold))
                                if let today { Text("H:\(Int(today.hi.rounded()))°  L:\(Int(today.lo.rounded()))°").font(.system(size: 12)).foregroundStyle(.secondary) }
                            }
                        }
                    }
                    if size == .small {
                        Spacer(minLength: 0)
                        Image(systemName: look.symbol).symbolRenderingMode(.multicolor).font(.system(size: 18))
                        Text(look.text).font(.system(size: 13, weight: .semibold))
                        if let today { Text("H:\(Int(today.hi.rounded()))°  L:\(Int(today.lo.rounded()))°").font(.system(size: 12)).foregroundStyle(.secondary) }
                    } else {
                        Spacer(minLength: 0)
                        HStack {
                            ForEach(Array(d.hours.prefix(size == .extraLarge ? 12 : 6).enumerated()), id: \.offset) { i, h in
                                VStack(spacing: 5) {
                                    Text(i == 0 ? "Now" : h.time.formatted(.dateTime.hour())).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                                    Image(systemName: weatherLook(h.code).symbol).symbolRenderingMode(.multicolor).font(.system(size: 15)).frame(height: 18)
                                    Text("\(Int(h.temp.rounded()))°").font(.system(size: 13, weight: .medium, design: .rounded))
                                }
                                .frame(maxWidth: .infinity)
                            }
                        }
                        if size == .large || size == .extraLarge {
                            Divider()
                            ForEach(Array(d.days.dropFirst().prefix(5).enumerated()), id: \.offset) { _, day in
                                HStack {
                                    Text(day.date.formatted(.dateTime.weekday(.abbreviated))).font(.system(size: 13, weight: .semibold)).frame(width: 44, alignment: .leading)
                                    Image(systemName: weatherLook(day.code).symbol).symbolRenderingMode(.multicolor).frame(width: 24)
                                    Spacer()
                                    Text("\(Int(day.lo.rounded()))°").foregroundStyle(.secondary)
                                    Capsule().fill(accent).frame(width: 60, height: 4)
                                    Text("\(Int(day.hi.rounded()))°")
                                }
                                .font(.system(size: 13, weight: .medium, design: .rounded))
                            }
                        }
                    }
                }
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "cloud.sun").font(.system(size: 26)).foregroundStyle(accent)
                    Text(w.status).font(.system(size: 12)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(16)
        .contentShape(Rectangle())
        .onTapGesture { NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Weather.app")) }
        .onAppear { w.start() }
    }
}

// MARK: - Bluetooth (model shared with the menu bar item, see Sources/Bluetooth.swift)

struct BluetoothWidget: View {
    let size: WSize
    @ObservedObject private var bt = Bluetooth.shared

    var body: some View {
        let limit = [WSize.small: 3, .medium: 3, .large: 7, .extraLarge: 7][size]!
        let devices = bt.devices.filter(\.connected)
        VStack(alignment: .leading, spacing: size == .small ? 8 : 10) {
            Text("Bluetooth").font(.system(size: 12, weight: .bold)).foregroundStyle(accent).textCase(.uppercase)
            if devices.isEmpty {
                Spacer(minLength: 0)
                Text(bt.loaded ? "No devices connected" : "Looking…").font(.system(size: 12)).foregroundStyle(.secondary)
            }
            ForEach(devices.prefix(limit)) { d in
                HStack(spacing: 8) {
                    Image(systemName: d.icon).font(.system(size: 15)).frame(width: 22).foregroundStyle(accent)
                    if size == .small {
                        // too narrow for names: icon + battery bar
                        let low = d.batteries.map(\.pct).min()
                        Capsule().fill(.primary.opacity(0.12)).frame(height: 6)
                            .overlay(alignment: .leading) {
                                GeometryReader { g in Capsule().fill(accent).frame(width: g.size.width * Double(low ?? 0) / 100) }
                            }
                        Text(low.map { "\($0)%" } ?? "—").font(.system(size: 12, weight: .semibold, design: .rounded)).monospacedDigit()
                            .foregroundStyle(.secondary).frame(width: 36, alignment: .trailing)
                    } else {
                        Text(d.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                        Spacer(minLength: 4)
                    }
                    if size != .small {
                        ForEach(d.batteries, id: \.label) { b in
                            Text((b.label.isEmpty ? "" : b.label + " ") + "\(b.pct)%")
                                .font(.system(size: 12, weight: .semibold, design: .rounded)).monospacedDigit()
                                .foregroundStyle(b.pct <= 20 ? .primary : .secondary)
                        }
                    }
                }
            }
            if devices.count > limit { Text("+\(devices.count - limit) more").font(.system(size: 11)).foregroundStyle(.secondary) }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .onAppear { bt.start() }
    }
}


// MARK: - Notes (markdown notepads saved in the personal Obsidian vault)

private let notesFallback = home.appendingPathComponent("Documents/Desktop Notes")

/// Whether the saved notes folder stays put. A folder whose vault Obsidian no longer lists (renamed, moved, deleted) is
/// resolved again, not recreated empty; with no vaults listed at all, it stays while it exists. The ~/Documents fallback was
/// never in a vault, so a first vault doesn't move it.
func keepsNotesDir(_ saved: URL, vaults: [URL]) -> Bool {
    if saved.standardizedFileURL.path == notesFallback.path { return true }  // before any disk access: ~/Documents can prompt
    return vaults.isEmpty ? FileManager.default.fileExists(atPath: saved.path) : vault(containing: saved, in: vaults) != nil
}

/// "Desktop Notes", saved the first time it's resolved (`notes.dir`) so neither opening another vault in Obsidian nor an
/// update moves it: in the vault the Notepad folder is in (Settings › Notepad), else the open vault, else ~/Documents.
let notesDir: URL = {
    if let saved = Prefs.d.string(forKey: "notes.dir"), !saved.isEmpty {
        let url = URL(fileURLWithPath: saved)
        if keepsNotesDir(url, vaults: obsidianVaults()) { return url }
    }
    let dir = (vault(containing: notepadDir) ?? obsidianVaults().first)?.appendingPathComponent("Desktop Notes") ?? notesFallback
    Prefs.d.set(dir.path, forKey: "notes.dir")
    return dir
}()

/// The Notes widget's tabs: same store as the Notepad, different folder.
let deskNotes = NoteStore(dir: notesDir, key: "notes", base: "Note")

struct NotesWidget: View {
    let size: WSize, editing: Bool
    @ObservedObject private var notes = deskNotes
    @State private var renaming: String?
    @State private var draft = ""
    @FocusState private var renameFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                if size == .small {
                    Text(title(notes.current)).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) { ForEach(notes.open, id: \.self, content: tab) }
                    }
                }
                Spacer(minLength: 0)
                iconButton("plus", "New note") { notes.newNote() }
                Menu {
                    Section("Open Note") {
                        ForEach(notes.all, id: \.self) { n in Button(title(n)) { notes.select(n) } }
                    }
                    Divider()
                    Button("Open in Obsidian") {
                        let path = notes.url.path.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
                        NSWorkspace.shared.open(URL(string: "obsidian://open?path=\(path)")!)
                    }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([notes.url]) }
                    Divider()
                    Button("Move “\(title(notes.current))” to Trash", role: .destructive) { notes.trashCurrent() }
                } label: {
                    Image(systemName: "ellipsis").font(.system(size: 13, weight: .semibold)).frame(width: 22, height: 22).contentShape(Rectangle())
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().foregroundStyle(.secondary)
            }
            if editing {
                // static text while arranging, so the whole widget can be dragged
                Text(notes.text.isEmpty ? "Type anything." : notes.text).font(.system(size: 14))
                    .foregroundStyle(notes.text.isEmpty ? .secondary : .primary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                MarkdownEditor(text: notes.text, fileID: "\(notes.current)#\(notes.loads)", style: MDStyle(accent: accentNS)) { notes.edit($0) }
                    .overlay(alignment: .topLeading) {
                        if notes.text.isEmpty {
                            Text("Type anything.").font(.system(size: 14)).foregroundStyle(.secondary)
                                .padding(.top, 2).allowsHitTesting(false)
                        }
                    }
            }
        }
        .padding(16)
        .onAppear { notes.start() }
    }

    func title(_ file: String) -> String { (file as NSString).deletingPathExtension }

    func tab(_ name: String) -> some View {
        let on = name == notes.current
        return HStack(spacing: 4) {
            if renaming == name {
                TextField("", text: $draft).textFieldStyle(.plain).font(.system(size: 12, weight: .semibold))
                    .fixedSize().focused($renameFocused)
                    .onSubmit { commitRename() }
                    .onExitCommand { renaming = nil }
                    .onChange(of: renameFocused) { _, f in if !f { commitRename() } }
            } else {
                Text(title(name)).font(.system(size: 12, weight: on ? .semibold : .regular)).lineLimit(1)
                    .help("Double-click to rename")
            }
            if on && notes.open.count > 1 {
                Button { notes.close(name) } label: { Image(systemName: "xmark").font(.system(size: 8, weight: .bold)) }
                    .buttonStyle(.plain).foregroundStyle(.secondary).help("Close tab (keeps the note)")
            }
        }
        .padding(.horizontal, 9).padding(.vertical, 4)
        .background(Capsule().fill(on ? accent.opacity(0.28) : .clear))
        .foregroundStyle(on ? .primary : .secondary)
        .contentShape(Capsule())
        .onTapGesture(count: 2) { draft = title(name); renaming = name; renameFocused = true }
        .onTapGesture { notes.select(name) }
    }

    func commitRename() {
        guard let name = renaming else { return }
        renaming = nil
        notes.rename(name, to: draft)
    }

    func iconButton(_ symbol: String, _ help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13, weight: .semibold)).frame(width: 22, height: 22).contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(.secondary).help(help)
    }
}

// MARK: - Now Playing
// Any app (browsers too) via ungive/mediaremote-adapter, the same approach as Boring Notch: Apple's /usr/bin/perl is still
// allowed to read MediaRemote on macOS 15.4+, so it loads a small bundled framework that streams JSON lines.
// Falls back to Spotify / Apple Music AppleScript if the adapter isn't bundled.

struct Track: Equatable {
    let app: String, title: String, artist: String, album: String
    let playing: Bool, position: Double, duration: Double, artURL: String
}

/// AppleScript result list {name, artist, album, state, position, duration secs, artwork url} → Track.
func parseTrack(app: String, _ d: NSAppleEventDescriptor) -> Track? {
    guard d.numberOfItems >= 7, let title = d.atIndex(1)?.stringValue, !title.isEmpty else { return nil }
    return Track(app: app, title: title, artist: d.atIndex(2)?.stringValue ?? "", album: d.atIndex(3)?.stringValue ?? "",
                 playing: d.atIndex(4)?.stringValue == "playing", position: d.atIndex(5)?.doubleValue ?? 0,
                 duration: d.atIndex(6)?.doubleValue ?? 0, artURL: d.atIndex(7)?.stringValue ?? "")
}

/// One `stream` line into the running state. `diff` lines only carry changed keys (null = removed). Returns false for junk.
func applyNowPlaying(_ state: inout [String: Any], line: Data) -> Bool {
    guard let j = try? JSONSerialization.jsonObject(with: line) as? [String: Any], j["type"] as? String == "data" else { return false }
    let payload = j["payload"] as? [String: Any] ?? [:]
    if j["diff"] as? Bool == true {
        for (k, v) in payload { if v is NSNull { state.removeValue(forKey: k) } else { state[k] = v } }
    } else {
        state = payload.filter { !($0.value is NSNull) }
    }
    return true
}

/// Adapter state → Track (nil when nothing is playing). Position is as of `timestamp`.
func trackFrom(_ st: [String: Any]) -> (track: Track, at: Date)? {
    guard let title = st["title"] as? String, !title.isEmpty else { return nil }
    let at = (st["timestamp"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) } ?? Date()
    return (Track(app: st["bundleIdentifier"] as? String ?? "", title: title, artist: st["artist"] as? String ?? "",
                  album: st["album"] as? String ?? "", playing: st["playing"] as? Bool ?? false,
                  position: st["elapsedTime"] as? Double ?? 0, duration: st["duration"] as? Double ?? 0, artURL: ""), at)
}

/// macOS only knows one now-playing item per app, so when a second Chrome tab starts and is then paused, the system still
/// reports that paused tab even though the first one is audibly playing. While the reported track is paused (or gone) and
/// the app of a track it took over from is still making sound, show that earlier track (newest first) as playing.
func nowPlayingFallback(reported: Track?, earlier: [Track], audible: Set<String>) -> Int? {
    if reported?.playing == true { return nil }
    return earlier.firstIndex { audible.contains($0.app) && ($0.app != reported?.app || $0.title != reported?.title) }
}

final class NowPlaying: ObservableObject {
    static let shared = NowPlaying()
    @Published var track: Track?
    @Published var art: NSImage?
    @Published var fetchedAt = Date()
    private var artKey = ""
    private var lastArtData: String?  // the stream's artwork as last decoded
    // what the system reports, vs what's shown (see nowPlayingFallback)
    private var reported: Track?, reportedAt = Date(), reportedArt: NSImage?
    private var earlier: [(track: Track, at: Date, art: NSImage?)] = []
    private var fallbackTimer: Timer?
    var audible: () -> Set<String> = { Set(audioApps().filter(\.active).map(\.bundleID)) }
    private var timer: Timer?
    private var stream: Process?
    private var state: [String: Any] = [:]
    private var buffer = Data()
    static let players = [("Spotify", "com.spotify.client"), ("Music", "com.apple.Music")]
    var frozen = false  // --snapshot keeps its sample track

    static let script = Bundle.main.url(forResource: "mediaremote-adapter", withExtension: "pl")
    static let framework = Bundle.main.privateFrameworksURL?.appendingPathComponent("MediaRemoteAdapter.framework")
    static var hasAdapter: Bool {
        [script, framework].allSatisfy { $0.map { FileManager.default.fileExists(atPath: $0.path) } ?? false }
    }

    func start() {
        guard !frozen, timer == nil, stream == nil else { return }
        if Self.hasAdapter { startStream() } else {
            refresh()
            timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.refresh() }
            timer?.tolerance = 0.3
        }
    }

    private func adapter(_ args: [String]) -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        p.arguments = [Self.script!.path, Self.framework!.path] + args
        p.standardError = FileHandle.nullDevice
        return p
    }

    private func startStream() {
        let p = adapter(["stream", "--debounce=100"])
        let out = Pipe()
        p.standardOutput = out
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let chunk = h.availableData
            DispatchQueue.main.async { self?.consume(chunk) }
        }
        p.terminationHandler = { [weak self] _ in
            // ponytail: restart forever every 5 s; fine for a long-lived helper, add a backoff if it ever flaps
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { self?.stream = nil; self?.startStream() }
        }
        do { try p.run(); stream = p } catch { NSLog("now playing adapter: %@", "\(error)") }
    }

    func consume(_ chunk: Data) {
        buffer.append(chunk)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<nl]
            buffer.removeSubrange(buffer.startIndex...nl)
            guard applyNowPlaying(&state, line: Data(line)) else { continue }
            let t = trackFrom(state)
            let prev = (track: reported, at: reportedAt, art: reportedArt)
            // Key on the artwork itself, not the title: a track change often arrives in two diffs (title first, artwork
            // a moment later), and keying on the title kept the previous source's cover when switching tabs/players.
            let b64 = t == nil ? nil : state["artworkData"] as? String
            if b64 != lastArtData {
                lastArtData = b64
                reportedArt = b64.flatMap { Data(base64Encoded: $0) }.flatMap(NSImage.init(data:))
            }
            func same(_ a: Track?, _ b: Track?) -> Bool { a?.app == b?.app && a?.title == b?.title }
            if let r = prev.track, r.playing, !same(r, t?.track) {  // a playing track was taken over: remember it
                earlier.removeAll { same($0.track, r) }
                earlier.insert((r, prev.at, prev.art), at: 0)
                earlier = Array(earlier.prefix(5))
            }
            earlier.removeAll { same($0.track, t?.track) }  // it's the reported one again
            reported = t?.track
            reportedAt = t?.at ?? Date()
            resolve()
        }
    }

    /// Shows the reported track, or an earlier one that's still audibly playing (re-checked every 2 s while that's possible).
    func resolve() {
        let audible = earlier.isEmpty || reported?.playing == true ? [] : self.audible()
        if reported?.playing != true { earlier.removeAll { !audible.contains($0.track.app) } }  // went quiet: paused too
        var shown = (track: reported, at: reportedAt, art: reportedArt)
        if let i = nowPlayingFallback(reported: reported, earlier: earlier.map(\.track), audible: audible) {
            let e = earlier[i]
            // ponytail: its position is extrapolated from when it was taken over; play/pause still go to the app's reported item
            shown = (Track(app: e.track.app, title: e.track.title, artist: e.track.artist, album: e.track.album, playing: true,
                           position: e.track.position, duration: e.track.duration, artURL: e.track.artURL), e.at, e.art)
        }
        if shown.track != track { track = shown.track }
        if shown.at != fetchedAt { fetchedAt = shown.at }  // every publish redraws the island + widgets
        if art !== shown.art { art = shown.art }
        let watch = !earlier.isEmpty && reported?.playing != true
        if watch, fallbackTimer == nil {
            fallbackTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.resolve() }
            fallbackTimer?.tolerance = 0.3
        } else if !watch { fallbackTimer?.invalidate(); fallbackTimer = nil }
    }

    func isRunning(_ bundle: String) -> Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: bundle).isEmpty }

    @discardableResult func run(_ source: String) -> NSAppleEventDescriptor? {
        var err: NSDictionary?
        return NSAppleScript(source: source)?.executeAndReturnError(&err)
    }

    /// Fallback: only asks players that are already running, so nothing gets launched. A playing app wins over a paused one.
    func refresh() {
        guard !frozen else { return }
        var found: [Track] = []
        for (app, bundle) in Self.players where isRunning(bundle) {
            let script = app == "Spotify"
                ? #"tell application "Spotify" to tell current track to return {name, artist, album, (player state of application "Spotify") as string, player position of application "Spotify", duration / 1000, artwork url}"#
                : #"tell application "Music" to if player state is not stopped then tell current track to return {name, artist, album, (player state of application "Music") as string, player position of application "Music", duration, ""}"#
            if let d = run(script), let t = parseTrack(app: app, d) { found.append(t) }
        }
        let t = found.first(where: \.playing) ?? found.first
        if t != track { track = t }
        fetchedAt = Date()
        loadArt(t)
    }

    private func loadArt(_ t: Track?) {
        guard let t else { art = nil; artKey = ""; return }
        let key = t.app + t.title + t.album
        guard key != artKey else { return }
        artKey = key
        art = nil
        if t.app == "Music" {
            art = run(#"tell application "Music" to get raw data of artwork 1 of current track"#).flatMap { NSImage(data: $0.data) }
        } else if let url = URL(string: t.artURL) {
            URLSession.shared.dataTask(with: url) { d, _, _ in
                let img = d.flatMap(NSImage.init(data:))
                DispatchQueue.main.async { if self.artKey == key { self.art = img } }
            }.resume()
        }
    }

    /// verbs: "play", "playpause", "next track", "previous track"
    func command(_ verb: String) {
        if Self.hasAdapter {
            let id = ["play": 0, "playpause": 2, "next track": 4, "previous track": 5][verb] ?? 2
            try? adapter(["send", "\(id)"]).run()
            return  // the stream reports the change
        }
        let app = track?.app ?? (isRunning("com.apple.Music") || !FileManager.default.fileExists(atPath: "/Applications/Spotify.app") ? "Music" : "Spotify")
        run("tell application \"\(app)\" to \(verb)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.refresh() }
    }
}

struct NowPlayingWidget: View {
    let size: WSize
    @ObservedObject private var np = NowPlaying.shared

    var body: some View {
        Group {
            if let t = np.track {
                switch size {
                case .small:
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .top) {
                            artwork(58)
                            Spacer()
                            control("playpause", t.playing ? "pause.fill" : "play.fill", 16)
                        }
                        Spacer(minLength: 0)
                        titles(t, big: false)
                        progress(t)
                    }
                case .medium, .extraLarge:
                    HStack(spacing: 16) {
                        artwork(size == .medium ? 138 : 318)
                        VStack(alignment: .leading, spacing: 6) {
                            titles(t, big: size == .extraLarge)
                            Spacer(minLength: 0)
                            progress(t)
                            controls(t)
                        }
                    }
                case .large:
                    VStack(alignment: .leading, spacing: 10) {
                        artwork(170).frame(maxWidth: .infinity)
                        titles(t, big: true)
                        Spacer(minLength: 0)
                        progress(t)
                        controls(t)
                    }
                }
            } else {
                // nothing playing: a play button that resumes the last player
                VStack(spacing: 8) {
                    Button { np.command("play") } label: {
                        Image(systemName: "play.circle.fill").font(.system(size: size == .small ? 46 : 56)).foregroundStyle(accent)
                    }
                    .buttonStyle(.plain)
                    Text("Not Playing").font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(16)
        .onAppear { np.start() }
    }

    func artwork(_ side: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: side * 0.1).fill(.primary.opacity(0.1))
            .overlay {
                if let a = np.art { Image(nsImage: a).resizable().scaledToFill() } else { Image(systemName: "music.note").font(.system(size: side * 0.35)).foregroundStyle(accent) }
            }
            .clipShape(RoundedRectangle(cornerRadius: side * 0.1))
            .frame(width: side, height: side)
    }

    func titles(_ t: Track, big: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Now Playing").font(.system(size: 11, weight: .bold)).foregroundStyle(accent).textCase(.uppercase)
            Text(t.title).font(.system(size: big ? 17 : 14, weight: .semibold)).lineLimit(big ? 2 : 1)
            Text(t.artist).font(.system(size: big ? 14 : 12)).foregroundStyle(.secondary).lineLimit(1)
        }
    }

    func progress(_ t: Track) -> some View {
        DeskTimeline(every: t.playing ? 1 : nil) { ctx in  // paused: redrawn only when the track or state changes
            let pos = min(t.duration, t.position + (t.playing ? ctx.date.timeIntervalSince(np.fetchedAt) : 0))
            VStack(spacing: 3) {
                Capsule().fill(.primary.opacity(0.12)).frame(height: 4)
                    .overlay(alignment: .leading) {
                        GeometryReader { g in Capsule().fill(accent).frame(width: t.duration > 0 ? g.size.width * pos / t.duration : 0) }
                    }
                if size != .small {
                    HStack {
                        Text(mmss(pos))
                        Spacer()
                        Text("-" + mmss(max(0, t.duration - pos)))
                    }
                    .font(.system(size: 10, weight: .medium, design: .rounded)).monospacedDigit().foregroundStyle(.secondary)
                }
            }
        }
    }

    func controls(_ t: Track) -> some View {
        HStack(spacing: 22) {
            Spacer(minLength: 0)
            control("previous track", "backward.fill", 15)
            control("playpause", t.playing ? "pause.fill" : "play.fill", 20)
            control("next track", "forward.fill", 15)
            Spacer(minLength: 0)
        }
    }

    func control(_ verb: String, _ symbol: String, _ pts: CGFloat) -> some View {
        Button { np.command(verb) } label: {
            Image(systemName: symbol).font(.system(size: pts)).frame(width: pts + 14, height: pts + 10).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    func mmss(_ s: Double) -> String { String(format: "%d:%02d", Int(s) / 60, Int(s) % 60) }
}

// MARK: - Timer

final class TimerModel: ObservableObject {
    static let shared = TimerModel()
    @Published var total: TimeInterval = defaults.object(forKey: "timer.total") as? Double ?? 300
    @Published var endAt: Date?               // set while running
    @Published var pausedLeft: TimeInterval?  // set while paused
    @Published var finished = false
    private var alarm: Timer?

    var running: Bool { endAt != nil }
    var idle: Bool { endAt == nil && pausedLeft == nil && !finished }

    func remaining(_ now: Date) -> TimeInterval {
        if finished { return 0 }
        if let endAt { return max(0, endAt.timeIntervalSince(now)) }
        return pausedLeft ?? total
    }

    func toggle() {
        if running {
            pausedLeft = remaining(Date())
            endAt = nil
            alarm?.invalidate()
        } else {
            if finished { reset() }
            endAt = Date().addingTimeInterval(pausedLeft ?? total)
            pausedLeft = nil
            schedule()
        }
    }

    func reset() {
        alarm?.invalidate()
        endAt = nil
        pausedLeft = nil
        finished = false
    }

    /// Change the length while idle (± a minute, or a preset).
    func set(_ t: TimeInterval) {
        total = min(max(t, 60), 99 * 60)
        defaults.set(total, forKey: "timer.total")
        reset()
    }

    /// +1 minute: lengthens the countdown in place if it's running or paused.
    func addMinute() {
        if let e = endAt { endAt = e.addingTimeInterval(60); schedule() } else if let p = pausedLeft { pausedLeft = p + 60 } else { set(total + 60) }
    }

    private func schedule() {
        alarm?.invalidate()
        guard let endAt else { return }
        alarm = Timer.scheduledTimer(withTimeInterval: max(0, endAt.timeIntervalSinceNow), repeats: false) { [weak self] _ in self?.finish() }
    }

    private func finish() {
        endAt = nil
        pausedLeft = nil
        finished = true
        for i in 0..<3 { DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 1.2) { NSSound(named: "Glass")?.play() } }
    }
}

func clockString(_ t: TimeInterval) -> String {
    let s = Int(t.rounded(.up))
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
}

struct TimerWidget: View {
    let size: WSize
    @ObservedObject private var t = TimerModel.shared
    static let presets: [Double] = [1, 5, 10, 15, 25, 45].map { $0 * 60 }

    var body: some View {
        DeskTimeline(every: t.running ? 1 : nil) { ctx in  // idle: redrawn by TimerModel changes only
            let left = t.remaining(ctx.date)
            Group {
                switch size {
                case .small:
                    VStack(spacing: 8) {
                        ring(left, diameter: 96)
                        controls(compact: true)
                    }
                case .medium:
                    HStack(spacing: 18) {
                        ring(left, diameter: 128)
                        VStack(alignment: .leading, spacing: 12) {
                            presets
                            controls(compact: false)
                        }
                    }
                case .large, .extraLarge:
                    VStack(spacing: 16) {
                        ring(left, diameter: 190)
                        controls(compact: false)
                        presets
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(16)
    }

    func ring(_ left: TimeInterval, diameter d: CGFloat) -> some View {
        ZStack {
            Circle().stroke(.primary.opacity(0.12), lineWidth: d * 0.07)
            Circle().trim(from: 0, to: t.finished ? 1 : left / max(t.total, left, 1))
                .stroke(accent, style: StrokeStyle(lineWidth: d * 0.07, lineCap: .round))
                .rotationEffect(.degrees(-90))  // steps once a second: an animation here redrew at the display's frame rate
            VStack(spacing: 2) {
                Text(t.finished ? "Done" : clockString(left))
                    .font(.system(size: d * 0.24, weight: .medium, design: .rounded)).monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.5)
                if t.idle {
                    HStack(spacing: d * 0.1) {
                        step("minus") { t.set(t.total - 60) }
                        step("plus") { t.set(t.total + 60) }
                    }
                }
            }
            .padding(d * 0.14)
        }
        .frame(width: d, height: d)
        .contentShape(Circle())
        .onTapGesture { if t.finished { t.reset() } }
    }

    func step(_ symbol: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).font(.system(size: 11, weight: .bold)).frame(width: 22, height: 18).contentShape(Rectangle()) }
            .buttonStyle(.plain).foregroundStyle(.secondary)
    }

    func controls(compact: Bool) -> some View {
        HStack(spacing: compact ? 14 : 20) {
            control("arrow.counterclockwise", 14) { t.reset() }
                .opacity(t.idle ? 0.35 : 1).disabled(t.idle)
            Button(action: t.toggle) {
                Image(systemName: t.running ? "pause.fill" : "play.fill").font(.system(size: compact ? 15 : 18, weight: .bold))
                    .foregroundStyle(accentInk)
                    .frame(width: compact ? 36 : 44, height: compact ? 36 : 44)
                    .background(Circle().fill(accent))
            }
            .buttonStyle(.plain)
            control("goforward.plus", 14) { t.addMinute() }.help("Add a minute")
        }
    }

    func control(_ symbol: String, _ pts: CGFloat, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).font(.system(size: pts, weight: .semibold)).frame(width: 28, height: 28).contentShape(Rectangle()) }
            .buttonStyle(.plain)
    }

    var presets: some View {
        Grid(horizontalSpacing: 6, verticalSpacing: 6) {
            ForEach(0..<2) { row in
                GridRow {
                    ForEach(Self.presets[(row * 3)..<(row * 3 + 3)], id: \.self) { p in
                        let on = t.idle && t.total == p
                        Button { t.set(p) } label: {
                            Text("\(Int(p / 60))m").font(.system(size: 12, weight: .semibold, design: .rounded))
                                .frame(width: 44, height: 24)
                                .background(Capsule().fill(on ? accent.opacity(0.3) : Color.primary.opacity(0.08)))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }
}
