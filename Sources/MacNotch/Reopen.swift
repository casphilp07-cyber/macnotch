import SwiftUI
import AppKit
import ApplicationServices
import Carbon.HIToolbox

// MARK: - Model

/// Something that was closed and can be brought back.
struct ClosedItem: Identifiable {
    enum Kind {
        /// The app was quit; the documents it had open come back with it.
        case app(documents: [URL])
        /// A window showing a file or folder.
        case document(URL)
        /// The last window of an app that is still running.
        case window
        /// Browsers restore their own tabs and windows. Titles and addresses are never kept (private windows).
        case browser
    }
    let id = UUID()
    let kind: Kind
    let app: URL
    let bundleID: String
    let appName: String
    let pid: pid_t
    let icon: NSImage
    let date = Date()

    var title: String {
        if case .document(let url) = kind { return FileManager.default.displayName(atPath: url.path) }
        return appName
    }
    var detail: String {
        switch kind {
        case .app(let docs):
            docs.isEmpty ? "App beendet" : "App beendet · " + (docs.count == 1 ? docs[0].lastPathComponent : "\(docs.count) Dokumente")
        case .document: "Fenster in \(appName)"
        case .window: "Fenster geschlossen"
        case .browser: "Zuletzt geschlossener Tab oder Fenster"
        }
    }
}

