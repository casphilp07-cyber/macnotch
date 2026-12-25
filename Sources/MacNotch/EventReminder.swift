import SwiftUI
import AppKit

/// Calendar reminder card shown in the notch when an alert set on an event comes due.
/// Header sits in the bands left and right of the hardware notch; the card below holds
/// the event and its actions (join, snooze, dismiss). Clicking the event opens the calendar.
struct EventReminderView: View {
    let card: EventCard
    @ObservedObject var state: AppState

    var body: some View {
        VStack(spacing: 0) {
            header.frame(height: state.notchSize.height)
            HStack(alignment: .center, spacing: 14) {
                Button(action: openInCalendar) {
                    HStack(spacing: 14) {
                        icon
                        info
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressStyle())
                .help("Im Kalender zeigen")
                actions
            }
            .padding(.horizontal, 22)
            .frame(maxHeight: .infinity)
        }
    }

    // MARK: Header (beside the notch)

    private var header: some View {
        HStack(spacing: 6) {
            Circle().fill(card.color).frame(width: 6, height: 6)
            Text(card.calendarName.isEmpty ? "Termin" : card.calendarName)
                .foregroundStyle(.white.opacity(Style.strong))
                .lineLimit(1)
            Spacer(minLength: state.notchSize.width + 16)
            // Live countdown; once a minute is plenty for minute precision.
            TimelineView(.periodic(from: .now, by: 15)) { ctx in
                Text(Self.countdown(card, now: ctx.date))
                    .foregroundStyle(card.color)
                    .monospacedDigit()
                    .contentTransition(.numericText())
            }
        }
        .font(.system(size: 11, weight: .semibold))
        .padding(.horizontal, 18)
    }

    // MARK: Body

    private var icon: some View {
        ZStack(alignment: .bottomTrailing) {
            RoundedRectangle(cornerRadius: Style.radiusL, style: .continuous)
                .fill(LinearGradient(colors: [card.color.opacity(0.55), card.color.opacity(0.25)],
                                     startPoint: .top, endPoint: .bottom))
                .overlay(RoundedRectangle(cornerRadius: Style.radiusL, style: .continuous).strokeBorder(.white.opacity(Style.raised)))
                .frame(width: 46, height: 46)
                .overlay {
                    VStack(spacing: -1) {
                        Text(card.start.formatted(.dateTime.month(.abbreviated)).uppercased())
                            .font(.system(size: 10, weight: .bold)).foregroundStyle(.white.opacity(Style.strong))
                        Text(card.start.formatted(.dateTime.day()))
                            .font(.system(size: 20, weight: .bold).monospacedDigit())
                    }
                }
            if card.meetingURL != nil {
                Image(systemName: "video.fill")
                    .font(.system(size: 10, weight: .bold))
                    .frame(width: 18, height: 18)
                    .background(.green, in: Circle())
                    .foregroundStyle(.black)
                    .overlay(Circle().strokeBorder(.black, lineWidth: 2))
                    .offset(x: 5, y: 5)
            }
        }
    }

    private var info: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(card.title)
                .font(.system(size: 15, weight: .semibold))
                .lineLimit(1)
            Text(Self.timeLine(card))
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.white.opacity(Style.dim))
                .lineLimit(1)
            if let loc = card.location, !loc.hasPrefix("http") {
                Label(loc, systemImage: "mappin.and.ellipse")
                    .labelStyle(InlineLabel())
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(Style.dim))
                    .lineLimit(1)
            }
        }
    }

    private var actions: some View {
        VStack(alignment: .trailing, spacing: 6) {
            if let url = card.meetingURL {
                Button {
                    NSWorkspace.shared.open(url)
                    state.dismissAlert()
                } label: {
                    Label("Beitreten", systemImage: "video.fill")
                        .labelStyle(InlineLabel())
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 14).frame(height: 28)
                        .background(.green, in: Capsule())
                        .foregroundStyle(.black)
                }
                .buttonStyle(PressStyle())
            }
            HStack(spacing: 6) {
                small("Später", "bell.slash.fill", help: "In 5 Minuten nochmal erinnern") { state.snoozeEvent(card) }
                small("Schließen", "xmark", help: "Erinnerung schließen") { state.dismissAlert() }
            }
        }
    }

    private func small(_ title: String, _ symbol: String, help: String, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            Label(title, systemImage: symbol)
                .labelStyle(InlineLabel())
                .font(.system(size: 11, weight: .semibold))
                .padding(.horizontal, 10).frame(height: 24)
                .background(.white.opacity(Style.raised), in: Capsule())
                .foregroundStyle(.white.opacity(Style.strong))
        }
        .buttonStyle(PressStyle())
        .help(help)
    }

    private func openInCalendar() {
        state.calendar.selected = Calendar.current.startOfDay(for: card.start)
        state.dismissAlert()
        state.open(page: .calendar)
    }

    // MARK: Text

    /// "13:00 – 14:00 · 1 Std." (with the day if it isn't today), or "Ganztägig".
    static func timeLine(_ c: EventCard) -> String {
        let cal = Calendar.current
        let day = cal.isDateInToday(c.start) ? "" :
            (cal.isDateInTomorrow(c.start) ? "Morgen, " : c.start.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated)) + ", ")
        if c.allDay { return day.isEmpty ? "Ganztägig" : day + "ganztägig" }
        let t = { (d: Date) in d.formatted(date: .omitted, time: .shortened) }
        return "\(day)\(t(c.start)) – \(t(c.end)) · \(duration(c.end.timeIntervalSince(c.start)))"
    }

    static func duration(_ s: TimeInterval) -> String {
        let m = Int((s / 60).rounded())
        let h = m / 60, r = m % 60
        if h == 0 { return "\(r) Min." }
        return r == 0 ? "\(h) Std." : "\(h) Std. \(r) Min."
    }

    /// "in 5 Min.", "in 1 Std. 20 Min.", "Jetzt", "seit 3 Min.", "morgen", …
    static func countdown(_ c: EventCard, now: Date) -> String {
        let cal = Calendar.current
        if c.allDay {
            if cal.isDateInToday(c.start) { return "Heute" }
            if cal.isDateInTomorrow(c.start) { return "Morgen" }
            return c.start.formatted(.dateTime.weekday(.wide))
        }
        let mins = Int((c.start.timeIntervalSince(now) / 60).rounded(.up))
        if mins > 0 {
            if mins < 60 { return "in \(mins) Min." }
            if mins < 24 * 60 { return "in " + duration(Double(mins) * 60) }
            return cal.isDateInTomorrow(c.start) ? "Morgen" : c.start.formatted(.dateTime.weekday(.wide))
        }
        if now < c.end {
            let since = Int(now.timeIntervalSince(c.start) / 60)
            return since < 1 ? "Jetzt" : "seit \(since) Min."
        }
        return "Vorbei"
    }
}

private struct InlineLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) { configuration.icon.imageScale(.small); configuration.title }
    }
}
