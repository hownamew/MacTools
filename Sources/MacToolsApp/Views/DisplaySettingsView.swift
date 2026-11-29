import MacToolsKit
import SwiftUI

/// The display tab: brightness behaviour for every attached monitor.
///
/// Built from the same grouped `Form` and `SettingsRow` lines as the General tab's permission and
/// resource sections, so the three panes read as one list instead of three designs.
struct DisplaySettingsView: View {
    let model: AppModel

    private var service: DisplayService { model.displayControl }

    var body: some View {
        Form {
            Section("设置") {
                SettingsRow(
                    title: "启用流畅亮度转换",
                    detail: "亮度变化用一小段过渡完成，避免调节时闪烁。"
                ) {
                    Toggle("", isOn: binding(\.smoothBrightness))
                        .toggleStyle(.switch)
                        .labelsHidden()
                }

                SettingsRow(
                    title: "同步苹果和内置显示器的亮度设置",
                    detail: "调整任一显示器时，内置与 Apple 显示器跟随同一亮度。"
                ) {
                    Toggle("", isOn: binding(\.syncBrightness))
                        .toggleStyle(.switch)
                        .labelsHidden()
                }
            }

            Section {
                if service.displays.isEmpty {
                    Text(service.isRefreshing ? "正在读取显示器…" : "未检测到显示器。")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(service.displays) { display in
                        displayRow(display)
                    }
                }
            } header: {
                Text("显示器")
            }
        }
        .formStyle(.grouped)
        .scrollIndicators(.never)
        .hidesScrollIndicator()
        .onAppear { service.refresh() }
    }

    /// One display per item: identity and type on the header line, the switches that apply to
    /// it below in an even two-column grid.
    private func displayRow(_ display: ManagedDisplay) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: display.isBuiltin ? "laptopcomputer" : "display")
                    .foregroundStyle(.secondary)
                Text(display.name)
                    .fontWeight(.medium)
                badge(typeLabel(for: display))
                badge(display.method.shortLabel)

                Spacer(minLength: 8)

                brightnessBadge(display.brightness)

                Button("重置设置") {
                    service.reset(display)
                }
                .controlSize(.small)
            }

            if !display.isBuiltin {
                // DDC, the gamma fallback, the volume OSD takeover and the auto-brightness mirror
                // only exist on external panels; the takeover additionally waits until the panel
                // is the selected audio output. Each switch sits on its own fixed-height tile so
                // the block reads as one even 2×2 grid.
                LazyVGrid(
                    columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: 2),
                    alignment: .leading,
                    spacing: 6
                ) {
                    tileControl(
                        "使用硬件 DDC 控制",
                        isOn: Binding(
                            get: { service.preferences(for: display.id).ddc },
                            set: { service.setUsesHardwareDDC($0, for: display.id) }
                        ),
                        enabled: display.method == .ddc
                    )

                    tileControl(
                        "避免设置伽马值",
                        isOn: Binding(
                            get: { service.preferences(for: display.id).gamma },
                            set: { service.setAvoidsGamma($0, for: display.id) }
                        )
                    )

                    tileControl(
                        "禁用 macOS 音量 OSD",
                        isOn: Binding(
                            get: { service.preferences(for: display.id).osd },
                            set: { service.setHidesSystemVolumeOSD($0, for: display.id) }
                        ),
                        enabled: display.supportsVolume
                    )
                    .help("仅在声音输出为此外接显示器时接管音量键")

                    // The Apple panel's ambient-light brightness is the reference, so the switch
                    // only makes sense on the panel that can follow it.
                    tileControl(
                        "同步 Mac 的自动亮度",
                        isOn: Binding(
                            get: { service.preferences(for: display.id).autoBrightness },
                            set: { service.setSyncsAutoBrightness($0, for: display.id) }
                        ),
                        enabled: service.displays.contains { $0.isBuiltin }
                    )
                }
            }
        }
        .padding(.vertical, 3)
    }

    /// "内置" for the internal panel; "外接" when it is the only external one, and "外接 1",
    /// "外接 2"… as soon as there is more than one to tell apart.
    private func typeLabel(for display: ManagedDisplay) -> String {
        guard !display.isBuiltin else { return "内置" }

        let externals = service.displays.filter { !$0.isBuiltin }
        guard externals.count > 1,
              let index = externals.firstIndex(where: { $0.id == display.id })
        else { return "外接" }

        return "外接 \(index + 1)"
    }

    /// One switch on a tinted tile, so neighbouring external-display settings stay separable.
    private func tileControl(_ title: String, isOn: Binding<Bool>, enabled: Bool = true) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.caption)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 4)

            Toggle("", isOn: isOn)
                .toggleStyle(.switch)
                .labelsHidden()
        }
        .frame(height: 30)
        .padding(.horizontal, 8)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7))
        .disabled(!enabled)
    }

    /// Small caption tag next to a display's name, e.g. 「内置」「DDC」.
    private func badge(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(
                Color.secondary.opacity(0.12),
                in: RoundedRectangle(cornerRadius: 4)
            )
    }

    /// The level the brightness keys are driving right now, so the row answers "how bright is this
    /// panel?" without looking at the HUD. `service.displays` is observable, so the number follows
    /// a key press as it happens.
    private func brightnessBadge(_ level: Float) -> some View {
        let percent = Int((min(max(level, 0), 1) * 100).rounded())
        return HStack(spacing: 3) {
            Image(systemName: "sun.max.fill")
                .font(.system(size: 9))
            Text("\(percent)%")
                .font(.caption)
                .monospacedDigit()
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 5)
        .padding(.vertical, 1)
        .background(
            Color.secondary.opacity(0.12),
            in: RoundedRectangle(cornerRadius: 4)
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("当前亮度 \(percent)%")
    }

    /// Writes straight through to the service; `DisplayService` owns these preferences rather
    /// than publishing them through a bindable store.
    private func binding(_ keyPath: ReferenceWritableKeyPath<DisplayService, Bool>) -> Binding<Bool> {
        Binding(
            get: { service[keyPath: keyPath] },
            set: { service[keyPath: keyPath] = $0 }
        )
    }
}
