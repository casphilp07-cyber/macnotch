import SwiftUI
import AppKit

// MARK: - Model

enum FocusPhase: String, CaseIterable, Identifiable {
    case work, shortBreak, longBreak, quick
    var id: String { rawValue }

    var title: String {
        switch self {
        case .work: "Arbeit"
        case .shortBreak: "Kurze Pause"
        case .longBreak: "Lange Pause"
        case .quick: "Schnell-Timer"
        }
    }
    var symbol: String {
        switch self {
        case .work: "briefcase.fill"
        case .shortBreak: "cup.and.saucer.fill"
        case .longBreak: "sofa.fill"
        case .quick: "timer"
        }
    }
    var color: Color {
        switch self {
        case .work: .orange
        case .shortBreak: .green
        case .longBreak: .teal
        case .quick: .blue
        }
    }
    var defaultMinutes: Int {
        switch self {
        case .work: 25
        case .shortBreak: 5
        case .longBreak: 15
        case .quick: 5
        }
    }
}

/// What the current focus session is for: a calendar event or a reminder.
struct FocusTarget: Equatable, Codable {
    var id: String
    var title: String
    var subtitle: String
    var isEvent: Bool
}

/// One block of a planned day: focus (learning, work …) or a break.
struct PlanBlock: Identifiable, Codable, Equatable {
    var id = UUID()
    var isBreak: Bool
    var minutes: Int
    var title: String
}

