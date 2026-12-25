import SwiftUI
import AppKit
import EventKit

let cal = Calendar.current

// MARK: - Calendar model

@MainActor
final class CalendarModel: ObservableObject {
    enum ViewMode: String, CaseIterable, Identifiable {
        case day = "Tag", week = "Woche", month = "Monat"
        var id: String { rawValue }
    }

    struct Event: Identifiable, Equatable {
        let id: String
        let title: String
        let location: String?
        let start: Date
        let end: Date
        let allDay: Bool
        let color: Color
        var meetingURL: URL? = nil
        /// Repeats (almost) every day; a mark in the month for it would say nothing.
        var routine = false
    }

    @Published var mode: ViewMode = ViewMode(rawValue: UserDefaults.standard.string(forKey: "calMode") ?? "") ?? .month {
        didSet { UserDefaults.standard.set(mode.rawValue, forKey: "calMode"); load() }
    }
    @Published var selected = cal.startOfDay(for: Date()) { didSet { if !visibleRange.contains(selected) { load() } } }
    @Published private(set) var events: [Event] = []
    @Published var authorized = EKEventStore.authorizationStatus(for: .event) == .fullAccess
    private let store = EKEventStore()
    private var visibleRange: Range<Date> = Date.distantPast..<Date.distantPast

    func load() {
        Task {
            if !authorized { authorized = (try? await store.requestFullAccessToEvents()) ?? false }
            guard authorized else { return }
            let range = rangeToLoad()
            visibleRange = range
            let pred = store.predicateForEvents(withStart: range.lowerBound, end: range.upperBound, calendars: nil)
            var found = store.events(matching: pred)
            // Overview and focus page always need today, even while the calendar shows another month.
            let today = cal.startOfDay(for: Date())
            if !range.contains(today), let tomorrow = cal.date(byAdding: .day, value: 1, to: today) {
                found += store.events(matching: store.predicateForEvents(withStart: today, end: tomorrow, calendars: nil))
            }
            events = found.sorted { $0.startDate < $1.startDate }.map(Self.map)
        }
    }

    private static func map(_ e: EKEvent) -> Event {
        Event(id: (e.eventIdentifier ?? UUID().uuidString) + "\(e.startDate.timeIntervalSince1970)",
              title: e.title ?? "Termin", location: e.location,
              start: e.startDate, end: e.endDate, allDay: e.isAllDay,
              color: Color(nsColor: e.calendar?.color ?? .systemBlue),
              meetingURL: meetingURL(e), routine: isRoutine(e))
    }

    private static func isRoutine(_ e: EKEvent) -> Bool {
        (e.recurrenceRules ?? []).contains { r in
            guard r.interval == 1 else { return false }
            return r.frequency == .daily || (r.frequency == .weekly && (r.daysOfTheWeek?.count ?? 0) >= 5)
        }
    }

    /// Finds a Meet/Zoom/Teams/Webex link in the event's URL, location or notes.
    static func meetingURL(_ e: EKEvent) -> URL? {
        let hosts = ["meet.google.com", "zoom.us", "teams.microsoft.com", "teams.live.com", "webex.com", "whereby.com", "facetime.apple.com"]
        if let u = e.url, hosts.contains(where: { u.host?.hasSuffix($0) == true }) { return u }
        let text = [e.location, e.notes].compactMap { $0 }.joined(separator: " ")
        guard let det = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return nil }
        return det.matches(in: text, range: NSRange(text.startIndex..., in: text))
            .compactMap(\.url).first { u in hosts.contains { u.host?.hasSuffix($0) == true } }
    }

    /// Writes focus blocks of a day plan as calendar events.
    func addPlan(_ items: [(String, Date, Date)]) {
        guard authorized, let calendar = store.defaultCalendarForNewEvents else { return }
        for (title, start, end) in items {
            let e = EKEvent(eventStore: store)
            e.title = title; e.startDate = start; e.endDate = end; e.calendar = calendar
            try? store.save(e, span: .thisEvent, commit: false)
        }
        try? store.commit()
        load()
    }

    /// Today's timed events straight from the store (independent of the month the page shows).
    /// Alerts set on calendar events whose time falls in [from, to]. Events without alerts never remind.
    func alarmsDue(from: Date, to: Date) -> [(card: EventCard, fire: Date, key: String)] {
        guard authorized else { return [] }
        // Alerts can sit up to a week before the event (and a little after its start).
        let pred = store.predicateForEvents(withStart: from.addingTimeInterval(-86400), end: to.addingTimeInterval(8 * 86400), calendars: nil)
        var due: [(EventCard, Date, String)] = []
        for e in store.events(matching: pred) {
            for alarm in e.alarms ?? [] {
                let fire = alarm.absoluteDate ?? e.startDate.addingTimeInterval(alarm.relativeOffset)
                guard fire >= from, fire <= to else { continue }
                let id = (e.eventIdentifier ?? e.title ?? "") + "|\(e.startDate.timeIntervalSince1970)"
                let card = EventCard(eventID: id, title: e.title ?? "Termin", start: e.startDate, end: e.endDate,
                                     allDay: e.isAllDay,
                                     location: e.location?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                                     calendarName: e.calendar?.title ?? "",
                                     color: Color(nsColor: e.calendar?.color ?? .systemBlue),
                                     meetingURL: Self.meetingURL(e))
                due.append((card, fire, id + "|\(fire.timeIntervalSince1970)"))
            }
        }
        return due.sorted { $0.1 < $1.1 }.map { (card: $0.0, fire: $0.1, key: $0.2) }
    }

    func todaysEvents() -> [Event] {
        guard authorized else { return [] }
        let start = cal.startOfDay(for: Date())
        let pred = store.predicateForEvents(withStart: start, end: cal.date(byAdding: .day, value: 1, to: start)!, calendars: nil)
        return store.events(matching: pred).filter { !$0.isAllDay }.sorted { $0.startDate < $1.startDate }.map(Self.map)
    }

    /// Always loads the whole month grid around the selection so switching views is instant.
    private func rangeToLoad() -> Range<Date> {
        let grid = monthGrid
        let start = min(grid.first ?? selected, weekDays.first ?? selected)
        let last = max(grid.last ?? selected, weekDays.last ?? selected)
        return start..<(cal.date(byAdding: .day, value: 1, to: last) ?? last)
    }

    func events(on day: Date) -> [Event] {
        let start = cal.startOfDay(for: day)
        let end = cal.date(byAdding: .day, value: 1, to: start)!
        return events.filter { $0.start < end && $0.end > start }
    }

    var weekDays: [Date] {
        let start = cal.dateInterval(of: .weekOfYear, for: selected)?.start ?? selected
        return (0..<7).compactMap { cal.date(byAdding: .day, value: $0, to: start) }
    }

    var monthGrid: [Date] {
        guard let month = cal.dateInterval(of: .month, for: selected),
              let gridStart = cal.dateInterval(of: .weekOfYear, for: month.start)?.start else { return [] }
        return (0..<42).compactMap { cal.date(byAdding: .day, value: $0, to: gridStart) }
    }

    func step(_ dir: Int) {
        let comp: Calendar.Component = mode == .day ? .day : (mode == .week ? .weekOfYear : .month)
        selected = cal.date(byAdding: comp, value: dir, to: selected) ?? selected
    }

    func today() { selected = cal.startOfDay(for: Date()) }

    func open(_ date: Date? = nil) {
        // ical:// opens Calendar; with a date it jumps to that day.
        let t = (date ?? selected).timeIntervalSinceReferenceDate
        NSWorkspace.shared.open(URL(string: "ical://?date=\(t)") ?? URL(string: "ical://")!)
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.iCal") {
            NSWorkspace.shared.openApplication(at: url, configuration: .init())
        }
    }

    // Kept for older call sites.
    func openCalendar() { open() }
}

