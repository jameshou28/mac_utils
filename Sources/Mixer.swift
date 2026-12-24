import AppKit
import AudioToolbox
import CoreAudio
import SwiftUI

// Volume mixer: output / system sounds / mic devices, plus per-app volume and per-app output device.
// Per-app audio uses Core Audio process taps (macOS 14.4+): the app's audio is tapped (and muted at the
// system output), then played back with our gain through a private aggregate device on the chosen output.
// No tap exists for an app at 100% on the default device, so it's untouched. Needs "System Audio Recording".

// MARK: - Core Audio helpers

func caAddr(_ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
            _ el: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: el)
}
func caGet<T>(_ obj: AudioObjectID, _ addr: AudioObjectPropertyAddress, _ initial: T) -> T? {
    var a = addr, v = initial, size = UInt32(MemoryLayout<T>.size)
    return AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &v) == noErr ? v : nil
}
@discardableResult func caSet<T>(_ obj: AudioObjectID, _ addr: AudioObjectPropertyAddress, _ value: T) -> Bool {
    var a = addr, v = value
    return AudioObjectSetPropertyData(obj, &a, 0, nil, UInt32(MemoryLayout<T>.size), &v) == noErr
}
func caArray<T>(_ obj: AudioObjectID, _ addr: AudioObjectPropertyAddress, _ zero: T) -> [T] {
    var a = addr, size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(obj, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
    var out = [T](repeating: zero, count: Int(size) / MemoryLayout<T>.stride)
    guard AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &out) == noErr else { return [] }
    return Array(out.prefix(Int(size) / MemoryLayout<T>.stride))
}
func caString(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String? {
    var a = caAddr(sel), size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    var v: Unmanaged<CFString>?
    guard AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &v) == noErr, let v else { return nil }
    return v.takeRetainedValue() as String
}
let systemObject = AudioObjectID(kAudioObjectSystemObject)

struct AudioDevice: Identifiable, Hashable {
    let id: AudioObjectID, uid: String, name: String, outputs: Bool, inputs: Bool, transport: UInt32
}

func audioDevices() -> [AudioDevice] {
    caArray(systemObject, caAddr(kAudioHardwarePropertyDevices), AudioObjectID(0)).compactMap { d in
        guard let uid = caString(d, kAudioDevicePropertyDeviceUID), let name = caString(d, kAudioObjectPropertyName) else { return nil }
        let outs = !caArray(d, caAddr(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput), AudioObjectID(0)).isEmpty
        let ins = !caArray(d, caAddr(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput), AudioObjectID(0)).isEmpty
        let t = caGet(d, caAddr(kAudioDevicePropertyTransportType), UInt32(0)) ?? 0
        return AudioDevice(id: d, uid: uid, name: name, outputs: outs, inputs: ins, transport: t)
    }
}

func defaultDevice(_ sel: AudioObjectPropertySelector) -> AudioObjectID { caGet(systemObject, caAddr(sel), AudioObjectID(0)) ?? 0 }
func setDefaultDevice(_ sel: AudioObjectPropertySelector, _ id: AudioObjectID) { caSet(systemObject, caAddr(sel), id) }

/// Device volume 0–1 (main volume, else channel 1).
func deviceVolume(_ d: AudioObjectID, input: Bool = false) -> Float? {
    let scope = input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput
    return caGet(d, caAddr(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope), Float32(0))
        ?? caGet(d, caAddr(kAudioDevicePropertyVolumeScalar, scope), Float32(0))
        ?? caGet(d, caAddr(kAudioDevicePropertyVolumeScalar, scope, 1), Float32(0))
}
func setDeviceVolume(_ d: AudioObjectID, _ v: Float, input: Bool = false) {
    let scope = input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput
    if caSet(d, caAddr(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope), Float32(v)) { return }
    if caSet(d, caAddr(kAudioDevicePropertyVolumeScalar, scope), Float32(v)) { return }
    for ch: UInt32 in [1, 2] { caSet(d, caAddr(kAudioDevicePropertyVolumeScalar, scope, ch), Float32(v)) }
}