/// Pomodoro-style focus timer: work → short break, every 4th break is long.
@MainActor
final class TimerModel: ObservableObject {
    @Published var phase: FocusPhase = .work
    @Published var total = 0
    @Published var remaining = 0
    @Published var isRunning = false
    @Published private(set) var minutes: [FocusPhase: Int]
    @Published private(set) var sessionsToday: Int
    @Published var autoStartNext = UserDefaults.standard.object(forKey: "focusAutoStart") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoStartNext, forKey: "focusAutoStart") }
    }

    @Published var target: FocusTarget? = {
        guard let d = UserDefaults.standard.data(forKey: "focusTarget") else { return nil }
        return try? JSONDecoder().decode(FocusTarget.self, from: d)
    }() {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(target), forKey: "focusTarget") }
    }

    /// Focused minutes per day ("yyyy-MM-dd" → minutes).
    @Published private(set) var history: [String: Int] =
        UserDefaults.standard.dictionary(forKey: "focusHistory") as? [String: Int] ?? [:]

    /// Turn on "Nicht stören" during work phases via two user shortcuts.
    @Published var linkDND = UserDefaults.standard.bool(forKey: "focusLinkDND") {
        didSet {
            UserDefaults.standard.set(linkDND, forKey: "focusLinkDND")
            if !linkDND { DoNotDisturb.set(false) } else if isRunning && phase == .work { DoNotDisturb.set(true) }
        }
    }

    /// Last 7 days, oldest first.
    var week: [(day: Date, minutes: Int)] {
        let today = cal.startOfDay(for: Date())
        return (0..<7).reversed().compactMap { back in
            guard let d = cal.date(byAdding: .day, value: -back, to: today) else { return nil }
            return (d, history[Self.key(d)] ?? 0)
        }
    }

    private func record(seconds: Int) {
        guard seconds >= 60 else { return }
        let k = Self.key(Date())
        history[k, default: 0] += seconds / 60
        // Keep ~2 months.
        if history.count > 60, let oldest = history.keys.sorted().first { history[oldest] = nil }
        UserDefaults.standard.set(history, forKey: "focusHistory")
    }

    /// Local calendar day. The plain `.iso8601` style uses GMT, which put local midnight on the day before.
    static func key(_ d: Date) -> String { d.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day()) }

    // MARK: Day plan

    @Published var plan: [PlanBlock] = {
        guard let d = UserDefaults.standard.data(forKey: "focusPlan"),
              let p = try? JSONDecoder().decode([PlanBlock].self, from: d) else { return [] }
        return p
    }() {
        didSet {
            UserDefaults.standard.set(try? JSONEncoder().encode(plan), forKey: "focusPlan")
            // Edited while running: stay on the same block, or stop if that block is gone.
            guard let i = planIndex, i < oldValue.count else { return }
            if let j = plan.firstIndex(where: { $0.id == oldValue[i].id }) {
                if j != i { planIndex = j }
            } else { stopPlan() }
        }
    }
    @Published private(set) var planIndex: Int?
    @Published var planning = false
    var currentBlock: PlanBlock? { planIndex.flatMap { $0 < plan.count ? plan[$0] : nil } }
    /// Called when the whole plan is done.
    var onPlanFinished: (() -> Void)?

    func startPlan() {
        guard !plan.isEmpty else { return }
        cancel()
        planIndex = 0
        planning = false
        runBlock(0)
    }

    func stopPlan() {
        planIndex = nil
        cancel()
        phase = .work
    }

    private func runBlock(_ i: Int) {
        let b = plan[i]
        phase = b.isBreak ? .shortBreak : .work
        total = b.minutes * 60
        remaining = total
        resume()
    }

    /// Start/end of every remaining block from now on (current one uses the live countdown).
    func schedule(from start: Date = Date()) -> [(block: PlanBlock, start: Date, end: Date)] {
        var out: [(PlanBlock, Date, Date)] = []
        var t = start
        let first = planIndex ?? 0
        guard first < plan.count else { return [] }
        for i in first..<plan.count {
            let b = plan[i]
            let begin: Date, end: Date
            if i == planIndex, isActive {
                begin = Date().addingTimeInterval(-Double(total - remaining))
                end = Date().addingTimeInterval(Double(remaining))
            } else {
                begin = t; end = t.addingTimeInterval(Double(b.minutes * 60))
            }
            out.append((b, begin, end)); t = end
        }
        return out.map { (block: $0.0, start: $0.1, end: $0.2) }
    }

    static func presets() -> [(String, Int, Int, String)] {
        [("Lernen 90/5", 90, 5, "Lernen"), ("Pomodoro 25/5", 25, 5, "Arbeit"), ("Deep Work 50/10", 50, 10, "Deep Work")]
    }

    func applyPreset(focus: Int, pause: Int, title: String, rounds: Int) {
        var blocks: [PlanBlock] = []
        for r in 0..<rounds {
            blocks.append(PlanBlock(isBreak: false, minutes: focus, title: title))
            if r < rounds - 1 { blocks.append(PlanBlock(isBreak: true, minutes: pause, title: "Pause")) }
        }
        plan = blocks
    }

    /// (finished phase, next phase)
    var onFinish: ((FocusPhase, FocusPhase?) -> Void)?
    private var ticker: Timer?
    private var endDate: Date?

    init() {
        var m: [FocusPhase: Int] = [:]
        for p in FocusPhase.allCases {
            let v = UserDefaults.standard.integer(forKey: "focusMinutes.\(p.rawValue)")
            m[p] = v > 0 ? v : p.defaultMinutes
        }
        minutes = m
        let day = UserDefaults.standard.string(forKey: "focusDay")
        sessionsToday = day == Self.todayKey ? UserDefaults.standard.integer(forKey: "focusSessions") : 0
        // The app runs for days: start counting again at midnight.
        NotificationCenter.default.addObserver(forName: .NSCalendarDayChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.sessionsToday = 0 }
        }
    }

    var isActive: Bool { remaining > 0 }
    var progress: Double { total > 0 ? Double(remaining) / Double(total) : 0 }
    var remainingText: String { Self.format(remaining) }
    func minutes(for p: FocusPhase) -> Int { minutes[p] ?? p.defaultMinutes }

    static func format(_ s: Int) -> String {
        let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
    }

    func setMinutes(_ value: Int, for p: FocusPhase) {
        minutes[p] = min(180, max(1, value))
        UserDefaults.standard.set(minutes[p], forKey: "focusMinutes.\(p.rawValue)")
    }

    func select(_ p: FocusPhase) {
        guard !isRunning else { return }
        phase = p
        total = 0; remaining = 0
    }

    func start(_ p: FocusPhase? = nil) {
        if let p { phase = p }
        total = minutes(for: phase) * 60
        remaining = total
        resume()
    }

    func toggle() {
        if isRunning { pause() } else if isActive { resume() } else { start() }
    }

    func resume() {
        isRunning = true
        if linkDND && phase == .work { DoNotDisturb.set(true) }
        endDate = Date().addingTimeInterval(TimeInterval(remaining))
        ticker?.invalidate()
        // Ticks against a wall-clock end date so sleep or a busy main thread never drifts the timer.
        ticker = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    func pause() {
        isRunning = false
        if linkDND { DoNotDisturb.set(false) }
        ticker?.invalidate()
        endDate = nil
    }

    func cancel() { pause(); remaining = 0; total = 0 }
    func reset() {
        let wasRunning = isRunning
        pause()
        remaining = total > 0 ? total : minutes(for: phase) * 60
        total = remaining
        if wasRunning { resume() }
    }
    func skip() {
        guard isActive else { return } // nothing running: don't count a session
        finish(playSound: false)
    }

    private func tick() {
        guard let endDate else { return }
        let left = Int(ceil(endDate.timeIntervalSinceNow))
        if left != remaining { remaining = max(0, left) }
        if left <= 0 { finish(playSound: true) }
    }

    func finish(playSound: Bool = true) {
        let done = phase
        if done == .work { record(seconds: total - remaining) }
        if let i = planIndex {
            cancel()
            if done == .work { countSession() }
            if i + 1 < plan.count {
                planIndex = i + 1
                runBlock(i + 1)
                if playSound { onFinish?(done, phase) }
            } else {
                planIndex = nil
                phase = .work
                if playSound { onPlanFinished?() }
            }
            return
        }
        cancel()
        var next: FocusPhase?
        switch done {
        case .work:
            countSession()
            next = sessionsToday % 4 == 0 ? .longBreak : .shortBreak
        case .shortBreak, .longBreak: next = .work
        case .quick: next = nil
        }
        if let next {
            phase = next
            if autoStartNext { start(next) }
        }
        if playSound { onFinish?(done, next) }
    }

    private func countSession() {
        if UserDefaults.standard.string(forKey: "focusDay") != Self.todayKey { sessionsToday = 0 }
        sessionsToday += 1
        UserDefaults.standard.set(Self.todayKey, forKey: "focusDay")
        UserDefaults.standard.set(sessionsToday, forKey: "focusSessions")
    }

    private static var todayKey: String { key(Date()) }
}

