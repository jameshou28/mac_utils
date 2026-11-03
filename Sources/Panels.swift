import AppKit
import SwiftUI

/// Borderless-looking floating panel that takes the keyboard without activating MenubarAI
/// (same setup as the Notepad), hides on Esc or when you click elsewhere.
final class FloatPanel: NSPanel, NSWindowDelegate {
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { hide() }
    var onHide: () -> Void = {}

    init<V: View>(size: NSSize, autosave: String? = nil, resizable: Bool = false, _ view: V) {
        super.init(contentRect: NSRect(origin: .zero, size: size),
                   styleMask: NSWindow.StyleMask([.titled, .closable, .fullSizeContentView, .nonactivatingPanel]).union(resizable ? .resizable : []),
                   backing: .buffered, defer: false)
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        [.closeButton, .miniaturizeButton, .zoomButton].forEach { standardWindowButton($0)?.isHidden = true }
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isReleasedWhenClosed = false
        isMovableByWindowBackground = true
        delegate = self
        let blur = NSVisualEffectView()
        blur.material = .popover
        blur.blendingMode = .behindWindow
        blur.state = .active
        let host = NSHostingView(rootView: view)
        host.safeAreaRegions = []  // the hidden title bar would otherwise leave an empty strip on top
        host.translatesAutoresizingMaskIntoConstraints = false
        blur.addSubview(host)
        NSLayoutConstraint.activate([host.leadingAnchor.constraint(equalTo: blur.leadingAnchor), host.trailingAnchor.constraint(equalTo: blur.trailingAnchor),
                                     host.topAnchor.constraint(equalTo: blur.topAnchor), host.bottomAnchor.constraint(equalTo: blur.bottomAnchor)])
        contentView = blur
        if let autosave { setFrameAutosaveName(autosave) }
    }

    /// Shows it top-centre on the screen under the pointer (or keeps its saved spot when `autosave` was set and `atPointer` is false).
    func show(atPointer: Bool = true) {
        if atPointer, let s = NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }) ?? NSScreen.main {
            let v = s.visibleFrame
            setFrameOrigin(NSPoint(x: v.midX - frame.width / 2, y: v.maxY - frame.height - v.height * 0.12))
        }
        makeKeyAndOrderFront(nil)
    }
    /// Opens just under a menu bar item (screen rect), else top-centre.
    func show(below anchor: NSRect?) {
        guard let anchor else { return show() }
        setFrameOrigin(NSPoint(x: anchor.midX - frame.width / 2, y: anchor.minY - frame.height - 6))
        show(atPointer: false)
    }
    func hide() { orderOut(nil); onHide() }
    func toggle() { isVisible && isKeyWindow ? hide() : show() }
    func windowDidResignKey(_ n: Notification) { if isVisible { hide() } }
    func windowShouldClose(_ sender: NSWindow) -> Bool { hide(); return false }
}

/// Accessibility (needed to post ⌘V and to see trackpad clicks). Prompting opens System Settings once.
func accessibilityTrusted(prompt: Bool = false) -> Bool {
    AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary)
}