/// Sound menu bar panel: title, the mixer, "Sound Settings…" — sized to its content.
struct SoundPanel: View {
    @ObservedObject var mixer: Mixer
    let settings: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Sound").font(.system(size: 13, weight: .bold)).padding(.horizontal, 8)
            MixerView(mixer: mixer, compact: true).padding(.horizontal, 8)
            Divider().padding(.horizontal, 8)
            HoverRow(action: settings) { Text("Sound Settings…").font(.system(size: 13)) }
        }
        .padding(6).padding(.top, 6)
        .frame(width: menuWidth)  // same width as Apple's menus
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Menu bar speaker for a volume 0–1 (nil = device has no volume control).
func volumeSymbol(_ v: Float?, muted: Bool) -> String {
    guard let v else { return "speaker.wave.2.fill" }
    if muted || v < 0.001 { return "speaker.slash.fill" }
    return v < 0.34 ? "speaker.wave.1.fill" : v < 0.67 ? "speaker.wave.2.fill" : "speaker.wave.3.fill"
}

/// Headphones = Bluetooth, or the built-in output switched to its headphone jack.
func isHeadphones(_ d: AudioDevice) -> Bool {
    if d.transport == kAudioDeviceTransportTypeBluetooth || d.transport == kAudioDeviceTransportTypeBluetoothLE { return true }
    let src = caGet(d.id, caAddr(kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput), UInt32(0))
    return src == 0x6864_706E  // 'hdpn'
}

// MARK: - Which app a sound belongs to

@_silgen_name("responsibility_get_pid_responsible_for_pid") private func responsiblePid(_ pid: pid_t) -> pid_t

/// The regular (Dock) app that owns `pid`: itself, its responsible process (WebKit/XPC helpers), or a parent (Chrome helpers, CLI tools → terminal).
func ownerApp(_ pid: pid_t) -> NSRunningApplication? {
    var seen = Set<pid_t>(), queue = [pid, responsiblePid(pid)]
    while let p = queue.first, seen.count < 12 {
        queue.removeFirst()
        guard p > 1, seen.insert(p).inserted else { continue }
        if let a = NSRunningApplication(processIdentifier: p), a.activationPolicy == .regular { return a }
        queue.append(parentPid(p))
    }
    return nil
}

struct AppAudio: Identifiable, Equatable {
    var id: String { bundleID }
    let bundleID: String, name: String, pid: pid_t
    var objects: [AudioObjectID]
    var active: Bool
    static func == (a: AppAudio, b: AppAudio) -> Bool { a.bundleID == b.bundleID && a.objects == b.objects && a.active == b.active }
}

/// Audio process objects grouped by owning app (our own process excluded).
func audioApps() -> [AppAudio] {
    var byApp: [String: AppAudio] = [:]
    for o in caArray(systemObject, caAddr(kAudioHardwarePropertyProcessObjectList), AudioObjectID(0)) {
        guard let pid = caGet(o, caAddr(kAudioProcessPropertyPID), pid_t(0)), pid > 0, pid != getpid(),
              let app = ownerApp(pid), app.processIdentifier != getpid() else { continue }
        let bid = app.bundleIdentifier ?? "pid.\(app.processIdentifier)"
        let running = (caGet(o, caAddr(kAudioProcessPropertyIsRunningOutput), UInt32(0)) ?? 0) != 0
        if byApp[bid] == nil {
            byApp[bid] = AppAudio(bundleID: bid, name: app.localizedName ?? bid, pid: app.processIdentifier, objects: [], active: false)
        }
        byApp[bid]!.objects.append(o)
        byApp[bid]!.active = byApp[bid]!.active || running
    }
    return byApp.values.map { var a = $0; a.objects.sort(); return a }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
}

// MARK: - Mixing (realtime)

