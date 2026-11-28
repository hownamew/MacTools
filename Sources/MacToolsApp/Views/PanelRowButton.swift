import SwiftUI

/// Full-width menu row with the kit's hover highlight. Used for the panel's footer actions.
///
/// Mirrors the kit's menu item: 24 pt tall, glyph in a 16 pt column with the title on the row's
/// text column, an 8 pt-radius highlight inset from the panel edge, and — once highlighted —
/// a white foreground over the accent fill.
struct PanelRowButton: View {
    let title: String
    let systemImage: String
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: PanelMetrics.iconSpacing) {
                Image(systemName: systemImage)
                    .font(.system(size: 12))
                    .foregroundStyle(isHovering ? PanelColor.onSelection : Color.secondary)
                    .frame(width: PanelMetrics.iconWidth)
                Text(title)
                    .font(.body)
                Spacer(minLength: 0)
            }
            .foregroundStyle(isHovering ? PanelColor.onSelection : Color.primary)
            .padding(.horizontal, PanelMetrics.rowPadding)
            .frame(height: PanelMetrics.rowHeight)
            .background {
                RoundedRectangle(cornerRadius: PanelMetrics.rowCornerRadius, style: .continuous)
                    .fill(isHovering ? PanelColor.selection : Color.clear)
            }
            // The highlight stops short of the panel edge; the hit area does not, so the whole
            // row is clickable the way a real menu item is.
            .padding(.horizontal, PanelMetrics.rowInset)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.1)) { isHovering = hovering }
        }
    }
}
