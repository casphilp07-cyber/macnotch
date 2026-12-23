import AppKit
import SwiftUI
import Combine

/// Puts windows above the macOS lock screen via a private SkyLight space
/// (the same trick other notch apps use). Fails silently if the symbols are missing.
@MainActor
final class SkyLight {
    static let shared = SkyLight()

    private typealias MainConnection = @convention(c) () -> Int32
    private typealias SpaceCreate = @convention(c) (Int32, Int32, Int32) -> Int32
    private typealias SpaceSetLevel = @convention(c) (Int32, Int32, Int32) -> Int32
    private typealias ShowSpaces = @convention(c) (Int32, CFArray) -> Int32
    private typealias AddWindows = @convention(c) (Int32, Int32, CFArray, Int32) -> Int32

    private var connection: Int32 = 0
    private var space: Int32 = 0
    private var addWindows: AddWindows?
    let available: Bool

    private init() {
        guard let h = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/SkyLight", RTLD_NOW),
              let c = dlsym(h, "SLSMainConnectionID"), let sc = dlsym(h, "SLSSpaceCreate"),
              let sl = dlsym(h, "SLSSpaceSetAbsoluteLevel"), let ss = dlsym(h, "SLSShowSpaces"),
              let aw = dlsym(h, "SLSSpaceAddWindowsAndRemoveFromSpaces") else {
            available = false
            return
        }
        connection = unsafeBitCast(c, to: MainConnection.self)()
        space = unsafeBitCast(sc, to: SpaceCreate.self)(connection, 1, 0)
        _ = unsafeBitCast(sl, to: SpaceSetLevel.self)(connection, space, 400)
        _ = unsafeBitCast(ss, to: ShowSpaces.self)(connection, [space] as CFArray)
        addWindows = unsafeBitCast(aw, to: AddWindows.self)
        available = true
    }

    func delegate(_ window: NSWindow) {
        guard available else { return }
        _ = addWindows?(connection, space, [window.windowNumber] as CFArray, 7)
    }
}

/// Shows a now-playing card on the lock screen while music is playing.
@MainActor
final class LockScreenController {
    private let media: MediaController
    private var window: NSPanel?
    private var observers: [NSObjectProtocol] = []
    private(set) var locked = false

    var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "lockScreenMusic") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "lockScreenMusic"); if !newValue { hide() } }
    }

    init(media: MediaController) { self.media = media }

    func start() {
        let dnc = DistributedNotificationCenter.default()
        observers.append(dnc.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.didLock() }
        })
        observers.append(dnc.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.didUnlock() }
        })
    }

    private func didLock() {
        locked = true
        guard enabled, media.hasTrack else { return }
        // Give the lock screen a moment to come up before placing the card on top.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, self.locked else { return }
            self.show(onLockScreen: true)
        }
    }

    private func didUnlock() {
        locked = false
        hide()
    }

    /// Preview on the normal desktop (menu → Vorschau).
    func preview() {
        show(onLockScreen: false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self, !self.locked else { return }
            self.hide()
        }
    }

    private func show(onLockScreen: Bool) {
        guard let screen = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? NSScreen.main else { return }
        let layout = LockLayout(screen: screen.frame.size)
        let w = window ?? makeWindow(layout)
        // Ends above the user picture and password field, so it can never take their clicks.
        w.setFrame(CGRect(x: screen.frame.midX - layout.size.width / 2,
                          y: screen.frame.maxY - layout.top - layout.size.height,
                          width: layout.size.width, height: layout.size.height), display: true)
        w.alphaValue = 0
        w.orderFrontRegardless()
        if onLockScreen { SkyLight.shared.delegate(w) }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.35
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
            w.animator().alphaValue = 1
        }
        media.lyrics.load(title: media.title, artist: media.artist, album: media.album, duration: media.duration)
    }

    private func hide() {
        guard let w = window else { return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.2
            w.animator().alphaValue = 0
        }, completionHandler: {
            MainActor.assumeIsolated {
                w.orderOut(nil)
                // A window that was moved into the SkyLight space can't come back cleanly: rebuild next time.
                self.window = nil
            }
        })
    }

    private func makeWindow(_ layout: LockLayout) -> NSPanel {
        let w = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.level = .screenSaver
        w.canBecomeVisibleWithoutLogin = true
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        w.isReleasedWhenClosed = false
        let host = FirstMouseHostingView(rootView: LockMusicCard(media: media, lyrics: media.lyrics, mode: LockMode(), layout: layout))
        host.sizingOptions = []
        w.contentView = host
        window = w
        return w
    }
}

// MARK: - Layout

/// What the lock screen shows: the small card, the card with lyrics, or the big cover above the card.
@MainActor
final class LockMode: ObservableObject {
    enum State { case small, lyrics, cover }
    @Published private(set) var state = State.small
    var bigCover: Bool { state == .cover }
    var lyrics: Bool { state == .lyrics }

    func toggleLyrics() { set(lyrics ? .small : .lyrics) }
    func toggleCover() { set(bigCover ? .small : .cover) }

    private func set(_ new: State) {
        withAnimation(.spring(duration: 0.5, bounce: 0.08)) { state = new }
    }
}

/// Positions relative to the screen height (origin top left), derived from where macOS puts clock and login.
struct LockLayout {
    let screen: CGSize
    let cardWidth: CGFloat = 420

