import Carbon.HIToolbox
import CoreAudio
import SwiftUI

/// Asserts for the features added after the core app (Keep Awake ↔ Claude, clipboard, mixer, island, quick panel, Wi-Fi).
func featureSelftests() {
    // Keep Awake Claude mode
    let t0 = Date(timeIntervalSince1970: 1000)
    var r = claudeLink(statuses: ["idle", "busy"], lastWorking: t0, now: t0 + 50, grace: 120)
    assert(r.keep && r.lastWorking == t0 + 50)
    r = claudeLink(statuses: ["idle", "waiting"], lastWorking: t0, now: t0 + 500, grace: 120)
    assert(r.keep, "waiting counts as working")
    r = claudeLink(statuses: ["idle"], lastWorking: t0, now: t0 + 119, grace: 120)
    assert(r.keep && r.lastWorking == t0, "grace period")
    r = claudeLink(statuses: [], lastWorking: t0, now: t0 + 121, grace: 120)
    assert(!r.keep, "stops after grace")
    // clipboard history
    func clip(_ t: String, pinned: Bool = false) -> Clip { Clip(kind: .text, text: t, hash: t, pinned: pinned) }
    var list: [Clip] = []
    for t in ["a", "b", "c"] { list = insertClip(clip(t), into: list, limit: 2).list }
    assert(list.map(\.text) == ["c", "b"], "limit \(list.map(\.text))")
    list[1].pinned = true
    var ins = insertClip(clip("b"), into: list, limit: 2)
    assert(ins.list.map(\.text) == ["b", "c"] && ins.list[0].pinned, "dedupe keeps pin")
    ins = insertClip(clip("d"), into: ins.list, limit: 1)
    assert(ins.list.map(\.text) == ["d", "b"] && ins.dropped.map(\.text) == ["c"], "pinned survive limit \(ins.list.map(\.text))")
    // clipboard keys: single keys in the list, typing while searching, ⌘ versions everywhere
    assert(clipKey(kVK_ANSI_P, chars: "p", cmd: false, searching: false) == .pin && clipKey(kVK_ANSI_P, chars: "p", cmd: false, searching: true) == .pass)
    assert(clipKey(kVK_Delete, chars: "", cmd: false, searching: false) == .delete && clipKey(kVK_Delete, chars: "", cmd: false, searching: true) == .pass)
    assert(clipKey(kVK_ANSI_3, chars: "3", cmd: false, searching: false) == .quick(3) && clipKey(kVK_ANSI_3, chars: "3", cmd: true, searching: true) == .quick(3))
    assert(clipKey(kVK_ANSI_Slash, chars: "/", cmd: false, searching: false) == .search && clipKey(kVK_ANSI_F, chars: "f", cmd: true, searching: false) == .search)
    assert(clipKey(kVK_Escape, chars: "", cmd: false, searching: true) == .leaveSearch && clipKey(kVK_Escape, chars: "", cmd: false, searching: false) == .pass)
    assert(clipKey(kVK_ANSI_X, chars: "x", cmd: false, searching: false) == .ignore && clipKey(kVK_Return, chars: "", cmd: false, searching: true) == .pick)
    assert(clipKey(kVK_ANSI_C, chars: "c", cmd: true, searching: false) == .pass, "other ⌘ shortcuts pass through")
    // clipboard capture + paste formats, on a private pasteboard (the real clipboard isn't touched)
    let tpb = NSPasteboard(name: NSPasteboard.Name("macutils.selftest"))
    let store = Clipboard.shared
    let tfile = FileManager.default.temporaryDirectory.appendingPathComponent("clip-selftest.txt")
    try? "x".write(to: tfile, atomically: true, encoding: .utf8)
    tpb.clearContents(); tpb.writeObjects([tfile as NSURL]); tpb.setData(NSImage(named: NSImage.folderName)!.tiffRepresentation!, forType: .tiff)
    let fc = store.capture(tpb)!
    assert(fc.kind == .files && fc.paths == [tfile.path], "Finder-style copy (file + icon) is a file clip: \(fc.kind)")
    store.write(fc, to: tpb)
    assert((tpb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL])?.map(\.path) == [tfile.path], "file URL pasted")
    assert(tpb.string(forType: .string) == tfile.path, "path as text")
    let img = NSImage(size: NSSize(width: 4, height: 4), flipped: false) { r in NSColor.red.setFill(); r.fill(); return true }
    tpb.clearContents(); tpb.setData(img.tiffRepresentation!, forType: .tiff)
    let ic = store.capture(tpb)!
    assert(ic.kind == .image && store.imageURL(ic).map { FileManager.default.fileExists(atPath: $0.path) } == true, "TIFF copy becomes a stored image")
    store.write(ic, to: tpb)
    assert(tpb.data(forType: .png) != nil && tpb.data(forType: .tiff) != nil, "image pasted as PNG and TIFF")
    tpb.clearContents(); tpb.setString("hello", forType: .string)
    assert(store.capture(tpb)?.kind == .text)
    tpb.clearContents(); tpb.setString("secret", forType: .string); tpb.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
    assert(store.capture(tpb) == nil, "concealed copies are skipped")
    if let u = store.imageURL(ic), !store.clips.contains(where: { $0.image == ic.image }) { try? FileManager.default.removeItem(at: u) }
    try? FileManager.default.removeItem(at: tfile)
    tpb.releaseGlobally()
    // now playing artwork follows the source: switching from one tab/video to another shows the new cover
    func png(_ side: Int) -> String {
        let img = NSImage(size: NSSize(width: side, height: side), flipped: false) { r in NSColor.red.setFill(); r.fill(); return true }
        return NSBitmapImageRep(data: img.tiffRepresentation!)!.representation(using: .png, properties: [:])!.base64EncodedString()
    }
    func line(_ o: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: o) + Data([0x0A]) }
    let np = NowPlaying()
    np.audible = { [] }  // nothing audible unless a case says so
    np.consume(line(["type": "data", "payload": ["title": "Google 1", "bundleIdentifier": "com.google.Chrome", "playing": true, "artworkData": png(2)]]))
    assert(np.art?.size.width == 2, "first cover")
    np.consume(line(["type": "data", "diff": true, "payload": ["title": "Google 2"]]))  // title arrives before its artwork
    np.consume(line(["type": "data", "diff": true, "payload": ["artworkData": png(3)]]))
    assert(np.track?.title == "Google 2" && np.art?.size.width == 3, "new source's cover replaces the old one: \(String(describing: np.art?.size))")
    np.consume(line(["type": "data", "diff": true, "payload": ["title": "Google 3", "artworkData": NSNull()]]))
    assert(np.art == nil, "source without artwork clears the cover")
    np.consume(line(["type": "data", "payload": [String: Any]()]))
    assert(np.track == nil && np.art == nil)
    // G1 playing → G2 starts (takes over) → G2 paused while G1 is still audible → G1 shows as playing, with its cover
    let chrome = "com.google.Chrome"
    var loud: Set<String> = [chrome]
    let np2 = NowPlaying()
    np2.audible = { loud }
    np2.consume(line(["type": "data", "payload": ["title": "G1", "bundleIdentifier": chrome, "playing": true, "artworkData": png(2)]]))
    np2.consume(line(["type": "data", "diff": true, "payload": ["title": "G2", "artworkData": png(3)]]))
    assert(np2.track?.title == "G2" && np2.track?.playing == true && np2.art?.size.width == 3)
    np2.consume(line(["type": "data", "diff": true, "payload": ["playing": false]]))
    assert(np2.track?.title == "G1" && np2.track?.playing == true && np2.art?.size.width == 2, "falls back to the still-playing G1: \(String(describing: np2.track))")
    loud = []; np2.resolve()  // G1 paused too: Chrome went quiet
    assert(np2.track?.title == "G2" && np2.track?.playing == false && np2.art?.size.width == 3, "back to what macOS reports")
    loud = [chrome]; np2.resolve()
    assert(np2.track?.title == "G2", "a quiet earlier track is forgotten, it doesn't come back")
    assert(nowPlayingFallback(reported: Track(app: chrome, title: "G2", artist: "", album: "", playing: true, position: 0, duration: 0, artURL: ""),
                              earlier: [Track(app: chrome, title: "G1", artist: "", album: "", playing: true, position: 0, duration: 0, artURL: "")],
                              audible: [chrome]) == nil, "a playing reported track always wins")
    // Wi-Fi list + model round-trips
    assert(wifiBars(-50) == 3 && wifiBars(-60) == 2 && wifiBars(-75) == 1 && wifiBars(-90) == 0)
    let nets = wifiList([WifiNet(ssid: "a", rssi: -80, secure: true, known: false), WifiNet(ssid: "a", rssi: -60, secure: true, known: false),
                         WifiNet(ssid: "home", rssi: -70, secure: true, known: true), WifiNet(ssid: "cur", rssi: -85, secure: true, known: true),
                         WifiNet(ssid: "", rssi: -40, secure: false, known: false)], current: "cur")
    assert(nets.map(\.ssid) == ["cur", "home", "a"] && nets[2].rssi == -60, "wifi order \(nets.map(\.ssid))")
    let tiles: [QuickTile] = [.builtin(.wifi), .app(path: "/Applications/Safari.app"), .url("https://claude.ai")]
    assert(try! JSONDecoder().decode([QuickTile].self, from: JSONEncoder().encode(tiles)) == tiles)
    // mixer: gain + channel mapping on a stereo tap buffer
    var src: [Float] = [1, -1, 0.5, 0.5]  // 2 frames L/R
    var stereo = [Float](repeating: 9, count: 6), mono = [Float](repeating: 9, count: 3)
    src.withUnsafeMutableBytes { sp in stereo.withUnsafeMutableBytes { dp in mono.withUnsafeMutableBytes { mp in
        let inBuf = AudioBuffer(mNumberChannels: 2, mDataByteSize: 16, mData: sp.baseAddress)
        let list = AudioBufferList.allocate(maximumBuffers: 2)
        list[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: 24, mData: dp.baseAddress)  // 3 frames: last one silenced
        list[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 12, mData: mp.baseAddress)
        mixInto(list, from: inBuf, gain: 0.5)
        free(list.unsafeMutablePointer)
    } } }
    assert(stereo == [0.5, -0.5, 0.25, 0.25, 0, 0], "stereo \(stereo)")
    assert(mono == [0, 0.25, 0], "mono \(mono)")
    let outs = audioDevices().filter(\.outputs)
    assert(!outs.isEmpty && outs.contains { $0.id == defaultDevice(kAudioHardwarePropertyDefaultOutputDevice) }, "devices \(outs.map(\.name))")
    print("audio: \(outs.map(\.name)) · apps: \(audioApps().map { "\($0.name)\($0.active ? "▶" : "")" })")
    // island sizing + live activity
    let notch = islandClosedSize(screenWidth: 1512, leftAux: 654, rightAux: 654, safeTop: 38)
    assert(notch == CGSize(width: 208, height: 38), "notch \(notch)")
    assert(islandClosedSize(screenWidth: 2560, leftAux: nil, rightAux: nil, safeTop: 0) == CGSize(width: 185, height: 32))
    assert(islandLiveWidth(closedWidth: 208, height: 38) == 208 + 52 + 20)
    if let scr = NSScreen.main {
        let vm = IslandVM(screen: scr)
        assert(vm.size.width == vm.closed.width + 8 || IslandState.shared.activity != nil, "closed = closedW − 20 + 2×14")
    }
    let three: [IslandModule] = [.nowPlaying, .calendar, .claude]
    let w3 = islandOpenWidth(three, closedWidth: 208, screenWidth: 1512)
    assert(w3 == three.map(\.width).reduce(0, +) + 28 + 62, "open width = modules + chrome: \(w3)")
    assert(three.map(\.fullWidth).reduce(0, +) + 28 + 62 > 640, "full size isn't capped at boringNotch's 640")
    assert(IslandModule.allCases.allSatisfy { $0.smallWidth < $0.fullWidth })
    assert(islandOpenWidth(IslandModule.allCases, closedWidth: 208, screenWidth: 1512) == 1472, "clamped to screen")
    assert(islandOpenWidth([], closedWidth: 208, screenWidth: 1512) == 468, "header minimum")
    let n0 = Date(timeIntervalSince1970: 0)
    func act(_ last: Double, busy: Int = 0, awake: Bool = false, agent: Bool = false, waiting: Int = 0, running: Int = 0) -> IslandActivity? {
        islandActivity(hasTrack: true, lastPlaying: n0, now: n0 + last, claudeBusy: busy, awake: awake, showMusic: true, showClaude: true, showAwake: true,
                       agentMode: agent, agentsWaiting: waiting, agentsRunning: running)
    }
    assert(act(0) == .music && act(2.9) == .music && act(3.1) == nil, "music lingers 3 s")
    assert(act(5, busy: 2) == .claude(2) && act(5, awake: true) == .awake && act(1, busy: 1) == .music)
    assert(act(0, running: 3) == .music && act(0, waiting: 1) == .music, "regular island ignores agent counts")
    assert(act(0, agent: true) == .music && act(0.5, agent: true) == nil, "agent mode: paused music leaves at once")
    assert(act(0, busy: 1, agent: true) == .claude(1) && act(0, agent: true, waiting: 2) == .agentsWaiting(2)
           && act(9, agent: true, running: 1) == .agentsRunning(1), "agent mode ranks agents above music")
    assert(IslandModule.allCases.allSatisfy { IslandModule(rawValue: $0.rawValue) == $0 })
    // quick panel ring + click detection
    let ring = ringPositions(4, radius: 100)
    func near(_ a: CGPoint, _ b: CGPoint) -> Bool { abs(a.x - b.x) < 0.001 && abs(a.y - b.y) < 0.001 }
    assert(near(ring[0], CGPoint(x: 0, y: -100)) && near(ring[1], CGPoint(x: 100, y: 0)) && near(ring[2], CGPoint(x: 0, y: 100)), "ring \(ring)")
    assert(ringPositions(0, radius: 100).isEmpty && ringPositions(1, radius: 50).count == 1)
    assert(isQuickClick(fingers: 3, frameAge: 0.01) && !isQuickClick(fingers: 2, frameAge: 0.01) && !isQuickClick(fingers: 4, frameAge: 0.01))
    assert(!isQuickClick(fingers: 3, frameAge: 2), "stale touch frame")
    // settings search
    assert(SettingsPage.mixer.matches("audio", group: "Volume Mixer") && SettingsPage.island.matches("notch", group: nil))
    assert(!SettingsPage.clipboard.matches("notch", group: "Clipboard") && SettingsPage.cpu.matches("", group: nil))
    assert(SettingsPage.home.matches("dark", group: nil) && SettingsPage.home.matches("appearance", group: nil))
    // app appearance preference
    assert(AppearanceMode.stored(nil) == .system && AppearanceMode.stored("") == .system && AppearanceMode.stored("bogus") == .system)
    assert(AppearanceMode.stored("light") == .light && AppearanceMode.stored("dark") == .dark)
    assert(AppearanceMode.system.name == nil && AppearanceMode.light.name == .aqua && AppearanceMode.dark.name == .darkAqua)
    let ordinary = NSWindow(), settings = NSWindow(), widget = KeyWindow(), island = IslandPanel(), ringPanel = RingPanel()
    settings.title = "Mac Utils Settings"
    assert(!AppAppearance.manages(ordinary) && AppAppearance.manages(settings) && AppAppearance.manages(widget))
    assert(!AppAppearance.manages(island) && !AppAppearance.manages(ringPanel), "dark-only surfaces stay independent")
    [ordinary, settings, widget, island, ringPanel].forEach { $0.close() }
    // settings window centering
    assert(centeredOrigin(NSSize(width: 900, height: 660), in: NSRect(x: 0, y: 0, width: 1512, height: 944)) == NSPoint(x: 306, y: 142))
    assert(centeredOrigin(NSSize(width: 900, height: 660), in: NSRect(x: -2560, y: 0, width: 2560, height: 1400)) == NSPoint(x: -1730, y: 370), "other screen")
    let tall = centeredOrigin(NSSize(width: 900, height: 1000), in: NSRect(x: 0, y: 0, width: 1512, height: 944))
    assert(tall.y + 1000 <= 944, "title bar never above the screen")
    // rename migration: old values only fill keys the new app doesn't have
    let ren = renamedDefaults(old: ["accent": "#EE8DB7", "menubar.items": "cpu,claude"], new: ["accent": "#6BCC87"])
    assert(ren.count == 1 && ren["menubar.items"] as? String == "cpu,claude", "\(ren)")
    // menu bar registry
    assert(parseBarItems("wifi,claude,bogus,claude,cpu,network") == [.claude, .cpu, .network], "dedupe + unknown (old wifi) dropped")
    assert(migratedBarItems(statsShown: [.cpu, .disk]) == [.cpu, .disk, .keepAwake, .claude])
    assert(migratedBarItems(statsShown: []) == [.keepAwake, .claude])
    // network
    assert(countsAsNetwork("en0") && countsAsNetwork("pdp_ip0") && !countsAsNetwork("utun3") && !countsAsNetwork("lo0") && !countsAsNetwork("awdl0"))
    assert(parseNettopRow("19:00:38.5,apsd.370,538561,1506693,")! == (370, 538561, 1506693))
    assert(parseNettopRow("19:00:38.5,Google Chrome H.123,10,20,")!.pid == 123 && parseNettopRow("time,,bytes_in,bytes_out,") == nil)
    let nr = netRates(prev: [1: (100, 50), 2: (500, 0)], cur: [1: (300, 150), 2: (400, 0), 3: (9, 9)], dt: 2)
    assert(nr.count == 1 && nr[1]! == (100, 50), "new pid and reset counters skipped: \(nr)")
    if ProcessInfo.processInfo.environment["MACUTILS_NETTOP"] != nil {  // slow (~7 s): nettop streaming end to end
        let nt = NetTop()
        nt.refreshIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(7))
        let live = (1...99999).compactMap { nt.rate(pid_t($0)) }
        nt.refreshIfNeeded()  // within 10 s of the last run: must not start another
        print("nettop: \(live.count) pids with rates, busiest ↓\(shortBytes(live.map(\.0).max() ?? 0))/s")
        assert(!live.isEmpty, "nettop produced no per-process rates")
    }
    // disabled metrics aren't sampled
    let sp = Sampler()
    _ = sp.sample(procs: false, metrics: [])
    let off = sp.sample(procs: false, metrics: []).0
    assert(off.cores.isEmpty && off.memApp == 0 && off.volumes.isEmpty && off.gpuName.isEmpty && off.netIface.isEmpty, "nothing measured when all off")
    let only = sp.sample(procs: false, metrics: [.memory]).0
    assert(only.memApp > 0 && only.cores.isEmpty && only.volumes.isEmpty, "only memory")
    let ntOut = "time,,bytes_in,bytes_out,\n22:59:28.4,apsd.370,504816,911089,\n22:59:28.4,Google Chrome H.1731,1854933484,10088305,\n" +
        "time,,bytes_in,bytes_out,\n22:59:29.4,apsd.370,504816,911089,\n22:59:29.4,Google Chrome H.1731,1854935272,10088305,\n"
    let ntr = nettopRates(ntOut)
    assert(ntr[1731]! == (1788, 0) && ntr[370]! == (0, 0) && nettopRates("time,,x\n").isEmpty, "\(ntr)")
    let ib = interfaceBytes()
    assert(ib.rx > 0 && ib.tx > 0, "live interface counters \(ib)")
    var ns = Snapshot(); ns.netIn = 1_572_864; ns.netOut = 2048
    assert(valueText(.network, "io", ns) == "↓ 1.5M\n↑ 2K" && valueText(.network, "down", ns) == "↓1.5M" && Metric.network.isRate)
    assert(barPositions(widthsRightToLeft: [30, 60, 24], base: 300) == [300, 330, 390] && barPositionBase([]) == 300 && barPositionBase([320, 310]) == 310)
    assert(BarItem.allCases.allSatisfy { BarItem(rawValue: $0.rawValue) == $0 && !$0.title.isEmpty })
    // battery
    var raw: [String: Any] = ["CurrentCapacity": 92, "IsCharging": false, "ExternalConnected": false, "AvgTimeToEmpty": 417, "AvgTimeToFull": 65535,
                              "CycleCount": 317, "Temperature": 3060, "DesignCapacity": 6249, "NominalChargeCapacity": 5293,
                              "AppleRawCurrentCapacity": 4662, "InstantAmperage": NSNumber(value: UInt64(4_294_966_666)), "Voltage": 12608]
    var bi = batteryInfo(raw)
    assert(bi.present && bi.pct == 92 && bi.minutesLeft == 417 && bi.health == 85 && bi.tempC == 30.6 && bi.cycles == 317, "\(bi)")
    assert(abs(bi.watts - 7.94) < 0.05, "−630 mA × 12.6 V, wrapped amperage: \(bi.watts)")
    assert(batteryStatus(bi) == "6:57 remaining" && batterySymbol(bi) == "battery.100percent")
    raw["IsCharging"] = true; raw["ExternalConnected"] = true; raw["AvgTimeToFull"] = 65
    bi = batteryInfo(raw)
    assert(batteryStatus(bi) == "Charging · 1:05 until full" && batterySymbol(bi) == "battery.100percent.bolt")
    raw["AvgTimeToFull"] = 65535
    assert(batteryStatus(batteryInfo(raw)) == "Charging · calculating…")
    assert(!batteryInfo([:]).present)
    assert(parsePowerMode("System-wide power settings:\n powermode            1\n womp 1") == .low && parsePowerMode("x") == nil)
    var hist = appendHistory([[0, 50]], t: 100, pct: 49)
    assert(hist == [[0, 49]], "same 5-min bucket replaces the value")
    hist = appendHistory(hist, t: 400, pct: 48)
    assert(hist.count == 2 && appendHistory(hist, t: 90000, pct: 10) == [[90000, 10]], "drops >24 h")
    // sound, wifi extras, hotspot
    assert(volumeSymbol(0.8, muted: false) == "speaker.wave.3.fill" && volumeSymbol(0.2, muted: false) == "speaker.wave.1.fill"
           && volumeSymbol(0.8, muted: true) == "speaker.slash.fill" && volumeSymbol(nil, muted: false) == "speaker.wave.2.fill")
    assert(ipv4("lo0") == "127.0.0.1" && ipv4("nope0") == nil)
    assert(shouldJoinHotspot(enabled: true, power: true, connected: false, agentActive: true, hotspot: "iPhone"))
    assert(!shouldJoinHotspot(enabled: true, power: true, connected: false, agentActive: false, hotspot: "iPhone"), "no agent")
    assert(!shouldJoinHotspot(enabled: false, power: true, connected: false, agentActive: true, hotspot: "iPhone"), "off")
    assert(!shouldJoinHotspot(enabled: true, power: true, connected: true, agentActive: true, hotspot: "iPhone"), "still online")
    assert(!shouldJoinHotspot(enabled: true, power: true, connected: false, agentActive: true, hotspot: "  "), "no name")
    // Wi-Fi menu sections (Apple's: hotspot → known → other)
    let raw3 = [WifiNet(ssid: "Home", rssi: -50, secure: true, known: true), WifiNet(ssid: "Cafe", rssi: -70, secure: false, known: false),
                WifiNet(ssid: "James’s iPhone", rssi: -60, secure: true, known: true)]
    var ws = wifiSections(raw3, current: "Office", currentRSSI: -55, phones: ["James’s iPhone"], hotspotPref: "James’s iPhone")
    assert(ws.hotspots == ["James’s iPhone"] && ws.known.map(\.ssid) == ["Office", "Home"] && ws.other.map(\.ssid) == ["Cafe"], "\(ws)")
    ws = wifiSections(raw3, current: "Home", currentRSSI: -50, phones: [], hotspotPref: " ")
    assert(ws.hotspots.isEmpty && ws.known.map(\.ssid) == ["Home", "James’s iPhone"], "no phone → hotspot network is just known")
    // notch banners
    assert(notifyTargets(style: "notch", islandOn: true) == (true, false) && notifyTargets(style: "both", islandOn: true) == (true, true))
    assert(notifyTargets(style: "system", islandOn: true) == (false, true) && notifyTargets(style: "notch", islandOn: false) == (false, true))
    let bs = islandBannerSize(closed: CGSize(width: 208, height: 38), subtitle: true)
    assert(bs.width == 380 && bs.height == 88 && islandBannerSize(closed: CGSize(width: 400, height: 38), subtitle: false).width == 400 + 2 * 62)
    // banner duration
    let st = IslandState.shared
    st.show(IslandBanner(icon: "sparkle", tint: .orange, title: "t"), seconds: 0.3)
    RunLoop.main.run(until: Date().addingTimeInterval(0.6))
    assert(st.banner == nil, "timed banner dismissed")
    st.show(IslandBanner(icon: "sparkle", tint: .orange, title: "t"), seconds: 0)
    RunLoop.main.run(until: Date().addingTimeInterval(0.6))
    assert(st.banner != nil, "until-clicked banner stays")
    st.dismissBanner()
    // other apps' notifications → banner text
    var mb = mirrorBanner(["req": ["titl": "Hack Club", "subt": "general", "body": "hi"]], appName: "Slack")
    assert(mb?.title == "Hack Club" && mb?.subtitle == "general · hi", "\(String(describing: mb))")
    mb = mirrorBanner(["req": ["body": "hi", "titl": ""]], appName: "Slack")
    assert(mb?.title == "Slack" && mb?.subtitle == "hi", "no title → app name")
    assert(mirrorBanner(["req": [String: Any]()], appName: "Slack") == nil && mirrorBanner([:], appName: "x") == nil, "no text → nothing")
    let fj = { (recs: String) in #"{"data":[{"storeAssertionRecords":\#(recs),"storeInvalidationRecords":[{}]}]}"#.data(using: .utf8) }
    assert(focusActive(fj(#"[{"assertionUUID":"x"}]"#)) && !focusActive(fj("[]")) && !focusActive(nil) && !focusActive(Data("x".utf8)), "Focus on/off/unreadable")
    // unprompted banners (agents, low battery, updates) wait out a Focus; show() is for answers to what you just did
    st.alert(IslandBanner(icon: "sparkle", tint: .orange, title: "t"), seconds: 0)
    assert((st.banner != nil) == !focusOn, "alert follows Focus (on now: \(focusOn))")
    st.dismissBanner()
    st.show(IslandBanner(icon: "sparkle", tint: .orange, title: "t"), seconds: 0)
    assert(st.banner != nil, "show ignores Focus")
    st.dismissBanner()
    // Dictation: hold Fn ≥ 0.25 s records; a tap or Fn+key never does
    var fh = FnHold(), t1 = Date(timeIntervalSince1970: 0)
    assert(fh.fn(down: true, at: t1) == nil && fh.tick(t1 + 0.1) == nil, "not yet")
    assert(fh.tick(t1 + 0.3) == .start && fh.tick(t1 + 0.6) == nil, "starts once")
    assert(fh.fn(down: false, at: t1 + 2) == .finish, "release finishes")
    _ = fh.fn(down: true, at: t1); assert(fh.fn(down: false, at: t1 + 0.1) == nil && fh.tick(t1 + 0.3) == nil, "tap ignored")
    _ = fh.fn(down: true, at: t1); _ = fh.otherKey(); assert(fh.tick(t1 + 0.3) == nil, "Fn+key is a shortcut")
    assert(fh.fn(down: false, at: t1 + 0.4) == nil)
    _ = fh.fn(down: true, at: t1); _ = fh.tick(t1 + 0.3); assert(fh.otherKey() == .cancel && fh.fn(down: false, at: t1 + 1) == nil, "key mid-recording cancels")
    // Text Grab OCR: a rendered line reads back
    let ocrImg = NSImage(size: NSSize(width: 520, height: 90), flipped: false) { r in
        NSColor.white.setFill(); r.fill()
        ("Mac Utils Text Grab 42" as NSString).draw(at: NSPoint(x: 20, y: 25), withAttributes: [.font: NSFont.systemFont(ofSize: 36)])
        return true
    }
    let png = FileManager.default.temporaryDirectory.appendingPathComponent("textgrab-test.png")
    try? NSBitmapImageRep(data: ocrImg.tiffRepresentation!)!.representation(using: .png, properties: [:])!.write(to: png)
    var ocr: [String]?
    Task { ocr = try? await TextGrab.recognize(png) }
    let deadline = Date().addingTimeInterval(10)
    while ocr == nil, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    assert(ocr == ["Mac Utils Text Grab 42"], "OCR read \(ocr ?? [])")
    // Features: off hides a feature's page, bar items, tiles, modules and widgets; on restores them untouched
    assert(Feature.allCases.allSatisfy { f in f.pages.allSatisfy { Feature.of($0) == f } }, "each page has one owner")
    assert(Feature.allCases.filter { $0 != .dictation }.allSatisfy(\.on) && !Feature.dictation.on, "defaults")
    let savedTiles = QuickTile.saved, savedModules = IslandModule.enabled
    IslandModule.enabled = [.nowPlaying, .claude, .mixer]
    Prefs.d.set(false, forKey: Feature.claude.key); Prefs.d.set(false, forKey: Feature.mixer.key); Prefs.d.set(false, forKey: Feature.stats.key)
    assert(IslandModule.shown == [.nowPlaying] && IslandModule.enabled == [.nowPlaying, .claude, .mixer], "hidden, not forgotten")
    assert(!Feature.shows(Feature.of(BarItem.cpu)) && !Feature.shows(Feature.of(BarItem.sound)) && Feature.shows(Feature.of(BarItem.battery)))
    assert(!Feature.shows(Feature.of(QuickTile.builtin(.mixer))) && Feature.shows(Feature.of(QuickTile.builtin(.playPause))))
    assert(isHidden(.stats) && isHidden(.claude) && isHidden(.clock) == widgetOff(.clock))
    assert(!Feature.shows(Feature.of(SettingsPage.cpu)) && Feature.shows(Feature.of(SettingsPage.home)) && Feature.shows(Feature.of(SettingsPage.features)))
    Prefs.d.set(false, forKey: Feature.widgets.key)
    assert(Kind.allCases.allSatisfy(isHidden), "widgets off hides all")
    for f in [Feature.claude, .mixer, .stats, .widgets] { Prefs.d.removeObject(forKey: f.key) }
    assert(IslandModule.shown == [.nowPlaying, .claude, .mixer] && isHidden(.stats) == widgetOff(.stats), "back on")
    IslandModule.enabled = savedModules; QuickTile.saved = savedTiles
    // island ornaments: Core Animation loops, attached once the view is in a window
    func loopLayer<V: View>(_ v: V) -> CALayer? {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 40, height: 40), styleMask: .borderless, backing: .buffered, defer: false)
        w.contentView = NSHostingView(rootView: v.frame(width: 40, height: 40))
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        func find(_ v: NSView) -> SymbolLoop.LoopView? { (v as? SymbolLoop.LoopView) ?? v.subviews.lazy.compactMap(find).first }
        return w.contentView.flatMap(find)?.sym
    }
    let spin = loopLayer(StepSpin(size: 20)), spinAnim = spin?.animation(forKey: "loop") as? CAKeyframeAnimation
    assert(spin?.contents != nil && spinAnim?.keyPath == "transform.rotation.z" && spinAnim?.values?.count == 8, "sparkle spins in 8 steps")
    assert(spinAnim?.duration == 4 && spinAnim?.calculationMode == .discrete, "45° every 0.5 s, stepped")
    assert(((spinAnim?.values?[1] as? Double) ?? 0) < 0, "clockwise")
    let bars = loopLayer(MusicBars(playing: true)), barsAnim = bars?.animation(forKey: "loop") as? CAKeyframeAnimation
    assert(barsAnim?.keyPath == "contents" && barsAnim?.values?.count == 4, "waveform steps through 4 levels")
    print("feature tests ok")
}

/// Extra `--snapshot` renders for the newer features.
func featureShots(_ shot: (AnyView, String) -> Void) {
    shot(AnyView(SettingsDetail(page: .clipboard).frame(width: 700, height: 500).background(Color(nsColor: .windowBackgroundColor))), "settings-detail")
    shot(AnyView(RingView(tiles: QuickTile.defaults + [.app(path: "/Applications/Safari.app")], radius: 100, preview: true)
        .background(LinearGradient(colors: [.indigo, .teal], startPoint: .top, endPoint: .bottom))), "quick-ring")
    do {  // Files view after an export: file rows, captioned controls, status line
        let ft = FileTools.shared, saved = (ft.files, ft.message, ft.output)
        ft.files = ["/System/Library/Desktop Pictures/Mac Blue.heic", "/System/Library/Templates/Data/Library/User Pictures/Animals/Eagle.heic"].map { URL(fileURLWithPath: $0) }
        ft.message = "Exported 2 files. Originals unchanged."; ft.output = ft.files
        shot(AnyView(FileToolsView(inset: 16).frame(width: 640).background(.black).environment(\.colorScheme, .dark)), "files-view")
        // a screen recording, ready to shrink for a chat app (sparse file: real size, no disk)
        let movie = FileManager.default.temporaryDirectory.appendingPathComponent("Screen Recording 2026-12-09 at 4.12.08 PM.mov")
        if FileManager.default.createFile(atPath: movie.path, contents: nil), let handle = try? FileHandle(forWritingTo: movie) {
            try? handle.truncate(atOffset: 412_300_000); try? handle.close()
        }
        let savedVideo = (ft.videoEdge, ft.videoLimit, ft.destination)
        ft.files = [movie]; ft.videoEdge = 1080; ft.videoLimit = 25_000_000; ft.destination = URL(fileURLWithPath: NSHomeDirectory() + "/Desktop")
        ft.message = "Exported 1 file, 24.1 MB. Originals unchanged."; ft.output = [movie]
        shot(AnyView(FileToolsView(inset: 16).frame(width: 640).background(.black).environment(\.colorScheme, .dark)), "files-view-video")
        (ft.videoEdge, ft.videoLimit, ft.destination) = savedVideo
        try? FileManager.default.removeItem(at: movie)
        (ft.files, ft.message, ft.output) = saved
    }
    if let screen = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? NSScreen.main {
        NowPlaying.shared.start(); Events.shared.start(); ClaudeStore.shared.start(); Weather.shared.start(); Wifi.shared.start()
        RunLoop.main.run(until: Date().addingTimeInterval(2.5))  // let now playing / calendar / weather arrive
        for (name, mods) in [("island-open", IslandModule.defaults), ("island-open-all", IslandModule.allCases)] {
            let vm = IslandVM(screen: screen)
            vm.modules = mods; vm.open = true
            shot(AnyView(IslandView(vm: vm).frame(width: vm.size.width + 40, height: vm.size.height + 30).background(Color(white: 0.55))), name)
        }
        let savedMode = Prefs.d.object(forKey: "island.size.claude")
        Prefs.d.set("workspace", forKey: "island.size.claude")
        for tab in ["Sessions", "Terminal"] {
            Prefs.d.set(tab, forKey: "island.agentTab")
            let vm = IslandVM(screen: screen)
            vm.modules = [.claude]; vm.open = true
            shot(AnyView(IslandView(vm: vm).frame(width: vm.size.width + 40, height: vm.size.height + 30).background(Color(white: 0.55))), "island-open-agent-" + tab.lowercased())
        }
        Prefs.d.set(savedMode, forKey: "island.size.claude")
        for (name, files) in [("island-files-empty", [URL]()), ("island-files-two", [URL(fileURLWithPath: "/tmp/Invoice.pdf"), URL(fileURLWithPath: "/tmp/Photo.heic")])] {
            FileTools.shared.files = files
            let vm = IslandVM(screen: screen)
            vm.open = true; vm.filesMode = true
            let view = { AnyView(IslandView(vm: vm).frame(width: vm.size.width + 40, height: vm.size.height + 30).background(Color(white: 0.55))) }
            shot(view(), name + "-measure")  // first pass measures the Files view
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            shot(view(), name)
        }
        FileTools.shared.files = []
        shot(AnyView(SettingsDetail(page: .agents).frame(width: 760, height: 620).background(Color(nsColor: .windowBackgroundColor))), "settings-detail-agents")
        shot(AnyView(AgentWorkspace(tab: "Connections").frame(width: 760, height: 620).background(Color(nsColor: .windowBackgroundColor))), "agents-connections")
        shot(AnyView(AgentWorkspace(tab: "Terminals").frame(width: 760, height: 520).background(Color(nsColor: .windowBackgroundColor))), "agents-terminals")
        let saved = IslandModule.allCases.map { Prefs.d.object(forKey: "island.size." + $0.rawValue) }
        IslandModule.allCases.forEach { $0.small = true }
        let small = IslandVM(screen: screen)
        small.modules = IslandModule.allCases; small.open = true
        shot(AnyView(IslandView(vm: small).frame(width: small.size.width + 40, height: 220).background(Color(white: 0.55))), "island-open-small")
        for (m, v) in zip(IslandModule.allCases, saved) { Prefs.d.set(v, forKey: "island.size." + m.rawValue) }  // put the user's sizes back
        let closed = IslandVM(screen: screen)
        IslandState.shared.start()
        shot(AnyView(IslandView(vm: closed).frame(width: closed.size.width + 140, height: 60).background(Color(white: 0.55))), "island-closed")
    }
    Mixer.shared.start()
    shot(AnyView(MixerView(mixer: .shared, compact: true).padding(14).frame(width: 380).background(Color(nsColor: .windowBackgroundColor))), "mixer-panel")
    shot(AnyView(MenuBarItemsPage().frame(width: 640, height: 700)), "menubar-page")
    BatteryMonitor.shared.start(); Bluetooth.shared.start()
    RunLoop.main.run(until: Date().addingTimeInterval(1.5))
    let menuBg = Color(nsColor: .windowBackgroundColor)
    shot(AnyView(BatteryMenu(battery: .shared, stats: .shared).background(menuBg)), "battery-menu")
    shot(AnyView(BluetoothMenu(bt: .shared).background(menuBg)), "bluetooth-menu")
    shot(AnyView(SoundPanel(mixer: .shared) {}.background(menuBg)), "sound-panel")
    shot(AnyView(BatteryPage().frame(width: 640, height: 700)), "battery-page")
    if let screen = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? NSScreen.main {
        IslandState.shared.show(IslandBanner(icon: "sparkle", tint: .orange, title: "menuBar_ai is ready", subtitle: defaultAccount), seconds: 60)
        let vm = IslandVM(screen: screen)
        shot(AnyView(IslandView(vm: vm).frame(width: vm.size.width + 80, height: 120).background(Color(white: 0.55))), "island-banner")
        IslandState.shared.dismissBanner()
    }
    shot(AnyView(WifiView(wifi: .shared, compact: true).padding(12).frame(width: 320, height: 420).background(Color(nsColor: .windowBackgroundColor))), "wifi-panel")
}
