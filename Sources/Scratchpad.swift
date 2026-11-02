import AppKit
import Carbon.HIToolbox
import SwiftUI

// Scratchpad: a floating markdown notepad opened with a global shortcut (Settings › Scratchpad).
// Notes are plain .md files in a folder you pick; inside an Obsidian vault they sync both ways, like the
// Desklets Notes widget (NoteStore / styleMarkdown / MarkdownEditor are ported from widgets/Sources/Extras.swift).

/// Obsidian's vault folders, from its own list; the open vault first. Empty if Obsidian isn't installed.
func obsidianVaults() -> [URL] {
    let list = json(home.appendingPathComponent("Library/Application Support/obsidian/obsidian.json"))?["vaults"] as? [String: [String: Any]] ?? [:]
    return list.values.sorted { ($0["open"] as? Bool ?? false) && !($1["open"] as? Bool ?? false) }
        .compactMap { ($0["path"] as? String).map { URL(fileURLWithPath: $0) } }
}

/// The vault holding `url`, if any ("Open in Obsidian" only works there).
func vault(containing url: URL, in vaults: [URL] = obsidianVaults()) -> URL? {
    let p = url.standardizedFileURL.path
    return vaults.first { p == $0.standardizedFileURL.path || p.hasPrefix($0.standardizedFileURL.path + "/") }
}

/// "Scratchpad" in your open Obsidian vault, or ~/Documents/Scratchpad without Obsidian.
var defaultScratchDir: URL { (obsidianVaults().first ?? home.appendingPathComponent("Documents")).appendingPathComponent("Scratchpad") }
/// Where notes are saved: picked in Settings › Scratchpad, else the default.
var scratchDir: URL {
    let custom = Prefs.d.string(forKey: "scratch.dir") ?? ""
    return custom.isEmpty ? defaultScratchDir : URL(fileURLWithPath: custom)
}

// MARK: - Notes on disk

final class NoteStore: ObservableObject {
    private(set) var dir: URL
    let key: String, base: String
    /// The Obsidian vault `dir` is in, nil if none.
    @Published private(set) var vaultURL: URL?
    @Published var open: [String] = []  // file names shown as tabs
    @Published var current = ""
    @Published var text = ""
    @Published var all: [String] = []  // every note in the folder, for the ⋯ menu
    /// Bumps on every read from disk, so the editor swaps in outside edits even while it has the cursor.
    @Published private(set) var loads = 0
    private var seenModified: Date?
    private var pendingSave: DispatchWorkItem?
    private var watcher: Timer?
    var started = false  // snapshots set this so a demo store never touches disk

    init(dir: URL, key: String, base: String) { self.dir = dir; self.key = key; self.base = base; vaultURL = vault(containing: dir) }

    /// Switches to another folder: saves the current note, then opens that folder's notes.
    func use(_ newDir: URL) {
        guard newDir.standardizedFileURL != dir.standardizedFileURL else { return }
        flush()
        watcher?.invalidate()
        watcher = nil
        dir = newDir
        vaultURL = vault(containing: newDir)
        open = []; current = ""; text = ""; all = []
        Prefs.d.removeObject(forKey: "\(key).open")
        Prefs.d.removeObject(forKey: "\(key).current")
        started = false
        start()
    }

    var url: URL { dir.appendingPathComponent(current) }
    func file(_ name: String) -> URL { dir.appendingPathComponent(name) }

    func start() {
        guard !started else { return }
        started = true
        // first touch of ~/Documents can sit on a macOS permission prompt: stay off the main thread
        DispatchQueue.global().async {
            try? FileManager.default.createDirectory(at: self.dir, withIntermediateDirectories: true)
            var open = (Prefs.d.stringArray(forKey: "\(self.key).open") ?? []).filter(self.exists)
            if open.isEmpty { open = [self.allNotes().first ?? self.create()] }
            let saved = Prefs.d.string(forKey: "\(self.key).current") ?? ""
            let current = open.contains(saved) ? saved : open[0]
            let all = self.allNotes()
            DispatchQueue.main.async {
                self.open = open
                self.current = current
                self.all = all
                self.load()
                self.watch()
            }
        }
    }

