import MacToolsKit
import SwiftUI

/// The state of the scroll event layer, as a section of its own.
///
/// The headline answers "is it working" and the sentence underneath says what the layer does —
/// or what to do when it is not running — so the section explains itself without a footer.
struct ScrollEngineStatusRow: View {
    let engine: ScrollEngine

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text("事件层")
                    .font(.callout)

                Spacer(minLength: 8)

                HStack(spacing: 5) {
                    Circle()
                        .fill(indicatorColor)
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)

                    Text(statusText)
                        .foregroundStyle(indicatorColor)
                }
            }

            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
    }

    private var indicatorColor: Color {
        switch engine.status {
        case .active: return .green
        case .waitingForPermission: return .orange
        case .idle: return .secondary
        }
    }

    private var statusText: String {
        switch engine.status {
        case .active: return "运行中"
        case .waitingForPermission: return "等待权限"
        case .idle: return "未启用"
        }
    }

    private var detail: String {
        switch engine.status {
        case .active:
            return "已接管滚轮事件并重新合成，对任意应用生效，不需要设备端支持。"
        case .waitingForPermission:
            return "在「系统设置 > 隐私与安全性 > 辅助功能」中勾选 MacTools，随后自动启用。"
        case .idle:
            return "打开「平滑滚动」或「滚轮反转」后启用。"
        }
    }
}
