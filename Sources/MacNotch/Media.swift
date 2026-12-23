import AppKit
import SwiftUI

/// Now-playing info for Apple Music and Spotify via AppleScript (Automation permission).
@MainActor
final class MediaController: ObservableObject {
    enum Source: String {
        case music, spotify
        var bundleID: String { self == .music ? "com.apple.Music" : "com.spotify.client" }
        var appName: String { self == .music ? "Music" : "Spotify" }
    }

    @Published var source: Source?
    @Published var title = ""
    @Published var artist = ""
    @Published var album = ""
    @Published var isPlaying = false
    @Published var position: Double = 0
    @Published var duration: Double = 0
    @Published var artwork: NSImage?
    @Published var accent: Color = .white
    @Published var queue: [QueueItem] = []
    let lyrics = LyricsModel()
    private var positionStamp = Date()

    /// Position interpolated between the 1 s polls, for smooth progress and lyric sync.
    var livePosition: Double {
        guard isPlaying else { return position }
        return min(duration, position + Date().timeIntervalSince(positionStamp))
    }
    @Published var queueLoading = false
    /// True while the music page is visible — the queue is only fetched then.
    var queueVisible = false { didSet { if queueVisible { refreshQueue() } } }

    private let queue_ = DispatchQueue(label: "macnotch.applescript")
    private var timer: Timer?
    private var trackKey = ""
    private var polling = false