/// Copies the stereo tap into every output buffer with `gain` (mono outputs get L+R/2, extra channels repeat R).
func mixInto(_ out: UnsafeMutableAudioBufferListPointer, from input: AudioBuffer?, gain: Float) {
    let src = input.flatMap { $0.mData?.assumingMemoryBound(to: Float.self) }
    let inCh = Int(input?.mNumberChannels ?? 2), inFrames = src == nil ? 0 : Int(input!.mDataByteSize) / (4 * max(1, inCh))
    for b in out {
        guard let dst = b.mData?.assumingMemoryBound(to: Float.self) else { continue }
        let ch = Int(max(1, b.mNumberChannels)), frames = Int(b.mDataByteSize) / (4 * ch), n = min(frames, inFrames)
        if let src {
            for f in 0..<n {
                let l = src[f * inCh], r = inCh > 1 ? src[f * inCh + 1] : l
                if ch == 1 { dst[f] = (l + r) * 0.5 * gain; continue }
                for c in 0..<ch { dst[f * ch + c] = (c == 0 ? l : r) * gain }
            }
        }
        if n < frames { (dst + n * ch).update(repeating: 0, count: (frames - n) * ch) }
    }
}

/// One app's tap → private aggregate on `deviceUID` → our IOProc applying `gain`.
final class TapEngine {
    let objects: [AudioObjectID], deviceUID: String
    let gain = UnsafeMutablePointer<Float>.allocate(capacity: 1)  // read on the audio thread; aligned Float writes are atomic on arm64/x86
    let peak = UnsafeMutablePointer<Float>.allocate(capacity: 1)  // loudest input sample seen (0 = TCC is giving us silence)
    private var tap = AudioObjectID(kAudioObjectUnknown), agg = AudioObjectID(kAudioObjectUnknown)
    private var proc: AudioDeviceIOProcID?
    static let teardown = DispatchQueue(label: "menubarai.mixer.teardown")

    init(objects: [AudioObjectID], deviceUID: String, gain g: Float) throws {
        self.objects = objects; self.deviceUID = deviceUID
        gain.pointee = g
        peak.pointee = 0
        let desc = CATapDescription(stereoMixdownOfProcesses: objects)
        desc.uuid = UUID()
        desc.muteBehavior = .mutedWhenTapped
        desc.isPrivate = true
        desc.name = "Mac Utils Mixer"
        var err = AudioHardwareCreateProcessTap(desc, &tap)
        guard err == noErr else { throw MixerError.tap(err) }
        let dict: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Mac Utils Mixer",
            kAudioAggregateDeviceUIDKey: "menubarai.mixer." + UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceMainSubDeviceKey: deviceUID,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: deviceUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: desc.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]],
            kAudioAggregateDeviceTapAutoStartKey: true,
        ]
        err = AudioHardwareCreateAggregateDevice(dict as CFDictionary, &agg)
        guard err == noErr else { stop(); throw MixerError.aggregate(err) }
        let gp = gain, pk = peak
        err = AudioDeviceCreateIOProcIDWithBlock(&proc, agg, nil) { _, inData, _, outData, _ in
            let ins = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
            if let b = ins.last, let d = b.mData?.assumingMemoryBound(to: Float.self) {
                for i in 0..<Int(b.mDataByteSize) / 4 where abs(d[i]) > pk.pointee { pk.pointee = abs(d[i]) }
            }
            // the tap is the aggregate's last input stream (a device with a mic lists its own inputs first)
            mixInto(UnsafeMutableAudioBufferListPointer(outData), from: ins.last, gain: gp.pointee)
        }
        guard err == noErr, let proc else { stop(); throw MixerError.ioproc(err) }
        err = AudioDeviceStart(agg, proc)
        guard err == noErr else { stop(); throw MixerError.ioproc(err) }
    }

    func stop() {
        let (tap, agg, proc, gain, peak) = (tap, agg, proc, gain, peak)
        self.tap = AudioObjectID(kAudioObjectUnknown); self.agg = AudioObjectID(kAudioObjectUnknown); self.proc = nil
        // ponytail: off the main thread, a wedged device can block these calls for seconds
        TapEngine.teardown.async {
            if let proc { AudioDeviceStop(agg, proc); AudioDeviceDestroyIOProcID(agg, proc) }
            if agg != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(agg) }
            if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
            gain.deallocate(); peak.deallocate()
        }
    }
}

