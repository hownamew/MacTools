import AppKit
import Charts
import SwiftUI

/// The VPN tab: configuration first, then the observation panels.
///
/// Everything here is a skeleton: the rows describe the final layout and show what each board will
/// report, but nothing starts a kernel or touches the network yet.
struct VpnSettingsView: View {
    let model: AppModel

    @State private var isAddingSubscription = false
    @State private var isAddingSite = false
    @State private var isAddingDirectSite = false
    @State private var deletingSubscription: VpnSubscription?
    /// Groups whose latency badge is still on screen; each one fades out five seconds after the
    /// last measurement lands.
    @State private var visibleDelayGroups: Set<String> = []
    @State private var delayHideTasks: [String: Task<Void, Never>] = [:]
    @State private var lastDelays: [String: Int] = [:]
    @AppStorage(PreferenceKey.vpnAutoUpdate) private var autoUpdate = true

    private var vpn: VpnService { model.vpn }
    private var runtime: VpnRuntime { vpn.runtime }

    var body: some View {
        Form {
            subscriptionsSection
            networkSection
            directSection
            statusInfoSection
        }
        .formStyle(.grouped)
        .scrollIndicators(.never)
        .hidesScrollIndicator()
        .task {
            guard vpn.kernelVersion != nil else { return }
            await vpn.checkKernelUpdate()
        }
        .onChange(of: runtime.delays) { _, delays in
            for group in runtime.groups where group.nodes.contains(where: { lastDelays[$0] != delays[$0] }) {
                flashDelayBadge(for: group.name)
            }
            lastDelays = delays
        }
        .sheet(isPresented: $isAddingSubscription) {
            AddSubscriptionSheet { url, name in
                try await vpn.subscriptions.add(urlString: url, name: name)
            }
        }
        .confirmationDialog(
            "删除订阅？",
            isPresented: Binding(
                get: { deletingSubscription != nil },
                set: { if !$0 { deletingSubscription = nil } }
            ),
            presenting: deletingSubscription
        ) { subscription in
            Button("删除", role: .destructive) {
                vpn.subscriptions.remove(id: subscription.id)
                deletingSubscription = nil
            }
            Button("取消", role: .cancel) {
                deletingSubscription = nil
            }
        } message: { subscription in
            Text("「\(subscription.name)」和它的本地配置副本都会被删除。")
        }
    }

    // MARK: - Subscriptions

    private var subscriptionsSection: some View {
        Section {
            if vpn.subscriptions.items.isEmpty {
                SettingsRow(title: "尚无订阅", detail: "支持 Clash / Mihomo 订阅链接") {
                    Text("未配置")
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(vpn.subscriptions.items) { subscription in
                    subscriptionRow(subscription)

                    if subscription.id == vpn.subscriptions.activeID {
                        activeNodes
                    }
                }
            }

            HStack(spacing: 8) {
                Text("订阅自动更新")

                Toggle("", isOn: $autoUpdate)
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .accessibilityLabel("订阅自动更新")

                Spacer(minLength: 8)

                Button("添加订阅") {
                    isAddingSubscription = true
                }
                .controlSize(.small)

                Button(vpn.subscriptions.isUpdating ? "更新中…" : "全部更新") {
                    Task { await vpn.subscriptions.updateAll() }
                }
                .controlSize(.small)
                .disabled(vpn.subscriptions.items.isEmpty || vpn.subscriptions.isUpdating)
            }
        } header: {
            Text("订阅")
        } footer: {
            if let message = vpn.subscriptions.message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(vpn.subscriptions.isFailure ? Color.red : Color.secondary)
            }
        }
    }

    /// One saved subscription: name, freshness, expiry and quota on the leading edge, the three
    /// actions that apply to it on the trailing edge.
    private func subscriptionRow(_ subscription: VpnSubscription) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(subscription.name)
                    .fontWeight(.medium)

                if subscription.id == vpn.subscriptions.activeID {
                    tag("使用中")
                }

                Spacer(minLength: 8)

