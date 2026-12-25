import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct NotchShape: Shape {
    var topRadius: CGFloat
    var bottomRadius: CGFloat
    /// Horizontal inset per side of the top band (menu-bar height). Keeps the
    /// expanded panel as narrow as the hardware notch while it sits in the menu bar,
    /// so menu items never collide with it; the body flares out below.
    var neck: CGFloat = 0
    var neckHeight: CGFloat = 0
    /// Moves the neck sideways, where the island makes way for menus.
    var neckOffset: CGFloat = 0

    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<CGFloat, CGFloat>> {
        get { .init(.init(topRadius, bottomRadius), .init(neck, neckOffset)) }
        set {
            topRadius = newValue.first.first; bottomRadius = newValue.first.second
            neck = newValue.second.first; neckOffset = newValue.second.second
        }
    }

    func path(in r: CGRect) -> Path {
        let t = topRadius, b = bottomRadius
        // Left and right inset; `n` is reassigned before the right side is drawn.
        var n = max(0, neck + neckOffset)
        let s = min(12, max(0, neck - abs(neckOffset)) / 2), nh = neckHeight
        var p = Path()
        // left side, top → bottom
        p.move(to: CGPoint(x: r.minX + n, y: r.minY))
        p.addQuadCurve(to: CGPoint(x: r.minX + n + t, y: r.minY + t), control: CGPoint(x: r.minX + n + t, y: r.minY))
        if n > 0.5 {
            p.addLine(to: CGPoint(x: r.minX + n + t, y: nh - s))
            p.addQuadCurve(to: CGPoint(x: r.minX + n + t - s, y: nh), control: CGPoint(x: r.minX + n + t, y: nh))
            p.addLine(to: CGPoint(x: r.minX + t + s, y: nh))
            p.addQuadCurve(to: CGPoint(x: r.minX + t, y: nh + s), control: CGPoint(x: r.minX + t, y: nh))
        }
        p.addLine(to: CGPoint(x: r.minX + t, y: r.maxY - b))
        p.addQuadCurve(to: CGPoint(x: r.minX + t + b, y: r.maxY), control: CGPoint(x: r.minX + t, y: r.maxY))
        p.addLine(to: CGPoint(x: r.maxX - t - b, y: r.maxY))
        p.addQuadCurve(to: CGPoint(x: r.maxX - t, y: r.maxY - b), control: CGPoint(x: r.maxX - t, y: r.maxY))
        // right side, bottom → top
        n = max(0, neck - neckOffset)
        if n > 0.5 {
            p.addLine(to: CGPoint(x: r.maxX - t, y: nh + s))
            p.addQuadCurve(to: CGPoint(x: r.maxX - t - s, y: nh), control: CGPoint(x: r.maxX - t, y: nh))
            p.addLine(to: CGPoint(x: r.maxX - n - t + s, y: nh))
            p.addQuadCurve(to: CGPoint(x: r.maxX - n - t, y: nh - s), control: CGPoint(x: r.maxX - n - t, y: nh))
        }
        p.addLine(to: CGPoint(x: r.maxX - n - t, y: r.minY + t))
        p.addQuadCurve(to: CGPoint(x: r.maxX - n, y: r.minY), control: CGPoint(x: r.maxX - n - t, y: r.minY))
        p.closeSubpath()
        return p
    }
}

struct NotchRootView: View {
    @ObservedObject var state: AppState