enum MixerError: Error { case tap(OSStatus), aggregate(OSStatus), ioproc(OSStatus) }

// MARK: - Model

final class Mixer: ObservableObject {
    static let shared = Mixer()
    @Published private(set) var devices: [AudioDevice] = []
    @Published private(set) var apps: [AppAudio] = []
    @Published private(set) var output: AudioObjectID = 0
    @Published private(set) var systemOutput: AudioObjectID = 0
    @Published private(set) var input: AudioObjectID = 0
    @Published var outVolume: Float = 0
    @Published var inVolume: Float = 0
    @Published private(set) var error: String?
    private var engines: [String: TapEngine] = [:]
    private var started = false
    private var lastOut: AudioDevice?
    private var poll: Timer?
    /// Last time each app was heard playing; taps live only while an app plays (+grace) so macOS's
    /// "using system audio recording" indicator isn't on permanently.
    private var lastHeard: [String: Date] = [:]
    private var activityPoll: Timer?

    var outputs: [AudioDevice] { devices.filter(\.outputs) }
    var inputs: [AudioDevice] { devices.filter(\.inputs) }

    static func gain(_ bid: String) -> Float { Float(Prefs.d.object(forKey: "mixer.gain." + bid) as? Double ?? 1) }
    static func route(_ bid: String) -> String? { Prefs.d.string(forKey: "mixer.route." + bid) }

