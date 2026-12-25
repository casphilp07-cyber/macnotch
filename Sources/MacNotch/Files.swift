import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - Model

/// Name, folder and icon are looked up once in the background, so drawing a row never touches the disk.
struct RecentItem: Identifiable, Equatable, @unchecked Sendable {
    let url: URL
    let date: Date?
    let name: String
    let parent: String
    let icon: NSImage
    var id: String { url.path }

    init(path: String, date: Date?) {
        url = URL(fileURLWithPath: path)
        self.date = date
        name = FileManager.default.displayName(atPath: path)
        parent = FileManager.default.displayName(atPath: (path as NSString).deletingLastPathComponent)
        icon = NSWorkspace.shared.icon(forFile: path)
    }
    static func == (a: Self, b: Self) -> Bool { a.url == b.url && a.date == b.date }
}

struct Screenshot: Identifiable, Equatable, @unchecked Sendable {
    let item: RecentItem
    let thumb: NSImage?
    /// Length in seconds; only set for screen recordings.
    let duration: Double?
    var id: String { item.id }
    static func == (a: Self, b: Self) -> Bool { a.item == b.item }
}

/// Recently used files and folders (from Spotlight) plus the ones the user put down here.
@MainActor
final class FilesModel: ObservableObject {
    @Published private(set) var files: [RecentItem] = []
    @Published private(set) var folders: [RecentItem] = []
    @Published private(set) var screenshots: [Screenshot] = []
    @Published private(set) var loaded = false
    enum Tab: String, CaseIterable, Identifiable { var id: String { rawValue }; case clipboard = "Zwischenablage", screenshots = "Screenshots", closed = "Geschlossen" }
    @Published var tab = Tab.clipboard { didSet { selection = [] } }
    /// ⌘-clicked files, in the order they were clicked.
    @Published var selection: [URL] = []
    /// Paths only: the originals stay where they are.
    @Published private(set) var pinned = UserDefaults.standard.stringArray(forKey: "pinnedFiles") ?? [] {
        didSet { UserDefaults.standard.set(pinned, forKey: "pinnedFiles"); loadPins() }
    }
    /// Pinned items that still exist; an unplugged drive only hides them.
    @Published private(set) var pinnedItems: [RecentItem] = []
    /// Protected folders macOS doesn't let us see; Spotlight silently leaves their files out.
    @Published private(set) var blocked: [String] = []

    private var refresh: Task<Void, Never>?
    /// Two pages share this; when switching, the new one appears before the old one is gone.
    private var viewers = 0
    /// Pinning only makes sense while the shelf page is switched on.
    var canPin: Bool { AppState.shared.isOn(.shelf) }