/// Remembers closed windows and quit apps until MacNotch quits, and brings them back with a shortcut.
@MainActor
final class ReopenModel: ObservableObject {
    @Published var enabled = UserDefaults.standard.object(forKey: "reopen") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "reopen")
            if enabled { start() } else { stop() }
        }
    }
    @Published private(set) var items: [ClosedItem] = []
    @Published private(set) var trusted = AXIsProcessTrusted()
    @Published var shortcut = Shortcut.saved {
        didSet { shortcut.save(); register() }
    }
    /// Another app already owns the shortcut.
    @Published private(set) var shortcutTaken = false
    /// Shows a short message in the notch.
    var onMessage: (_ title: String, _ subtitle: String, _ url: URL?) -> Void = { _, _, _ in }

    static let limit = 20
    static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!

    /// These restore their last tab or window with ⇧⌘T.
    private static let browsers: Set<String> = [
        "com.apple.safari", "com.apple.safaritechnologypreview", "com.google.chrome", "com.google.chrome.beta",
        "com.google.chrome.canary", "org.chromium.chromium", "org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition",
        "com.brave.browser", "com.microsoft.edgemac", "com.vivaldi.vivaldi", "com.operasoftware.opera",
        "com.operasoftware.operagx", "company.thebrowser.browser", "company.thebrowser.dia", "app.zen-browser.zen",
    ]
    private static func isBrowser(_ id: String) -> Bool { browsers.contains(id.lowercased()) }

    private struct Running { let url: URL, id: String, name: String, icon: NSImage }
    private var running: [pid_t: Running] = [:]
    private let watcher = WindowWatcher()
    private var hotKey: HotKey?
    private var tokens: [NSObjectProtocol] = []
    private var trustTimer: Timer?

    func launch() {
        watcher.onEvent = { [weak self] e in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.handle(e) } }
        }
        if enabled { start() }
    }

    private func start() {
        guard tokens.isEmpty else { return }
        let nc = NSWorkspace.shared.notificationCenter
        func on(_ name: Notification.Name, _ body: @escaping @MainActor (NSRunningApplication) -> Void) {
            tokens.append(nc.addObserver(forName: name, object: nil, queue: .main) { n in
                guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                MainActor.assumeIsolated { body(app) }
            })
        }
        on(NSWorkspace.didLaunchApplicationNotification) { [weak self] app in
            self?.watch(app)
            // Back again, no matter how.
            if let id = app.bundleIdentifier {
                self?.items.removeAll { if case .app = $0.kind { $0.bundleID == id } else { false } }
            }
        }
        on(NSWorkspace.didActivateApplicationNotification) { [weak self] in self?.watch($0) }
        on(NSWorkspace.didTerminateApplicationNotification) { [weak self] in self?.quit($0.processIdentifier) }
        NSWorkspace.shared.runningApplications.forEach(watch)
        register()
        // macOS doesn't announce when the permission is given or taken away.
        trustTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkTrust() }
        }
    }

    private func stop() {
        tokens.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        tokens = []
        trustTimer?.invalidate(); trustTimer = nil
        hotKey = nil
        shortcutTaken = false
        running = [:]
        items = []
        watcher.detachAll()
    }

    func checkTrust() {
        let now = AXIsProcessTrusted()
        guard now != trusted else { return }
        trusted = now
        if now, enabled { running.keys.forEach(watcher.attach) } else { watcher.detachAll() }
    }

    /// Shows the system prompt once; afterwards only the settings help.
    func askForTrust() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        if !AXIsProcessTrustedWithOptions([key: true] as CFDictionary) { NSWorkspace.shared.open(Self.settingsURL) }
    }

    func clear() { items = [] }

    // MARK: Remembering

    private func watch(_ app: NSRunningApplication) {
        guard enabled, app.activationPolicy == .regular, app.processIdentifier > 0,
              let url = app.bundleURL, let id = app.bundleIdentifier, id != Bundle.main.bundleIdentifier else { return }
        let pid = app.processIdentifier
        if running[pid] == nil {
            running[pid] = Running(url: url, id: id, name: app.localizedName ?? url.deletingPathExtension().lastPathComponent,
                                   icon: NSWorkspace.shared.icon(forFile: url.path))
        }
        if trusted { watcher.attach(pid) }
    }

    private func quit(_ pid: pid_t) {
        guard let app = running.removeValue(forKey: pid) else { return }
        watcher.detach(pid) { [weak self] open in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.enabled else { return }
                    // Quitting closes the windows first: those belong to the app's entry.
                    var docs = open
                    for i in self.items where i.pid == pid && Date().timeIntervalSince(i.date) < 3 {
                        if case .document(let url) = i.kind { docs.append(url) }
                    }
                    self.items.removeAll { i in
                        guard i.pid == pid else { return false }
                        if case .document = i.kind { return Date().timeIntervalSince(i.date) < 3 }
                        return true
                    }
                    // Relaunched meanwhile, e.g. after an update.
                    guard !NSWorkspace.shared.runningApplications.contains(where: { $0.bundleIdentifier == app.id && !$0.isTerminated })
                    else { return }
                    let unique = docs.reduce(into: [URL]()) { if !$0.contains($1) { $0.append($1) } }
                    self.add(.app(documents: Self.isBrowser(app.id) ? [] : Array(unique.prefix(10))), app, pid)
                }
            }
        }
    }

    private func handle(_ event: WindowWatcher.Event) {
        guard enabled else { return }
        switch event {
        case .opened(let url):
            items.removeAll { if case .document(let u) = $0.kind { u == url } else { false } }
        case .closed(let pid, let document, let wasLast):
            guard let app = running[pid] else { return }
            if Self.isBrowser(app.id) {
                items.removeAll { if case .browser = $0.kind { $0.bundleID == app.id } else { false } }
                add(.browser, app, pid)
            } else if let document {
                items.removeAll { if case .document(let u) = $0.kind { u == document } else { false } }
                add(.document(document), app, pid)
            } else if wasLast {
                items.removeAll { if case .window = $0.kind { $0.pid == pid } else { false } }
                add(.window, app, pid)
            }
        }
    }

    private func add(_ kind: ClosedItem.Kind, _ app: Running, _ pid: pid_t) {
        var icon = app.icon
        if case .document(let url) = kind { icon = NSWorkspace.shared.icon(forFile: url.path) }
        items.insert(ClosedItem(kind: kind, app: app.url, bundleID: app.id, appName: app.name, pid: pid, icon: icon), at: 0)
        if items.count > Self.limit { items.removeLast(items.count - Self.limit) }
    }

    // MARK: Bringing back

    /// The shortcut. In a browser it means the last tab, unless something else was closed just now.
    func reopenLast() {
        if let front = NSWorkspace.shared.frontmostApplication, let id = front.bundleIdentifier, Self.isBrowser(id) {
            var justClosed = false
            if let first = items.first, Date().timeIntervalSince(first.date) < 15 {
                if case .browser = first.kind {} else { justClosed = true }
            }
            if !justClosed {
                items.removeAll { if case .browser = $0.kind { $0.bundleID == id } else { false } }
                pressReopenTab(front.processIdentifier)
                return
            }
        }
        while let item = items.first {
            if reopen(item) { return }
        }
        if trusted { onMessage("Nichts zum Zurückholen", "Seit dem Start wurde nichts geschlossen", nil) }
        else { explainTrust() }
    }

    /// Returns false if the item no longer exists. Either way it leaves the list.
    @discardableResult
    func reopen(_ item: ClosedItem) -> Bool {
        items.removeAll { $0.id == item.id }
        let config = NSWorkspace.OpenConfiguration()
        let exists = { (url: URL) in FileManager.default.fileExists(atPath: url.path) }
        switch item.kind {
        case .document(let url):
            guard exists(url) else { return false }
            NSWorkspace.shared.open([url], withApplicationAt: item.app, configuration: config)
        case .app(let docs):
            guard exists(item.app) else { return false }
            // If macOS restores windows by itself, opening the documents too could show them twice.
            let restores = CFPreferencesCopyAppValue("NSQuitAlwaysKeepsWindows" as CFString, kCFPreferencesAnyApplication) as? Bool ?? false
            let files = restores ? [] : docs.filter(exists)
            if files.isEmpty { NSWorkspace.shared.openApplication(at: item.app, configuration: config) }
            else { NSWorkspace.shared.open(files, withApplicationAt: item.app, configuration: config) }
        case .window:
            // Same as clicking the Dock icon: the app shows its main window again.
            guard exists(item.app) else { return false }
            NSWorkspace.shared.openApplication(at: item.app, configuration: config)
        case .browser:
            guard let app = NSRunningApplication(processIdentifier: item.pid), !app.isTerminated else { return false }
            app.activate()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.pressReopenTab(item.pid) }
        }
        return true
    }

    private func pressReopenTab(_ pid: pid_t) {
        guard trusted else { explainTrust(); return }
        let source = CGEventSource(stateID: .privateState)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(Shortcut.keyCode(for: "t") ?? kVK_ANSI_T), keyDown: down)
            // Set explicitly: the user is still holding the keys of the shortcut.
            e?.flags = [.maskCommand, .maskShift]
            e?.postToPid(pid)
        }
    }

    private func explainTrust() {
        onMessage("Bedienungshilfen fehlen", "Für Fenster und Tabs nötig", Self.settingsURL)
    }

    // MARK: Shortcut

    /// While a new shortcut is being recorded, the old one must not fire.
    func pauseShortcut(_ paused: Bool) { if paused { hotKey = nil } else { register() } }

    private func register() {
        hotKey = nil // give the old one back first
        guard enabled, let key = shortcut.key else { shortcutTaken = false; return }
        hotKey = HotKey(keyCode: key.code, modifiers: key.modifiers) { [weak self] in self?.reopenLast() }
        shortcutTaken = hotKey == nil
    }
}