    var body: some View {
        let size = state.currentSize
        let r = state.radii
        let mode = state.mode
        let neck = mode == .expanded ? max(0, (size.width - state.neck.width) / 2) : 0
        let shape = NotchShape(topRadius: r.top, bottomRadius: r.bottom,
                               neck: neck, neckHeight: state.notchSize.height,
                               neckOffset: mode == .expanded ? state.neck.offset : 0)

        VStack(spacing: AppState.dockGap) {
            ZStack(alignment: .top) {
                Color.black
                if mode == .expanded && state.page == .weather {
                    WeatherBackground(weather: state.weather).transition(.opacity)
                } else if mode == .expanded && state.media.isPlaying && state.isOn(.media) {
                    // Soft glow in the cover's colour while music plays.
                    LinearGradient(colors: [state.media.accent.opacity(0), state.media.accent.opacity(0.22)],
                                   startPoint: .center, endPoint: .bottom)
                        .transition(.opacity)
                        .animation(.easeOut(duration: 0.6), value: state.media.accent)
                }
                content(mode)
                    .padding(.horizontal, r.top)
            }
            .frame(width: size.width + r.top * 2, height: size.height)
            .clipShape(shape)
            .shadow(color: .black.opacity(mode == .expanded ? 0.5 : 0), radius: 16, y: 8)
            .contentShape(shape)
            .contextMenu {
                Button("Home öffnen") { state.open(page: state.page) }
                Button("Vorschau: Lautstärke") { state.previewVolume() }
                Divider()
                Button("MacNotch beenden") { NSApp.terminate(nil) }
            }
            .offset(x: state.currentOffset)

            if mode == .expanded {
                ModuleDock(state: state)
                    .transition(.dock)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(mode == .idle ? .notchClose : .notchSpring, value: mode.key)
        .animation(.notchShift, value: state.hovering)
        .environment(\.colorScheme, .dark)
    }

    @ViewBuilder
    private func content(_ mode: NotchMode) -> some View {
        switch mode {
        case .idle:
            if let color = state.hiddenActivity {
                Capsule().fill(color).frame(width: 34, height: 3)
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .padding(.bottom, 3)
                    .transition(.opacity)
                    .accessibilityLabel("Aktivität läuft")
            } else {
                Color.clear
            }
        case .compact(let item):
            Group {
                if item.chips.isEmpty { CompactView(item: item, state: state) }
                else { IslandView(chips: item.chips, state: state) }
            }
            .transition(.notchContent)
        case .detail(let item):
            Group {
                if let r = item.permission { PermissionCard(request: r, state: state) }
                else if let card = item.event { EventReminderView(card: card, state: state) }
                else { DetailView(item: item, state: state) }
            }
            .transition(.notchContent)
        case .expanded:
            ExpandedView(state: state)
                .transition(.notchContent)
        }
    }
}

// MARK: - Module dock (floating pill below the notch)

struct ModuleDock: View {
    @ObservedObject var state: AppState
    @Namespace private var ns

    var body: some View {
        HStack(spacing: 2) {
            ForEach(state.visiblePages) { p in
                DockButton(page: p, active: state.page == p, ns: ns) { state.go(to: p) }
            }
        }
        .padding(4)
        .frame(height: AppState.dockHeight)
        .background(.black, in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(Style.fill)))
        .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
    }
}

private struct DockButton: View {
    let page: HomePage
    let active: Bool
    let ns: Namespace.ID
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: page.symbol)
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 30, height: 26)
                .foregroundStyle(active || hover ? .white : .white.opacity(Style.dim))
                .background {
                    if active {
                        RoundedRectangle(cornerRadius: Style.radiusM, style: .continuous)
                            .fill(.white.opacity(Style.raised))
                            .matchedGeometryEffect(id: "active", in: ns)
                    } else if hover {
                        RoundedRectangle(cornerRadius: Style.radiusM, style: .continuous).fill(.white.opacity(Style.fill))
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
        .help(page.title)
        .onHover { h in withAnimation(.easeOut(duration: 0.1)) { hover = h } }
    }
}

// MARK: - Compact

struct CompactView: View {
    let item: CompactItem
    @ObservedObject var state: AppState

    var body: some View {
        let h = state.notchSize.height
        let side = state.compactSide(for: item)
        let l = state.compactLayout(for: item) ?? CompactLayout(icon: side, text: side)
        HStack(spacing: 0) {
            if l.place == .right { Color.clear.frame(width: state.compactGap) }
            left(h: h, showLabel: l.showLabel)
                .padding(.leading, 10)
                .frame(width: l.icon, alignment: item.label == nil ? .center : .leading)
            if l.place == .both { Spacer(minLength: state.compactGap) }
            right
                .padding(.trailing, 10)
                .frame(width: l.text, alignment: item.label == nil && !item.timerControls ? .center : .trailing)
            if l.place == .left { Color.clear.frame(width: state.compactGap) }
        }
        .frame(height: h)
    }