    /// Loads when the page opens and every few seconds while it stays open. The last list shows meanwhile.
    func start() {
        viewers += 1
        if !selection.isEmpty { selection = [] }
        guard refresh == nil else { return }
        loadPins()
        refresh = Task { [weak self] in
            while !Task.isCancelled {
                let r = await Task.detached(priority: .userInitiated) { Self.scan() }.value
                guard let self else { return }
                if blocked != r.blocked { blocked = r.blocked }
                if files != r.files { files = r.files }
                if folders != r.folders { folders = r.folders }
                if screenshots != r.screenshots { screenshots = r.screenshots }
                if !loaded { loaded = true }
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }

    func stop() {
        viewers -= 1
        guard viewers <= 0 else { return }
        viewers = 0
        if !selection.isEmpty { selection = [] }
        refresh?.cancel()
        refresh = nil
    }

    // MARK: Spotlight (background only: thousands of hits take a moment to read)

    private struct Scan: Sendable { var files: [RecentItem] = [], folders: [RecentItem] = [], screenshots: [Screenshot] = [], blocked: [String] = [] }

    nonisolated private static func scan() -> Scan {
        let began = Date()
        var out = Scan()
        // Listing a protected folder makes macOS ask once; this waits for the answer.
        out.blocked = ["Documents", "Downloads", "Desktop"].filter {
            (try? FileManager.default.contentsOfDirectory(atPath: NSHomeDirectory() + "/" + $0)) == nil
        }
        out.screenshots = findScreenshots()
        // "Last used" is only set by opening. Saved, downloaded and edited files count too,
        // but over a shorter time: there are far more of them.
        let text = "kMDItemLastUsedDate >= $time.now(-2592000) || kMDItemDateAdded >= $time.now(-604800)"
            + " || kMDItemFSContentChangeDate >= $time.now(-604800)"
        let keys = [kMDItemContentType, kMDItemLastUsedDate, kMDItemDateAdded, kMDItemFSContentChangeDate] as [CFString?]
        guard let q = MDQueryCreate(nil, text as CFString, keys.compactMap { $0 } as CFArray, nil) else { return out }
        MDQuerySetSearchScope(q, [kMDQueryScopeHome!] as CFArray, 0)
        guard MDQueryExecute(q, CFOptionFlags(kMDQuerySynchronous.rawValue)) else { return out }

        let limit = 15
        var files: [String: Date] = [:], folders: [String: Date] = [:]
        var projects: [String: Bool] = [:]
        let count = MDQueryGetResultCount(q)
        for i in 0..<count {
            func value(_ key: CFString) -> AnyObject? {
                MDQueryGetAttributeValueOfResultAtIndex(q, key, i).map { Unmanaged<AnyObject>.fromOpaque($0).takeUnretainedValue() }
            }
            // The path is the one attribute a query doesn't deliver along with the others.
            guard let raw = MDQueryGetResultAtIndex(q, i),
                  let path = MDItemCopyAttribute(Unmanaged<MDItem>.fromOpaque(raw).takeUnretainedValue(), kMDItemPath) as? String,
                  isUserFile(path) else { continue }
            let type = value(kMDItemContentType) as? String
            if type == UTType.applicationBundle.identifier { continue }
            let isFolder = type == UTType.folder.identifier
            let parent = (path as NSString).deletingLastPathComponent
            var dates = [value(kMDItemLastUsedDate) as? Date]
            // Tools rewrite files in code projects all the time: there only opening counts.
            if !inProject(parent, &projects) {
                dates.append(value(kMDItemDateAdded) as? Date)
                if !isFolder { dates.append(value(kMDItemFSContentChangeDate) as? Date) }
            }
            guard let latest = dates.compactMap({ $0 }).max() else { continue }
            if isFolder {
                folders[path] = max(latest, folders[path] ?? .distantPast)
            } else {
                files[path] = latest
                // Using a file also makes its folder a recent one.
                if parent != NSHomeDirectory() { folders[parent] = max(latest, folders[parent] ?? .distantPast) }
            }
        }
        // Same date: by path, so rows don't swap places between two passes.
        func top(_ d: [String: Date]) -> [RecentItem] {
            d.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.prefix(limit).map { RecentItem(path: $0.key, date: $0.value) }
        }
        out.files = top(files)
        out.folders = top(folders)
        dlog("files: \(count) results, \(files.count) files, \(folders.count) folders, no access: \(out.blocked), \(Int(Date().timeIntervalSince(began) * 1000)) ms")
        return out
    }

    nonisolated(unsafe) private static let thumbs = NSCache<NSString, NSImage>()

    /// macOS marks its own screenshots and recordings, so this works wherever they are saved.
    nonisolated private static func findScreenshots() -> [Screenshot] {
        let text = "(kMDItemIsScreenCapture == 1 || kMDItemIsScreenRecording == 1) && kMDItemFSCreationDate >= $time.now(-2592000)"
        guard let q = MDQueryCreate(nil, text as CFString, nil, nil) else { return [] }
        MDQuerySetSearchScope(q, [kMDQueryScopeHome!] as CFArray, 0)
        guard MDQueryExecute(q, CFOptionFlags(kMDQuerySynchronous.rawValue)) else { return [] }
        var found: [(path: String, date: Date, duration: Double?)] = []
        for i in 0..<MDQueryGetResultCount(q) {
            guard let raw = MDQueryGetResultAtIndex(q, i) else { continue }
            let item = Unmanaged<MDItem>.fromOpaque(raw).takeUnretainedValue()
            guard let path = MDItemCopyAttribute(item, kMDItemPath) as? String, isUserFile(path),
                  let date = MDItemCopyAttribute(item, kMDItemFSCreationDate) as? Date else { continue }
            let type = (MDItemCopyAttribute(item, kMDItemContentType) as? String).flatMap { UTType($0) }
            let isVideo = type?.conforms(to: .movie) ?? false
            found.append((path, date, isVideo ? MDItemCopyAttribute(item, kMDItemDurationSeconds) as? Double ?? 0 : nil))
        }
        return found.sorted { $0.date > $1.date }.prefix(16).map { f in
            let thumb = thumbs.object(forKey: f.path as NSString) 
                ?? (f.duration == nil ? Thumbnail.make(URL(fileURLWithPath: f.path)) : Thumbnail.video(URL(fileURLWithPath: f.path)))
            if let thumb { thumbs.setObject(thumb, forKey: f.path as NSString) }
            return Screenshot(item: RecentItem(path: f.path, date: f.date), thumb: thumb, duration: f.duration)
        }
    }

    /// Whether a folder lies in a git repository; `cache` keeps the answers for one pass.
    nonisolated private static func inProject(_ dir: String, _ cache: inout [String: Bool]) -> Bool {
        if let known = cache[dir] { return known }
        guard dir.hasPrefix(NSHomeDirectory() + "/") else { return false }
        let found = FileManager.default.fileExists(atPath: dir + "/.git")
            || inProject((dir as NSString).deletingLastPathComponent, &cache)
        cache[dir] = found
        return found
    }

    /// Contents of these belong to an app, not to the user.
    nonisolated private static let packages: Set<String> = ["app", "photoslibrary", "tvlibrary", "musiclibrary", "bundle", "framework"]

    /// Leaves out hidden files and app data, but keeps cloud folders, which live in ~/Library.
    nonisolated static func isUserFile(_ path: String, home: String = NSHomeDirectory()) -> Bool {
        guard path.hasPrefix(home + "/") else { return false }
        let rel = path.dropFirst(home.count + 1)
        if rel.split(separator: "/").contains(where: {
            $0.hasPrefix(".") || $0 == "node_modules" || packages.contains((String($0) as NSString).pathExtension.lowercased())
        }) { return false }
        guard rel == "Library" || rel.hasPrefix("Library/") else { return true }
        return rel.hasPrefix("Library/Mobile Documents/com~apple~CloudDocs/") || rel.hasPrefix("Library/CloudStorage/")
    }

    // MARK: Selection

    /// Where a ⇧-click starts from: the last item clicked with ⌘ or ⇧.
    private var anchor: URL?

    /// ⇧-click: adds everything between the anchor and this item. `list` is the list it was clicked in.
    func extendSelection(to url: URL, in list: [RecentItem]) {
        let urls = list.map(\.url)
        var range = [url]
        if !selection.isEmpty, let a = anchor.flatMap(urls.firstIndex), let b = urls.firstIndex(of: url) {
            range = Array(urls[min(a, b)...max(a, b)])
        } else { anchor = url }
        selection += range.filter { !selection.contains($0) }
    }

    func toggleSelection(_ url: URL) {
        anchor = url
        if let i = selection.firstIndex(of: url) { selection.remove(at: i) } else { selection.append(url) }
    }
    /// What an action on this item applies to: the selection if it belongs to it, else just the item.
    func targets(_ url: URL) -> [URL] { selection.contains(url) ? selection : [url] }
    func copy(_ urls: [URL]) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects(urls as [NSURL])
    }

    // MARK: Pinned

    private func loadPins() {
        pinnedItems = pinned.filter { FileManager.default.fileExists(atPath: $0) }.map { RecentItem(path: $0, date: nil) }
    }
    func isPinned(_ url: URL) -> Bool { pinned.contains(url.path) }
    func pin(_ url: URL) {
        guard url.isFileURL, !isPinned(url) else { return }
        pinned.append(url.path)
    }
    func unpin(_ url: URL) { pinned.removeAll { $0 == url.path } }
}

// MARK: - Page

/// Recently used files and folders.
struct FilesPage: View {
    @ObservedObject var model: FilesModel
    /// Called after something was opened.
    let onOpen: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !model.blocked.isEmpty {
                Button {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders") {
                        NSWorkspace.shared.open(url)
                        onOpen()
                    }
                } label: {
                    Label("Kein Zugriff auf \(blockedNames) – in den Systemeinstellungen erlauben", systemImage: "lock.fill")
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(.orange).lineLimit(1)
                }
                .buttonStyle(PressStyle())
            }
            HStack(alignment: .top, spacing: 12) {
                column("Zuletzt benutzt", model.files, empty: "Keine zuletzt benutzten Dateien")
                column("Ordner", model.folders, empty: "Keine zuletzt benutzten Ordner").frame(width: 230)
            }
        }
        .onAppear { model.start() }
        .onDisappear { model.stop() }
    }

    private var blockedNames: String {
        model.blocked.map { FileManager.default.displayName(atPath: NSHomeDirectory() + "/" + $0) }.formatted(.list(type: .and).locale(Locale(identifier: "de")))
    }

    private func column(_ title: String, _ items: [RecentItem], empty: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 11, weight: .medium)).foregroundStyle(.white.opacity(Style.dim))
            if items.isEmpty {
                Text(model.loaded ? empty : "Wird geladen …")
                    .font(.system(size: 12)).foregroundStyle(.white.opacity(Style.dim))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(showsIndicators: false) {
                    LazyVStack(spacing: 1) {
                        ForEach(items) { FileRow(item: $0, list: items, model: model, open: open) }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func open(_ url: URL) {
        if NSWorkspace.shared.open(url) { onOpen() } else { NSSound.beep() }
    }
}

/// Things put down for later, plus clipboard history, screenshots and closed windows.
struct ShelfPage: View {
    @ObservedObject var model: FilesModel
    let clipboard: ClipboardModel
    let reopen: ReopenModel
    /// A file is being dragged somewhere on the screen.
    let dragActive: Bool
    /// Called after something was opened.
    let onOpen: () -> Void
    @State private var targeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            shelf(model.pinnedItems)
            switch model.tab {
            case .clipboard: ClipboardView(model: clipboard)
            case .screenshots: ScreenshotsView(model: model, open: open)
            case .closed: ClosedView(model: reopen, onOpen: onOpen)
            }
        }
        .animation(.snappy(duration: 0.22), value: model.pinned)
        .animation(.snappy(duration: 0.22), value: dragActive)
        .contentShape(Rectangle())
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            files.forEach(model.pin)
            return !files.isEmpty
        } isTargeted: { targeted = $0 }
        .onAppear { model.start() }
        .onDisappear { model.stop() }
    }

    private func shelf(_ pins: [RecentItem]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(pins) { PinChip(item: $0, list: pins, model: model, open: open) }
                if pins.isEmpty || dragActive {
                    Label(dragActive ? "Hier ablegen" : "Dateien oder Ordner hierher ziehen",
                          systemImage: dragActive ? "plus" : "tray.and.arrow.down")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(dragActive ? Style.strong : Style.dim))
                        .padding(.horizontal, 8)
                }
            }
            .padding(.horizontal, 6)
            .frame(height: 38)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(targeted ? Style.raised : Style.fill), in: RoundedRectangle(cornerRadius: Style.radiusL, style: .continuous))
    }

    private func open(_ url: URL) {
        if NSWorkspace.shared.open(url) { onOpen() } else { NSSound.beep() }
    }
}

