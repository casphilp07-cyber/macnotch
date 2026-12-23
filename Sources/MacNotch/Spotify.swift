import AppKit
import CryptoKit
import Security

struct SearchItem: Identifiable, Equatable {
    enum Kind: String { case track, artist, album, playlist }
    var id: String { uri }
    let uri: String
    let kind: Kind
    let title: String
    let subtitle: String
    let imageURL: URL?
    var explicit = false

    /// Builds an item from a Spotify Web API object (track, artist, album or playlist).
    init?(json o: [String: Any], kind: Kind) {
        guard let uri = o["uri"] as? String else { return nil }
        func names(_ v: Any?) -> String {
            (v as? [Any])?.compactMap { ($0 as? [String: Any])?["name"] as? String }.joined(separator: ", ") ?? ""
        }
        func image(_ v: Any?) -> URL? {
            let imgs = (v as? [Any])?.compactMap { $0 as? [String: Any] } ?? []
            // Smallest image that is still sharp at 30pt @2x; Spotify lists them largest first.
            let pick = imgs.last(where: { ($0["width"] as? Int ?? 640) >= 64 }) ?? imgs.last
            return (pick?["url"] as? String).flatMap(URL.init(string:))
        }
        self.uri = uri
        self.kind = kind
        self.title = o["name"] as? String ?? ""
        switch kind {
        case .track:
            subtitle = names(o["artists"])
            imageURL = image((o["album"] as? [String: Any])?["images"])
            explicit = o["explicit"] as? Bool ?? false
        case .artist:
            subtitle = "Künstler"
            imageURL = image(o["images"])
        case .album:
            subtitle = "Album · " + names(o["artists"])
            imageURL = image(o["images"])
        case .playlist:
            let owner = (o["owner"] as? [String: Any])?["display_name"] as? String
            subtitle = "Playlist" + (owner.map { " · \($0)" } ?? "")
            imageURL = image(o["images"])
        }
    }
}

struct SearchResults: Equatable {
    var tracks: [SearchItem] = []
    var artists: [SearchItem] = []
    var albums: [SearchItem] = []
    var playlists: [SearchItem] = []
    var isEmpty: Bool { tracks.isEmpty && artists.isEmpty && albums.isEmpty && playlists.isEmpty }
}

struct QueueItem: Identifiable, Equatable {
    /// 1-based position in the upcoming list (1 = next song).
    let position: Int
    let uri: String?
    let title: String
    let artist: String
    let imageURL: URL?
    /// Which repeat of the same song this is (0 for the first), so duplicates stay apart.
    var occurrence = 0
    /// Independent of position, so after a skip only the played songs leave and the rest just slides up.
    var id: String { "\(uri ?? title)#\(occurrence)" }
}

/// Spotify Web API via Authorization Code + PKCE (no client secret needed).
/// Setup once: developer.spotify.com/dashboard → Create app → Redirect URI `macnotch://spotify-callback`
/// → Web API → copy the Client ID into MacNotch.
@MainActor
final class SpotifyAPI: ObservableObject {
    static let shared = SpotifyAPI()
    static let redirectURI = "macnotch://spotify-callback"

    @Published private(set) var connected = false
    @Published var lastError: String?
    /// The user's own (and followed) playlists, loaded once per session.
    @Published private(set) var myPlaylists: [SearchItem] = []
    /// True when the stored login predates a scope MacNotch now needs (e.g. reading playlists).
    @Published private(set) var needsReconnect = false
    private var playlistsLoaded = false

    static let scopes = "user-read-playback-state user-read-currently-playing user-modify-playback-state playlist-read-private playlist-read-collaborative"

    private var clientID: String? { UserDefaults.standard.string(forKey: "spotifyClientID") }
    private var verifier: String?
    private var accessToken: String?
    private var expiry = Date.distantPast

    private init() {
        // Only checks that a login exists. Reading it can make macOS ask for permission (after every new build),
        // which would freeze the whole app at launch until answered.
        connected = clientID != nil && Keychain.exists("spotifyRefreshToken")
    }

    // MARK: Auth