    /// Pick up edits made in Obsidian, and notes added or removed there.
    private func watch() {
        watcher?.invalidate()
        watcher = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            let found = self.allNotes()
            if found != self.all { self.all = found }
            guard self.pendingSave == nil, self.modified() != self.seenModified else { return }
            if self.exists(self.current) { self.load() } else { self.close(self.current) }
        }
    }

    func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: file(name).path) }

    /// Every note in the folder, most recently edited first.
    func allNotes() -> [String] {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files.filter { $0.pathExtension == "md" }
            .map { ($0.lastPathComponent, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
            .sorted { $0.1 > $1.1 }.map(\.0)
    }

    private func modified() -> Date? { (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate }

    private func load() {
        text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        seenModified = modified()
        loads += 1
    }

    private func persist() {
        Prefs.d.set(open, forKey: "\(key).open")
        Prefs.d.set(current, forKey: "\(key).current")
    }

    /// Creates "<base> 1.md", "<base> 2.md"… (first free number). Returns the file name.
    @discardableResult func create() -> String {
        var n = 1
        while exists("\(base) \(n).md") { n += 1 }
        let name = "\(base) \(n).md"
        try? "".write(to: file(name), atomically: true, encoding: .utf8)
        return name
    }

    func select(_ name: String) {
        flush()
        if !open.contains(name) { open.append(name) }
        current = name
        persist()
        load()
    }

    func newNote() {
        select(create())
        all = allNotes()
    }

    /// Closes the tab only; the file stays in the vault and can be reopened from the ⋯ menu.
    func close(_ name: String) {
        if name == current { flush() }
        open.removeAll { $0 == name }
        if open.isEmpty { open = [allNotes().first ?? create()] }
        if !open.contains(current) { current = open[0]; load() }
        persist()
    }

    /// Renames a note's file (tab and ⋯ list follow). False if the name is empty or already taken.
    @discardableResult func rename(_ name: String, to title: String) -> Bool {
        let clean = title.components(separatedBy: CharacterSet(charactersIn: "/:\n")).joined(separator: "-").trimmingCharacters(in: .whitespaces)
        let new = clean + ".md"
        guard !clean.isEmpty, !clean.hasPrefix("."), new != name,
              !exists(new) || new.lowercased() == name.lowercased() else { return false }  // case-only rename is allowed
        if name == current { flush() }
        guard (try? FileManager.default.moveItem(at: file(name), to: file(new))) != nil else { return false }
        open = open.map { $0 == name ? new : $0 }
        if current == name { current = new; seenModified = modified() }
        all = allNotes()
        persist()
        return true
    }

    /// Moves the current note to the Trash (recoverable from Finder).
    func trashCurrent() {
        pendingSave?.cancel()
        pendingSave = nil
        try? FileManager.default.trashItem(at: url, resultingItemURL: nil)
        close(current)
        all = allNotes()
    }

    func edit(_ new: String) {
        guard new != text else { return }
        text = new
        pendingSave?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.save() }
        pendingSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)  // ponytail: last write wins if Obsidian edits the same moment
    }

    private func save() {
        try? text.write(to: url, atomically: true, encoding: .utf8)
        seenModified = modified()
        pendingSave = nil
    }

    func flush() {
        guard let p = pendingSave else { return }
        p.cancel()
        save()
    }
}

// MARK: - Live markdown (same rendering as the Desklets Notes widget)