// MARK: - Do Not Disturb (via Shortcuts — macOS has no public API for Focus)

@MainActor
enum DoNotDisturb {
    static let onName = "MacNotch Fokus an"
    static let offName = "MacNotch Fokus aus"
    private static var current: Bool?

    static func set(_ on: Bool) {
        guard current != on else { return }
        current = on
        run(["run", on ? onName : offName])
    }

    /// Both shortcuts exist?
    static func available() -> Bool {
        let out = run(["list"], wait: true) ?? ""
        let names = Set(out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) })
        return names.contains(onName) && names.contains(offName)
    }

    @discardableResult
    private static func run(_ args: [String], wait: Bool = false) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        guard wait else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(data: data, encoding: .utf8)
    }

    /// Explains the one-time setup; returns true if the shortcuts are there.
    static func ensureSetup() -> Bool {
        if available() { return true }
        AppState.shared.collapse()
        let a = NSAlert()
        a.messageText = "„Nicht stören“ koppeln"
        a.informativeText = """
        macOS lässt Apps den Fokus nur über Kurzbefehle schalten. Einmalig in der Kurzbefehle-App anlegen:

        1. Neuer Kurzbefehl „\(onName)“ → Aktion „Fokus festlegen“ → Nicht stören · Ein
        2. Neuer Kurzbefehl „\(offName)“ → Aktion „Fokus festlegen“ → Nicht stören · Aus

        Danach den Schalter erneut aktivieren.
        """
        a.addButton(withTitle: "Kurzbefehle öffnen")
        a.addButton(withTitle: "Abbrechen")
        a.window.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        NSApp.activate(ignoringOtherApps: true)
        if a.runModal() == .alertFirstButtonReturn,
           let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.shortcuts") {
            NSWorkspace.shared.openApplication(at: url, configuration: .init())
        }
        return false
    }
}

// MARK: - Page

/// Three columns like a real focus tool: ring + target · phases · what to focus on.
struct TimerPage: View {
    @ObservedObject var timer: TimerModel
    @ObservedObject var calendar: CalendarModel
    @ObservedObject var tasks: TasksModel

    var body: some View {
        ZStack {
            if timer.planning {
                PlanEditor(timer: timer, calendar: calendar)
                    .transition(.blurFade)
            } else {
                HStack(spacing: 14) {
                    ringColumn.frame(width: 168)
                    divider
                    Group {
                        if timer.planIndex != nil { PlanProgress(timer: timer) } else { phaseColumn }
                    }
                    .frame(width: 194)
                    divider
                    FocusTargetList(timer: timer, calendar: calendar, tasks: tasks)
                }
                .transition(.blurFade)
            }
        }
        .animation(.easeOut(duration: 0.2), value: timer.planning)
        .onAppear {
            if calendar.authorized { calendar.load() }
            if tasks.authorized { tasks.load() }
        }
    }

    private var divider: some View {
        Rectangle().fill(.white.opacity(0.08)).frame(width: 1).padding(.vertical, 6)
    }

    // MARK: Ring column

    private var status: (String, Color) {
        if timer.isRunning { return (timer.phase == .work ? "Fokus läuft" : "Pause läuft", .green) }
        if timer.isActive { return ("Pausiert", .yellow) }
        return ("Bereit", .white.opacity(0.5))
    }