// MARK: - Calendar page

struct CalendarPage: View {
    @ObservedObject var model: CalendarModel

    var body: some View {
        Group {
            if !model.authorized {
                PermissionPrompt(symbol: "calendar.badge.exclamationmark",
                                 text: "Kalenderzugriff erforderlich") { model.load() }
            } else {
                VStack(spacing: 8) {
                    toolbar
                    Group {
                        switch model.mode {
                        case .day: DayList(model: model, day: model.selected)
                        case .week: WeekView(model: model)
                        case .month: MonthView(model: model)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.opacity)
                    .id(model.mode)
                }
            }
        }
        .onAppear { model.load() }
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            Text(title).font(.system(size: 12, weight: .semibold))
                .contentTransition(.numericText())
            Button("Heute") { withAnimation(.snappy(duration: 0.2)) { model.today() } }
                .buttonStyle(ChipStyle())
                .opacity(cal.isDateInToday(model.selected) ? 0.5 : 1)
            Spacer()
            HStack(spacing: 2) {
                navButton("chevron.left") { model.step(-1) }
                navButton("chevron.right") { model.step(1) }
            }
            SegmentedPicker(selection: $model.mode, options: CalendarModel.ViewMode.allCases) { $0.rawValue }
        }
    }

    private var title: String {
        switch model.mode {
        case .day: return model.selected.formatted(.dateTime.weekday(.wide).day().month(.wide))
        case .week:
            let w = cal.component(.weekOfYear, from: model.selected)
            return "KW \(w) · " + model.selected.formatted(.dateTime.month(.wide).year())
        case .month: return model.selected.formatted(.dateTime.month(.wide).year())
        }
    }

    private func navButton(_ s: String, _ action: @escaping () -> Void) -> some View {
        Button { withAnimation(.snappy(duration: 0.2)) { action() } } label: {
            Image(systemName: s).font(.system(size: 10, weight: .bold))
                .frame(width: 22, height: 22).background(.white.opacity(Style.fill), in: Circle())
        }
        .buttonStyle(PressStyle())
    }
}

private struct MonthView: View {
    @ObservedObject var model: CalendarModel

    var body: some View {
        HStack(spacing: 14) {
            VStack(spacing: 2) {
                HStack(spacing: 0) {
                    ForEach(weekdaySymbols, id: \.self) { s in
                        Text(s).font(.system(size: 10, weight: .semibold)).foregroundStyle(.white.opacity(Style.dim))
                            .frame(maxWidth: .infinity)
                    }
                }
                let grid = model.monthGrid
                ForEach(0..<6, id: \.self) { row in
                    HStack(spacing: 0) {
                        ForEach(grid[(row * 7)..<(row * 7 + 7)], id: \.self) { day in
                            DayCell(day: day, model: model)
                        }
                    }
                }
            }
            .frame(width: 250)

            DayList(model: model, day: model.selected, showsHeader: true)
        }
    }

    private var weekdaySymbols: [String] {
        let s = cal.veryShortStandaloneWeekdaySymbols
        let first = cal.firstWeekday - 1
        return Array(s[first...] + s[..<first])
    }
}

private struct DayCell: View {
    let day: Date
    @ObservedObject var model: CalendarModel