/// The text stays plain markdown, styled as you type. Formatting symbols hide except on the paragraph
/// being edited (`reveal`); pass the whole range to show the raw source.
func styleMarkdown(_ ts: NSTextStorage, accent: NSColor, reveal: NSRange? = nil, size: CGFloat = 14, mono: Bool = false) {
    let full = NSRange(location: 0, length: ts.length), str = ts.string as NSString
    let base = mono ? NSFont.monospacedSystemFont(ofSize: size, weight: .regular) : NSFont.systemFont(ofSize: size)
    ts.setAttributes([.font: base, .foregroundColor: NSColor.labelColor], range: full)
    func each(_ pattern: String, _ body: (NSTextCheckingResult) -> Void) {
        (try? NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines]))?.matches(in: ts.string, range: full).forEach(body)
    }
    func font(_ r: NSRange, _ trait: NSFontDescriptor.SymbolicTraits, size: CGFloat? = nil) {
        ts.enumerateAttribute(.font, in: r) { v, sub, _ in
            let f = (v as? NSFont) ?? base
            let d = f.fontDescriptor.withSymbolicTraits(f.fontDescriptor.symbolicTraits.union(trait))
            ts.addAttribute(.font, value: NSFont(descriptor: d, size: size ?? f.pointSize) ?? f, range: sub)
        }
    }
    /// A formatting symbol: dimmed on the paragraph being edited, collapsed to nothing elsewhere.
    func mark(_ r: NSRange) {
        guard r.length > 0 else { return }
        if let reveal, NSIntersectionRange(r, reveal).length > 0 {
            ts.addAttribute(.foregroundColor, value: NSColor.tertiaryLabelColor, range: r)
        } else {
            ts.addAttributes([.font: NSFont.systemFont(ofSize: 0.1), .foregroundColor: NSColor.clear], range: r)
        }
    }
    func around(_ m: NSTextCheckingResult, _ inner: NSRange) {
        mark(NSRange(location: m.range.location, length: inner.location - m.range.location))
        mark(NSRange(location: NSMaxRange(inner), length: NSMaxRange(m.range) - NSMaxRange(inner)))
    }
    each(#"^(#{1,6}) .*$"#) { m in
        let level = m.range(at: 1).length
        font(m.range, .bold, size: size + [8, 4, 2, 1, 0, 0][level - 1])
        mark(NSRange(location: m.range.location, length: level + 1))
    }
    each(#"^> (.*)$"#) { m in
        ts.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: m.range)
        font(m.range, .italic)
        mark(NSRange(location: m.range.location, length: 2))
    }
    each(#"^\s*([-*+]|\d+\.) (?!\[[ xX]\] )"#) { m in
        let r = m.range(at: 1)
        ts.addAttribute(.foregroundColor, value: accent, range: r)
        // "- item" draws as "• item" (glyph swap in the layout manager) except on the line being edited
        if r.length == 1, reveal.map({ NSIntersectionRange(r, $0).length == 0 }) ?? true { ts.addAttribute(.mdBullet, value: true, range: r) }
    }
    // --- / *** / ___ alone on a line: a rule across the whole note (drawn by MDTextView), the dashes shown only while editing that line
    each(#"^ {0,3}([-*_])(?:[ \t]*\1){2,}[ \t]*$"#) { m in
        ts.removeAttribute(.mdBullet, range: m.range)
        if let reveal, NSIntersectionRange(m.range, reveal).length > 0 {
            ts.addAttribute(.foregroundColor, value: NSColor.tertiaryLabelColor, range: m.range)
        } else {
            ts.addAttributes([.foregroundColor: NSColor.clear, .mdRule: true], range: m.range)
        }
    }
    each(#"^\s*[-*+] \[([ xX])\] (.*)$"#) { m in
        ts.addAttribute(.foregroundColor, value: accent, range: NSRange(location: m.range.location, length: m.range(at: 2).location - m.range.location))
        if str.substring(with: m.range(at: 1)) != " " {
            ts.addAttributes([.strikethroughStyle: NSUnderlineStyle.single.rawValue, .foregroundColor: NSColor.secondaryLabelColor], range: m.range(at: 2))
        }
    }
    each(#"(\*\*|__)(?=\S)(.+?)(?<=\S)\1"#) { m in font(m.range(at: 2), .bold); around(m, m.range(at: 2)) }
    each(#"(?<![*_\w])([*_])(?=\S)([^*_\n]+?)(?<=\S)\1(?![*_\w])"#) { m in font(m.range(at: 2), .italic); around(m, m.range(at: 2)) }
    each(#"~~(.+?)~~"#) { m in
        ts.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: m.range(at: 1))
        around(m, m.range(at: 1))
    }
    each(#"`([^`\n]+)`"#) { m in
        ts.addAttributes([.font: NSFont.monospacedSystemFont(ofSize: size - 1, weight: .regular),
                          .backgroundColor: NSColor.labelColor.withAlphaComponent(0.08)], range: m.range(at: 1))
        around(m, m.range(at: 1))
    }
    each(#"\[([^\]\n]+)\]\(([^)\n]+)\)|\[\[([^\]\n]+)\]\]"#) { m in
        let label = m.range(at: 1).location != NSNotFound ? m.range(at: 1) : m.range(at: 3)
        ts.addAttributes([.foregroundColor: accent, .underlineStyle: NSUnderlineStyle.single.rawValue], range: label)
        around(m, label)
    }
}

