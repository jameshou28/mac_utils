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
    print("feature tests ok")
}

/// Extra `--snapshot` renders for the newer features.
func featureShots(_ shot: (AnyView, String) -> Void) {
}