    private var ringColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: timer.phase.symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(timer.phase.color)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 0) {
                    Text(timer.currentBlock?.title ?? timer.phase.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    Text(timer.planIndex.map { "Block \($0 + 1)/\(timer.plan.count) · " + status.0 } ?? status.0).font(.system(size: 10, weight: .medium)).foregroundStyle(status.1)
                        .contentTransition(.opacity)
                }
            }

            Spacer(minLength: 4)
            HStack(spacing: 0) {
                round("arrow.counterclockwise") { timer.reset() }.opacity(timer.isActive ? 1 : 0.3)
                Spacer(minLength: 0)
                Button { timer.toggle() } label: {
                    FocusRing(fraction: timer.isActive ? timer.progress : 1, color: timer.phase.color,
                              dimmed: !timer.isActive) {
                        VStack(spacing: 3) {
                            Text(timer.isActive ? timer.remainingText : TimerModel.format(timer.minutes(for: timer.phase) * 60))
                                .font(.system(size: 21, weight: .semibold).monospacedDigit())
                                .contentTransition(.numericText(countsDown: true))
                                .animation(.snappy(duration: 0.25), value: timer.remaining)
                            Image(systemName: timer.isRunning ? "pause.fill" : "play.fill")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.white.opacity(0.55))
                                .contentTransition(.symbolEffect(.replace))
                        }
                    }
                    .frame(width: 104, height: 104)
                    .contentShape(Circle())
                }
                .buttonStyle(PressStyle())
                .onScrollWheel { d in
                    guard !timer.isActive else { return }
                    timer.setMinutes(timer.minutes(for: timer.phase) + (d > 0 ? 1 : -1), for: timer.phase)
                }
                Spacer(minLength: 0)
                round("forward.end.fill") { timer.skip() }.opacity(timer.isActive ? 1 : 0.3)
            }
            Spacer(minLength: 4)

            targetSummary
        }
    }

    private var targetSummary: some View {
        HStack(spacing: 8) {
            Image(systemName: timer.target == nil ? "scope" : (timer.target!.isEvent ? "calendar" : "checklist"))
                .font(.system(size: 13)).foregroundStyle(.white.opacity(timer.target == nil ? 0.4 : 0.8))
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 0) {
                Text(timer.target?.title ?? "Kein Fokus-Ziel")
                    .font(.system(size: 11, weight: .semibold)).lineLimit(1)
                Text(timer.target?.subtitle ?? "Termin oder Aufgabe wählen")
                    .font(.system(size: 10)).foregroundStyle(.white.opacity(0.45)).lineLimit(1)
            }
        }
        .id(timer.target?.id ?? "none")
        .transition(.opacity)
    }

    private func round(_ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .bold))
                .frame(width: 30, height: 30)
                .background(.white.opacity(0.1), in: Circle())
        }
        .buttonStyle(PressStyle())
    }

    // MARK: Phase column

    private var phaseColumn: some View {
        VStack(spacing: 2) {
            ForEach(FocusPhase.allCases) { p in PhaseRow(phase: p, timer: timer) }
            Spacer(minLength: 4)
            WeekChart(week: timer.week, color: FocusPhase.work.color).padding(.horizontal, 8)
            Spacer(minLength: 4)
            toggle("Nicht stören koppeln", isOn: Binding(
                get: { timer.linkDND },
                set: { on in if !on || DoNotDisturb.ensureSetup() { timer.linkDND = on } }))
            toggle("Automatisch weiter", isOn: $timer.autoStartNext)
        }
    }

    private func toggle(_ title: String, isOn: Binding<Bool>) -> some View {
        HStack {
            Text(title)
            Spacer()
            Toggle("", isOn: isOn).labelsHidden().toggleStyle(.switch).controlSize(.mini)
        }
        .font(.system(size: 10, weight: .medium))
        .foregroundStyle(.white.opacity(0.5))
        .padding(.horizontal, 8)
    }
}

/// Focused minutes of the last 7 days.
struct WeekChart: View {
    let week: [(day: Date, minutes: Int)]
    let color: Color

    var body: some View {
        let maxM = max(week.map(\.minutes).max() ?? 0, 25)
        let total = week.map(\.minutes).reduce(0, +)
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Diese Woche").foregroundStyle(.white.opacity(0.5))
                Spacer()
                Text(total >= 60 ? "\(total / 60) h \(total % 60) min" : "\(total) min")
                    .foregroundStyle(.white.opacity(0.8)).monospacedDigit()
            }
            .font(.system(size: 10, weight: .medium))
            HStack(alignment: .bottom, spacing: 5) {
                ForEach(week, id: \.day) { d in
                    let today = cal.isDateInToday(d.day)
                    VStack(spacing: 2) {
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(d.minutes > 0 ? color.opacity(today ? 1 : 0.55) : .white.opacity(0.1))
                            .frame(height: max(3, 22 * CGFloat(d.minutes) / CGFloat(maxM)))
                            .frame(height: 22, alignment: .bottom)
                        Text(String(d.day.formatted(.dateTime.weekday(.narrow))))
                            .font(.system(size: 8, weight: today ? .bold : .medium))
                            .foregroundStyle(.white.opacity(today ? 0.9 : 0.4))
                    }
                    .frame(maxWidth: .infinity)
                    .help("\(d.minutes) min")
                }
            }
        }
    }
}