extension NSAttributedString.Key {
    static let mdBullet = NSAttributedString.Key("mdBullet")
    static let mdRule = NSAttributedString.Key("mdRule")
}

/// Draws markdown horizontal rules edge to edge.
final class MDTextView: NSTextView {
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let lm = layoutManager, let ts = textStorage else { return }
        NSColor.labelColor.withAlphaComponent(0.25).setFill()
        ts.enumerateAttribute(.mdRule, in: NSRange(location: 0, length: ts.length)) { v, r, _ in
            guard v != nil else { return }
            let g = lm.glyphRange(forCharacterRange: r, actualCharacterRange: nil)
            let line = lm.lineFragmentRect(forGlyphAt: g.location, effectiveRange: nil)
            NSRect(x: bounds.minX, y: (line.midY + textContainerOrigin.y).rounded(), width: bounds.width, height: 1).fill()
        }
    }
}

/// How the editor draws: font size, monospace, raw source (all symbols shown).
struct MDStyle: Equatable { var size: CGFloat = 14, mono = false, raw = false, accent: NSColor = .controlAccentColor }

/// NSTextView wrapped for SwiftUI: live markdown styling, transparent, scroller only while there's more to scroll.
struct MarkdownEditor: NSViewRepresentable {
    let text: String, fileID: String
    var style = MDStyle()
    let onChange: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        // TextKit 1, so the layout manager can swap "-" for "•"
        let sv = NSScrollView()
        sv.drawsBackground = false
        sv.hasVerticalScroller = true
        sv.autohidesScrollers = true
        sv.scrollerStyle = .overlay
        sv.borderType = .noBorder
        let tv = MDTextView(usingTextLayoutManager: false)
        tv.minSize = .zero
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = .width
        tv.textContainer?.widthTracksTextView = true
        tv.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        tv.layoutManager?.delegate = context.coordinator
        sv.documentView = tv
        tv.drawsBackground = false
        tv.isRichText = false
        tv.allowsUndo = true
        tv.font = .systemFont(ofSize: style.size)
        tv.textContainerInset = NSSize(width: 0, height: 2)
        tv.textContainer?.lineFragmentPadding = 0
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.insertionPointColor = style.accent
        tv.delegate = context.coordinator
        tv.textStorage?.delegate = context.coordinator
        tv.string = text
        context.coordinator.fileID = fileID
        context.coordinator.style = style
        return sv
    }

    func updateNSView(_ sv: NSScrollView, context: Context) {
        let c = context.coordinator
        c.parent = self
        let tv = sv.documentView as! NSTextView
        // replace the text only when switching notes or when the file changed outside (keeps the cursor while typing)
        if c.fileID != fileID || (tv.string != text && tv.window?.firstResponder !== tv) {
            c.fileID = fileID
            c.style = style
            tv.string = text
        } else if c.style != style, let ts = tv.textStorage {
            tv.insertionPointColor = style.accent
            c.style = style  // only when the style changed: restyling every update loops layout
            c.restyle(ts)
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate, NSTextStorageDelegate, NSLayoutManagerDelegate {
        var parent: MarkdownEditor
        var fileID = "", style = MDStyle()
        /// Paragraph with the cursor; its formatting symbols stay visible. nil when not editing.
        var reveal: NSRange?
        init(_ p: MarkdownEditor) { parent = p }

        func restyle(_ ts: NSTextStorage) {
            styleMarkdown(ts, accent: style.accent, reveal: style.raw ? NSRange(location: 0, length: ts.length) : reveal,
                          size: style.size, mono: style.mono)
        }

        /// Bullet markers render as "•" without changing the text.
        func layoutManager(_ lm: NSLayoutManager, shouldGenerateGlyphs glyphs: UnsafePointer<CGGlyph>, properties props: UnsafePointer<NSLayoutManager.GlyphProperty>,
                           characterIndexes: UnsafePointer<Int>, font: NSFont, forGlyphRange range: NSRange) -> Int {
            guard let ts = lm.textStorage else { return 0 }
            var out = Array(UnsafeBufferPointer(start: glyphs, count: range.length)), swapped = false
            var dot = UniChar(0x2022), bullet = CGGlyph(0)
            CTFontGetGlyphsForCharacters(font as CTFont, &dot, &bullet, 1)
            for i in 0..<range.length where characterIndexes[i] < ts.length && ts.attribute(.mdBullet, at: characterIndexes[i], effectiveRange: nil) != nil {
                out[i] = bullet
                swapped = true
            }
            guard swapped else { return 0 }
            lm.setGlyphs(out, properties: props, characterIndexes: characterIndexes, font: font, forGlyphRange: range)
            return range.length
        }
        func textDidChange(_ n: Notification) { parent.onChange((n.object as! NSTextView).string) }
        func textStorage(_ ts: NSTextStorage, didProcessEditing mask: NSTextStorageEditActions, range: NSRange, changeInLength: Int) {
            guard mask.contains(.editedCharacters) else { return }
            // a whole-text replace (opening a note) reveals nothing; typing reveals the line being typed on
            reveal = range.length == ts.length ? nil : (ts.string as NSString).paragraphRange(for: range)
            restyle(ts)
        }
        func textViewDidChangeSelection(_ n: Notification) {
            guard let tv = n.object as? NSTextView, let ts = tv.textStorage, tv.window?.firstResponder === tv else { return }
            let para = (ts.string as NSString).paragraphRange(for: tv.selectedRange())
            guard para != reveal else { return }
            reveal = para
            restyle(ts)
        }
        func textDidEndEditing(_ n: Notification) {
            guard let ts = (n.object as? NSTextView)?.textStorage else { return }
            reveal = nil
            restyle(ts)
        }
    }
}

// MARK: - Global shortcut (Carbon hot key: works without Accessibility permission)

struct Shortcut: Equatable {
    var code: Int, mods: Int, label: String  // mods = Carbon flags (cmdKey, optionKey…)
    static let none = Shortcut(code: -1, mods: 0, label: "")
    static let fallback = Shortcut(code: kVK_ANSI_N, mods: controlKey | optionKey, label: "⌃⌥N")

    static var saved: Shortcut {
        guard let code = Prefs.d.object(forKey: "scratch.key.code") as? Int else { return fallback }
        return Shortcut(code: code, mods: Prefs.d.integer(forKey: "scratch.key.mods"), label: Prefs.d.string(forKey: "scratch.key.label") ?? "")
    }
    func save() {
        Prefs.d.set(code, forKey: "scratch.key.code")
        Prefs.d.set(mods, forKey: "scratch.key.mods")
        Prefs.d.set(label, forKey: "scratch.key.label")
    }

    /// A key press → shortcut; nil unless it has ⌘, ⌥ or ⌃ (plain keys would hijack typing everywhere).
    static func from(code: Int, flags: NSEvent.ModifierFlags, chars: String?) -> Shortcut? {
        let f = flags.intersection(.deviceIndependentFlagsMask)
        guard !f.intersection([.command, .option, .control]).isEmpty else { return nil }
        var mods = 0, label = ""
        if f.contains(.control) { mods |= controlKey; label += "⌃" }
        if f.contains(.option) { mods |= optionKey; label += "⌥" }
        if f.contains(.shift) { mods |= shiftKey; label += "⇧" }
        if f.contains(.command) { mods |= cmdKey; label += "⌘" }
        let named = [kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
                     kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5",
                     kVK_F6: "F6", kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12"]
        label += named[code] ?? (chars ?? "?").uppercased()
        return Shortcut(code: code, mods: mods, label: label)
    }
}

final class HotKey {
    static let shared = HotKey()
    var action: () -> Void = {}
    private var ref: EventHotKeyRef?

    private init() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            DispatchQueue.main.async { HotKey.shared.action() }
            return noErr
        }, 1, &spec, nil, nil)
    }

    /// Registers `s` (replacing the old one). False if another app already owns that combination.
    @discardableResult func register(_ s: Shortcut) -> Bool {
        if let ref { UnregisterEventHotKey(ref) }
        ref = nil
        guard s.code >= 0 else { return true }
        return RegisterEventHotKey(UInt32(s.code), UInt32(s.mods), EventHotKeyID(signature: 0x4D424149, id: 1),
                                   GetApplicationEventTarget(), 0, &ref) == noErr
    }
}