// MARK: - Shortcut

struct Shortcut: Equatable {
    struct Key: Equatable { var code: Int; var modifiers: NSEvent.ModifierFlags }
    /// nil: switched off.
    var key: Key?

    static let used: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
    /// ⌥⌘Z. Where Z sits depends on the keyboard layout.
    static var standard: Shortcut { Shortcut(key: .init(code: keyCode(for: "z") ?? kVK_ANSI_Z, modifiers: [.command, .option])) }

    static var saved: Shortcut {
        guard let v = UserDefaults.standard.array(forKey: "reopenShortcut") as? [Int] else { return standard }
        return v.count == 2 ? Shortcut(key: .init(code: v[0], modifiers: .init(rawValue: UInt(v[1])))) : Shortcut(key: nil)
    }
    func save() {
        if self == .standard { UserDefaults.standard.removeObject(forKey: "reopenShortcut") }
        else { UserDefaults.standard.set(key.map { [$0.code, Int($0.modifiers.rawValue)] } ?? [], forKey: "reopenShortcut") }
    }

    var label: String {
        guard let key else { return "Aus" }
        let m = key.modifiers
        return (m.contains(.control) ? "⌃" : "") + (m.contains(.option) ? "⌥" : "") + (m.contains(.shift) ? "⇧" : "")
            + (m.contains(.command) ? "⌘" : "") + Self.name(key.code)
    }

