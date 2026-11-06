import AppKit
import SwiftUI

struct AgentWorkspace: View {
    @ObservedObject var hub = AgentHub.shared
    @ObservedObject var console = TerminalConsole.shared
    @ObservedObject var usage = ClaudeStore.shared
    @StateObject private var accounts = AccountStatus()  // sign-in state, same as Home › Accounts
    @State private var tab = "Sessions"
    @State private var query = ""
    init(tab: String = "Sessions") { _tab = State(initialValue: tab) }
    var visible: [Session] {
        hub.sessions.filter {
            (hub.filter == "All" || (hub.filter == "Needs you" ? $0.status == "waiting" : $0.status == "busy")) &&
            (query.isEmpty || [$0.name, $0.cwd, $0.agent].contains { $0.localizedCaseInsensitiveContains(query) })
        }
    }
    var selected: Session? { visible.first { $0.id == hub.selection } ?? visible.first }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                AccentTabs(tabs: ["Sessions", "Terminals", "Connections"], selection: $tab)
                Spacer()
            }
            if let error = hub.error {
                HStack(alignment: .top) {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red).textSelection(.enabled)
                    Spacer(); Button("Dismiss") { hub.error = nil }
                }.font(.callout)
            }
            if let notice = hub.notice {
                HStack { Text(notice).font(.callout).textSelection(.enabled); Spacer(); Button("Dismiss") { hub.notice = nil } }
            }
            if !Feature.claude.on {
                ContentUnavailableView {
                    Label("Agents are off", systemImage: "terminal")
                } description: { Text("Turn them on to see sessions and answer requests.") }
                actions: { Button("Turn On") { Prefs.d.set(true, forKey: Feature.claude.key); hub.tick() } }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if tab == "Connections" { connections }
            else if tab == "Terminals" { EmbeddedTerminalsView() }
            else {
                HStack {
                    TextField("Search sessions", text: $query).textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Search sessions")
                    Picker("Session status", selection: $hub.filter) {
                        ForEach(["All", "Needs you", "Working"], id: \.self) { Text($0).tag($0) }
                    }.frame(width: 160)
                }
                if hub.sessions.isEmpty {
                    ContentUnavailableView {
                        Label("No sessions", systemImage: "terminal")
                    } description: { Text("Claude Code and Codex sessions show up here on their own.") }
                    actions: { Button("Refresh") { hub.discoverTerminals() } }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if visible.isEmpty {
                    ContentUnavailableView {
                        Label("No matching sessions", systemImage: "magnifyingglass")
                    } description: { Text(query.isEmpty ? "Nothing matches this filter." : "Nothing matches “\(query)”.") }
                    actions: { Button("Clear filters") { query = ""; hub.filter = "All" } }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    HSplitView {
                        ScrollView {
                            LazyVStack(spacing: 4) {
                                ForEach(visible, id: \.id) { session in
                                    Button { hub.selection = session.id } label: {
                                        AgentSessionLabel(session: session)
                                            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                                            .background(selected?.id == session.id ? Color.primary.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 8))
                                    }.buttonStyle(.plain).help(session.cwd)
                                }
                            }
                        }.frame(minWidth: 180, idealWidth: 210, maxWidth: 250)
                        if let selected { detail(selected).padding(.leading, 12).frame(minWidth: 290, maxWidth: .infinity) }
                    }
                }
                Divider()
                AccountUsageView()

            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.horizontal, 24).padding(.vertical, 20)  // 24 matches the settings header's inset
        .onAppear { hub.start(); usage.start() }
    }

    var connections: some View {
        Form {
            Section {
                ForEach(AgentProvider.allCases) { provider in
                    let installed = AgentSetup.installed(provider)
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(provider.title).font(.headline)
                            if provider != .gemini { Text(provider == .claude ? accounts.claude : accounts.codex).foregroundStyle(.secondary) }
                            Text("Notch controls: " + (installed ? "On. Restart its sessions to apply." : "Off")).foregroundStyle(.secondary)
                            Text(provider == .gemini ? "Status and activity. Answer requests in its terminal." : provider == .claude ? "Status, permissions, questions and plans." : "Status, activity and permissions. Needs Codex hooks turned on.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(installed ? "Turn Off" : "Turn On") { hub.connect(provider, on: !installed) }
                    }.padding(.vertical, 6)
                }
            } header: { Text("Notch controls") } footer: {
                Text("Sessions show up without these. Turning them on lets you answer permissions, questions and plans from the notch; Mac Utils backs up the CLI's settings first.")
            }
            Section("Controls") {
                ShortcutRecorder(hotKey: .agents)
                Button("Notifications…") { openSettingsPage(.notifications) }
            }
            Section("Local data") {
                Text("Activity stays on this Mac. Each session keeps its last 40 events. Unanswered requests go back to the terminal after 2 minutes.").font(.callout).foregroundStyle(.secondary)
                Button("Show in Finder") {
                    do { try AgentBridge.prepare(AgentBridge.root); NSWorkspace.shared.open(AgentBridge.root) }
                    catch { hub.error = error.localizedDescription }
                }
            }
        }.formStyle(.grouped)
        .onAppear { accounts.refresh() }
    }

    func detail(_ session: Session) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(session.name).font(.title3.weight(.semibold)).textSelection(.enabled)
                        Text(session.cwd).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    Spacer()
                    Button("Control") { TerminalConsole.shared.open(session) }.disabled(console.busy)
                    Button("Open terminal") { hub.focus(session) }
                }
                AgentSessionLabel(session: session, showName: false)
                if console.session?.id == session.id { TerminalConsoleView().frame(minHeight: 360) }
                ForEach(hub.requests.filter { $0.sessionID == session.id }) { request in
                    AgentRequestView(request: request)
                }
                if session.status == "waiting", !hub.requests.contains(where: { $0.sessionID == session.id }) {
                    Text("Answer this one in the terminal.").font(.callout).foregroundStyle(.secondary)
                }
                Divider()
                Text("Recent activity").font(.headline)
                if let record = hub.records.first(where: { $0.id == session.id }) {
                    ForEach(record.history.reversed()) { event in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(event.title).font(.callout.weight(.medium))
                                Spacer()
                                Text(event.date.formatted(date: .omitted, time: .shortened)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                            }
                            if event.detail != event.title {
                                Text(event.detail).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary).lineLimit(4).textSelection(.enabled)
                                    .help(event.detail)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else {
                    Text("Turn on notch controls for \(session.agent) in Connections to see its activity.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        }
    }
}

struct AgentSessionLabel: View {
    var session: Session
    var showName = true
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if showName { Text(session.name).font(.callout.weight(.semibold)).lineLimit(1).truncationMode(.middle) }
            HStack(spacing: 6) {
                Image(systemName: session.status == "waiting" ? "exclamationmark.circle" : session.status == "busy" ? "circle.dotted" : session.status == "running" ? "terminal" : "checkmark.circle")
                    .foregroundStyle(session.status == "waiting" ? Color.orange : .secondary)
                Text(session.agent + " · " + (session.status == "waiting" ? "Needs you" : session.status == "busy" ? "Working" : session.status == "running" ? "Running in terminal" : "Ready"))
            }.font(.caption).foregroundStyle(.secondary)
            if let why = session.waitingFor { Text(why).font(.caption).lineLimit(2).foregroundStyle(.secondary) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Reuse the Notepad's Markdown styling, with editing disabled for agent-supplied plans.
struct AgentPlanView: NSViewRepresentable {
    var text: String
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        let view = MDTextView(usingTextLayoutManager: false)
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.isVerticallyResizable = true
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        view.setAccessibilityLabel("Agent plan")
        scroll.documentView = view
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView, let storage = view.textStorage else { return }
        if view.string != text { view.string = text }
        styleMarkdown(storage, accent: accentNS)
        let full = NSRange(location: 0, length: storage.length)
        let fences = try? NSRegularExpression(pattern: "(?m)^```[^\\n]*\\n([\\s\\S]*?)^```[ \\t]*$")
        for match in fences?.matches(in: text, range: full) ?? [] {
            storage.setAttributes([.font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular), .foregroundColor: NSColor.labelColor,
                                   .backgroundColor: NSColor.labelColor.withAlphaComponent(0.06)], range: match.range(at: 1))
            for range in [NSRange(location: match.range.location, length: match.range(at: 1).location - match.range.location),
                          NSRange(location: NSMaxRange(match.range(at: 1)), length: NSMaxRange(match.range) - NSMaxRange(match.range(at: 1)))] {
                storage.setAttributes([.font: NSFont.systemFont(ofSize: 0.1), .foregroundColor: NSColor.clear], range: range)
            }
        }
    }
}

struct AgentRequestView: View {
    var request: AgentRequest
    var compact = false
    @ObservedObject var hub = AgentHub.shared
    @State private var answers: [String: String] = [:]
    @State private var feedback = ""
    @State private var showInput = false
    var canAnswer: Bool {
        (request.tool != "ExitPlanMode" || request.plan?.isEmpty == false) && request.questions.allSatisfy { !(answers[$0.question] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(request.tool == "ExitPlanMode" ? "Review plan" : request.questions.isEmpty ? "Allow \(request.tool)?" : "Answer \(request.provider.title)", systemImage: "exclamationmark.bubble")
                .font(.headline)
            if compact {
                DisclosureGroup("Full request", isExpanded: $showInput) {
                    ScrollView([.horizontal, .vertical]) {
                        Text(request.plan ?? request.input).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    }.frame(height: 100)
                }
                HStack {
                    Button("Review request") { hub.selection = request.sessionID; hub.filter = "All"; openSettingsPage(.agents) }
                    if request.questions.isEmpty && request.tool != "ExitPlanMode" {
                        Button("Deny") { hub.respond(request, allow: false) }
                        Button("Allow once") { hub.respond(request, allow: true) }.disabled(!showInput)
                    }
                }
                if !showInput && request.questions.isEmpty { Text("Open the full request to allow it.").font(.caption).foregroundStyle(.secondary) }
            } else {
                if let plan = request.plan {
                    AgentPlanView(text: plan).frame(height: 220)
                } else if request.questions.isEmpty {
                    ScrollView([.horizontal, .vertical]) {
                        Text(request.input).font(.system(.callout, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(minHeight: 80, maxHeight: 220)
                }
                ForEach(Array(request.questions.enumerated()), id: \.offset) { _, question in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(question.question).font(.callout.weight(.semibold))
                        ForEach(Array(question.options.enumerated()), id: \.offset) { _, option in
                            if question.multiSelect == true {
                                Toggle(option.label, isOn: Binding(get: {
                                    (answers[question.question] ?? "").components(separatedBy: ", ").contains(option.label)
                                }, set: { selected in
                                    var values = (answers[question.question] ?? "").components(separatedBy: ", ").filter { !$0.isEmpty && $0 != option.label }
                                    if selected { values.append(option.label) }; answers[question.question] = values.joined(separator: ", ")
                                }))
                            } else {
                                Button { answers[question.question] = option.label } label: {
                                    HStack {
                                        Image(systemName: answers[question.question] == option.label ? "checkmark.circle.fill" : "circle")
                                        Text(option.label); if let description = option.description { Text(description).foregroundStyle(.secondary) }
                                    }.frame(maxWidth: .infinity, alignment: .leading)
                                }.buttonStyle(.bordered)
                            }
                        }
                        Text("Your answer").font(.caption)
                        TextField("Type or choose an answer", text: Binding(get: { answers[question.question] ?? "" }, set: { answers[question.question] = $0 }))
                            .textFieldStyle(.roundedBorder).accessibilityLabel("Your answer to \(question.question)")
                    }
                }
                if request.tool == "ExitPlanMode" {
                    Text("Feedback (optional)").font(.callout)
                    TextField("What should change?", text: $feedback).textFieldStyle(.roundedBorder).accessibilityLabel("Plan feedback")
                }
                HStack {
                    Button(request.tool == "ExitPlanMode" ? "Request Changes" : "Deny") { hub.respond(request, allow: false, feedback: feedback) }
                    Spacer()
                    Button(request.tool == "ExitPlanMode" ? "Approve plan" : request.questions.isEmpty ? "Allow once" : "Send answers") {
                        hub.respond(request, allow: true, answers: answers)
                    }.buttonStyle(.borderedProminent).disabled(!canAnswer)
                }
                if !canAnswer { Text(request.tool == "ExitPlanMode" ? "No plan text. Review it in the terminal." : "Answer every question first.").font(.caption).foregroundStyle(.secondary) }
                Text("Only this request. Your permission rules still apply.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
        .id(request.id)
    }
}

struct IslandAgents: View {
    var small = false
    @ObservedObject var hub = AgentHub.shared
    @ObservedObject var console = TerminalConsole.shared
    @AppStorage("island.agentTab") private var tab = "Sessions"
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Agents").font(.headline)
                if !small {
                    AccentTabs(tabs: ["Sessions", "Terminal"], selection: $tab)
                }
                Spacer()
                Button("All Sessions") { openSettingsPage(.agents) }.font(.caption)
            }
            if !small && tab == "Terminal" {
                EmbeddedTerminalsView()  // a real terminal (SwiftTerm) running in the notch
            } else {
                sessions
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    @ViewBuilder var sessions: some View {
        AccountUsageView(compact: true)
        Divider()
        if console.session != nil {
            TerminalConsoleView()
        } else if let request = hub.requests.first {
            if small {
                Label("A request needs you", systemImage: "exclamationmark.bubble").font(.callout)
                Button("Review request") { hub.selection = request.sessionID; hub.filter = "All"; openSettingsPage(.agents) }
            } else { AgentRequestView(request: request, compact: true) }
        }
        if console.session == nil, hub.sessions.isEmpty {
            Text("Claude Code and Codex sessions show up here.").font(.callout).foregroundStyle(.secondary)
            Button("Refresh") { hub.discoverTerminals() }
        } else if console.session == nil {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(hub.sessions, id: \.id) { session in
                        HStack {
                            AgentSessionLabel(session: session)
                            Button("Control") { console.open(session) }.disabled(console.busy)
                            Button("Open") { hub.focus(session) }.help("Open \(session.name) in its terminal")
                        }
                    }
                }
            }
        }
    }
}

/// Tabs in the app accent with `accentInk` text. The system segmented control puts white text on the light
/// accents, which reads washed out.
struct AccentTabs: View {
    let tabs: [String]
    @Binding var selection: String
    var body: some View {
        HStack(spacing: 2) {
            ForEach(tabs, id: \.self) { tab in
                let on = selection == tab
                Button { selection = tab } label: {
                    Text(tab).font(.callout.weight(on ? .semibold : .regular))
                        .foregroundStyle(on ? accentInk : .primary)
                        .padding(.horizontal, 12).padding(.vertical, 4)
                        .background(on ? accent : .clear, in: RoundedRectangle(cornerRadius: 6))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(2)
        .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }
}
