import AppKit
import EventKit
import IOKit.ps
import SwiftUI
import UniformTypeIdentifiers

/// Notch silhouette: top corners flare outward (concave), bottom corners round inward. Width includes both flares.
struct IslandShape: Shape {
    var top: CGFloat, bottom: CGFloat
    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(top, bottom) }
        set { top = newValue.first; bottom = newValue.second }
    }
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        p.addQuadCurve(to: CGPoint(x: r.minX + top, y: r.minY + top), control: CGPoint(x: r.minX + top, y: r.minY))
        p.addLine(to: CGPoint(x: r.minX + top, y: r.maxY - bottom))
        p.addQuadCurve(to: CGPoint(x: r.minX + top + bottom, y: r.maxY), control: CGPoint(x: r.minX + top, y: r.maxY))
        p.addLine(to: CGPoint(x: r.maxX - top - bottom, y: r.maxY))
        p.addQuadCurve(to: CGPoint(x: r.maxX - top, y: r.maxY - bottom), control: CGPoint(x: r.maxX - top, y: r.maxY))
        p.addLine(to: CGPoint(x: r.maxX - top, y: r.minY + top))
        p.addQuadCurve(to: CGPoint(x: r.maxX, y: r.minY), control: CGPoint(x: r.maxX - top, y: r.minY))
        p.closeSubpath()
        return p
    }
}

struct IslandView: View {
    @ObservedObject var vm: IslandVM
    @ObservedObject var state = IslandState.shared
    @ObservedObject var console = TerminalConsole.shared
    @AppStorage("accent") private var accentHex = accentPresets[0].hex  // redraw when the accent changes

