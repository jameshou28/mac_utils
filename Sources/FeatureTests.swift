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
    print("feature tests ok")
}

/// Extra `--snapshot` renders for the newer features.
func featureShots(_ shot: (AnyView, String) -> Void) {
    Mixer.shared.start()
    shot(AnyView(MixerView(mixer: .shared, compact: true).padding(14).frame(width: 380).background(Color(nsColor: .windowBackgroundColor))), "mixer-panel")
    shot(AnyView(WifiView(wifi: .shared, compact: true).padding(12).frame(width: 320, height: 420).background(Color(nsColor: .windowBackgroundColor))), "wifi-panel")
}