// MARK: - Panel

final class ScratchPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { orderOut(nil) }  // Esc hides
}

final class Scratchpad: NSObject, NSWindowDelegate {
    static let shared = Scratchpad()
    let notes = NoteStore(dir: scratchDir, key: "scratch", base: "Scratchpad")
    static let minSize = NSSize(width: 360, height: 220)
    private var panel: ScratchPanel?

    var pinned: Bool { Prefs.d.bool(forKey: "scratch.pinned") }
    var isVisible: Bool { panel?.isVisible == true }

    func setUp() {
        HotKey.shared.action = { [weak self] in self?.toggle() }
        HotKey.shared.register(.saved)
    }

    func toggle() { isVisible && panel?.isKeyWindow == true ? hide() : show() }

    func show() {
        notes.start()
        let p = panel ?? makePanel(notes)
        panel = p
        // non-activating panel: takes the keyboard without pulling MenubarAI forward (macOS won't activate accessory apps reliably)
        p.makeKeyAndOrderFront(nil)
        // put the cursor in the note so you can type right away (after SwiftUI has laid it out)
        DispatchQueue.main.async {
            func find(_ v: NSView) -> MDTextView? { v as? MDTextView ?? v.subviews.lazy.compactMap(find).first }
            if let content = p.contentView, let tv = find(content), !(p.firstResponder is NSText) { p.makeFirstResponder(tv) }
        }
    }

