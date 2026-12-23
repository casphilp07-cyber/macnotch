import AppKit
import SwiftUI
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var panel: NotchPanel!
    /// The app logo as a monochrome outline: a rounded square with the notch hanging from its top edge.
    private static let menuBarIcon: NSImage = {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            NSColor.black.set()
            let frame = NSBezierPath(roundedRect: NSRect(x: 2, y: 2, width: 14, height: 14), xRadius: 4, yRadius: 4)
            frame.lineWidth = 1.5
            frame.stroke()
            NSBezierPath(roundedRect: NSRect(x: 5.5, y: 9, width: 7, height: 7), xRadius: 2, yRadius: 2).fill()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "MacNotch"
        return image
    }()

    private var statusItem: NSStatusItem!
    let state = AppState.shared

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleURL(_:reply:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        panel = NotchPanel()
        let host = FirstMouseHostingView(rootView: NotchRootView(state: state))
        host.sizingOptions = []
        panel.contentView = host
        state.panel = panel
        installEditMenu()
        state.layout()
        panel.orderFrontRegardless()
        state.start()
        setupStatusItem()

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.state.layout() }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Don't leave "Nicht stören" switched on when quitting during a focus round.
        if state.timer.linkDND, state.timer.isRunning { DoNotDisturb.set(false) }
    }

    // MARK: URL scheme  macnotch://done?agent=…&project=…   macnotch://notify?title=…&subtitle=…&symbol=…

    @objc func handleURL(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let str = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
              let comps = URLComponents(string: str) else { return }
        dlog("url: \(str)")
        var q: [String: String] = [:]
        comps.queryItems?.forEach { q[$0.name] = $0.value }
        switch comps.host {
        case "spotify-callback":
            if let url = URL(string: str) { SpotifyAPI.shared.handleCallback(url) }
            state.open(page: .media)
        case "done":
            let agent = q["agent"] ?? "Claude Code"
            state.showAlert(.init(
                id: "agent-\(UUID().uuidString)",
                left: .symbol("checkmark.circle.fill", .green),
                rightText: "Fertig",
                title: q["title"] ?? "\(agent) · fertig",
                subtitle: q["subtitle"] ?? q["project"] ?? q["message"],
                isDetail: q["compact"] == nil,
                page: .coding, session: q["session"]
            ), duration: 5)
            NSSound(named: "Glass")?.play()
        case "failed":
            state.showAlert(.init(
                id: "failed-\(UUID().uuidString)",
                left: .symbol("xmark.circle.fill", .red),
                title: q["title"] ?? "Fehlgeschlagen",
                subtitle: q["subtitle"],
                isDetail: true,
                page: .coding, session: q["session"]
            ), duration: 7)
            NSSound(named: "Basso")?.play()
        case "waiting":
            state.showAlert(.init(
                id: "waiting-\(UUID().uuidString)",
                left: .symbol("hand.raised.fill", .orange),
                title: q["title"] ?? "Wartet auf dich",
                subtitle: q["subtitle"],
                isDetail: true,
                page: .coding, session: q["session"]
            ), duration: 10)
            NSSound(named: "Ping")?.play()
        case "notify":
            state.showAlert(.init(
                id: "notify-\(UUID().uuidString)",
                left: .symbol(q["symbol"] ?? "bell.fill", .orange),
                rightText: nil,
                title: q["title"] ?? "Hinweis",
                subtitle: q["subtitle"],
                isDetail: true
            ), duration: 5)
        case "debug-search":
            Task { let r = await SpotifyAPI.shared.search(q["q"] ?? "billions"); dlog("debug-search: \(r.tracks.count) songs, \(r.artists.count) artists, \(r.albums.count) albums, \(r.playlists.count) playlists") }
        case "debug-event":
            state.previewEventWarning()
        case "debug-queue":
            Task {
                let q = await SpotifyAPI.shared.queue()
                dlog("debug-queue: \(q.map { "\($0.count) items: " + $0.prefix(5).map(\.title).joined(separator: " / ") } ?? "failed")")
            }
        case "open":
            state.open(page: HomePage(rawValue: q["page"] ?? "") ?? .media)
        default: break
        }
    }

    /// Menu-bar-only apps have no Edit menu, so ⌘C/⌘V/⌘X/⌘A/⌘Z never reach text fields.
    /// A main menu with the standard edit items fixes that (it's never visible).
    private func installEditMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem(); main.addItem(appItem)
        let appMenu = NSMenu(); appItem.submenu = appMenu
        appMenu.addItem(withTitle: "MacNotch beenden", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let editItem = NSMenuItem(); main.addItem(editItem)
        let edit = NSMenu(title: "Bearbeiten"); editItem.submenu = edit
        edit.addItem(withTitle: "Widerrufen", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Wiederholen", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Ausschneiden", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Kopieren", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Einsetzen", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Alles auswählen", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        NSApp.mainMenu = main
    }

    // MARK: Menu bar

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = Self.menuBarIcon
        rebuildMenu()
    }

    func rebuildMenu() {
        let menu = NSMenu()
        menu.addItem(item("Home öffnen", #selector(openHome)))
        menu.addItem(.separator())

        let preview = NSMenu()
        preview.addItem(item("Lautstärke", #selector(previewVolume)))
        preview.addItem(item("Ladegerät", #selector(previewCharging)))
        preview.addItem(item("Fokus beendet", #selector(previewTimer)))
        preview.addItem(item("Claude Code fertig", #selector(previewAgent)))
        preview.addItem(item("Claude wartet", #selector(previewWaiting)))
        preview.addItem(item("Befehl fehlgeschlagen", #selector(previewFailed)))
        preview.addItem(item("Sperrbildschirm-Musik", #selector(previewLock)))
        preview.addItem(item("Termin in 5 min", #selector(previewEvent)))
        let previewItem = NSMenuItem(title: "Vorschau", action: nil, keyEquivalent: "")
        previewItem.submenu = preview
        menu.addItem(previewItem)
        menu.addItem(.separator())

        menu.addItem(toggle("Bei Hover öffnen", state.hoverToExpand, #selector(toggleHover)))
        menu.addItem(toggle("Lautstärke-HUD", state.showVolumeHUD, #selector(toggleVolume)))
        menu.addItem(toggle("Akku-Alerts", state.showBatteryAlerts, #selector(toggleBattery)))
        menu.addItem(toggle("Ladestand dauerhaft zeigen", state.showChargingLive, #selector(toggleChargingLive)))
        menu.addItem(toggle("Coding-Status in der Notch", state.showCodingLive, #selector(toggleCoding)))
        menu.addItem(toggle("Musik auf Sperrbildschirm", state.lockScreen.enabled, #selector(toggleLock)))
        menu.addItem(toggle("Beim Login starten", SMAppService.mainApp.status == .enabled, #selector(toggleLogin)))
        menu.addItem(.separator())
        menu.addItem(SpotifyAPI.shared.connected
                     ? item("Spotify trennen", #selector(spotifyDisconnect))
                     : item("Spotify verbinden …", #selector(spotifyConnect)))
        menu.addItem(item("Claude-Code-Hook kopieren", #selector(copyHook)))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "MacNotch beenden", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu
    }

    private func item(_ title: String, _ sel: Selector) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: sel, keyEquivalent: "")
        i.target = self
        return i
    }

    private func toggle(_ title: String, _ on: Bool, _ sel: Selector) -> NSMenuItem {
        let i = item(title, sel)
        i.state = on ? .on : .off
        return i
    }

    @objc func openHome() { state.open(page: state.page) }
    @objc func previewVolume() { state.previewVolume() }
    @objc func previewCharging() { state.battery.preview() }
    @objc func previewTimer() { state.timer.onFinish?(.work, .shortBreak) }
    @objc func previewAgent() {
        if let url = URL(string: "macnotch://done?agent=Claude%20Code&project=MacNotch") { NSWorkspace.shared.open(url) }
    }
    @objc func previewWaiting() {
        if let url = URL(string: "macnotch://waiting?title=Claude%20wartet%20auf%20dich&subtitle=MacNotch") { NSWorkspace.shared.open(url) }
    }
    @objc func previewFailed() {
        if let url = URL(string: "macnotch://failed?title=npm%20build%20%C2%B7%20fehlgeschlagen&subtitle=Code%201%20%C2%B7%2042%20s") { NSWorkspace.shared.open(url) }
    }
    @objc func previewEvent() { state.previewEventWarning() }
    @objc func previewLock() { state.lockScreen.preview() }
    @objc func toggleLock() { state.lockScreen.enabled.toggle(); rebuildMenu() }
    @objc func toggleHover() { state.hoverToExpand.toggle(); rebuildMenu() }
    @objc func toggleVolume() { state.showVolumeHUD.toggle(); rebuildMenu() }
    @objc func toggleBattery() { state.showBatteryAlerts.toggle(); rebuildMenu() }
    @objc func toggleChargingLive() { state.showChargingLive.toggle(); rebuildMenu() }
    @objc func toggleCoding() { state.showCodingLive.toggle(); rebuildMenu() }
    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch { NSLog("Login item: \(error)") }
        rebuildMenu()
    }
    @objc func spotifyConnect() { SpotifyAPI.shared.promptConnect(); rebuildMenu() }
    @objc func spotifyDisconnect() { SpotifyAPI.shared.disconnect(); rebuildMenu() }

    @objc func copyHook() {
        // "hooks" and "statusLine" for ~/.claude/settings.json; the scripts ship inside the app.
        let script = Bundle.main.resourceURL?.appendingPathComponent("scripts/claude-hook.sh").path ?? ""
        let dir = (script as NSString).deletingLastPathComponent
        func entry(_ file: String, timeout: Int = 10, matcher: String? = nil) -> [[String: Any]] {
            var e: [String: Any] = ["hooks": [["type": "command", "command": "'\(dir)/\(file)'", "timeout": timeout]]]
            if let matcher { e["matcher"] = matcher }
            return [e]
        }
        var hooks: [String: Any] = [:]
        for name in ["SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "Stop", "SessionEnd", "SubagentStart", "SubagentStop"] { hooks[name] = entry("claude-hook.sh") }
        hooks["Notification"] = entry("claude-hook.sh", matcher: "permission_prompt|elicitation_dialog")
        hooks["PermissionRequest"] = entry("permission-hook.sh", timeout: 600)
        let config: [String: Any] = ["hooks": hooks, "statusLine": ["type": "command", "command": "'\(dir)/statusline.sh'"]]
        guard let data = try? JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let json = String(data: data, encoding: .utf8) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(json, forType: .string)
    }
}

// MARK: - Panel

/// Lets the very first click on the (inactive) panel trigger buttons and taps.
final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class NotchPanel: NSPanel {
    static let size = CGSize(width: 760, height: 360)

    init() {
        super.init(contentRect: CGRect(origin: .zero, size: Self.size),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        isMovable = false
        isFloatingPanel = true
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        ignoresMouseEvents = true
        // Must come after isFloatingPanel, which silently resets the level to .floating.
        // Above the menu bar (on newer macOS the menu bar sits higher than .mainMenu + n).
        level = .screenSaver
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}
