import AppKit
import AVFAudio
import AVFoundation
import Carbon.HIToolbox
import Speech
import SwiftUI

/// Hold Fn → record; release → transcribe on-device (SpeechTranscriber) and type it into the app that was in front.
/// Pure Fn logic: a short hold starts recording (so Fn+key shortcuts never do); any other key cancels.
struct FnHold {
    enum Action: Equatable { case start, finish, cancel }
    static let delay = 0.25
    private(set) var down: Date?, combo = false, recording = false

    mutating func fn(down isDown: Bool, at t: Date) -> Action? {
        if isDown { down = t; combo = false; return nil }
        defer { down = nil; recording = false }
        return recording ? .finish : nil
    }
    /// Another key or modifier while Fn is held: it's a shortcut, not dictation.
    mutating func otherKey() -> Action? {
        guard down != nil else { return nil }
        combo = true
        if recording { recording = false; return .cancel }
        return nil
    }
    mutating func tick(_ t: Date) -> Action? {
        guard let d = down, !combo, !recording, t.timeIntervalSince(d) >= Self.delay else { return nil }
        recording = true
        return .start
    }
}

enum DictationError: LocalizedError {
    case noMic, noModel, unsupported
    var errorDescription: String? {
        switch self {
        case .noMic: return "Allow the microphone in Settings › Dictation"
        case .noModel: return "Install the speech model in Settings › Dictation"
        case .unsupported: return "On-device speech isn't available for this language"
        }
    }
}

final class Dictation: ObservableObject {
    static let shared = Dictation()
    static var enabled: Bool { Prefs.d.bool(forKey: "dictation.enabled") }  // off until turned on: it needs the mic
    enum Phase { case recording, transcribing }
    @Published private(set) var phase: Phase? {
        didSet {
            // island turned off: bring it up just for dictation, then take it down again
            if !Island.enabled, (oldValue == nil) != (phase == nil) { Island.shared.rebuild() }
            IslandState.shared.update()
        }
    }
    @Published private(set) var level: CGFloat = 0  // mic loudness 0…1 while recording (island meter)
    private var lastLevel = Date.distantPast
    private var buffers = 0, peak: CGFloat = 0
    var onText: ((String) -> Void)?  // --dictate-test: print instead of typing
    var activity: IslandActivity? { phase.map { .dictation(recording: $0 == .recording) } }
    /// `--dictate-cancel-test`: is an engine of ours still recording?
    var capturing: Bool { engine?.isRunning == true }

    private var fn = FnHold()
    private var monitors: [Any] = []
    private var engine: AVAudioEngine?
    private var configObserver: NSObjectProtocol?
    private var analyzer: SpeechAnalyzer?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var text: Task<String, Error>?
    private var starting: Task<Void, Error>?
    private var target: NSRunningApplication?, focused: AXUIElement?

