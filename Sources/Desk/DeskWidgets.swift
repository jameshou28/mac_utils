// Desktop widgets (ported from the Desklets app, github.com/jameshou28/widgets).
import EventKit
import SwiftUI

/// Accent presets for the right-click menu. Green is the default.
let accentPresets: [(name: String, hex: String)] = [
    ("Green", "#6BCC87"), ("Mint", "#7FD8C4"), ("Teal", "#5BB8C9"), ("Blue", "#6AA6F0"), ("Indigo", "#8C8CEB"),
    ("Purple", "#B58CE6"), ("Pink", "#EE8DB7"), ("Red", "#EE7C74"), ("Orange", "#F0A35E"), ("Yellow", "#E8CD5F"), ("Graphite", "#A2A6AD"),
]
var accentNS: NSColor { NSColor(hex: defaults.string(forKey: "accent") ?? "") ?? NSColor(hex: accentPresets[0].hex)! }
/// The single accent used everywhere (Settings → Accent Color).
var accent: Color { Color(nsColor: accentNS) }
/// Text drawn on top of the accent: dark on light accents, white on dark ones.
var accentInk: Color {
    let c = accentNS.usingColorSpace(.sRGB)!
    return 0.299 * c.redComponent + 0.587 * c.greenComponent + 0.114 * c.blueComponent > 0.6 ? Color.black.opacity(0.8) : .white
}

enum Kind: String, CaseIterable {
    case clock, calendar, stats, weather, bluetooth, notes, music, timer, claude
    var title: String {
        ["clock": "Clock", "calendar": "Calendar", "stats": "System Stats", "weather": "Weather", "bluetooth": "Bluetooth", "notes": "Notes", "music": "Now Playing", "timer": "Timer", "claude": "Claude"][rawValue]!
    }
}

/// Apple's macOS desktop widget sizes, measured from real desktop widgets: a 180 pt grid with 10 pt gutters.
let gridPitch: CGFloat = 180, gutter: CGFloat = 10
enum WSize: String, CaseIterable {
    case small, medium, large, extraLarge
    var cells: (w: Int, h: Int) {
        switch self {
        case .small: (1, 1)
        case .medium: (2, 1)
        case .large: (2, 2)
        case .extraLarge: (4, 2)
        }
    }
    /// 170×170, 350×170, 350×350, 710×350
    var size: CGSize { CGSize(width: CGFloat(cells.w) * gridPitch - gutter, height: CGFloat(cells.h) * gridPitch - gutter) }
    var title: String { self == .extraLarge ? "Extra Large" : rawValue.capitalized }
    var short: String { ["small": "S", "medium": "M", "large": "L", "extraLarge": "XL"][rawValue]! }
}

struct WidgetView: View {
    let kind: Kind, size: WSize
    var editing = false
    var body: some View {
        Group {
            switch kind {
            case .clock: ClockWidget(size: size)
            case .calendar: CalendarWidget(size: size)
            case .stats: StatsWidget(size: size)
            case .weather: WeatherWidget(size: size)
            case .bluetooth: BluetoothWidget(size: size)
            case .notes: NotesWidget(size: size, editing: editing)
            case .music: NowPlayingWidget(size: size)
            case .timer: TimerWidget(size: size)
            case .claude: ClaudeWidget(size: size)
            }
        }
        .frame(width: size.size.width, height: size.size.height)
    }
}

// MARK: - Clock

/// DateFormatters are costly to build; the clock reuses one per format.
private var clockFormatters: [String: DateFormatter] = [:]
func clockFormatter(_ format: String) -> DateFormatter {
    if let f = clockFormatters[format] { return f }
    let f = DateFormatter()
    f.dateFormat = format
    clockFormatters[format] = f
    return f
}

struct ClockWidget: View {
    let size: WSize
    @AppStorage("clock.24h") private var h24 = false
    @AppStorage("clock.seconds") private var seconds = false

