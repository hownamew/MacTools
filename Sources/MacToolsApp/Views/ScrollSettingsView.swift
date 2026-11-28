import MacToolsKit
import SwiftUI

/// The scroll controls, emitted as plain Form rows so the mouse page can host them directly in
/// its "设置" section instead of pushing a second page.
struct ScrollSettingsView: View {
    let model: AppModel

    @AppStorage(PreferenceKey.scrollSmoothingLevel) private var smoothingLevelRaw = ScrollSmoothingLevel.normal.rawValue
    @AppStorage(PreferenceKey.scrollSpeed) private var speedRaw = ScrollSpeed.normal.rawValue
    @AppStorage(PreferenceKey.scrollInversion) private var inversionEnabled = false
    @AppStorage(PreferenceKey.scrollModifierHorizontal) private var horizontalRaw = ScrollModifierKey.shift.rawValue
    @AppStorage(PreferenceKey.scrollModifierZoom) private var zoomRaw = ScrollModifierKey.command.rawValue
    @AppStorage(PreferenceKey.scrollModifierFine) private var fineRaw = ScrollModifierKey.option.rawValue
    @AppStorage(PreferenceKey.scrollModifierQuick) private var quickRaw = ScrollModifierKey.control.rawValue

    /// The stored levels, narrowed back to their enums. An unrecognised value falls back to the
    /// default rather than quietly disabling the feature.
    private var smoothingLevel: ScrollSmoothingLevel {
        ScrollSmoothingLevel(rawValue: smoothingLevelRaw) ?? .normal
    }

    private var speed: ScrollSpeed {
        ScrollSpeed(rawValue: speedRaw) ?? .normal
    }

    private var modifierBindings: ScrollModifierBindings {
        ScrollModifierBindings(
            horizontal: ScrollModifierKey(rawValue: horizontalRaw) ?? .shift,
            zoom: ScrollModifierKey(rawValue: zoomRaw) ?? .command,
            fine: ScrollModifierKey(rawValue: fineRaw) ?? .option,
            quick: ScrollModifierKey(rawValue: quickRaw) ?? .control
        )
    }

