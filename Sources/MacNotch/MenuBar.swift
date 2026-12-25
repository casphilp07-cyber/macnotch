import AppKit
import ApplicationServices
import os

/// The part of the menu bar nothing else uses, as distances from the screen's left edge.
struct MenuBarRoom: Equatable {
    /// Where the menus of the active app end.
    var start: CGFloat
    /// Where the status icons begin (or menus that macOS moved to the right of the notch).
    var end: CGFloat
    /// Remembered or built in instead of measured just now.
    var assumed = false
}

/// Measures the menu bar, so the closed notch can keep clear of menus. Reading an app's menus needs the
/// Accessibility permission. Without it, the last measurement of that app counts, then the built-in list.
/// For any other app `room` is nil: the notch stays as it is and draws back when the pointer comes near the menus.
@MainActor
final class MenuBarModel {
    private static let log = Logger(subsystem: "MacNotch", category: "menubar")
    var onChange: (MenuBarRoom?) -> Void = { _ in }
    private var room: MenuBarRoom?
    /// Set by AppState whenever the display changes.
    var screen: NSScreen?
    var notchMid: CGFloat?

    private let queue = DispatchQueue(label: "macnotch.menubar", qos: .utility)
    private var timer: Timer?
    private var owner: NSKeyValueObservation?
    private var busy = false
    private var again = false
    private var lastReason = ""
    private var lastOwn: [CGRect]?
    /// Asking every app for its status icons is slow, so that happens rarely.
    private var icons: [CGRect] = []
    private var iconsRead = Date.distantPast

    func start() {
        owner = NSWorkspace.shared.observe(\.menuBarOwningApplication) { [weak self] _, _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.refresh() } }
        }
        // Menus also change within an app, and macOS doesn't announce that.
        let t = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
        t.tolerance = 0.5
        RunLoop.main.add(t, forMode: .common)
        timer = t
        refresh()
    }

    func refresh() {
        guard !busy else { again = true; return }
        guard let screen, let primary = NSScreen.screens.first else { publish(nil, "no display"); return }
        // Accessibility counts from the top left of the primary display.
        let flip: (CGRect) -> CGRect = { CGRect(x: $0.minX, y: primary.frame.maxY - $0.maxY, width: $0.width, height: $0.height) }
        let displays = NSScreen.screens.map { flip($0.frame) }
        let target = flip(screen.frame)
        guard Self.isVisible(on: target) else { publish(nil, "menu bar hidden"); return }

        let me = ProcessInfo.processInfo.processIdentifier
        guard let app = NSWorkspace.shared.menuBarOwningApplication?.processIdentifier, app != me else { return }
        // Only ask apps we may read: with "ask first", every try would bring up a system dialog.
        let id = NSRunningApplication(processIdentifier: app)?.bundleIdentifier
        let everywhere = AccessibilityAccess.everywhere
        var others: [pid_t]?
        if everywhere, Date().timeIntervalSince(iconsRead) > 20 {
            iconsRead = Date()
            others = NSWorkspace.shared.runningApplications.map(\.processIdentifier).filter { $0 > 0 && $0 != me }
        }
        // Our own icon: asked directly, not through Accessibility.
        let own = NSApp.windows.filter { $0.className.contains("StatusBarWindow") }.map { flip($0.frame) }
        // Other apps' icons are unknown without full access: leave room for a few next to ours.
        // Newer systems don't tell where ours is either; then the right quarter counts as taken.
        let ownStart = own.filter { target.contains(CGPoint(x: $0.midX, y: $0.midY)) && $0.minX > target.midX }.map(\.minX).min()
        let iconStart = min(ownStart.map { $0 - 110 } ?? .infinity, target.minX + target.width * 0.72)
        let guess = everywhere ? [] : [CGRect(x: iconStart, y: target.minY, width: 20, height: 20)]
        let known = icons, notchMid = notchMid
        let key = "\(id ?? "?")|\(Int(target.width))|\(Int(notchMid ?? 0))"
        guard AccessibilityAccess.allowed(for: id) else {
            guard let ends = Self.saved[key] ?? Self.known[key], let start = ends.first, let end = ends.last else {
                publish(nil, "unknown app \(id ?? "?")")
                return
            }
            var menus = [CGRect(x: target.minX + start - 1, y: target.minY, width: 1, height: 20)]
            if end < target.width { menus.append(CGRect(x: target.minX + end, y: target.minY, width: 1, height: 20)) }
            var room = Self.room(menus: menus, icons: own + guess, displays: displays, target: target, notchMid: notchMid)
            room?.assumed = true
            if own != lastOwn { lastOwn = own; Self.log.notice("Own icon: \(own.map { "\($0)" }.joined(separator: " "), privacy: .public)") }
            publish(room, "known for \(id ?? "?")")
            return
        }
        busy = true
        queue.async { [weak self] in
            let menus = Self.frames(app, kAXMenuBarAttribute)
            let icons = others.map { $0.flatMap { Self.frames($0, "AXExtrasMenuBar") ?? [] } } ?? known
            let room = menus.flatMap { Self.room(menus: $0, icons: icons + own + guess, displays: displays, target: target, notchMid: notchMid) }
            let ends = menus.flatMap { Self.room(menus: $0, icons: [], displays: displays, target: target, notchMid: notchMid) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if let ends, Self.saved[key] != [ends.start, ends.end] { Self.saved[key] = [ends.start, ends.end] }
                    guard let self else { return }
                    self.icons = icons
                    self.busy = false
                    // An app that doesn't answer right now keeps the last known layout.
                    self.publish(menus == nil ? self.room : room, "\(menus?.count ?? -1) menus of \(app): \(menus?.last.map { "\($0)" } ?? "-")")
                    if self.again { self.again = false; self.refresh() }
                }
            }
        }
    }

    /// Read off screenshots (German menus, 1470 points wide): end of the menus, start of those right of the notch.
    private static let known: [String: [CGFloat]] = [
        "com.apple.Terminal|1470|735": [456, 1470],
        "com.apple.Preview|1470|735": [632, 1470],
        "com.apple.Safari|1470|735": [627, 834],
    ]
    /// Where the menus of each app ended, by app and display: they hardly ever change.
    private static var saved = UserDefaults.standard.dictionary(forKey: "menuEnds") as? [String: [CGFloat]] ?? [:] {
        didSet { UserDefaults.standard.set(saved, forKey: "menuEnds") }
    }

    private func publish(_ new: MenuBarRoom?, _ reason: String) {
        if reason != lastReason {
            Self.log.notice("Menu bar \(new.map { "\($0.start) – \($0.end)" } ?? "unknown", privacy: .public) (\(reason, privacy: .public))")
        }
        lastReason = reason
        guard new != room else { return }
        room = new
        onChange(new)
    }

    /// False in full screen or while the menu bar is hidden: then there is nothing to keep clear of.
    private static func isVisible(on display: CGRect) -> Bool {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.contains { w in
            guard w[kCGWindowLayer as String] as? Int == Int(CGWindowLevelForKey(.mainMenuWindow)),
                  let d = w[kCGWindowBounds as String] as? NSDictionary, let b = CGRect(dictionaryRepresentation: d) else { return false }
            return abs(b.minX - display.minX) < 2 && abs(b.width - display.width) < 2
                && b.height < 60 && b.minY <= display.minY + 2 && b.maxY > display.minY + 12
        }
    }

    nonisolated static func room(menus: [CGRect], icons: [CGRect], displays: [CGRect], target: CGRect,
                                 notchMid: CGFloat?) -> MenuBarRoom? {
        // The active menu bar may be on another display: menus keep their distance to the left edge there, icons to the right.
        func display(_ r: CGRect) -> CGRect? {
            displays.first { (($0.minX)..<($0.maxX)).contains(r.midX) && abs(r.minY - $0.minY) < 45 }
        }
        var start: CGFloat = 0, end = target.width
        for r in menus where r.width > 0 {
            guard let d = display(r) else { continue }
            if let notchMid, r.midX - d.minX > notchMid { end = min(end, r.minX - d.minX) } else { start = max(start, r.maxX - d.minX) }
        }
        guard start > 0 else { return nil }
        for r in icons where r.width > 0 && r.width < 500 {
            guard let d = display(r) else { continue }
            let x = target.width - (d.maxX - r.minX)
            // Icons that don't fit are parked under the menus or the notch.
            if x >= max(start - 1, notchMid ?? 0) { end = min(end, x) }
        }
        return end > start ? MenuBarRoom(start: start, end: end) : MenuBarRoom(start: start, end: start)
    }

    /// nil if the app doesn't answer or has no such menu bar.
    nonisolated private static func frames(_ pid: pid_t, _ attribute: String) -> [CGRect]? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        guard let bar = value(app, attribute), CFGetTypeID(bar) == AXUIElementGetTypeID(),
              let items = value(bar as! AXUIElement, kAXChildrenAttribute) as? [AXUIElement] else { return nil }
        return items.compactMap { item in
            guard let f = value(item, "AXFrame"), CFGetTypeID(f) == AXValueGetTypeID() else { return nil }
            var r = CGRect.zero
            return AXValueGetValue(f as! AXValue, .cgRect, &r) ? r : nil
        }
    }

    nonisolated private static func value(_ e: AXUIElement, _ name: String) -> AnyObject? {
        var v: AnyObject?
        return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
    }
}