    var body: some View {
        let isSelected = cal.isDate(day, inSameDayAs: model.selected)
        let isToday = cal.isDateInToday(day)
        let inMonth = cal.isDate(day, equalTo: model.selected, toGranularity: .month)
        let hasEvents = model.events(on: day).contains { !$0.allDay && !$0.routine }
        Button { withAnimation(.snappy(duration: 0.18)) { model.selected = cal.startOfDay(for: day) } } label: {
            VStack(spacing: 1) {
                Text("\(cal.component(.day, from: day))")
                    .font(.system(size: 11, weight: isToday || isSelected ? .bold : .regular).monospacedDigit())
                    .foregroundStyle(isSelected ? .black : (isToday ? .red : .white.opacity(inMonth ? 1 : Style.faint)))
                    .frame(width: 22, height: 19)
                    .background { if isSelected { Circle().fill(.white) } }
                Circle().fill(hasEvents ? Color.white.opacity(Style.dim) : .clear).frame(width: 3, height: 3)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct WeekView: View {
    @ObservedObject var model: CalendarModel

    var body: some View {
        HStack(alignment: .top, spacing: 4) {
            ForEach(model.weekDays, id: \.self) { day in
                let isToday = cal.isDateInToday(day)
                let isSelected = cal.isDate(day, inSameDayAs: model.selected)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 4) {
                        Text(day.formatted(.dateTime.weekday(.abbreviated)))
                            .font(.system(size: 10, weight: .semibold)).foregroundStyle(.white.opacity(Style.dim))
                        Text("\(cal.component(.day, from: day))")
                            .font(.system(size: 12, weight: .bold).monospacedDigit())
                            .foregroundStyle(isToday ? .red : .white)
                    }
                    ScrollView {
                        VStack(alignment: .leading, spacing: 3) {
                            // Events that overlap in time share one row, side by side.
                            ForEach(Self.overlapGroups(model.events(on: day)), id: \.first!.id) { group in
                                HStack(alignment: .top, spacing: 2) {
                                    ForEach(group) { e in chip(e, compact: group.count > 1) }
                                }
                                .fixedSize(horizontal: false, vertical: true) // equal heights within a row
                            }
                        }
                    }
                    .scrollIndicators(.never)
                }
                .padding(5)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(isSelected ? .white.opacity(Style.raised) : .white.opacity(Style.fill),
                            in: RoundedRectangle(cornerRadius: Style.radiusM, style: .continuous))
                .contentShape(Rectangle())
                .onTapGesture { withAnimation(.snappy(duration: 0.18)) { model.selected = cal.startOfDay(for: day) } }
                // Simultaneous, so the single tap above stays instant and the double tap still gets through.
                .simultaneousGesture(TapGesture(count: 2).onEnded { model.mode = .day })
            }
        }
    }

    private func chip(_ e: CalendarModel.Event, compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(e.title).font(.system(size: compact ? 9 : 10, weight: .semibold)).lineLimit(compact ? 3 : 2)
            if !e.allDay {
                Text(e.start.formatted(date: .omitted, time: .shortened))
                    .font(.system(size: compact ? 8 : 9).monospacedDigit()).foregroundStyle(.white.opacity(Style.dim))
            }
        }
        .padding(.horizontal, compact ? 4 : 5).padding(.vertical, 3)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(e.color.opacity(0.28), in: RoundedRectangle(cornerRadius: Style.radiusS, style: .continuous))
        .overlay(alignment: .leading) { Rectangle().fill(e.color).frame(width: 2) }
        .clipShape(RoundedRectangle(cornerRadius: Style.radiusS, style: .continuous))
        .help("\(e.title)\n\(e.allDay ? "ganztägig" : e.start.formatted(date: .omitted, time: .shortened) + "–" + e.end.formatted(date: .omitted, time: .shortened))")
    }

    /// Splits a day's events into rows: all-day events first, one per row, then timed events,
    /// where everything that overlaps (directly or through a chain) lands in the same row.
    static func overlapGroups(_ events: [CalendarModel.Event]) -> [[CalendarModel.Event]] {
        var rows: [[CalendarModel.Event]] = events.filter(\.allDay).map { [$0] }
        var current: [CalendarModel.Event] = []
        var currentEnd = Date.distantPast
        for e in events.filter({ !$0.allDay }).sorted(by: { ($0.start, $0.end) < ($1.start, $1.end) }) {
            if !current.isEmpty && e.start < currentEnd {
                current.append(e)
                currentEnd = max(currentEnd, e.end)
            } else {
                if !current.isEmpty { rows.append(current) }
                current = [e]
                currentEnd = e.end
            }
        }
        if !current.isEmpty { rows.append(current) }
        return rows
    }
}

private struct DayList: View {
    @ObservedObject var model: CalendarModel
    let day: Date
    var showsHeader = false

    var body: some View {
        let items = model.events(on: day)
        VStack(alignment: .leading, spacing: 6) {
            if showsHeader {
                Text(day.formatted(.dateTime.weekday(.wide).day().month()))
                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(.white.opacity(Style.dim))
            }
            if items.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "checkmark.circle").font(.system(size: 20)).foregroundStyle(.green)
                    Text("Keine Termine").font(.system(size: 11)).foregroundStyle(.white.opacity(Style.dim))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 5) {
                        ForEach(items) { e in EventRow(event: e) { model.open(e.start) } }
                    }
                }
                .scrollIndicators(.never)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

private struct EventRow: View {
    let event: CalendarModel.Event
    let action: () -> Void

