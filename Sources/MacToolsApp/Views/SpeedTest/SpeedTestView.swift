import SwiftUI

/// The speed tab: two independent tools sharing one entry in the sidebar.
struct SpeedTestView: View {
    @AppStorage(PreferenceKey.speedTestSection) private var section = 0
    @State private var networkService = NetworkSpeedTestService()
    @State private var diskService = DiskSpeedTestService()

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $section) {
                Text("网络测速").tag(0)
                Text("磁盘测速").tag(1)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 220)
            .padding(.top, 12)
            .padding(.bottom, 8)

            if section == 0 {
                NetworkSpeedTestView(service: networkService)
            } else {
                DiskSpeedTestView(service: diskService)
            }
        }
    }
}
