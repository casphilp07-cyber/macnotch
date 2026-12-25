import SwiftUI
import AppKit

struct MediaPage: View {
    @ObservedObject var media: MediaController
    @ObservedObject var spotify = SpotifyAPI.shared
    @State private var scrub: Double?
    @AppStorage("mediaPanel") private var panel = "lyrics"

    var body: some View {
        Group {
            if media.hasTrack {
                HStack(spacing: 16) {
                    player.frame(width: 290)
                    Rectangle().fill(.white.opacity(Style.fill)).frame(width: 1)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Button("Songtext") { withAnimation(.snappy(duration: 0.2)) { panel = "lyrics" } }
                                .buttonStyle(ChipStyle(active: panel == "lyrics"))
                            Button("Als Nächstes") { withAnimation(.snappy(duration: 0.2)) { panel = "queue" } }
                                .buttonStyle(ChipStyle(active: panel == "queue"))
                            Button("Playlists") { withAnimation(.snappy(duration: 0.2)) { panel = "playlists" } }
                                .buttonStyle(ChipStyle(active: panel == "playlists"))
                            Spacer()
                            Button { withAnimation(.snappy(duration: 0.2)) { panel = panel == "search" ? "lyrics" : "search" } } label: {
                                Image(systemName: "magnifyingglass").font(.system(size: 11, weight: .semibold))
                                    .frame(width: 24, height: 22)
                                    .background(.white.opacity(panel == "search" ? Style.selected : Style.raised), in: Capsule())
                            }
                            .buttonStyle(PressStyle())
                            .help("Song suchen")
                        }
                        Group {
                            if panel == "lyrics" {
                                LyricsView(lyrics: media.lyrics, media: media)
                            } else if panel == "search" {
                                SongSearch(media: media, spotify: spotify)
                            } else if panel == "playlists" {
                                PlaylistList(media: media, spotify: spotify)
                            } else {
                                QueueList(media: media, spotify: spotify)
                            }
                        }
                        .transition(.opacity)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            } else if panel == "search" {
                SongSearch(media: media, spotify: spotify)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "music.note.list").font(.system(size: 26)).foregroundStyle(.white.opacity(Style.dim))
                    Text("Gerade läuft nichts").font(.system(size: 12)).foregroundStyle(.white.opacity(Style.dim))
                    HStack(spacing: 6) {
                        Button("Musik öffnen") { open("com.apple.Music") }.buttonStyle(ChipStyle())
                        Button("Spotify öffnen") { open("com.spotify.client") }.buttonStyle(ChipStyle())
                        Button { withAnimation(.snappy(duration: 0.2)) { panel = "search" } } label: {
                            Label("Suchen", systemImage: "magnifyingglass")
                        }
                        .buttonStyle(ChipStyle(primary: true))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear { media.queueVisible = true }
        .onDisappear { media.queueVisible = false }
    }

    private var player: some View {
        // Fixed spacing, centred vertically: the right column sets the height, and a Spacer here
        // used to open a big hole between the cover and the timeline.
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                Button { media.openApp() } label: {
                    ArtworkView(image: media.artwork, size: 96, radius: 12)
                        .shadow(color: media.accent.opacity(0.45), radius: 12)
                }
                .buttonStyle(PressStyle())
                TrackText(title: media.title, artist: media.artist)
                Spacer(minLength: 0)
                Waveform(color: media.accent, playing: media.isPlaying).frame(width: 22, height: 16)
            }
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in progress }
            HStack(spacing: 30) {
                control("backward.fill", 17) { media.previous() }
                control(media.isPlaying ? "pause.fill" : "play.fill", 24) { media.playPause() }
                control("forward.fill", 17) { media.next() }
            }
            .frame(maxWidth: .infinity)
        }
        .frame(maxHeight: .infinity)
    }

    private var progress: some View {
        let value = scrub ?? media.livePosition
        let total = max(media.duration, 1)
        return VStack(spacing: 3) {
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(Style.selected))
                    Capsule().fill(.white).frame(width: g.size.width * min(value / total, 1))
                }
                .frame(height: scrub == nil ? 4 : 7)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { scrub = min(max(0, $0.location.x / g.size.width), 1) * total }
                    .onEnded { _ in if let s = scrub { media.seek(to: s) }; scrub = nil })
                .animation(.easeOut(duration: 0.15), value: scrub == nil)
            }
            .frame(height: 10)
            HStack {
                Text(TimerModel.format(Int(value)))
                Spacer()
                Text("-" + TimerModel.format(Int(max(0, total - value))))
            }
            .font(.system(size: 10).monospacedDigit())
            .foregroundStyle(.white.opacity(Style.dim))
        }
    }

    private func control(_ symbol: String, _ size: CGFloat, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 36, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
    }

    private func open(_ id: String) {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
            NSWorkspace.shared.openApplication(at: url, configuration: .init())
        }
    }
}

