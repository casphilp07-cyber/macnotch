import AppKit
import SwiftUI
import Combine
import EventKit

enum HomePage: String, CaseIterable, Identifiable {
    case overview, media, weather, timer, calendar, tasks, files, shelf, coding, stats, memo
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .overview: "square.grid.2x2.fill"
        case .media: "music.note"
        case .timer: "timer"
        case .calendar: "calendar"
        case .tasks: "checklist"
        case .coding: "terminal.fill"
        case .stats: "cpu"
        case .weather: "cloud.sun.fill"
        case .files: "folder.fill"
        case .shelf: "tray.full.fill"
        case .memo: "note.text"
        }
    }
    var title: String {
        switch self {
        case .overview: "Übersicht"
        case .media: "Musik"
        case .timer: "Fokus"
        case .calendar: "Kalender"
        case .tasks: "Aufgaben"
        case .coding: "Coding"
        case .stats: "System"
        case .weather: "Wetter"
        case .files: "Dateien"
        case .shelf: "Ablage"
        case .memo: "Memo"
        }
    }
    /// Shown in the settings: what switching this function on or off affects.
    var detail: String {
        switch self {
        case .overview: "Musik, Fokus, Termine und Aufgaben auf einen Blick"
        case .media: "Wiedergabe steuern, Songtext und Musik in der geschlossenen Notch"
        case .weather: "Aktuelles Wetter und Vorhersage"
        case .timer: "Fokus-Timer, Pausen und Tagesplan"
        case .calendar: "Termine und Erinnerungskarten"
        case .tasks: "Aufgaben aus Erinnerungen"
        case .coding: "Claude Code und Terminal, samt Meldungen und Freigaben"
        case .stats: "Prozessor, Arbeitsspeicher und Akku"
        case .files: "Zuletzt benutzte Dateien und Ordner"
        case .shelf: "Dateien ablegen, Zwischenablage und Screenshots"
        case .memo: "Schnelle Notizen"
        }
    }

    /// Saved order made complete: unknown and duplicate entries drop out, pages added by an update go to the end.
    static func order(saved: [String]) -> [HomePage] {
        (saved.compactMap(HomePage.init) + allCases).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }
}

struct CompactItem: Equatable {
    enum Left: Equatable {
        case symbol(String, Color)
        case artwork
    }
    var id: String
    var left: Left
    var rightText: String?
    var progress: Double? = nil
    var waveform: Bool = false
    var title: String? = nil
    var subtitle: String? = nil
    var isDetail: Bool = false
    var page: HomePage? = nil
    /// Text next to the left icon (e.g. "Lautstärke"); widens the compact notch.
    var label: String? = nil
    var accent: Color = .white
    /// Inline pause/cancel buttons for the running timer.
    var timerControls: Bool = false
    /// Optional button in the detail view (e.g. "Beitreten" for a video call).
    var actionTitle: String? = nil
    var actionURL: URL? = nil
    /// In-app action instead of a URL, e.g. "complete:<reminder id>".
    var actionID: String? = nil
    /// Set for calendar reminders: the notch then shows the larger event card.
    var event: EventCard? = nil
    /// Coding session behind an alert; clicking it brings that terminal to the front.
    var session: String? = nil
    /// Claude asks for permission: shows the card with Allow / Deny.
    var permission: PermissionRequest? = nil
    /// Set when two activities share the closed notch: what the right side shows.
    var split: Split? = nil

    struct Split: Equatable {
        enum Content: Equatable {
            case time, none
            case symbol(String, Color, String?)
        }
        struct Badge: Equatable { let symbol: String; let color: Color }
        var content: Content
        var page: HomePage
        var badge: Badge? = nil
        var unread: Unread? = nil
    }
    /// Finished sessions the user hasn't looked at.
    struct Unread: Equatable {
        var failed: Bool
        var count: Int
        var symbol: (String, Color) { failed ? ("xmark.circle.fill", .red) : ("checkmark.circle.fill", .green) }
    }
    /// Large card with its own buttons.
    var isCard: Bool { event != nil || permission != nil }
}

/// Everything the event reminder card shows about one calendar event.
struct EventCard: Equatable {
    let eventID: String
    let title: String
    let start: Date
    let end: Date
    let allDay: Bool
    let location: String?
    let calendarName: String
    let color: Color
    let meetingURL: URL?
}

enum NotchMode: Equatable {
    case idle, compact(CompactItem), detail(CompactItem), expanded