    var body: some View {
        let now = Date()
        let live = !event.allDay && event.start <= now && event.end > now
        Button(action: action) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .trailing, spacing: 1) {
                    if event.allDay {
                        Text("ganztägig").font(.system(size: 10, weight: .semibold))
                            .lineLimit(1).fixedSize()
                            .padding(.top, 2) // same baseline as the larger title
                    } else {
                        Text(event.start.formatted(date: .omitted, time: .shortened))
                            .font(.system(size: 11, weight: .semibold).monospacedDigit())
                            .foregroundStyle(live ? .red : .white)
                        Text(event.end.formatted(date: .omitted, time: .shortened))
                            .font(.system(size: 10).monospacedDigit()).foregroundStyle(.white.opacity(Style.dim))
                    }
                }
                .frame(width: 54, alignment: .trailing)
                Capsule().fill(event.color).frame(width: 3)
                VStack(alignment: .leading, spacing: 1) {
                    Text(event.title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                    if let loc = event.location, !loc.isEmpty {
                        Label(loc, systemImage: "mappin").font(.system(size: 10))
                            .foregroundStyle(.white.opacity(Style.dim)).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                if live {
                    Text("Jetzt").font(.system(size: 10, weight: .bold))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.red.opacity(0.3), in: Capsule())
                }
            }
            .padding(.vertical, 5).padding(.horizontal, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.white.opacity(Style.fill), in: RoundedRectangle(cornerRadius: Style.radiusM, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
    }
}

// MARK: - Tasks (macOS Reminders)

@MainActor
final class TasksModel: ObservableObject {
    enum Filter: String, CaseIterable, Identifiable {
        case all = "Alle", today = "Heute", overdue = "Überfällig", noDate = "Ohne Datum"
        var id: String { rawValue }
    }

    struct Item: Identifiable, Equatable {
        let id: String
        var title: String
        var due: Date?
        var list: String
        var color: Color
        var hasTime = false
        var done = false
        var notes: String? = nil
        /// e.g. "Täglich", "Alle 2 Wochen" — nil if the reminder doesn't repeat.
        var repeats: String? = nil
    }

    enum Repeat: String, CaseIterable, Identifiable {
        case never = "Nie", daily = "Tag", weekly = "Woche", monthly = "Monat", yearly = "Jahr"
        var id: String { rawValue }
        var frequency: EKRecurrenceFrequency? {
            switch self {
            case .never: return nil
            case .daily: return .daily
            case .weekly: return .weekly
            case .monthly: return .monthly
            case .yearly: return .yearly
            }
        }
    }

    struct ReminderList: Identifiable, Equatable {
        let id: String
        let title: String
        let color: Color
    }

    /// A task being written. Date and time picked by hand win over the ones recognised in the text.
    struct Draft: Equatable {
        var text = ""
        var day: Date?
        var time = ""
        var repeats: Repeat = .never
        var listID: String?
        var notes = ""

        /// "9", "9:30", "9.30" or "930" → hour and minute.
        static func clock(_ s: String) -> (hour: Int, minute: Int)? {
            guard let m = s.trimmingCharacters(in: .whitespaces).wholeMatch(of: #/(\d{1,2})(?:[:.]?(\d{2}))?/#),
                  let h = Int(m.1), h < 24 else { return nil }
            let min = m.2.flatMap { Int($0) } ?? 0
            return min < 60 ? (h, min) : nil
        }

        var timeInvalid: Bool { !time.trimmingCharacters(in: .whitespaces).isEmpty && Self.clock(time) == nil }

        var resolved: (title: String, due: Date?, hasTime: Bool) {
            let (title, parsedDue, parsedTime) = TasksModel.parse(text)
            let picked = Self.clock(time)
            guard day != nil || picked != nil else {
                // A repeating reminder needs a start date.
                if parsedDue == nil, repeats != .never { return (title, cal.startOfDay(for: Date()), false) }
                return (title, parsedDue, parsedTime)
            }
            var clock = picked
            if clock == nil, parsedTime, let d = parsedDue {
                clock = (cal.component(.hour, from: d), cal.component(.minute, from: d))
            }
            let base = day ?? parsedDue ?? Date()
            guard let clock else { return (title, cal.startOfDay(for: base), false) }
            var due = cal.date(bySettingHour: clock.hour, minute: clock.minute, second: 0, of: base) ?? base
            // Only a time given: take its next occurrence.
            if day == nil, parsedDue == nil, due < Date() { due = cal.date(byAdding: .day, value: 1, to: due) ?? due }
            return (title, due, true)
        }

        var canAdd: Bool { !timeInvalid && !resolved.title.isEmpty }
    }

    /// Lives here rather than in the page, so closing the notch doesn't lose it.
    @Published var draft = Draft()
    @Published private(set) var lists: [ReminderList] = []
    @Published private(set) var defaultListID: String?

    /// Human-readable repeat rule of a reminder.
    static func repeatText(_ r: EKReminder) -> String? {
        guard let rule = r.recurrenceRules?.first else { return nil }
        let n = rule.interval
        switch rule.frequency {
        case .daily: return n == 1 ? "Täglich" : "Alle \(n) Tage"
        case .weekly: return n == 1 ? "Wöchentlich" : "Alle \(n) Wochen"
        case .monthly: return n == 1 ? "Monatlich" : "Alle \(n) Monate"
        case .yearly: return n == 1 ? "Jährlich" : "Alle \(n) Jahre"
        @unknown default: return "Wiederholt"
        }
    }

    @Published var items: [Item] = []
    @Published var filter: Filter = .all
    @Published var authorized = EKEventStore.authorizationStatus(for: .reminder) == .fullAccess
    private let store = EKEventStore()

    var filtered: [Item] { items(for: filter) }

    /// Pure: never touches published state (it's called while SwiftUI renders).
    func items(for f: Filter) -> [Item] {
        let now = Date()
        switch f {
        case .all: return items
        case .today: return items.filter { $0.due.map { cal.isDateInToday($0) } ?? false }
        case .overdue: return items.filter { isOverdue($0) }
        case .noDate: return items.filter { $0.due == nil }
        }
    }

    func count(_ f: Filter) -> Int { items(for: f).count }

    func load() {
        Task {
            if !authorized { authorized = (try? await store.requestFullAccessToReminders()) ?? false }
            guard authorized else { return }
            lists = store.calendars(for: .reminder).filter(\.allowsContentModifications)
                .map { ReminderList(id: $0.calendarIdentifier, title: $0.title, color: Color(nsColor: $0.color)) }
            defaultListID = store.defaultCalendarForNewReminders()?.calendarIdentifier
            let pred = store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: nil)
            store.fetchReminders(matching: pred) { reminders in
                let mapped = (reminders ?? []).map { r in
                    Item(id: r.calendarItemIdentifier, title: r.title ?? "",
                         due: r.dueDateComponents.flatMap { cal.date(from: $0) },
                         list: r.calendar?.title ?? "",
                         color: Color(nsColor: r.calendar?.color ?? .systemOrange),
                         hasTime: r.dueDateComponents?.hour != nil,
                         notes: r.notes?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                         repeats: Self.repeatText(r))
                }
                .sorted { ($0.due ?? .distantFuture) < ($1.due ?? .distantFuture) }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { withAnimation(.snappy(duration: 0.2)) { self.items = mapped } }
                }
            }
        }
    }

    /// Saves the draft and clears it. Returns false (and keeps the draft) if it couldn't be saved.
    @discardableResult
    func addDraft() -> Bool {
        let (t, due, hasTime) = draft.resolved
        guard draft.canAdd,
              let calendar = draft.listID.flatMap({ store.calendar(withIdentifier: $0) }) ?? store.defaultCalendarForNewReminders()
        else { return false }
        let notes = draft.notes.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let r = EKReminder(eventStore: store)
        r.title = t
        r.calendar = calendar
        r.notes = notes
        if let due {
            r.dueDateComponents = cal.dateComponents(hasTime ? [.year, .month, .day, .hour, .minute] : [.year, .month, .day], from: due)
            if hasTime { r.addAlarm(EKAlarm(absoluteDate: due)) }
        }
        if let f = draft.repeats.frequency { r.addRecurrenceRule(EKRecurrenceRule(recurrenceWith: f, interval: 1, end: nil)) }
        do {
            try store.save(r, commit: true)
            withAnimation(.snappy(duration: 0.22)) {
                items.append(Item(id: r.calendarItemIdentifier, title: t, due: due, list: calendar.title,
                                  color: Color(nsColor: calendar.color), hasTime: hasTime,
                                  notes: notes, repeats: Self.repeatText(r)))
                items.sort { ($0.due ?? .distantFuture) < ($1.due ?? .distantFuture) }
            }
            draft = Draft()
            return true
        } catch {
            NSLog("Reminder save failed: \(error)")
            return false
        }
    }

    /// "Zahnarzt morgen um 10" → ("Zahnarzt", tomorrow 10:00, true). Understands heute/morgen/übermorgen,
    /// weekdays and times like "10", "10:30", "10 Uhr".
    nonisolated static func parse(_ raw: String) -> (String, Date?, Bool) {
        var text = " " + raw.trimmingCharacters(in: .whitespaces) + " "
        var day: Date?
        var hour: Int?, minute = 0
        let today = cal.startOfDay(for: Date())
        func take(_ pattern: String) -> [String]? {
            guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
            let groups = (0..<m.numberOfRanges).map { i -> String in
                guard let r = Range(m.range(at: i), in: text) else { return "" }
                return String(text[r])
            }
            text = (text as NSString).replacingCharacters(in: m.range, with: " ")
            return groups
        }
        if take(#"\s(übermorgen)\s"#) != nil { day = cal.date(byAdding: .day, value: 2, to: today) }
        else if take(#"\s(morgen)\s"#) != nil { day = cal.date(byAdding: .day, value: 1, to: today) }
        else if take(#"\s(heute)\s"#) != nil { day = today }
        else {
            let names = ["sonntag", "montag", "dienstag", "mittwoch", "donnerstag", "freitag", "samstag"]
            if let g = take(#"\s(?:am\s)?(sonntag|montag|dienstag|mittwoch|donnerstag|freitag|samstag)\s"#),
               let idx = names.firstIndex(of: g[1].lowercased()) {
                var comps = DateComponents(); comps.weekday = idx + 1
                day = cal.nextDate(after: today, matching: comps, matchingPolicy: .nextTime)
            }
        }
        if let g = take(#"\s(?:um\s)?(\d{1,2})[:.](\d{2})(?:\s?uhr)?\s"#) ?? take(#"\s(?:um\s)?(\d{1,2})\s?uhr\s"#) ?? take(#"\sum\s(\d{1,2})\s"#) {
            if let h = Int(g[1]), h < 24 { hour = h; minute = g.count > 2 ? Int(g[2]) ?? 0 : 0 }
        }
        let title = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "  ", with: " ")
        guard day != nil || hour != nil else { return (raw.trimmingCharacters(in: .whitespaces), nil, false) }
        var date = day ?? today
        if let hour {
            date = cal.date(bySettingHour: hour, minute: minute, second: 0, of: date) ?? date
            if day == nil, date < Date() { date = cal.date(byAdding: .day, value: 1, to: date) ?? date }
        }
        return (title.isEmpty ? raw : title, date, hour != nil)
    }

    /// "Heute 10:00", "Morgen", "Mo., 22. Dez."
    nonisolated static func relative(_ d: Date, hasTime: Bool) -> String {
        let time = hasTime ? " " + d.formatted(date: .omitted, time: .shortened) : ""
        if cal.isDateInToday(d) { return "Heute" + time }
        if cal.isDateInTomorrow(d) { return "Morgen" + time }
        if cal.isDateInYesterday(d) { return "Gestern" + time }
        return d.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated)) + time
    }

    func isOverdue(_ i: Item) -> Bool {
        guard let d = i.due else { return false }
        return i.hasTime ? d < Date() : d < cal.startOfDay(for: Date())
    }

    /// Sections for the "Alle" filter.
    var sections: [(String, [Item])] {
        let list = filtered
        guard filter == .all else { return [("", list)] }
        let overdue = list.filter { isOverdue($0) }
        let today = list.filter { !isOverdue($0) && $0.due.map { cal.isDateInToday($0) } == true }
        let later = list.filter { !isOverdue($0) && $0.due.map { !cal.isDateInToday($0) } == true }
        let none = list.filter { $0.due == nil }
        return [("Überfällig", overdue), ("Heute", today), ("Demnächst", later), ("Ohne Datum", none)].filter { !$0.1.isEmpty }
    }

    func complete(_ item: Item) {
        guard let r = store.calendarItem(withIdentifier: item.id) as? EKReminder else { return }
        r.isCompleted = true
        try? store.save(r, commit: true)
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
        // Show the check briefly, then let the row leave.
        if let i = items.firstIndex(of: item) { withAnimation(.snappy(duration: 0.15)) { items[i].done = true } }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            MainActor.assumeIsolated {
                withAnimation(.snappy(duration: 0.25)) { self?.items.removeAll { $0.id == item.id } }
            }
        }
    }

    func delete(_ item: Item) {
        guard let r = store.calendarItem(withIdentifier: item.id) as? EKReminder else { return }
        try? store.remove(r, commit: true)
        withAnimation(.snappy(duration: 0.22)) { items.removeAll { $0.id == item.id } }
    }

    func openReminders() {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.reminders") {
            NSWorkspace.shared.openApplication(at: url, configuration: .init())
        }
    }
}

struct TasksPage: View {
    @ObservedObject var model: TasksModel
    /// nil hides the focus button.
    var onFocus: ((TasksModel.Item) -> Void)?
    @State private var showsOptions = false
    @FocusState private var focused: Bool

