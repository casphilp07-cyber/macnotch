import Foundation
import SwiftUI

/// Time-synced lyrics from LRCLIB (free, no account). Only fetched while lyrics are visible.
@MainActor
final class LyricsModel: ObservableObject {
    struct Line: Identifiable, Equatable {
        let id: Int
        let time: Double
        let text: String
    }

    @Published private(set) var lines: [Line] = []
    @Published private(set) var plain: String?
    @Published private(set) var loading = false
    private var key = ""
    private var cache: [String: ([Line], String?)] = [:]

    func load(title: String, artist: String, album: String, duration: Double) {
        let k = "\(title)|\(artist)"
        guard k != key, !title.isEmpty else { return }
        key = k
        if let c = cache[k] { lines = c.0; plain = c.1; loading = false; return }
        lines = []; plain = nil; loading = true
        Task {
            let result = await Self.fetch(title: title, artist: artist, album: album, duration: duration)
            guard self.key == k else { return }
            cache[k] = result
            withAnimation(.easeOut(duration: 0.2)) {
                lines = result.0; plain = result.1; loading = false
            }
        }
    }

    func currentIndex(at t: Double) -> Int? {
        lines.lastIndex { $0.time <= t + 0.25 }
    }

    // MARK: Network

    nonisolated private static func fetch(title: String, artist: String, album: String, duration: Double) async -> ([Line], String?) {
        let cleanTitle = clean(title)
        let firstArtist = artist.components(separatedBy: ",").first ?? artist
        var c = URLComponents(string: "https://lrclib.net/api/get")!
        c.queryItems = [.init(name: "track_name", value: cleanTitle), .init(name: "artist_name", value: firstArtist),
                        .init(name: "album_name", value: album), .init(name: "duration", value: String(Int(duration)))]
        if let r = await request(c.url!) as? [String: Any], let res = parse(r) { return res }
        // Fallback: fuzzy search
        var s = URLComponents(string: "https://lrclib.net/api/search")!
        s.queryItems = [.init(name: "track_name", value: cleanTitle), .init(name: "artist_name", value: firstArtist)]
        if let list = await request(s.url!) as? [[String: Any]] {
            // Pick the synced version whose length matches the playing track; covers, live and
            // extended versions have their lines at other times and would run out of sync.
            let synced = list.filter { ($0["syncedLyrics"] as? String)?.isEmpty == false }
            let gap = { (r: [String: Any]) in abs((r["duration"] as? Double ?? .infinity) - duration) }
            if let best = synced.min(by: { gap($0) < gap($1) }), duration <= 0 || gap(best) <= 6,
               let res = parse(best) { return res }
            // No version close enough: show the text without timing rather than wrongly timed.
            for r in list {
                if let plain = r["plainLyrics"] as? String, !plain.isEmpty { return ([], plain) }
                if let res = parse(r), res.0.isEmpty == false {
                    return ([], res.0.map(\.text).joined(separator: "\n"))
                }
            }
        }
        return ([], nil)
    }

    nonisolated private static func request(_ url: URL) async -> Any? {
        var req = URLRequest(url: url)
        req.setValue("MacNotch/0.1 (personal notch app)", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 8
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    nonisolated private static func parse(_ r: [String: Any]) -> ([Line], String?)? {
        if let synced = r["syncedLyrics"] as? String, !synced.isEmpty {
            var out: [Line] = []
            for raw in synced.components(separatedBy: "\n") {
                // [mm:ss.xx] text
                guard raw.hasPrefix("["), let close = raw.firstIndex(of: "]") else { continue }
                let stamp = raw[raw.index(after: raw.startIndex)..<close]
                let parts = stamp.split(separator: ":")
                guard parts.count == 2, let m = Double(parts[0]), let s = Double(parts[1]) else { continue }
                let text = raw[raw.index(after: close)...].trimmingCharacters(in: .whitespaces)
                out.append(Line(id: out.count, time: m * 60 + s, text: text.isEmpty ? "♪" : text))
            }
            if !out.isEmpty { return (out, nil) }
        }
        if let plain = r["plainLyrics"] as? String, !plain.isEmpty { return ([], plain) }
        return nil
    }

    /// "Song - Remastered 2011" / "Song (feat. X)" → "Song"
    nonisolated private static func clean(_ t: String) -> String {
        var s = t
        for sep in [" - ", " (feat", " [feat", " (with"] {
            if let r = s.range(of: sep, options: .caseInsensitive) { s = String(s[..<r.lowerBound]) }
        }
        return s.trimmingCharacters(in: .whitespaces)
    }
}

struct LyricsView: View {
    @ObservedObject var lyrics: LyricsModel
    @ObservedObject var media: MediaController
    var fontSize: CGFloat = 13

    var body: some View {
        Group {
            if lyrics.loading {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !lyrics.lines.isEmpty {
                TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                    let current = lyrics.currentIndex(at: media.livePosition)
                    ScrollViewReader { proxy in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 7) {
                                ForEach(lyrics.lines) { line in
                                    let active = line.id == current
                                    Text(line.text)
                                        .font(.system(size: active ? fontSize + 2 : fontSize, weight: active ? .bold : .semibold))
                                        .foregroundStyle(.white.opacity(active ? 1 : (line.id < (current ?? 0) ? 0.3 : 0.45)))
                                        .blur(radius: active ? 0 : 0.4)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .id(line.id)
                                        .onTapGesture { media.seek(to: line.time) }
                                }
                            }
                            .padding(.vertical, 50)
                        }
                        .scrollIndicators(.never)
                        .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.2),
                                                     .init(color: .black, location: 0.75), .init(color: .clear, location: 1)],
                                             startPoint: .top, endPoint: .bottom))
                        .onChange(of: current) { _, new in
                            guard let new else { return }
                            withAnimation(.spring(duration: 0.45, bounce: 0)) { proxy.scrollTo(new, anchor: UnitPoint(x: 0, y: 0.35)) }
                        }
                        .onAppear { if let current { proxy.scrollTo(current, anchor: UnitPoint(x: 0, y: 0.35)) } }
                    }
                    .animation(.easeOut(duration: 0.2), value: current)
                }
            } else if let plain = lyrics.plain {
                ScrollView {
                    Text(plain).font(.system(size: fontSize - 1)).foregroundStyle(.white.opacity(Style.strong))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollIndicators(.never)
            } else {
                Text("Kein Songtext gefunden").font(.system(size: 11)).foregroundStyle(.white.opacity(Style.dim))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear(perform: load)
        .onChange(of: media.title) { _, _ in load() }
    }

    private func load() {
        lyrics.load(title: media.title, artist: media.artist, album: media.album, duration: media.duration)
    }
}