    /// The card window: from just below the clock to just above the user picture.
    var top: CGFloat { screen.height * 0.26 - coverInset }
    /// Room above the cover for its shadow.
    var coverInset: CGFloat { 30 }
    var bottom: CGFloat { screen.height * 0.79 }
    var size: CGSize { CGSize(width: max(cardWidth, coverSize) + 100, height: bottom - top) }

    var bigCardHeight: CGFloat { 140 }
    var coverSize: CGFloat { max(200, min(480, bottom - top - coverInset - bigCardHeight - 33)) }
    /// Top of the small card inside the window.
    var smallCardY: CGFloat { screen.height * 0.36 - top }
}

// MARK: - Card

struct LockMusicCard: View {
    @ObservedObject var media: MediaController
    @ObservedObject var lyrics: LyricsModel
    @ObservedObject var mode: LockMode
    let layout: LockLayout

    private var cardHeight: CGFloat {
        if mode.bigCover { return layout.bigCardHeight }
        if mode.lyrics { return min(420, layout.size.height - layout.smallCardY) }
        return lyrics.lines.isEmpty ? 149 : 172
    }
    private var cardOrigin: CGPoint {
        CGPoint(x: (layout.size.width - layout.cardWidth) / 2,
                y: mode.bigCover ? layout.size.height - cardHeight : layout.smallCardY)
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            card
                .frame(width: layout.cardWidth, height: cardHeight, alignment: .top)
                .background {
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .fill(.ultraThinMaterial)
                        .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).fill(.black.opacity(0.25)))
                        .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(.white.opacity(0.12)))
                }
                .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                .offset(x: cardOrigin.x, y: cardOrigin.y)

            // One view for both sizes, so the cover grows out of the card instead of being swapped.
            Button { mode.toggleCover() } label: {
                ArtworkView(image: media.artwork, size: mode.bigCover ? layout.coverSize : 54, radius: mode.bigCover ? 22 : 10)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressStyle())
            .shadow(color: .black.opacity(0.3), radius: mode.bigCover ? 20 : 6, y: mode.bigCover ? 20 : 3)
            .accessibilityLabel(mode.bigCover ? "Cover verkleinern" : "Cover vergrößern")
            .offset(x: mode.bigCover ? (layout.size.width - layout.coverSize) / 2 : cardOrigin.x + 16,
                    y: mode.bigCover ? layout.coverInset : cardOrigin.y + 16)
        }
        .frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .onChange(of: media.title) { _, _ in
            lyrics.load(title: media.title, artist: media.artist, album: media.album, duration: media.duration)
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 10) {
            header

            if mode.lyrics {
                LyricsView(lyrics: lyrics, media: media, fontSize: 16)
                    .frame(maxHeight: .infinity)
                    .transition(.opacity)
            }

            TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                let t = media.livePosition
                VStack(alignment: .leading, spacing: 8) {
                    if !mode.lyrics, !mode.bigCover, !lyrics.lines.isEmpty {
                        let i = lyrics.currentIndex(at: t)
                        Text(i.map { lyrics.lines[$0].text } ?? " ")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.9))
                            .lineLimit(1)
                            .id(i)
                            .transition(.opacity.combined(with: .offset(y: 4)))
                            .animation(.easeOut(duration: 0.25), value: i)
                    }
                    HStack(spacing: 8) {
                        Text(Self.time(t)).frame(width: 34, alignment: .leading)
                        ProgressBar(value: t / max(media.duration, 1), tint: .white)
                        Text("-" + Self.time(max(media.duration - t, 0))).frame(width: 38, alignment: .trailing)
                    }
                    .font(.system(size: 10, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.55))
                }
            }

            HStack(spacing: 36) {
                control("backward.fill", 15) { media.previous() }
                control(media.isPlaying ? "pause.fill" : "play.fill", 22) { media.playPause() }
                control("forward.fill", 15) { media.next() }
            }
            .frame(maxWidth: .infinity)
        }
        .padding(16)
    }

    private var header: some View {
        ZStack {
            if mode.bigCover {
                VStack(spacing: 2) {
                    Text(media.title).font(.system(size: 14, weight: .semibold))
                    Text(media.artist).font(.system(size: 12)).foregroundStyle(.white.opacity(0.6))
                }
                .lineLimit(1)
                .padding(.horizontal, 40)
                .transition(.opacity)
            } else {
                HStack(spacing: 12) {
                    TrackText(title: media.title, artist: media.artist, titleLines: 1)
                    Spacer(minLength: 0)
                    Image(systemName: "dot.radiowaves.left.and.right")
                        .font(.system(size: 11, weight: .semibold)).foregroundStyle(.green)
                }
                .padding(.leading, 66)
                .padding(.trailing, 40)
                .transition(.opacity)
            }
            lyricsButton.frame(maxWidth: .infinity, alignment: .trailing)
        }
        .frame(height: mode.bigCover ? 40 : 54)
    }

    private var lyricsButton: some View {
        Button { mode.toggleLyrics() } label: {
            Image(systemName: mode.lyrics ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                .font(.system(size: 11, weight: .bold))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 28, height: 28)
                .background(Circle().fill(.white.opacity(0.15)))
                .contentShape(Circle())
        }
        .buttonStyle(PressStyle())
        .accessibilityLabel(mode.lyrics ? "Songtext einklappen" : "Songtext ausklappen")
    }

    private func control(_ s: String, _ size: CGFloat, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: s).font(.system(size: size, weight: .semibold))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 36, height: 30).contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
    }

    static func time(_ s: Double) -> String {
        let v = Int(max(s, 0)); return String(format: "%d:%02d", v / 60, v % 60)
    }
}