    var body: some View {
        Group {
            if !model.authorized {
                PermissionPrompt(symbol: "checklist", text: "Zugriff auf Erinnerungen erforderlich") { model.load() }
            } else {
                VStack(spacing: 8) {
                    if !showsOptions { filters.transition(.opacity) }
                    composer
                    if showsOptions {
                        TaskOptions(model: model, onAdd: add).transition(.opacity)
                    } else {
                        list
                    }
                }
            }
        }
        .onAppear { model.load() }
    }

    private var filters: some View {
        HStack(spacing: 5) {
            ForEach(TasksModel.Filter.allCases) { f in
                Button { withAnimation(.snappy(duration: 0.2)) { model.filter = f } } label: {
                    HStack(spacing: 4) {
                        Text(f.rawValue)
                        Text("\(model.count(f))")
                            .foregroundStyle(model.filter == f ? .white.opacity(Style.strong) : (f == .overdue && model.count(f) > 0 ? .red : .white.opacity(Style.dim)))
                            .contentTransition(.numericText())
                    }
                }
                .buttonStyle(ChipStyle(active: model.filter == f))
            }
            Spacer()
        }
    }

    private func add() {
        guard model.addDraft() else { return }
        withAnimation(.snappy(duration: 0.2)) { showsOptions = false }
    }

