import SwiftUI

struct AccountUsageView: View {
    @ObservedObject var store = ClaudeStore.shared
    var compact = false
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Usage left").font(compact ? .callout.weight(.semibold) : .headline)
                Spacer()
                Button(store.loading ? "Refreshing…" : "Refresh") { store.refreshUsage() }
                    .font(.caption).disabled(store.loading)
            }
            ForEach(Prefs.sources.filter(Prefs.shows), id: \.self) { source in
                let usage = store.usage.first { $0.source == source }
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(source).font(.callout.weight(.medium)).frame(width: 50, alignment: .leading)
                    if let usage {
                        ForEach(usage.limits.prefix(2), id: \.label) { limit in
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(Int(limit.remainingPercent))% left").font(.callout.weight(.semibold)).monospacedDigit()
                                Text(limit.label).font(.caption).foregroundStyle(.secondary)
                                if !compact {
                                    Text(limit.resetsAt == .distantFuture ? "Reset time unavailable" : "Resets in \(duration(limit.resetsAt.timeIntervalSinceNow))")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityElement(children: .combine)
                            .accessibilityLabel("\(source), \(limit.label), \(Int(limit.remainingPercent)) percent remaining")
                            .accessibilityValue(limit.resetsAt == .distantFuture ? "Reset time unavailable" : "Resets in \(duration(limit.resetsAt.timeIntervalSinceNow))")
                        }
                        if Date().timeIntervalSince(usage.updated) > 240 {
                            Text("Stale").font(.caption).foregroundStyle(.orange).help("Last updated \(usage.updated.formatted())")
                        }
                    } else {
                        Text(store.loading ? "Reading account limits…" : "Usage unavailable").font(.caption).foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        if !store.loading { Button("Accounts") { openSettingsPage(.home) }.font(.caption) }
                    }
                }
            }
            if !compact, !store.loading, store.usage.isEmpty {
                Text("Sign in to the CLI account in Accounts, then refresh. Unavailable limits are never shown as zero.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .onAppear {
            if store.usage.isEmpty || store.usage.contains(where: { Date().timeIntervalSince($0.updated) > 60 }) { store.refreshUsage() }
        }
    }
}
