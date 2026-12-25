import SwiftUI

/// Dashboard with four widgets built from the existing modules.
struct OverviewPage: View {
    @ObservedObject var state: AppState
    @ObservedObject var media: MediaController
    @ObservedObject var timer: TimerModel
    @ObservedObject var calendar: CalendarModel
    @ObservedObject var tasks: TasksModel

    var body: some View {
        VStack(spacing: 8) {
            // Same choice and order as the dock.
            let pages = state.visiblePages.filter { [.media, .timer, .calendar, .tasks].contains($0) }
            if pages.isEmpty {
                empty("Musik, Fokus, Kalender und Aufgaben sind ausgeschaltet")
            } else {
                HStack(spacing: 8) {
                    ForEach(pages) { p in
                        switch p {
                        case .media: widget("Musik", "music.note", page: p) { music }
                        case .timer: widget("Fokus", timer.phase.symbol, tint: timer.phase.color, page: p) { focus }
                        case .calendar: widget("Termine", "calendar", tint: .red, page: p) { events }
                        default: widget("Aufgaben", "checklist", tint: .orange, page: p) { todo }
                        }
                    }
                }
            }
            if state.isOn(.calendar) || state.isOn(.timer) {
                DayTimeline(events: state.isOn(.calendar) ? calendar.events(on: Date()).filter { !$0.allDay } : [], focus: focusBlocks)
                    .frame(height: 30)
            }
        }
        .onAppear {
            if calendar.authorized { calendar.load() }
            if tasks.authorized { tasks.load() }
        }
    }

    /// Running focus round or the remaining plan, for the day timeline.
    private var focusBlocks: [(start: Date, end: Date, current: Bool)] {
        if timer.planIndex != nil {
            return timer.schedule().enumerated().filter { !$0.element.block.isBreak }
                .map { (start: $0.element.start, end: $0.element.end, current: $0.offset == 0) }
        }
        guard timer.isActive, timer.phase == .work else { return [] }
        let now = Date()
        return [(start: now.addingTimeInterval(-Double(timer.total - timer.remaining)),
                 end: now.addingTimeInterval(Double(timer.remaining)), current: true)]
    }

    // MARK: Widgets

    private var music: some View {
        Group {
            if media.hasTrack {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        ArtworkView(image: media.artwork, size: 40, radius: Style.radiusM)
                        TrackText(title: media.title, artist: media.artist, titleSize: 11, artistSize: 10)
                    }
                    Spacer(minLength: 0)
                    TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                        ProgressBar(value: media.livePosition / max(media.duration, 1), tint: .white)
                    }
                    HStack(spacing: 18) {
                        small("backward.fill") { media.previous() }
                        small(media.isPlaying ? "pause.fill" : "play.fill", size: 14) { media.playPause() }
                        small("forward.fill") { media.next() }
                    }
                    .frame(maxWidth: .infinity)
                }
            } else {
                empty("Nichts läuft")
            }
        }
    }

    private var focus: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(timer.currentBlock?.title ?? timer.phase.title).font(.system(size: 10, weight: .semibold))
                .foregroundStyle(timer.phase.color).lineLimit(1)
            // The chosen focus goal (task or event), so it's visible without opening the focus page.
            if let target = timer.target {
                Label(target.title, systemImage: target.isEvent ? "calendar" : "scope")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white.opacity(Style.strong))
                    .lineLimit(1)
                    .help(target.title)
            }
            Text(timer.isActive ? timer.remainingText : TimerModel.format(timer.minutes(for: timer.phase) * 60))
                .font(.system(size: 26, weight: .semibold).monospacedDigit())
            HStack(spacing: 3) {
                ForEach(0..<4, id: \.self) { i in
                    Capsule().fill(i < timer.sessionsToday % 4 || (timer.sessionsToday > 0 && timer.sessionsToday % 4 == 0)
                                   ? timer.phase.color : .white.opacity(Style.raised))
                        .frame(height: 3)
                }
            }
            Spacer(minLength: 0)
            HStack(spacing: 14) {
                small("arrow.counterclockwise") { timer.reset() }.opacity(timer.isActive ? 1 : 0.3)
                Button { timer.toggle() } label: {
                    Image(systemName: timer.isRunning ? "pause.fill" : "play.fill")
                        .font(.system(size: 12, weight: .bold)).foregroundStyle(.black)
                        .frame(width: 30, height: 30).background(timer.phase.color, in: Circle())
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(PressStyle())
                small("forward.end.fill") { timer.skip() }.opacity(timer.isActive ? 1 : 0.3)
            }
            .frame(maxWidth: .infinity)
        }
    }

    private var events: some View {
        let upcoming = calendar.events(on: Date()).filter { $0.end > Date() }
        return Group {
            if !calendar.authorized {
                Button("Zugriff erlauben") { calendar.load() }.buttonStyle(ChipStyle(primary: true))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if upcoming.isEmpty {
                empty("Heute frei")
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(upcoming.prefix(3)) { e in
                        HStack(alignment: .top, spacing: 6) {
                            Capsule().fill(e.color).frame(width: 3, height: 26)
                            VStack(alignment: .leading, spacing: 0) {
                                Text(e.title).font(.system(size: 11, weight: .semibold)).lineLimit(1)
                                Text(e.allDay ? "ganztägig" : countdown(e))
                                    .font(.system(size: 10).monospacedDigit()).foregroundStyle(.white.opacity(Style.dim))
                            }
                        }
                    }
                    Spacer(minLength: 0)
                }
            }
        }
    }

    private var todo: some View {
        Group {
            if !tasks.authorized {
                Button("Zugriff erlauben") { tasks.load() }.buttonStyle(ChipStyle(primary: true))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if tasks.items.isEmpty {
                empty("Alles erledigt")
            } else {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(tasks.items.prefix(4)) { item in
                        HStack(spacing: 6) {
                            Button { tasks.complete(item) } label: {
                                Image(systemName: item.done ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 12)).foregroundStyle(item.done ? .green : item.color)
                                    .contentTransition(.symbolEffect(.replace))
                            }
                            .buttonStyle(PressStyle())
                            Text(item.title).font(.system(size: 11)).lineLimit(1)
                                .foregroundStyle(item.done ? .white.opacity(Style.dim) : .white)
                        }
                    }
                    Spacer(minLength: 0)
                }
            }
        }
    }

    // MARK: Helpers

    private func widget<C: View>(_ title: String, _ symbol: String, tint: Color = .white, page: HomePage,
                                 @ViewBuilder content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Button { state.go(to: page) } label: {
                HStack(spacing: 5) {
                    Image(systemName: symbol).foregroundStyle(tint)
                    Text(title)
                    Spacer()
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .bold)).foregroundStyle(.white.opacity(Style.dim))
                }
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.white.opacity(Style.strong))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.white.opacity(Style.fill), in: RoundedRectangle(cornerRadius: Style.radiusL, style: .continuous))
    }

    private func small(_ s: String, size: CGFloat = 11, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: s).font(.system(size: size, weight: .semibold))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
    }

    private func empty(_ text: String) -> some View {
        Text(text).font(.system(size: 11)).foregroundStyle(.white.opacity(Style.dim))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func countdown(_ e: CalendarModel.Event) -> String {
        let now = Date()
        if e.start <= now { return "läuft · bis \(e.end.formatted(date: .omitted, time: .shortened))" }
        let mins = Int(e.start.timeIntervalSince(now) / 60)
        if mins < 60 { return "in \(mins) min" }
        return e.start.formatted(date: .omitted, time: .shortened)
    }
}