    private static func name(_ code: Int) -> String {
        let special = [kVK_Space: "Leertaste", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫", kVK_ForwardDelete: "⌦",
                       kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
                       kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟",
                       kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
                       kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12"]
        return special[code] ?? character(code)?.uppercased() ?? "Taste \(code)"
    }

    static func keyCode(for c: String) -> Int? { (0..<50).first { character($0) == c } }

    /// What a key types in the current keyboard layout.
    private static func character(_ code: Int) -> String? {
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        return data.withUnsafeBytes { bytes in
            guard let layout = bytes.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return nil }
            var dead: UInt32 = 0, length = 0
            var chars = [UniChar](repeating: 0, count: 4)
            guard UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                                 OptionBits(kUCKeyTranslateNoDeadKeysMask), &dead, 4, &length, &chars) == noErr, length > 0 else { return nil }
            return String(utf16CodeUnits: chars, count: length)
        }
    }
}

/// System-wide shortcut; needs no permission. Given back when released.
@MainActor
private final class HotKey {
    private static var actions: [UInt32: () -> Void] = [:]
    private static var nextID: UInt32 = 1
    private static var installed = false
    private let id: UInt32
    nonisolated(unsafe) private let ref: EventHotKeyRef

    init?(keyCode: Int, modifiers: NSEvent.ModifierFlags, action: @escaping () -> Void) {
        if !Self.installed {
            Self.installed = true
            var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
                var hk = EventHotKeyID()
                GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                                  MemoryLayout<EventHotKeyID>.size, nil, &hk)
                let id = hk.id
                MainActor.assumeIsolated { HotKey.actions[id]?() }
                return noErr
            }, 1, &type, nil, nil)
        }
        var carbon = 0
        if modifiers.contains(.command) { carbon |= cmdKey }
        if modifiers.contains(.option) { carbon |= optionKey }
        if modifiers.contains(.control) { carbon |= controlKey }
        if modifiers.contains(.shift) { carbon |= shiftKey }
        var ref: EventHotKeyRef?
        let id = Self.nextID
        let status = RegisterEventHotKey(UInt32(keyCode), UInt32(carbon), EventHotKeyID(signature: 0x4D4E_5443, id: id),
                                         GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, let ref else { dlog("reopen: hot key failed (\(status))"); return nil }
        Self.nextID += 1
        self.id = id
        self.ref = ref
        Self.actions[id] = action
    }

    deinit {
        UnregisterEventHotKey(ref)
        let id = id
        DispatchQueue.main.async { MainActor.assumeIsolated { _ = HotKey.actions.removeValue(forKey: id) } }
    }
}

// MARK: - Watching windows

/// Follows the windows of other apps through the accessibility API. All of it runs on one thread of its own,
/// because every question waits for the other app, which may be hanging.
final class WindowWatcher: @unchecked Sendable {
    enum Event: Sendable {
        case opened(URL)
        case closed(pid_t, document: URL?, wasLast: Bool)
    }
    /// Called on the watcher's thread. Set before anything is attached.
    var onEvent: @Sendable (Event) -> Void = { _ in }

    private struct Window { let element: AXUIElement; var standard: Bool; var document: URL? }
    private final class App {
        let element: AXUIElement
        let observer: AXObserver
        var windows: [Window] = []
        init(_ e: AXUIElement, _ o: AXObserver) { element = e; observer = o }
    }
    private var apps: [pid_t: App] = [:]
    private var loop: CFRunLoop!