                HStack(spacing: 6) {
                    Button("使用") {
                        vpn.subscriptions.activate(id: subscription.id)
                    }
                    .disabled(subscription.id == vpn.subscriptions.activeID)

                    Button("更新") {
                        Task { await vpn.subscriptions.update(id: subscription.id) }
                    }
                    .disabled(vpn.subscriptions.isUpdating)

                    Button {
                        deletingSubscription = subscription
                    } label: {
                        Image(systemName: "trash")
                    }
                    .help("删除订阅")
                    .accessibilityLabel("删除 \(subscription.name)")
                }
                .controlSize(.small)
            }

            // Four tinted chips keep the quota, expiry, reset and refresh readouts distinct while
            // staying on one line; the actions sit on the name row, so the full width is free.
            HStack(spacing: 5) {
                metaChip {
                    HStack(spacing: 4) {
                        Image(systemName: "chart.pie")

                        if let fraction = subscription.usedFraction {
                            ProgressView(value: fraction)
                                .progressViewStyle(.linear)
                                .tint(fraction >= 0.9 ? .orange : .accentColor)
                                .frame(width: 38)
                        }

                        if let used = subscription.used,
                           let total = subscription.total {
                            Text(quotaText(used: used, total: total, fraction: subscription.usedFraction))
                                .monospacedDigit()
                        } else {
                            Text("用量未知")
                        }
                    }
                }

                metaChip {
                    metaLabel(expiryText(subscription), systemImage: "calendar")
                        .foregroundStyle(subscription.expire.map { $0 < Date() } == true ? Color.red : Color.secondary)
                }

                if let resetAt = subscription.resetAt {
                    metaChip {
                        metaLabel(resetText(resetAt), systemImage: "clock")
                    }
                }

                metaChip {
                    metaLabel(updatedText(subscription), systemImage: "arrow.triangle.2.circlepath")
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 3)
    }

    /// One metadata chip: a tinted tile so the four readouts read as four separate items.
    private func metaChip<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .padding(.horizontal, 5)
            // A fixed height keeps all four chips the same size, including the one that holds
            // the progress bar, whose intrinsic height differs from a text-only row.
            .frame(height: 18)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 5))
    }

    /// Icon and text with a tighter gap than Label's stock spacing.
    private func metaLabel(_ text: String, systemImage: String) -> some View {
        HStack(spacing: 2) {
            Image(systemName: systemImage)
            Text(text)
        }
    }

    /// Used / total, with the percentage the provider's quota makes possible.
    private func quotaText(used: Int64, total: Int64, fraction: Double?) -> String {
        let base = "\(Self.byteText(used)) / \(Self.byteText(total))"
        guard let fraction else { return base }
        return base + " · \(Int((fraction * 100).rounded()))%"
    }

    private func updatedText(_ subscription: VpnSubscription) -> String {
        guard let updatedAt = subscription.updatedAt else { return "未更新" }
        // RelativeDateTimeFormatter says "0秒后" for a date a moment ago; "刚刚" reads better
        // and avoids implying the update is in the future.
        if Date().timeIntervalSince(updatedAt) < 60 { return "刚刚更新" }
        return Self.relativeFormatter.localizedString(for: updatedAt, relativeTo: Date()) + "更新"
    }

    private func expiryText(_ subscription: VpnSubscription) -> String {
        guard let expire = subscription.expire else { return "到期未知" }
        if expire < Date() { return "已过期" }
        let days = daysUntil(expire)
        guard days > 0 else { return "今天到期" }
        return "\(days) 天后到期"
    }

    private func resetText(_ resetAt: Date) -> String {
        let days = daysUntil(resetAt)
        if days > 0 { return "\(days) 天后重置" }
        return days == 0 ? "今天重置" : "即将重置"
    }

    /// Whole days from today to `date`, ignoring the time of day.
    private func daysUntil(_ date: Date) -> Int {
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: Date())
        let target = calendar.startOfDay(for: date)
        return calendar.dateComponents([.day], from: start, to: target).day ?? 0
    }

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.unitsStyle = .short
        return formatter
    }()

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .binary
        formatter.allowedUnits = [.useKB, .useMB, .useGB, .useTB]
        formatter.allowsNonnumericFormatting = false
        return formatter
    }()

    static func byteText(_ bytes: Int64) -> String {
        byteFormatter.string(fromByteCount: bytes)
    }

    /// Small caption tag, e.g. 「使用中」.
    private func tag(_ text: String) -> some View {
        Text(text)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Color.secondary.opacity(0.12), in: Capsule())
    }

    // MARK: - Nodes

    /// The node group that belongs to the subscription sitting above it. The kernel names the
    /// group after the active subscription, so activating another subscription swaps this group
    /// for that subscription's own nodes.
    @ViewBuilder
    private var activeNodes: some View {
        VStack(alignment: .leading, spacing: 6) {
            if runtime.groups.isEmpty {
                Text(vpn.isRunning ? "该订阅未提供可选节点" : "内核未运行，暂无节点")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(runtime.groups) { group in
                    groupRow(group)
                }
            }

            if let message = runtime.lastError {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(.vertical, 2)
    }

    /// One kernel group on a single line: the fixed-width node picker, then the latency badge —
    /// kept on one line and immediately left of the test button — then the button itself. The
    /// subscription name already sits above, so the group name is redundant here.
    private func groupRow(_ group: ProxyGroup) -> some View {
        HStack(spacing: 8) {
            Text("节点选择")

            NodePicker(group: group, runtime: runtime)

            Spacer(minLength: 8)

            // Reserved even while the badge is fading, so the row never reflows when a test
            // finishes.
            ZStack(alignment: .trailing) {
                if let now = group.now, visibleDelayGroups.contains(group.name) {
                    DelayBadge(delay: runtime.delays[now])
                        .transition(.opacity)
                }
            }
            .frame(width: 82, alignment: .trailing)

            Button(runtime.isTestingDelays ? "测试中…" : "延迟测试") {
                Task { await runtime.testDelays(in: group.name) }
            }
            .controlSize(.small)
            .disabled(runtime.isTestingDelays || group.nodes.isEmpty)
        }
    }

    /// Shows the badge once, then hides it five seconds later. Further measurements that land
    /// while it is on screen do not extend the timer.
    private func flashDelayBadge(for group: String) {
        guard !visibleDelayGroups.contains(group) else { return }

        withAnimation(.easeOut(duration: 0.15)) {
            _ = visibleDelayGroups.insert(group)
        }
        delayHideTasks[group] = Task {
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.25)) {
                _ = visibleDelayGroups.remove(group)
            }
        }
    }

    // MARK: - Mode

    /// System segmented tabs, matching the traffic window picker.
    private var modeTabs: some View {
        Picker(
            "",
            selection: Binding(
                get: { runtime.mode },
                set: { mode in Task { await runtime.setMode(mode) } }
            )
        ) {
            ForEach(ProxyMode.allCases) { mode in
                Text(mode.title).tag(mode)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .disabled(!vpn.isRunning)
    }

    // MARK: - Network

    private var networkSection: some View {
        Section {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("接管方式")
                    Text(captureDetail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)

                captureTabs
            }
            .padding(.vertical, 2)

            HStack(alignment: .center, spacing: 12) {
                Text("代理模式")

                Spacer(minLength: 8)

                modeTabs
            }
            .padding(.vertical, 2)
            .disabled(captureMode != .systemProxy)
            .opacity(captureMode == .systemProxy ? 1 : 0.45)

            trafficRows
            siteTestRows
        } header: {
            Text("网络设置")
        } footer: {
            if let message = vpn.systemProxy.lastError {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .sheet(isPresented: $isAddingSite) {
            AddSiteSheet { name, url in
                vpn.probe.addTarget(name: name, urlString: url)
            }
        }
    }

    // MARK: - Direct rules

    /// Hosts that must never leave through the proxy.
    ///
    /// Government and some domestic service sites are only reachable from a local network, so a
    /// remote exit node turns them into timeouts. Entries are matched by domain suffix (or as a
    /// single IP) and placed before the subscription's catch-all rule.
    private var directSection: some View {
        Section {
            if vpn.directRules.hosts.isEmpty {
                Text("暂无直连站点")
                    .foregroundStyle(.secondary)
            }

            ForEach(vpn.directRules.hosts, id: \.self) { host in
                HStack(spacing: 10) {
                    Text(host)
                    Spacer(minLength: 8)
                    Button {
                        vpn.directRules.remove(host)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .help("移除直连站点")
                }
            }

            Button {
                isAddingDirectSite = true
            } label: {
                Label("添加直连站点", systemImage: "plus")
            }
            .controlSize(.small)
        } header: {
            Text("直连")
        } footer: {
            Text("这些站点始终由本机直连，不经过代理节点；支持域名、网址或 IP。修改后立即生效。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .sheet(isPresented: $isAddingDirectSite) {
            AddDirectSiteSheet { input in
                vpn.directRules.add(input)
            }
        }
    }

    private enum CaptureMode: String, CaseIterable, Identifiable {
        case off
        case systemProxy
        case tun

        var id: String { rawValue }

        var title: String {
            switch self {
            case .off: "关闭"
            case .systemProxy: "系统代理"
            case .tun: "虚拟网卡"
            }
        }
    }

    /// Only two states are reachable today: the system proxy is either set or not. TUN needs a
    /// privileged helper this build does not ship, so it stays visible but locked.
    private var captureMode: CaptureMode {
        vpn.systemProxy.isEnabled ? .systemProxy : .off
    }

    /// Segmented tabs where 虚拟网卡 stays visible but cannot be chosen: the privileged helper it
    /// needs is not part of this build.
    private var captureTabs: some View {
        HStack(spacing: 0) {
            ForEach(CaptureMode.allCases) { mode in
                Button {
                    selectCapture(mode)
                } label: {
                    Text(mode.title)
                        .font(.callout)
                        .lineLimit(1)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                        .background {
                            RoundedRectangle(cornerRadius: 5)
                                .fill(captureMode == mode ? Color.primary.opacity(0.12) : Color.clear)
                        }
                }
                .buttonStyle(.plain)
                .disabled(mode == .tun)
                .opacity(mode == .tun ? 0.4 : 1)
            }
        }
        .padding(2)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
        .disabled(!vpn.isRunning || vpn.systemProxy.isBusy)
    }

    private func selectCapture(_ mode: CaptureMode) {
        switch mode {
        case .off:
            Task { await vpn.systemProxy.disable() }
        case .systemProxy:
            let port = vpn.mixedPort ?? 7890
            Task { await vpn.systemProxy.enable(port: port) }
        case .tun:
            break
        }
    }

    private var captureDetail: String {
        if vpn.systemProxy.isBusy { return "正在写入系统代理…" }
        switch captureMode {
        case .systemProxy:
            let service = vpn.systemProxy.serviceName ?? "当前网络"
            return "已写入「\(service)」127.0.0.1:\(vpn.mixedPort ?? 7890)"
        case .off:
            return "系统流量保持直连，不经过代理。"
        case .tun:
            return ""
        }
    }

    // MARK: - Traffic

    /// The traffic block inside 「网络设置」, titled by the 实时速率 row itself.
    ///
    /// The block lives in its own view so the per-second rate updates invalidate only this chart
    /// and the four readouts, not the whole VPN form.
    private var trafficRows: some View {
        VpnTrafficSection(runtime: runtime, probe: vpn.probe, isRunning: vpn.isRunning)
    }

    // MARK: - Site tests

    /// The site-test block inside 「网络设置」.
    private var siteTestRows: some View {
        Group {
            HStack(spacing: 8) {
                Text("网络测试")
                    .font(.callout)

                Spacer(minLength: 8)

                Button {
                    isAddingSite = true
                } label: {
                    Image(systemName: "plus")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .help("添加测试网站")

                Button(vpn.probe.isTestingAll ? "测试中…" : "全部测试") {
                    Task { await vpn.probe.testAll(targets: vpn.probe.targets) }
                }
                .controlSize(.small)
                .disabled(vpn.probe.isTestingAll)
            }
            .padding(.top, 6)

            VStack(spacing: 8) {
                ForEach(Array(siteRows.enumerated()), id: \.offset) { _, row in
                    HStack(spacing: 8) {
                        ForEach(row) { target in
                            siteCard(target)
                        }
                        if row.count == 1 {
                            Color.clear
                                .frame(maxWidth: .infinity)
                        }
                    }
                }
            }
            .padding(.vertical, 2)
        }
    }

    /// The sites in two columns.
    private var siteRows: [[SiteProbeTarget]] {
        let targets = vpn.probe.targets
        return stride(from: 0, to: targets.count, by: 2).map { start in
            Array(targets[start..<min(start + 2, targets.count)])
        }
    }

    private func siteCard(_ target: SiteProbeTarget) -> some View {
        let result = vpn.probe.result(for: target)
        let isCustom = vpn.probe.customTargets.contains { $0.id == target.id }

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(target.name)
                    .font(.callout)
                    .fontWeight(.medium)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if isCustom {
                    Button {
                        vpn.probe.removeTarget(id: target.id)
                    } label: {
                        Image(systemName: "trash")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .help("删除 \(target.name)")
                }

                Button {
                    Task { await vpn.probe.test(target) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .help("测试 \(target.name)")
            }

            HStack(spacing: 4) {
                outcomeBadge("直连", result.direct)
                outcomeBadge("代理", result.proxy)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
    }

    private func outcomeBadge(_ label: String, _ outcome: ProbeOutcome) -> some View {
        let content = badgeContent(outcome)

        return HStack(spacing: 3) {
            Text(label)
                .foregroundStyle(.secondary)
            Text(content.text)
                .monospacedDigit()
                .foregroundStyle(content.color)
        }
        .font(.caption2)
        .lineLimit(1)
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08), in: Capsule())
    }

    private func badgeContent(_ outcome: ProbeOutcome) -> (text: String, color: Color) {
        switch outcome {
        case .idle: ("—", .secondary)
        case .running: ("…", .secondary)
        case let .success(milliseconds):
            ("\(milliseconds)ms", milliseconds < 300 ? .green : .orange)
        case let .failure(reason): (reason, .red)
        }
    }

    // MARK: - Status

    private var statusInfoSection: some View {
        Section {
            SettingsRow(title: "内核信息", detail: kernelDetail) {
                HStack(spacing: 8) {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(statusColor)
                            .frame(width: 7, height: 7)
                        Text(statusText)
                            .foregroundStyle(statusColor)
                    }

                    if vpn.isUpdatingKernel || vpn.isCheckingKernelUpdate {
                        ProgressView()
                            .controlSize(.small)
                    } else if vpn.hasKernelUpdate {
                        Text(vpn.latestKernelVersion ?? "可更新")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Color.orange.opacity(0.12), in: Capsule())

                        Button("更新") {
                            Task { await vpn.updateKernel() }
                        }
                        .controlSize(.small)
                    }

                    Button(vpn.isRunning || vpn.phase == .starting ? "停止" : "启动") {
                        vpn.toggle()
                    }
                    .controlSize(.small)
                }
            }

            SettingsRow(title: "端口", detail: "混合端口与本地控制端口") {
                Text(portText)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("IP 信息")

                    Spacer(minLength: 8)

                    if vpn.probe.isFetchingExit {
                        ProgressView()
                            .controlSize(.small)
                    }

                    Button("刷新") {
                        Task { await vpn.probe.fetchExitInfo() }
                    }
                    .controlSize(.small)
                    .disabled(!vpn.isRunning || vpn.probe.isFetchingExit)
                }

                if let info = vpn.probe.exitInfo {
                    ipCard(info)
                }
            }
            .padding(.vertical, 2)
        } header: {
            Text("状态信息")
        } footer: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Group {
                    if let message = vpn.probe.exitError {
                        Text(message)
                            .foregroundStyle(.red)
                    } else if let error = vpn.kernelUpdateError {
                        Text(error)
                            .foregroundStyle(.red)
                    } else {
                        Text("\(logHint)；IP 信息每 5 分钟自动刷新")
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 4)

                Button("打开日志") { vpn.revealLog() }
                    .controlSize(.small)
            }
        }
    }

    /// The exit address as a small info card: the IP stands alone on top, the rest sits in
    /// two even columns so the labels line up instead of running together in one sentence.
    private func ipCard(_ info: ExitInfo) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text("IP")
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
                Text(info.ip)
                    .font(.callout.weight(.medium))
                    .monospacedDigit()
                    .textSelection(.enabled)
            }

            HStack(alignment: .top, spacing: 8) {
                ipField("所属地", info.origin)
                ipField("位置", info.position)
            }

            HStack(alignment: .top, spacing: 8) {
                ipField("服务商", info.isp ?? "—")
                ipField("组织", info.organization ?? info.asnOrganization ?? "—")
            }

            HStack(alignment: .top, spacing: 8) {
                ipField("时区", info.timezone ?? "—")
                ipField("自治域", info.asn.map { "AS\($0)" } ?? info.asnOrganization ?? "—")
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
    }

    private func ipField(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)
            Text(value)
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var statusText: String {
        switch vpn.phase {
        case .notInstalled: "未安装"
        case .installing: "安装中…"
        case .stopped: "已停止"
        case .starting: "启动中…"
        case .running: "运行中"
        case .failed: "异常"
        }
    }

    private var statusColor: Color {
        switch vpn.phase {
        case .running: .green
        case .starting, .installing: .orange
        case .failed: .red
        case .stopped, .notInstalled: .secondary
        }
    }

    private var kernelDetail: String {
        let version = vpn.kernelVersion ?? "版本未知"
        if case let .failed(message) = vpn.phase {
            return "Mihomo 内核 · \(version) · \(message)"
        }
        return "Mihomo 内核 · \(version) · Apple Silicon"
    }

    private var portText: String {
        guard let mixed = vpn.mixedPort, let controller = vpn.controllerPort else { return "—" }
        return "\(mixed) / \(controller)"
    }

    private var logHint: String {
        "日志：Application Support/MacTools/vpn/kernel.log"
    }
}

/// The live traffic chart and its four readouts.
///
/// Keeping this in its own view stops the once-per-second rate updates from re-evaluating the
/// whole VPN form. While the hosting window is off screen the chart is not built at all, so the
/// updates pause until the window is visible again.
private struct VpnTrafficSection: View {
    let runtime: VpnRuntime
    let probe: VpnNetworkProbe
    let isRunning: Bool

    @State private var trafficWindow: TrafficWindow = .oneMinute
    @State private var isWindowVisible = true

    var body: some View {
        Group {
            header
                .background(
                    WindowVisibilityReader(isVisible: $isWindowVisible)
                        .frame(width: 0, height: 0)
                )

            if isWindowVisible {
                trafficChart
                trafficStats
            }
        }
        .onAppear {
            runtime.setTrafficConsumer(.settingsWindow, active: isWindowVisible)
            probe.setExitRefreshActive(isWindowVisible)
        }
        .onDisappear {
            runtime.setTrafficConsumer(.settingsWindow, active: false)
            probe.setExitRefreshActive(false)
        }
        .onChange(of: isWindowVisible) { _, visible in
            runtime.setTrafficConsumer(.settingsWindow, active: visible)
            probe.setExitRefreshActive(visible)
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text("实时速率")
                .font(.callout)

            legendDot(.orange, "上传")
            legendDot(.blue, "下载")

            Spacer(minLength: 6)

            Picker("", selection: $trafficWindow) {
                ForEach(TrafficWindow.allCases) { window in
                    Text(window.title).tag(window)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 208)
            .controlSize(.small)
        }
        .padding(.top, 6)
    }

    private func legendDot(_ color: Color, _ title: String) -> some View {
        HStack(spacing: 3) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
            Text(title)
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
    }

    private var trafficChart: some View {
        TrafficChartView(runtime: runtime, window: trafficWindow, isRunning: isRunning)
    }

    private var trafficStats: some View {
        TrafficStatsView(runtime: runtime)
    }
}

/// Draws the rate chart itself; the parent only rebuilds it when a sample arrives.
private struct TrafficChartView: View {
    let runtime: VpnRuntime
    let window: TrafficWindow
    let isRunning: Bool

    var body: some View {
        // Reading the series through this call refreshes the view once per second, not per frame.
        let series = runtime.trafficSeries(for: window)
        let points = series.points
        let hasTraffic = points.contains { $0.up > 0 || $0.down > 0 }
        let last = points.last?.time ?? Date()
        let start = last.addingTimeInterval(-window.duration)

        return ZStack {
            chart(points: points, start: start, last: last, upper: series.upper)
                .opacity(hasTraffic ? 1 : 0.25)

            if points.isEmpty {
                Text(isRunning ? "正在采样…" : "内核未运行")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if !hasTraffic {
                Text("暂无流量")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(height: 118)
        .padding(.vertical, 2)
    }

    private func chart(
        points: [TrafficSample],
        start: Date,
        last: Date,
        upper: Double
    ) -> some View {
        Chart {
            // Every mark carries a series identity. Marks that share one series make Swift Charts
            // reuse the first style for all of them, which silently turned the download curve
            // orange.
            ForEach(points) { point in
                LineMark(
                    x: .value("时间", point.time),
                    y: .value("下载", point.down)
                )
                .interpolationMethod(.monotone)
                .foregroundStyle(by: .value("方向", "下载"))
            }

            ForEach(points) { point in
                LineMark(
                    x: .value("时间", point.time),
                    y: .value("上传", point.up)
                )
                .interpolationMethod(.monotone)
                .foregroundStyle(by: .value("方向", "上传"))
            }
        }
        .chartForegroundStyleScale([
            "下载": Color.blue,
            "上传": Color.orange
        ])
        // Both domains are pinned rather than derived from the data extent. The right edge tracks
        // the newest sample, so the plot slides one second per sample instead of snapping when a
        // bucket rolls over; an automatic domain would also re-scale on every arrival.
        .chartXScale(domain: start...last)
        .chartYScale(domain: 0...upper)
        .chartXAxis(.hidden)
        .chartYAxis {
            AxisMarks(position: .leading, values: [0, upper / 2, upper]) { value in
                AxisGridLine()
                    .foregroundStyle(Color.secondary.opacity(0.18))
                AxisValueLabel {
                    if let bytes = value.as(Double.self) {
                        Text(Self.axisRate(bytes))
                            .font(.system(size: 9))
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        }
        .chartLegend(.hidden)
        // Swift Charts interpolates mark changes by default. Across two different windows that
        // interpolation runs between unrelated shapes and reads as the curve sliding backwards.
        .transaction { $0.animation = nil }
    }

    /// Quantised axis steps keep the domain fixed between refreshes. Letting it track the peak
    /// rescaled the whole plot (and re-laid out its ticks) every time the traffic wobbled.
    private static func axisRate(_ bytes: Double) -> String {
        if bytes < 1024 { return String(format: "%.0fB/s", bytes) }
        let kilobytes = bytes / 1024
        if kilobytes < 1024 { return String(format: "%.0fK/s", kilobytes) }
        let megabytes = kilobytes / 1024
        if megabytes < 10 { return String(format: "%.1fM/s", megabytes) }
        return String(format: "%.0fM/s", megabytes)
    }
}

/// The four rate and volume readouts.
///
/// They update once per second, so they live in their own view to keep that cadence from
/// invalidating the header and the chart above them.
private struct TrafficStatsView: View {
    let runtime: VpnRuntime

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                statItem("上传速度", formatRate(runtime.uploadRate), color: .orange)
                statItem("下载速度", formatRate(runtime.downloadRate), color: .blue)
            }
            HStack(spacing: 8) {
                statItem("上传量", VpnSettingsView.byteText(runtime.totalUpload), color: .primary)
                statItem("下载量", VpnSettingsView.byteText(runtime.totalDownload), color: .primary)
            }
        }
        .padding(.top, 2)
    }

    private func statItem(_ title: String, _ value: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.callout)
                .fontWeight(.medium)
                .monospacedDigit()
                .foregroundStyle(color)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 7))
    }

    private func formatRate(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(max(bytes, 0)) B/s" }
        let kilobytes = Double(bytes) / 1024
        if kilobytes < 1024 { return String(format: "%.1f KB/s", kilobytes) }
        return String(format: "%.2f MB/s", kilobytes / 1024)
    }
}

/// Reports the hosting window's occlusion state, so expensive content can stop updating while
/// the window sits on another Space, is minimised or is fully covered.
private struct WindowVisibilityReader: NSViewRepresentable {
    @Binding var isVisible: Bool

    func makeNSView(context: Context) -> VisibilityView {
        let view = VisibilityView()
        view.onChange = report
        return view
    }

    func updateNSView(_ nsView: VisibilityView, context: Context) {
        nsView.onChange = report
        nsView.refresh()
    }

    private func report(_ visible: Bool) {
        if isVisible != visible {
            isVisible = visible
        }
    }

    final class VisibilityView: NSView {
        var onChange: ((Bool) -> Void)?
        private var observer: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopObserving()
            guard let window else {
                onChange?(false)
                return
            }
            observer = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                self?.refresh()
            }
            refresh()
        }

        deinit {
            stopObserving()
        }

        func refresh() {
            onChange?(window?.occlusionState.contains(.visible) ?? false)
        }

        private func stopObserving() {
            if let observer {
                NotificationCenter.default.removeObserver(observer)
            }
            observer = nil
        }
    }
}