    var body: some View {
        Group {
            settingRow("平滑滚动", caption: smoothingCaption) {
                Picker("平滑滚动", selection: $smoothingLevelRaw) {
                    ForEach(ScrollSmoothingLevel.panelOptions, id: \.value) { option in
                        Text(option.label).tag(option.value)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
            }

            settingRow("滚动速度", caption: speedCaption) {
                Picker("滚动速度", selection: $speedRaw) {
                    ForEach(ScrollSpeed.settingsOptions, id: \.value) { option in
                        Text(option.label).tag(option.value)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
                // Speed is applied by the replay path, which only exists while smoothing is
                // on. Leaving the control live would promise something the engine can't do
                // without editing the user's own events.
                .disabled(!smoothingLevel.isOn)
            }

            settingRow("滚轮反转") {
                Toggle("滚轮反转", isOn: $inversionEnabled)
                    .toggleStyle(.switch)
                    .labelsHidden()
            }

            modifierGrid

            ScrollEngineStatusRow(engine: model.scrollEngine)
        }
        .onAppear { model.refreshAccess() }
        .onChange(of: smoothingLevelRaw) { pushToEngine() }
        .onChange(of: speedRaw) { pushToEngine() }
        .onChange(of: inversionEnabled) { pushToEngine() }
        .onChange(of: horizontalRaw) { pushToEngine() }
        .onChange(of: zoomRaw) { pushToEngine() }
        .onChange(of: fineRaw) { pushToEngine() }
        .onChange(of: quickRaw) { pushToEngine() }
    }

    /// Explains only the level that is currently selected, instead of describing all three at
    /// once — the segmented control already lists the options.
    private var smoothingCaption: String {
        switch smoothingLevel {
        case .off:
            return "保持系统原样：不重采样、不加惯性，滚轮停在哪页面就停在哪。"
        case .normal:
            return "去掉滚轮的一格一顿，把离散刻度重采样成连续位移。"
        case .high:
            return "在「常规」之上增加滑行：滚轮停下后仍会惯性滑一段，并发送手势与惯性阶段。"
        }
    }

    /// The explanation under the speed picker, which is the only place the system's own scroll
    /// speed belongs: it is what the macOS level follows, and nothing else on this page does.
    private var speedCaption: String {
        guard smoothingLevel.isOn else { return "平滑滚动关闭时不生效。" }
        switch speed {
        case .system: return "跟随系统设置：系统设置 > 鼠标 > 滚动速度。"
        case .low, .normal, .high: return "固定行程，不随系统的滚动速度变化。"
        }
    }

    // MARK: - Rows

    /// One setting per block: a title with its control on the same line, then the optional
    /// sentence that explains it directly underneath.
    private func settingRow<Control: View>(
        _ title: String,
        caption: String? = nil,
        @ViewBuilder control: () -> Control
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text(title)
                Spacer(minLength: 8)
                control()
            }
            if let caption {
                Text(caption)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
    }

    /// The four modifier bindings in a fixed 2×2 grid, so the block is half as tall as four
    /// full-width rows while still giving each key a title and its picker.
    private var modifierGrid: some View {
        LazyVGrid(
            columns: [
                GridItem(.flexible(), alignment: .leading),
                GridItem(.flexible(), alignment: .leading),
            ],
            alignment: .leading,
            spacing: 6
        ) {
            modifierCell("水平滚动", selection: $horizontalRaw, options: keyOptions(for: .horizontal))
            modifierCell("放大或缩小", selection: $zoomRaw, options: keyOptions(for: .zoom))
            modifierCell("精准滚动", selection: $fineRaw, options: keyOptions(for: .fine))
            modifierCell("快速滚动", selection: $quickRaw, options: keyOptions(for: .quick))
        }
    }

    private func modifierCell(
        _ title: String,
        selection: Binding<Int>,
        options: [ScrollModifierKey]
    ) -> some View {
        HStack(spacing: 8) {
            Text(title)
            Spacer(minLength: 4)
            modifierPicker(title, selection: selection, options: options)
        }
        // Each binding sits on its own tinted tile, the same treatment the display page gives
        // the external-monitor switches, so the four of them read as four separate controls.
        .frame(height: 30)
        .padding(.horizontal, 8)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7))
    }

    private func modifierPicker(_ title: String, selection: Binding<Int>, options: [ScrollModifierKey]) -> some View {
        Picker(title, selection: selection) {
            ForEach(options, id: \.rawValue) { key in
                Text(key.displayName).tag(key.rawValue)
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .fixedSize()
    }

    // MARK: - Modifier keys

    private enum ModifierSlot {
        case horizontal, zoom, fine, quick
    }

    /// Every key can drive at most one function, so a key another row already owns is hidden
    /// here. `无` stays available everywhere, and the row's own current choice is always kept so
    /// a value loaded from disk can never render as an empty picker.
    private func keyOptions(for slot: ModifierSlot) -> [ScrollModifierKey] {
        let entries: [(slot: ModifierSlot, raw: Int)] = [
            (.horizontal, horizontalRaw),
            (.zoom, zoomRaw),
            (.fine, fineRaw),
            (.quick, quickRaw),
        ]

        let currentRaw = entries.first { $0.slot == slot }?.raw
        let current = currentRaw.flatMap(ScrollModifierKey.init(rawValue:)) ?? .none
        let taken = entries.filter { $0.slot != slot }.compactMap { ScrollModifierKey(rawValue: $0.raw) }

        return ScrollModifierKey.allCases.filter { key in
            key == current || key == .none || !taken.contains(key)
        }
    }

    private func pushToEngine() {
        model.updateScrollEngine(
            smoothingLevel: smoothingLevel,
            inversion: inversionEnabled,
            speed: speed,
            modifiers: modifierBindings
        )
    }
}

extension ScrollModifierKey {
    var displayName: String {
        switch self {
        case .none: return "无"
        case .control: return "⌃ Control"
        case .option: return "⌥ Option"
        case .shift: return "⇧ Shift"
        case .command: return "⌘ Command"
        }
    }
}

extension ScrollSmoothingLevel {
    /// The three labels, in the order the segmented controls show them.
    static let panelOptions: [(label: String, value: Int)] = [
        ("关", ScrollSmoothingLevel.off.rawValue),
        ("常规", ScrollSmoothingLevel.normal.rawValue),
        ("高", ScrollSmoothingLevel.high.rawValue),
    ]
}

extension ScrollSpeed {
    /// The four labels, in the order the segmented controls show them.
    static let settingsOptions: [(label: String, value: Int)] = [
        ("macOS", ScrollSpeed.system.rawValue),
        ("低", ScrollSpeed.low.rawValue),
        ("中", ScrollSpeed.normal.rawValue),
        ("高", ScrollSpeed.high.rawValue),
    ]
}