/// Clock-face ring: minute ticks, a progress arc and a knob at its end.
struct FocusRing<Center: View>: View {
    let fraction: Double
    let color: Color
    var dimmed = false
    @ViewBuilder var center: Center

    var body: some View {
        GeometryReader { g in
            let size = min(g.size.width, g.size.height)
            let r = size / 2
            ZStack {
                Canvas { ctx, sz in
                    let c = CGPoint(x: sz.width / 2, y: sz.height / 2)
                    for i in 0..<60 {
                        let major = i % 5 == 0
                        let a = Double(i) / 60 * 2 * .pi - .pi / 2
                        let r0 = r - 9, r1 = r0 - (major ? 6 : 3.5)
                        var p = Path()
                        p.move(to: CGPoint(x: c.x + cos(a) * r0, y: c.y + sin(a) * r0))
                        p.addLine(to: CGPoint(x: c.x + cos(a) * r1, y: c.y + sin(a) * r1))
                        ctx.stroke(p, with: .color(.white.opacity(major ? 0.35 : 0.14)), lineWidth: major ? 1.5 : 1)
                    }
                }
                Circle().stroke(.white.opacity(0.08), lineWidth: 4).padding(2)
                Circle()
                    .trim(from: 0, to: fraction)
                    .stroke(color.opacity(dimmed ? 0.5 : 1), style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .padding(2)
                Circle().fill(.white).frame(width: 9, height: 9)
                    .shadow(color: .black.opacity(0.4), radius: 2)
                    .offset(y: -(r - 4))
                    .rotationEffect(.degrees(360 * fraction))
                    .opacity(fraction > 0.001 ? 1 : 0)
                center
            }
            .frame(width: size, height: size)
            .animation(.linear(duration: 0.25), value: fraction)
        }
    }
}

private struct PhaseRow: View {
    let phase: FocusPhase
    @ObservedObject var timer: TimerModel
    @State private var hover = false

