import SwiftUI

/// A missing-permission prompt.
///
/// Deliberately kept to one title line, one explanation line and one primary call to action,
/// with "open System Settings" demoted to a link. The panel only shows these while something is
/// actually missing, so they should read as a nudge rather than as a wall of buttons.
struct PermissionRow: View {
    let title: String
    let detail: String
    let action: () -> Void
    let reveal: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: PanelMetrics.iconSpacing) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(PanelColor.warning)
                    .frame(width: PanelMetrics.iconWidth)

                Text(title)
                    .font(.subheadline.weight(.medium))

                Spacer(minLength: 8)

                Button("授权", action: action)
                    .controlSize(.small)
            }

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 0)

                Button("系统设置", action: reveal)
                    .buttonStyle(.link)
                    .font(.footnote)
            }
            // Continuation lines hang off the title column rather than the glyph column, so the
            // block stays visually tied to the permission it explains.
            .padding(.leading, PanelMetrics.titleOffset)
        }
        .padding(.horizontal, PanelMetrics.rowContentInset)
    }
}