    func hide() {
        notes.flush()
        panel?.orderOut(nil)
    }

    func makePanel(_ notes: NoteStore) -> ScratchPanel {
        let p = ScratchPanel(contentRect: NSRect(origin: .zero, size: NSSize(width: 420, height: 300)),
                             styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        p.titleVisibility = .hidden
        p.titlebarAppearsTransparent = true
        [.closeButton, .miniaturizeButton, .zoomButton].forEach { p.standardWindowButton($0)?.isHidden = true }
        p.isFloatingPanel = true
        p.level = .floating
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isReleasedWhenClosed = false
        p.isMovableByWindowBackground = true
        p.minSize = Self.minSize  // no max: drag it as big as you like
        p.delegate = self
        let blur = NSVisualEffectView()
        blur.material = .popover
        blur.blendingMode = .behindWindow
        blur.state = .active
        let host = NSHostingView(rootView: ScratchpadView(notes: notes))
        host.translatesAutoresizingMaskIntoConstraints = false
        blur.addSubview(host)
        NSLayoutConstraint.activate([host.leadingAnchor.constraint(equalTo: blur.leadingAnchor), host.trailingAnchor.constraint(equalTo: blur.trailingAnchor),
                                     host.topAnchor.constraint(equalTo: blur.topAnchor), host.bottomAnchor.constraint(equalTo: blur.bottomAnchor)])
        p.contentView = blur
        p.center()
        p.setFrameAutosaveName("Scratchpad")  // remembers size and spot
        return p
    }

    /// Unpinned, it tucks away as soon as you click somewhere else.
    func windowDidResignKey(_ n: Notification) {
        notes.flush()
        if !pinned { panel?.orderOut(nil) }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool { hide(); return false }
}

// MARK: - Panel UI

struct ScratchpadView: View {
    @ObservedObject var notes: NoteStore
    @AppStorage("scratch.pinned") private var pinned = false
    @AppStorage("scratch.size") private var size = 14.0
    @AppStorage("scratch.mono") private var mono = false
    @AppStorage("scratch.raw") private var raw = false
    @State private var renaming: String?
    @State private var draft = ""
    @FocusState private var renameFocused: Bool
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Scratchpad").font(.system(size: 15, weight: .semibold))
                Spacer()
                Button { pinned.toggle() } label: {
                    Image(systemName: pinned ? "pin.fill" : "pin").rotationEffect(.degrees(pinned ? 0 : 45))
                        .foregroundStyle(pinned ? Color.accentColor : .secondary)
                }
                .help(pinned ? "Pinned: stays open when you click away" : "Pin: keep it open when you click away")
                Button { Scratchpad.shared.hide() } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 16)).foregroundStyle(.secondary)
                }
                .help("Close (Esc)")
            }
            .buttonStyle(.plain).font(.system(size: 14))
            .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 8)

            HStack(spacing: 6) {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 2) { ForEach(notes.open, id: \.self, content: tab) }
                    }
                    .onChange(of: notes.current) { c in withAnimation { proxy.scrollTo(c) } }
                }
                icon("plus", "New scratchpad") { notes.newNote() }
                Menu {
                    Section("Open") {
                        ForEach(notes.all, id: \.self) { n in Button(title(n)) { notes.select(n) } }
                    }
                    Divider()
                    if notes.vaultURL != nil {
                        Button("Open in Obsidian") {
                            let path = notes.url.path.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
                            NSWorkspace.shared.open(URL(string: "obsidian://open?path=\(path)")!)
                        }
                    }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([notes.url]) }
                    Divider()
                    Button("Scratchpad Settings…") {
                        Scratchpad.shared.hide()  // the floating panel would sit on top of the Settings window
                        Prefs.d.set(SettingsPage.scratchpad.rawValue, forKey: "settingsPage")
                        (NSApp.delegate as? App)?.openSettings()
                    }
                } label: {
                    Image(systemName: "ellipsis").font(.system(size: 14, weight: .semibold)).frame(width: 24, height: 24).contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            Divider().padding(.top, 6)

            MarkdownEditor(text: notes.text, fileID: "\(notes.current)#\(notes.loads)", style: MDStyle(size: size, mono: mono, raw: raw)) { notes.edit($0) }
                .overlay(alignment: .topLeading) {
                    if notes.text.isEmpty {
                        Text("Type anything. It saves by itself.").font(.system(size: size)).foregroundStyle(.secondary)
                            .padding(.top, 2).allowsHitTesting(false)
                    }
                }
                .padding(.horizontal, 16).padding(.top, 10)

            HStack(spacing: 18) {
                Menu {
                    Picker("Text size", selection: $size) {
                        Text("Small").tag(12.0)
                        Text("Medium").tag(14.0)
                        Text("Large").tag(17.0)
                        Text("Extra large").tag(20.0)
                    }
                    .pickerStyle(.inline)
                    Toggle("Monospaced", isOn: $mono)
                } label: { Text("Aa").font(.system(size: 15, weight: .medium)) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Text size and font")
                icon(raw ? "eye.slash" : "eye", raw ? "Show formatted" : "Show markdown source", on: raw) { raw.toggle() }
                icon(copied ? "checkmark" : "doc.on.doc", "Copy all") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(notes.text, forType: .string)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { copied = false }
                }
                Spacer()
                icon("trash", "Move “\(title(notes.current))” to Trash") { notes.trashCurrent() }
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
        }
        .frame(minWidth: Scratchpad.minSize.width, minHeight: Scratchpad.minSize.height)
        .ignoresSafeArea()  // the hidden title bar otherwise reserves ~28pt at the top
        .onAppear { notes.start() }
    }

    func title(_ file: String) -> String { (file as NSString).deletingPathExtension }

    func tab(_ name: String) -> some View {
        let on = name == notes.current
        return HStack(spacing: 6) {
            if renaming == name {
                TextField("", text: $draft).textFieldStyle(.plain).font(.system(size: 13, weight: .semibold))
                    .fixedSize().focused($renameFocused)
                    .onSubmit { commitRename() }
                    .onExitCommand { renaming = nil }
                    .onChange(of: renameFocused) { f in if !f { commitRename() } }
            } else {
                Text(title(name)).font(.system(size: 13, weight: on ? .semibold : .regular)).lineLimit(1)
                    .help("Double-click to rename")
            }
            if on && notes.open.count > 1 {
                Button { notes.close(name) } label: { Image(systemName: "xmark").font(.system(size: 9, weight: .bold)) }
                    .buttonStyle(.plain).foregroundStyle(.secondary).help("Close tab (the file stays)")
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 8).fill(on ? Color.accentColor.opacity(0.25) : .clear))
        .foregroundStyle(on ? .primary : .secondary)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { draft = title(name); renaming = name; renameFocused = true }
        .onTapGesture { notes.select(name) }
        .id(name)
    }

    func commitRename() {
        guard let name = renaming else { return }
        renaming = nil
        notes.rename(name, to: draft)
    }

    func icon(_ symbol: String, _ help: String, on: Bool = false, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 15)).frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(on ? Color.accentColor : .secondary).help(help)
    }
}

