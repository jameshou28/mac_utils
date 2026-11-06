import AppKit
import Carbon.HIToolbox
import SwiftUI

/// One global shortcut (Carbon hot key: no Accessibility needed), saved under `<prefix>.code/.mods/.label`.
/// Each has its own Carbon id so several coexist.
final class HotKey {
    static let notepad = HotKey(id: 1, prefix: "scratch.key", fallback: .fallback)
    static let clipboard = HotKey(id: 2, prefix: "clip.key", fallback: Shortcut(code: kVK_ANSI_V, mods: controlKey | optionKey | cmdKey, label: "⌃⌥⌘V"))
    static let quickPanel = HotKey(id: 3, prefix: "quick.key", fallback: .none)
    static let agents = HotKey(id: 5, prefix: "agents.key", fallback: Shortcut(code: kVK_ANSI_A, mods: controlKey | optionKey | cmdKey, label: "⌃⌥⌘A"))
    static let textGrab = HotKey(id: 4, prefix: "grab.key", fallback: .none)

    private static var all: [UInt32: HotKey] = [:]
    private static let installed: Void = {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &hk)
            DispatchQueue.main.async { HotKey.all[hk.id]?.action() }
            return noErr
        }, 1, &spec, nil, nil)
    }()

    let id: UInt32, prefix: String, fallback: Shortcut
    var action: () -> Void = {}
    private var ref: EventHotKeyRef?

    private init(id: UInt32, prefix: String, fallback: Shortcut) {
        self.id = id; self.prefix = prefix; self.fallback = fallback
        HotKey.all[id] = self
    }

    var saved: Shortcut {
        guard let code = Prefs.d.object(forKey: prefix + ".code") as? Int else { return fallback }
        return Shortcut(code: code, mods: Prefs.d.integer(forKey: prefix + ".mods"), label: Prefs.d.string(forKey: prefix + ".label") ?? "")
    }
    func save(_ s: Shortcut) {
        Prefs.d.set(s.code, forKey: prefix + ".code")
        Prefs.d.set(s.mods, forKey: prefix + ".mods")
        Prefs.d.set(s.label, forKey: prefix + ".label")
    }

    /// Registers `s` (replacing the old one). False if another app already owns that combination.
    @discardableResult func register(_ s: Shortcut) -> Bool {
        _ = HotKey.installed
        if let ref { UnregisterEventHotKey(ref) }
        ref = nil
        guard s.code >= 0 else { return true }
        return RegisterEventHotKey(UInt32(s.code), UInt32(s.mods), EventHotKeyID(signature: 0x4D424149, id: id),
                                   GetApplicationEventTarget(), 0, &ref) == noErr
    }
    @discardableResult func registerSaved() -> Bool { register(saved) }
}

/// Record / clear button for one HotKey. Esc cancels; the key is unregistered while recording so its current combo records.
struct ShortcutRecorder: View {
    let hotKey: HotKey
    var title = "Keyboard shortcut"
    @State private var shortcut: Shortcut?
    @State private var recording = false
    @State private var monitor: Any?
    @State private var taken = false

    var body: some View {
        let s = shortcut ?? hotKey.saved
        LabeledContent(title) {
            HStack {
                if taken { Text("In use by another app").foregroundStyle(.red).font(.caption) }
                Button(recording ? "Press a shortcut…" : s.code < 0 ? "Record Shortcut" : s.label) {
                    recording ? stop() : start()
                }
                .frame(minWidth: 120)
                if s.code >= 0 && !recording {
                    Button { set(.none) } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).help("Remove shortcut")
                }
            }
        }
        .onDisappear { stop() }
    }

    func set(_ s: Shortcut) {
        shortcut = s
        hotKey.save(s)
        taken = !hotKey.register(s)
    }
    func start() {
        hotKey.register(.none)
        recording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            if e.keyCode == UInt16(kVK_Escape) { stop(); return nil }
            guard let s = Shortcut.from(code: Int(e.keyCode), flags: e.modifierFlags, chars: e.charactersIgnoringModifiers) else { NSSound.beep(); return nil }
            set(s)
            stop()
            return nil
        }
    }
    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if recording { recording = false; taken = !hotKey.register(shortcut ?? hotKey.saved) }
    }
}