    /// Same construction and animations as boringNotch's ContentView: the content's own size drives the shape
    /// (no forced width), padded, on black, clipped to the notch shape, one spring on the whole layout keyed on open.
    var body: some View {
        let r = vm.radii
        VStack(spacing: 0) {
            layout
                .padding(.horizontal, vm.open ? IslandMetrics.openRadii.top : IslandMetrics.closedRadii.bottom)
                .padding([.horizontal, .bottom], vm.open ? IslandMetrics.inset : 0)
                .background(.black)
                .clipShape(IslandShape(top: r.top, bottom: r.bottom))
                .overlay(alignment: .top) { Rectangle().fill(.black).frame(height: 1).padding(.horizontal, r.top) }
                .shadow(color: vm.open || vm.hovering ? .black.opacity(0.7) : .clear, radius: 6)
                .frame(height: vm.open ? vm.size.height : nil)
                .animation(vm.open ? .spring(response: 0.42, dampingFraction: 0.8, blendDuration: 0)
                                   : .spring(response: 0.45, dampingFraction: 1.0, blendDuration: 0), value: vm.open)
                .contentShape(Rectangle())
                .onTapGesture {
                    if !vm.open, let b = state.banner { b.action?(); state.dismissBanner() }
                    else if !vm.open { Island.shared.open(vm) }
                }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .compositingGroup()
        .preferredColorScheme(.dark)
        .onExitCommand { if !console.busy { console.close(); Island.shared.finishInput() } }
    }

    var layout: some View {
        VStack(alignment: .leading) {
            VStack(alignment: .leading) {
                if !vm.open, let b = state.banner {
                    bannerView(b)
                } else if !vm.open, state.activity != nil {
                    liveActivity
                } else if vm.open {
                    OpenIsland(vm: vm).header.frame(height: max(24, vm.closed.height))
                } else {
                    Rectangle().fill(.clear).frame(width: vm.closed.width - 20, height: vm.closed.height)
                }
            }
            .zIndex(2)
            if vm.open {
                OpenIsland(vm: vm).row
                    .transition(.scale(scale: 0.8, anchor: .top).combined(with: .opacity).animation(.smooth(duration: 0.35)))
                    .zIndex(1)
                    .allowsHitTesting(vm.open)
            }
        }
        .frame(width: vm.open ? vm.size.width - 2 * (IslandMetrics.openRadii.top + IslandMetrics.inset) : nil, alignment: .leading)
    }

    /// NotchNotification's layout on our shape: [icon] [notch] [dot] over the message.
    func bannerView(_ b: IslandBanner) -> some View {
        let h = vm.closed.height, sz = islandBannerSize(closed: vm.closed, subtitle: b.subtitle != nil)
        return VStack(spacing: 0) {
            HStack(spacing: 0) {
                Group {
                    if let img = b.image { Image(nsImage: img).resizable().frame(width: h - 12, height: h - 12) }
                    else { Image(systemName: b.icon).font(.system(size: (h - 12) * 0.75, weight: .bold, design: .rounded)).foregroundStyle(b.tint) }
                }
                .frame(width: h, height: h)
                Spacer(minLength: vm.closed.width)
                Circle().fill(b.tint).frame(width: 7, height: 7).frame(width: h, height: h)
            }
            .frame(height: h)
            VStack(spacing: 1) {
                Text(b.title).font(.system(size: 13, weight: .semibold, design: .rounded)).foregroundStyle(.white).lineLimit(1)
                if let s = b.subtitle { Text(s).font(.system(size: 11, design: .rounded)).foregroundStyle(.white.opacity(0.6)).lineLimit(1) }
            }
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .transition(.scale.combined(with: .opacity).combined(with: .offset(y: -sz.height / 2)))
        }
        .frame(width: sz.width - 2 * IslandMetrics.closedRadii.bottom, height: sz.height)
        .id(b.id)
    }

    @ViewBuilder var liveActivity: some View {
        let h = vm.closed.height, item = max(14, h - 12)
        if let a = state.activity {
            HStack(spacing: 0) {
                Group {
                    switch a {
                    case .music: ClosedArt(side: item)
                    case .claude: StepSpin(size: item * 0.75)
                    case .agentsWaiting: Image(systemName: "exclamationmark.bubble").font(.system(size: item * 0.7)).foregroundStyle(.orange).accessibilityLabel("An agent needs you")
                    case .agentsRunning: Image(systemName: "terminal").font(.system(size: item * 0.7)).foregroundStyle(.gray).accessibilityLabel("An agent is running in a terminal")
                    case .awake: Image(systemName: Awake.icon + ".fill").font(.system(size: item * 0.7)).foregroundStyle(awakeTint)
                    case .dictation(let rec): Image(systemName: rec ? "mic.fill" : "waveform").font(.system(size: item * 0.6, weight: .semibold)).foregroundStyle(rec ? .red : .gray)
                    }
                }
                .frame(width: item, height: h)
                Rectangle().fill(.black).frame(maxWidth: .infinity)
                Group {
                    switch a {
                    case .music: MusicBars(playing: NowPlaying.shared.track?.playing == true).frame(width: 16, height: 12)
                    case .claude(let n): Text("\(n)").font(.system(size: item * 0.7, weight: .bold, design: .rounded)).foregroundStyle(.orange)
                    case .agentsWaiting(let n): Text("\(n)").font(.system(size: item * 0.7, weight: .bold, design: .rounded)).foregroundStyle(.orange)
                    case .agentsRunning(let n): Text("\(n)").font(.system(size: item * 0.7, weight: .bold, design: .rounded)).foregroundStyle(.gray)
                    case .awake: Text("on").font(.system(size: item * 0.55, weight: .semibold)).foregroundStyle(awakeTint)
                    case .dictation(let rec):
                        if rec { MicMeter() } else { ProgressView().controlSize(.mini).tint(.gray) }
                    }
                }
                .frame(width: item, height: h)
            }
            .frame(width: islandLiveWidth(closedWidth: vm.closed.width, height: h) - 2 * IslandMetrics.closedRadii.bottom, height: h)
        }
    }
}

struct ClosedArt: View {
    let side: CGFloat
    @ObservedObject var np = NowPlaying.shared
    var body: some View {
        Group {
            if let a = np.art { Image(nsImage: a).resizable().scaledToFill() }
            else { Image(systemName: "music.note").foregroundStyle(accent) }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }
}

// Live-activity motion is a Core Animation keyframe loop on one small layer: the render server plays it, so SwiftUI
// never re-evaluates or re-lays out the full-width island for it. (A TimelineView here re-rendered the whole island
// 2–3×/s; a repeating SwiftUI symbol effect did it every frame, ~25% CPU.)

/// Claude working: the sparkle turns in 45° steps, twice a second.
struct StepSpin: View {
    let size: CGFloat
    var body: some View {
        SymbolLoop(frames: [symbolImage("sparkle", size: size, color: .orange)], rotationSteps: 8, step: 0.5)
            .frame(width: size * 1.2, height: size * 1.2)
    }
}

/// Playing indicator: the `waveform` symbol's levels step through a cycle ~3×/s; static (and grey) while paused.
struct MusicBars: View {
    let playing: Bool
    var body: some View {
        if playing {
            SymbolLoop(frames: [0.25, 0.6, 1.0, 0.6].map { symbolImage("waveform", size: 12, color: accentNS, value: $0) }, step: 0.33)
        } else {
            Image(systemName: "waveform").font(.system(size: 12, weight: .semibold)).foregroundStyle(.gray)
        }
    }
}

func symbolImage(_ name: String, size: CGFloat, color: NSColor, value: Double? = nil) -> NSImage? {
    let cfg = NSImage.SymbolConfiguration(pointSize: size, weight: .semibold).applying(.init(paletteColors: [color]))
    let img = value.map { NSImage(systemSymbolName: name, variableValue: $0, accessibilityDescription: nil) }
        ?? NSImage(systemSymbolName: name, accessibilityDescription: nil)
    return img?.withSymbolConfiguration(cfg)
}

/// Steps through `frames` (or turns one frame in 360°/rotationSteps steps), one step per `step` seconds, forever.
struct SymbolLoop: NSViewRepresentable {
    let frames: [NSImage?]
    var rotationSteps = 0
    let step: Double