    private var composer: some View {
        let task = model.draft.resolved
        return HStack(spacing: 8) {
            Image(systemName: "plus.circle.fill").foregroundStyle(.orange)
            TextField("Neue Aufgabe … z. B. „Zahnarzt morgen um 10“", text: $model.draft.text)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .focused($focused)
                .onSubmit(add)
            if let due = task.due {
                // Live preview of the date, so the user trusts it before hitting return.
                Label(TasksModel.relative(due, hasTime: task.hasTime), systemImage: "calendar")
                    .font(.system(size: 10, weight: .semibold))
                    .padding(.horizontal, 7).frame(height: 20)
                    .background(.orange.opacity(0.2), in: Capsule())
                    .foregroundStyle(.orange)
                    .fixedSize()
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
            }
            Button {
                withAnimation(.snappy(duration: 0.2)) { showsOptions.toggle() }
                if showsOptions { focused = true }
            } label: {
                Image(systemName: showsOptions ? "chevron.up" : "calendar.badge.clock")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 26, height: 20)
                    .background(.white.opacity(Style.raised), in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(PressStyle())
            .foregroundStyle(.white.opacity(Style.strong))
            .help(showsOptions ? "Zuklappen" : "Datum, Uhrzeit, Wiederholung, Liste, Notiz")
        }
        .animation(.easeOut(duration: 0.15), value: task.due)
        .padding(.leading, 9).padding(.trailing, 5).frame(height: 30)
        .background(.white.opacity(focused ? Style.raised : Style.fill), in: RoundedRectangle(cornerRadius: Style.radiusM, style: .continuous))
    }

    @ViewBuilder
    private var list: some View {
        if model.filtered.isEmpty {
            VStack(spacing: 6) {
                Image(systemName: "checkmark.seal.fill").font(.system(size: 20)).foregroundStyle(.green)
                Text(model.filter == .all ? "Alles erledigt" : "Nichts in „\(model.filter.rawValue)“")
                    .font(.system(size: 11)).foregroundStyle(.white.opacity(Style.dim))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .transition(.opacity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3, pinnedViews: []) {
                    ForEach(model.sections, id: \.0) { section in
                        if !section.0.isEmpty {
                            Text(section.0)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(section.0 == "Überfällig" ? .red.opacity(0.8) : .white.opacity(Style.dim))
                                .padding(.leading, 8).padding(.top, 4)
                        }
                        ForEach(section.1) { item in
                            TaskRow(item: item, model: model, onFocus: onFocus)
                                .transition(.asymmetric(
                                    insertion: .opacity.combined(with: .offset(y: -6)),
                                    removal: .opacity.combined(with: .scale(scale: 0.97, anchor: .leading))))
                        }
                    }
                }
            }
            .scrollIndicators(.never)
            .mask(LinearGradient(stops: [.init(color: .black, location: 0.88), .init(color: .clear, location: 1)],
                                 startPoint: .top, endPoint: .bottom))
        }
    }
}

/// Date, time, repeat rule, list and notes for a new task. Inline instead of popovers and menus,
/// which would leave the notch's area and make it close.
private struct TaskOptions: View {
    @ObservedObject var model: TasksModel
    let onAdd: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 18) {
            MiniMonth(selected: model.draft.resolved.due) { day in
                let isPicked = model.draft.day.map { cal.isDate($0, inSameDayAs: day) } ?? false
                model.draft.day = isPicked ? nil : day // second click clears it
            }
            .frame(width: 210)
            VStack(alignment: .leading, spacing: 7) {
                row("Uhrzeit") {
                    TextField("--:--", text: $model.draft.time)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .multilineTextAlignment(.center)
                        .foregroundStyle(model.draft.timeInvalid ? .red : .white)
                        .frame(width: 48, height: 22)
                        .background(.white.opacity(Style.raised), in: Capsule())
                        .onSubmit(onAdd)
                    ForEach(["9:00", "12:00", "15:00", "18:00"], id: \.self) { t in
                        Button(t) { model.draft.time = model.draft.time == t ? "" : t }
                            .buttonStyle(ChipStyle(active: model.draft.time == t))
                    }
                }
                row("Wiederholen") {
                    SegmentedPicker(selection: $model.draft.repeats, options: TasksModel.Repeat.allCases) { $0.rawValue }
                }
                row("Liste") {
                    ScrollView(.horizontal) {
                        HStack(spacing: 5) {
                            ForEach(model.lists) { l in
                                Button { model.draft.listID = l.id } label: {
                                    HStack(spacing: 4) {
                                        Circle().fill(l.color).frame(width: 6, height: 6)
                                        Text(l.title)
                                    }
                                }
                                .buttonStyle(ChipStyle(active: (model.draft.listID ?? model.defaultListID) == l.id))
                            }
                        }
                    }
                    .scrollIndicators(.never)
                }
                row("Notiz") {
                    TextField("Optional", text: $model.draft.notes)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11))
                        .padding(.horizontal, 9).frame(height: 22)
                        .background(.white.opacity(Style.raised), in: Capsule())
                        .onSubmit(onAdd)
                }
                Spacer(minLength: 0)
                HStack(spacing: 6) {
                    Spacer()
                    Button("Zurücksetzen") {
                        model.draft = TasksModel.Draft(text: model.draft.text)
                    }
                    .buttonStyle(ChipStyle())
                    Button("Hinzufügen", action: onAdd)
                        .buttonStyle(ChipStyle(primary: true))
                        .disabled(!model.draft.canAdd)
                        .opacity(model.draft.canAdd ? 1 : 0.4)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func row<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        HStack(spacing: 5) {
            Text(title).font(.system(size: 10, weight: .semibold)).foregroundStyle(.white.opacity(Style.dim))
                .frame(width: 68, alignment: .leading)
            content()
        }
        .frame(height: 24)
    }
}

/// Small month calendar for picking a due date. Past days can't be picked.
private struct MiniMonth: View {
    let selected: Date?
    let onPick: (Date) -> Void
    @State private var month: Date