    @ViewBuilder
    private func left(h: CGFloat, showLabel: Bool) -> some View {
        HStack(spacing: 7) {
            switch item.left {
            case .symbol(let name, let color):
                Image(systemName: name)
                    .font(.system(size: h * 0.42, weight: .semibold))
                    .foregroundStyle(color)
                    .contentTransition(.symbolEffect(.replace))
            case .artwork:
                ArtworkView(image: state.media.artwork, size: h - 12, radius: Style.radiusS)
                    .overlay(alignment: .bottomTrailing) {
                        if let b = item.split?.badge {
                            Image(systemName: b.symbol)
                                .font(.system(size: 8, weight: .bold)).foregroundStyle(b.color)
                                .frame(width: 13, height: 13)
                                .background(.black, in: Circle())
                                .offset(x: 5, y: 4)
                                .transition(.opacity)
                        }
                    }
            }
            if showLabel, let label = item.label {
                Text(label)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(Style.strong))
                    .lineLimit(1)
            }
        }
    }

    @ViewBuilder
    private var right: some View {
        if let split = item.split {
            HStack(spacing: 8) {
                if let u = split.unread {
                    HStack(spacing: 3) {
                        Image(systemName: u.symbol.0).font(.system(size: 13, weight: .semibold)).foregroundStyle(u.symbol.1)
                        if u.count > 1 { Text("\(u.count)").foregroundStyle(.white) }
                    }
                    .transition(.scale(scale: 0.9).combined(with: .opacity))
                }
                switch split.content {
                case .none: EmptyView()
                case .time:
                    Text(state.timer.remainingText)
                        .foregroundStyle(state.timer.phase.color.opacity(state.timer.isRunning ? 1 : 0.5))
                case .symbol(let name, let color, let text):
                    HStack(spacing: 4) {
                        Image(systemName: name).foregroundStyle(color).contentTransition(.symbolEffect(.replace))
                        if let text { Text(text).foregroundStyle(.white) }
                    }
                }
            }
            .font(.system(size: 12, weight: .semibold).monospacedDigit())
            .lineLimit(1).fixedSize()
        } else if item.waveform {
            Waveform(color: state.media.accent, playing: state.media.isPlaying)
                .frame(width: 22, height: 14)
        } else if item.timerControls {
            HStack(spacing: 10) {
                Text(state.timer.remainingText)
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                Button { state.timer.isRunning ? state.timer.pause() : state.timer.resume() } label: {
                    Image(systemName: state.timer.isRunning ? "pause.fill" : "play.fill")
                        .contentTransition(.symbolEffect(.replace))
                }
                Button { state.timer.cancel() } label: { Image(systemName: "xmark") }
            }
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(item.accent)
            .buttonStyle(PressStyle())
        } else {
            HStack(spacing: 8) {
                if let level = item.progress {
                    LevelBars(level: level, tint: item.accent)
                }
                if let text = item.rightText {
                    Text(text)
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.white)
                        .contentTransition(.numericText())
                        .animation(.snappy(duration: 0.2), value: text)
                }
            }
        }
    }
}

/// Stepped level indicator: bars grow in height, filled ones take the accent colour.
struct LevelBars: View {
    let level: Double
    let tint: Color
    static let count = 8

    var body: some View {
        let filled = Int((level * Double(Self.count)).rounded())
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(0..<Self.count, id: \.self) { i in
                RoundedRectangle(cornerRadius: 1, style: .continuous)
                    .fill(i < filled ? tint : .white.opacity(Style.raised))
                    .frame(width: 2.5, height: 4 + CGFloat(i) * 1.3)
            }
        }
        .animation(.easeOut(duration: 0.12), value: filled)
    }
}

// MARK: - Detail

struct DetailView: View {
    let item: CompactItem
    @ObservedObject var state: AppState

