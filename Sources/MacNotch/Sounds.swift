import AppKit

/// Sounds for messages; can be switched off altogether or per function.
@MainActor
enum Sounds {
    static let allKey = "sounds"
    /// Functions that make a sound.
    static let pages: [HomePage] = [.timer, .calendar, .coding]
    static func key(_ p: HomePage) -> String { "sounds.\(p.rawValue)" }

    static func isOn(_ key: String) -> Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }

    static func play(_ name: String, for page: HomePage) {
        guard AppState.shared.isOn(page), isOn(allKey), isOn(key(page)) else { return }
        NSSound(named: name)?.play()
    }
}
