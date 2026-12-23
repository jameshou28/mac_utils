import AppKit
import AVFoundation
import CoreLocation
import ServiceManagement
import SwiftUI
import UserNotifications

/// First-launch walkthrough: welcome → pick features → permissions → launch at login.
/// Shown once (`onboarding.done`); Settings › Home › "Replay onboarding" opens it again.
@MainActor enum Onboarding {
    static let key = "onboarding.done"
    private static var window: NSWindow?

    /// First launch only: marked done as soon as it's shown, so closing it early doesn't bring it back on every login.
    static func showIfNeeded() {
        guard !Prefs.d.bool(forKey: key) else { return }
        Prefs.d.set(true, forKey: key)
        show()
    }

    static func show() {
        if window == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: OnboardingView { finish() }))
            w.title = "Welcome to Mac Utils"
            w.styleMask = [.titled, .closable, .fullSizeContentView]
            w.titlebarAppearsTransparent = true
            w.isReleasedWhenClosed = false
            w.appearance = AppAppearance.current
            window = w
        }
        window?.center()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    static func finish() {
        Prefs.d.set(true, forKey: key)
        window?.close()
    }
}

/// One permission row: what needs it, live status, and a button that asks (or opens System Settings).
struct Permission: Identifiable {
    let id: String, icon: String, why: String
    let features: [Feature]
    let granted: () -> Bool
    let request: () -> Void

    static func settings(_ pane: String) { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!) }

    @MainActor static let all: [Permission] = [
        Permission(id: "Accessibility", icon: "accessibility", why: "Three-finger click, pasting from clipboard history, dictation typing",
                   features: [.quickPanel, .clipboard, .dictation],
                   granted: { accessibilityTrusted() }, request: { _ = accessibilityTrusted(prompt: true) }),
        Permission(id: "Screen Recording", icon: "rectangle.dashed.badge.record", why: "OCR reads text off the screen",
                   features: [.textGrab],
                   granted: { CGPreflightScreenCaptureAccess() },
                   request: { if !CGRequestScreenCaptureAccess() { settings("Privacy_ScreenCapture") } }),
        Permission(id: "Microphone", icon: "mic", why: "Hold Fn to dictate", features: [.dictation],
                   granted: { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized },
                   request: {
                       if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined { AVCaptureDevice.requestAccess(for: .audio) { _ in } }
                       else { settings("Privacy_Microphone") }
                   }),
        Permission(id: "Location", icon: "location", why: "Local weather in widgets (or type a city later)", features: [.widgets],
                   granted: { CLLocationManager().authorizationStatus.allowed },
                   request: {
                       if CLLocationManager().authorizationStatus == .notDetermined { Weather.shared.start() }
                       else { settings("Privacy_LocationServices") }
                   }),
        Permission(id: "Notifications", icon: "bell.badge", why: "Tells you when an agent finishes or needs you", features: [.claude],
                   granted: { notificationsGranted }, request: { settings("Notifications") }),
    ]

    /// UNUserNotificationCenter is async-only; cached by the onboarding timer.
    @MainActor static var notificationsGranted = false
}

struct OnboardingView: View {
    let done: () -> Void
    @State private var step = 0
    @State private var tick = 0
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    private let timer = Timer.publish(every: 1.5, on: .main, in: .common).autoconnect()

    var body: some View {
        let _ = tick
        VStack(spacing: 0) {
            Group {
                switch step {
                case 0: welcome
                case 1: features
                case 2: permissions
                default: finish
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .padding(.horizontal, 28).padding(.top, 36)
            Divider()
            HStack {
                HStack(spacing: 6) { ForEach(0..<4) { Circle().fill($0 == step ? Color.accentColor : .secondary.opacity(0.3)).frame(width: 7, height: 7) } }
                Spacer()
                if step > 0 { Button("Back") { step -= 1 } }
                Button(step == 3 ? "Done" : "Continue") { step == 3 ? done() : (step += 1) }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
            }
            .padding(16)
        }
        .frame(width: 560, height: 560)
        .onReceive(timer) { _ in
            tick += 1
            UNUserNotificationCenter.current().getNotificationSettings { s in
                let ok = s.authorizationStatus == .authorized || s.authorizationStatus == .provisional
                DispatchQueue.main.async { Permission.notificationsGranted = ok }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in tick += 1 }
    }

    private var welcome: some View {
        VStack(spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 96, height: 96)
            Text("Welcome to Mac Utils").font(.system(size: 26, weight: .bold))
            Text("A menu bar full of small tools: agent monitoring, a notch island, clipboard history, a three-finger quick panel, per-app volume and more.")
                .multilineTextAlignment(.center).foregroundStyle(.secondary).frame(maxWidth: 400)
            Text("Takes about a minute to set up.").font(.callout).foregroundStyle(.tertiary)
        }
        .padding(.top, 30)
    }

    private var features: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Pick your features").font(.title2.bold())
            Text("Turn off anything you don't want. You can change this any time in Settings › Features.").foregroundStyle(.secondary)
            FeaturesPage().scrollContentBackground(.hidden).padding(.horizontal, -20)
        }
    }

    private var permissions: some View {
        let needed = Permission.all.filter { $0.features.contains(where: \.on) }
        return VStack(alignment: .leading, spacing: 8) {
            Text("Permissions").font(.title2.bold())
            Text("Only what your features need. Each one can be skipped and granted later.").foregroundStyle(.secondary)
            Form {
                Section {
                    ForEach(needed) { p in
                        HStack {
                            Label {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(p.id)
                                    Text(p.why).font(.caption).foregroundStyle(.secondary)
                                }
                            } icon: { Image(systemName: p.icon).frame(width: 22) }
                            Spacer()
                            if p.granted() { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                            else { Button("Allow") { p.request() } }
                        }
                    }
                } footer: {
                    if Feature.mixer.on {
                        Text("Volume Mixer asks for System Audio Recording the first time you change an app's volume or output.")
                    }
                }
            }
            .formStyle(.grouped).toggleStyle(AccentSwitch()).scrollContentBackground(.hidden).padding(.horizontal, -20)
        }
    }

    private var finish: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("You're set").font(.title2.bold())
            Form {
                Toggle("Launch at login", isOn: Binding(get: { launchAtLogin }, set: { on in
                    do { try on ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister() }
                    catch { NSLog("launch at login: \(error)") }
                    launchAtLogin = SMAppService.mainApp.status == .enabled
                }))
            }
            .formStyle(.grouped).toggleStyle(AccentSwitch()).scrollContentBackground(.hidden).padding(.horizontal, -20)
            VStack(alignment: .leading, spacing: 6) {
                Text("Tips").font(.headline)
                Label("Click the Claude icon in the menu bar for usage and sessions", systemImage: "menubar.rectangle")
                if Feature.quickPanel.on { Label("Three-finger click anywhere for the quick panel", systemImage: "circle.grid.cross") }
                if Feature.island.on { Label("Hover the notch for the island", systemImage: "rectangle.topthird.inset.filled") }
                Label("Search any setting from the Settings sidebar", systemImage: "magnifyingglass")
            }
            .foregroundStyle(.secondary)
        }
    }
}

// ponytail: anything past "not asked / refused" counts, so a when-in-use grant isn't shown as missing.
extension CLAuthorizationStatus {
    var allowed: Bool { ![.notDetermined, .denied, .restricted].contains(self) }
}