    var body: some View {
        // per-second redraws only when seconds are on screen (analog second hand, or the seconds setting); else on the minute
        let everySecond = seconds || size == .large
        let minute = Calendar.current.dateInterval(of: .minute, for: .now)?.start ?? .now
        DeskTimeline(from: everySecond ? .now : minute, every: everySecond ? 1 : 60) { ctx in
            let d = ctx.date
            switch size {
            case .large:
                VStack(spacing: 10) {
                    AnalogClock(date: d).frame(width: 210, height: 210)
                    digital(d, points: 38)
                    Text(d.formatted(.dateTime.weekday(.wide).month(.wide).day()))
                        .font(.system(size: 15, weight: .semibold)).foregroundStyle(.secondary)
                }
            case .extraLarge:
                HStack(spacing: 40) {
                    AnalogClock(date: d).frame(width: 280, height: 280)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(d.formatted(.dateTime.weekday(.wide)))
                            .font(.system(size: 18, weight: .semibold)).foregroundStyle(accent).textCase(.uppercase)
                        digital(d, points: 80)
                        Text(d.formatted(.dateTime.month(.wide).day().year()))
                            .font(.system(size: 18, weight: .medium)).foregroundStyle(.secondary)
                    }
                }
            default:
                VStack(spacing: 2) {
                    Text(d.formatted(.dateTime.weekday(.wide)))
                        .font(.system(size: 14, weight: .semibold)).foregroundStyle(accent).textCase(.uppercase)
                    digital(d, points: size == .small ? (seconds ? 36 : 46) : 72)
                    Text(d.formatted(.dateTime.month(.wide).day().year()))
                        .font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
                }
            }
        }
        .padding(16)
    }

    func digital(_ d: Date, points: CGFloat) -> some View {
        let f = clockFormatter((h24 ? "HH:mm" : "h:mm") + (seconds ? ":ss" : ""))
        return HStack(alignment: .firstTextBaseline, spacing: 3) {
            Text(f.string(from: d)).font(.system(size: points, weight: .medium, design: .rounded)).monospacedDigit()
            if !h24 {
                Text(f.amSymbol == nil ? "" : (Calendar.current.component(.hour, from: d) < 12 ? f.amSymbol : f.pmSymbol))
                    .font(.system(size: points * 0.3, weight: .semibold, design: .rounded)).foregroundStyle(.secondary)
            }
        }
        .lineLimit(1).minimumScaleFactor(0.5)
    }
}

struct AnalogClock: View {
    let date: Date
    var body: some View {
        Canvas { ctx, s in
            let c = CGPoint(x: s.width / 2, y: s.height / 2), r = min(s.width, s.height) / 2
            for i in 0..<60 {
                let a = Double(i) / 60 * 2 * .pi, major = i % 5 == 0
                var p = Path()
                p.move(to: point(c, r * (major ? 0.84 : 0.9), a))
                p.addLine(to: point(c, r * 0.96, a))
                ctx.stroke(p, with: .color(.primary.opacity(major ? 0.9 : 0.35)), style: StrokeStyle(lineWidth: major ? 3 : 1, lineCap: .round))
            }
            let cal = Calendar.current
            let sec = Double(cal.component(.second, from: date)), min = Double(cal.component(.minute, from: date)) + sec / 60
            let hr = Double(cal.component(.hour, from: date) % 12) + min / 60
            hand(ctx, c, r * 0.5, hr / 12, 6, .primary)
            hand(ctx, c, r * 0.75, min / 60, 4, .primary)
            hand(ctx, c, r * 0.82, sec / 60, 1.5, accent)
            ctx.fill(Path(ellipseIn: CGRect(x: c.x - 4, y: c.y - 4, width: 8, height: 8)), with: .color(accent))
        }
    }
    func point(_ c: CGPoint, _ len: CGFloat, _ a: Double) -> CGPoint { CGPoint(x: c.x + len * sin(a), y: c.y - len * cos(a)) }
    func hand(_ ctx: GraphicsContext, _ c: CGPoint, _ len: CGFloat, _ turn: Double, _ w: CGFloat, _ color: Color) {
        var p = Path()
        p.move(to: c)
        p.addLine(to: point(c, len, turn * 2 * .pi))
        ctx.stroke(p, with: .color(color), style: StrokeStyle(lineWidth: w, lineCap: .round))
    }
}

// MARK: - Calendar

/// Day numbers for the month containing `d`, with nil for the leading blank cells.
func monthGrid(_ d: Date, _ cal: Calendar) -> [Int?] {
    let start = cal.date(from: cal.dateComponents([.year, .month], from: d))!
    let days = cal.range(of: .day, in: .month, for: start)!.count
    let lead = (cal.component(.weekday, from: start) - cal.firstWeekday + 7) % 7
    return Array(repeating: nil, count: lead) + (1...days).map { $0 }
}

