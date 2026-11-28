import SwiftUI

/// Geometry and colour tokens for the panel, lifted from `Apple macOS 27 UI Kit.sketch`.
///
/// The numbers are read straight out of the kit's **Menus** page — row height 24, highlight
/// corner radius 8, item insets (checkmark 0 / symbol 12 / title 31) — and its **Fills**,
/// **Labels**, **Separators** and **System Colors** swatches. Anything the kit expresses as a
/// literal colour is expressed here as the matching *semantic* colour instead, so the panel
/// follows the user's accent, appearance and contrast settings rather than being pinned to the
/// kit's light-mode reference values.
///
/// Type is deliberately left to the semantic styles: the kit's scale is `Body` 13/16,
/// `Headline` 13/16, `Callout` 12/15, `Subheadline` 11/14, `Footnote` 10/13, `Caption` 10/13 —
/// which is exactly what `.body`, `.headline`, `.callout`, `.subheadline`, `.footnote` and
/// `.caption` resolve to on macOS. Using them means the panel tracks Dynamic Type for free.
enum PanelMetrics {
    static let width: CGFloat = 220

    /// Menu row height for the Regular size class. The kit also defines Small (22) and Mini
    /// (19); the panel has room for Regular, and Regular is what a menu bar popover uses.
    static let rowHeight: CGFloat = 24

    /// Highlight corner radius. The kit's hover and submenu-open rectangles are both `r=8`.
    static let rowCornerRadius: CGFloat = 8

    /// Gap between the panel edge and a row's highlight.
    static let rowInset: CGFloat = 5

    /// Gap between a row's highlight and the row's content inside it.
    static let rowPadding: CGFloat = 6

    /// Column reserved for a row's leading glyph, and the gap that follows it. The kit puts the
    /// symbol at x=12 in a 16 pt column with the title at x=31.
    static let iconWidth: CGFloat = 16
    static let iconSpacing: CGFloat = 6

    /// Total distance from the panel edge to a row's content — the highlight inset plus the
    /// padding inside it. Every row uses this so their glyphs share one column.
    static var rowContentInset: CGFloat { rowInset + rowPadding }

    /// Distance from the panel edge to a row's *title*, i.e. past the glyph column. Section
    /// headers align here, which is what keeps the panel reading as one menu instead of as a
    /// stack of unrelated labels.
    static var titleInset: CGFloat { rowContentInset + iconWidth + iconSpacing }

    /// Distance from a row's content edge to its title, for rows that lay out their own
    /// continuation lines (the permission prompts).
    static var titleOffset: CGFloat { iconWidth + iconSpacing }

    static let sectionPadding: CGFloat = 5
    static let headerPadding: CGFloat = 5
}

/// Colours from the kit that have no direct `ShapeStyle` equivalent.
enum PanelColor {
    /// Menu selection fill. The kit paints the hovered row `System Colors/Blue #0069F9` and
    /// flips every glyph in it to white.
    ///
    /// `Color.accentColor` resolves to exactly that blue at the default accent setting and
    /// stays correct when the user picks another one — which is what AppKit's own menu
    /// highlight does, so a custom highlight matches the real menus either way.
    static let selection = Color.accentColor

    /// Foreground used on top of `selection`.
    static let onSelection = Color.white

    /// `System Colors/Orange`. Used for the "something needs your attention" state; the
    /// semantic `.orange` is the same value and adapts to appearance, so it is used directly
    /// at the call sites.
    static let warning = Color.orange
}