    func setUp() {
        apply()
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in self?.apply() }
    }

    /// Fn monitors exist only while enabled; turning it off also tears down any recording.
    private func apply() {
        if Dictation.enabled, monitors.isEmpty {
            let flags: (NSEvent) -> Void = { [weak self] e in self?.flagsChanged(e) }
            let key: (NSEvent) -> Void = { [weak self] _ in self?.handle(self?.fn.otherKey()) }
            monitors = [NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: flags) as Any,
                        NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: key) as Any,
                        NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { flags($0); return $0 } as Any,
                        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { key($0); return $0 } as Any]
        } else if !Dictation.enabled, !monitors.isEmpty {
            monitors.forEach(NSEvent.removeMonitor)
            monitors = []
            fn = FnHold()
            cancel()
        }
    }

    private func flagsChanged(_ e: NSEvent) {
        let others: NSEvent.ModifierFlags = [.command, .control, .option, .shift]
        guard e.keyCode == UInt16(kVK_Function) else {
            if !e.modifierFlags.intersection(others).isEmpty { handle(fn.otherKey()) }
            return
        }
        let down = e.modifierFlags.contains(.function)
        if down, !e.modifierFlags.intersection(others).isEmpty { return }  // Fn as part of a modifier chord
        handle(fn.fn(down: down, at: Date()))
        if down {
            DispatchQueue.main.asyncAfter(deadline: .now() + FnHold.delay) { [weak self] in
                guard let self else { return }
                self.handle(self.fn.tick(Date()))
            }
        }
    }

    private func handle(_ a: FnHold.Action?) {
        switch a {
        case .start: start()
        case .finish: finish()
        case .cancel: cancel()
        case nil: break
        }
    }

    // MARK: Recording

    func start() {
        guard phase == nil else { return }
        target = NSWorkspace.shared.frontmostApplication
        focused = focusedElement()
        phase = .recording
        if !Island.enabled { NSSound(named: "Tink")?.play() }
        starting = Task { @MainActor in
            buffers = 0; peak = 0
            do { try await begin() } catch {
                // cancelled (Fn was a shortcut, or dictation turned off): cancel() already cleaned up and a newer
                // session may be running, so don't tear down or report anything
                if error is CancellationError || Task.isCancelled { NSLog("dictation: begin cancelled"); throw error }
                NSLog("dictation: begin failed %@", "\(error)"); fail(error); throw error
            }
        }
    }

    @MainActor private func begin() async throws {
        NSLog("dictation: begin (mic %d)", AVCaptureDevice.authorizationStatus(for: .audio).rawValue)
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { throw DictationError.noMic }
        let tr = try await Dictation.transcriber()
        var st = await AssetInventory.status(forModules: [tr])
        NSLog("dictation: model %@", "\(st)")
        // Status is per app: a model already on disk reads .supported until this app reserves its locale (lost on
        // reinstall). Reserve only; a real download stays the explicit Install in Settings › Dictation, with progress.
        if st == .supported, let loc = await SpeechTranscriber.supportedLocale(equivalentTo: .current) {
            _ = try? await AssetInventory.reserve(locale: loc)
            st = await AssetInventory.status(forModules: [tr])
            NSLog("dictation: model after reserve %@", "\(st)")
        }
        try Task.checkCancellation()
        guard st == .installed else { throw DictationError.noModel }
        guard let fmt = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [tr]) else { throw DictationError.unsupported }
        NSLog("dictation: analyzer format %@", fmt.description)
        let (stream, cont) = AsyncStream<AnalyzerInput>.makeStream()
        let an = SpeechAnalyzer(modules: [tr])
        try await an.prepareToAnalyze(in: fmt)
        try Task.checkCancellation()
        let results = Task { var s = ""; for try await r in tr.results { s += String(r.text.characters) }; return s }
        do {
            try await an.start(inputSequence: stream)
            try Task.checkCancellation()  // cancelled while starting: leave nothing running
        } catch {
            results.cancel()
            await an.cancelAndFinishNow()
            throw error
        }
        // no awaits from here on, so a cancel can't land halfway: it finds the engine and stops it
        let eng = AVAudioEngine(), node = eng.inputNode, micFmt = node.inputFormat(forBus: 0)
        // the mic's real format can differ from what the node reports (a Bluetooth headset drops to 16 kHz once its
        // mic opens), so build the converter from the buffers that actually arrive
        var conv: AVAudioConverter?
        func tap(_ node: AVAudioInputNode) { node.installTap(onBus: 0, bufferSize: 4096, format: nil) { buf, _ in
            if conv?.inputFormat != buf.format { conv = AVAudioConverter(from: buf.format, to: fmt) }
            if let c = conv, let out = convert(buf, c, to: fmt) { cont.yield(AnalyzerInput(buffer: out)) }
            let lv = micLevel(buf)
            DispatchQueue.main.async { self.buffers += 1; self.peak = max(self.peak, lv) }
            let l = micLevel(buf)
            DispatchQueue.main.async { [weak self] in
                guard let self, Date().timeIntervalSince(self.lastLevel) > 0.08 else { return }  // ~12 Hz is plenty
                self.lastLevel = Date()
                self.level = l
            }
        } }
        tap(node)
        // Opening a Bluetooth headset's mic switches it to 16 kHz; macOS then stops the engine (config change)
        // ~20 ms in, and without a restart no buffers ever arrive. Re-tap with the new format and start again.
        // Weak, and only for the current engine: the observer must never keep an old engine alive or restart it.
        if let o = configObserver { NotificationCenter.default.removeObserver(o) }
        configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: eng, queue: .main) { [weak eng] _ in
            MainActor.assumeIsolated {  // queue: .main
                guard let eng, Dictation.shared.engine === eng else { return }
                NSLog("dictation: audio config changed, restarting")
                eng.inputNode.removeTap(onBus: 0)
                tap(eng.inputNode)
                eng.prepare()
                do { try eng.start() } catch { NSLog("dictation: restart failed %@", "\(error)") }
            }
        }
        (engine, analyzer, input, text) = (eng, an, cont, results)  // before start: a failed start is cleaned up by fail()
        eng.prepare()
        try eng.start()
        NSLog("dictation: recording, mic format %@", micFmt.description)
    }

    func finish() {
        guard phase == .recording else { return }
        phase = .transcribing
        Task { @MainActor in
            guard (try? await starting?.value) != nil else { return }  // begin failed: already reported
            NSLog("dictation: finishing, %d buffers, peak level %.2f", buffers, peak)
            stopAudio()
            input?.finish()
            do {
                try await analyzer?.finalizeAndFinishThroughEndOfInput()
                let s = (try await text?.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                NSLog("dictation: %d characters", s.count)  // never log what was said
                reset()
                if let onText { return onText(s) }
                insert(s)
            } catch { NSLog("dictation: failed %@", "\(error)"); fail(error) }
        }
    }

    /// Drops everything: mic tap, engine, analyzer, buffers, island state.
    func cancel() {
        stopAudio()
        input?.finish()
        let an = analyzer
        Task { await an?.cancelAndFinishNow() }
        text?.cancel()
        starting?.cancel()
        reset()
    }

    private func stopAudio() {
        if let o = configObserver { NotificationCenter.default.removeObserver(o); configObserver = nil }
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
    }
    private func reset() {
        (analyzer, input, text, starting) = (nil, nil, nil, nil)
        level = 0
        if phase != nil { phase = nil }
    }
    @MainActor private func fail(_ e: Error) {
        stopAudio()
        input?.finish()  // same teardown as cancel(): a failed start mustn't leave the analyzer running
        let an = analyzer
        Task { await an?.cancelAndFinishNow() }
        text?.cancel()
        reset()
        report(false, "Dictation failed", e.localizedDescription)
    }

    // MARK: Inserting

    private func focusedElement() -> AXUIElement? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute as CFString, &v) == .success else { return nil }
        return (v as! AXUIElement)
    }

    /// Into the field focused when recording began: Accessibility first, then a transient paste, else just copied.
    @MainActor func insert(_ s: String) {
        guard !s.isEmpty else { return report(false, "Didn't catch that", nil) }
        if let el = focused, AXUIElementSetAttributeValue(el, kAXSelectedTextAttribute as CFString, s as CFTypeRef) == .success,
           axValue(el)?.contains(s) == true {
            return report(true, "Dictated", s)
        }
        let pb = NSPasteboard.general
        let saved = pb.pasteboardItems?.map { item in
            item.types.compactMap { t in item.data(forType: t).map { (t, $0) } }
        } ?? []
        pb.clearContents()
        pb.setString(s, forType: .string)
        pb.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))  // Clipboard history skips it
        guard accessibilityTrusted() else { return report(true, "Copied (allow Accessibility to type it)", s) }
        target?.activate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            postCommandV()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {  // put back what was on the clipboard
                guard !saved.isEmpty else { return }
                pb.clearContents()
                pb.writeObjects(saved.map { pairs in
                    let it = NSPasteboardItem()
                    for (t, d) in pairs { it.setData(d, forType: t) }
                    return it
                })
            }
        }
        report(true, "Dictated", s)
    }

    private func axValue(_ el: AXUIElement) -> String? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &v) == .success ? v as? String : nil
    }

    @MainActor func report(_ ok: Bool, _ title: String, _ subtitle: String?) {
        if Island.enabled {
            IslandState.shared.show(IslandBanner(icon: ok ? "mic.fill" : "mic.slash.fill", tint: ok ? .green : .orange, title: title, subtitle: subtitle))
        } else if ok { NSSound(named: "Pop")?.play() } else { NSSound.beep() }
    }

    /// Same convert → analyze path as the mic, fed from a file (`--dictate-test <audio file>`).
    static func transcribe(file url: URL) async throws -> String {
        let tr = try await transcriber()
        guard let fmt = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [tr]) else { throw DictationError.unsupported }
        let f = try AVAudioFile(forReading: url)
        guard let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length)),
              let conv = AVAudioConverter(from: f.processingFormat, to: fmt) else { throw DictationError.unsupported }
        try f.read(into: buf)
        let (stream, cont) = AsyncStream<AnalyzerInput>.makeStream()
        let an = SpeechAnalyzer(modules: [tr])
        let text = Task { var s = ""; for try await r in tr.results { s += String(r.text.characters) }; return s }
        try await an.start(inputSequence: stream)
        if let out = convert(buf, conv, to: fmt) { cont.yield(AnalyzerInput(buffer: out)) }
        cont.finish()
        try await an.finalizeAndFinishThroughEndOfInput()
        return try await text.value
    }

    // MARK: Model

    static func transcriber() async throws -> SpeechTranscriber {
        guard let loc = await SpeechTranscriber.supportedLocale(equivalentTo: .current) else { throw DictationError.unsupported }
        return SpeechTranscriber(locale: loc, preset: .transcription)
    }
}