    var key: String {
        switch self {
        case .idle: "idle"
        case .compact(let c): "compact"
            + (c.id.hasPrefix("volume") ? "" : c.id)
        case .detail(let c): "detail-\(c.id)"
        case .expanded: "expanded"
        }
    }
}

@MainActor
final class AppState: ObservableObject {
    static let shared = AppState()

    // UI state
    @Published var expanded = false
    @Published var hovering = false
    @Published var page: HomePage = .overview
    /// +1 when the new page sits right of the old one in the dock, -1 when left.
    @Published private(set) var pageDirection: CGFloat = 1
    @Published var alert: CompactItem?
    @Published var fileDragActive = false

    // Settings
    @Published var hoverToExpand = UserDefaults.standard.bool(forKey: "hoverToExpand") {
        didSet { UserDefaults.standard.set(hoverToExpand, forKey: "hoverToExpand") }
    }
    @Published var showVolumeHUD = UserDefaults.standard.object(forKey: "showVolumeHUD") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showVolumeHUD, forKey: "showVolumeHUD") }
    }
    @Published var showBatteryAlerts = UserDefaults.standard.object(forKey: "showBatteryAlerts") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showBatteryAlerts, forKey: "showBatteryAlerts") }
    }
    @Published var showChargingLive = UserDefaults.standard.bool(forKey: "showChargingLive") {
        didSet { UserDefaults.standard.set(showChargingLive, forKey: "showChargingLive") }
    }

    @Published var showCodingLive = UserDefaults.standard.object(forKey: "showCodingLive") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showCodingLive, forKey: "showCodingLive") }
    }

    /// All functions in the order chosen in the settings, including switched-off ones.
    @Published private(set) var pageOrder = HomePage.order(saved: UserDefaults.standard.stringArray(forKey: "pageOrder") ?? []) {
        didSet { UserDefaults.standard.set(pageOrder.map(\.rawValue), forKey: "pageOrder") }
    }
    @Published private(set) var hiddenPages = Set((UserDefaults.standard.stringArray(forKey: "hiddenPages") ?? []).compactMap(HomePage.init)) {
        didSet { UserDefaults.standard.set(hiddenPages.map(\.rawValue), forKey: "hiddenPages") }
    }
    var visiblePages: [HomePage] { pageOrder.filter { !hiddenPages.contains($0) } }
    func isOn(_ p: HomePage) -> Bool { !hiddenPages.contains(p) }

    /// Shows exactly these functions in this order; all others are switched off.
    func setVisible(_ pages: [HomePage]) {
        guard !pages.isEmpty else { return }
        let removed = visiblePages.filter { !pages.contains($0) }
        pageOrder = pages + pageOrder.filter { !pages.contains($0) }
        hiddenPages.subtract(pages)
        removed.forEach { setPage($0, on: false) }
    }

    func setPage(_ p: HomePage, on: Bool) {
        if on { hiddenPages.remove(p); return }
        // The open notch needs something to show.
        guard isOn(p), visiblePages.count > 1 else { return }
        hiddenPages.insert(p)
        // A timer nobody can see or stop must not keep running.
        if p == .timer, timer.isActive || timer.planIndex != nil { timer.stopPlan() }
        if page == p, let first = visiblePages.first { page = first }
        if alert?.page == p { dismissAlert() }
    }

    func resetPages() {
        pageOrder = HomePage.allCases
        hiddenPages = []
    }

    // Geometry
    private(set) var notchSize = CGSize(width: 190, height: 32)
    private(set) var hasHardwareNotch = false
    private var screenFrame: CGRect = .zero

    // Features
    let media = MediaController()
    let battery = BatteryMonitor()
    let volume = VolumeMonitor()
    let timer = TimerModel()
    let weather = WeatherModel()
    lazy var lockScreen = LockScreenController(media: media)
    let stats = SystemStats()
    let calendar = CalendarModel()
    let tasks = TasksModel()
    let coding = CodingModel()
    let files = FilesModel()
    let clipboard = ClipboardModel()

    weak var panel: NotchPanel?
    private var bag = Set<AnyCancellable>()
    private var alertWork: DispatchWorkItem?
    private var collapseWork: DispatchWorkItem?
    private var hoverStart: Date?
    private var mouseTimer: Timer?
    private var wasMouseDown = false
    private var dragChangeCount = 0

    private init() {
        // Everything hidden can only come from damaged settings.
        if visiblePages.isEmpty { hiddenPages = [] }
        page = visiblePages.first ?? .overview
        for pub in [media.objectWillChange, battery.objectWillChange, timer.objectWillChange, weather.objectWillChange,
                    calendar.objectWillChange, tasks.objectWillChange, coding.objectWillChange] {
            pub.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &bag)
        }
    }

    // MARK: Sizes

    static let expandedSize = CGSize(width: 660, height: 300)
    var compactSide: CGFloat { notchSize.height + 34 }
    static let dockHeight: CGFloat = 34
    static let dockGap: CGFloat = 8

    func compactSide(for item: CompactItem) -> CGFloat {
        if item.timerControls { return 130 }
        if item.label != nil { return 128 }
        if let s = item.split, s.unread != nil, s.content != .none { return compactSide + 28 }
        return compactSide
    }

    var mode: NotchMode {
        if expanded { return .expanded }
        if let a = alert { return a.isDetail ? .detail(a) : .compact(a) }
        if let l = liveActivity { return .compact(l) }
        return .idle
    }

    var currentSize: CGSize {
        switch mode {
        case .expanded: return Self.expandedSize
        case .detail(let item) where item.event != nil:
            return CGSize(width: max(notchSize.width + 330, 560), height: notchSize.height + 104)
        case .detail(let item) where item.permission != nil:
            return CGSize(width: max(notchSize.width + 330, 560), height: notchSize.height + 156)
        case .detail: return CGSize(width: max(notchSize.width + 160, 380), height: notchSize.height + 64)
        case .compact(let item): return CGSize(width: notchSize.width + compactSide(for: item) * 2, height: notchSize.height)
        case .idle:
            return hovering ? CGSize(width: notchSize.width + 14, height: notchSize.height + 4) : notchSize
        }
    }

    var radii: (top: CGFloat, bottom: CGFloat) {
        switch mode {
        case .expanded: (14, 30)
        case .detail: (12, 24)
        default: (6, hovering ? 12 : 10)
        }
    }

    /// Coding state worth a glance: someone waits > something runs.
    private var codingEar: (symbol: String, color: Color, text: String?)? {
        if coding.waitingCount > 0 { return ("hand.raised.fill", .orange, "\(coding.waitingCount)") }
        if coding.runningCount > 0 { return ("terminal.fill", .green, "\(coding.runningCount)") }
        return nil
    }

    /// What the closed notch shows. One activity gets both sides; several share them:
    /// left the cover (or the coding symbol), right the time (or the coding state). If music, timer and
    /// coding are all active, the coding state becomes a badge on the cover.
    /// A finished session nobody has looked at yet is always visible, on the right in front of anything else.
    var liveActivity: CompactItem? {
        let showCoding = showCodingLive && isOn(.coding)
        let ear = showCoding ? codingEar : nil
        let unread: CompactItem.Unread? = showCoding
            ? coding.unseenFailed.map { .init(failed: $0, count: coding.unseenCount) } : nil
        let music = media.isPlaying && isOn(.media)
        let charging = showChargingLive && battery.isCharging
        let battery = CompactItem.Split.Content.symbol("bolt.fill", .green, "\(battery.level)%")

        if music {
            var split: CompactItem.Split?
            if timer.isActive {
                split = .init(content: .time, page: .timer, badge: ear.map { .init(symbol: $0.symbol, color: $0.color) })
            } else if let ear {
                split = .init(content: .symbol(ear.symbol, ear.color, ear.text), page: .coding)
            } else if unread != nil {
                split = .init(content: .none, page: .coding)
            } else if charging {
                split = .init(content: battery, page: .stats)
            }
            guard var split else { return CompactItem(id: "media", left: .artwork, waveform: true, page: .media) }
            split.unread = unread
            if unread != nil { split.page = .coding }
            return CompactItem(id: "media+", left: .artwork, page: .media, split: split)
        }
        if ear != nil || unread != nil {
            let symbol = ear.map { ($0.symbol, $0.color) } ?? unread!.symbol
            let left = CompactItem.Left.symbol(symbol.0, symbol.1)
            // Without another coding state the check mark itself sits on the left.
            let extra = ear == nil ? nil : unread
            if timer.isActive {
                return CompactItem(id: "coding+", left: left, page: .coding,
                                   split: .init(content: .time, page: extra == nil ? .timer : .coding, unread: extra))
            }
            if let extra {
                return CompactItem(id: "coding+", left: left, page: .coding,
                                   split: .init(content: .none, page: .coding, unread: extra))
            }
            if charging {
                return CompactItem(id: "coding+", left: left, page: .coding, split: .init(content: battery, page: .stats))
            }
            return CompactItem(id: "coding", left: left, rightText: ear?.text ?? "\(unread!.count)", page: .coding)
        }
        if timer.isActive {
            return CompactItem(id: "timer", left: .symbol(timer.phase.symbol, timer.phase.color), rightText: nil,
                               page: .timer, label: timer.phase.title, accent: timer.phase.color, timerControls: true)
        }
        if charging {
            return CompactItem(id: "charging", left: .symbol("bolt.fill", .green),
                               rightText: "\(self.battery.level)%", page: .stats, label: "Lädt", accent: .green)
        }
        return nil
    }

    // MARK: Lifecycle

    func start() {
        media.start()
        coding.onPermissionsChanged = { [weak self] added in self?.permissionsChanged(added) }
        coding.start()
        weather.start()
        clipboard.isWanted = { [weak self] in self?.isOn(.shelf) ?? false }
        clipboard.launch()
        lockScreen.start()
        battery.onEvent = { [weak self] item in
            guard let self, self.showBatteryAlerts else { return }
            self.showAlert(item, duration: item.isDetail ? 4 : 2.5)
        }
        battery.start()
        volume.onChange = { [weak self] level, muted in
            guard let self, self.showVolumeHUD, !self.expanded else { return }
            self.showVolume(level: level, muted: muted)
        }
        volume.start()
        timer.onFinish = { [weak self] done, next in
            guard let self else { return }
            let subtitle: String
            let block = self.timer.currentBlock
            switch (done, next) {
            case (.work, .some(let n)):
                let what = self.timer.target.map { "„\($0.title)“ · " } ?? ""
                subtitle = "\(what)Gut gemacht – jetzt \(block?.title ?? n.title)"
            case (_, .some(.work)): subtitle = "Pause vorbei – weiter mit \(block?.title ?? "Arbeit")"
            default: subtitle = "Zeit ist um"
            }
            // Focus target is a reminder: offer to tick it off right here.
            var actionTitle: String?, actionID: String?
            if done == .work, let t = self.timer.target, t.id.hasPrefix("t-") {
                actionTitle = "Erledigt"; actionID = "complete:" + t.id.dropFirst(2)
            }
            self.showAlert(CompactItem(id: "timer-done-\(UUID().uuidString)", left: .symbol(done.symbol, done.color),
                                       rightText: nil, title: "\(done.title) beendet", subtitle: subtitle,
                                       isDetail: true, page: .timer, actionTitle: actionTitle, actionID: actionID),
                           duration: actionID == nil ? 5 : 10)
            Sounds.play("Glass", for: .timer)
        }
        timer.onPlanFinished = { [weak self] in
            self?.showAlert(CompactItem(id: "plan-done-\(UUID().uuidString)", left: .symbol("checkmark.seal.fill", .green),
                                        rightText: nil, title: "Tagesplan geschafft",
                                        subtitle: "\(self?.timer.sessionsToday ?? 0) Sitzungen heute – stark!",
                                        isDetail: true, page: .timer), duration: 6)
            Sounds.play("Hero", for: .timer)
        }
        // Calendar and reminders load up front and reload whenever they change elsewhere.
        if calendar.authorized { calendar.load() }
        if tasks.authorized { tasks.load() }
        NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.calendar.authorized { self.calendar.load() }
                if self.tasks.authorized { self.tasks.load() }
            }
        }
        // Clicks are read straight from the event stream: reliable even while the compact view re-renders.
        NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleMouseDown() }
        }
        NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] e in
            MainActor.assumeIsolated { self?.handleMouseDown() }
            return e
        }
        // Two-finger swipe down on the notch opens it, swipe up while open closes it.
        let scroll: (NSEvent) -> Void = { [weak self] e in
            MainActor.assumeIsolated { self?.handleScroll(e) }
        }
        NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel, handler: scroll)
        NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { e in scroll(e); return e }
        // Upcoming-event heads-up, checked twice a minute.
        Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkUpcomingEvents() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.checkUpcomingEvents() }
        mouseTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.trackMouse() }
        }
    }

    func layout() {
        let screens = NSScreen.screens
        guard let screen = screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? NSScreen.main ?? screens.first,
              let panel else { return }
        screenFrame = screen.frame
        if screen.safeAreaInsets.top > 0,
           let l = screen.auxiliaryTopLeftArea, let r = screen.auxiliaryTopRightArea {
            hasHardwareNotch = true
            notchSize = CGSize(width: screen.frame.width - l.width - r.width, height: screen.safeAreaInsets.top)
        } else {
            hasHardwareNotch = false
            let menuBar = max(24, screen.frame.maxY - screen.visibleFrame.maxY)
            notchSize = CGSize(width: 190, height: menuBar)
        }
        let size = NotchPanel.size
        if panel.level != .screenSaver { panel.level = .screenSaver }
        panel.setFrame(CGRect(x: screen.frame.midX - size.width / 2,
                              y: screen.frame.maxY - size.height,
                              width: size.width, height: size.height), display: true)
        objectWillChange.send()
    }

    // MARK: Actions

    func open(page: HomePage) {
        // Switched-off pages can still be asked for, e.g. by macnotch://open or the charging display.
        if isOn(page) { self.page = page }
        // Messages that haven't been shown yet continue in the header.
        toasts += parked.filter { $0.isDetail && !$0.isCard }.map { ($0, 5) } + waiting.filter { !$0.item.isCard }
        parked.removeAll(); waiting.removeAll()
        alert = nil
        withAnimation(.notchSpring) { expanded = true }
        showNextToast()
    }

    /// Direction-aware page switch: content slides the way the dock moved.
    /// The direction is committed one runloop earlier so the outgoing page picks up the new transition too.
    func go(to p: HomePage) {
        guard p != page, isOn(p) else { return }
        let all = visiblePages
        pageDirection = (all.firstIndex(of: p) ?? 0) > (all.firstIndex(of: page) ?? 0) ? 1 : -1
        DispatchQueue.main.async {
            withAnimation(.spring(duration: 0.28, bounce: 0)) { self.page = p }
        }
    }

    func collapse() {
        guard expanded else { return }
        withAnimation(.notchClose) { expanded = false }
        // Closed before a message could be read: show it on the closed notch.
        var rest = toasts
        if let t = toast, Date().timeIntervalSince(toastShown) < 2 { rest.insert((t, 5), at: 0) }
        toastWork?.cancel(); toasts.removeAll(); toast = nil
        for t in rest where t.item.permission == nil || coding.permissions.contains(t.item.permission!) {
            showAlert(t.item, duration: t.duration)
        }
        // Give keyboard focus back to the previously active app.
        if let panel, panel.isKeyWindow {
            panel.orderOut(nil)
            panel.orderFrontRegardless()
        }
    }

    /// Shows a message. None gets lost: while the notch is open it appears in the header, a message already
    /// showing is finished first, and whatever is interrupted (by volume, a card …) comes back.
    func showAlert(_ item: CompactItem, duration: TimeInterval) {
        // Switched-off functions stay quiet.
        if let p = item.page, !isOn(p) { return }
        if expanded {
            // Event cards wait in pendingEvents until the notch is closed.
            if item.isDetail, item.event == nil { toasts.append((item, duration)); showNextToast() }
            return
        }
        if let current = alert, current.isDetail, current.id != item.id {
            // Newer news about the same session replaces waiting ones.
            if let s = item.session { waiting.removeAll { $0.item.session == s && $0.item.permission == nil } }
            let interrupts = !item.isDetail || item.isCard || (current.isCard && !hovering)
            guard interrupts else { waiting.append((item, duration)); return }
            park(for: item)
        }
        alertWork?.cancel()
        withAnimation(.notchSpring) { alert = item }
        // Checked in trackMouse: hovering the alert pauses its countdown, so it never vanishes while being read.
        alertDeadline = Date().addingTimeInterval(duration)
    }

    private var alertDeadline: Date?
    /// Interrupted messages (come back first) and messages waiting for their turn.
    private var parked: [CompactItem] = []
    private var waiting: [(item: CompactItem, duration: TimeInterval)] = []

    private func park(for item: CompactItem) {
        if let current = alert, current.isDetail, current.id != item.id { parked.append(current) }
    }

    /// Shows the next message once the notch is free. Returns false if there is none.
    @discardableResult
    private func showNextAlert() -> Bool {
        guard !expanded else { return false }
        while let item = parked.popLast() {
            if let r = item.permission, !coding.permissions.contains(r) { continue } // answered meanwhile
            showAlert(item, duration: item.isCard ? 20 : 4)
            return true
        }
        guard !waiting.isEmpty else { return false }
        let next = waiting.removeFirst()
        showAlert(next.item, duration: next.duration)
        return true
    }

    // MARK: Messages while the notch is open

    @Published private(set) var toast: CompactItem?
    private var toasts: [(item: CompactItem, duration: TimeInterval)] = []
    private var toastShown = Date.distantPast
    private var toastWork: DispatchWorkItem?

    private func showNextToast() {
        guard toast == nil, !toasts.isEmpty else { return }
        let next = toasts.removeFirst()
        toastShown = Date()
        withAnimation(.snappy(duration: 0.25)) { toast = next.item }
        let work = DispatchWorkItem { [weak self] in self?.closeToast() }
        toastWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + min(next.duration, 6), execute: work)
    }

    private func closeToast() {
        toastWork?.cancel()
        withAnimation(.easeOut(duration: 0.15)) { toast = nil }
        showNextToast()
    }

    func tapToast() {
        guard let item = toast else { return }
        closeToast()
        if item.permission == nil, let id = item.session, let s = coding.sessions.first(where: { $0.id == id }) {
            coding.focus(s)
            collapse()
        } else if let p = item.page { go(to: p) }
    }

    private func checkAlertDeadline(hovered: Bool) {
        guard let d = alertDeadline else { return }
        if alert == nil { alertDeadline = nil; return }
        if hovered { alertDeadline = max(d, Date().addingTimeInterval(1.2)); return }
        if Date() >= d {
            alertDeadline = nil
            let wasEvent = alert?.event != nil
            withAnimation(.notchClose) { alert = nil }
            if !showNextAlert(), wasEvent { eventCardClosed() }
        }
    }

    func perform(_ action: String) {
        if action.hasPrefix("complete:") {
            let id = String(action.dropFirst("complete:".count))
            if let item = tasks.items.first(where: { $0.id == id }) { tasks.complete(item) }
            if timer.target?.id == "t-" + id { timer.target = nil }
        }
        dismissAlert()
    }

    /// New requests pop up as a card; a card whose request is gone (answered, cancelled) closes.
    private func permissionsChanged(_ added: [PermissionRequest]) {
        if let shown = alert?.permission, !coding.permissions.contains(shown) {
            dismissAlert()
            if added.isEmpty, alert == nil, let next = coding.permissions.first { showPermission(next) }
        }
        // Without the card, Claude's own prompt in the terminal still asks.
        guard let new = added.first, isOn(.coding) else { return }
        Sounds.play("Ping", for: .coding)
        if alert?.permission == nil { showPermission(new) }
    }

    private func showPermission(_ r: PermissionRequest) {
        showAlert(CompactItem(id: "permission-\(r.id)", left: .symbol("hand.raised.fill", .orange),
                              title: "\(r.project) braucht deine Freigabe",
                              isDetail: true, page: .coding, session: r.session, permission: r), duration: 30)
    }

    func dismissAlert() {
        alertWork?.cancel()
        alertDeadline = nil
        let wasEvent = alert?.event != nil
        withAnimation(.notchClose) { alert = nil }
        if !showNextAlert(), wasEvent { eventCardClosed() }
    }

    func tapCompact() {
        if case .detail(let item) = mode, let id = item.session, let s = coding.sessions.first(where: { $0.id == id }) {
            coding.focus(s)
            dismissAlert()
            return
        }
        if case .detail = mode { dismissAlert(); return }
        // Shared notch: the side that was clicked decides.
        let live = liveActivity
        let livePage = NSEvent.mouseLocation.x > screenFrame.midX ? live?.split?.page ?? live?.page : live?.page
        let target = alert?.page ?? livePage ?? page
        open(page: target)
    }

    private func showVolume(level: Float, muted: Bool) {
        let symbol: String
        if muted || level == 0 { symbol = "speaker.slash.fill" }
        else if level < 0.33 { symbol = "speaker.wave.1.fill" }
        else if level < 0.66 { symbol = "speaker.wave.2.fill" }
        else { symbol = "speaker.wave.3.fill" }
        let item = CompactItem(id: "volume", left: .symbol(symbol, .white),
                               rightText: muted ? "Aus" : "\(Int((level * 100).rounded()))%",
                               progress: muted ? 0 : Double(level), label: "Lautstärke", accent: .white)
        alertWork?.cancel()
        alertDeadline = nil
        park(for: item)
        if alert?.id == "volume" { alert = item } else { withAnimation(.notchSpring) { alert = item } }
        let work = DispatchWorkItem { [weak self] in
            withAnimation(.notchSpring) { self?.alert = nil }
            self?.showNextAlert()
        }
        alertWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: work)
    }

    func previewVolume() {
        var v: Float = 0.2
        for i in 0..<6 {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.25) { [weak self] in
                v += 0.12
                self?.showVolume(level: v, muted: false)
            }
        }
    }

    // MARK: Mouse tracking (click-through outside the notch shape)

    private func notchRect(margin: CGFloat) -> CGRect {
        let s = currentSize
        let t = radii.top
        let extra = expanded ? Self.dockHeight + Self.dockGap : 0
        return CGRect(x: screenFrame.midX - s.width / 2 - t - margin,
                      y: screenFrame.maxY - s.height - extra - margin,
                      width: s.width + 2 * t + 2 * margin,
                      height: s.height + extra + margin + 2)
    }

    private func handleMouseDown() {
        guard !expanded else { return }
        let p = NSEvent.mouseLocation
        guard notchRect(margin: 6).contains(p) else { return }
        // Inline timer buttons live on the right ear; let SwiftUI handle those.
        if case .compact(let item) = mode, item.timerControls, p.x > screenFrame.midX + notchSize.width / 2 { return }
        // Same for the action button on the right of a detail alert.
        if case .detail(let item) = mode, (item.actionURL != nil || item.actionID != nil), p.x > screenFrame.midX + 40 { return }
        if case .detail(let item) = mode, item.event != nil || item.permission != nil { return }
        tapCompact()
    }

    // MARK: Event reminders

    /// Alarm keys already shown, with their fire time; persisted so a restart doesn't repeat them.
    private var firedAlarms: [String: Date] = (UserDefaults.standard.dictionary(forKey: "firedAlarms") as? [String: Date]) ?? [:]
    /// Reminders that came due while another one was showing.
    private var pendingEvents: [EventCard] = []
    /// Snoozed reminders and when to show them again.
    private var snoozed: [(card: EventCard, at: Date)] = []

    /// Shows a card whenever one of the alerts set on a calendar event comes due
    /// (e.g. "5 minutes before", "1 day before") — exactly the times chosen in Calendar.
    private func checkUpcomingEvents() {
        guard calendar.authorized, isOn(.calendar) else { return }
        let now = Date()
        // Alarms up to 2 minutes late still show (sleep, timer drift); older ones were missed.
        for due in calendar.alarmsDue(from: now.addingTimeInterval(-120), to: now) where firedAlarms[due.key] == nil {
            firedAlarms[due.key] = due.fire
            enqueue(due.card)
        }
        for s in snoozed where s.at <= now { enqueue(s.card) }
        snoozed.removeAll { $0.at <= now }
        // Forget keys after two days so the store stays small.
        firedAlarms = firedAlarms.filter { $0.value > now.addingTimeInterval(-2 * 86400) }
        UserDefaults.standard.set(firedAlarms, forKey: "firedAlarms")
        showNextEvent()
    }

    private func enqueue(_ card: EventCard) {
        guard !pendingEvents.contains(where: { $0.eventID == card.eventID }) else { return }
        pendingEvents.append(card)
    }

    /// Shows the next waiting reminder once the notch is free (no other card, panel closed).
    private func showNextEvent() {
        guard isOn(.calendar) else { pendingEvents.removeAll(); return }
        guard !pendingEvents.isEmpty, alert?.event == nil, !expanded else { return }
        let card = pendingEvents.removeFirst()
        showAlert(CompactItem(id: "event-\(card.eventID)", left: .symbol("calendar", card.color), rightText: nil,
                              title: card.title, isDetail: true, page: .calendar, event: card),
                  duration: 30)
        Sounds.play("Tink", for: .calendar)
    }

    func snoozeEvent(_ card: EventCard, minutes: Double = 5) {
        snoozed.append((card, Date().addingTimeInterval(minutes * 60)))
        dismissAlert()
    }

    /// Called when a card closes, so a queued reminder can follow right away.
    func eventCardClosed() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.showNextEvent() }
    }

    func previewEventWarning() {
        let start = Calendar.current.date(byAdding: .minute, value: 5, to: Date())!
        let card = EventCard(eventID: "preview-\(UUID().uuidString)", title: "Mittagessen mit Lena",
                             start: start, end: start.addingTimeInterval(3600), allDay: false,
                             location: "Café Central · Herrengasse 14", calendarName: "Privat", color: .orange,
                             meetingURL: nil) // no fake call link: "Beitreten" only appears for real meeting links
        enqueue(card)
        showNextEvent()
    }

    private var scrollAccum: CGFloat = 0

    private var swipeX: CGFloat = 0
    private var swipeUsed = false

    private func handleScroll(_ e: NSEvent) {
        guard e.hasPreciseScrollingDeltas else { return }
        // Scrolling a long command in the permission card must not open or close anything.
        if !expanded, alert?.permission != nil { return }
        if e.phase == .began { scrollAccum = 0; swipeX = 0; swipeUsed = false }
        // Sideways two-finger swipe on the open notch flips pages, one page per gesture.
        if expanded, notchRect(margin: 0).contains(NSEvent.mouseLocation),
           abs(e.scrollingDeltaX) > abs(e.scrollingDeltaY) {
            // The row of shelved files scrolls sideways itself.
            let below = screenFrame.maxY - notchSize.height - NSEvent.mouseLocation.y
            if page == .shelf, !files.pinnedItems.isEmpty, (36...74).contains(below) { return }
            swipeX += e.scrollingDeltaX
            if !swipeUsed, abs(swipeX) > 50 {
                swipeUsed = true
                let all = visiblePages
                if let i = all.firstIndex(of: page) {
                    let j = swipeX < 0 ? i + 1 : i - 1
                    if all.indices.contains(j) {
                        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                        go(to: all[j])
                    }
                }
            }
            return
        }
        let p = NSEvent.mouseLocation
        // Only the top strip counts, so scrolling a list inside the open notch never closes it.
        let strip = CGRect(x: screenFrame.midX - currentSize.width / 2, y: screenFrame.maxY - notchSize.height - 6,
                           width: currentSize.width, height: notchSize.height + 6)
        guard strip.contains(p) || (!expanded && notchRect(margin: 6).contains(p)) else { return }
        scrollAccum += e.scrollingDeltaY * (e.isDirectionInvertedFromDevice ? 1 : -1)
        if !expanded, scrollAccum > 18 {
            scrollAccum = 0
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            tapCompact()
        } else if expanded, scrollAccum < -18 {
            scrollAccum = 0
            collapse()
        }
    }

    private func trackMouse() {
        guard let panel else { return }
        let p = NSEvent.mouseLocation
        let mouseDown = NSEvent.pressedMouseButtons & 1 == 1
        let dragPB = NSPasteboard(name: .drag)
        if mouseDown && !wasMouseDown { dragChangeCount = dragPB.changeCount }
        let draggingFile = mouseDown && dragPB.changeCount != dragChangeCount
        wasMouseDown = mouseDown
        if fileDragActive != draggingFile { fileDragActive = draggingFile }

        if expanded {
            let inside = notchRect(margin: 14).contains(p)
            // The menu bar beside the narrow neck stays clickable.
            let inMenuBand = p.y > screenFrame.maxY - notchSize.height
                && abs(p.x - screenFrame.midX) > notchSize.width / 2 + radii.top
            panel.ignoresMouseEvents = !inside || inMenuBand
            // Never close while the user is typing in a field (task, focus target, city).
            let typing = panel.isKeyWindow && panel.firstResponder is NSTextView
            if inside || draggingFile || typing {
                collapseWork?.cancel(); collapseWork = nil
            } else if collapseWork == nil, !mouseDown {
                let work = DispatchWorkItem { [weak self] in
                    self?.collapseWork = nil
                    self?.collapse()
                }
                collapseWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
            }
            return
        }

        let inside = notchRect(margin: 4).contains(p)
        panel.ignoresMouseEvents = !inside
        checkAlertDeadline(hovered: inside)
        if inside != hovering {
            withAnimation(.notchSpring) { hovering = inside }
            hoverStart = inside ? Date() : nil
        }
        // A file held over the closed notch opens the shelf to drop it on.
        if inside, draggingFile, isOn(.shelf), dragPB.types?.contains(.fileURL) == true,
           let start = hoverStart, Date().timeIntervalSince(start) > 0.2 {
            hoverStart = nil
            open(page: .shelf)
            return
        }
        if inside, hoverToExpand, alert == nil, !mouseDown, let start = hoverStart, Date().timeIntervalSince(start) > 0.45 {
            hoverStart = nil
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            open(page: liveActivity?.page ?? page)
        }
    }
}

extension Animation {
    /// Opening: a touch of bounce so the island feels alive.
    static let notchSpring = Animation.spring(duration: 0.42, bounce: 0.18)
    /// Closing: faster and without bounce — the system is responding, not the user deciding.
    static let notchClose = Animation.spring(duration: 0.32, bounce: 0)
}