private struct QueueList: View {
    @ObservedObject var media: MediaController
    @ObservedObject var spotify: SpotifyAPI

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Spacer()
                if media.source == .spotify && spotify.connected {
                    Button { media.refreshQueue() } label: { Image(systemName: "arrow.clockwise").font(.system(size: 10, weight: .bold)) }
                        .buttonStyle(PressStyle()).foregroundStyle(.white.opacity(Style.dim))
                }
            }

            if media.source == .spotify && !spotify.connected {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Spotify gibt die Warteschlange nur über seine Web-API heraus.")
                        .font(.system(size: 11)).foregroundStyle(.white.opacity(Style.dim))
                    Button("Spotify verbinden") { spotify.promptConnect() }.buttonStyle(ChipStyle(primary: true))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else if media.queueLoading {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if media.queue.isEmpty {
                Text("Keine weiteren Titel").font(.system(size: 11)).foregroundStyle(.white.opacity(Style.dim))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(media.queue) { item in
                            let i = item.position - 1
                            HStack(spacing: 9) {
                                Group {
                                    if let url = item.imageURL {
                                        AsyncImage(url: url) { img in img.resizable().aspectRatio(contentMode: .fill) }
                                            placeholder: { Color.white.opacity(Style.fill) }
                                    } else {
                                        Text("\(i + 1)").font(.system(size: 10, weight: .semibold).monospacedDigit())
                                            .foregroundStyle(.white.opacity(Style.dim))
                                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                                            .background(.white.opacity(Style.fill))
                                    }
                                }
                                .frame(width: 26, height: 26)
                                .clipShape(RoundedRectangle(cornerRadius: Style.radiusS, style: .continuous))
                                VStack(alignment: .leading, spacing: 0) {
                                    Text(item.title).font(.system(size: 11, weight: .medium)).lineLimit(1)
                                    Text(item.artist).font(.system(size: 10)).foregroundStyle(.white.opacity(Style.dim)).lineLimit(1)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .contentShape(Rectangle())
                            .onTapGesture { media.jump(to: item) }
                            .help("Jetzt abspielen")
                            .modifier(HoverRow())
                        }
                    }
                }
                .scrollIndicators(.never)
                .mask(LinearGradient(stops: [.init(color: .black, location: 0.88), .init(color: .clear, location: 1)],
                                     startPoint: .top, endPoint: .bottom))
            }
        }
        // Catches songs queued elsewhere (Spotify app, phone) while the list is open.
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                if !Task.isCancelled { media.refreshQueue() }
            }
        }
    }
}


/// Spotlight-style search inside the notch: songs, artists, albums, playlists, plus matching playlists of the user.
/// Click plays (never brings the Spotify app forward), "+" queues songs. Needs the Web API connection.
struct SongSearch: View {
    @ObservedObject var media: MediaController
    @ObservedObject var spotify: SpotifyAPI
    @State private var query = ""
    @State private var results = SearchResults()
    @State private var loading = false
    @State private var queued: Set<String> = []
    @State private var task: Task<Void, Never>?
    @FocusState private var focused: Bool