    var body: some View {
        let selected = timer.phase == phase
        let editable = !(selected && timer.isActive)
        Button {
            guard !(timer.isRunning && selected) else { return }
            withAnimation(.snappy(duration: 0.2)) {
                if timer.isRunning { timer.cancel() }
                timer.select(phase)
            }
        } label: {
            HStack(spacing: 9) {
                Image(systemName: phase.symbol)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(selected ? phase.color : .white.opacity(0.6))
                    .frame(width: 16)
                Text(phase.title)
                    .font(.system(size: 12, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? phase.color : .white)
                    .lineLimit(1).layoutPriority(1)
                Spacer(minLength: 4)
                // On hover the minutes turn into a stepper in place: the title never loses width.
                HStack(spacing: 4) {
                    if hover && editable {
                        stepper("minus") { timer.setMinutes(timer.minutes(for: phase) - (phase == .work ? 5 : 1), for: phase) }
                            .transition(.opacity)
                    }
                    Text("\(timer.minutes(for: phase))m")
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.6))
                        .contentTransition(.numericText())
                        .fixedSize()
                    if hover && editable {
                        stepper("plus") { timer.setMinutes(timer.minutes(for: phase) + (phase == .work ? 5 : 1), for: phase) }
                            .transition(.opacity)
                    }
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 27)
            .background(selected ? phase.color.opacity(0.14) : (hover ? .white.opacity(0.06) : .clear),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(RowPressStyle())
        .onHover { h in withAnimation(.easeOut(duration: 0.1)) { hover = h } }
    }

    private func stepper(_ s: String, _ action: @escaping () -> Void) -> some View {
        Button(action: { withAnimation(.snappy(duration: 0.15)) { action() } }) {
            Image(systemName: s).font(.system(size: 8, weight: .heavy))
                .frame(width: 16, height: 16).background(.white.opacity(0.12), in: Circle())
        }
        .buttonStyle(PressStyle())
    }
}

/// Pick what the timer is for: upcoming events today and open reminders.
struct FocusTargetList: View {
    @ObservedObject var timer: TimerModel
    @ObservedObject var calendar: CalendarModel
    @ObservedObject var tasks: TasksModel

    private var candidates: [FocusTarget] {
        let now = Date()
        let events = calendar.events(on: now).filter { !$0.allDay && $0.end > now }.prefix(4).map {
            FocusTarget(id: "e-" + $0.id, title: $0.title,
                        subtitle: "Termin · \($0.start.formatted(date: .omitted, time: .shortened))–\($0.end.formatted(date: .omitted, time: .shortened))", isEvent: true)
        }
        let todos = tasks.items.filter { !$0.done }.prefix(6).map {
            FocusTarget(id: "t-" + $0.id, title: $0.title,
                        subtitle: "Aufgabe" + ($0.due.map { " · " + TasksModel.relative($0, hasTime: true) } ?? ""), isEvent: false)
        }
        var list = Array(events) + Array(todos)
        // A chosen target stays visible even if it's no longer in today's lists.
        if let t = timer.target, !list.contains(where: { $0.id == t.id }) { list.insert(t, at: 0) }
        return list
    }

    @State private var expanded: String?
    @State private var draft = ""
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Fokus-Ziel").font(.system(size: 12, weight: .semibold))
            // Own target: type what you're working on, return sets it.
            HStack(spacing: 6) {
                Image(systemName: "plus.circle.fill").font(.system(size: 12)).foregroundStyle(timer.phase.color)
                TextField("Eigenes Ziel …", text: $draft)
                    .textFieldStyle(.plain).font(.system(size: 11))
                    .focused($fieldFocused)
                    .onSubmit(addCustom)
            }
            .padding(.horizontal, 8).frame(height: 26)
            .background(.white.opacity(fieldFocused ? 0.1 : 0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            if candidates.isEmpty {
                Text(calendar.authorized || tasks.authorized ? "Nichts geplant" : "Kalender/Erinnerungen erlauben")
                    .font(.system(size: 11)).foregroundStyle(.white.opacity(0.4))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(candidates, id: \.id) { c in row(c) }
                    }
                }
                .scrollIndicators(.never)
                .mask(LinearGradient(stops: [.init(color: .black, location: 0.85), .init(color: .clear, location: 1)],
                                     startPoint: .top, endPoint: .bottom))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func addCustom() {
        let t = draft.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return }
        withAnimation(.snappy(duration: 0.2)) {
            timer.target = FocusTarget(id: "c-" + UUID().uuidString, title: t, subtitle: "Eigenes Ziel", isEvent: false)
        }
        draft = ""
    }

    private func row(_ c: FocusTarget) -> some View {
        let selected = timer.target?.id == c.id
        let open = expanded == c.id
        let symbol = c.isEvent ? "calendar" : (c.id.hasPrefix("c-") ? "scope" : "checklist")
        return HStack(alignment: open ? .top : .center, spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 12)).foregroundStyle(c.isEvent ? .red : .orange).frame(width: 16)
                .padding(.top, open ? 1 : 0)
            VStack(alignment: .leading, spacing: 0) {
                Text(c.title).font(.system(size: 11, weight: .semibold))
                    .lineLimit(open ? nil : 1)
                    .fixedSize(horizontal: false, vertical: open)
                Text(c.subtitle).font(.system(size: 9.5)).foregroundStyle(.white.opacity(0.45)).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture { withAnimation(.snappy(duration: 0.2)) { expanded = open ? nil : c.id } }
            .help(c.title)
            Button {
                withAnimation(.snappy(duration: 0.2)) { timer.target = selected ? nil : c }
            } label: {
                if selected { Label("Gewählt", systemImage: "checkmark").labelStyle(.titleAndIcon) } else { Text("Wählen") }
            }
            .buttonStyle(ChipStyle(active: selected))
            .help(selected ? "Abwählen" : "Als Fokus-Ziel wählen")
        }
        .padding(.horizontal, 7).padding(.vertical, 5)
        .background(selected ? .white.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }
}

/// Subtle press for full-width rows (buttons use 0.95; rows are larger, so less).
struct RowPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}


// MARK: - Day plan views

/// Live list of the running plan (replaces the phase list while a plan runs).
struct PlanProgress: View {
    @ObservedObject var timer: TimerModel

