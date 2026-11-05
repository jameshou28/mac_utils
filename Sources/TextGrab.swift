import AppKit
import SwiftUI
import Vision

/// Text Grab: drag over any part of the screen, the text in it is read on-device (Vision) and copied.
/// The copy lands in Clipboard history through its normal pasteboard poll.
enum TextGrab {
    static var enabled: Bool { Prefs.d.object(forKey: "grab.enabled") as? Bool ?? true }
    private static var running = false

    static func setUp() {
        HotKey.textGrab.action = { start() }
        apply()
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { _ in apply() }
    }
    private static var registered = false
    private static func apply() {
        guard enabled != registered else { return }
        registered = enabled
        enabled ? HotKey.textGrab.registerSaved() : HotKey.textGrab.register(.none)
    }

    static func start() {
        guard enabled, !running else { return }
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
            report(false, "Allow Screen Recording", "System Settings › Privacy & Security › Screen & System Audio Recording")
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
            return
        }
        running = true
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("textgrab-\(UUID().uuidString).png")
        // the system's own region picker (crosshair, Esc cancels, space toggles window mode)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = ["-i", "-x", file.path]
        p.terminationHandler = { _ in
            Task {
                defer { try? FileManager.default.removeItem(at: file); running = false }
                guard FileManager.default.fileExists(atPath: file.path) else { return }  // Esc: nothing picked
                let lines = (try? await recognize(file)) ?? []
                await MainActor.run { finish(lines) }
            }
        }
        do { try p.run() } catch { running = false; report(false, "Text Grab failed", error.localizedDescription) }
    }

    /// Recognized lines, top to bottom.
    static func recognize(_ url: URL) async throws -> [String] {
        var req = RecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = true
        return try await req.perform(on: url).compactMap { $0.topCandidates(1).first?.string }
    }

    @MainActor static func finish(_ lines: [String]) {
        guard !lines.isEmpty else { return report(false, "No text found", nil) }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(lines.joined(separator: "\n"), forType: .string)
        report(true, lines.count == 1 ? "Copied text" : "Copied \(lines.count) lines", lines[0])
    }

    /// Island banner when the island is on; otherwise just a sound.
    static func report(_ ok: Bool, _ title: String, _ subtitle: String?) {
        if Island.enabled {
            IslandState.shared.show(IslandBanner(icon: ok ? "text.viewfinder" : "exclamationmark.triangle.fill",
                                                 tint: ok ? .green : .orange, title: title, subtitle: subtitle))
        } else if ok { NSSound(named: "Pop")?.play() } else { NSSound.beep() }
    }
}

struct TextGrabPage: View {
    @AppStorage("grab.enabled") private var enabled = true
    var body: some View {
        Form {
            Section {
                Toggle("Text Grab", isOn: $enabled)
                ShortcutRecorder(hotKey: HotKey.textGrab)
                TileToggle(title: "Show in Quick Panel", tile: .builtin(.textGrab))
                Button("Grab Text Now") { TextGrab.start() }
            } footer: {
                Text("Drag over any part of the screen; the text in it is read on this Mac and copied (it also shows up in Clipboard history). Esc cancels. Needs Screen Recording permission.")
            }
        }
        .formStyle(.grouped)
    }
}
