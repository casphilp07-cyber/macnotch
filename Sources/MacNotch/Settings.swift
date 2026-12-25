import AppKit
import SwiftUI
import EventKit
import CoreLocation
import ServiceManagement
import UniformTypeIdentifiers

/// Owns the settings window; it is created on first use and kept afterwards.
@MainActor
final class SettingsWindow {
    static let shared = SettingsWindow()
    private var window: NSWindow?

    func show() {
        AppState.shared.collapse()
        let w = window ?? make()
        window = w
        // Menu-bar-only apps don't come to the front by themselves.
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    private func make() -> NSWindow {
        let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(state: .shared)))
        w.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        w.title = SettingsPane.general.title
        w.setContentSize(CGSize(width: 700, height: 480))
        w.contentMinSize = CGSize(width: 620, height: 460)
        w.isReleasedWhenClosed = false
        w.center()
        w.setFrameAutosaveName("settings")
        return w
    }
}

enum SettingsPane: String, CaseIterable, Identifiable {
    case general, pages, notch, sounds, shelf, reopen, music, focus, weather, coding, access
    var id: String { rawValue }
    var title: String {
        switch self {
        case .general: "Allgemein"
        case .pages: "Funktionen"
        case .notch: "Notch"
        case .sounds: "Töne"
        case .shelf: "Ablage"
        case .reopen: "Zurückholen"
        case .music: "Musik"
        case .focus: "Fokus"
        case .weather: "Wetter"
        case .coding: "Coding"
        case .access: "Zugriffsrechte"
        }
    }
    var symbol: String {
        switch self {
        case .general: "gearshape.fill"
        case .pages: "square.grid.2x2.fill"
        case .notch: "rectangle.topthird.inset.filled"
        case .sounds: "speaker.wave.2.fill"
        case .shelf: "tray.full.fill"
        case .reopen: "arrow.uturn.backward"
        case .music: "music.note"
        case .focus: "timer"
        case .weather: "cloud.sun.fill"
        case .coding: "terminal.fill"
        case .access: "hand.raised.fill"
        }
    }
    var color: Color {
        switch self {
        case .general: .gray
        case .pages: .indigo
        case .notch: .black
        case .sounds: .red
        case .shelf: .brown
        case .reopen: .purple
        case .music: .pink
        case .focus: .orange
        case .weather: .cyan
        case .coding: .green
        case .access: .blue
        }
    }
}

struct SettingsView: View {
    let state: AppState
    @State var pane: SettingsPane = .general

