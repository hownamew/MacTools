import Charts
import SwiftUI

/// Disk benchmark pane: pick a volume and a test plan, then read the two dials the way a disk
/// utility presents them — write on the left, read on the right, one start control underneath.
struct DiskSpeedTestView: View {
    let service: DiskSpeedTestService

    /// The plan is chosen before the run so a single start button covers both tests.
    private enum Plan: String, CaseIterable, Identifiable {
        case quick
        case sustained

        var id: String { rawValue }

        var label: String {
            switch self {
            case .quick: "快速测试"
            case .sustained: "持续写入"
            }
        }
    }

    @State private var plan: Plan = .quick

    private var columns: [GridItem] {
        [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                volumeCard
                gauges
                SpeedTestRunControl(
                    title: runTitle,
                    isRunning: service.isRunning,
                    status: status,
                    detail: controlDetail,
                    isEnabled: service.isRunning || canStart,
                    action: run
                )
                if service.isRunning {
                    progressBar
                }
                quickResults
                sustainedCard
                footnotes
            }
            .padding(.horizontal, 20)
            .padding(.top, 6)
            .padding(.bottom, 10)
        }
        .scrollIndicators(.hidden)
        .onAppear { service.refreshVolumes() }
    }

    // MARK: - Volume

    private var volumeCard: some View {
        SpeedTestCard {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: "externaldrive")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text("测试磁盘")
                        .font(.system(size: 11, weight: .semibold))

                    Spacer()

                    Picker("", selection: volumeSelection) {
                        ForEach(service.volumes) { volume in
                            Text(volume.name).tag(volume.mountPath)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: 190, alignment: .trailing)
                    .disabled(service.volumes.isEmpty)

                    Button {
                        service.refreshVolumes()
                    } label: {
                        if service.isRefreshing {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .buttonStyle(.borderless)
                    .help("重新读取磁盘")
                }

                if let volume = service.selectedVolume {
                    HStack(spacing: 5) {
                        chip(volume.locationLabel)
                        chip(volume.busLabel)
                        chip(volume.mediumLabel)
                        chip(volume.fileSystem)
                        Spacer(minLength: 4)
                        Text("可用 \(bytes(volume.freeBytes))")
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                    }
                    Text(volume.mountPath)
                        .font(.system(size: 8))
                        .foregroundStyle(.tertiary)
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                HStack(spacing: 8) {
                    Text("测试档位")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)

                    Picker("", selection: $plan) {
                        ForEach(Plan.allCases) { item in
                            Text(item.label).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 176)

                    if plan == .sustained {
                        Picker("", selection: sizeSelection) {
                            Text("8 GB").tag(8)
                            Text("16 GB").tag(16)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 110)
                    }

                    Spacer(minLength: 0)
                }
                .disabled(service.isRunning)

                if case .failed(let message) = service.phase {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.red)
                }
            }
        }
    }

    // MARK: - Dials

    /// Titles sit above each dial, so the needle and the number inside stay unobstructed.
    private var gauges: some View {
        HStack(spacing: 16) {
            gauge(title: "写入", value: writeValue)
            gauge(title: "读取", value: readValue)
        }
    }

    private func gauge(title: String, value: Double) -> some View {
        VStack(spacing: 4) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
            SpeedGaugeView(
                value: value,
                unit: "MB/s",
                maxValue: 10000,
                ticks: SpeedGaugeView.diskTicks
            )
            .frame(height: 190)
        }
        .frame(maxWidth: .infinity)
    }

    private var writeValue: Double {
        if plan == .sustained { return service.sustainedResult?.averageMBps ?? 0 }
        return service.quickResult?.sequentialWriteMBps ?? 0
    }

    private var readValue: Double {
        service.quickResult?.sequentialReadMBps ?? 0
    }

    private var canStart: Bool {
        service.job == nil && service.selectedVolume?.isWritable == true
    }

    /// After a finished run the button re-runs the same plan instead of reading "开始测速".
    private var runTitle: String {
        if service.isRunning { return "取消测试" }
        switch plan {
        case .quick: return service.quickResult == nil ? "开始测速" : "重新测速"
        case .sustained: return service.sustainedResult == nil ? "开始测速" : "重新测速"
        }
    }

    private func run() {
        if service.isRunning {
            service.cancel()
        } else if plan == .quick {
            service.runQuick()
        } else {
            service.runSustained()
        }
    }

    private var status: String {
        if case .failed(let message) = service.phase { return message }
        if service.isRunning {
            return service.phaseText.isEmpty ? "正在测试…" : service.phaseText
        }
        if !service.phaseText.isEmpty { return service.phaseText }
        return "准备就绪"
    }

    private var controlDetail: String? {
        if service.isRunning {
            return service.progressDetail.isEmpty ? "请保持磁盘连接" : service.progressDetail
        }
        if let snapshot = service.lastSnapshot {
            return "上次 · \(snapshot.volumeName) · \(timestamp(snapshot.date))"
        }
        if service.selectedVolume?.isWritable == false {
            return "只读卷无法写入测试"
        }
        return plan == .quick
            ? "1 GB 顺序 · 500×5 MB · 4K 随机"
            : "写入 \(service.sustainedSizeGB) GB 观察热降速"
    }

    // MARK: - Quick results

    private var quickResults: some View {
        SpeedTestCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text("测试结果")
                        .font(.system(size: 11, weight: .semibold))
                    Spacer()
                    Text("1 GB 顺序 · 500×5 MB · 4K 随机")
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                }

                if let quick = service.quickResult {
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 7) {
                        SpeedTestStatRow(label: "顺序写入", value: mbps(quick.sequentialWriteMBps))
                        SpeedTestStatRow(label: "顺序读取", value: mbps(quick.sequentialReadMBps))
                        SpeedTestStatRow(
                            label: "小文件写入 · \(Int(quick.smallFileWritesPerSecond.rounded()))/s",
                            value: mbps(quick.smallFileWriteMBps)
                        )
                        SpeedTestStatRow(label: "小文件读取", value: mbps(quick.smallFileReadMBps))
                        if quick.random4KWriteQD1IOPS > 0 {
                            SpeedTestStatRow(label: "4K 随机写 QD1", value: iops(quick.random4KWriteQD1IOPS))
                            SpeedTestStatRow(label: "4K 随机读 QD1", value: iops(quick.random4KReadQD1IOPS))
                            SpeedTestStatRow(label: "4K 随机写 QD32", value: iops(quick.random4KWriteQD32IOPS))
                            SpeedTestStatRow(label: "4K 随机读 QD32", value: iops(quick.random4KReadQD32IOPS))
                        }
                    }
                    HStack(spacing: 6) {
                        Text("拷贝 10 GB 预计")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        Text(duration(quick.copyTenGBSeconds))
                            .font(.system(size: 10, weight: .semibold))
                            .monospacedDigit()
                    }
                    .padding(.top, 2)
                } else if service.job != .quick {
                    Text(emptyHint)
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    private var emptyHint: String {
        if service.selectedVolume?.isWritable == false {
            return "所选磁盘为只读卷，只能查看信息。"
        }
        return "选择「快速测试」后点开始，读取写入、读取与小文件成绩。"
    }

    // MARK: - Sustained write

    private var sustainedCard: some View {
        SpeedTestCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text("持续写入")
                        .font(.system(size: 11, weight: .semibold))

                    Spacer()

                    Text("\(service.sustainedSizeGB) GB 档位")
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                }

                if let sustained = service.sustainedResult {
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 7) {
                        SpeedTestStatRow(label: "平均", value: mbps(sustained.averageMBps))
                        SpeedTestStatRow(label: "峰值", value: mbps(sustained.peakMBps))
                        SpeedTestStatRow(label: "稳定（后 25%）", value: mbps(sustained.steadyMBps))
                        SpeedTestStatRow(label: "最低", value: mbps(sustained.lowestMBps))
                    }

                    Text(dropDescription(sustained))
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)

                    if sustained.samples.count > 1 {
                        Chart(Array(sustained.samples.enumerated()), id: \.offset) { item in
                            LineMark(
                                x: .value("秒", item.offset),
                                y: .value("MB/s", item.element)
                            )
                            .foregroundStyle(Color.orange)
                            .lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round))
                            .interpolationMethod(.monotone)
                        }
                        .chartXAxis(.hidden)
                        .chartYAxis {
                            AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { _ in
                                AxisGridLine().foregroundStyle(Color.secondary.opacity(0.12))
                                AxisValueLabel()
                                    .font(.system(size: 8))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .frame(height: 64)
                    }
                } else if service.job != .sustained {
                    Text(plan == .sustained
                        ? "点开始后写入 \(service.sustainedSizeGB) GB，结束时给出峰值、稳定值与掉速位置。"
                        : "把测试档位切换到「持续写入」，再点开始即可观察热降速。")
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    private var progressBar: some View {
        VStack(alignment: .leading, spacing: 4) {
            ProgressView(value: service.progress)
            HStack {
                Text(service.phaseText)
                Spacer()
                Text(service.progressDetail)
                    .monospacedDigit()
            }
            .font(.system(size: 9))
            .foregroundStyle(.secondary)
        }
    }

    // MARK: - Notes

    private var footnotes: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("读取使用 F_NOCACHE 绕过系统缓存，写入使用伪随机数据，避免压缩或去重放大成绩。")
            Text("测试文件写入 MacTools-Test-* 临时目录，结束时删除；上次异常退出会在下次开始时清理。")
            Text("4K 随机测试只对固态硬盘执行；内置启动盘写入用户目录，外置盘写入根目录。")
        }
        .font(.system(size: 9))
        .foregroundStyle(.tertiary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Pieces

    private func chip(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .medium))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(
                Capsule().fill(Color.primary.opacity(0.07))
            )
    }

    private var volumeSelection: Binding<String> {
        Binding(
            get: { service.selectedVolumeID ?? "" },
            set: { service.selectVolume($0) }
        )
    }

    private var sizeSelection: Binding<Int> {
        Binding(
            get: { service.sustainedSizeGB },
            set: { service.sustainedSizeGB = $0 }
        )
    }

    private func dropDescription(_ result: DiskSustainedResult) -> String {
        if let fraction = result.dropFraction {
            return "掉速位置：约 \(Int((fraction * 100).rounded()))% 处，写入 \(bytes(result.totalBytesWritten)) 后。"
        }
        return "未出现明显掉速，全程保持在稳定值的 60% 以上。"
    }

    private func mbps(_ value: Double) -> String {
        guard value > 0 else { return "—" }
        return String(format: "%.0f MB/s", value)
    }

    private func iops(_ value: Double) -> String {
        guard value > 0 else { return "—" }
        if value >= 10_000 {
            return String(format: "%.1fk IOPS", value / 1000)
        }
        return String(format: "%.0f IOPS", value)
    }

    private func duration(_ seconds: Double) -> String {
        guard seconds > 0 else { return "—" }
        if seconds < 60 { return String(format: "%.0f 秒", seconds) }
        let minutes = Int(seconds / 60)
        let remainder = Int(seconds.rounded()) % 60
        return "\(minutes) 分 \(remainder) 秒"
    }

    private func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    private func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter.string(from: date)
    }
}