    /// Listens for device / default / process changes for the app's lifetime; builds engines for saved settings.
    func start() {
        guard !started else { return }
        started = true
        let q = DispatchQueue.main
        for sel in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultInputDevice,
                    kAudioHardwarePropertyDefaultSystemOutputDevice, kAudioHardwarePropertyProcessObjectList] {
            var a = caAddr(sel)
            AudioObjectAddPropertyListenerBlock(systemObject, &a, q) { [weak self] _, _ in self?.refreshSoon() }
        }
        refresh()
    }

    /// Browsers create and drop audio process objects constantly; coalesce those notifications into one refresh per 0.5 s.
    private var refreshPending = false
    func refreshSoon() {
        guard !refreshPending else { return }
        refreshPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.refreshPending = false; self.refresh() }
    }

    /// While a mixer view is on screen, also poll volumes and which apps are playing.
    /// Whether some mixer view is on screen (Sound panel, Settings › Volume Mixer, the open island's volume module).
    /// Checked on every poll: a hidden panel never gets onDisappear, so a counter leaked and polled forever.
    var viewers: [() -> Bool] = []
    private var visible: Bool { panel?.isVisible == true || viewers.contains { $0() } }

    func watch(_ on: Bool) {
        start()
        guard on, poll == nil else { return }
        refresh()
        poll = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.visible { self.refresh() } else { self.poll?.invalidate(); self.poll = nil }
        }
        poll?.tolerance = 0.3
    }

    func refresh() {
        guard Feature.mixer.on else { return }  // off: no engines, no rebuilds from device events
        let d = audioDevices()
        if d != devices { devices = d }
        let o = defaultDevice(kAudioHardwarePropertyDefaultOutputDevice)
        if o != output {
            // "lower volume when headphones disconnect"
            if let prev = lastOut, isHeadphones(prev), prev.id != o, Prefs.d.bool(forKey: "mixer.headphoneDrop") {
                let level = Float(Prefs.d.object(forKey: "mixer.headphoneLevel") as? Double ?? 0.25)
                if let v = deviceVolume(o), v > level { setDeviceVolume(o, level) }
            }
            output = o
        }
        lastOut = d.first { $0.id == o }
        systemOutput = defaultDevice(kAudioHardwarePropertyDefaultSystemOutputDevice)
        input = defaultDevice(kAudioHardwarePropertyDefaultInputDevice)
        let ov = deviceVolume(output) ?? 0, iv = deviceVolume(input, input: true) ?? 0
        if ov != outVolume { outVolume = ov }  // every @Published set redraws its views, even with an equal value
        if iv != inVolume { inVolume = iv }
        let a = audioApps()
        if a != apps { apps = a }
        reconcile()
    }

    func setOutput(_ id: AudioObjectID) { setDefaultDevice(kAudioHardwarePropertyDefaultOutputDevice, id); refresh() }
    func setSystemOutput(_ id: AudioObjectID) { setDefaultDevice(kAudioHardwarePropertyDefaultSystemOutputDevice, id); refresh() }
    func setInput(_ id: AudioObjectID) { setDefaultDevice(kAudioHardwarePropertyDefaultInputDevice, id); refresh() }
    func setOutVolume(_ v: Float) { outVolume = v; setDeviceVolume(output, v) }
    func setInVolume(_ v: Float) { inVolume = v; setDeviceVolume(input, v, input: true) }

    func setGain(_ bid: String, _ g: Float) {
        Prefs.d.set(Double(g), forKey: "mixer.gain." + bid)
        if let e = engines[bid] { e.gain.pointee = g; if g < 0.999 || Mixer.route(bid) != nil { return } }
        reconcile()
    }
    func setRoute(_ bid: String, _ uid: String?) {
        Prefs.d.set(uid, forKey: "mixer.route." + bid)
        reconcile()
    }

    /// Engines exist exactly for running apps with a gain below 100% or their own output device.
    func reconcile() {
        let defaultUID = devices.first { $0.id == output }?.uid
        var keep = Set<String>()
        var wanted = false, failed: String?
        for a in apps {
            let g = Mixer.gain(a.bundleID), route = Mixer.route(a.bundleID).flatMap { r in devices.contains { $0.uid == r } ? r : nil }
            guard g < 0.999 || route != nil, let uid = route ?? defaultUID else { continue }
            wanted = true
            if a.active { lastHeard[a.bundleID] = Date() }
            // ponytail: 5 s grace covers gaps between tracks; the first ms of a new sound may hit the default device.
            guard let heard = lastHeard[a.bundleID], Date().timeIntervalSince(heard) < 5 else { continue }
            keep.insert(a.bundleID)
            if let e = engines[a.bundleID], e.objects == a.objects, e.deviceUID == uid { e.gain.pointee = g; continue }
            engines.removeValue(forKey: a.bundleID)?.stop()
            do { engines[a.bundleID] = try TapEngine(objects: a.objects, deviceUID: uid, gain: g) }
            catch {
                failed = "Couldn't control \(a.name)'s audio (\(error)). Allow System Audio Recording for Mac Utils in Privacy & Security."
                NSLog("mixer: \(a.name): \(error)")
            }
        }
        for (bid, e) in engines where !keep.contains(bid) { e.stop(); engines.removeValue(forKey: bid) }
        if failed != error { error = failed }
        // Process-list events don't fire on play/pause, so poll IsRunningOutput while any app has a setting.
        // Only IsRunningOutput is read each second (one HAL call per process object); the full refresh, which
        // re-enumerates every device and process, runs only when an app starts or stops playing.
        if wanted, activityPoll == nil {
            let t = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.checkActivity() }
            t.tolerance = 0.2
            activityPoll = t
        } else if !wanted { activityPoll?.invalidate(); activityPoll = nil }
    }

    private func checkActivity() {
        let flipped = apps.contains { a in
            a.active != a.objects.contains { (caGet($0, caAddr(kAudioProcessPropertyIsRunningOutput), UInt32(0)) ?? 0) != 0 }
        }
        // Live taps: note who is still playing and release after the grace. Failed ones: retry (permission may be on now).
        // Works from the cached lists, so nothing is re-enumerated.
        if flipped { refresh() } else if !engines.isEmpty || error != nil { reconcile() }
    }

    var activeEngines: Int { engines.count }
    func stopAll() { engines.values.forEach { $0.stop() }; engines.removeAll(); activityPoll?.invalidate(); activityPoll = nil }

    // MARK: panel + Sound menu bar icon
    private var panel: FloatPanel?
    func togglePanel(below anchor: NSRect? = nil) {
        if panel?.isVisible == true { return panel!.hide() }
        let p = panel ?? FloatPanel(size: NSSize(width: menuWidth, height: 300), fit: true, SoundPanel(mixer: self) { [weak self] in
            self?.panel?.hide()
            openSettingsPage(.mixer)
        })
        panel = p
        p.show(below: anchor)
    }

    private var soundTimer: Timer?
    private var iconDevice = AudioObjectID(0), iconListener: AudioObjectPropertyListenerBlock?, defaultListener: AudioObjectPropertyListenerBlock?
    private let iconAddrs = [caAddr(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioObjectPropertyScopeOutput),
                             caAddr(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput)]
    func registerMenuBar() {
        MenuBar.shared.register(.sound, remove: { [weak self] in self?.unwatchIcon() }) { [weak self] it in
            guard let self else { return }
            it.button?.target = self
            it.button?.action = #selector(self.clickSound)
            // volume/mute listeners on the default output (moved when it changes); a slow poll backs up devices that
            // don't notify
            self.unwatchIcon()
            var a = caAddr(kAudioHardwarePropertyDefaultOutputDevice)
            let l: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.watchIconDevice(); self?.updateSoundIcon() }
            AudioObjectAddPropertyListenerBlock(systemObject, &a, .main, l)
            self.defaultListener = l
            self.watchIconDevice()
            let t = Timer(timeInterval: 10, repeats: true) { [weak self] _ in self?.updateSoundIcon() }
            t.tolerance = 2
            RunLoop.main.add(t, forMode: .common)
            self.soundTimer = t
            self.lastSymbol = ""  // fresh item has no image yet
            self.updateSoundIcon()
        }
    }
    private func watchIconDevice() {
        let d = defaultDevice(kAudioHardwarePropertyDefaultOutputDevice)
        guard d != iconDevice else { return }
        removeIconListener()
        guard d != 0 else { return }
        let l: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.updateSoundIcon() }
        for addr in iconAddrs { var a = addr; AudioObjectAddPropertyListenerBlock(d, &a, .main, l) }
        iconDevice = d
        iconListener = l
    }
    private func removeIconListener() {
        if let l = iconListener, iconDevice != 0 { for addr in iconAddrs { var a = addr; AudioObjectRemovePropertyListenerBlock(iconDevice, &a, .main, l) } }
        iconDevice = 0
        iconListener = nil
    }
    private func unwatchIcon() {
        soundTimer?.invalidate(); soundTimer = nil
        removeIconListener()
        if let l = defaultListener { var a = caAddr(kAudioHardwarePropertyDefaultOutputDevice); AudioObjectRemovePropertyListenerBlock(systemObject, &a, .main, l) }
        defaultListener = nil
    }
    @objc private func clickSound() { togglePanel(below: anchorRect(MenuBar.shared[.sound])) }
    private var lastSymbol = ""
    private func updateSoundIcon() {
        let d = defaultDevice(kAudioHardwarePropertyDefaultOutputDevice)
        let muted = (caGet(d, caAddr(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput), UInt32(0)) ?? 0) != 0
        let sym = volumeSymbol(deviceVolume(d), muted: muted)
        guard sym != lastSymbol, let btn = MenuBar.shared[.sound]?.button else { return }
        lastSymbol = sym
        btn.image = NSImage(systemSymbolName: sym, accessibilityDescription: "Sound")
    }
}