    var body: some View {
        let items = timer.schedule()
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Tagesplan").font(.system(size: 11, weight: .semibold))
                Spacer()
                Button("Beenden") { withAnimation(.snappy(duration: 0.2)) { timer.stopPlan() } }
                    .buttonStyle(ChipStyle())
            }
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(Array(items.enumerated()), id: \.element.block.id) { i, it in
                        HStack(spacing: 8) {
                            Image(systemName: it.block.isBreak ? "cup.and.saucer.fill" : "book.fill")
                                .font(.system(size: 10)).frame(width: 14)
                                .foregroundStyle(it.block.isBreak ? .green : .orange)
                            Text(it.block.title).font(.system(size: 11, weight: i == 0 ? .semibold : .regular)).lineLimit(1)
                            Spacer(minLength: 4)
                            Text(it.start.formatted(date: .omitted, time: .shortened))
                                .font(.system(size: 10).monospacedDigit()).foregroundStyle(.white.opacity(0.5))
                        }
                        .padding(.horizontal, 7).frame(height: 24)
                        .background(i == 0 ? .white.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .opacity(i == 0 ? 1 : 0.75)
                    }
                }
            }
            .scrollIndicators(.never)
            if let end = items.last?.end {
                Text("Fertig um \(end.formatted(date: .omitted, time: .shortened))")
                    .font(.system(size: 10, weight: .medium)).foregroundStyle(.white.opacity(0.5))
            }
        }
    }
}

/// Plan a learning/work period: blocks of focus and breaks, presets, live end time, calendar export.
struct PlanEditor: View {
    @ObservedObject var timer: TimerModel
    @ObservedObject var calendar: CalendarModel
    @State private var rounds = 3
    @State private var startOffset = 0 // minutes from now, in 15-min steps
    @State private var exported = false

    private var startDate: Date {
        let now = Date()
        guard startOffset > 0 else { return now }
        // Round to the next quarter hour, then add the offset.
        let m = cal.component(.minute, from: now)
        let base = cal.date(byAdding: .minute, value: (15 - m % 15) % 15, to: now) ?? now
        return cal.date(byAdding: .minute, value: startOffset - 15, to: cal.date(bySetting: .second, value: 0, of: base) ?? base) ?? base
    }

    var body: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 5) {
                    ForEach(TimerModel.presets(), id: \.0) { p in
                        Button(p.0) {
                            withAnimation(.snappy(duration: 0.2)) {
                                timer.applyPreset(focus: p.1, pause: p.2, title: p.3, rounds: rounds)
                            }
                        }
                        .buttonStyle(ChipStyle())
                    }
                    Spacer(minLength: 4)
                    HStack(spacing: 4) {
                        mini("minus") { rounds = max(1, rounds - 1) }
                        Text("×\(rounds)").font(.system(size: 11, weight: .semibold).monospacedDigit())
                            .contentTransition(.numericText()).frame(minWidth: 22)
                        mini("plus") { rounds = min(8, rounds + 1) }
                    }
                    .help("Anzahl Runden für die Vorlage")
                }
                ScrollView {
                    VStack(spacing: 3) {
                        ForEach($timer.plan) { $b in
                            BlockRow(block: $b) {
                                withAnimation(.snappy(duration: 0.2)) { timer.plan.removeAll { $0.id == b.id } }
                            }
                            .transition(.asymmetric(insertion: .opacity.combined(with: .offset(y: -6)),
                                                    removal: .opacity.combined(with: .scale(scale: 0.97, anchor: .leading))))
                        }
                        if timer.plan.isEmpty {
                            Text("Wähle eine Vorlage oder füge Blöcke hinzu")
                                .font(.system(size: 11)).foregroundStyle(.white.opacity(0.4))
                                .frame(maxWidth: .infinity).padding(.top, 30)
                        }
                    }
                }
                .scrollIndicators(.never)
                HStack(spacing: 6) {
                    Button { add(isBreak: false) } label: { Label("Fokus-Block", systemImage: "plus") }
                        .buttonStyle(ChipStyle())
                    Button { add(isBreak: true) } label: { Label("Pause", systemImage: "plus") }
                        .buttonStyle(ChipStyle())
                    Spacer()
                    if !timer.plan.isEmpty {
                        Button("Leeren") { withAnimation(.snappy(duration: 0.2)) { timer.plan = [] } }
                            .buttonStyle(.plain).font(.system(size: 10)).foregroundStyle(.white.opacity(0.45))
                    }
                }
            }
            Rectangle().fill(.white.opacity(0.08)).frame(width: 1).padding(.vertical, 6)
            summary.frame(width: 190)
        }
    }

    private var summary: some View {
        let sched = timer.schedule(from: startDate)
        let focusMin = timer.plan.filter { !$0.isBreak }.map(\.minutes).reduce(0, +)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Start").foregroundStyle(.white.opacity(0.5))
                Spacer()
                mini("minus") { startOffset = max(0, startOffset - 15) }
                Text(startOffset == 0 ? "Jetzt" : startDate.formatted(date: .omitted, time: .shortened))
                    .font(.system(size: 12, weight: .semibold).monospacedDigit()).frame(minWidth: 44)
                    .contentTransition(.numericText())
                mini("plus") { startOffset += 15 }
            }
            .font(.system(size: 11, weight: .medium))
            VStack(alignment: .leading, spacing: 3) {
                row("Fokus", focusMin >= 60 ? "\(focusMin / 60) h \(focusMin % 60) min" : "\(focusMin) min")
                row("Blöcke", "\(timer.plan.filter { !$0.isBreak }.count) + \(timer.plan.filter(\.isBreak).count) Pausen")
                row("Ende", sched.last.map { $0.end.formatted(date: .omitted, time: .shortened) } ?? "–")
            }
            Spacer(minLength: 0)
            Button {
                calendar.addPlan(sched.filter { !$0.block.isBreak }.map { ($0.block.title, $0.start, $0.end) })
                withAnimation(.snappy(duration: 0.2)) { exported = true }
            } label: {
                Label(exported ? "Im Kalender" : "In Kalender eintragen", systemImage: exported ? "checkmark" : "calendar.badge.plus")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(ChipStyle())
            .disabled(timer.plan.isEmpty || !calendar.authorized)
            Button { withAnimation(.snappy(duration: 0.22)) { timer.startPlan() } } label: {
                Label("Jetzt starten", systemImage: "play.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(maxWidth: .infinity).frame(height: 30)
                    .background(FocusPhase.work.color, in: Capsule())
                    .foregroundStyle(.black)
            }
            .buttonStyle(PressStyle())
            .disabled(timer.plan.isEmpty)
            .opacity(timer.plan.isEmpty ? 0.4 : 1)
        }
        .onChange(of: timer.plan) { _, _ in exported = false }
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack {
            Text(k).foregroundStyle(.white.opacity(0.5))
            Spacer()
            Text(v).fontWeight(.semibold).monospacedDigit()
        }
        .font(.system(size: 11))
    }

    private func add(isBreak: Bool) {
        let last = timer.plan.last { $0.isBreak == isBreak }
        withAnimation(.snappy(duration: 0.2)) {
            timer.plan.append(PlanBlock(isBreak: isBreak, minutes: last?.minutes ?? (isBreak ? 5 : 90),
                                        title: last?.title ?? (isBreak ? "Pause" : "Lernen")))
        }
    }

    private func mini(_ s: String, _ action: @escaping () -> Void) -> some View {
        Button(action: { withAnimation(.snappy(duration: 0.15)) { action() } }) {
            Image(systemName: s).font(.system(size: 8, weight: .heavy))
                .frame(width: 18, height: 18).background(.white.opacity(0.12), in: Circle())
        }
        .buttonStyle(PressStyle())
    }
}

