import SwiftUI
import AppKit
import ImageIO
import AVFoundation
import CryptoKit

// MARK: - Model

struct ClipItem: Identifiable {
    enum Content {
        case text(String)
        /// Copied picture, kept as a temporary PNG so it can be dragged out as a file.
        case image(URL, NSImage)
        case files([URL])
    }
    /// Same content, same key: copying something again moves it to the front.
    let id: String
    let content: Content
    var date = Date()
}

/// Clipboard history. Off until the user switches it on; never outlives the app.
@MainActor
final class ClipboardModel: ObservableObject {
    enum Access { case allowed, ask, denied }

    @Published private(set) var items: [ClipItem] = []
    @Published private(set) var access = Access.allowed
    @Published var enabled = UserDefaults.standard.bool(forKey: "clipboardHistory") {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "clipboardHistory")
            enabled ? start() : stop()
        }
    }
    /// False while the shelf page is switched off in the settings.
    var isWanted: () -> Bool = { true }

    static let limits = [10, 20, 50]
    @Published var limit = UserDefaults.standard.object(forKey: "clipboardLimit") as? Int ?? 20 {
        didSet { UserDefaults.standard.set(limit, forKey: "clipboardLimit"); trim() }
    }
    /// Content copied on the user's iPhone or iPad (Universal Clipboard).
    @Published var includeRemote = UserDefaults.standard.object(forKey: "clipboardRemote") as? Bool ?? true {
        didSet { UserDefaults.standard.set(includeRemote, forKey: "clipboardRemote") }
    }
    /// Bundle IDs of apps whose copies are not recorded.
    @Published var excludedApps = UserDefaults.standard.stringArray(forKey: "clipboardExcluded") ?? [] {
        didSet { UserDefaults.standard.set(excludedApps, forKey: "clipboardExcluded") }
    }

    /// Whether macOS lets us read the clipboard; nil if it was never asked.
    static var permission: Access? {
        guard #available(macOS 15.4, *) else { return .allowed }
        switch NSPasteboard.general.accessBehavior {
        case .ask: return .ask
        case .alwaysDeny: return .denied
        case .alwaysAllow: return .allowed
        default: return nil
        }
    }
    private static let queue = DispatchQueue(label: "macnotch.clipboard")
    nonisolated private static let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("dev.caspar.macnotch/Clipboard")
    private var timer: Timer?
    private var lastCount = -1
    private var reading = false

    /// Called once at launch.
    func launch() {
        try? FileManager.default.removeItem(at: Self.folder) // left over from the last run
        if enabled { start() }
    }

    private func start() {
        lastCount = -1
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        poll()
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
        clear()
    }

    func clear() {
        items = []
        Self.queue.async { try? FileManager.default.removeItem(at: Self.folder) }
    }

    private func poll() {
        guard !reading else { return }
        let pb = NSPasteboard.general
        guard isWanted() else { lastCount = pb.changeCount; return }
        // Never asked: the first read brings up the system's question.
        // With `.ask` every copy would bring it up again, so wait for "allow" instead.
        let now = Self.permission ?? .allowed
        if access != now { access = now }
        guard now == .allowed, pb.changeCount != lastCount else { return }
        lastCount = pb.changeCount
        if pb.types?.contains(.init("com.apple.is-remote-clipboard")) == true {
            guard includeRemote else { return }
        } else if let app = NSWorkspace.shared.frontmostApplication?.bundleIdentifier, excludedApps.contains(app) {
            return
        }
        reading = true
        // The read waits while macOS asks for permission.
        Self.queue.async {
            let item = Self.read()
            DispatchQueue.main.async {
                self.reading = false
                if let item, self.enabled { self.add(item) }
            }
        }
    }

    private func add(_ item: ClipItem) {
        items = [item] + items.filter { $0.id != item.id }
        trim()
    }

    private func trim() {
        guard items.count > limit else { return }
        for old in items.dropFirst(limit) {
            if case .image(let url, _) = old.content { try? FileManager.default.removeItem(at: url) }
        }
        items = Array(items.prefix(limit))
    }

    /// Password managers mark what must not be recorded.
    nonisolated private static let secret: Set<String> = [
        "org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "org.nspasteboard.AutoGeneratedType",
        "com.agilebits.onepassword",
    ]

    nonisolated static func read(_ pb: NSPasteboard = .general) -> ClipItem? {
        let types = pb.types ?? []
        guard !types.contains(where: { secret.contains($0.rawValue) }) else { return nil }
        if types.contains(.fileURL),
           let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            return ClipItem(id: "f" + urls.map(\.path).joined(separator: "\n"), content: .files(urls))
        }
        // Text first: Office and browsers add a picture of the copied text.
        if let s = pb.string(forType: .string) {
            guard s.count <= 200_000, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return ClipItem(id: "t" + s, content: .text(s))
        }
        guard let png = pb.data(forType: .png)
                ?? pb.data(forType: .tiff).flatMap({ NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) })
        else { return nil }
        let hash = SHA256.hash(data: png).prefix(8).map { String(format: "%02x", $0) }.joined()
        let url = folder.appendingPathComponent("Bild \(hash).png")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        guard (try? png.write(to: url)) != nil, let thumb = Thumbnail.make(url) else { return nil }
        return ClipItem(id: "i" + hash, content: .image(url, thumb))
    }

    /// Puts an entry back on the clipboard.
    func copy(_ item: ClipItem) {
        switch item.content {
        case .text(let s): Self.write { $0.setString(s, forType: .string) }
        case .image(let url, _): Self.copyImage(url)
        case .files(let urls): Self.write { $0.writeObjects(urls as [NSURL]) }
        }
    }

    static func copyImage(_ url: URL) {
        guard let data = try? Data(contentsOf: url) else { NSSound.beep(); return }
        if let png = url.pathExtension.lowercased() == "png" ? data
            : NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]) {
            write { $0.setData(png, forType: .png) }
        } else { NSSound.beep() }
    }

    private static func write(_ body: (NSPasteboard) -> Void) {
        NSPasteboard.general.clearContents()
        body(.general)
    }
}

