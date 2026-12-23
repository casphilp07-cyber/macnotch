import AppKit
import SwiftUI
import Combine
import CoreImage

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
    /// Full-screen blurred cover behind the card. Ignores the mouse, so the login controls stay usable.
    private var backdrop: NSPanel?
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
        let layout = LockLayout(screen: screen.frame.size, origin: screen.frame.origin)
        let w = window ?? makeWindows(layout)
        guard let back = backdrop else { return }
        back.setFrame(screen.frame, display: true)
        // Ends above the user picture and password field, so it can never take their clicks.
        w.setFrame(CGRect(x: screen.frame.midX - layout.size.width / 2,
                          y: screen.frame.maxY - layout.top - layout.size.height,
                          width: layout.size.width, height: layout.size.height), display: true)
        for panel in [back, w] {
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            if onLockScreen { SkyLight.shared.delegate(panel) }
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.35
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
            w.animator().alphaValue = 1
            back.animator().alphaValue = 1
        }
        media.lyrics.load(title: media.title, artist: media.artist, album: media.album, duration: media.duration)
    }

    private func hide() {
        guard let w = window else { return }
        let back = backdrop
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.2
            w.animator().alphaValue = 0
            back?.animator().alphaValue = 0
        }, completionHandler: {
            MainActor.assumeIsolated {
                w.orderOut(nil)
                back?.orderOut(nil)
                // A window that was moved into the SkyLight space can't come back cleanly: rebuild next time.
                self.window = nil
                self.backdrop = nil
            }
        })
    }

    private func makeWindows(_ layout: LockLayout) -> NSPanel {
        let mode = LockMode()
        let back = makePanel(LockBackdrop(media: media, mode: mode, layout: layout))
        back.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue - 1)
        back.ignoresMouseEvents = true
        backdrop = back
        let w = makePanel(LockMusicCard(media: media, lyrics: media.lyrics, mode: mode, layout: layout))
        window = w
        return w
    }

    private func makePanel<V: View>(_ view: V) -> NSPanel {
        let w = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.level = .screenSaver
        w.canBecomeVisibleWithoutLogin = true
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        w.isReleasedWhenClosed = false
        let host = FirstMouseHostingView(rootView: view)
        host.sizingOptions = []
        w.contentView = host
        return w
    }
}

// MARK: - Layout

/// What the lock screen shows: the small card, the card with lyrics, the big cover, or lyrics in the cover's place.
@MainActor
final class LockMode: ObservableObject {
    @Published var cover = false
    @Published var lyrics = false
    var bigCover: Bool { cover && !lyrics }

    static let animation = Animation.spring(duration: 0.5, bounce: 0.08)

    func toggleLyrics() {
        withAnimation(Self.animation) {
            lyrics.toggle()
            // Without the backdrop, lyrics in the cover's place would sit unreadable on the wallpaper: use the card.
            if !LockLayout.blurredBackdrop { cover = false }
        }
    }

    /// Small cover → big cover, big cover → small card.
    func tapCover() {
        withAnimation(Self.animation) {
            if bigCover { cover = false } else { cover = true; lyrics = false }
        }
    }
}

/// Positions relative to the screen height (origin top left), derived from where macOS puts clock and login.
struct LockLayout {
    /// Blurred cover over the whole lock screen, with its own small clock. Off: the wallpaper and the macOS
    /// clock stay visible and the big cover sits below the clock.
    static let blurredBackdrop = false

    let screen: CGSize
    /// Bottom left of the screen in global coordinates, to compare with the mouse position.
    var origin = CGPoint.zero
    let cardWidth: CGFloat = 420

    var clockY: CGFloat { screen.height * 0.095 }
    /// The card window: from just below the clock to just above the user picture.
    var top: CGFloat { (Self.blurredBackdrop ? clockY + 18 : screen.height * 0.26) - coverInset }
    /// Room above the cover for its shadow.
    var coverInset: CGFloat { 30 }
    var bottom: CGFloat { screen.height * 0.79 }
    var size: CGSize { CGSize(width: max(cardWidth, coverSize) + 100, height: bottom - top) }