/// Since macOS 27.3 Accessibility can be allowed for single apps, and `AXIsProcessTrusted()` is already true
/// once one of them is. The keys are looked up at run time, because older SDKs don't have them.
enum AccessibilityAccess {
    private static func constant(_ name: String) -> CFString? {
        guard let p = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) else { return nil } // RTLD_DEFAULT
        return p.assumingMemoryBound(to: Unmanaged<CFString>?.self).pointee?.takeUnretainedValue()
    }
    private static let targetKey = constant("kAXTrustedCheckOptionTargetBundleIdentifier")
    private static let allTargets = constant("kAXTrustedCheckTargetAllApplications")

    private static func check(_ target: CFString) -> Bool {
        guard let targetKey else { return AXIsProcessTrusted() }
        return AXIsProcessTrustedWithOptions([targetKey as String: target as String] as CFDictionary)
    }
    static var everywhere: Bool { AXIsProcessTrusted() && (allTargets.map(check) ?? true) }
    static func allowed(for bundleID: String?) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        return everywhere || (bundleID.map { check($0 as CFString) } ?? false)
    }
    static var isPerApp: Bool { targetKey != nil && allTargets != nil }
    /// Brings up the system's question for this one app.
    static func request(_ bundleID: String) {
        var options: [String: Any] = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        if let targetKey { options[targetKey as String] = bundleID }
        _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
    }
}

/// Where the parts of the closed notch go.
struct CompactLayout: Equatable {
    enum Place { case both, left, right }
    var place = Place.both
    /// Width of the icon part and of the text part.
    var icon: CGFloat
    var text: CGFloat
    var showLabel = true
}