/// RMS of the first channel mapped to 0…1 (roughly −50…−10 dBFS).
func micLevel(_ buf: AVAudioPCMBuffer) -> CGFloat {
    guard let ch = buf.floatChannelData?[0], buf.frameLength > 0 else { return 0 }
    var sum: Float = 0
    for i in 0..<Int(buf.frameLength) { sum += ch[i] * ch[i] }
    let db = 10 * log10(max(sum / Float(buf.frameLength), 1e-10))
    return CGFloat(min(max((db + 50) / 40, 0), 1))
}

/// Island meter: four red bars following the mic level.
struct MicMeter: View {
    @ObservedObject var d = Dictation.shared
    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<4, id: \.self) { i in
                Capsule().fill(.red).frame(width: 3, height: 3 + 11 * d.level * [0.6, 1, 0.8, 0.5][i])
            }
        }
        .animation(.linear(duration: 0.08), value: d.level)
    }
}

/// One mic buffer in the analyzer's format (usually 16 kHz mono).
func convert(_ buf: AVAudioPCMBuffer, _ conv: AVAudioConverter, to fmt: AVAudioFormat) -> AVAudioPCMBuffer? {
    let cap = AVAudioFrameCount(Double(buf.frameLength) * fmt.sampleRate / buf.format.sampleRate) + 512
    guard let out = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: cap) else { return nil }
    var fed = false
    conv.convert(to: out, error: nil) { _, status in
        if fed { status.pointee = .noDataNow; return nil }
        fed = true
        status.pointee = .haveData
        return buf
    }
    return out.frameLength > 0 ? out : nil
}

