import AppKit
import MacToolsKit
import SwiftUI

/// Content of the menu bar panel.
///
/// Deliberately minimal: device identity and connection status first, permission prompts only
/// when something is missing, then a single way into the settings window. Scroll controls live
/// in Settings, not here, so the panel stays a status readout rather than a second settings pane.
///
/// Everything below the header is built out of the kit's menu vocabulary — 24 pt rows on one
/// glyph column, section headers on the title column, full-bleed separators between sections —
/// so the panel reads as a menu rather than as a miniature settings pane.
struct MenuBarPanel: View {
    let model: AppModel
    /// The supported way to bring up the Settings scene; the old `showSettingsWindow:` responder
    /// selector no longer resolves on current macOS, which left the footer button inert.
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        panelContent
            .onAppear {
                model.refreshAccess()
                model.displayControl.refresh()
            }
    }

    /// The rows themselves. Everything outside this property is the surface they sit on.
    private var panelContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            if model.vpn.isRunning {
                vpnSection
                sectionDivider
            }
            if hasConnectedDevice {
                deviceSection
                sectionDivider
            }
            if model.needsEventLayerPermission || model.needsDeviceLayerPermission {
                permissionSection
                sectionDivider
            }
            footer
        }
        .frame(width: PanelMetrics.width)
    }

    /// The running kernel: which node it uses, in which mode, at what rate.
    private var vpnSection: some View {
        let runtime = model.vpn.runtime

        return VStack(alignment: .leading, spacing: 6) {
            SectionHeader("代理")

            if let group = runtime.groups.first {
                DeviceStatusRow(
                    symbol: "network",
                    title: group.now ?? "未选择节点",
                    detail: "\(group.name) · \(runtime.mode.title)",
                    status: "已连接",
                    statusColor: Color.green,
                    secondaryStatus: trafficSummary
                )
            } else {
                DeviceStatusRow(
                    symbol: "network",
                    title: "内核运行中",
                    detail: "订阅未提供可选节点",
                    status: nil,
                    statusColor: .secondary
                )
            }
        }
        .padding(.vertical, PanelMetrics.sectionPadding)
    }

    private var trafficSummary: String {
        let runtime = model.vpn.runtime
        return "↑\(AppModel.shortRate(runtime.uploadRate)) ↓\(AppModel.shortRate(runtime.downloadRate))"
    }

    /// Whether the "已连接" section has anything to list. An absent mouse is not a state worth a
    /// row: the panel should stay silent until something is actually attached.
    private var hasConnectedDevice: Bool {
        model.device.isConnected
            || model.displayControl.displays.contains { !$0.isBuiltin }
    }

    /// What is actually connected, so the panel answers "what is MacTools driving right now?"
    /// before anything else. The mouse reports battery and transport, each external display
    /// reports its control path.
    private var deviceSection: some View {
        let externals = model.displayControl.displays.filter { !$0.isBuiltin }

        return VStack(alignment: .leading, spacing: 6) {
            SectionHeader("已连接")

            if model.device.isConnected {
                DeviceStatusRow(
                    symbol: "computermouse",
                    title: model.device.productName ?? "鼠标",
                    detail: mouseTransport,
                    status: "已连接",
                    statusColor: Color.green,
                    secondaryStatus: mouseBattery
                )
            }

            ForEach(externals) { display in
                DeviceStatusRow(
                    symbol: "display",
                    title: display.name,
                    detail: display.connection ?? "外接",
                    status: display.method.shortLabel,
                    statusColor: display.method.isHardware ? Color.secondary : PanelColor.warning,
                    secondaryStatus: "亮度 \(Int((display.brightness * 100).rounded()))%"
                )
            }
        }
        .padding(.vertical, PanelMetrics.sectionPadding)
    }

    /// "Bluetooth Low Energy" is the HID transport name; the panel has no room for it and the
    /// short form is what the system's own Bluetooth UI shows.
    private var mouseTransport: String {
        guard let transport = model.device.transportName else { return "鼠标" }
        return transport.localizedCaseInsensitiveContains("Bluetooth") ? "Bluetooth" : transport
    }

    /// Charge sits on the trailing column under the connection state: at the panel's width the
    /// transport and battery do not fit on one line, and the state column has room to stack.
    private var mouseBattery: String? {
        guard let battery = model.device.batteryPercent else {
            return model.device.isCharging ? "充电中" : nil
        }
        return model.device.isCharging ? "\(battery)% · 充电" : "电量 \(battery)%"
    }

    /// Separator between sections. Inset from the panel edge so it stops short of the rounded
    /// corners and lines up with the row highlights, the way a menu separator does — a hairline
    /// running into the panel's corner reads as a bug rather than as a divider.
    private var sectionDivider: some View {
        Divider().padding(.horizontal, PanelMetrics.rowInset)
    }

    private var permissionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader("需要权限")
            if model.needsEventLayerPermission {
                PermissionRow(
                    title: "辅助功能",
                    detail: "平滑滚动与滚轮反转需要此权限",
                    action: { model.requestAccessibility() },
                    reveal: { model.openPrivacySettings(.accessibility) }
                )
            }
            if model.needsDeviceLayerPermission {
                PermissionRow(
                    title: "输入监控",
                    detail: "读取电量与设备设置需要此权限",
                    action: { model.requestInputMonitoring() },
                    reveal: { model.openPrivacySettings(.inputMonitoring) }
                )
            }
        }
        .padding(.vertical, PanelMetrics.sectionPadding)
    }

    /// Navigation only. The panel is a status readout, so the one action left is the way into
    /// Settings; quitting stays in the app menu, as it does for every menu bar utility.
    private var footer: some View {
        PanelRowButton(title: "打开 MacTools", systemImage: "macwindow") {
            NSApp.activate(ignoringOtherApps: true)
            openSettings()
            Self.centerSettingsWindow()
        }
        .padding(.vertical, PanelMetrics.sectionPadding)
    }

    /// SwiftUI places the Settings scene wherever it last was; the panel entry point should open
    /// it in the middle of the display the pointer is on.
    static func centerSettingsWindow() {
        for delay in [0.0, 0.12, 0.4] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                let pointer = NSEvent.mouseLocation
                guard let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) })
                    ?? NSScreen.main,
                    let window = NSApp.windows.first(where: { $0.isVisible && $0.frame.width >= 500 })
                else { return }

                let size = window.frame.size
                let visible = screen.visibleFrame
                window.setFrameOrigin(
                    NSPoint(
                        x: visible.midX - size.width / 2,
                        y: visible.midY - size.height / 2
                    )
                )
            }
        }
    }
}

/// A non-interactive status line: device on the leading edge, state on the trailing edge.
/// Same grid as `PanelRowButton` so connected hardware and the settings row share one column.
private struct DeviceStatusRow: View {
    let symbol: String
    let title: String
    let detail: String
    let status: String?
    let statusColor: Color
    var secondaryStatus: String?

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: symbol)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .frame(width: 21)

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 13))
                    .lineLimit(1)
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            VStack(alignment: .trailing, spacing: 1) {
                if let status {
                    Text(status)
                        .font(.system(size: 11))
                        .foregroundStyle(statusColor)
                }
                if let secondaryStatus {
                    Text(secondaryStatus)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, PanelMetrics.rowContentInset)
        .padding(.vertical, 4)
    }
}