    init() {
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [unowned self] in
            loop = CFRunLoopGetCurrent()
            // Something has to be in the loop, or it ends right away.
            let keep = CFRunLoopTimerCreateWithHandler(nil, .greatestFiniteMagnitude, 0, 0, 0) { _ in }
            CFRunLoopAddTimer(loop, keep, .defaultMode)
            AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.5)
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "WindowWatcher"
        thread.start()
        ready.wait()
    }

    private func perform(_ body: @escaping () -> Void) {
        CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue, body)
        CFRunLoopWakeUp(loop)
    }
    private func after(_ seconds: Double, _ body: @escaping () -> Void) {
        CFRunLoopAddTimer(loop, CFRunLoopTimerCreateWithHandler(nil, CFAbsoluteTimeGetCurrent() + seconds, 0, 0, 0) { _ in body() }, .defaultMode)
    }

    // MARK: From the main thread

    func attach(_ pid: pid_t) { perform { self.connect(pid, tries: 5) } }

    /// Hands over the documents that were still open.
    func detach(_ pid: pid_t, _ done: @escaping @Sendable ([URL]) -> Void) {
        perform {
            let app = self.apps.removeValue(forKey: pid)
            if let app { self.disconnect(app) }
            done(app?.windows.filter(\.standard).compactMap(\.document) ?? [])
        }
    }

    func detachAll() {
        perform {
            self.apps.values.forEach(self.disconnect)
            self.apps = [:]
        }
    }

    // MARK: On the watcher's thread

    private func disconnect(_ app: App) {
        CFRunLoopRemoveSource(loop, AXObserverGetRunLoopSource(app.observer), .defaultMode)
    }

    private func connect(_ pid: pid_t, tries: Int) {
        guard apps[pid] == nil else { return }
        var made: AXObserver?
        let callback: AXObserverCallback = { _, element, name, me in
            Unmanaged<WindowWatcher>.fromOpaque(me!).takeUnretainedValue().received(name as String, element)
        }
        guard AXObserverCreate(pid, callback, &made) == .success, let observer = made else { return }
        let element = AXUIElementCreateApplication(pid)
        let me = Unmanaged.passUnretained(self).toOpaque()
        guard AXObserverAddNotification(observer, element, kAXWindowCreatedNotification as CFString, me) == .success else {
            // Just launched apps aren't ready yet.
            if tries > 1, kill(pid, 0) == 0 { after(1) { self.connect(pid, tries: tries - 1) } }
            return
        }
        // Windows on other spaces aren't listed; they are picked up once they get the focus.
        AXObserverAddNotification(observer, element, kAXFocusedWindowChangedNotification as CFString, me)
        AXObserverAddNotification(observer, element, kAXMainWindowChangedNotification as CFString, me)
        CFRunLoopAddSource(loop, AXObserverGetRunLoopSource(observer), .defaultMode)
        let app = App(element, observer)
        apps[pid] = app
        listed(app).forEach { track($0, app) }
    }

    private func received(_ name: String, _ element: AXUIElement) {
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success, let app = apps[pid] else { return }
        if name == kAXUIElementDestroyedNotification { destroyed(element, app, pid); return }
        track(element, app)
        // Many apps set the document only after the window has appeared.
        if name == kAXWindowCreatedNotification { after(1) { [weak app] in if let app { self.track(element, app) } } }
    }

    /// Adds a window or reads its document again.
    private func track(_ element: AXUIElement, _ app: App) {
        guard value(element, kAXRoleAttribute) as? String == kAXWindowRole else { return }
        let i: Int
        if let known = app.windows.firstIndex(where: { CFEqual($0.element, element) }) { i = known } else {
            let me = Unmanaged.passUnretained(self).toOpaque()
            guard AXObserverAddNotification(app.observer, element, kAXUIElementDestroyedNotification as CFString, me) == .success else { return }
            AXObserverAddNotification(app.observer, element, kAXTitleChangedNotification as CFString, me)
            app.windows.append(Window(element: element, standard: false, document: nil))
            i = app.windows.count - 1
        }
        app.windows[i].standard = value(element, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole
        let before = app.windows[i].document
        let now = Self.file(value(element, kAXDocumentAttribute) as? String)
        app.windows[i].document = now
        if let now, now != before { onEvent(.opened(now)) }
    }

    private func destroyed(_ element: AXUIElement, _ app: App, _ pid: pid_t) {
        guard let i = app.windows.firstIndex(where: { CFEqual($0.element, element) }) else { return }
        let left = listed(app).contains { !CFEqual($0, element) && value($0, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole }
        // Switching between window tabs hides a window that still exists; the tab taking its place is listed.
        var role: AnyObject?
        if left, AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role) == .success { return }
        let window = app.windows.remove(at: i)
        guard window.standard else { return }
        onEvent(.closed(pid, document: window.document, wasLast: !left && !app.windows.contains(where: \.standard)))
    }

    private func listed(_ app: App) -> [AXUIElement] { value(app.element, kAXWindowsAttribute) as? [AXUIElement] ?? [] }

    private func value(_ e: AXUIElement, _ name: String) -> AnyObject? {
        var v: AnyObject?
        return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
    }

    /// Only files and folders; web addresses are ignored.
    static func file(_ text: String?) -> URL? {
        guard let text, !text.isEmpty else { return nil }
        if text.hasPrefix("/") { return URL(fileURLWithPath: text).standardizedFileURL }
        guard let c = URLComponents(string: text), c.scheme == "file", !c.path.isEmpty else { return nil }
        return URL(fileURLWithPath: c.path).standardizedFileURL
    }
}