    final class LoopView: NSView {
        var loop: SymbolLoop?
        let sym = CALayer()
        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            sym.contentsGravity = .center
            layer?.addSublayer(sym)
        }
        required init?(coder: NSCoder) { nil }
        override func layout() { super.layout(); CATransaction.setDisableActions(true); sym.frame = bounds }
        // a layer's animations are dropped when its window changes; re-add whenever it lands in one
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); start() }
        func start() {
            guard let loop, let w = window else { return }
            let scale = w.backingScaleFactor
            let imgs = loop.frames.compactMap { i -> CGImage? in
                guard let i else { return nil }
                var r = NSRect(origin: .zero, size: i.size)
                return i.cgImage(forProposedRect: &r, context: nil, hints: [.ctm: AffineTransform(scale: scale)])
            }
            sym.contentsScale = scale
            sym.contents = imgs.first
            sym.removeAllAnimations()
            let a: CAKeyframeAnimation
            if loop.rotationSteps > 0 {
                a = CAKeyframeAnimation(keyPath: "transform.rotation.z")
                a.values = (0..<loop.rotationSteps).map { -Double($0) * 2 * .pi / Double(loop.rotationSteps) }  // negative: clockwise
            } else if imgs.count > 1 {
                a = CAKeyframeAnimation(keyPath: "contents")
                a.values = imgs
            } else { return }
            a.calculationMode = .discrete
            a.duration = loop.step * Double(a.values!.count)
            a.repeatCount = .infinity
            a.isRemovedOnCompletion = false
            sym.add(a, forKey: "loop")
        }
    }

    func makeNSView(context: Context) -> LoopView { let v = LoopView(); v.loop = self; return v }
    func updateNSView(_ v: LoopView, context: Context) { v.loop = self }  // frames are fixed per instance; no restart
}

// MARK: - Open

struct OpenIsland: View {
    @ObservedObject var vm: IslandVM
    var body: some View { VStack(alignment: .leading) { header; row } }