private struct BlockRow: View {
    @Binding var block: PlanBlock
    let onDelete: () -> Void
    @State private var hover = false

    var body: some View {
        HStack(spacing: 8) {
            Button { withAnimation(.snappy(duration: 0.15)) { block.isBreak.toggle(); if block.isBreak { block.title = "Pause" } } } label: {
                Image(systemName: block.isBreak ? "cup.and.saucer.fill" : "book.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(block.isBreak ? .green : .orange)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 22, height: 22)
                    .background((block.isBreak ? Color.green : .orange).opacity(0.15), in: Circle())
            }
            .buttonStyle(PressStyle())
            .help("Fokus/Pause umschalten")
            TextField("Titel", text: $block.title)
                .textFieldStyle(.plain).font(.system(size: 12, weight: block.isBreak ? .regular : .medium))
            HStack(spacing: 4) {
                step("minus") { block.minutes = max(1, block.minutes - (block.minutes > 10 ? 5 : 1)) }
                Text("\(block.minutes) min").font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.7)).contentTransition(.numericText()).frame(minWidth: 46)
                step("plus") { block.minutes = min(240, block.minutes + (block.minutes >= 10 ? 5 : 1)) }
            }
            Button(action: onDelete) { Image(systemName: "xmark").font(.system(size: 9, weight: .bold)) }
                .buttonStyle(PressStyle()).foregroundStyle(.white.opacity(0.5))
                .opacity(hover ? 1 : 0).allowsHitTesting(hover)
        }
        .padding(.horizontal, 6).frame(height: 30)
        .background(.white.opacity(hover ? 0.07 : 0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .onHover { h in withAnimation(.easeOut(duration: 0.1)) { hover = h } }
    }

    private func step(_ s: String, _ action: @escaping () -> Void) -> some View {
        Button(action: { withAnimation(.snappy(duration: 0.15)) { action() } }) {
            Image(systemName: s).font(.system(size: 8, weight: .heavy))
                .frame(width: 16, height: 16).background(.white.opacity(0.1), in: Circle())
        }
        .buttonStyle(PressStyle())
    }
}
