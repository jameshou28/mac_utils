import AppKit
import SwiftUI

/// Borderless-looking floating panel that takes the keyboard without activating Mac Utils
/// (same setup as the Notepad), hides on Esc or when you click elsewhere.
final class FloatPanel: NSPanel, NSWindowDelegate {
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { hide() }
    var onHide: () -> Void = {}
    private var fit = false, top: CGFloat?
    private final class Sizer { var resize: (CGSize) -> Void = { _ in } }

    /// `fit`: the window follows the content's size (growing downward from its top edge) instead of `size`.
    init<V: View>(size: NSSize, autosave: String? = nil, resizable: Bool = false, fit: Bool = false, _ view: V) {
        super.init(contentRect: NSRect(origin: .zero, size: size),
                   styleMask: NSWindow.StyleMask([.titled, .closable, .fullSizeContentView, .nonactivatingPanel]).union(resizable ? .resizable : []),
                   backing: .buffered, defer: false)
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        [.closeButton, .miniaturizeButton, .zoomButton].forEach { standardWindowButton($0)?.isHidden = true }
        isFloatingPanel = true
        appearance = AppAppearance.current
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
        let sizer = Sizer()
        let host = NSHostingView(rootView: view.tint(accent).onGeometryChange(for: CGSize.self) { $0.size } action: { s in sizer.resize(s) })
        host.safeAreaRegions = []  // the hidden title bar would otherwise leave an empty strip on top
        host.translatesAutoresizingMaskIntoConstraints = false
        self.fit = fit
        blur.addSubview(host)
        NSLayoutConstraint.activate([host.leadingAnchor.constraint(equalTo: blur.leadingAnchor), host.trailingAnchor.constraint(equalTo: blur.trailingAnchor),
                                     host.topAnchor.constraint(equalTo: blur.topAnchor), host.bottomAnchor.constraint(equalTo: blur.bottomAnchor)])
        contentView = blur
        if let autosave { setFrameAutosaveName(autosave) }
        if fit {  // follow the content's height (the view must size itself, e.g. fixedSize vertically)
            sizer.resize = { [weak self] s in
                guard let self, s.height > 1, abs(self.frame.height - s.height) > 0.5 else { return }
                self.setContentSize(NSSize(width: self.frame.width, height: ceil(s.height)))
            }
            setContentSize(NSSize(width: size.width, height: ceil(host.fittingSize.height)))
        }
        // a menu bar menu opening (ours or another app's) closes this, so panels and menus never stack.
        // Popups inside the panel aren't menu bar menus, so they don't count. Other apps' menus take key → windowDidResignKey.
        NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] n in
            guard let self, self.isVisible, let m = n.object as? NSMenu, MenuBar.shared.ownsMenu(m) else { return }
            self.hide()
        }
    }

    /// Fitting panels keep their top edge where it was shown when the content grows or shrinks.
    func windowDidResize(_ n: Notification) {
        guard fit, let top, abs(frame.maxY - top) > 0.5 else { return }
        setFrameOrigin(NSPoint(x: frame.minX, y: top - frame.height))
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
        top = frame.maxY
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