    var row: some View {
        let need = vm.modules.map(\.width).reduce(0, +) + CGFloat(max(0, vm.modules.count - 1)) * IslandMetrics.spacing
        let have = vm.size.width - 2 * (IslandMetrics.openRadii.top + IslandMetrics.inset)
        let hs = HStack(alignment: .top, spacing: IslandMetrics.spacing) {
            ForEach(vm.modules) { m in module(m).frame(width: m.width, alignment: .topLeading) }
        }
        .foregroundStyle(.white)
        return Group {
            if vm.filesMode, Feature.fileTools.on {
                FileToolsView(inset: 0).frame(width: have).fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { vm.filesHeight = $0 }
            }
            else if need > have + 0.5 { ScrollView(.horizontal, showsIndicators: false) { hs }.frame(width: have) }
            else { hs.frame(width: have) }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    var header: some View {
        HStack(spacing: 8) {
            TimelineView(.everyMinute) { ctx in
                Text(ctx.date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()))
                    .font(.system(size: 12, weight: .semibold, design: .rounded)).foregroundStyle(.gray)
            }
            Spacer()
            Rectangle().fill(.black).frame(width: vm.hasNotch ? vm.closed.width : 0)
            Spacer()
            if Feature.fileTools.on {
                Button(vm.filesMode ? "Home" : "Files") {
                    if vm.filesMode { vm.filesMode = false } else { vm.filesMode = true; Island.shared.focusForInput() }
                }.font(.caption).help(vm.filesMode ? "Back to the island" : "Convert images and PDFs")
            }
            headerButton("power") { quitApp() }.help("Quit Mac Utils")
            headerButton("gearshape") { Prefs.d.set(SettingsPage.island.rawValue, forKey: "settingsPage"); vm.openSettings() }
                .help("Island settings")
        }
    }

    func headerButton(_ sym: String, _ act: @escaping () -> Void) -> some View {
        Button(action: act) {
            Image(systemName: sym).font(.system(size: 12, weight: .semibold)).foregroundStyle(.gray)
                .frame(width: 26, height: 22).background(Capsule().fill(Color.white.opacity(0.08)))
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder func module(_ m: IslandModule) -> some View {
        switch m {
        case .nowPlaying: IslandMusic(small: m.small)
        case .calendar: IslandCalendar(small: m.small)
        case .claude: if m.workspace { IslandAgents() } else { IslandClaude(small: m.small) }
        case .keepAwake: IslandAwake(small: m.small)
        case .weather: IslandWeather(small: m.small)
        case .mixer: IslandVolume(small: m.small)
        case .battery: IslandBattery(small: m.small)
        case .shelf: IslandShelf(small: m.small)
        }
    }
}

/// Small grey caption used as each module's title.
func islandCaption(_ s: String) -> some View {
    Text(s).font(.system(size: 10, weight: .bold)).foregroundStyle(.gray).textCase(.uppercase)
}

// MARK: Now Playing

struct IslandMusic: View {
    var small = false
    @ObservedObject var np = NowPlaying.shared

    var body: some View {
        if let t = np.track, t.playing { small ? AnyView(compact(t)) : AnyView(playing(t)) } else { idle }
    }

    /// Small: art, titles and controls, no progress bar.
    func compact(_ t: Track) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Group {
                    if let a = np.art { Image(nsImage: a).resizable().scaledToFill() }
                    else { Color.white.opacity(0.08).overlay(Image(systemName: "music.note").foregroundStyle(accent)) }
                }
                .frame(width: 56, height: 56).clipShape(RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 1) {
                    Text(t.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    Text(t.artist).font(.system(size: 12)).foregroundStyle(.gray).lineLimit(1)
                }
            }
            HStack(spacing: 14) {
                ctl("backward.fill", 14) { np.command("previous track") }
                ctl("pause.fill", 20) { np.command("playpause") }
                ctl("forward.fill", 14) { np.command("next track") }
            }
            .frame(maxWidth: .infinity)
        }
    }

    /// Stopped or paused: the same big play button as the desktop widget.
    var idle: some View {
        VStack(spacing: 6) {
            Button { np.command("play") } label: {
                Image(systemName: "play.circle.fill").font(.system(size: small ? 44 : 56)).foregroundStyle(accent)
            }
            .buttonStyle(.plain)
            Text("Not Playing").font(.system(size: 13, weight: .semibold)).foregroundStyle(.gray)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    func playing(_ t: Track) -> some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                if let a = np.art {
                    Image(nsImage: a).resizable().scaledToFill().frame(width: 90, height: 90)
                        .scaleEffect(x: 1.3, y: 1.4).rotationEffect(.degrees(92)).blur(radius: 40).opacity(0.5)
                }
                Group {
                    if let a = np.art { Image(nsImage: a).resizable().scaledToFill() }
                    else { Color.white.opacity(0.08).overlay(Image(systemName: "music.note").font(.system(size: 30)).foregroundStyle(accent)) }
                }
                .frame(width: 90, height: 90).clipShape(RoundedRectangle(cornerRadius: 13))
            }
            .frame(width: 100, height: 100)
            VStack(alignment: .leading, spacing: 0) {
                Text(t.title).font(.headline).lineLimit(1)
                Text(t.artist).font(.headline).foregroundStyle(.gray).lineLimit(1)
                Spacer(minLength: 6)
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    let pos = min(t.duration, t.position + (t.playing ? ctx.date.timeIntervalSince(np.fetchedAt) : 0))
                    VStack(spacing: 3) {
                        GeometryReader { g in
                            ZStack(alignment: .leading) {
                                Capsule().fill(.gray.opacity(0.3))
                                Capsule().fill(.white).frame(width: g.size.width * (t.duration > 0 ? pos / t.duration : 0))
                            }
                        }
                        .frame(height: 5)
                        HStack {
                            Text(mmss(pos)); Spacer(); Text(mmss(t.duration))
                        }
                        .font(.caption.weight(.medium)).foregroundStyle(.gray).monospacedDigit()
                    }
                }
                HStack(spacing: 18) {
                    ctl("backward.fill", 16) { np.command("previous track") }
                    ctl(t.playing ? "pause.fill" : "play.fill", 24) { np.command("playpause") }
                    ctl("forward.fill", 16) { np.command("next track") }
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 4)
            }
            .padding(.top, 6)
        }
    }

    func ctl(_ sym: String, _ size: CGFloat, _ act: @escaping () -> Void) -> some View {
        Button(action: act) { Image(systemName: sym).font(.system(size: size)).frame(width: 32, height: 28).contentShape(Rectangle()) }
            .buttonStyle(.plain)
    }
    func mmss(_ s: Double) -> String { let v = Int(max(0, s)); return String(format: "%d:%02d", v / 60, v % 60) }
}

