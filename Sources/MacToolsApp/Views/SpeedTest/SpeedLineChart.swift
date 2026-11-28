import Charts
import SwiftUI

/// A single line-only chart used beside its sibling for the two directions.
struct SpeedLineChart: View {
    let title: String
    let color: Color
    let samples: [SpeedSample]
    let value: (SpeedSample) -> Double

    private var current: Double { samples.last.map(value) ?? 0 }

    private var upperBound: Double {
        let peak = samples.map(value).max() ?? 0
        let steps: [Double] = [10, 20, 50, 100, 200, 500, 1000, 2000, 5000, 10000]
        let target = max(10, peak * 1.15)
        return steps.first { $0 >= target } ?? target
    }

    private var window: ClosedRange<Date> {
        let end = samples.last?.time ?? Date()
        return end.addingTimeInterval(-60)...end
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(samples.isEmpty ? "—" : String(format: "%.0f Mbps", current))
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(color)
            }

            ZStack {
                if samples.count < 2 {
                    Text("等待数据")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }

                Chart(samples) { sample in
                    LineMark(
                        x: .value("时间", sample.time),
                        y: .value("速率", value(sample))
                    )
                    .foregroundStyle(color)
                    .lineStyle(StrokeStyle(lineWidth: 1.6, lineCap: .round))
                    .interpolationMethod(.monotone)
                }
                .chartXScale(domain: window)
                .chartYScale(domain: 0...upperBound)
                .chartXAxis(.hidden)
                .chartYAxis {
                    AxisMarks(position: .leading, values: [0, upperBound / 2, upperBound]) { _ in
                        AxisGridLine().foregroundStyle(Color.secondary.opacity(0.12))
                        AxisValueLabel()
                            .font(.system(size: 8))
                            .foregroundStyle(.tertiary)
                    }
                }
                .chartPlotStyle { plot in
                    plot.background(Color.clear)
                }
            }
            .frame(height: 74)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.primary.opacity(0.045))
        )
    }
}