/// Latency pill: green under 200 ms, orange under 500, red above or timed out.
private struct DelayBadge: View {
    let delay: Int?

    var body: some View {
        let color = Self.color(for: delay)

        HStack(spacing: 3) {
            Image(systemName: "timer")
                .font(.system(size: 8, weight: .semibold))
            Text(Self.text(for: delay))
                .font(.caption.weight(.semibold))
                .monospacedDigit()
        }
        .foregroundStyle(color)
        .padding(.horizontal, 8)
        .padding(.vertical, 2.5)
        .background(color.opacity(0.16), in: Capsule())
    }

    static func color(for delay: Int?) -> Color {
        switch delay {
        case let value? where value > 0: value < 200 ? .green : (value < 500 ? .orange : .red)
        case _?: .red
        case nil: .secondary
        }
    }

    static func text(for delay: Int?) -> String {
        switch delay {
        case let value? where value > 0: "\(value) ms"
        case _?: "超时"
        case nil: "未测试"
        }
    }
}

/// The node selector. A `Menu` can only flatten its items into plain left-aligned titles, so the
/// list is a popover instead: a fixed width, the node on the left and the chevron pinned to the
/// right.
private struct NodePicker: View {
    let group: ProxyGroup
    let runtime: VpnRuntime

    @State private var isPresented = false

