import AppKit
import SwiftUI

/// What the current display looks like at its top edge. Measured, not looked up by model name, so every
/// notch size, display scaling and future MacBook fits by itself.
struct NotchGeometry: Equatable {
    var hasNotch: Bool
    /// The hardware notch, or the empty island on displays without one.
    var size: CGSize
    /// Screen area whose top edge the notch hangs from.
    var frame: CGRect

    /// Start with MACNOTCH_FLAT=1 to try the island on a MacBook with a notch; it then sits below the menu bar.
    private static let simulateFlat = ProcessInfo.processInfo.environment["MACNOTCH_FLAT"] == "1"
    static let islandWidth: CGFloat = 110

    @MainActor
    static func detect(_ screen: NSScreen) -> NotchGeometry {
        var frame = screen.frame
        let inset = screen.safeAreaInsets.top
        if inset > 0, !simulateFlat, let l = screen.auxiliaryTopLeftArea, let r = screen.auxiliaryTopRightArea {
            return .init(hasNotch: true, size: CGSize(width: frame.width - l.width - r.width, height: inset), frame: frame)
        }
        let menuBar = max(24, frame.maxY - screen.visibleFrame.maxY)
        if simulateFlat { frame.size.height -= menuBar }
        return .init(hasNotch: false, size: CGSize(width: islandWidth, height: simulateFlat ? 24 : menuBar), frame: frame)
    }

    var summary: String {
        hasNotch ? "Mit Notch (\(Int(size.width.rounded())) × \(Int(size.height.rounded())))" : "Ohne Notch"
    }
}

/// One activity on the island. Without a hardware notch in the middle, all of them fit side by side.
struct IslandChip: Equatable, Identifiable {
    enum Content: Equatable {
        /// Cover, optional title, waveform.
        case music(title: String?)
        case symbol(String, Color, String?)
    }
    var id: String
    var content: Content
    var page: HomePage

    static let spacing: CGFloat = 14
    static let padding: CGFloat = 12
    static let maxTitle: CGFloat = 130

    /// Calculated instead of measured by SwiftUI: the window's click area needs it too.
    func width(height: CGFloat) -> CGFloat {
        switch content {
        case .music(let title):
            return Self.coverSize(height) + 7 + 22 + (title.map { min(Self.maxTitle, Self.textWidth($0)) + 7 } ?? 0)
        case .symbol(_, _, let text):
            return 18 + (text.map { Self.textWidth($0) + 4 } ?? 0)
        }
    }

    static func coverSize(_ height: CGFloat) -> CGFloat { max(16, height - 10) }

    private static let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
    private static func textWidth(_ s: String) -> CGFloat {
        ceil((s as NSString).size(withAttributes: [.font: font]).width) + 1
    }

    static func totalWidth(_ chips: [IslandChip], height: CGFloat) -> CGFloat {
        chips.reduce(2 * padding + spacing * CGFloat(chips.count - 1)) { $0 + $1.width(height: height) }
    }

    /// The chip at a distance from the island's left edge; gaps belong to the nearest chip.
    static func at(_ x: CGFloat, in chips: [IslandChip], height: CGFloat) -> IslandChip? {
        var end = padding - spacing / 2
        for chip in chips {
            end += chip.width(height: height) + spacing
            if x < end { return chip }
        }
        return chips.last
    }
}

struct IslandView: View {
    let chips: [IslandChip]
    @ObservedObject var state: AppState

    var body: some View {
        let h = state.notchSize.height
        HStack(spacing: IslandChip.spacing) {
            ForEach(chips) { chip in
                content(chip, h: h)
                    .frame(width: chip.width(height: h))
                    .transition(.scale(scale: 0.9).combined(with: .opacity))
            }
        }
        .font(.system(size: 12, weight: .semibold).monospacedDigit())
        .foregroundStyle(.white)
        .lineLimit(1)
        .frame(height: h)
    }

    @ViewBuilder
    private func content(_ chip: IslandChip, h: CGFloat) -> some View {
        switch chip.content {
        case .music(let title):
            HStack(spacing: 7) {
                ArtworkView(image: state.media.artwork, size: IslandChip.coverSize(h), radius: 5)
                if let title {
                    Text(title).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading)
                }
                Waveform(color: state.media.accent, playing: state.media.isPlaying).frame(width: 22, height: 14)
            }
        case .symbol(let name, let color, let text):
            HStack(spacing: 4) {
                Image(systemName: name).foregroundStyle(color)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 18)
                if let text {
                    Text(text).fixedSize()
                        // The seconds just change: rolling digits all day would distract.
                        .contentTransition(chip.id == "timer" ? .identity : .numericText())
                        .animation(chip.id == "timer" ? nil : .snappy(duration: 0.2), value: text)
                }
            }
        }
    }
}