    init(selected: Date?, onPick: @escaping (Date) -> Void) {
        self.selected = selected
        self.onPick = onPick
        _month = State(initialValue: selected ?? Date())
    }

    var body: some View {
        let today = cal.startOfDay(for: Date())
        let days = grid
        VStack(spacing: 1) {
            HStack(spacing: 2) {
                Text(month.formatted(.dateTime.month(.wide).year())).font(.system(size: 11, weight: .semibold))
                    .padding(.leading, 8)
                Spacer()
                step("chevron.left", -1)
                step("chevron.right", 1)
            }
            .frame(height: 20)
            HStack(spacing: 0) {
                ForEach(0..<7, id: \.self) { i in
                    Text(cal.veryShortStandaloneWeekdaySymbols[(cal.firstWeekday - 1 + i) % 7])
                        .font(.system(size: 10, weight: .semibold)).foregroundStyle(.white.opacity(Style.dim))
                        .frame(maxWidth: .infinity)
                }
            }
            ForEach(0..<6, id: \.self) { week in
                HStack(spacing: 0) {
                    ForEach(days[(week * 7)..<(week * 7 + 7)], id: \.self) { day in
                        cell(day, today: today)
                    }
                }
            }
        }
        .onChange(of: selected) { _, new in if let new { month = new } }
    }

    private func cell(_ day: Date, today: Date) -> some View {
        let isSelected = selected.map { cal.isDate($0, inSameDayAs: day) } ?? false
        let isToday = day == today
        let enabled = day >= today
        let inMonth = cal.isDate(day, equalTo: month, toGranularity: .month)
        return Button { onPick(day) } label: {
            Text("\(cal.component(.day, from: day))")
                .font(.system(size: 11, weight: isToday || isSelected ? .bold : .regular).monospacedDigit())
                .foregroundStyle(isSelected ? .black : (isToday ? .orange : .white.opacity(!enabled ? Style.selected : inMonth ? 1 : Style.dim)))
                .frame(width: 20, height: 20)
                .background { if isSelected { Circle().fill(.white) } }
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }

    private func step(_ symbol: String, _ months: Int) -> some View {
        Button { month = cal.date(byAdding: .month, value: months, to: month) ?? month } label: {
            Image(systemName: symbol).font(.system(size: 10, weight: .bold))
                .frame(width: 20, height: 20).background(.white.opacity(Style.fill), in: Circle())
        }
        .buttonStyle(PressStyle())
    }

    private var grid: [Date] {
        let first = cal.dateInterval(of: .month, for: month)?.start ?? month
        let offset = (cal.component(.weekday, from: first) - cal.firstWeekday + 7) % 7
        return (0..<42).map { cal.date(byAdding: .day, value: $0 - offset, to: first) ?? first }
    }
}

private struct TaskRow: View {
    let item: TasksModel.Item
    @ObservedObject var model: TasksModel
    var onFocus: ((TasksModel.Item) -> Void)?
    @State private var hover = false
    @State private var open = false