    var body: some View {
        VStack(spacing: 0) {
            Spacer().frame(height: state.notchSize.height)
            HStack(spacing: 12) {
                if case .symbol(let name, let color) = item.left {
                    Image(systemName: name)
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(color)
                        .symbolEffect(.bounce, value: item.id)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title ?? "").font(.system(size: 15, weight: .semibold)).foregroundStyle(.white).lineLimit(1)
                    if let s = item.subtitle {
                        Text(s).font(.system(size: 12)).foregroundStyle(.white.opacity(Style.dim)).lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if let title = item.actionTitle, item.actionURL != nil || item.actionID != nil {
                    Button {
                        if let url = item.actionURL { NSWorkspace.shared.open(url); state.dismissAlert() }
                        else if let id = item.actionID { state.perform(id) }
                    } label: {
                        Text(title).font(.system(size: 12, weight: .semibold))
                            .padding(.horizontal, 14).frame(height: 28)
                            .background(.green, in: Capsule())
                            .foregroundStyle(.black)
                    }
                    .buttonStyle(PressStyle())
                }
            }
            .padding(.horizontal, 22)
            .frame(maxHeight: .infinity)
        }
    }
}

// MARK: - Expanded

struct ExpandedView: View {
    @ObservedObject var state: AppState

    var body: some View {
        VStack(spacing: 0) {
            // The menu bar keeps drawing on top of us, so nothing lives in the top band.
            Color.clear.frame(height: state.notchSize.height)
            // Header row below the menu bar: module title + chip left, page actions right.
            HStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text(state.page.title).font(.system(size: 13, weight: .semibold))
                    if let chip = headerChip {
                        Label(chip.0, systemImage: chip.1)
                            .font(.system(size: 10, weight: .semibold))
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(.white.opacity(Style.raised), in: Capsule())
                            .foregroundStyle(.white.opacity(Style.strong))
                            .transition(.opacity)
                    }
                }
                Spacer(minLength: 12)
                if let t = state.toast { ToastView(item: t) { state.tapToast() }.transition(.blurFade).id(t.id) }
                Spacer(minLength: 12)
                HStack(spacing: 12) { headerActions }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(Style.strong))
                    .buttonStyle(PressStyle())
            }
            .padding(.horizontal, 18)
            .padding(.top, 8)
            .frame(height: 30)

