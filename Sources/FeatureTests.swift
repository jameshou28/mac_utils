import Foundation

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
    print("feature tests ok")
}