// MARK: Calendar (month/year header, day strip, events)

struct IslandCalendar: View {
    var small = false
    @ObservedObject var events = Events.shared
    @State private var selected = Calendar.current.startOfDay(for: Date())
    let cal = Calendar.current

    var body: some View {
        let days = (-7...14).compactMap { cal.date(byAdding: .day, value: $0, to: cal.startOfDay(for: Date())) }
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(selected.formatted(.dateTime.month(small ? .abbreviated : .wide))).font(.system(size: small ? 13 : 15, weight: .semibold))
                Text(selected.formatted(.dateTime.year())).font(.system(size: small ? 13 : 15, weight: .light)).foregroundStyle(.white.opacity(0.65))
            }
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 0) {
                        ForEach(days, id: \.self) { d in dayCell(d).id(d).onTapGesture { selected = d } }
                    }
                }
                .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.1),
                                             .init(color: .black, location: 0.9), .init(color: .clear, location: 1)],
                                     startPoint: .leading, endPoint: .trailing))
                .onAppear { proxy.scrollTo(selected, anchor: .center) }
            }
            .frame(height: 46)
            eventList
        }
        .onAppear { events.start() }
    }

    func dayCell(_ d: Date) -> some View {
        let today = cal.isDateInToday(d), sel = cal.isDate(d, inSameDayAs: selected)
        return VStack(spacing: 6) {
            Text(d.formatted(.dateTime.weekday(.abbreviated))).font(.caption).foregroundStyle(.gray)
            Text("\(cal.component(.day, from: d))").font(.system(size: 13, weight: .medium))
                .foregroundStyle(sel ? .white : today ? .white.opacity(0.9) : .white.opacity(0.65))
                .frame(width: 22, height: 22)
                .background(Circle().fill(today ? accent : .clear))
        }
        .padding(4)
        .frame(width: 36)
        .background(RoundedRectangle(cornerRadius: 8).fill(sel ? Color.white.opacity(0.12) : .clear))
        .contentShape(Rectangle())
    }

    @ViewBuilder var eventList: some View {
        let list = events.on(selected)
        if events.denied {
            Text("Allow Calendar access in System Settings").font(.caption).foregroundStyle(.gray)
        } else if list.isEmpty {
            HStack(spacing: 6) {
                Image(systemName: "calendar.badge.checkmark").foregroundStyle(.gray)
                Text("Enjoy your free time!").font(.caption).foregroundStyle(.gray)
            }
            .frame(maxWidth: .infinity, alignment: .center).padding(.top, 4)
        } else {
            // visible scroller + fade at the bottom so it's obvious when there's more
            ScrollView(showsIndicators: true) {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(list, id: \.eventIdentifier) { e in
                        HStack(spacing: 6) {
                            RoundedRectangle(cornerRadius: 1.5).fill(Color(cgColor: e.calendar.cgColor)).frame(width: 3)
                            VStack(alignment: .leading, spacing: 0) {
                                Text(e.title ?? "").font(.system(size: 12, weight: .medium)).lineLimit(1)
                                Text(e.isAllDay ? "All day" : "\(e.startDate.formatted(date: .omitted, time: .shortened)) – \(e.endDate.formatted(date: .omitted, time: .shortened))")
                                    .font(.caption).foregroundStyle(.gray)
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.trailing, 8)
            }
            .scrollIndicators(.visible)
            .mask(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: list.count > 2 ? 0.75 : 1),
                                         .init(color: .black.opacity(list.count > 2 ? 0.25 : 1), location: 1)], startPoint: .top, endPoint: .bottom))
        }
    }
}

// MARK: Claude