/// ⌘V into whatever is frontmost (Clipboard paste, Dictation fallback).
func postCommandV() {
    let src = CGEventSource(stateID: .hidSystemState)
    for down in [true, false] {
        let e = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: down)
        e?.flags = .maskCommand
        e?.post(tap: .cghidEventTap)
    }
}

struct DictationPage: View {
    @AppStorage("dictation.enabled") private var enabled = false
    @State private var model: AssetInventory.Status?
    @State private var locale = ""
    @State private var progress: Progress?
    @State private var error: String?
    @State private var mic = AVCaptureDevice.authorizationStatus(for: .audio)
    @State private var globe = UserDefaults(suiteName: "com.apple.HIToolbox")?.integer(forKey: "AppleFnUsageType") ?? 0

    var body: some View {
        Form {
            Section {
                Toggle("Hold Fn to dictate", isOn: $enabled)
                    .onChange(of: enabled) { on in if on { askPermissions() } }
            } footer: {
                Text("Hold Fn (\(Image(systemName: "globe"))) and speak. Let go to type it. Runs on this Mac.")
            }
            Section {
                LabeledContent("Microphone") {
                    if mic == .authorized { Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
                    else { Button(mic == .notDetermined ? "Allow" : "Open Settings") { askPermissions() } }
                }
                LabeledContent("Accessibility") {
                    if accessibilityTrusted() { Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
                    else { Button("Allow") { _ = accessibilityTrusted(prompt: true) } }
                }
                LabeledContent("Speech model\(locale.isEmpty ? "" : " (\(locale))")") {
                    if let progress { ProgressView(progress).frame(width: 140) }
                    else if model == .installed { Label("Installed", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
                    else if model == .unsupported { Text("Not available").foregroundStyle(.secondary) }
                    else if model != nil { Button("Install") { install() } }
                    else { ProgressView().controlSize(.small) }
                }
                LabeledContent {
                    if globe == 0 { Label("Does nothing (good)", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
                    else {
                        Button("Open Keyboard Settings") {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")!)
                        }
                    }
                } label: { Text("\(Image(systemName: "globe")) key") }
                if let error { Text(error).foregroundStyle(.red).font(.caption) }
            } header: { Text("Setup") } footer: {
                if globe != 0 { Text("Set Keyboard › “Press \(Image(systemName: "globe")) key to” to Do Nothing so macOS ignores Fn.") }
            }
        }
        .formStyle(.grouped)
        .task { await refresh() }
    }

    func askPermissions() {
        if mic == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in DispatchQueue.main.async { mic = AVCaptureDevice.authorizationStatus(for: .audio) } }
        } else if mic != .authorized {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
        }
        if !accessibilityTrusted() { _ = accessibilityTrusted(prompt: true) }
        if model == .supported { install() }
    }

    func refresh() async {
        guard let loc = await SpeechTranscriber.supportedLocale(equivalentTo: .current) else { model = .unsupported; return }
        locale = Locale.current.localizedString(forIdentifier: loc.identifier) ?? loc.identifier
        model = await AssetInventory.status(forModules: [SpeechTranscriber(locale: loc, preset: .transcription)])
    }

    func install() {
        Task { @MainActor in
            do {
                let tr = try await Dictation.transcriber()
                if let req = try await AssetInventory.assetInstallationRequest(supporting: [tr]) {
                    progress = req.progress
                    try await req.downloadAndInstall()
                }
                error = nil
            } catch let e { error = e.localizedDescription }
            progress = nil
            await refresh()
        }
    }
}