    var body: some View {
        Button {
            isPresented = true
        } label: {
            HStack(spacing: 5) {
                Text(group.now ?? "选择节点")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(group.now == nil ? Color.secondary : Color.accentColor)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 4)

                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .frame(width: 240, height: 24, alignment: .leading)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
            .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .disabled(!group.isSelectable)
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            nodeList
        }
    }

    private var nodeList: some View {
        ScrollView {
            VStack(spacing: 1) {
                automaticRow

                Divider()
                    .padding(.vertical, 3)

                ForEach(group.nodes, id: \.self) { node in
                    nodeRow(node)
                }
            }
            .padding(6)
        }
        .frame(width: 300)
        .frame(height: min(CGFloat(group.nodes.count + 2) * 28 + 12, 340))
    }

    /// Pins the group to whichever node answers the latency test fastest.
    private var automaticRow: some View {
        Button {
            isPresented = false
            Task { await runtime.selectAutomatic(in: group) }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "wand.and.stars")
                    .font(.system(size: 10))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 10)

                Text(VpnRuntime.automaticNode)
                    .font(.callout)
                    .foregroundStyle(Color.accentColor)

                Spacer(minLength: 12)

                if runtime.isTestingDelays {
                    ProgressView()
                        .controlSize(.mini)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(runtime.isTestingDelays)
    }