struct IslandClaude: View {
    var small = false
    @ObservedObject var c = ClaudeStore.shared
    var body: some View {
        let five = c.usage.first { $0.source == "Claude" }?.limits.first { $0.label == "5-hour" }
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                islandCaption("Claude")
                Spacer()
                if let five { Text("5h \(Int(five.pct))%").font(.system(size: 11, weight: .semibold, design: .rounded)).foregroundStyle(.gray) }
            }
            if let five {
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(.white.opacity(0.12))
                        Capsule().fill(accent).frame(width: g.size.width * min(1, five.pct / 100))
                    }
                }
                .frame(height: 4)
            }
            if c.sessions.isEmpty { Text("No sessions").font(.caption).foregroundStyle(.gray).padding(.top, 4) }
            if small {
                let busy = c.sessions.filter { $0.status == "busy" }.count, wait = c.sessions.filter { $0.status == "waiting" }.count
                if busy > 0 { Label("\(busy) working", systemImage: "circle.fill").font(.system(size: 11)).foregroundStyle(.blue) }
                if wait > 0 { Label("\(wait) need you", systemImage: "circle.fill").font(.system(size: 11)).foregroundStyle(.red) }
                if busy + wait == 0 && !c.sessions.isEmpty { Text("\(c.sessions.count) idle").font(.system(size: 11)).foregroundStyle(.gray) }
            } else {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(c.sessions, id: \.id) { s in
                        Button { AgentHub.shared.focus(s) } label: {
                            HStack(spacing: 6) {
                                Circle().fill(s.status == "busy" ? Color.blue : s.status == "waiting" ? .red : .orange).frame(width: 7, height: 7)
                                Text(s.name).font(.system(size: 12)).lineLimit(1)
                                Spacer()
                                Text(s.status == "busy" ? "working" : s.status == "waiting" ? "needs you" : "idle")
                                    .font(.system(size: 10)).foregroundStyle(.gray)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            }
        }
    }
}

// MARK: Keep Awake

struct IslandAwake: View {
    var small = false
    @ObservedObject var a = KeepAwake.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                islandCaption("Keep Awake")
                Spacer()
                Toggle("", isOn: Binding(get: { a.active }, set: { $0 ? a.start("∞", until: nil) : a.stop() }))
                    .toggleStyle(.switch).labelsHidden().controlSize(.mini).tint(awakeTint)
            }
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                Text(a.status(now: ctx.date)).font(.system(size: 11)).foregroundStyle(.gray).lineLimit(2)
            }
            if !small {
            HStack(spacing: 6) {
                ForEach(["1h", "2h", "∞"], id: \.self) { c in
                    chip(c, on: a.chip == c) { a.toggle(c, for: Awake.chips.first { $0.label == c }?.secs) }
                }
            }
            chip("Sync to Agent Sessions", on: a.chip == Awake.claudeChip) {
                a.chip == Awake.claudeChip ? a.stop() : a.startClaude()
            }
            }
        }
    }
    func chip(_ l: String, on: Bool, _ act: @escaping () -> Void) -> some View {
        Button(action: act) {
            Text(l).font(.system(size: 11, weight: .semibold)).lineLimit(1).frame(maxWidth: .infinity, minHeight: 22)
                .background(Capsule().fill(on ? awakeTint : Color.white.opacity(0.1))).contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

// MARK: Weather

struct IslandWeather: View {
    var small = false
    @ObservedObject var w = Weather.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            islandCaption(w.place.isEmpty ? "Weather" : w.place)
            if let d = w.data {
                let look = weatherLook(d.code, day: d.isDay)
                HStack(spacing: 6) {
                    Image(systemName: look.symbol).symbolRenderingMode(.multicolor).font(.system(size: 26))
                    Text("\(Int(d.temp.rounded()))°").font(.system(size: 30, weight: .light, design: .rounded))
                }
                if !small { Text(look.text).font(.system(size: 11)).foregroundStyle(.gray) }
                if let t = d.days.first, !small { Text("H \(Int(t.hi.rounded()))°  L \(Int(t.lo.rounded()))°").font(.system(size: 11)).foregroundStyle(.gray) }
            } else {
                Text(w.status).font(.system(size: 11)).foregroundStyle(.gray)
            }
        }
        .onAppear { w.start() }
    }
}

// MARK: Volume

