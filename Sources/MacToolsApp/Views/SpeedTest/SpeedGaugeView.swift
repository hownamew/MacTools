import SwiftUI

/// Log-scale needle gauge shared by the network and disk panes.
///
/// A linear dial would leave ordinary connections or drives pinned near zero, so the scale is
/// logarithmic. The network dial runs 0–5 Gbps; the disk dial runs 0–10 GB/s with its own labels.
struct SpeedGaugeView: View {
    var value: Double
    var unit: String = "Mbps"
    var maxValue: Double = 5000
    var ticks: [(value: Double, label: String)] = SpeedGaugeView.networkTicks

    static let networkTicks: [(value: Double, label: String)] = [
        (0, "0"), (5, "5"), (10, "10"), (20, "20"), (50, "50"),
        (100, "100"), (200, "200"), (500, "500"), (1000, "1G"),
        (2000, "2G"), (5000, "5G"),
    ]

    static let diskTicks: [(value: Double, label: String)] = [
        (0, "0"), (50, "50"), (100, "100"), (200, "200"), (500, "500"),
        (1000, "1K"), (2000, "2K"), (5000, "5K"), (10000, "10K"),
    ]

    private let startAngle = 150.0
    private let sweep = 240.0

    var body: some View {
        GeometryReader { geometry in
            let center = CGPoint(x: geometry.size.width / 2, y: geometry.size.height * 0.60)
            let radius = min(geometry.size.width * 0.34, geometry.size.height * 0.50)
            let needleAngle = angle(for: value) - 270

            ZStack {
                Circle()
                    .trim(from: 0, to: sweep / 360)
                    .rotation(.degrees(startAngle))
                    .stroke(
                        LinearGradient(
                            colors: [.blue, .cyan, .green, .orange],
                            startPoint: .leading,
                            endPoint: .trailing
                        ),
                        style: StrokeStyle(lineWidth: 9, lineCap: .round)
                    )
                    .frame(width: radius * 2, height: radius * 2)
                    .position(center)

                ForEach(ticks.indices, id: \.self) { index in
                    let tick = ticks[index]
                    let radians = angle(for: tick.value) * .pi / 180
                    Path { path in
                        path.move(to: point(center, radians, radius - 9))
                        path.addLine(to: point(center, radians, radius + 2))
                    }
                    .stroke(Color.secondary.opacity(0.45), lineWidth: 1)

                    Text(tick.label)
                        .font(.system(size: 8, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                        .position(point(center, radians, radius + 16))
                }

                ZStack {
                    Capsule()
                        .fill(Color.primary.opacity(0.85))
                        .frame(width: 2.5, height: radius * 0.78)
                        .offset(y: -radius * 0.39)
                    Circle()
                        .fill(Color.primary)
                        .frame(width: 9, height: 9)
                }
                .frame(width: radius * 2, height: radius * 2)
                .rotationEffect(.degrees(needleAngle))
                .position(center)
                .animation(.easeOut(duration: 0.55), value: needleAngle)

                VStack(spacing: 0) {
                    Text(displayValue)
                        .font(.system(size: 26, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                    Text(unit)
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .position(x: center.x, y: center.y + radius * 0.46)
            }
        }
    }

    private var displayValue: String {
        let clamped = min(max(value, 0), maxValue)
        if clamped < 10 { return String(format: "%.1f", clamped) }
        return String(Int(clamped.rounded()))
    }

    private func angle(for value: Double) -> Double {
        let clamped = min(max(value, 0), maxValue)
        let fraction = log10(1 + clamped) / log10(1 + maxValue)
        return startAngle + fraction * sweep
    }

    private func point(_ center: CGPoint, _ radians: Double, _ distance: Double) -> CGPoint {
        CGPoint(
            x: center.x + cos(radians) * distance,
            y: center.y + sin(radians) * distance
        )
    }
}