enum Thumbnail {
    /// Small preview without decoding the full picture; nil for anything that isn't an image.
    static func make(_ url: URL, size: Int = 320) -> NSImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let img = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: size,
              ] as CFDictionary) else { return nil }
        return NSImage(cgImage: img, size: .zero)
    }

    /// First frame of a video. Blocks, so only in the background.
    static func video(_ url: URL, size: Int = 320) -> NSImage? {
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: size, height: size)
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var image: CGImage?
        gen.generateCGImageAsynchronously(for: .zero) { img, _, _ in image = img; done.signal() }
        guard done.wait(timeout: .now() + 5) == .success, let image else { return nil }
        return NSImage(cgImage: image, size: .zero)
    }
}

// MARK: - Views

struct ClipboardView: View {
    @ObservedObject var model: ClipboardModel

    var body: some View {
        if !model.enabled {
            hint("Merkt sich die letzten \(model.limit) kopierten Texte, Bilder und Dateien, bis MacNotch beendet wird. "
                 + "Als vertraulich markierte Inhalte, z. B. aus Passwort-Managern, werden ausgelassen.",
                 button: "Verlauf einschalten") { model.enabled = true }
        } else if model.access != .allowed, model.items.isEmpty {
            hint("macOS erlaubt MacNotch den Zugriff noch nicht. Bitte in den Systemeinstellungen unter "
                 + "„Datenschutz & Sicherheit“ beim Einsetzen aus anderen Apps für MacNotch „Erlauben“ wählen.",
                 button: "Systemeinstellungen öffnen") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Pasteboard") {
                    NSWorkspace.shared.open(url)
                    AppState.shared.collapse()
                }
            }
        } else if model.items.isEmpty {
            hint("Noch nichts kopiert")
        } else {
            TileGrid { ForEach(model.items) { ClipTile(item: $0, model: model) } }
        }
    }

    private func hint(_ text: String, button: String? = nil, action: @escaping () -> Void = {}) -> some View {
        VStack(spacing: 10) {
            Text(text).font(.system(size: 12)).foregroundStyle(.white.opacity(0.55))
                .multilineTextAlignment(.center).frame(maxWidth: 440)
            if let button {
                Button(action: action) {
                    Text(button).font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 14).frame(height: 28)
                        .background(.white.opacity(0.16), in: Capsule())
                }
                .buttonStyle(PressStyle())
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct ScreenshotsView: View {
    @ObservedObject var model: FilesModel
    let open: (URL) -> Void

    var body: some View {
        if model.screenshots.isEmpty {
            Text(model.loaded ? "Keine Screenshots oder Bildschirmaufnahmen in den letzten 30 Tagen" : "Wird geladen …")
                .font(.system(size: 12)).foregroundStyle(.white.opacity(0.4))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            TileGrid { ForEach(model.screenshots) { ShotTile(shot: $0, list: model.screenshots.map(\.item), model: model, open: open) } }
        }
    }
}

private struct TileGrid<C: View>: View {
    @ViewBuilder let content: C
    var body: some View {
        ScrollView(showsIndicators: false) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), spacing: 8) { content }
        }
    }
}

/// Rounded tile with a caption line; `hover` shows the buttons.
private struct Tile<C: View, F: View, B: View>: View {
    let caption: String
    @ViewBuilder let content: C
    /// Covers the whole tile, below the buttons.
    @ViewBuilder let front: F
    @ViewBuilder let buttons: B
    @State private var hover = false