private struct FileRow: View {
    let item: RecentItem
    let list: [RecentItem]
    @ObservedObject var model: FilesModel
    let open: (URL) -> Void
    @State private var hover = false

    var body: some View {
        HStack(spacing: 8) {
            Image(nsImage: item.icon).resizable().frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 0) {
                Text(item.name).font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.middle)
                Text(detail).font(.system(size: 10)).foregroundStyle(.white.opacity(Style.dim)).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, 6)
        .padding(.trailing, hover ? (model.canPin ? 48 : 28) : 6)
        .frame(height: 32)
        .background(.white.opacity(hover ? Style.fill : 0), in: RoundedRectangle(cornerRadius: Style.radiusM, style: .continuous))
        .fileMouse(item, in: list, model: model, radius: 8, open: open)
        .overlay(alignment: .trailing) {
            if hover {
                HStack(spacing: 0) {
                    if model.canPin {
                        Button { model.isPinned(item.url) ? model.unpin(item.url) : model.pin(item.url) } label: {
                            Image(systemName: model.isPinned(item.url) ? "pin.slash.fill" : "pin.fill").frame(width: 22, height: 26)
                                .contentShape(Rectangle())
                        }
                        .help(model.isPinned(item.url) ? "Aus der Ablage nehmen" : "In die Ablage")
                    }
                    Button { NSWorkspace.shared.activateFileViewerSelecting([item.url]) } label: {
                        Image(systemName: "magnifyingglass").frame(width: 22, height: 26).contentShape(Rectangle())
                    }
                    .help("Im Finder zeigen")
                }
                .font(.system(size: 11, weight: .semibold))
                .buttonStyle(PressStyle())
                .padding(.trailing, 4)
            }
        }
        .fileMenu(item, model: model, open: open)
        .onHover { hover = $0 }
    }

    private var detail: String {
        guard let date = item.date else { return item.parent }
        return "\(item.parent) · " + date.formatted(.relative(presentation: .named).locale(Locale(identifier: "de")))
    }
}

