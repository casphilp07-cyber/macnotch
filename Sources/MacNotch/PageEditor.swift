import SwiftUI
import AppKit

/// Settings pane for the notch's functions, like customising a toolbar: drag icons from the palette into
/// the dock, reorder them there, drag them out to switch them off. A click does the same.
struct PageEditor: View {
    @ObservedObject var state: AppState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var drag: Drag?
    @State private var hovered: HomePage?
    /// Goes back to false even when the system cancels a drag, which onEnded doesn't report.
    @GestureState private var dragging = false

    private struct Drag: Equatable {
        let page: HomePage
        let fromDock: Bool
        var location: CGPoint
        /// Slot under the pointer; nil outside the dock area.
        var slot: Int?
    }

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geo in board(Metrics(width: geo.size.width)) }
                .frame(height: Metrics.height)
                .padding(.horizontal, 20).padding(.top, 12)
                // The dragged icon stays above the footer.
                .zIndex(1)
            Spacer(minLength: 0)
            Divider()
            HStack {
                Text(hint).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Button("Standard") { withAnimation(motion) { state.resetPages() } }
                    .disabled(state.pageOrder == HomePage.allCases && state.hiddenPages.isEmpty)
            }
            .font(.callout)
            .padding(.horizontal, 20).padding(.vertical, 10)
        }
        .onChange(of: dragging) { _, on in if !on { drop() } }
    }

    private var hint: String {
        if let p = drag?.page ?? hovered { return "\(p.title): \(p.detail)" }
        return "Die erste Funktion öffnet sich nach dem Start zuerst."
    }

    private var motion: Animation { reduceMotion ? .easeOut(duration: 0.12) : .spring(duration: 0.34, bounce: 0.22) }

    /// The dock as it would look if the drag ended now.
    private var dock: [HomePage] {
        guard let drag else { return state.visiblePages }
        var pages = state.visiblePages.filter { $0 != drag.page }
        if let slot = drag.slot { pages.insert(drag.page, at: min(slot, pages.count)) }
        return pages
    }

    // MARK: Board

    private func board(_ m: Metrics) -> some View {
        let dock = dock
        return ZStack(alignment: .topLeading) {
            stage(m, dock: dock)
            Text("Zieh deine Favoriten in die Leiste …").font(.callout)
                .frame(height: Metrics.captionHeight)
                .offset(y: Metrics.stageHeight)
            ForEach(HomePage.allCases) { p in
                tile(p, inDock: dock.contains(p))
                    .gesture(dragGesture(p, m))
                    .position(m.tile(p))
            }
            // One icon per function. It lives in the dock, under the pointer or (invisible) on its palette
            // tile, so every change of place is a single continuous movement.
            ForEach(HomePage.allCases) { p in icon(p, m, dock: dock) }
        }
        .frame(width: m.width, height: Metrics.height, alignment: .topLeading)
        .coordinateSpace(name: "board")
    }

    /// Small model of the open notch with its dock.
    private func stage(_ m: Metrics, dock: [HomePage]) -> some View {
        let removing = drag.map { $0.fromDock && $0.slot == nil } ?? false
        return ZStack(alignment: .top) {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(LinearGradient(colors: [Color(red: 0.36, green: 0.34, blue: 0.62), Color(red: 0.24, green: 0.44, blue: 0.68)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
            UnevenRoundedRectangle(bottomLeadingRadius: 18, bottomTrailingRadius: 18, style: .continuous)
                .fill(.black)
                .frame(width: 230, height: 46)
                .overlay {
                    Text(removing ? "Loslassen zum Entfernen" : (dock.first ?? state.visiblePages.first)?.title ?? "")
                        .font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                        .contentTransition(.opacity)
                }
            Capsule().fill(.black.opacity(0.85))
                .overlay(Capsule().strokeBorder(.white.opacity(drag?.slot != nil ? 0.35 : 0.1)))
                .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
                .frame(width: CGFloat(max(dock.count, 1)) * m.slot + 12, height: 44)
                .position(x: m.width / 2, y: Metrics.dockY)
        }
        .frame(width: m.width, height: Metrics.stageHeight)
    }

    private func tile(_ p: HomePage, inDock: Bool) -> some View {
        VStack(spacing: 5) {
            Image(systemName: p.symbol).font(.system(size: 15, weight: .medium))
                .frame(width: 40, height: 40)
                .background(.background, in: Circle())
                .overlay(Circle().strokeBorder(.primary.opacity(0.14)))
                .shadow(color: .black.opacity(inDock ? 0 : 0.1), radius: 3, y: 1)
                .scaleEffect(hovered == p && drag == nil && !reduceMotion ? 1.07 : 1)
            Text(p.title).font(.system(size: 11))
        }
        .opacity(inDock ? 0.35 : 1)
        .frame(width: 74, height: Metrics.rowHeight)
        .contentShape(Rectangle())
        .onHover { hover(p, $0) }
        .onTapGesture { toggle(p) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(p.title)
        .accessibilityValue(inDock ? "Ein" : "Aus")
        .accessibilityHint(p.detail)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { toggle(p) }
    }

    private func icon(_ p: HomePage, _ m: Metrics, dock: [HomePage]) -> some View {
        let held = drag?.page == p
        let slot = dock.firstIndex(of: p)
        let place = held ? drag!.location : slot.map { m.dockSlot($0, of: dock.count) } ?? m.icon(p)
        return Image(systemName: p.symbol)
            .font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
            .frame(width: 34, height: 34)
            .background(held ? Color(white: 0.2) : .white.opacity(hovered == p && drag == nil ? 0.16 : 0),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .shadow(color: .black.opacity(held ? 0.4 : 0), radius: 8, y: 4)
            .scaleEffect(held && !reduceMotion ? 1.18 : 1)
            .opacity(held || slot != nil ? 1 : 0)
            .contentShape(Rectangle())
            .onHover { hover(p, $0) }
            .gesture(dragGesture(p, m))
            .contextMenu {
                Button("Nach links") { shift(p, -1) }.disabled(slot == 0)
                Button("Nach rechts") { shift(p, 1) }.disabled(slot == dock.count - 1)
                Divider()
                Button("Entfernen") { toggle(p) }.disabled(dock.count == 1)
            }
            // While held it must keep receiving the drag, even outside the dock.
            .allowsHitTesting(held || slot != nil)
            .accessibilityHidden(slot == nil)
            .accessibilityLabel("\(p.title) in der Leiste")
            .position(place)
            .zIndex(held ? 1 : 0)
    }

    // MARK: Actions

    private func dragGesture(_ p: HomePage, _ m: Metrics) -> some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .named("board"))
            .updating($dragging) { _, on, _ in on = true }
            .onChanged { v in
                let others = state.visiblePages.filter { $0 != p }.count
                let slot = m.slot(at: v.location, count: others + 1)
                if drag == nil {
                    // Picked up: glides from its place to the pointer.
                    withAnimation(motion) { drag = Drag(page: p, fromDock: state.isOn(p), location: v.location, slot: slot) }
                    return
                }
                guard drag?.page == p else { return }
                drag?.location = v.location
                if drag?.slot != slot {
                    withAnimation(motion) { drag?.slot = slot }
                    NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                }
            }
            .onEnded { _ in drop() }
    }

    private func drop() {
        guard drag != nil else { return }
        let pages = dock
        withAnimation(motion) {
            state.setVisible(pages) // ignores an empty dock, the last icon then springs back
            drag = nil
        }
    }

    private func toggle(_ p: HomePage) {
        let on = state.isOn(p)
        if on, state.visiblePages.count == 1 { NSSound.beep(); return }
        withAnimation(motion) { state.setVisible(on ? state.visiblePages.filter { $0 != p } : state.visiblePages + [p]) }
    }

    private func shift(_ p: HomePage, _ by: Int) {
        var pages = state.visiblePages
        guard let i = pages.firstIndex(of: p), pages.indices.contains(i + by) else { return }
        pages.swapAt(i, i + by)
        withAnimation(motion) { state.setVisible(pages) }
    }

    private func hover(_ p: HomePage, _ inside: Bool) {
        withAnimation(.easeOut(duration: 0.12)) {
            if inside { hovered = p } else if hovered == p { hovered = nil }
        }
    }

    // MARK: Geometry

    /// All positions are computed, so icons can travel between palette and dock.
    struct Metrics {
        static let stageHeight: CGFloat = 126
        static let dockY: CGFloat = 86
        static let captionHeight: CGFloat = 38
        static let rowHeight: CGFloat = 72
        static let columns = 6
        static var rows: Int { (HomePage.allCases.count + columns - 1) / columns }
        static var height: CGFloat { stageHeight + captionHeight + CGFloat(rows) * rowHeight }

        let width: CGFloat
        var slot: CGFloat { min(42, (width - 40) / CGFloat(HomePage.allCases.count)) }

        func dockSlot(_ i: Int, of count: Int) -> CGPoint {
            CGPoint(x: width / 2 + (CGFloat(i) - CGFloat(count - 1) / 2) * slot, y: Self.dockY)
        }

        /// The whole stage accepts drops, so nobody has to aim.
        func slot(at p: CGPoint, count: Int) -> Int? {
            guard p.y < Self.stageHeight else { return nil }
            let start = width / 2 - CGFloat(count) * slot / 2
            return min(max(Int(((p.x - start) / slot).rounded(.down)), 0), count - 1)
        }

        func tile(_ p: HomePage) -> CGPoint {
            let i = HomePage.allCases.firstIndex(of: p) ?? 0
            let cell = width / CGFloat(Self.columns)
            return CGPoint(x: (CGFloat(i % Self.columns) + 0.5) * cell,
                           y: Self.stageHeight + Self.captionHeight + (CGFloat(i / Self.columns) + 0.5) * Self.rowHeight)
        }

        /// Centre of the round icon on a palette tile (above its label).
        func icon(_ p: HomePage) -> CGPoint {
            let t = tile(p)
            return CGPoint(x: t.x, y: t.y - 9)
        }
    }
}