    /// The user's playlists: all of them before typing, the matching ones while searching.
    private var mine: [SearchItem] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return [] }
        return spotify.myPlaylists.filter { $0.title.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").font(.system(size: 12, weight: .semibold)).foregroundStyle(.white.opacity(Style.dim))
                TextField("Song, Künstler, Album oder Playlist", text: $query)
                    .textFieldStyle(.plain).font(.system(size: 13))
                    .focused($focused)
                    .onSubmit(submit)
                if loading { ProgressView().controlSize(.mini) }
                else if !query.isEmpty {
                    Button { query = ""; results = .init() } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.white.opacity(Style.dim))
                }
            }
            .padding(.horizontal, 10).frame(height: 30)
            .background(.white.opacity(focused ? Style.raised : Style.fill), in: RoundedRectangle(cornerRadius: Style.radiusM, style: .continuous))

            if !spotify.connected {
                Text("Verbinde Spotify, um direkt hier in der Notch zu suchen.")
                    .font(.system(size: 10)).foregroundStyle(.white.opacity(Style.dim))
                Button("Spotify verbinden") { spotify.promptConnect() }.buttonStyle(ChipStyle())
                Spacer(minLength: 0)
            } else {
                if spotify.needsReconnect {
                    HStack(spacing: 6) {
                        Text("Für deine Playlists Spotify einmal neu verbinden.")
                            .font(.system(size: 10)).foregroundStyle(.white.opacity(Style.dim))
                        Button("Neu verbinden") { spotify.reconnect() }.buttonStyle(ChipStyle())
                    }
                }
                if results.isEmpty && mine.isEmpty {
                    Text(query.isEmpty ? "Tippe, um zu suchen" : (loading ? "" : "Keine Treffer"))
                        .font(.system(size: 11)).foregroundStyle(.white.opacity(Style.dim))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            section("Deine Playlists", Array(mine.prefix(5)))
                            section("Songs", results.tracks)
                            section("Künstler", results.artists)
                            section("Alben", results.albums)
                            section("Playlists", results.playlists.filter { r in !mine.contains { $0.uri == r.uri } })
                        }
                    }
                    .scrollIndicators(.never)
                    .mask(LinearGradient(stops: [.init(color: .black, location: 0.88), .init(color: .clear, location: 1)],
                                         startPoint: .top, endPoint: .bottom))
                }
            }
        }
        .onAppear { DispatchQueue.main.async { focused = true } }
        .task(id: spotify.connected) { await spotify.loadMyPlaylists() }
        .onChange(of: query) { _, q in schedule(q) }
    }

    @ViewBuilder
    private func section(_ title: String, _ items: [SearchItem]) -> some View {
        if !items.isEmpty {
            Text(title.uppercased())
                .font(.system(size: 10, weight: .semibold)).tracking(0.6)
                .foregroundStyle(.white.opacity(Style.dim))
                .padding(.horizontal, 6).padding(.top, 6).padding(.bottom, 1)
            ForEach(items) { r in row(r) }
        }
    }

    private func row(_ r: SearchItem) -> some View {
        ResultRow(item: r, play: { media.play(uri: r.uri) }) {
            if r.kind == .track {
                Button {
                    Task {
                        if await spotify.addToQueue(r.uri) {
                            _ = withAnimation(.snappy(duration: 0.2)) { queued.insert(r.uri) }
                            media.refreshQueue()
                        }
                    }
                } label: {
                    Image(systemName: queued.contains(r.uri) ? "checkmark" : "text.line.last.and.arrowtriangle.forward")
                        .font(.system(size: 11, weight: .semibold))
                        .contentTransition(.symbolEffect(.replace))
                        .frame(width: 26, height: 26).background(.white.opacity(Style.fill), in: Circle())
                }
                .buttonStyle(PressStyle())
                .help("Zur Warteschlange (Premium)")
            }
        }
    }

    private func schedule(_ q: String) {
        task?.cancel()
        guard spotify.connected else { return }
        let text = q.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { results = .init(); loading = false; return }
        // Debounced: one request after a short pause in typing.
        task = Task {
            try? await Task.sleep(for: .milliseconds(280))
            guard !Task.isCancelled else { return }
            loading = true
            let r = await spotify.search(text)
            guard !Task.isCancelled else { return }
            // No animation: results follow keystrokes and must feel instant.
            results = r; loading = false
        }
    }

    private func submit() {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return }
        // Search stays inside the notch: Enter plays the top hit, or searches right away if there is none yet.
        guard spotify.connected else { spotify.promptConnect(); return }
        if let first = results.tracks.first ?? mine.first ?? results.artists.first ?? results.albums.first ?? results.playlists.first {
            media.play(uri: first.uri)
        } else {
            schedule(q)
        }
    }
}