private struct PinChip: View {
    let item: RecentItem
    let list: [RecentItem]
    @ObservedObject var model: FilesModel
    let open: (URL) -> Void
    @State private var hover = false

    var body: some View {
        HStack(spacing: 6) {
            Image(nsImage: item.icon).resizable().frame(width: 18, height: 18)
            Text(item.name).font(.system(size: 11, weight: .medium)).lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: 130).fixedSize(horizontal: true, vertical: false)
        }
        .padding(.leading, 8)
        .padding(.trailing, hover ? 26 : 8)
        .frame(height: 28)
        .background(.white.opacity(hover ? Style.raised : Style.fill), in: RoundedRectangle(cornerRadius: Style.radiusM, style: .continuous))
        .fileMouse(item, in: list, model: model, radius: 8, open: open)
        .overlay(alignment: .trailing) {
            if hover {
                Button { model.unpin(item.url) } label: {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).frame(width: 22, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressStyle())
                .help("Aus der Ablage nehmen")
            }
        }
        .fileMenu(item, model: model, open: open)
        .onHover { hover = $0 }
    }
}

extension View {
    /// Click opens, ⌘-click selects, ⇧-click selects a range, dragging takes the file (or the whole selection) along.
    /// Buttons belong in an overlay after this.
    func fileMouse(_ item: RecentItem, in list: [RecentItem], model: FilesModel, radius: CGFloat, open: @escaping (URL) -> Void) -> some View {
        overlay {
            if model.selection.contains(item.url) {
                RoundedRectangle(cornerRadius: radius, style: .continuous).fill(Color.accentColor.opacity(0.3))
                    .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Color.accentColor, lineWidth: 1.5))
                    .allowsHitTesting(false)
            }
        }
        .overlay {
            FileMouseArea(urls: { model.targets(item.url) }) { keys in
                if keys.contains(.shift) { model.extendSelection(to: item.url, in: list) }
                else if keys.contains(.command) { model.toggleSelection(item.url) } else {
                    let urls = model.targets(item.url)
                    model.selection = []
                    urls.forEach(open)
                }
            }
        }
    }

    /// Right-click menu; acts on the whole selection if the item is part of it.
    func fileMenu(_ item: RecentItem, model: FilesModel, open: @escaping (URL) -> Void) -> some View {
        help(item.url.path)
            .contextMenu {
                let urls = model.targets(item.url)
                Button("Öffnen") { model.selection = []; urls.forEach(open) }
                Button("Im Finder zeigen") { NSWorkspace.shared.activateFileViewerSelecting(urls) }
                Button("Kopieren") { model.copy(urls) }
                Button(urls.count > 1 ? "Pfade kopieren" : "Pfad kopieren") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(urls.map(\.path).joined(separator: "\n"), forType: .string)
                }
                if model.canPin {
                    Divider()
                    if urls.allSatisfy(model.isPinned) {
                        Button("Aus der Ablage nehmen") { urls.forEach(model.unpin) }
                    } else {
                        Button("In die Ablage") { urls.forEach(model.pin) }
                    }
                }
            }
    }
}