    func promptConnect() {
        let alert = NSAlert()
        alert.messageText = "Spotify verbinden"
        alert.informativeText = """
        Damit MacNotch die Warteschlange sehen kann, brauchst du einmalig eine kostenlose Spotify-App:

        1. developer.spotify.com/dashboard öffnen → „Create app“
        2. Redirect URI: \(Self.redirectURI)
           (liegt nach „Dashboard öffnen“ in der Zwischenablage – einfach ⌘V)
        3. „Web API“ ankreuzen, speichern
        4. Client ID kopieren und hier mit ⌘V einfügen
        """
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        field.placeholderString = "Client ID"
        field.stringValue = clientID ?? ""
        // A copied Client ID (32 hex chars) is filled in automatically.
        if let clip = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
           clip.count == 32, clip.allSatisfy(\.isHexDigit) {
            field.stringValue = clip
        }
        alert.accessoryView = field
        alert.addButton(withTitle: "Verbinden")
        alert.addButton(withTitle: "Dashboard öffnen")
        alert.addButton(withTitle: "Abbrechen")
        // The notch panel sits above everything; close it and lift the dialog over it.
        AppState.shared.collapse()
        alert.window.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        NSApp.activate(ignoringOtherApps: true)
        alert.window.initialFirstResponder = field
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            let id = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else { return }
            UserDefaults.standard.set(id, forKey: "spotifyClientID")
            authorize()
        case .alertSecondButtonReturn:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(Self.redirectURI, forType: .string)
            NSWorkspace.shared.open(URL(string: "https://developer.spotify.com/dashboard")!)
        default: break
        }
    }

    func disconnect() {
        Keychain.delete("spotifyRefreshToken")
        accessToken = nil
        connected = false
    }

    /// Signs in again with the stored Client ID, to grant newly added scopes.
    func reconnect() {
        guard clientID != nil else { promptConnect(); return }
        AppState.shared.collapse()
        authorize()
    }

    private func authorize() {
        guard let clientID else { return }
        let v = Self.randomString(64)
        verifier = v
        let challenge = Data(SHA256.hash(data: Data(v.utf8))).base64URL
        var c = URLComponents(string: "https://accounts.spotify.com/authorize")!
        c.queryItems = [
            .init(name: "client_id", value: clientID),
            .init(name: "response_type", value: "code"),
            .init(name: "redirect_uri", value: Self.redirectURI),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "code_challenge", value: challenge),
            .init(name: "scope", value: Self.scopes),
        ]
        NSWorkspace.shared.open(c.url!)
    }

    func handleCallback(_ url: URL) {
        guard let code = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "code" })?.value,
              let verifier, let clientID else {
            lastError = "Spotify-Anmeldung abgebrochen"
            return
        }
        Task {
            await tokenRequest([
                "grant_type": "authorization_code", "code": code,
                "redirect_uri": Self.redirectURI, "client_id": clientID, "code_verifier": verifier,
            ])
        }
    }

    private func tokenRequest(_ params: [String: String]) async {
        var req = URLRequest(url: URL(string: "https://accounts.spotify.com/api/token")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = params.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")" }
            .joined(separator: "&").data(using: .utf8)
        let reply = try? await URLSession.shared.data(for: req)
        let json = reply.flatMap { try? JSONSerialization.jsonObject(with: $0.0) as? [String: Any] }
        guard let json, let token = json["access_token"] as? String else {
            lastError = "Spotify-Token konnte nicht geladen werden"
            accessToken = nil
            // Offline or a server hiccup keeps the login; only a rejected one needs a new sign-in.
            if json?["error"] as? String == "invalid_grant" { connected = false }
            return
        }
        accessToken = token
        expiry = Date().addingTimeInterval(TimeInterval((json["expires_in"] as? Int ?? 3600) - 60))
        if let refresh = json["refresh_token"] as? String { Keychain.set(refresh, for: "spotifyRefreshToken") }
        if params["grant_type"] == "authorization_code" {
            // Fresh login: scopes may have changed, so reload the playlists.
            needsReconnect = false
            playlistsLoaded = false
            myPlaylists = []
        }
        connected = true
        lastError = nil
    }

    private func validToken() async -> String? {
        if let accessToken, Date() < expiry { return accessToken }
        // One refresh at a time: Spotify replaces the refresh token, so a parallel second try would be rejected.
        if let refreshing { await refreshing.value; return accessToken }
        guard let clientID else { return nil }
        let task = Task {
            // Off the main thread: macOS may show its permission dialog here.
            guard let refresh = await Task.detached(operation: { Keychain.get("spotifyRefreshToken") }).value else {
                accessToken = nil
                connected = false // access refused: offer to connect again instead of asking over and over
                return
            }
            await tokenRequest(["grant_type": "refresh_token", "refresh_token": refresh, "client_id": clientID])
        }
        refreshing = task
        await task.value
        refreshing = nil
        return accessToken
    }
    private var refreshing: Task<Void, Never>?

    // MARK: Queue

    /// Searches songs, artists, albums and playlists at once (Spotify allows at most 10 per type).
    func search(_ q: String) async -> SearchResults {
        guard !q.isEmpty else { return .init() }
        guard connected, let token = await validToken() else { dlog("Spotify search: no token, connected=\(connected), error=\(lastError ?? "-")"); return .init() }
        guard let enc = q.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://api.spotify.com/v1/search?type=track,artist,album,playlist&limit=6&q=\(enc)") else { return .init() }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        guard let (data, resp) = try? await URLSession.shared.data(for: req) else { return .init() } // usually a cancelled keystroke
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard status < 300, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            dlog("Spotify search failed (\(status)): \(String(data: data, encoding: .utf8)?.prefix(400) ?? "")")
            return .init()
        }
        // Items may contain `null` entries (removed playlists), so cast element by element.
        func items(_ key: String, _ kind: SearchItem.Kind) -> [SearchItem] {
            ((json[key] as? [String: Any])?["items"] as? [Any] ?? [])
                .compactMap { ($0 as? [String: Any]).flatMap { SearchItem(json: $0, kind: kind) } }
        }
        return SearchResults(tracks: items("tracks", .track), artists: items("artists", .artist),
                             albums: items("albums", .album), playlists: items("playlists", .playlist))
    }

    /// Loads the user's playlists once; flags `needsReconnect` if the login lacks the playlist scope.
    func loadMyPlaylists() async {
        guard connected, !playlistsLoaded, let token = await validToken() else { return }
        playlistsLoaded = true
        var list: [SearchItem] = []
        var next: URL? = URL(string: "https://api.spotify.com/v1/me/playlists?limit=50")
        while let url = next, list.count < 200 {
            var req = URLRequest(url: url)
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            guard let (data, resp) = try? await URLSession.shared.data(for: req) else { playlistsLoaded = false; return }
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard status < 300, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                dlog("Spotify playlists failed (\(status)): \(String(data: data, encoding: .utf8)?.prefix(300) ?? "")")
                if status == 401 || status == 403 { needsReconnect = true }
                break
            }
            list += (json["items"] as? [Any] ?? []).compactMap { ($0 as? [String: Any]).flatMap { SearchItem(json: $0, kind: .playlist) } }
            next = (json["next"] as? String).flatMap(URL.init(string:))
        }
        myPlaylists = list
    }

    /// Starts a track, album, artist or playlist via the Web API, so the Spotify window never comes to the front (needs Premium). Returns success.
    func play(_ uri: String) async -> Bool {
        guard connected, let token = await validToken(),
              let url = URL(string: "https://api.spotify.com/v1/me/player/play") else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = uri.hasPrefix("spotify:track:") ? ["uris": [uri]] : ["context_uri": uri]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, resp) = try? await URLSession.shared.data(for: req) else { return false }
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 500
        if status >= 300 { dlog("Spotify play failed (\(status)): \(String(data: data, encoding: .utf8)?.prefix(300) ?? "")") }
        return status < 300
    }

    /// Jumps straight to a song in the current playlist/album: restarts that context at the song,
    /// so nothing in between is played. Fails (returns false) for shuffle, Liked Songs, radio etc.
    func playInContext(_ uri: String) async -> Bool {
        guard connected, let token = await validToken(),
              let stateURL = URL(string: "https://api.spotify.com/v1/me/player") else { return false }
        var get = URLRequest(url: stateURL)
        get.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        guard let (data, _) = try? await URLSession.shared.data(for: get),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["shuffle_state"] as? Bool != true,
              let context = (json["context"] as? [String: Any])?["uri"] as? String,
              context.contains(":playlist:") || context.contains(":album:"),
              let playURL = URL(string: "https://api.spotify.com/v1/me/player/play") else { return false }
        var req = URLRequest(url: playURL)
        req.httpMethod = "PUT"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["context_uri": context, "offset": ["uri": uri]])
        guard let (body, resp) = try? await URLSession.shared.data(for: req) else { return false }
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 500
        if status >= 300 { dlog("Spotify jump in context failed (\(status)): \(String(data: body, encoding: .utf8)?.prefix(300) ?? "")") }
        return status < 300
    }

    /// Skips forward `times` tracks, one confirmed request at a time so none gets lost. Returns success.
    func skip(times: Int) async -> Bool {
        guard connected, times > 0, let token = await validToken(),
              let url = URL(string: "https://api.spotify.com/v1/me/player/next") else { return false }
        for _ in 0..<times {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            guard let (data, resp) = try? await URLSession.shared.data(for: req) else { return false }
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 500
            if status >= 300 {
                dlog("Spotify skip failed (\(status)): \(String(data: data, encoding: .utf8)?.prefix(300) ?? "")")
                return false
            }
        }
        return true
    }

    /// Adds a track to the playback queue (needs Spotify Premium). Returns success.
    func addToQueue(_ uri: String) async -> Bool {
        guard connected, let token = await validToken(),
              let enc = uri.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://api.spotify.com/v1/me/player/queue?uri=\(enc)") else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        guard let (_, resp) = try? await URLSession.shared.data(for: req) else { return false }
        return ((resp as? HTTPURLResponse)?.statusCode ?? 500) < 300
    }

    /// The upcoming tracks as Spotify reports them (Spotify itself returns at most ~20).
    /// nil means the request failed, so the caller can keep showing the last good list.
    func queue() async -> [QueueItem]? {
        guard connected, let token = await validToken() else { return nil }
        var req = URLRequest(url: URL(string: "https://api.spotify.com/v1/me/player/queue")!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        guard let (data, resp) = try? await URLSession.shared.data(for: req) else { return nil }
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard status < 300, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            dlog("Spotify queue failed (\(status)): \(String(data: data, encoding: .utf8)?.prefix(300) ?? "")")
            return nil
        }
        let list = (json["queue"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
        return list.enumerated().map { i, item in
            let artists = (item["artists"] as? [[String: Any]])?.compactMap { $0["name"] as? String }.joined(separator: ", ")
            let show = (item["show"] as? [String: Any])?["name"] as? String
            let images = ((item["album"] as? [String: Any])?["images"] as? [[String: Any]])
                ?? (item["images"] as? [[String: Any]]) ?? []
            let url = (images.last?["url"] as? String).flatMap(URL.init(string:))
            return QueueItem(position: i + 1, uri: item["uri"] as? String,
                             title: item["name"] as? String ?? "", artist: artists ?? show ?? "", imageURL: url)
        }
    }

    private static func randomString(_ n: Int) -> String {
        let chars = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        var bytes = [UInt8](repeating: 0, count: n)
        _ = SecRandomCopyBytes(kSecRandomDefault, n, &bytes)
        return String(bytes.map { chars[Int($0) % chars.count] })
    }
}

private extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

enum Keychain {
    private static let service = "dev.caspar.macnotch"

    static func set(_ value: String, for key: String) {
        delete(key)
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: key, kSecValueData as String: Data(value.utf8)]
        SecItemAdd(q as CFDictionary, nil)
    }

    static func get(_ key: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: key, kSecReturnData as String: true]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    /// Looks up the entry without its secret, so macOS never asks for permission.
    static func exists(_ key: String) -> Bool {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: key]
        return SecItemCopyMatching(q as CFDictionary, nil) == errSecSuccess
    }

    static func delete(_ key: String) {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: key]
        SecItemDelete(q as CFDictionary)
    }
}

/// Appends a line to ~/Library/Logs/MacNotch.log (NSLog doesn't surface reliably for this app).
func dlog(_ s: String) {
    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/MacNotch.log")
    let line = "\(Date().formatted(date: .omitted, time: .standard)) \(s)\n"
    if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
    else { try? Data(line.utf8).write(to: url) }
}