    var bigCardHeight: CGFloat { 140 }
    var lyricsCardHeight: CGFloat { 149 }
    var coverSize: CGFloat { max(200, min(480, bottom - top - coverInset - lyricsCardHeight - 24)) }
    /// User picture to password field, origin top left.
    var login: CGRect {
        CGRect(x: screen.width / 2 - 110, y: screen.height * 0.825, width: 220, height: screen.height * 0.127)
    }
    /// The mouse (global, origin bottom left) is near the login area, which extends to the bottom edge.
    func isOverLogin(_ mouse: CGPoint) -> Bool {
        let x = mouse.x - origin.x, y = screen.height - (mouse.y - origin.y)
        return abs(x - login.midX) < 170 && y > screen.height * 0.795 && y <= screen.height
    }
    /// Top of the small card inside the window.
    var smallCardY: CGFloat { screen.height * 0.36 - top }
}

// MARK: - Backdrop

struct LockBackdrop: View {
    @ObservedObject var media: MediaController
    @ObservedObject var mode: LockMode
    let layout: LockLayout
    @State private var blurred: NSImage?
    @State private var loginVisible = false
    private let closedMask: CGImage?
    private let openMask: CGImage?

    init(media: MediaController, mode: LockMode, layout: LockLayout) {
        self.media = media
        self.mode = mode
        self.layout = layout
        closedMask = Self.holeMask(layout, login: false)
        openMask = Self.holeMask(layout, login: true)
    }

    var body: some View {
        ZStack(alignment: .top) {
            if mode.cover && LockLayout.blurredBackdrop {
                blurredCover.transition(.opacity)
                clock.transition(.opacity.combined(with: .scale(scale: 2, anchor: .top)))
            }
        }
        .frame(width: layout.screen.width, height: layout.screen.height, alignment: .top)
        .environment(\.colorScheme, .dark)
        .task(id: mode.cover) { await watchLogin() }
        .onAppear { blurred = media.artwork.flatMap(Self.blur) }
        .onChange(of: media.artwork) { _, new in
            withAnimation(.easeInOut(duration: 0.6)) { blurred = new.flatMap(Self.blur) }
        }
    }

    /// Uncovers the login area while the mouse is over it or a password is being typed. This polls because the
    /// backdrop must not receive mouse events, and other windows' events aren't delivered on the lock screen.
    private func watchLogin() async {
        loginVisible = false
        guard LockLayout.blurredBackdrop else { return }
        var lastActive = Date.distantPast
        while mode.cover, !Task.isCancelled {
            let sinceKey = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
            if layout.isOverLogin(NSEvent.mouseLocation) || sinceKey < 4 { lastActive = Date() }
            let visible = Date().timeIntervalSince(lastActive) < 0.8
            if visible != loginVisible {
                withAnimation(.easeOut(duration: visible ? 0.25 : 0.5)) { loginVisible = visible }
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Blurs once per cover on a tiny copy; stretched to the screen it looks the same as a huge live blur.
    private static func blur(_ image: NSImage) -> NSImage? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let source = CIImage(cgImage: cg)
        let scale = 200 / max(source.extent.width, source.extent.height, 1)
        let small = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let out = small.clampedToExtent().applyingGaussianBlur(sigma: 16)
            .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.4])
        guard let result = CIContext().createCGImage(out, from: small.extent.integral) else { return nil }
        return NSImage(cgImage: result, size: small.extent.size)
    }