    var body: some View {
        VStack(spacing: 0) {
            content.frame(maxWidth: .infinity, maxHeight: .infinity).clipped()
            Text(caption).font(.system(size: 9, weight: .medium)).foregroundStyle(.white.opacity(0.5)).lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 7).frame(height: 17)
        }
        .frame(height: 78)
        .background(.white.opacity(hover ? 0.15 : 0.08))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay { front }
        .overlay(alignment: .topTrailing) {
            if hover {
                HStack(spacing: 0) { buttons }
                    .font(.system(size: 10, weight: .semibold))
                    .buttonStyle(PressStyle())
                    .background(.black.opacity(0.7), in: Capsule())
                    .padding(4)
            }
        }
        .contentShape(Rectangle())
        .onHover { hover = $0 }
    }
}

private func ago(_ date: Date) -> String {
    Date().timeIntervalSince(date) < 60 ? "gerade eben"
        : date.formatted(.relative(presentation: .named).locale(Locale(identifier: "de")))
}

private struct ClipTile: View {
    let item: ClipItem
    let model: ClipboardModel
    @State private var copied = false

    var body: some View {
        Tile(caption: copied ? "Kopiert ✓" : ago(item.date)) {
            switch item.content {
            case .text(let s):
                Text(s.prefix(300).trimmingCharacters(in: .whitespacesAndNewlines))
                    .font(.system(size: 10)).multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding([.horizontal, .top], 7)
            case .image(_, let thumb):
                Color.clear.overlay { Image(nsImage: thumb).resizable().scaledToFill() }.clipped()
            case .files(let urls):
                Label(urls.count == 1 ? urls[0].lastPathComponent : "\(urls.count) Dateien", systemImage: "doc.on.doc")
                    .font(.system(size: 10, weight: .medium)).lineLimit(2).padding(7)
            }
        } front: { EmptyView() } buttons: { EmptyView() }
        .onTapGesture(perform: copy)
        .onDrag {
            switch item.content {
            case .text(let s): NSItemProvider(object: s as NSString)
            case .image(let url, _): NSItemProvider(object: url as NSURL)
            case .files(let urls): NSItemProvider(object: urls[0] as NSURL)
            }
        }
        .help("Klicken kopiert es wieder in die Zwischenablage")
        .contextMenu {
            Button("Kopieren", action: copy)
            Divider()
            Button("Verlauf leeren") { model.clear() }
        }
    }

    private func copy() {
        model.copy(item)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { copied = false }
    }
}

private struct ShotTile: View {
    let shot: Screenshot
    let list: [RecentItem]
    @ObservedObject var model: FilesModel
    let open: (URL) -> Void
    @State private var copied = false

    var body: some View {
        let url = shot.item.url, pinned = model.isPinned(url)
        Tile(caption: copied ? "Kopiert ✓" : shot.item.date.map(ago) ?? "") {
            if let t = shot.thumb {
                Color.clear.overlay { Image(nsImage: t).resizable().scaledToFill() }.clipped()
            } else {
                Image(nsImage: shot.item.icon).resizable().frame(width: 34, height: 34)
            }
        } front: {
            if let d = shot.duration {
                Label(TimerModel.format(Int(d.rounded())), systemImage: "play.fill")
                    .font(.system(size: 9, weight: .semibold).monospacedDigit())
                    .padding(.horizontal, 6).frame(height: 16)
                    .background(.black.opacity(0.7), in: Capsule())
                    .padding(5)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            Color.clear.fileMouse(shot.item, in: list, model: model, radius: 10, open: open)
        } buttons: {
            if shot.thumb != nil {
                Button {
                    // Videos go on the clipboard as a file.
                    if shot.duration == nil { ClipboardModel.copyImage(url) } else { model.copy([url]) }
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { copied = false }
                } label: { Image(systemName: "doc.on.doc").frame(width: 24, height: 20) }
                    .help("In die Zwischenablage kopieren")
            }
            Button { pinned ? model.unpin(url) : model.pin(url) } label: {
                Image(systemName: pinned ? "pin.slash.fill" : "pin.fill").frame(width: 24, height: 20)
            }
            .help(pinned ? "Aus der Ablage nehmen" : "In die Ablage")
        }
        .fileMenu(shot.item, model: model, open: open)
    }
}

/// Switches between clipboard and screenshots, in the header.
struct ShelfTabs: View {
    @ObservedObject var model: FilesModel
    let onOpen: () -> Void

    var body: some View {
        if model.selection.isEmpty { tabs } else { SelectionBar(model: model, onOpen: onOpen) }
    }

    private var tabs: some View {
        HStack(spacing: 2) {
            ForEach(FilesModel.Tab.allCases, id: \.self) { t in
                Button { model.tab = t } label: {
                    Text(t.rawValue).font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 9).frame(height: 20)
                        .foregroundStyle(.white.opacity(model.tab == t ? 1 : 0.5))
                        .background(.white.opacity(model.tab == t ? 0.18 : 0), in: Capsule())
                        .contentShape(Capsule())
                }
            }
        }
        .padding(2)
        .background(.white.opacity(0.07), in: Capsule())
    }
}