// MARK: - Views

/// List of closed windows and apps on the shelf page.
struct ClosedView: View {
    @ObservedObject var model: ReopenModel
    /// Called after something was brought back.
    let onOpen: () -> Void

    var body: some View {
        if !model.enabled {
            ShelfHint(text: "Merkt sich geschlossene Fenster und beendete Apps, bis MacNotch beendet wird, und holt sie mit \(model.shortcut.label) zurück.",
                      button: "Einschalten") { model.enabled = true }
        } else if model.items.isEmpty {
            if model.trusted { ShelfHint(text: "Noch nichts geschlossen") } else {
                ShelfHint(text: "Beendete Apps erscheinen hier von selbst. Für Fenster und Browser-Tabs braucht MacNotch die Berechtigung „Bedienungshilfen“.",
                          button: "Erlauben …") { model.askForTrust(); onOpen() }
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                if !model.trusted {
                    Button { model.askForTrust(); onOpen() } label: {
                        Label("Für Fenster und Browser-Tabs „Bedienungshilfen“ erlauben", systemImage: "lock.fill")
                            .font(.system(size: 11, weight: .medium)).foregroundStyle(.orange).lineLimit(1)
                    }
                    .buttonStyle(PressStyle())
                }
                ScrollView(showsIndicators: false) {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 2), spacing: 2) {
                        ForEach(model.items) { item in
                            ClosedRow(item: item) { if model.reopen(item) { onOpen() } else { NSSound.beep() } }
                                .contextMenu { Button("Liste leeren") { model.clear() } }
                        }
                    }
                }
            }
        }
    }
}

private struct ClosedRow: View {
    let item: ClosedItem
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(nsImage: item.icon).resizable().frame(width: 22, height: 22)
                VStack(alignment: .leading, spacing: 0) {
                    Text(item.title).font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.middle)
                    Text(item.detail).font(.system(size: 10)).foregroundStyle(.white.opacity(Style.dim)).lineLimit(1)
                }
                Spacer(minLength: 0)
                if hover { Image(systemName: "arrow.uturn.backward").font(.system(size: 11, weight: .semibold)) }
            }
            .padding(.horizontal, 6)
            .frame(height: 34)
            .background(.white.opacity(hover ? Style.fill : 0), in: RoundedRectangle(cornerRadius: Style.radiusM, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
        .onHover { hover = $0 }
        .help("Zurückholen")
    }
}

/// Settings row that records a new shortcut.
struct ShortcutField: View {
    @ObservedObject var model: ReopenModel
    @State private var monitor: Any?

    var body: some View {
        HStack(spacing: 8) {
            Button(monitor == nil ? model.shortcut.label : "Tasten drücken …") { monitor == nil ? record() : finish() }
                .help("Klicken und neue Tasten drücken; esc bricht ab, ⌫ schaltet den Kurzbefehl aus")
            if model.shortcut != .standard {
                Button("Zurücksetzen") { finish(); model.shortcut = .standard }
            }
        }
        .onDisappear(perform: finish)
    }

    private func record() {
        model.pauseShortcut(true)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            let mods = e.modifierFlags.intersection(Shortcut.used), code = Int(e.keyCode)
            if mods.isEmpty, code == kVK_Escape { finish() }
            else if mods.isEmpty, code == kVK_Delete { finish(); model.shortcut = Shortcut(key: nil) }
            else if mods.contains(.command) || mods.contains(.control) {
                finish()
                model.shortcut = Shortcut(key: .init(code: code, modifiers: mods))
            } else { NSSound.beep() } // without ⌘ or ⌃ it would get in the way of typing
            return nil
        }
    }

    private func finish() {
        guard let m = monitor else { return }
        NSEvent.removeMonitor(m)
        monitor = nil
        model.pauseShortcut(false)
    }
}