struct IslandVolume: View {
    var small = false
    @ObservedObject var m = Mixer.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                islandCaption("Volume")
                Spacer()
                Button { m.togglePanel() } label: { Image(systemName: "slider.vertical.3").foregroundStyle(.gray) }.buttonStyle(.plain).help("Volume mixer")
            }
            Menu {
                ForEach(m.outputs) { d in Button(d.name + (d.id == m.output ? " ✓" : "")) { m.setOutput(d.id) } }
            } label: {
                Label(m.outputs.first { $0.id == m.output }?.name ?? "Output", systemImage: "hifispeaker").font(.system(size: 12, weight: .semibold))
            }
            .menuStyle(.borderlessButton)
            HStack(spacing: 6) {
                Image(systemName: m.outVolume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill").font(.system(size: 11)).foregroundStyle(.gray)
                MixSlider(value: Binding(get: { m.outVolume }, set: { m.setOutVolume($0) }))
                Text("\(Int((m.outVolume * 100).rounded()))").font(.system(size: 11)).monospacedDigit().foregroundStyle(.gray).frame(width: 24)
            }
            if !small {
                let n = m.apps.filter(\.active).count
                Text(n == 1 ? "1 app playing" : "\(n) apps playing").font(.system(size: 11)).foregroundStyle(.gray)
            }
        }
        .onAppear { m.watch(true) }
        .onDisappear { m.watch(false) }
    }
}

// MARK: Battery

/// (percent, charging, hasBattery) from IOKit power sources.
func batteryInfo() -> (pct: Int, charging: Bool, present: Bool) {
    guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
          let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return (0, false, false) }
    for ps in list {
        guard let d = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any],
              d[kIOPSTypeKey] as? String == kIOPSInternalBatteryType else { continue }
        let cur = d[kIOPSCurrentCapacityKey] as? Int ?? 0, max = d[kIOPSMaxCapacityKey] as? Int ?? 100
        return (cur * 100 / Swift.max(1, max), d[kIOPSIsChargingKey] as? Bool ?? false, true)
    }
    return (0, false, false)
}

struct IslandBattery: View {
    var small = false
    @State private var b = batteryInfo()
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            islandCaption("Battery")
            if b.present {
                HStack(spacing: 6) {
                    Image(systemName: b.charging ? "battery.100percent.bolt" : b.pct > 60 ? "battery.75percent" : b.pct > 25 ? "battery.50percent" : "battery.25percent")
                        .font(.system(size: 18)).foregroundStyle(b.pct <= 20 && !b.charging ? .red : accent)
                    Text("\(b.pct)%").font(.system(size: 20, weight: .light, design: .rounded)).monospacedDigit()
                }
                if !small { Text(b.charging ? "Charging" : "On battery").font(.system(size: 11)).foregroundStyle(.gray) }
            } else {
                Text("No battery").font(.system(size: 11)).foregroundStyle(.gray)
            }
        }
        .onReceive(Timer.publish(every: 30, on: .main, in: .common).autoconnect()) { _ in b = batteryInfo() }
    }
}

// MARK: Shelf (drop files to keep them handy, drag them back out)

struct IslandShelf: View {
    var small = false
    @ObservedObject var s = IslandState.shared
    @State private var targeted = false
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                islandCaption("Shelf")
                Spacer()
                if !s.shelf.isEmpty { Button("Clear") { s.shelf = [] }.buttonStyle(.plain).font(.system(size: 10)).foregroundStyle(.gray) }
            }
            ZStack {
                RoundedRectangle(cornerRadius: 12).strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [5]))
                    .foregroundStyle(targeted ? accent : .white.opacity(0.2))
                if s.shelf.isEmpty {
                    VStack(spacing: 4) {
                        Image(systemName: "tray.and.arrow.down").font(.system(size: 20)).foregroundStyle(.gray)
                        Text("Drop files here").font(.system(size: 11)).foregroundStyle(.gray)
                    }
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(s.shelf, id: \.self) { u in
                                VStack(spacing: 2) {
                                    Image(nsImage: NSWorkspace.shared.icon(forFile: u.path)).resizable().frame(width: 40, height: 40)
                                    Text(u.lastPathComponent).font(.system(size: 9)).lineLimit(1).frame(width: 56)
                                }
                                .onDrag { NSItemProvider(contentsOf: u) ?? NSItemProvider() }
                                .onTapGesture(count: 2) { NSWorkspace.shared.open(u) }
                                .contextMenu {
                                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([u]) }
                                    Button("Remove") { s.shelf.removeAll { $0 == u } }
                                }
                            }
                        }
                        .padding(8)
                    }
                }
            }
            .onDrop(of: [.fileURL], isTargeted: $targeted) { providers in
                for p in providers {
                    _ = p.loadObject(ofClass: URL.self) { u, _ in
                        guard let u else { return }
                        DispatchQueue.main.async { if !s.shelf.contains(u) { s.shelf.append(u) } }
                    }
                }
                return true
            }
        }
    }
}

// MARK: - Settings page