            Group {
                switch state.page {
                case .overview: OverviewPage(state: state, media: state.media, timer: state.timer,
                                             calendar: state.calendar, tasks: state.tasks)
                case .media: MediaPage(media: state.media)
                case .timer: TimerPage(timer: state.timer, calendar: state.calendar, tasks: state.tasks)
                case .stats: StatsPage(stats: state.stats, battery: state.battery)
                case .calendar: CalendarPage(model: state.calendar)
                case .tasks: TasksPage(model: state.tasks, onFocus: !state.isOn(.timer) ? nil : { item in
                    state.timer.target = FocusTarget(id: "t-" + item.id, title: item.title, subtitle: "Aufgabe", isEvent: false)
                    if !state.timer.isRunning { state.timer.start(.work) }
                    state.go(to: .timer)
                })
                case .coding: CodingPage(model: state.coding) { s in
                    state.coding.focus(s)
                    state.collapse()
                }
                case .weather: WeatherPage(weather: state.weather)
                case .files: FilesPage(model: state.files) { state.collapse() }
                case .shelf: ShelfPage(model: state.files, clipboard: state.clipboard, reopen: state.reopen,
                                       dragActive: state.fileDragActive) { state.collapse() }
                case .memo: MemoPage()
                }
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 16)
            .padding(.top, 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .id(state.page)
            .transition(.page(state.pageDirection))
        }
        .foregroundStyle(.white)
    }

    private var headerChip: (String, String)? {
        switch state.page {
        case .media:
            guard let s = state.media.source else { return nil }
            return s == .music ? ("Apple Music", "music.note") : ("Spotify", "dot.radiowaves.left.and.right")
        case .timer:
            let n = state.timer.sessionsToday
            return ("\(n) Sitzung\(n == 1 ? "" : "en") heute", "flame.fill")
        case .overview:
            let date = Date().formatted(.dateTime.weekday(.wide).day().month(.wide))
            if state.isOn(.weather), let t = state.weather.temp { return ("\(date) · \(WeatherModel.deg(t))", state.weather.symbol) }
            return (date, "sun.max")
        case .tasks: return state.tasks.items.isEmpty ? nil : ("\(state.tasks.items.count) offen", "circle")
        case .coding:
            if state.coding.waitingCount > 0 { return ("\(state.coding.waitingCount) wartet", "hand.raised.fill") }
            return state.coding.runningCount > 0 ? ("\(state.coding.runningCount) aktiv", "circle.fill") : nil
        case .weather: return state.weather.hasData ? (state.weather.city.isEmpty ? "Hier" : state.weather.city, "location.fill") : nil
        default: return nil
        }
    }

    @ViewBuilder
    private var headerActions: some View {
        switch state.page {
        case .timer:
            Button { withAnimation(.snappy(duration: 0.22)) { state.timer.planning.toggle() } } label: {
                Label(state.timer.planning ? "Fertig" : (state.timer.planIndex != nil ? "Plan läuft" : "Tag planen"),
                      systemImage: state.timer.planning ? "checkmark" : "calendar.day.timeline.left")
                    .font(.system(size: 10, weight: .semibold))
                    .padding(.horizontal, 9).frame(height: 22)
                    .background(.white.opacity(state.timer.planning ? Style.selected : Style.raised), in: Capsule())
                    .foregroundStyle(.white.opacity(Style.strong))
            }
            .help("Lern- oder Arbeitsperiode durchplanen")
        case .media where state.media.hasTrack:
            Button { state.media.openApp() } label: { Image(systemName: "arrow.up.forward.app") }.help("App öffnen")
        case .calendar:
            Button { state.calendar.open() } label: { Image(systemName: "arrow.up.forward.app") }.help("Kalender öffnen")
            Button { state.calendar.load() } label: { Image(systemName: "arrow.clockwise") }.help("Aktualisieren")
        case .tasks:
            Button { state.tasks.openReminders() } label: { Image(systemName: "arrow.up.forward.app") }.help("Erinnerungen öffnen")
            Button { state.tasks.load() } label: { Image(systemName: "arrow.clockwise") }.help("Aktualisieren")
        case .files: FilesHeader(model: state.files) { state.collapse() }
        case .shelf: ShelfTabs(model: state.files) { state.collapse() }
        case .weather:
            Button { state.weather.useCurrentLocation() } label: { Image(systemName: "location") }.help("Aktuellen Standort verwenden")
            Button { state.weather.fetch() } label: { Image(systemName: "arrow.clockwise") }.help("Aktualisieren")
        default:
            EmptyView()
        }
    }
}

/// Message that arrives while the notch is open.
private struct ToastView: View {
    let item: CompactItem
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if case .symbol(let name, let color) = item.left { Image(systemName: name).foregroundStyle(color) }
                Text(item.title ?? "").foregroundStyle(.white).layoutPriority(1)
                if let s = item.subtitle { Text(s).foregroundStyle(.white.opacity(Style.dim)) }
            }
            .font(.system(size: 11, weight: .semibold))
            .lineLimit(1)
            .padding(.horizontal, 10).frame(height: 24)
            .background(.white.opacity(Style.raised), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(PressStyle())
    }
}

// MARK: - Shared bits

struct ArtworkView: View {
    let image: NSImage?
    let size: CGFloat
    let radius: CGFloat