final class Events: ObservableObject {
    static let shared = Events()
    let store = EKEventStore()
    @Published var upcoming: [EKEvent] = []
    @Published var denied = false
    private var started = false

    func start() {
        guard !started else { return }
        started = true
        store.requestFullAccessToEvents { ok, _ in
            DispatchQueue.main.async {
                self.denied = !ok
                guard ok else { return }
                self.reload()
                NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: self.store, queue: .main) { _ in self.reload() }
                // the list is today's: reload at midnight (and after clock changes) instead of every 5 min
                NotificationCenter.default.addObserver(forName: .NSCalendarDayChanged, object: nil, queue: .main) { _ in self.reload() }
                NotificationCenter.default.addObserver(forName: NSNotification.Name.NSSystemClockDidChange, object: nil, queue: .main) { _ in self.reload() }
            }
        }
    }

    /// Events on one calendar day (empty until access is granted).
    func on(_ day: Date) -> [EKEvent] {
        guard started, !denied else { return [] }
        let start = Calendar.current.startOfDay(for: day)
        return store.events(matching: store.predicateForEvents(withStart: start, end: start.addingTimeInterval(86400), calendars: nil))
            .sorted { ($0.isAllDay ? 0 : 1, $0.startDate) < ($1.isAllDay ? 0 : 1, $1.startDate) }
    }

    /// What's left of today: all-day events, events in progress, and later ones.
    func reload() {
        let now = Date(), endOfDay = Calendar.current.startOfDay(for: now).addingTimeInterval(86400)
        upcoming = store.events(matching: store.predicateForEvents(withStart: now, end: endOfDay, calendars: nil))
            .filter { $0.endDate > now }
            .sorted { ($0.isAllDay ? 0 : 1, $0.startDate) < ($1.isAllDay ? 0 : 1, $1.startDate) }
    }
}

struct CalendarWidget: View {
    let size: WSize
    @ObservedObject private var events = Events.shared
    /// Clicked day (nil = today / upcoming) and how many months away from today the grid shows.
    @State private var focus: Date?
    @State private var monthOffset = 0

    init(size: WSize, focus: Date? = nil) {
        self.size = size
        _focus = State(initialValue: focus)
    }

    var body: some View {
        DeskTimeline(from: Calendar.current.dateInterval(of: .minute, for: .now)?.start ?? .now, every: 60) { ctx in
            switch size {
            case .small: small(ctx.date)
            case .medium:
                HStack(alignment: .top, spacing: 14) {
                    grid(ctx.date, compact: true).fixedSize()
                    eventList(ctx.date)
                }
            case .large:
                VStack(alignment: .leading, spacing: 8) {
                    grid(ctx.date, compact: false)
                    Divider()
                    eventList(ctx.date)
                }
            case .extraLarge:
                HStack(alignment: .top, spacing: 24) {
                    grid(ctx.date, compact: false).fixedSize()
                    Divider()
                    eventList(ctx.date)
                }
            }
        }
        .padding(14)
        .onAppear { events.start() }
    }

