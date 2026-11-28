import SwiftUI

struct SettingsWindow: View {
    let model: AppModel

    @State private var selection: SettingsTab = .vpn
    /// Bumped whenever the mouse tab is chosen — including a click on the tab that is already
    /// selected. The mouse pane uses it to leave a device's detail page and go back to the list.
    @State private var mouseRootRequest = 0

    private enum SettingsTab: Hashable {
        case vpn, mouse, display, speedTest, general
    }

    var body: some View {
        TabView(selection: tabSelection) {
            VpnSettingsView(model: model)
                .tabItem { Label("VPN", systemImage: "network") }
                .tag(SettingsTab.vpn)

            DeviceSettingsView(model: model, rootRequest: mouseRootRequest)
                .tabItem { Label("鼠标", systemImage: "computermouse") }
                .tag(SettingsTab.mouse)

            DisplaySettingsView(model: model)
                .tabItem { Label("显示器", systemImage: "display") }
                .tag(SettingsTab.display)

            SpeedTestView()
                .tabItem { Label("测速", systemImage: "speedometer") }
                .tag(SettingsTab.speedTest)

            GeneralSettingsView(model: model)
                .tabItem { Label("通用", systemImage: "gearshape") }
                .tag(SettingsTab.general)
        }
        .frame(width: 540, height: 640)
    }

    /// Every click on the mouse tab bumps the request counter, so re-selecting the tab while a
    /// device's detail page is open still returns to the list.
    private var tabSelection: Binding<SettingsTab> {
        Binding(
            get: { selection },
            set: { tab in
                if tab == .mouse {
                    mouseRootRequest += 1
                }
                selection = tab
            }
        )
    }
}