    var body: some View {
        ZStack {
            if let image {
                // New cover crossfades with a short blur instead of popping in.
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                    .id(ObjectIdentifier(image))
                    .transition(.blurFade)
            } else {
                ZStack {
                    LinearGradient(colors: [.pink, .purple], startPoint: .topLeading, endPoint: .bottomTrailing)
                    Image(systemName: "music.note").font(.system(size: size * 0.45, weight: .bold))
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

struct Waveform: View {
    let color: Color
    let playing: Bool

    static func barHeight(index: Int, time: Double, playing: Bool) -> CGFloat {
        guard playing else { return 3 }
        let i = Double(index)
        let speed: Double = 5 + i * 1.3
        let v: Double = (sin(time * speed + i * 1.7) + 1) / 2
        return CGFloat(max(3, 14 * (0.25 + 0.75 * v)))
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 20, paused: !playing)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            HStack(alignment: .center, spacing: 2) {
                ForEach(0..<5, id: \.self) { i in
                    Capsule().fill(color)
                        .frame(width: 2.6, height: Self.barHeight(index: i, time: t, playing: playing))
                }
            }
        }
    }
}

struct Sparkline: View {
    let values: [Double]
    let color: Color

    var body: some View {
        GeometryReader { g in
            let pts = values.enumerated().map { i, v in
                CGPoint(x: g.size.width * CGFloat(i) / CGFloat(max(values.count - 1, 1)),
                        y: g.size.height * (1 - CGFloat(min(max(v, 0), 1))))
            }
            ZStack {
                Path { p in
                    guard let f = pts.first else { return }
                    p.move(to: CGPoint(x: f.x, y: g.size.height))
                    pts.forEach { p.addLine(to: $0) }
                    p.addLine(to: CGPoint(x: g.size.width, y: g.size.height))
                }
                .fill(LinearGradient(colors: [color.opacity(0.35), color.opacity(0)], startPoint: .top, endPoint: .bottom))
                Path { p in p.addLines(pts) }
                    .stroke(color, style: StrokeStyle(lineWidth: 1.5, lineJoin: .round))
            }
        }
    }
}

// MARK: - Transitions

private struct BlurModifier: ViewModifier {
    let radius: CGFloat
    func body(content: Content) -> some View { content.blur(radius: radius) }
}

extension AnyTransition {
    /// Content swap in place (track title, cover): fade through a light blur.
    static var blurFade: AnyTransition {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { return .opacity }
        return .opacity.combined(with: .modifier(active: BlurModifier(radius: 4), identity: BlurModifier(radius: 0)))
    }

    /// Content morphs in with the shape: slight scale from the top, fade and a short blur to bridge the crossfade.
    /// With "Reduce Motion" only the fade remains.
    static var notchContent: AnyTransition {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { return .opacity }
        // In: trails the shape by a beat so it never renders into a still-tiny notch.
        // Out: gone fast, before the shrinking shape can squash it.
        return .asymmetric(
            insertion: .modifier(active: BlurModifier(radius: 6), identity: BlurModifier(radius: 0))
                .combined(with: .opacity)
                .combined(with: .scale(scale: 0.94, anchor: .top))
                .animation(.notchSpring.delay(0.04)),
            removal: .opacity.combined(with: .modifier(active: BlurModifier(radius: 4), identity: BlurModifier(radius: 0)))
                .animation(.easeOut(duration: 0.12))
        )
    }

    /// Page switch inside the open notch: a short slide in the dock's direction, with a light blur.
    static func page(_ dir: CGFloat) -> AnyTransition {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { return .opacity }
        return .asymmetric(
            insertion: .offset(x: 18 * dir).combined(with: .opacity)
                .combined(with: .modifier(active: BlurModifier(radius: 3), identity: BlurModifier(radius: 0))),
            removal: .offset(x: -18 * dir).combined(with: .opacity)
                .combined(with: .modifier(active: BlurModifier(radius: 3), identity: BlurModifier(radius: 0)))
                .animation(.easeOut(duration: 0.14))
        )
    }

    /// The dock slides out from under the notch slightly after it opens; leaves instantly.
    static var dock: AnyTransition {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { return .opacity }
        return .asymmetric(
            insertion: .opacity.combined(with: .offset(y: -10)).combined(with: .scale(scale: 0.96, anchor: .top))
                .animation(.notchSpring.delay(0.06)),
            removal: .opacity.animation(.easeOut(duration: 0.1))
        )
    }
}

/// Title + artist that blur-crossfade when the track changes (instead of text snapping while the cover still fades).
struct TrackText: View {
    let title: String
    let artist: String
    var titleSize: CGFloat = 14
    var artistSize: CGFloat = 12
    var titleLines = 2

    var body: some View {
        ZStack(alignment: .leading) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: titleSize, weight: .semibold)).lineLimit(titleLines)
                Text(artist).font(.system(size: artistSize)).foregroundStyle(.white.opacity(Style.dim)).lineLimit(1)
            }
            .id(title + "|" + artist)
            .transition(.blurFade)
        }
        .animation(.easeOut(duration: 0.25), value: title + "|" + artist)
    }
}