    func step(_ systemName: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName).font(.system(size: 11, weight: .bold)).frame(width: 20, height: 20).contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(.secondary)
    }

    /// Small: one day; arrows step a day, clicking the date jumps back to today.
    func small(_ now: Date) -> some View {
        let day = focus ?? now, cal = Calendar.current
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Text(day.formatted(.dateTime.weekday(.wide)))
                    .font(.system(size: 13, weight: .bold)).foregroundStyle(accent).textCase(.uppercase)
                Spacer()
                step("chevron.left") { focus = cal.date(byAdding: .day, value: -1, to: day) }
                step("chevron.right") { focus = cal.date(byAdding: .day, value: 1, to: day) }
            }
            Text("\(cal.component(.day, from: day))")
                .font(.system(size: 52, weight: .regular, design: .rounded))
                .onTapGesture { focus = nil }
            Spacer(minLength: 0)
            eventList(now, showHeader: false)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Month grid: arrows change month, click a day to see its events, click the month name to go back to today.
    func grid(_ now: Date, compact: Bool) -> some View {
        let cal = Calendar.current
        let shown = cal.date(byAdding: .month, value: monthOffset, to: now)!
        let isThisMonth = monthOffset == 0
        let syms = cal.veryShortStandaloneWeekdaySymbols
        let ordered = Array(syms[(cal.firstWeekday - 1)...] + syms[..<(cal.firstWeekday - 1)])
        let cell: CGFloat = compact ? 18 : 39
        let monthStart = cal.date(from: cal.dateComponents([.year, .month], from: shown))!
        return VStack(alignment: .leading, spacing: compact ? 2 : 6) {
            HStack(spacing: 0) {
                Text(shown.formatted(cal.component(.year, from: shown) == cal.component(.year, from: now)
                                     ? .dateTime.month(.wide) : .dateTime.month(.wide).year()))
                    .font(.system(size: compact ? 12 : 14, weight: .bold)).foregroundStyle(accent).textCase(.uppercase)
                    .onTapGesture { monthOffset = 0; focus = nil }
                Spacer()
                step("chevron.left") { monthOffset -= 1 }
                step("chevron.right") { monthOffset += 1 }
            }
            .frame(width: compact ? cell * 7 + 18 : nil)
            Grid(horizontalSpacing: compact ? 3 : 7, verticalSpacing: compact ? 1 : 4) {
                GridRow { ForEach(Array(ordered.enumerated()), id: \.offset) { Text($0.element).frame(width: cell).foregroundStyle(.secondary) } }
                    .font(.system(size: compact ? 9 : 12, weight: .semibold))
                let days = monthGrid(shown, cal)
                ForEach(0..<(days.count + 6) / 7, id: \.self) { row in
                    GridRow {
                        ForEach(0..<7, id: \.self) { col in
                            let i = row * 7 + col, day = i < days.count ? days[i] : nil
                            let date = day.flatMap { cal.date(byAdding: .day, value: $0 - 1, to: monthStart) }
                            let isToday = isThisMonth && day == cal.component(.day, from: now)
                            let isFocus = date != nil && focus != nil && cal.isDate(date!, inSameDayAs: focus!)
                            let dot: CGFloat = compact ? 16 : 27
                            ZStack {
                                Circle().fill(isToday ? accent : .clear)
                                    .overlay(Circle().strokeBorder(isFocus && !isToday ? accent : .clear, lineWidth: 1.5))
                                    .frame(width: dot, height: dot)
                                Text(day.map(String.init) ?? "")
                                    .font(.system(size: compact ? 10 : 14, weight: .medium, design: .rounded)).monospacedDigit()
                                    .offset(y: -0.5)  // digits sit low in their line box
                            }
                                .frame(width: cell, height: compact ? 16 : 25)
                                .foregroundStyle(isToday ? accentInk : .primary)
                                .contentShape(Rectangle())
                                .onTapGesture { if let date { focus = isFocus ? nil : date } }
                        }
                    }
                }
            }
        }
    }

    /// Events for the clicked day, or upcoming events when nothing is clicked.
    func eventList(_ now: Date, showHeader: Bool = true) -> some View {
        let cal = Calendar.current
        let day = focus.flatMap { cal.isDate($0, inSameDayAs: now) ? nil : $0 }
        // reload runs every 5 min; drop events that ended since, and anything left over from yesterday
        let list = day.map { events.on($0) } ?? events.upcoming.filter { $0.endDate > now && $0.startDate < cal.startOfDay(for: now).addingTimeInterval(86400) }
        return VStack(alignment: .leading, spacing: 7) {
            if showHeader {
                Text(day.map { $0.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()) } ?? "Today")
                    .lineLimit(1).minimumScaleFactor(0.8)
                    .font(.system(size: 11, weight: .bold)).foregroundStyle(.secondary).textCase(.uppercase)
            }
            if events.denied {
                Text("Allow Calendar access to see events.")
            } else if list.isEmpty {
                Text(day == nil ? "Nothing left today!" : "No events")
            }
            // every event, scrollable; the scroller only shows while scrolling
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(list, id: \.self) { e in
                        HStack(spacing: 7) {
                            Capsule().fill(Color(cgColor: e.calendar.cgColor)).frame(width: 3)  // each calendar's own color
                            VStack(alignment: .leading, spacing: 1) {
                                Text(e.title ?? "").font(.system(size: 13, weight: .semibold)).foregroundStyle(.primary).lineLimit(1)
                                Text(day == nil ? when(e) : (e.isAllDay ? "All day" : e.startDate.formatted(date: .omitted, time: .shortened)))
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.automatic)
        }
        .font(.system(size: 11)).foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    func when(_ e: EKEvent) -> String {
        if e.isAllDay { return "All day" }
        let cal = Calendar.current, t = e.startDate.formatted(date: .omitted, time: .shortened)
        if cal.isDateInToday(e.startDate) { return t }
        if cal.isDateInTomorrow(e.startDate) { return "Tomorrow \(t)" }
        return "\(e.startDate.formatted(.dateTime.weekday(.abbreviated))) \(t)"
    }
}

// MARK: - System stats

struct DeskMetric: Identifiable {
    let id: String, fraction: Double, value: String, detail: String, tint: Color
}

struct StatsWidget: View {
    let size: WSize
    @ObservedObject private var s = DeskStats.shared

    var metrics: [DeskMetric] {
        let gb = { (b: Int64) in ByteCountFormatter.string(fromByteCount: b, countStyle: .memory) }
        var m = [
            DeskMetric(id: "CPU", fraction: s.cpu / 100, value: "\(Int(s.cpu.rounded()))%", detail: "\(Int(s.cpu.rounded()))% busy", tint: accent),
            DeskMetric(id: "Memory", fraction: Double(s.mem.used) / Double(s.mem.total),
                   value: "\(Int((Double(s.mem.used) / Double(s.mem.total) * 100).rounded()))%",
                   detail: "\(gb(Int64(s.mem.used))) of \(gb(Int64(s.mem.total)))", tint: accent),
            DeskMetric(id: "Disk", fraction: 1 - Double(s.disk.free) / Double(s.disk.total),
                   value: "\(Int(Double(s.disk.free) / 1e9))G",
                   detail: "\(ByteCountFormatter.string(fromByteCount: s.disk.free, countStyle: .file)) free", tint: accent),
        ]
        if let b = s.battery {
            m.append(DeskMetric(id: "Battery", fraction: Double(b.pct) / 100, value: "\(b.pct)%",
                            detail: b.charging ? "\(b.pct)%, charging" : b.plugged ? "\(b.pct)%, plugged in" : "\(b.pct)%",
                            tint: accent))
        }
        return m
    }

    var body: some View {
        Group {
            switch size {
            case .small:
                Grid(horizontalSpacing: 18, verticalSpacing: 6) {
                    let m = metrics
                    GridRow { ForEach(m.prefix(2)) { Ring(m: $0, d: 44) } }
                    GridRow { ForEach(m.dropFirst(2)) { Ring(m: $0, d: 44) } }
                }
            case .medium:
                HStack(spacing: 16) { ForEach(metrics) { Ring(m: $0, d: 66) } }
            case .large, .extraLarge:
                VStack(alignment: .leading, spacing: size == .large ? 22 : 26) {
                    Text("System").font(.system(size: 14, weight: .bold)).foregroundStyle(.secondary).textCase(.uppercase)
                    ForEach(metrics) { m in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(m.id).font(.system(size: 15, weight: .semibold))
                                Spacer()
                                Text(m.detail).font(.system(size: 13, weight: .medium, design: .rounded)).monospacedDigit().foregroundStyle(.secondary)
                            }
                            Capsule().fill(.primary.opacity(0.12)).frame(height: 8)
                                .overlay(alignment: .leading) {
                                    GeometryReader { g in Capsule().fill(m.tint).frame(width: g.size.width * min(1, max(0, m.fraction))) }
                                }
                        }
                    }
                }
                .frame(maxHeight: .infinity, alignment: .top)
                .padding(6)
            }
        }
        .padding(14)
        .onAppear { s.start() }  // no value animation: it ran ~0.6 s of every 1 s tick at the display's frame rate
    }
}

struct Ring: View {
    let m: DeskMetric, d: CGFloat
    var body: some View {
        VStack(spacing: 7) {
            ZStack {
                Circle().stroke(.primary.opacity(0.12), lineWidth: d * 0.09)
                Circle().trim(from: 0, to: min(1, max(0, m.fraction)))
                    .stroke(m.tint, style: StrokeStyle(lineWidth: d * 0.09, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Text(m.value).font(.system(size: d * 0.2, weight: .semibold, design: .rounded)).monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.5).padding(.horizontal, d * 0.22)
            }
            .frame(width: d, height: d)
            Text(m.id).font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
        }
    }
}