private struct HoverRow: ViewModifier {
    @State private var hover = false
    func body(content: Content) -> some View {
        content
            .background(.white.opacity(hover ? Style.fill : 0), in: RoundedRectangle(cornerRadius: Style.radiusM, style: .continuous))
            .onHover { h in withAnimation(.easeOut(duration: 0.1)) { hover = h } }
    }
}

/// The user's own and followed Spotify playlists; click plays the playlist.
struct PlaylistList: View {
    @ObservedObject var media: MediaController
    @ObservedObject var spotify: SpotifyAPI

    var body: some View {
        Group {
            if !spotify.connected {
                VStack(spacing: 8) {
                    Text("Verbinde Spotify, um deine Playlists hier zu sehen.")
                        .font(.system(size: 11)).foregroundStyle(.white.opacity(Style.dim))
                    Button("Spotify verbinden") { spotify.promptConnect() }.buttonStyle(ChipStyle())
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if spotify.needsReconnect {
                VStack(spacing: 8) {
                    Text("Für deine Playlists Spotify einmal neu verbinden.")
                        .font(.system(size: 11)).foregroundStyle(.white.opacity(Style.dim))
                    Button("Neu verbinden") { spotify.reconnect() }.buttonStyle(ChipStyle())
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if spotify.myPlaylists.isEmpty {
                Text("Keine Playlists").font(.system(size: 11)).foregroundStyle(.white.opacity(Style.dim))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(spotify.myPlaylists) { p in
                            ResultRow(item: p, play: { media.play(uri: p.uri) }) { EmptyView() }
                        }
                    }
                }
                .scrollIndicators(.never)
                .mask(LinearGradient(stops: [.init(color: .black, location: 0.88), .init(color: .clear, location: 1)],
                                     startPoint: .top, endPoint: .bottom))
            }
        }
        .task(id: spotify.connected) { await spotify.loadMyPlaylists() }
    }
}

/// One result line: cover (round for artists), title, subtitle, optional trailing control; click plays.
struct ResultRow<Accessory: View>: View {
    let item: SearchItem
    let play: () -> Void
    @ViewBuilder var accessory: () -> Accessory

    var body: some View {
        HStack(spacing: 9) {
            AsyncImage(url: item.imageURL) { img in img.resizable().aspectRatio(contentMode: .fill) }
                placeholder: {
                    ZStack {
                        Color.white.opacity(Style.fill)
                        Image(systemName: placeholderSymbol).font(.system(size: 11)).foregroundStyle(.white.opacity(Style.dim))
                    }
                }
                .frame(width: 30, height: 30)
                .clipShape(RoundedRectangle(cornerRadius: item.kind == .artist ? 15 : 5, style: .continuous))
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 4) {
                    Text(item.title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                    if item.explicit {
                        Text("E").font(.system(size: 10, weight: .bold)).padding(.horizontal, 3)
                            .background(.white.opacity(Style.selected), in: RoundedRectangle(cornerRadius: 2))
                    }
                }
                Text(item.subtitle).font(.system(size: 10)).foregroundStyle(.white.opacity(Style.dim)).lineLimit(1)
            }
            Spacer(minLength: 4)
            accessory()
        }
        .padding(.horizontal, 6).padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture(perform: play)
        .help("Abspielen")
        .modifier(HoverRow())
    }

    private var placeholderSymbol: String {
        switch item.kind {
        case .track: "music.note"
        case .artist: "person.fill"
        case .album: "square.stack"
        case .playlist: "music.note.list"
        }
    }
}
