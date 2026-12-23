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
        // The window always has the unfolded size; the collapsed card sits at its top and the rest is
        // transparent. Unfolded it must end above the user picture and password field.
        let size = CGSize(width: 420, height: max(280, min(420, screen.frame.height * 0.42)))
        let frame = CGRect(x: screen.frame.midX - size.width / 2,
                           y: screen.frame.maxY - screen.frame.height * 0.36 - size.height,
                           width: size.width, height: size.height)
        let w = window ?? makeWindow()
        w.setFrame(frame, display: true)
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

    private func makeWindow() -> NSPanel {
        let w = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.level = .screenSaver
        w.canBecomeVisibleWithoutLogin = true
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        w.isReleasedWhenClosed = false
        let host = FirstMouseHostingView(rootView: LockMusicCard(media: media, lyrics: media.lyrics))
        host.sizingOptions = []
        w.contentView = host
        window = w
        return w
    }
}

// MARK: - Card

struct LockMusicCard: View {
    @ObservedObject var media: MediaController
    @ObservedObject var lyrics: LyricsModel
    @State var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                ArtworkView(image: media.artwork, size: 54, radius: 10)
                    .shadow(color: .black.opacity(0.3), radius: 6, y: 3)
                TrackText(title: media.title, artist: media.artist, titleLines: 1)
                Spacer(minLength: 0)
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.system(size: 11, weight: .semibold)).foregroundStyle(.green)
                Button { withAnimation(.spring(duration: 0.4, bounce: 0)) { expanded.toggle() } } label: {
                    Image(systemName: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 11, weight: .bold))
                        .contentTransition(.symbolEffect(.replace))
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(.white.opacity(0.15)))
                        .contentShape(Circle())
                }
                .buttonStyle(PressStyle())
                .accessibilityLabel(expanded ? "Songtext einklappen" : "Songtext ausklappen")
            }

            if expanded {
                LyricsView(lyrics: lyrics, media: media, fontSize: 16)
                    .frame(maxHeight: .infinity)
                    .transition(.opacity)
            }

            TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                let t = media.livePosition
                VStack(alignment: .leading, spacing: 8) {
                    if !expanded, let i = lyrics.currentIndex(at: t), !lyrics.lines[i].text.isEmpty {
                        Text(lyrics.lines[i].text)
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
        .frame(maxWidth: .infinity, maxHeight: expanded ? .infinity : 168)
        .background {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).fill(.black.opacity(0.25)))
                .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(.white.opacity(0.12)))
        }
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .frame(maxHeight: .infinity, alignment: .top)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .onChange(of: media.title) { _, _ in
            lyrics.load(title: media.title, artist: media.artist, album: media.album, duration: media.duration)
        }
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