    var hasTrack: Bool { source != nil && !title.isEmpty }

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        poll()
    }

    private func poll() {
        guard !polling else { return }
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        let candidates = [Source.spotify, .music].filter { running.contains($0.bundleID) }
        guard !candidates.isEmpty else {
            if source != nil { clear() }
            return
        }
        polling = true
        let current = source
        queue_.async {
            var best: (Source, [String])?
            for s in candidates {
                guard let out = Self.run(Self.stateScript(s)), out != "stopped" else { continue }
                let parts = out.components(separatedBy: "‖")
                guard parts.count >= 6 else { continue }
                if parts[0] == "playing" { best = (s, parts); break }
                if best == nil || s == current { best = (s, parts) }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.polling = false
                    if let best { self.apply(best.0, best.1) } else { self.clear() }
                }
            }
        }
    }

    private func apply(_ s: Source, _ p: [String]) {
        let num: (String) -> Double = { Double($0.replacingOccurrences(of: ",", with: ".")) ?? 0 }
        source = s
        isPlaying = p[0] == "playing"
        title = p[1]; artist = p[2]; album = p[3]
        position = num(p[4])
        positionStamp = Date()
        duration = num(p[5]) / (s == .spotify ? 1000 : 1)
        let key = "\(s.rawValue)|\(title)|\(artist)|\(album)"
        if key != trackKey {
            trackKey = key
            loadArtwork(s)
            if queueVisible {
                refreshQueue()
                // Spotify updates its queue a moment after the track changes; fetch again then.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    MainActor.assumeIsolated { if self.queueVisible { self.refreshQueue() } }
                }
            }
        }
    }

    private func clear() {
        source = nil; title = ""; artist = ""; album = ""; isPlaying = false
        artwork = nil; trackKey = ""; position = 0; duration = 0
    }

    private func loadArtwork(_ s: Source) {
        queue_.async {
            var image: NSImage?
            if s == .spotify {
                if let urlStr = Self.run(#"tell application "Spotify" to return artwork url of current track"#),
                   let url = URL(string: urlStr), let data = try? Data(contentsOf: url) {
                    image = NSImage(data: data)
                }
            } else {
                let script = NSAppleScript(source: #"tell application "Music" to get raw data of artwork 1 of current track"#)
                var err: NSDictionary?
                if let desc = script?.executeAndReturnError(&err) { image = NSImage(data: desc.data) }
            }
            let accent = image.flatMap(Self.averageColor)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    withAnimation(.easeOut(duration: 0.25)) {
                        self.artwork = image
                        self.accent = accent ?? .white
                    }
                }
            }
        }
    }

    // MARK: Queue

    func refreshQueue() {
        guard let s = source else { queue = []; return }
        queueLoading = queue.isEmpty
        if s == .spotify {
            Task {
                // On failure keep the last good list instead of showing "no more songs".
                let items = await SpotifyAPI.shared.queue().map(Self.numberRepeats)
                withAnimation(.snappy(duration: 0.2)) {
                    if let items { self.queue = items }
                    self.queueLoading = false
                }
            }
        } else {
            let script = """
            tell application "Music"
                set resultText to ""
                try
                    set thePlaylist to current playlist
                    set curIdx to index of current track
                    set trackCount to count of tracks of thePlaylist
                    repeat with i from (curIdx + 1) to (curIdx + 50)
                        if i > trackCount then exit repeat
                        set nextTrack to track i of thePlaylist
                        set resultText to resultText & (name of nextTrack) & "‖" & (artist of nextTrack) & "¶"
                    end repeat
                end try
                return resultText
            end tell
            """
            queue_.async {
                let out = Self.run(script) ?? ""
                let rows = out.components(separatedBy: "¶").compactMap { row -> (String, String)? in
                    let f = row.components(separatedBy: "‖")
                    guard f.count >= 2, !f[0].isEmpty else { return nil }
                    return (f[0], f[1])
                }
                let items = Self.numberRepeats(rows.enumerated().map { i, r in
                    QueueItem(position: i + 1, uri: nil, title: r.0, artist: r.1, imageURL: nil)
                })
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        withAnimation(.snappy(duration: 0.2)) { self.queue = items; self.queueLoading = false }
                    }
                }
            }
        }
    }

    // MARK: Controls

    func playPause() { command("playpause"); isPlaying.toggle() }
    func next() { command("next track") }

    /// Spotify's volume, read right before muting for a queue jump.
    private var spotifyVolumeBeforeMute: Int?
    private var jumping = false

    /// Runs an AppleScript on the AppleScript queue and waits for it.
    /// Before a mute it also stores Spotify's current volume so it can be restored.
    @discardableResult
    private func runAsync(_ script: String) async -> String? {
        let isMute = script.hasSuffix("set sound volume to 0")
        return await withCheckedContinuation { cont in
            queue_.async {
                var vol: Int?
                if isMute { vol = Self.run("tell application \"Spotify\" to return sound volume").flatMap { Int($0) } }
                let out = Self.run(script)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { if isMute { self.spotifyVolumeBeforeMute = vol ?? 100 } }
                    cont.resume(returning: out)
                }
            }
        }
    }

    /// Counts repeats of the same song so every queue entry keeps a unique, stable id.
    nonisolated static func numberRepeats(_ items: [QueueItem]) -> [QueueItem] {
        var seen: [String: Int] = [:]
        return items.map { item in
            var item = item
            let key = item.uri ?? item.title
            item.occurrence = seen[key, default: 0]
            seen[key] = item.occurrence + 1
            return item
        }
    }

    /// Jumps to an upcoming song from "Als Nächstes", keeping the rest of the queue like Spotify's own list does.
    func jump(to item: QueueItem) {
        // A second jump while Spotify is muted would remember volume 0 and leave it silent.
        guard let s = source, !jumping else { return }
        let n = item.position
        // Show the result right away; the real list follows from the refresh below.
        withAnimation(.snappy(duration: 0.2)) {
            queue = Self.numberRepeats(queue.filter { $0.position > n }
                .map { QueueItem(position: $0.position - n, uri: $0.uri, title: $0.title, artist: $0.artist, imageURL: $0.imageURL) })
        }
        let done = {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { MainActor.assumeIsolated { self.poll() } }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { MainActor.assumeIsolated { self.refreshQueue() } }
        }
        if s == .spotify {
            jumping = true
            Task { @MainActor in
                defer { self.jumping = false }
                // 1) Straight to the song inside its playlist/album: nothing in between plays.
                if n > 1, let uri = item.uri, await SpotifyAPI.shared.playInContext(uri) { done(); return }
                // 2) Otherwise skip, with Spotify muted so the songs in between stay silent.
                let muted = n > 1
                if muted { await self.runAsync("tell application \"Spotify\" to set sound volume to 0") }
                let savedVolume = muted ? self.spotifyVolumeBeforeMute : nil
                if await SpotifyAPI.shared.skip(times: n) {
                    try? await Task.sleep(for: .milliseconds(350))
                } else {
                    // No Web API (or no Premium): skip through AppleScript, which doesn't raise the Spotify window.
                    await self.runAsync("tell application \"Spotify\"\nrepeat \(n) times\nnext track\ndelay 0.15\nend repeat\nend tell")
                    try? await Task.sleep(for: .milliseconds(250))
                }
                if let v = savedVolume { await self.runAsync("tell application \"Spotify\" to set sound volume to \(v)") }
                done()
            }
        } else {
            queue_.async {
                _ = Self.run("tell application \"Music\" to play track ((index of current track) + \(n)) of current playlist")
                DispatchQueue.main.async { done() }
            }
        }
    }
    func previous() { command("previous track") }
    func seek(to seconds: Double) {
        position = seconds
        positionStamp = Date()
        command("set player position to \(Int(seconds))")
    }
    /// Plays a Spotify track without bringing Spotify to the front: Web API first,
    /// AppleScript as fallback, after which Spotify is pushed back behind the previous app.
    func play(uri: String) {
        Task { @MainActor in
            if await SpotifyAPI.shared.play(uri) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { MainActor.assumeIsolated { self.poll() } }
                return
            }
            let previous = NSWorkspace.shared.frontmostApplication
            queue_.async {
                _ = Self.run("tell application \"Spotify\" to play track \"\(uri)\"")
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        let spotify = NSRunningApplication.runningApplications(withBundleIdentifier: "com.spotify.client").first
                        if let previous, previous.bundleIdentifier != "com.spotify.client" {
                            spotify?.hide()
                            previous.activate()
                        }
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { MainActor.assumeIsolated { self.poll() } }
            }
        }
    }

    func openApp() {
        guard let s = source,
              let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: s.bundleID) else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: .init())
    }

    private func command(_ cmd: String) {
        guard let s = source else { return }
        queue_.async {
            _ = Self.run("tell application \"\(s.appName)\" to \(cmd)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                MainActor.assumeIsolated { self.poll() }
            }
        }
    }

    // MARK: AppleScript helpers (run on `queue` only)

    nonisolated private static func stateScript(_ s: Source) -> String {
        """
        tell application "\(s.appName)"
            set pState to player state as string
            if pState is "stopped" then return "stopped"
            set trk to current track
            return pState & "‖" & (name of trk) & "‖" & (artist of trk) & "‖" & (album of trk) & "‖" & (player position as string) & "‖" & (duration of trk as string)
        end tell
        """
    }

    nonisolated private static func run(_ source: String) -> String? {
        var err: NSDictionary?
        let result = NSAppleScript(source: source)?.executeAndReturnError(&err)
        if let err {
            NSLog("MacNotch AppleScript error: %@", err)
            return nil
        }
        return result?.stringValue
    }

    nonisolated private static func averageColor(_ image: NSImage) -> Color? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        var px = [UInt8](repeating: 0, count: 4)
        guard let ctx = CGContext(data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        var r = Double(px[0]) / 255, g = Double(px[1]) / 255, b = Double(px[2]) / 255
        // Brighten dark covers so the waveform stays visible on black.
        let maxC = max(r, g, b, 0.01)
        if maxC < 0.6 { let f = 0.6 / maxC; r = min(1, r * f); g = min(1, g * f); b = min(1, b * f) }
        return Color(red: r, green: g, blue: b)
    }
}
