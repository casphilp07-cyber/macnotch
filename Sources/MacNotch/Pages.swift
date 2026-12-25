import SwiftUI
import AppKit

struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.95 : 1)
            .opacity(configuration.isPressed ? 0.75 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

// MARK: - System

struct StatsPage: View {
    @ObservedObject var stats: SystemStats
    @ObservedObject var battery: BatteryMonitor

    var body: some View {
        HStack(spacing: 12) {
            card("CPU", String(format: "%.0f%%", stats.cpu * 100), stats.cpuHistory, .cyan)
            card("Speicher",
                 String(format: "%.1f / %.0f GB", stats.memUsed / 1_073_741_824, stats.memTotal / 1_073_741_824),
                 stats.memHistory, .purple)
            if battery.hasBattery {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Akku").font(.system(size: 11, weight: .medium)).foregroundStyle(.white.opacity(Style.dim))
                    Text("\(battery.level)%").font(.system(size: 20, weight: .semibold).monospacedDigit())
                    Spacer()
                    Label(battery.isCharging ? "Lädt" : (battery.onAC ? "Netzteil" : "Akku"),
                          systemImage: battery.isCharging ? "bolt.fill" : "powerplug")
                        .font(.system(size: 11)).foregroundStyle(battery.isCharging ? .green : .white.opacity(Style.dim))
                    if let m = battery.minutesToFull {
                        Text("Voll in \(m / 60)h \(m % 60)m").font(.system(size: 11)).foregroundStyle(.white.opacity(Style.dim))
                    }
                }
                .padding(12)
                .frame(width: 120)
                .frame(maxHeight: .infinity, alignment: .topLeading)
                .background(.white.opacity(Style.fill), in: RoundedRectangle(cornerRadius: Style.radiusL, style: .continuous))
            }
        }
        .onAppear { stats.start() }
        .onDisappear { stats.stop() }
    }

    private func card(_ title: String, _ value: String, _ history: [Double], _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 11, weight: .medium)).foregroundStyle(.white.opacity(Style.dim))
            Text(value).font(.system(size: 20, weight: .semibold).monospacedDigit())
            Sparkline(values: history, color: color)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.white.opacity(Style.fill), in: RoundedRectangle(cornerRadius: Style.radiusL, style: .continuous))
    }
}

// MARK: - Memo

struct MemoPage: View {
    @AppStorage("memo") private var text = ""

    var body: some View {
        ZStack(alignment: .topLeading) {
            TextEditor(text: $text)
                .font(.system(size: 13))
                .scrollContentBackground(.hidden)
                .padding(8)
            if text.isEmpty {
                Text("Notiz schreiben …").foregroundStyle(.white.opacity(Style.dim)).padding(.leading, 13).padding(.top, 8)
                    .allowsHitTesting(false)
            }
        }
        .background(.white.opacity(Style.fill), in: RoundedRectangle(cornerRadius: Style.radiusL, style: .continuous))
    }
}

// MARK: - Scroll wheel helper

extension View {
    func onScrollWheel(_ action: @escaping (CGFloat) -> Void) -> some View {
        overlay(ScrollWheelCatcher(action: action))
    }
}

private struct ScrollWheelCatcher: NSViewRepresentable {
    let action: (CGFloat) -> Void
    func makeNSView(context: Context) -> CatcherView { CatcherView(action: action) }
    func updateNSView(_ v: CatcherView, context: Context) { v.action = action }

    final class CatcherView: NSView {
        var action: (CGFloat) -> Void
        private var accum: CGFloat = 0
        init(action: @escaping (CGFloat) -> Void) { self.action = action; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError() }
        override func scrollWheel(with e: NSEvent) {
            accum += e.scrollingDeltaY
            if abs(accum) > 8 { action(accum); accum = 0 }
        }
        override func hitTest(_ point: NSPoint) -> NSView? {
            // Only intercept scroll events; let clicks fall through.
            NSApp.currentEvent?.type == .scrollWheel ? super.hitTest(point) : nil
        }
    }
}