    private var blurredCover: some View {
        ZStack {
            Color.black
            if let image = blurred {
                Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fill)
                    .frame(width: layout.screen.width, height: layout.screen.height)
                    .id(ObjectIdentifier(image))
                    .transition(.opacity)
            } else {
                LinearGradient(colors: [.pink, .purple], startPoint: .topLeading, endPoint: .bottomTrailing)
            }
            Color.black.opacity(0.4)
        }
        .frame(width: layout.screen.width, height: layout.screen.height)
        .clipped()
        .mask {
            // The closed mask fades out on top of the open one, which reveals the login area.
            ZStack {
                if let openMask { Image(decorative: openMask, scale: 1).resizable() }
                if let closedMask { Image(decorative: closedMask, scale: 1).resizable().opacity(loginVisible ? 0 : 1) }
            }
        }
    }

    /// Covers everything except the status icons and, if asked, the login controls: macOS draws both below this
    /// window, so they are only visible through a hole. Drawn once as an image at half size.
    private static func holeMask(_ layout: LockLayout, login: Bool) -> CGImage? {
        let screen = layout.screen
        let w = Int(screen.width / 2), h = Int(screen.height / 2)
        guard w > 0, h > 0 else { return nil }
        // Solid holes in points, origin top left, and how far their edges fade out.
        // Top right only battery and Wi-Fi stay visible; the keyboard language starts 99 pt from the edge.
        var holes: [(rect: CGRect, radius: Double, feather: Double)] = [
            (CGRect(x: screen.width - 87, y: -60, width: 160, height: 86), 10, 12)
        ]
        if login { holes.append((layout.login, 40, 60)) }
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                var alpha = 1.0
                for (rect, radius, feather) in holes {
                    // Distance to a rounded rectangle, eased over the feather width.
                    let dx = max(abs(Double(x) * 2 - rect.midX) - rect.width / 2 + radius, 0)
                    let dy = max(abs(Double(y) * 2 - rect.midY) - rect.height / 2 + radius, 0)
                    let t = min(max(((dx * dx + dy * dy).squareRoot() - radius) / feather, 0), 1)
                    alpha *= t * t * (3 - 2 * t)
                }
                pixels[(y * w + x) * 4 + 3] = UInt8(alpha * 255)
            }
        }
        return pixels.withUnsafeMutableBytes { buffer in
            CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
        }
    }

    private var clock: some View {
        TimelineView(.everyMinute) { context in
            HStack(spacing: 10) {
                Text(context.date, format: .dateTime.hour().minute()).fontWeight(.bold)
                Text(context.date, format: .dateTime.weekday(.abbreviated).day().month(.abbreviated))
                    .fontWeight(.semibold).foregroundStyle(.white.opacity(0.8))
            }
            .font(.system(size: 20).monospacedDigit())
            .foregroundStyle(.white)
        }
        .frame(height: 24)
        .padding(.top, layout.clockY - 12)
    }
}

// MARK: - Card

struct LockMusicCard: View {
    @ObservedObject var media: MediaController
    @ObservedObject var lyrics: LyricsModel
    @ObservedObject var mode: LockMode
    let layout: LockLayout

    private var cardHeight: CGFloat {
        if mode.bigCover { return layout.bigCardHeight }
        if mode.cover { return layout.lyricsCardHeight }
        if mode.lyrics { return min(420, layout.size.height - layout.smallCardY) }
        return lyrics.lines.isEmpty ? 149 : 172
    }
    private var cardOrigin: CGPoint {
        CGPoint(x: (layout.size.width - layout.cardWidth) / 2,
                y: mode.cover ? layout.size.height - cardHeight : layout.smallCardY)
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            card
                .frame(width: layout.cardWidth, height: cardHeight, alignment: .top)
                .background {
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .fill(.ultraThinMaterial)
                        .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).fill(.black.opacity(mode.cover ? 0.1 : 0.25)))
                        .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(.white.opacity(0.12)))
                }
                .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                .offset(x: cardOrigin.x, y: cardOrigin.y)

            if mode.cover && mode.lyrics {
                LyricsView(lyrics: lyrics, media: media, fontSize: 22)
                    .frame(width: layout.cardWidth, height: layout.coverSize)
                    .offset(x: cardOrigin.x, y: layout.coverInset)
                    .transition(.opacity)
            }

            // One view for both sizes, so the cover grows out of the card instead of being swapped.
            Button { mode.tapCover() } label: {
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

            if mode.lyrics && !mode.cover {
                LyricsView(lyrics: lyrics, media: media, fontSize: 16)
                    .frame(maxHeight: .infinity)
                    .transition(.opacity)
            }

            TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                let t = media.livePosition
                VStack(alignment: .leading, spacing: 8) {
                    if !mode.lyrics, !mode.cover, !lyrics.lines.isEmpty {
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