    private func nodeRow(_ node: String) -> some View {
        let selected = node == group.now

        return Button {
            isPresented = false
            Task { await runtime.select(node: node, in: group.name) }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "checkmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Color.accentColor)
                    .opacity(selected ? 1 : 0)

                Text(node)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 12)

                if let delay = runtime.delays[node] {
                    DelayBadge(delay: delay)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? Color.accentColor.opacity(0.1) : Color.clear, in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// The add-subscription sheet: one link, an optional name, and the download that decides whether
/// it is a usable Clash profile.
private struct AddSiteSheet: View {
    /// Returns an error message when the site cannot be added.
    let onAdd: (String, String) -> String?

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var url = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("添加测试网站")
                .font(.headline)

            VStack(alignment: .leading, spacing: 6) {
                Text("名称")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("例如 X", text: $name)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("网址")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("https://example.com", text: $url)
                    .textFieldStyle(.roundedBorder)
            }

            if let error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("取消") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button("添加") {
                    if let message = onAdd(name, url) {
                        error = message
                        return
                    }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(
                    name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )
            }
        }
        .padding(20)
        .frame(width: 360)
    }
}

/// The add-direct-site sheet: a domain, URL or IP, normalised to the suffix the rule matches.
private struct AddDirectSiteSheet: View {
    /// Returns an error message when the value cannot be added.
    let onAdd: (String) -> String?

    @Environment(\.dismiss) private var dismiss
    @State private var input = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("添加直连站点")
                .font(.headline)

            VStack(alignment: .leading, spacing: 6) {
                Text("域名、网址或 IP")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("例如 gov.cn 或 https://www.gov.cn", text: $input)
                    .textFieldStyle(.roundedBorder)
            }

            if let error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("取消") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button("添加") {
                    if let message = onAdd(input) {
                        error = message
                        return
                    }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 360)
    }
}

private struct AddSubscriptionSheet: View {
    let onSubmit: (String, String) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var url = ""
    @State private var name = ""
    @State private var isSaving = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("添加订阅")
                .font(.headline)

            VStack(alignment: .leading, spacing: 6) {
                Text("订阅链接")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("https://example.com/subscribe", text: $url)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("名称（可选）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("默认使用链接的域名", text: $name)
                    .textFieldStyle(.roundedBorder)
            }

            if let error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("取消") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button(isSaving ? "添加中…" : "添加") {
                    submit()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(isSaving || url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    private func submit() {
        isSaving = true
        error = nil
        Task {
            do {
                try await onSubmit(url, name)
                dismiss()
            } catch {
                self.error = error.localizedDescription
                isSaving = false
            }
        }
    }
}
