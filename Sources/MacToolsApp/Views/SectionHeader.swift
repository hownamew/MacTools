import SwiftUI

/// Section label inside the panel.
///
/// Indented to the same column as the row titles beneath it, which is how AppKit draws a menu
/// section header: same column, one step down in weight, in the secondary label colour.
struct SectionHeader: View {
    private let title: String

    init(_ title: String) {
        self.title = title
    }

    var body: some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, PanelMetrics.titleInset)
            .padding(.vertical, PanelMetrics.headerPadding)
    }
}