// MARK: - Views

/// Green track slider like the screenshot's mixer.
struct MixSlider: View {
    @Binding var value: Float
    var body: some View {
        Slider(value: Binding(get: { Double(value) }, set: { value = Float($0) }), in: 0...1).labelsHidden().tint(accent).controlSize(.small)
    }
}

/// In the menu bar panel pickers are bordered popups capped at `max`; in a Settings form they draw compactly
/// at the leading edge of whatever box they get, so there they hug their content (flush right after the Spacer).
struct PickerWidth: ViewModifier {
    let compact: Bool, max: CGFloat
    func body(content: Content) -> some View {
        if compact { content.frame(maxWidth: max) } else { content.fixedSize() }
    }
}

struct MixerView: View {
    @ObservedObject var mixer: Mixer
    var compact = false
    @AppStorage("mixer.hideInactive") private var hideInactive = false
    @State private var gains: [String: Float] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 8 : 12) {
            deviceRow("speaker.wave.2", "Output", mixer.outputs, mixer.output, mixer.setOutput)
            HStack(spacing: 10) {
                Image(systemName: "speaker.wave.2").foregroundStyle(.secondary).frame(width: 20)
                MixSlider(value: Binding(get: { mixer.outVolume }, set: { mixer.setOutVolume($0) }))
                pct(mixer.outVolume)
            }
            deviceRow("bell", "System sounds", mixer.outputs, mixer.systemOutput, mixer.setSystemOutput)
            if !compact {
                deviceRow("mic", "Microphone", mixer.inputs, mixer.input, mixer.setInput)
                HStack(spacing: 10) {
                    Image(systemName: "mic").foregroundStyle(.secondary).frame(width: 20)
                    MixSlider(value: Binding(get: { mixer.inVolume }, set: { mixer.setInVolume($0) }))
                    pct(mixer.inVolume)
                }
            }
            Divider()
            let apps = mixer.apps.filter { !hideInactive || $0.active }
            if apps.isEmpty {
                Text("No apps are using audio").foregroundStyle(.secondary).font(.system(size: 12)).frame(maxWidth: .infinity).padding(.vertical, 8)
            }
            ForEach(apps) { appRow($0) }
            if let e = mixer.error { Text(e).font(.system(size: 11)).foregroundStyle(.orange) }
        }
        .onAppear { mixer.watch(true) }
        .onDisappear { mixer.watch(false) }
    }

    func pct(_ v: Float) -> some View {
        Text("\(Int((v * 100).rounded()))%").monospacedDigit().foregroundStyle(.secondary).frame(width: 40, alignment: .trailing)
    }

    func deviceRow(_ icon: String, _ title: String, _ list: [AudioDevice], _ sel: AudioObjectID, _ set: @escaping (AudioObjectID) -> Void) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(.secondary).frame(width: 20)
            Text(title)
            Spacer()
            Picker("", selection: Binding(get: { sel }, set: set)) {
                ForEach(list) { d in Text(d.name).tag(d.id) }
            }
            .labelsHidden().modifier(PickerWidth(compact: compact, max: 150))
        }
    }

    func appRow(_ a: AppAudio) -> some View {
        let g = gains[a.bundleID] ?? Mixer.gain(a.bundleID)
        let icon = NSRunningApplication(processIdentifier: a.pid)?.icon ?? NSWorkspace.shared.icon(for: .application)
        return HStack(alignment: .top, spacing: 12) {
            Image(nsImage: icon).resizable().frame(width: compact ? 28 : 38, height: compact ? 28 : 38)
                .overlay(alignment: .bottomTrailing) {
                    if a.active { Circle().fill(.green).frame(width: 8, height: 8).overlay(Circle().stroke(.black.opacity(0.4), lineWidth: 1)) }
                }
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(a.name).font(.system(size: compact ? 12 : 13, weight: .semibold)).lineLimit(1)
                    Spacer()
                    Menu {
                        Button("Mute") { setGain(a, 0) }
                        Button("Reset to 100%, default device") { setGain(a, 1); mixer.setRoute(a.bundleID, nil) }
                        if compact { Divider(); routePicker(a, label: "Output") }  // the narrow panel has no room for it inline
                    } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    if !compact { routePicker(a, label: "").labelsHidden().modifier(PickerWidth(compact: false, max: 0)) }
                }
                if compact, let uid = Mixer.route(a.bundleID), let d = mixer.outputs.first(where: { $0.uid == uid }) {
                    Text("→ \(d.name)").font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                }
                HStack(spacing: 8) {
                    MixSlider(value: Binding(get: { g }, set: { setGain(a, $0) }))
                    pct(g)
                    Button { setGain(a, g > 0 ? 0 : 1) } label: {
                        Image(systemName: g == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill").frame(width: 18)
                    }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
        }
    }

    func routePicker(_ a: AppAudio, label: String) -> some View {
        Picker(label, selection: Binding(get: { Mixer.route(a.bundleID) ?? "" }, set: { mixer.setRoute(a.bundleID, $0.isEmpty ? nil : $0) })) {
            Text("Default").tag("")
            ForEach(mixer.outputs) { Text($0.name).tag($0.uid) }
        }
    }

    func setGain(_ a: AppAudio, _ v: Float) {
        gains[a.bundleID] = v
        mixer.setGain(a.bundleID, v)
    }
}