/// Actions for the selected files, in the header.
struct SelectionBar: View {
    @ObservedObject var model: FilesModel
    let onOpen: () -> Void

    var body: some View {
        let urls = model.selection
        let pinned = urls.allSatisfy(model.isPinned)
        HStack(spacing: 4) {
            Text("\(urls.count) ausgewählt").foregroundStyle(.white.opacity(Style.dim)).padding(.trailing, 4)
            button("Öffnen") {
                model.selection = []
                let opened = urls.filter { NSWorkspace.shared.open($0) }
                if opened.isEmpty { NSSound.beep() } else { onOpen() }
            }
            button("Kopieren") { model.copy(urls); model.selection = [] }
            if model.canPin {
                button(pinned ? "Aus der Ablage" : "In die Ablage") {
                    urls.forEach(pinned ? model.unpin : model.pin)
                    model.selection = []
                }
            }
            Button { model.selection = [] } label: { Image(systemName: "xmark").frame(width: 20, height: 22) }
                .help("Auswahl aufheben")
        }
        .font(.system(size: 10, weight: .semibold))
        .fixedSize()
    }

    private func button(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).padding(.horizontal, 9).frame(height: 22)
                .background(.white.opacity(Style.raised), in: Capsule()).foregroundStyle(.white)
        }
    }
}