// MARK: - Settings page

struct ScratchpadPage: View {
    @State private var shortcut = Shortcut.saved
    @State private var recording = false
    @State private var monitor: Any?
    @State private var taken = false
    @AppStorage("scratch.pinned") private var pinned = false
    @AppStorage("scratch.dir") private var customDir = ""

    var body: some View {
        let dir = customDir.isEmpty ? defaultScratchDir : URL(fileURLWithPath: customDir)
        let inVault = vault(containing: dir)
        Form {
            Section {
                LabeledContent("Keyboard shortcut") {
                    HStack {
                        Button(recording ? "Press a shortcut…" : shortcut.code < 0 ? "Record Shortcut" : shortcut.label) {
                            recording ? stopRecording() : startRecording()
                        }
                        .frame(minWidth: 120)
                        if shortcut.code >= 0 && !recording {
                            Button { set(.none) } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.plain).foregroundStyle(.secondary).help("Remove shortcut")
                        }
                    }
                }
                Button("Open Scratchpad") { Scratchpad.shared.show() }
            } footer: {
                Text(taken ? "Another app already uses that shortcut. Pick a different one."
                     : "Opens or closes the scratchpad from any app. Use ⌘, ⌥ or ⌃ plus a key; Esc cancels recording.")
                    .foregroundStyle(taken ? .red : .secondary)
            }
            Section {
                Toggle("Pinned (stays open when you click away)", isOn: $pinned)
            } footer: { Text("Same as the pin button in the scratchpad. Unpinned, it hides when you click another window.") }
            Section {
                LabeledContent("Folder") {
                    Text(dir.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                        .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                }
                LabeledContent("Obsidian") {
                    if let inVault {
                        Label("Syncs with vault “\(inVault.lastPathComponent)”", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    } else {
                        Text("Not in an Obsidian vault").foregroundStyle(.secondary)
                    }
                }
                HStack {
                    Button("Choose Folder…") { chooseFolder(from: dir) }
                    Button("Show in Finder") {
                        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                        NSWorkspace.shared.activateFileViewerSelecting([dir])
                    }
                    Spacer()
                    if !customDir.isEmpty { Button("Use Default") { setFolder(nil) } }
                }
            } header: { Text("Save location") } footer: {
                Text(inVault != nil
                     ? "Each tab is a .md file here. Edits made in Obsidian show up within 2 seconds. Double-click a tab to rename its file."
                     : "Each tab is a plain .md file here, so any editor can open them. To sync with Obsidian, choose a folder inside a vault.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Scratchpad")
        .onDisappear { stopRecording() }
    }

    func chooseFolder(from dir: URL) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = FileManager.default.fileExists(atPath: dir.path) ? dir : dir.deletingLastPathComponent()
        panel.prompt = "Use Folder"
        panel.message = "Choose where Scratchpad notes are saved. Pick a folder inside an Obsidian vault to sync with Obsidian."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        setFolder(url)
    }

    /// nil = back to the default folder.
    func setFolder(_ url: URL?) {
        customDir = url?.path ?? ""
        Scratchpad.shared.notes.use(scratchDir)
    }

    func set(_ s: Shortcut) {
        shortcut = s
        s.save()
        taken = !HotKey.shared.register(s)
    }

    func startRecording() {
        HotKey.shared.register(.none)  // so pressing the current combo records it instead of toggling the panel
        recording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            if e.keyCode == UInt16(kVK_Escape) { stopRecording(); return nil }
            guard let s = Shortcut.from(code: Int(e.keyCode), flags: e.modifierFlags, chars: e.charactersIgnoringModifiers) else { NSSound.beep(); return nil }
            set(s)
            stopRecording()
            return nil
        }
    }

    func stopRecording() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if recording { recording = false; taken = !HotKey.shared.register(shortcut) }
    }
}