struct ProgressBar: View {
    let value: Double
    let tint: Color

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(Style.raised))
                Capsule().fill(tint).frame(width: g.size.width * min(max(value, 0), 1))
            }
        }
        .frame(height: 3)
    }
}

/// Today at a glance: working hours as a track, events as blocks, a line for "now".
struct DayTimeline: View {
    let events: [CalendarModel.Event]
    var focus: [(start: Date, end: Date, current: Bool)] = []

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { ctx in
            let now = ctx.date
            let day = cal.startOfDay(for: now)
            let firstHour = min(8, events.map { cal.component(.hour, from: $0.start) }.min() ?? 8)
            let lastHour = max(20, events.map { cal.component(.hour, from: $0.end) + 1 }.max() ?? 20)
            let start = day.addingTimeInterval(Double(firstHour) * 3600)
            let span = Double(lastHour - firstHour) * 3600
            GeometryReader { g in
                let w = g.size.width
                let x: (Date) -> CGFloat = { CGFloat(min(max($0.timeIntervalSince(start) / span, 0), 1)) * w }
                VStack(spacing: 3) {
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: Style.radiusS, style: .continuous).fill(.white.opacity(Style.fill))
                        // Elapsed part of the day.
                        RoundedRectangle(cornerRadius: Style.radiusS, style: .continuous).fill(.white.opacity(Style.fill))
                            .frame(width: x(now))
                        ForEach(events) { e in
                            let x0 = x(e.start), x1 = x(e.end)
                            RoundedRectangle(cornerRadius: Style.radiusS, style: .continuous)
                                .fill(e.color.opacity(e.end < now ? 0.35 : 0.85))
                                .overlay(alignment: .leading) {
                                    if x1 - x0 > 46 {
                                        Text(e.title).font(.system(size: 10, weight: .semibold)).lineLimit(1)
                                            .foregroundStyle(.white).padding(.horizontal, 5)
                                    }
                                }
                                .frame(width: max(x1 - x0, 3), height: 14)
                                .offset(x: x0)
                                .help("\(e.title) · \(e.start.formatted(date: .omitted, time: .shortened))")
                        }
                        // Focus rounds as an orange strip along the bottom edge.
                        ForEach(Array(focus.enumerated()), id: \.offset) { _, f in
                            Capsule().fill(FocusPhase.work.color.opacity(f.current ? 1 : 0.45))
                                .frame(width: max(x(f.end) - x(f.start), 3), height: 4)
                                .offset(x: x(f.start), y: 7)
                        }
                        Capsule().fill(.white).frame(width: 2, height: 20).offset(x: x(now) - 1)
                            .shadow(color: .black.opacity(0.5), radius: 2)
                    }
                    .frame(height: 20)
                    ZStack(alignment: .leading) {
                        ForEach(Array(stride(from: firstHour, through: lastHour, by: 2)), id: \.self) { h in
                            Text("\(h)").font(.system(size: 10, weight: .medium).monospacedDigit())
                                .foregroundStyle(.white.opacity(Style.dim))
                                .fixedSize()
                                .offset(x: CGFloat(h - firstHour) / CGFloat(lastHour - firstHour) * w - 4)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }
}