struct IslandPage: View {
    @AppStorage("island.enabled") private var enabled = true
    @AppStorage("island.allScreens") private var allScreens = true
    @AppStorage("island.hoverOpen") private var hoverOpen = true
    @AppStorage("island.hoverDelay") private var hoverDelay = 0.1
    @AppStorage("island.live.music") private var liveMusic = true
    @AppStorage("island.live.claude") private var liveClaude = true
    @AppStorage("island.live.awake") private var liveAwake = false
    @AppStorage("island.size.claude") private var agentsSize = "full"
    @AppStorage("island.height") private var height = Double(IslandMetrics.openHeight)
    @AppStorage("island.agentHeight") private var agentHeight = 560.0
    @AppStorage("island.modules") private var raw = IslandModule.defaults.map(\.rawValue).joined(separator: ",")

    var modules: [IslandModule] { raw.split(separator: ",").compactMap { IslandModule(rawValue: String($0)) } }
    func set(_ m: [IslandModule]) { raw = m.map(\.rawValue).joined(separator: ",") }
    var workspace: Bool { modules.contains(.claude) && agentsSize == "workspace" }

    var body: some View {
        Form {
            Section {
                Toggle("Show the island", isOn: $enabled)
                Picker("Screens", selection: $allScreens) {
                    Text("Every screen").tag(true)
                    Text("The notch screen only").tag(false)
                }
                Toggle("Open on hover", isOn: $hoverOpen)
                if hoverOpen {
                    Picker("Hover delay", selection: $hoverDelay) {
                        ForEach([0.0, 0.1, 0.2, 0.3, 0.5], id: \.self) { Text($0 == 0 ? "None" : "\(Int($0 * 1000)) ms").tag($0) }
                    }
                }
            } footer: { Text(hoverOpen ? "Move the pointer onto the notch to open it." : "Click the notch to open it.") }
            Section {
                heightSlider("Height", value: $height, in: IslandMetrics.heightRange)
                if workspace { heightSlider("Workspace height", value: $agentHeight, in: IslandMetrics.agentHeightRange) }
            } header: { Text("Size") } footer: {
                if workspace { Text("Used while Agents is set to Workspace.") }
            }
            Section {
                List {
                    ForEach(modules) { m in
                        HStack {
                            Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary)
                            Label(m.title, systemImage: m.icon)
                            Spacer()
                            if m == .claude {
                                Picker("", selection: $agentsSize) {
                                    Text("Small").tag("small"); Text("Full").tag("full"); Text("Workspace").tag("workspace")
                                }
                                .pickerStyle(.segmented).labelsHidden().fixedSize()
                            } else {
                                Picker("", selection: Binding(get: { m.small }, set: { m.small = $0; raw = raw })) {
                                    Text("Small").tag(true); Text("Full").tag(false)
                                }
                                .pickerStyle(.segmented).labelsHidden().frame(width: 110)
                            }
                            Button { set(modules.filter { $0 != m }) } label: { Image(systemName: "minus.circle.fill").foregroundStyle(.red) }
                                .buttonStyle(.plain).help("Remove")
                        }
                    }
                    .onMove { from, to in var l = modules; l.move(fromOffsets: from, toOffset: to); set(l) }
                }
                .frame(minHeight: CGFloat(max(1, modules.count)) * 30)
                let missing = IslandModule.allCases.filter { !modules.contains($0) }
                if !missing.isEmpty {
                    Menu("Add Module") {
                        ForEach(missing) { m in Button { set(modules + [m]) } label: { Label(m.title, systemImage: m.icon) } }
                    }
                    .fixedSize()
                }
            } header: { Text("Modules") } footer: {
                Text("Drag to reorder. Each module can be Small or Full. Agents can also be Workspace: sessions and a built-in terminal, ahead of music.")
            }
            Section {
                Toggle("Music (album art and bars)", isOn: $liveMusic)
                Toggle("Agent indicator and count", isOn: $liveClaude)
                Toggle("Keep Awake on", isOn: $liveAwake)
            } header: { Text("Closed island shows") } footer: { Text(workspace ? "Shown around the closed notch. Agents come first; music hides when playback pauses." : "Shown around the closed notch. Music hides 3 s after it stops.") }
        }
        .formStyle(.grouped)
        .navigationTitle("Island")
    }

    func heightSlider(_ title: String, value: Binding<Double>, in range: ClosedRange<Double>) -> some View {
        LabeledContent(title) {
            Slider(value: value, in: range, step: 10)
            Text("\(Int(value.wrappedValue)) pt").monospacedDigit().foregroundStyle(.secondary).frame(width: 50, alignment: .trailing)
        }
    }
}
