import AppKit
import MacToolsKit
import SwiftUI

struct GeneralSettingsView: View {
    let model: AppModel

    @AppStorage(PreferenceKey.launchAtLogin) private var launchAtLogin = false
    @State private var loginItemError: String?

    var body: some View {
        @Bindable var model = model

        return Form {
            Section("设置") {
                Toggle("登录时自动启动", isOn: Binding(
                    get: { launchAtLogin },
                    set: { applyLoginItem($0) }
                ))
                if let loginItemError {
                    Text(loginItemError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                Toggle("在菜单栏中显示 MacTools", isOn: $model.showInMenuBar)
                if !model.showInMenuBar {
                    Text("菜单栏图标已隐藏。重新打开 MacTools 即可再次看到这个设置窗口。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Toggle("菜单栏显示网络速率", isOn: $model.menuBarTrafficEnabled)
                    .disabled(!model.showInMenuBar)
            }

            permissionSection

            Section {
                HStack(spacing: 12) {
                    Text(versionText)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("退出 MacTools") {
                        NSApp.terminate(nil)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollIndicators(.never)
        .hidesScrollIndicator()
        .onAppear {
            // Registers the app with the Bluetooth list before the row reports on it, so the
            // whole pane status is read at the same moment.
            model.prepareBluetooth()
        }
    }

    /// The three grants MacTools asks for, in the order they gate work: the event layer, the
    /// device layer, then the optional Bluetooth grant.
    private var permissionSection: some View {
        Section {
            GeneralPermissionRow(
                title: "辅助功能",
                granted: model.access.isReadyForEventLayer,
                reveal: { model.openPrivacySettings(.accessibility) }
            )

            GeneralPermissionRow(
                title: "输入监控",
                granted: model.access.isReadyForDeviceLayer,
                reveal: { model.openPrivacySettings(.inputMonitoring) }
            )

            GeneralPermissionRow(
                title: "蓝牙",
                granted: model.access.isBluetoothGranted,
                reveal: { model.openPrivacySettings(.bluetooth) }
            )
        } header: {
            Text("权限")
        }
    }

    /// Writes the launch agent first and only then records the preference, so a failed write
    /// leaves the switch off instead of claiming a login item that was never created.
    private func applyLoginItem(_ enabled: Bool) {
        do {
            try LoginItemController.setEnabled(enabled)
            loginItemError = nil
            launchAtLogin = enabled
        } catch {
            loginItemError = error.localizedDescription
        }
    }

    /// "版本 1.1.5", read from the bundle so it always matches the shipped app.
    private var versionText: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "1.1.5"
        return "版本 \(short)"
    }
}

/// A settings line: what the row controls, and the control itself on the trailing edge.
///
/// This is the one row shape used by every pane — permissions, resources, display preferences
/// and the mouse settings entry — so the tabs share a single list language instead of each
/// drawing its own approximation of it.
struct SettingsRow<Trailing: View>: View {
    let title: String
    let detail: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        LabeledContent {
            trailing
        } label: {
            Text(title)
            Text(detail)
        }
    }
}

/// A permission line: whether it is granted, and — only while missing — the button that opens
/// the matching System Settings pane.
private struct GeneralPermissionRow: View {
    let title: String
    let granted: Bool
    let reveal: () -> Void

    var body: some View {
        LabeledContent {
            HStack(spacing: 10) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(granted ? Color.green : Color.orange)
                        .frame(width: 7, height: 7)
                    Text(granted ? "已授权" : "未授权")
                        .foregroundStyle(granted ? Color.green : Color.orange)
                }

                if !granted {
                    Button("打开设置", action: reveal)
                        .controlSize(.small)
                }
            }
        } label: {
            Text(title)
        }
    }
}