struct MixerPage: View {
    @ObservedObject var mixer = Mixer.shared
    @AppStorage("mixer.hideInactive") private var hideInactive = false
    @AppStorage("mixer.headphoneDrop") private var headphoneDrop = false
    @AppStorage("mixer.headphoneLevel") private var headphoneLevel = 0.25

    var body: some View {
        Form {
            Section { MixerView(mixer: mixer) } header: { Text("Volume mixer") } footer: {
                Text("The first change asks for System Audio Recording permission. Apps at 100% on the default output are left alone.")
            }
            Section("Options") {
                BarToggle(item: .sound, title: "Sound icon in the menu bar")
                Toggle("Hide inactive apps", isOn: $hideInactive)
                Toggle(isOn: $headphoneDrop) {
                    Text("Lower volume when headphones disconnect")
                    Text("Uses the level below if the new output is louder.")
                }
                if headphoneDrop {
                    LabeledContent("Lower to") {
                        HStack { Slider(value: $headphoneLevel, in: 0...1).frame(width: 180); Text("\(Int(headphoneLevel * 100))%").monospacedDigit() }
                    }
                }
                ModuleToggle(title: "Show volume in the island", key: IslandModule.mixer.rawValue)
                TileToggle(title: "Show in the quick panel", tile: .builtin(.mixer))
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Volume Mixer")
    }
}

/// `--test-tap`: tap a short afplay loop at 20% for 2 s through the real engine, then tear down.
func testTap() {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
    p.arguments = ["-t", "4", "/System/Library/Sounds/Submarine.aiff"]
    try! p.run()
    Thread.sleep(forTimeInterval: 0.7)
    let objs = caArray(systemObject, caAddr(kAudioHardwarePropertyProcessObjectList), AudioObjectID(0))
        .filter { caGet($0, caAddr(kAudioProcessPropertyPID), pid_t(0)) == p.processIdentifier }
    print("afplay objects: \(objs)")
    let uid = audioDevices().first { $0.id == defaultDevice(kAudioHardwarePropertyDefaultOutputDevice) }!.uid
    do {
        let e = try TapEngine(objects: objs, deviceUID: uid, gain: 0.2)
        Thread.sleep(forTimeInterval: 2)
        print("input peak \(e.peak.pointee)")
        e.stop()
        Thread.sleep(forTimeInterval: 0.5)
        print("tap ok on \(uid)")
    } catch { print("tap failed: \(error)") }
    p.terminate()
}