    var body: some View {
        HStack(alignment: open ? .top : .center, spacing: 10) {
            Button { model.complete(item) } label: {
                Image(systemName: item.done ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 15))
                    .foregroundStyle(item.done ? .green : item.color)
                    .contentTransition(.symbolEffect(.replace))
                    .symbolEffect(.bounce, value: item.done)
                    .frame(width: 22, height: 22).contentShape(Circle())
            }
            .buttonStyle(PressStyle())
            VStack(alignment: .leading, spacing: 1) {
                Text(item.title).font(.system(size: 12, weight: .medium))
                    .lineLimit(open ? nil : 1)
                    .fixedSize(horizontal: false, vertical: open)
                    .strikethrough(item.done, color: .white.opacity(Style.dim))
                    .foregroundStyle(item.done ? .white.opacity(Style.dim) : .white)
                HStack(spacing: 5) {
                    if let due = item.due {
                        Label(TasksModel.relative(due, hasTime: item.hasTime), systemImage: item.hasTime ? "clock" : "calendar")
                            .labelStyle(TightLabel())
                            .foregroundStyle(model.isOverdue(item) ? .red : .white.opacity(Style.dim))
                    }
                    Circle().fill(item.color).frame(width: 5, height: 5)
                    Text(item.list).foregroundStyle(.white.opacity(Style.dim))
                    if item.repeats != nil && !open {
                        Image(systemName: "repeat").font(.system(size: 10)).foregroundStyle(.white.opacity(Style.dim))
                    }
                    if item.notes != nil && !open {
                        Image(systemName: "note.text").font(.system(size: 10)).foregroundStyle(.white.opacity(Style.dim))
                    }
                }
                .font(.system(size: 10))
                if open { details.transition(.opacity.combined(with: .move(edge: .top))) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            // Click a task to open it: full title, date, repeat rule and notes.
            .onTapGesture { withAnimation(.snappy(duration: 0.2)) { open.toggle() } }
            .help(open ? "Zuklappen" : "Details anzeigen")
            // Actions keep their space and only fade, so hovering never reflows the row.
            HStack(spacing: 4) {
                if let onFocus { action("scope", "Fokussieren") { onFocus(item) } }
                action("trash", "Löschen") { model.delete(item) }
            }
            .opacity(hover ? 1 : 0)
            .allowsHitTesting(hover)
        }
        .padding(.horizontal, 6).padding(.vertical, 4)
        .background(hover ? .white.opacity(Style.raised) : .white.opacity(Style.fill), in: RoundedRectangle(cornerRadius: Style.radiusM, style: .continuous))
        .contentShape(Rectangle())
        .onHover { h in withAnimation(.easeOut(duration: 0.1)) { hover = h } }
    }

    /// Shown when a task is clicked open: full due date, repeat rule and notes.
    private var details: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let due = item.due {
                detail("calendar", due.formatted(item.hasTime
                    ? .dateTime.weekday(.wide).day().month(.wide).year().hour().minute()
                    : .dateTime.weekday(.wide).day().month(.wide).year()))
            }
            if let rep = item.repeats { detail("repeat", rep) }
            if let notes = item.notes {
                Text(notes).font(.system(size: 11)).foregroundStyle(.white.opacity(Style.strong))
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .padding(.top, 2)
            }
            if item.due == nil && item.repeats == nil && item.notes == nil {
                Text("Keine Notizen").font(.system(size: 10)).foregroundStyle(.white.opacity(Style.dim))
            }
        }
        .padding(.top, 5)
    }

    private func detail(_ symbol: String, _ text: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 10)).frame(width: 12)
            Text(text)
        }
        .font(.system(size: 11)).foregroundStyle(.white.opacity(Style.dim))
    }

    private func action(_ symbol: String, _ help: String, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            Image(systemName: symbol).font(.system(size: 11, weight: .semibold))
                .frame(width: 24, height: 24)
                .background(.white.opacity(Style.fill), in: Circle())
        }
        .buttonStyle(PressStyle())
        .foregroundStyle(.white.opacity(Style.strong))
        .help(help)
    }
}

private struct TightLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) { configuration.icon.font(.system(size: 10)); configuration.title }
    }
}

// MARK: - Shared controls

struct PermissionPrompt: View {
    let symbol: String
    let text: String
    let action: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 26)).foregroundStyle(.white.opacity(Style.dim))
            Text(text).font(.system(size: 12)).foregroundStyle(.white.opacity(Style.strong))
            Button("Zugriff erlauben", action: action).buttonStyle(ChipStyle(primary: true))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct ChipStyle: ButtonStyle {
    /// The chosen one of several.
    var active = false
    /// The main action of a page.
    var primary = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 10, weight: .semibold))
            .padding(.horizontal, 9).frame(height: 22)
            .foregroundStyle(primary ? .black : .white.opacity(active ? 1 : Style.strong))
            .background(primary ? Color.white : .white.opacity(active ? Style.selected : Style.fill), in: Capsule())
            .scaleEffect(configuration.isPressed ? 0.95 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

struct SegmentedPicker<T: Hashable & Identifiable>: View {
    @Binding var selection: T
    let options: [T]
    let label: (T) -> String
    @Namespace private var ns

    init(selection: Binding<T>, options: [T], label: @escaping (T) -> String) {
        _selection = selection; self.options = options; self.label = label
    }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options) { o in
                let active = o == selection
                Button { withAnimation(.snappy(duration: 0.22)) { selection = o } } label: {
                    Text(label(o))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white.opacity(active ? 1 : Style.dim))
                        .padding(.horizontal, 9).frame(height: 20)
                        .background {
                            if active { Capsule().fill(.white.opacity(Style.selected)).matchedGeometryEffect(id: "seg", in: ns) }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(.white.opacity(Style.fill), in: Capsule())
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
