import AppKit
import SwiftUI

struct AgentWorkspace: View {
    @ObservedObject var hub = AgentHub.shared
    @ObservedObject var usage = ClaudeStore.shared
    @State private var tab = "Sessions"
    @State private var query = ""
    @AppStorage("dictation.enabled") private var voiceTyping = false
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
                Picker("Agent workspace", selection: $tab) { Text("Sessions").tag("Sessions"); Text("Connections").tag("Connections") }
                    .pickerStyle(.segmented).labelsHidden().frame(width: 240)
                Spacer()
                if tab == "Sessions" { Text("Updated locally every second").font(.caption).foregroundStyle(.secondary) }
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
                    Label("Agent workspace is off", systemImage: "terminal")
                } description: { Text("Turn it on to monitor sessions and answer requests.") }
                actions: { Button("Enable agent workspace") { Prefs.d.set(true, forKey: Feature.claude.key); hub.tick() } }
            } else if tab == "Connections" { connections }
            else {
                HStack {
                    TextField("Search projects or agents", text: $query).textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Search projects or agents")
                    Picker("Session status", selection: $hub.filter) {
                        ForEach(["All", "Needs you", "Working"], id: \.self) { Text($0).tag($0) }
                    }.frame(width: 160)
                }
                if hub.sessions.isEmpty {
                    ContentUnavailableView {
                        Label("Your agents appear here", systemImage: "terminal")
                    } description: { Text("Claude Code and Codex sessions already running in your terminals appear automatically.") }
                    actions: { Button("Refresh sessions") { hub.discoverTerminals() } }
                } else if visible.isEmpty {
                    ContentUnavailableView {
                        Label("No matching sessions", systemImage: "magnifyingglass")
                    } description: { Text(query.isEmpty ? "No sessions are \(hub.filter.lowercased())." : "No projects or agents match “\(query)”.") }
                    actions: { Button("Clear filters") { query = ""; hub.filter = "All" } }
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
                if !usage.usage.isEmpty {
                    Divider()
                    HStack(alignment: .top, spacing: 24) {
                        ForEach(usage.usage, id: \.source) { u in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(u.source).font(.callout.weight(.semibold))
                                ForEach(u.limits.prefix(2), id: \.label) { limit in
                                    HStack { Text(limit.label); Spacer(); Text("\(Int(limit.pct))% used").monospacedDigit() }.font(.caption)
                                    ProgressView(value: min(100, max(0, limit.pct)), total: 100).tint(accent)
                                        .accessibilityLabel("\(u.source) \(limit.label), \(Int(limit.pct)) percent used")
                                    Text(limit.resetsAt == .distantFuture ? "Reset time unavailable" : "Resets in \(duration(limit.resetsAt.timeIntervalSinceNow))")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Text("Updated \(u.updated.formatted(date: .omitted, time: .shortened))").font(.caption).foregroundStyle(.secondary)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
        }
        .padding(20)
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
                            Text(installed ? "Optional hooks connected; restart sessions to load changes." : provider == .gemini ? "Not connected" : "Terminal monitoring is automatic. Extra controls are off.").foregroundStyle(.secondary)
                            Text(provider == .gemini ? "Live status and activity. Answer requests in Gemini's terminal." : provider == .claude ? "Status, permissions, questions and plan review." : "Status, activity and permission decisions. Requires a Codex version with hooks enabled and trusted.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(installed ? "Disconnect" : "Connect") { hub.connect(provider, on: !installed) }
                    }.padding(.vertical, 6)
                }
            } header: { Text("Optional hook controls") } footer: {
                Text("Existing Claude/Codex terminals are detected without setup. Connect enables extra controls using Mac Utils hooks and saves a config backup. Disconnect removes those hooks. No account or API key is needed.")
            }
            Section("Controls") {
                ShortcutRecorder(hotKey: .agents)
                Toggle("Built-in voice typing (hold Fn)", isOn: $voiceTyping)
                Text(voiceTyping ? "Turn off to use Wispr Flow without a second Fn listener." : "Voice typing is off. Mac Utils does not listen to Fn or record audio.").font(.caption).foregroundStyle(.secondary)
                Button("Open notification settings") { openSettingsPage(.notifications) }
            }
            Section("Local data") {
                Text("Recent tool activity is stored locally. Session histories keep the latest 40 events. Requests expire after two minutes and return to the terminal.").font(.callout).foregroundStyle(.secondary)
                Button("Show agent data in Finder") {
                    do { try AgentBridge.prepare(AgentBridge.root); NSWorkspace.shared.open(AgentBridge.root) }
                    catch { hub.error = error.localizedDescription }
                }
            }
        }.formStyle(.grouped)
    }

    func detail(_ session: Session) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(session.name).font(.title3.weight(.semibold)).textSelection(.enabled)
                        Text(session.cwd).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    Spacer(); Button("Open terminal") { hub.focus(session) }
                }
                AgentSessionLabel(session: session, showName: false)
                ForEach(hub.requests.filter { $0.sessionID == session.id }) { request in
                    AgentRequestView(request: request)
                }
                if session.status == "waiting", !hub.requests.contains(where: { $0.sessionID == session.id }) {
                    Text("This prompt needs a response in the terminal.").font(.callout).foregroundStyle(.secondary)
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
                    Text("Connect \(session.agent) to see tool activity here. Live status is available from its session file.")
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
            Label(request.tool == "ExitPlanMode" ? "Review plan" : request.questions.isEmpty ? "Permission request: \(request.tool)" : "Answer \(request.provider.title)", systemImage: "exclamationmark.bubble")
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
                if !showInput && request.questions.isEmpty { Text("Expand the full request before allowing it.").font(.caption).foregroundStyle(.secondary) }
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
                    Text("Feedback for the agent (optional)").font(.callout)
                    TextField("Describe the revision", text: $feedback).textFieldStyle(.roundedBorder).accessibilityLabel("Plan feedback")
                }
                HStack {
                    Button(request.tool == "ExitPlanMode" ? "Request revision" : "Deny") { hub.respond(request, allow: false, feedback: feedback) }
                    Spacer()
                    Button(request.tool == "ExitPlanMode" ? "Approve plan" : request.questions.isEmpty ? "Allow once" : "Send answers") {
                        hub.respond(request, allow: true, answers: answers)
                    }.buttonStyle(.borderedProminent).disabled(!canAnswer)
                }
                if !canAnswer { Text(request.tool == "ExitPlanMode" ? "Plan text was not supplied. Review and approve it in the terminal." : "Answer each question to continue.").font(.caption).foregroundStyle(.secondary) }
                Text("Applies only to this request. The agent's permission rules still apply.").font(.caption).foregroundStyle(.secondary)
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
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Agents").font(.headline)
                Spacer()
                Button("Open workspace") { openSettingsPage(.agents) }.font(.caption)
            }
            if let request = hub.requests.first {
                if small {
                    Label("A request needs your review", systemImage: "exclamationmark.bubble").font(.callout)
                    Button("Review request") { hub.selection = request.sessionID; hub.filter = "All"; openSettingsPage(.agents) }
                } else { AgentRequestView(request: request, compact: true) }
            }
            if hub.sessions.isEmpty {
                Text("Existing Claude Code and Codex terminals appear here automatically.").font(.callout).foregroundStyle(.secondary)
                Button("Refresh sessions") { hub.discoverTerminals() }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(hub.sessions, id: \.id) { session in
                            HStack {
                                AgentSessionLabel(session: session)
                                Button("Open") { hub.focus(session) }.help("Open \(session.name) in its terminal")
                            }
                        }
                    }
                }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }
}
