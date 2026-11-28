import AppKit
import SwiftUI

/// The level indicator that appears when a brightness, volume or mute key is pressed.
///
/// Taking the media keys over means macOS no longer draws its own HUD, so the app has to show
/// one. It reproduces the system's current HUD exactly: a wide glass capsule in the top-right
/// corner holding the glyph and a segmented level bar, rather than a slider of our own.
@MainActor
final class DisplayHUD {
    static let shared = DisplayHUD()

    private var panel: NSPanel?
    private var hideWork: DispatchWorkItem?

    /// Capsule size and placement measured from the system HUD on macOS 27: 300 × 64, with a
    /// 10 pt gap below the menu bar and a 50 pt inset from the right edge.
    private static let size = CGSize(width: 300, height: 64)

    func show(symbol: String, level: Double) {
        let panel = ensurePanel()
        (panel.contentView as? NSHostingView<HUDContent>)?.rootView = HUDContent(
            symbol: symbol,
            level: min(max(level, 0), 1)
        )
        position(panel)
        panel.alphaValue = 1
        panel.orderFrontRegardless()

        hideWork?.cancel()
        let work = DispatchWorkItem { [weak panel] in
            guard let panel else { return }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.22
                panel.animator().alphaValue = 0
            } completionHandler: {
                panel.orderOut(nil)
            }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9, execute: work)
    }

    private func ensurePanel() -> NSPanel {
        if let panel { return panel }

        let panel = NSPanel(
            contentRect: CGRect(origin: .zero, size: Self.size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(
            rootView: HUDContent(symbol: "sun.max.fill", level: 0.5)
        )
        self.panel = panel
        return panel
    }

    /// Top-right of the display the pointer is on, at the system HUD's insets.
    private func position(_ panel: NSPanel) {
        let pointer = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) })
            ?? NSScreen.main
        else { return }

        let visible = screen.visibleFrame
        panel.setFrameOrigin(
            NSPoint(
                x: visible.maxX - Self.size.width - 50,
                y: visible.maxY - Self.size.height - 10
            )
        )
    }
}

/// Glyph on the leading edge, a row of level segments on the trailing edge — the system HUD's
/// layout. The segments are a fixed row: the lit count tracks the level, the rest stay dim.
private struct HUDContent: View {
    let symbol: String
    let level: Double

    private static let segments = 16

    var body: some View {
        HStack(spacing: 13) {
            Image(systemName: symbol)
                .font(.system(size: 26))
                .frame(width: 26)

            HStack(spacing: 1.5) {
                ForEach(0..<Self.segments, id: \.self) { index in
                    Capsule()
                        .fill(Color.white.opacity(opacity(for: index)))
                        .frame(width: 11.5, height: 4.5)
                }
            }

            Spacer(minLength: 0)
        }
        .padding(.leading, 22)
        .padding(.trailing, 30)
        .frame(width: 300, height: 64)
        .modifier(HUDSurface())
    }

    private func opacity(for index: Int) -> Double {
        let lit = Int((level * Double(Self.segments)).rounded())
        return index < lit ? 0.92 : 0.28
    }
}

/// One piece of glass, so no `GlassEffectContainer` is needed. The hairline stroke is what makes
/// the capsule read as a surface over bright wallpaper.
private struct HUDSurface: ViewModifier {
    private var shape: Capsule { Capsule() }

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
                .glassEffect(.clear, in: shape)
                .overlay(shape.strokeBorder(Color.white.opacity(0.18), lineWidth: 1))
        } else {
            content
                .background(.ultraThinMaterial, in: shape)
                .overlay(shape.strokeBorder(Color.white.opacity(0.18), lineWidth: 1))
        }
    }
}
