import AppKit
import Combine
import SwiftUI

// MARK: - Widget

/// Sessions follow AgentHub (no polling of its own); usage is pushed in by App.fetchUsage (one CLI poll for the menu bar and the widget).
final class ClaudeStore: ObservableObject {
    static let shared = ClaudeStore()
    @Published var sessions: [Session] = []
    @Published var usage: [Usage] = []
    @Published var loading = true
    var refreshUsage: () -> Void = {}
    var frozen = false  // --snapshot keeps its sample data
    private var started = false, lastKey = ""
    private var hub: AnyCancellable?

    func start() {
        guard !started, !frozen else { return }
        started = true
        tick()
        // AgentHub publishes when its sessions change; read them after the change lands
        hub = AgentHub.shared.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.tick() }
    }

    func tick() {
        let s = readSessions()
        let key = s.map { $0.id + $0.status + ($0.waitingFor ?? "") + $0.name + $0.cwd }.joined()
        if key != lastKey { sessions = s; lastKey = key }  // running times tick in the widget's own 30 s timeline
    }
}

struct ClaudeWidget: View {
    let size: WSize
    @ObservedObject private var c = ClaudeStore.shared

    var body: some View {
        DeskTimeline(every: 30) { ctx in  // elapsed times show minutes; sessions redraw on change
            Group {
                switch size {
                case .small: small(ctx.date)
                case .medium:
                    HStack(alignment: .top, spacing: 16) {
                        usage(ctx.date, compact: true).frame(width: 150)
                        sessions(ctx.date)
                    }
                case .large:
                    VStack(alignment: .leading, spacing: 10) {
                        usage(ctx.date, compact: false)
                        Divider()
                        sessions(ctx.date)
                    }
                case .extraLarge:
                    HStack(alignment: .top, spacing: 24) {
                        usage(ctx.date, compact: false).frame(width: 300)
                        Divider()
                        sessions(ctx.date)
                    }
                }
            }
        }
        .padding(16)
        .onAppear { c.start() }
    }

    var claude: Usage? { c.usage.first { $0.source == "Claude" } }

    func small(_ now: Date) -> some View {
        let five = claude?.limits.first { $0.label == "5-hour" }, week = claude?.limits.first { $0.label == "Weekly" }
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Claude").font(.system(size: 12, weight: .bold)).foregroundStyle(accent).textCase(.uppercase)
                Spacer()
                summary
            }
            Spacer(minLength: 0)
            Text(five.map { "\(Int($0.pct))%" } ?? (c.loading ? "…" : "—"))
                .font(.system(size: 40, weight: .light, design: .rounded)).monospacedDigit()
            bar(five?.pct ?? 0)
            Text(five.map { "5-hour · resets in \(duration($0.resetsAt.timeIntervalSince(now)))" } ?? "5-hour")
                .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            if let week { Text("Weekly \(Int(week.pct))%").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary) }
        }
    }

    /// Working / needs-you counts as small icons.
    var summary: some View {
        HStack(spacing: 6) {
            let busy = c.sessions.filter { $0.status == "busy" }.count, waiting = c.sessions.filter { $0.status == "waiting" }.count
            if waiting > 0 { Label("\(waiting)", systemImage: "exclamationmark.circle.fill").foregroundStyle(accent) }
            if busy > 0 { Label("\(busy)", systemImage: "circle.dotted").foregroundStyle(.secondary) }
        }
        .font(.system(size: 11, weight: .semibold)).labelStyle(.titleAndIcon)
    }

    func bar(_ pct: Double) -> some View {
        Capsule().fill(.primary.opacity(0.12)).frame(height: 6)
            .overlay(alignment: .leading) {
                GeometryReader { g in Capsule().fill(accent).frame(width: g.size.width * min(1, max(0, pct / 100))) }
            }
    }

    func usage(_ now: Date, compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: compact ? 7 : 10) {
            if c.usage.isEmpty {
                Text("Claude").font(.system(size: 12, weight: .bold)).foregroundStyle(accent).textCase(.uppercase)
                Text(c.loading ? "Loading usage…" : "Couldn't read usage. Is Claude Code signed in?")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            }
            ForEach(c.usage, id: \.source) { u in
                Text(u.source).font(.system(size: 12, weight: .bold)).foregroundStyle(accent).textCase(.uppercase)
                ForEach(u.limits.prefix(compact ? 2 : 4), id: \.label) { l in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(l.label).font(.system(size: 12, weight: .medium)).lineLimit(1)
                            Spacer()
                            Text("\(Int(l.pct))%").font(.system(size: 12, weight: .semibold, design: .rounded)).monospacedDigit()
                        }
                        bar(l.pct)
                        if !compact, l.resetsAt != .distantFuture {
                            Text(l.resetsAt > now ? "Resets in \(duration(l.resetsAt.timeIntervalSince(now)))" : "Reset since last check")
                                .font(.system(size: 10)).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Spacer(minLength: 0)
        }
    }

    func sessions(_ now: Date) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Sessions").font(.system(size: 12, weight: .bold)).foregroundStyle(.secondary).textCase(.uppercase)
            if c.sessions.isEmpty { Text("No agent sessions").font(.system(size: 12)).foregroundStyle(.secondary) }
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(c.sessions, id: \.id) { s in
                        HStack(spacing: 7) {
                            Image(systemName: s.status == "waiting" ? "exclamationmark.circle.fill" : s.status == "busy" ? "circle.dotted" : "checkmark.circle")
                                .foregroundStyle(s.status == "idle" ? AnyShapeStyle(.secondary) : AnyShapeStyle(accent)).frame(width: 16)
                            VStack(alignment: .leading, spacing: 0) {
                                Text(s.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                                Text(s.status == "waiting" ? "Needs you · \(s.waitingFor ?? "input")"
                                     : s.status == "busy" ? "Working \(duration(now.timeIntervalSince(s.since)))" : s.status == "running" ? "Running in terminal" : "Ready")
                                    .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { AgentHub.shared.focus(s) }  // jump to its terminal
                        .help(s.cwd)
                    }
                }
            }
            .scrollIndicators(.automatic)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
