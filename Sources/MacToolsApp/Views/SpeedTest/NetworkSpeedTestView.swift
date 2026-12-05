import SwiftUI

/// Broadband download/upload/latency pane. Layout follows the familiar three readouts on top,
/// a dial, a centered start button, then the two live curves; the visual language stays native.
struct NetworkSpeedTestView: View {
    @State var service: NetworkSpeedTestService

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                metrics
                SpeedGaugeView(value: service.gaugeMbps)
                    .frame(height: 168)
                SpeedTestRunControl(
                    title: runTitle,
                    isRunning: service.isRunning,
                    status: service.statusText,
                    detail: controlDetail,
                    action: {
                        if service.isRunning {
                            service.cancel()
                        } else {
                            service.start()
                        }
                    }
                )
                HStack(spacing: 10) {
                    SpeedLineChart(title: "下载", color: .blue, samples: service.samples) {
                        $0.downloadMbps
                    }
                    SpeedLineChart(title: "上传", color: .green, samples: service.samples) {
                        $0.uploadMbps
                    }
                }
                nodeCards
                Text(footnote)
                    .font(.system(size: 9))
                    .foregroundStyle(service.backendLabel.contains("Cloudflare") ? Color.orange : Color.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 20)
            .padding(.top, 6)
            .padding(.bottom, 10)
        }
        .scrollIndicators(.hidden)
        .task { service.loadLinkInfo() }
    }

    // MARK: - Result metrics

    /// The three readouts belong to the finished run only: the live curve and the dial already
    /// show progress, so the summary stays blank while a test is in flight.
    private var metrics: some View {
        HStack(spacing: 0) {
            metric(
                label: "时延",
                value: text(finalPing, format: "%.0f"),
                unit: "ms",
                detail: finalJitter.map { String(format: "抖动 %.0f ms", $0) } ?? "抖动 —"
            )
            divider
            metric(
                label: "下载",
                value: text(finalDownload, format: "%.0f"),
                unit: "Mbps",
                detail: "下行"
            )
            divider
            metric(
                label: "上传",
                value: text(finalUpload, format: "%.0f"),
                unit: "Mbps",
                detail: "上行"
            )
        }
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.045))
        )
    }

    private var finalPing: Double? { service.isRunning ? nil : service.pingMilliseconds }
    private var finalJitter: Double? { service.isRunning ? nil : service.jitterMilliseconds }
    private var finalDownload: Double? { service.isRunning ? nil : service.downloadMbps }
    private var finalUpload: Double? { service.isRunning ? nil : service.uploadMbps }

    private var divider: some View {
        Rectangle()
            .fill(Color.secondary.opacity(0.18))
            .frame(width: 1, height: 34)
    }

    private func metric(label: String, value: String, unit: String, detail: String) -> some View {
        VStack(spacing: 2) {
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value)
                    .font(.system(size: 22, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                Text(unit)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            Text(detail)
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity)
    }

    private var runTitle: String {
        if service.isRunning { return "取消测速" }
        return service.lastResult == nil ? "开始测速" : "重新测速"
    }

    private var controlDetail: String? {
        if service.isRunning {
            return "已用 \(Int(service.elapsed)) 秒"
        }
        if let last = service.lastResult {
            return "\(last.backend) · \(Self.timestamp(last.date))"
        }
        return nil
    }

    // MARK: - Node information

    private var nodeCards: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                SpeedTestInfoCard(
                    icon: "globe",
                    title: "公网 IP",
                    value: infoValue(service.linkInfo?.publicIP),
                    detail: "直连识别，已绕过系统代理"
                )
                SpeedTestInfoCard(
                    icon: "building.2",
                    title: "运营商",
                    value: infoValue(service.linkInfo?.organization),
                    detail: infoValue(service.linkInfo?.asn)
                )
                SpeedTestInfoCard(
                    icon: "mappin.and.ellipse",
                    title: "测速位置",
                    value: locationValue,
                    detail: service.backendLabel
                )
            }

            Text(interfaceText)
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// The headline is the exit IP's city and province — the region the carrier link belongs to.
    /// Apple's CDN edge can sit in another province, so its location is only a fallback.
    private var locationValue: String {
        if let location = service.linkInfo?.location, !location.isEmpty {
            return location
        }
        if let node = service.linkInfo?.nodeLocation, !node.isEmpty {
            return node
        }
        if service.isLoadingLinkInfo {
            return "识别中…"
        }
        return service.backendLabel.contains("Cloudflare") ? "Cloudflare 边缘节点" : "系统就近分配"
    }

    /// Cards read "识别中…" while the metadata request is in flight instead of showing a blank dash.
    private func infoValue(_ value: String?) -> String {
        if let value, !value.isEmpty { return value }
        return service.isLoadingLinkInfo ? "识别中…" : "未获取"
    }

    private var interfaceText: String {
        if let address = service.localAddress {
            return "本机接口：\(service.interfaceName) · \(address)"
        }
        return "本机接口：\(service.interfaceName)"
    }

    private var footnote: String {
        if service.backendLabel.contains("Cloudflare") {
            return "备用节点为跨境链路，可能低估国内宽带；建议用系统 networkQuality 复核。"
        }
        return "宽带测速全程直连：绕过系统代理，多连接并行连到就近的国内 CDN 边缘；若开启 TUN 全局模式，流量仍会被接管，需关闭后再测。"
    }

    private func text(_ value: Double?, format: String) -> String {
        guard let value else { return "—" }
        return String(format: format, value)
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter.string(from: date)
    }
}