    var body: some View {
        NavigationSplitView {
            List(SettingsPane.allCases, selection: Binding(get: { pane }, set: { if let p = $0 { pane = p } })) { p in
                Label {
                    Text(p.title)
                } icon: {
                    Image(systemName: p.symbol)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 20, height: 20)
                        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(p.color.gradient))
                }
                .tag(p)
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 190, max: 230)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            Group {
                // A free-form board rather than form rows.
                if pane == .pages { PageEditor(state: state) } else { form }
            }
            .navigationTitle(pane.title)
        }
    }

    private var form: some View {
        Form {
            switch pane {
            case .pages: EmptyView()
            case .general: GeneralSettings(state: state)
            case .notch: NotchSettings(state: state)
            case .sounds: SoundSettings(state: state)
            case .shelf: ShelfSettings(state: state, clipboard: state.clipboard)
            case .reopen: ReopenSettings(state: state, model: state.reopen)
            case .music: MusicSettings(state: state, spotify: .shared)
            case .focus: FocusSettings(timer: state.timer)
            case .weather: WeatherSettings(weather: state.weather)
            case .coding: CodingSettings()
            case .access: AccessSettings(state: state)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Panes

private struct GeneralSettings: View {
    @ObservedObject var state: AppState
    @State private var login = SMAppService.mainApp.status
    @State private var loginError: String?

    var body: some View {
        Section {
            Toggle(isOn: Binding(get: { login == .enabled }, set: setLogin)) {
                Text("Beim Anmelden starten")
                if let loginError {
                    Text(loginError)
                } else if login == .requiresApproval {
                    Text("Muss noch in den Systemeinstellungen unter „Anmeldeobjekte“ erlaubt werden.")
                }
            }
            if login == .requiresApproval {
                Button("Anmeldeobjekte öffnen …") { SMAppService.openSystemSettingsLoginItems() }
            }
            Toggle(isOn: $state.hoverToExpand) {
                Text("Beim Darüberfahren öffnen")
                Text("Sonst öffnet sich die Notch per Klick oder mit zwei Fingern nach unten.")
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            login = SMAppService.mainApp.status
        }
        Section {
            LabeledContent("Version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "–")
        }
    }

    private func setLogin(_ on: Bool) {
        loginError = nil
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch { loginError = "Hat nicht geklappt: \(error.localizedDescription)" }
        login = SMAppService.mainApp.status
    }
}

private struct NotchSettings: View {
    @ObservedObject var state: AppState
    @State private var trusted = AccessibilityAccess.everywhere
    @State private var apps = runningApps()

    private static func runningApps() -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != nil }
            .sorted { ($0.localizedName ?? "").localizedCaseInsensitiveCompare($1.localizedName ?? "") == .orderedAscending }
    }

    var body: some View {
        Section {
            LabeledContent {
                Text(state.geometry.summary)
            } label: {
                Text("Erkanntes Display")
                Text(state.geometry.hasNotch
                     ? "Links und rechts der Notch ist je ein Platz."
                     : "Alles, was gerade läuft, steht nebeneinander.")
            }
        }
        Section {
            if trusted {
                LabeledContent("Alle Apps") { Label("Erlaubt", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
            } else {
                ForEach(apps, id: \.self) { app in
                    LabeledContent {
                        if AccessibilityAccess.allowed(for: app.bundleIdentifier) {
                            Label("Erlaubt", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        } else {
                            Button("Erlauben …") { AccessibilityAccess.request(app.bundleIdentifier ?? "") }
                        }
                    } label: {
                        Label {
                            Text(app.localizedName ?? "")
                        } icon: {
                            if let icon = app.icon { Image(nsImage: icon).resizable().frame(width: 18, height: 18) }
                        }
                    }
                }
                Button("Systemeinstellungen …") { NSWorkspace.shared.open(ReopenModel.settingsURL) }
            }
        } header: {
            Text("Menüs ausweichen")
        } footer: {
            Text("In erlaubten Apps misst MacNotch, wo die Menüs enden, und merkt sich das auch für später. In allen anderen zieht sich die Notch zurück, sobald du mit der Maus in die Menüleiste fährst.")
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            apps = Self.runningApps()
            trusted = AccessibilityAccess.everywhere
        }
        Section("Kurz einblenden") {
            Toggle("Lautstärke", isOn: $state.showVolumeHUD)
            Toggle(isOn: $state.showBatteryAlerts) {
                Text("Akku-Meldungen")
                Text("Ladegerät an oder ab und niedriger Akkustand.")
            }
        }
        Section("Dauerhaft anzeigen") {
            Toggle("Ladestand beim Laden", isOn: $state.showChargingLive)
            Toggle(isOn: $state.showCodingLive) {
                Text("Coding-Status")
                Text("Laufende und wartende Claude-Code-Sitzungen und Terminal-Befehle.")
            }
        }
    }
}

private struct SoundSettings: View {
    @ObservedObject var state: AppState
    @AppStorage(Sounds.allKey) private var all = true

    var body: some View {
        Section {
            Toggle(isOn: $all) {
                Text("Töne bei Meldungen")
                Text("Die Meldungen selbst erscheinen auch ohne Ton.")
            }
        }
        Section("Ton für") {
            ForEach(Sounds.pages) { p in SoundToggle(page: p).disabled(!all || !state.isOn(p)) }
        }
    }

    private struct SoundToggle: View {
        let page: HomePage
        @AppStorage private var on: Bool

        init(page: HomePage) {
            self.page = page
            _on = AppStorage(wrappedValue: true, Sounds.key(page))
        }

        var body: some View {
            Toggle(isOn: $on) {
                Text(page.title)
                switch page {
                case .timer: Text("Phase oder Tagesplan beendet")
                case .calendar: Text("Terminerinnerungen")
                default: Text("Fertig, fehlgeschlagen, wartet und Freigaben")
                }
            }
        }
    }
}

private struct ShelfSettings: View {
    @ObservedObject var state: AppState
    @ObservedObject var clipboard: ClipboardModel

    var body: some View {
        Section {
            Toggle(isOn: $clipboard.enabled) {
                Text("Zwischenablage-Verlauf")
                Text("Kopierte Texte, Bilder und Dateien. Ausschalten oder Beenden löscht den Verlauf.")
            }
            Picker("Einträge", selection: $clipboard.limit) {
                ForEach(ClipboardModel.limits, id: \.self) { Text("\($0)").tag($0) }
            }
            .disabled(!clipboard.enabled)
            Toggle(isOn: $clipboard.includeRemote) {
                Text("Inhalte von iPhone und iPad")
                Text("Was du dort kopierst und Apple an den Mac weitergibt.")
            }
            .disabled(!clipboard.enabled)
            LabeledContent("Gespeichert: \(clipboard.items.count)") {
                Button("Verlauf leeren") { clipboard.clear() }.disabled(clipboard.items.isEmpty)
            }
        } header: {
            Text("Zwischenablage")
        } footer: {
            if !state.isOn(.shelf) { Text("Die Ablage ist unter „Funktionen“ ausgeschaltet, deshalb wird nichts aufgezeichnet.") }
        }
        Section {
            ForEach(clipboard.excludedApps, id: \.self) { id in
                LabeledContent {
                    Button("Entfernen") { clipboard.excludedApps.removeAll { $0 == id } }
                } label: {
                    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                        Label {
                            Text(FileManager.default.displayName(atPath: url.path))
                        } icon: {
                            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().frame(width: 18, height: 18)
                        }
                    } else { Text(id) }
                }
            }
            Button("App hinzufügen …", action: addApp)
        } header: {
            Text("Ausgenommene Apps")
        } footer: {
            Text("Was du in diesen Apps kopierst, kommt nicht in den Verlauf. Als vertraulich markierte Inhalte werden immer ausgelassen.")
        }
    }

    private func addApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "Ausnehmen"
        guard panel.runModal() == .OK else { return }
        for id in panel.urls.compactMap({ Bundle(url: $0)?.bundleIdentifier }) where !clipboard.excludedApps.contains(id) {
            clipboard.excludedApps.append(id)
        }
    }
}

private struct ReopenSettings: View {
    @ObservedObject var state: AppState
    @ObservedObject var model: ReopenModel

    var body: some View {
        Section {
            Toggle(isOn: $model.enabled) {
                Text("Geschlossenes merken")
                Text("Fenster und beendete Apps, höchstens \(ReopenModel.limit). Ausschalten oder Beenden löscht die Liste.")
            }
            LabeledContent {
                ShortcutField(model: model)
            } label: {
                Text("Kurzbefehl")
                Text(model.shortcutTaken ? "Diese Tasten sind schon vergeben." : "Holt das zuletzt Geschlossene zurück, im Browser den letzten Tab.")
            }
            .disabled(!model.enabled)
            LabeledContent("Gemerkt: \(model.items.count)") {
                Button("Liste leeren") { model.clear() }.disabled(model.items.isEmpty)
            }
        } footer: {
            Text("Gilt in allen Apps und geht dort vor, wenn eine App dieselben Tasten benutzt."
                 + (state.isOn(.shelf) ? " Die Liste steht in der Ablage unter „Geschlossen“." : ""))
        }
        if !model.trusted {
            Section {
                LabeledContent {
                    Button("Erlauben …") { model.askForTrust() }
                } label: {
                    Text("Bedienungshilfen")
                    Text("Nötig für Fenster und Browser-Tabs. Beendete Apps gehen auch ohne.")
                }
            }
        }
    }
}

private struct MusicSettings: View {
    let state: AppState
    @ObservedObject var spotify: SpotifyAPI
    @State private var lockScreen = true

    var body: some View {
        Section("Sperrbildschirm") {
            Toggle(isOn: Binding(get: { lockScreen }, set: { lockScreen = $0; state.lockScreen.enabled = $0 })) {
                Text("Musik auf dem Sperrbildschirm")
                Text("Mit Songtext und großem Cover.")
            }
            LabeledContent("Vorschau") {
                Button("15 Sekunden anzeigen") { state.lockScreen.preview() }
            }
        }
        .onAppear { lockScreen = state.lockScreen.enabled }
        Section {
            LabeledContent {
                if spotify.connected {
                    if spotify.needsReconnect { Button("Neu anmelden") { spotify.reconnect() } }
                    Button("Trennen") { spotify.disconnect() }
                } else {
                    Button("Verbinden …") { spotify.promptConnect() }
                }
            } label: {
                Text("Spotify")
                Text(spotify.lastError ?? (spotify.connected ? "Verbunden" : "Nicht verbunden"))
            }
        } header: {
            Text("Konto")
        } footer: {
            Text("Nur für Warteschlange, Suche und Playlists nötig. Titel und Steuerung gehen auch ohne.")
        }
    }
}

private struct FocusSettings: View {
    @ObservedObject var timer: TimerModel

    var body: some View {
        Section("Dauer") {
            ForEach(FocusPhase.allCases) { p in
                LabeledContent(p.title) {
                    HStack(spacing: 8) {
                        Text("\(timer.minutes(for: p)) min").monospacedDigit()
                        Stepper(p.title, value: Binding(get: { timer.minutes(for: p) }, set: { timer.setMinutes($0, for: p) }),
                                in: 1...180, step: p == .work ? 5 : 1)
                            .labelsHidden()
                    }
                }
            }
        }
        Section("Ablauf") {
            Toggle("Nächste Phase automatisch starten", isOn: $timer.autoStartNext)
            Toggle(isOn: Binding(get: { timer.linkDND },
                                 set: { on in if !on || DoNotDisturb.ensureSetup() { timer.linkDND = on } })) {
                Text("„Nicht stören“ während der Arbeit")
                Text("Braucht einmalig zwei Kurzbefehle. MacNotch erklärt beim Einschalten, wie es geht.")
            }
        }
    }
}

private struct WeatherSettings: View {
    @ObservedObject var weather: WeatherModel
    @State private var manual = false
    @State private var text = ""

    var body: some View {
        Section {
            Picker("Standort", selection: $manual) {
                Text("Automatisch").tag(false)
                Text("Feste Stadt").tag(true)
            }
            .onChange(of: manual) { _, new in if !new, weather.manualCity { weather.useCurrentLocation() } }
            if manual {
                HStack {
                    TextField("Stadt", text: $text, prompt: Text("z. B. Wien")).onSubmit(submit)
                    Button("Übernehmen", action: submit)
                        .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty || weather.loading)
                }
            }
            LabeledContent("Aktuell", value: weather.city.isEmpty ? "Noch kein Ort" : weather.city)
        } footer: {
            if manual, weather.cityNotFound {
                Text("Diese Stadt wurde nicht gefunden.").foregroundStyle(.red)
            }
        }
        .onAppear { manual = weather.manualCity; text = weather.manualCity ? weather.city : "" }
    }

    private func submit() { weather.setCity(text) }
}

private struct CodingSettings: View {
    @State private var installed = false
    @State private var copied = false

    var body: some View {
        Section {
            LabeledContent {
                Button(copied ? "Kopiert" : "Konfiguration kopieren") {
                    (NSApp.delegate as? AppDelegate)?.copyHook()
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false }
                }
            } label: {
                Text("Claude Code")
                Text(installed ? "Eingerichtet" : "Nicht eingerichtet")
            }
        } footer: {
            Text("Die Konfiguration gehört in ~/.claude/settings.json. Danach erscheinen Sitzungen, Meldungen und Freigaben in der Notch.")
        }
        .onAppear {
            let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/settings.json")
            installed = (try? String(contentsOf: file, encoding: .utf8))?.contains("claude-hook.sh") ?? false
        }
    }
}

private struct AccessSettings: View {
    let state: AppState
    @State private var calendar = EKEventStore.authorizationStatus(for: .event)
    @State private var reminders = EKEventStore.authorizationStatus(for: .reminder)
    @State private var location = CLLocationManager().authorizationStatus
    @State private var clipboard = ClipboardModel.permission
    @State private var accessibility = AXIsProcessTrusted()

    var body: some View {
        Section {
            row("Kalender", "Termine und Erinnerungskarten", granted: calendar == .fullAccess,
                ask: calendar == .notDetermined ? { state.calendar.load() } : nil, pane: "Privacy_Calendars")
            row("Erinnerungen", "Aufgaben anzeigen und abhaken", granted: reminders == .fullAccess,
                ask: reminders == .notDetermined ? { state.tasks.load() } : nil, pane: "Privacy_Reminders")
            row("Standort", "Wetter für deinen Ort", granted: location == .authorizedAlways || location == .authorized,
                ask: location == .notDetermined ? { state.weather.useCurrentLocation() } : nil,
                pane: "Privacy_LocationServices")
            // Asking means reading the clipboard once, which only the history does.
            row("Zwischenablage", clipboard == nil ? "Verlauf in der Ablage; Erlauben schaltet ihn ein" : "Verlauf in der Ablage",
                granted: clipboard == .allowed, ask: clipboard == nil ? { state.clipboard.enabled = true } : nil,
                pane: "Privacy_Pasteboard")
            row("Bedienungshilfen", "Geschlossenes zurückholen und Menüs ausweichen", granted: accessibility,
                ask: { state.reopen.askForTrust() }, pane: "Privacy_Accessibility")
            // macOS offers no way to read these without triggering their prompts.
            row("Dateien und Ordner", "Zuletzt benutzte Dateien anzeigen", granted: nil, ask: nil, pane: "Privacy_FilesAndFolders")
            row("Automation", "Musik, Spotify und Terminal steuern", granted: nil, ask: nil, pane: "Privacy_Automation")
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refresh()
            // Allowed in System Settings meanwhile: load right away instead of after the next launch.
            if calendar == .fullAccess, !state.calendar.authorized { state.calendar.load() }
            if reminders == .fullAccess, !state.tasks.authorized { state.tasks.load() }
        }
        .onReceive(state.objectWillChange) { _ in refresh() }
    }

    private func refresh() {
        calendar = EKEventStore.authorizationStatus(for: .event)
        reminders = EKEventStore.authorizationStatus(for: .reminder)
        location = CLLocationManager().authorizationStatus
        clipboard = ClipboardModel.permission
        accessibility = AXIsProcessTrusted()
    }

    private func row(_ title: String, _ detail: String, granted: Bool?, ask: (() -> Void)?, pane: String) -> some View {
        LabeledContent {
            if granted == true {
                Label("Erlaubt", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else if let ask {
                Button("Erlauben …", action: ask)
            } else {
                Button("Systemeinstellungen …") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
        } label: {
            Text(title)
            Text(detail)
        }
    }
}
