import AppKit
import SwiftUI

/// Hides the scroll indicator that AppKit keeps pinned to a grouped form when the system
/// preference is "Show scroll bars: Always".
///
/// `.scrollIndicators(.hidden)` is not enough there: `Form` is backed by an `NSScrollView` whose
/// scroller style is inherited from that preference, so the legacy scroller stays drawn in the
/// gutter. Switching the enclosing scroll view to overlay scrollers restores the behaviour the
/// settings panes are designed around — the indicator appears only while scrolling.
private struct HiddenScrollIndicator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        Probe()
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // SwiftUI builds the form's scroll view after the background is installed, so the
            // sweep is repeated until the tree has settled.
            for delay in [0.0, 0.1, 0.3, 0.8] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.hideScrollers()
                }
            }
        }

        override func layout() {
            super.layout()
            hideScrollers()
        }

        private func hideScrollers() {
            // The SwiftUI background is not guaranteed to be parented inside the scroll view's
            // document view, so the whole window tree is swept instead of only the ancestors.
            if let root = window?.contentView {
                configure(in: root)
            }
            var candidate = superview
            while let view = candidate {
                if let scrollView = view as? NSScrollView {
                    configure(scrollView)
                    return
                }
                candidate = view.superview
            }
        }

        private func configure(in view: NSView) {
            if let scrollView = view as? NSScrollView {
                configure(scrollView)
            }
            view.subviews.forEach(configure(in:))
        }

        private func configure(_ scrollView: NSScrollView) {
            scrollView.scrollerStyle = .overlay
            scrollView.autohidesScrollers = true
        }
    }
}

extension View {
    /// Keeps settings pages free of a permanently visible scrollbar.
    func hidesScrollIndicator() -> some View {
        background(HiddenScrollIndicator())
    }
}