/// Header of the recent files page: empty until something is selected.
struct FilesHeader: View {
    @ObservedObject var model: FilesModel
    let onOpen: () -> Void
    var body: some View { if !model.selection.isEmpty { SelectionBar(model: model, onOpen: onOpen) } }
}

/// SwiftUI can only drag one file at a time, so clicks and drags are handled here.
private struct FileMouseArea: NSViewRepresentable {
    let urls: () -> [URL]
    let onClick: (NSEvent.ModifierFlags) -> Void

    func makeNSView(context: Context) -> Area { Area() }
    func updateNSView(_ v: Area, context: Context) { v.urls = urls; v.onClick = onClick }

    final class Area: NSView, NSDraggingSource {
        var urls: () -> [URL] = { [] }
        var onClick: (NSEvent.ModifierFlags) -> Void = { _ in }
        private var down: NSPoint?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }
        /// Only plain left clicks; right-click, scrolling and hovering go on to SwiftUI.
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let e = NSApp.currentEvent, e.type == .leftMouseDown, !e.modifierFlags.contains(.control) else { return nil }
            return super.hitTest(point)
        }

        override func mouseDown(with e: NSEvent) { down = e.locationInWindow }
        override func mouseUp(with e: NSEvent) {
            guard down != nil else { return }
            down = nil
            if bounds.contains(convert(e.locationInWindow, from: nil)) { onClick(e.modifierFlags) }
        }
        override func mouseDragged(with e: NSEvent) {
            guard let d = down, hypot(e.locationInWindow.x - d.x, e.locationInWindow.y - d.y) > 4 else { return }
            down = nil
            let p = convert(e.locationInWindow, from: nil)
            let items = urls().enumerated().map { i, url in
                let item = NSDraggingItem(pasteboardWriter: url as NSURL)
                let shift = CGFloat(min(i, 5)) * 5
                item.setDraggingFrame(NSRect(x: p.x - 16 + shift, y: p.y - 16 - shift, width: 32, height: 32),
                                      contents: NSWorkspace.shared.icon(forFile: url.path))
                return item
            }
            if !items.isEmpty { beginDraggingSession(with: items, event: e, source: self) }
        }

        /// Never a move: the originals stay where they are.
        func draggingSession(_ s: NSDraggingSession, sourceOperationMaskFor c: NSDraggingContext) -> NSDragOperation { .copy }
    }
}
