import AppKit
import SwiftUI

/// The device tab: a list of known devices first, then one device's details after a click.
struct DeviceSettingsView: View {
    let model: AppModel
    /// Incremented by the window whenever the mouse tab is clicked, so the pane can return to the
    /// list even when the tab was already selected.
    let rootRequest: Int

    @State private var showsDetail = false
    @State private var dpiValue: Double = 1000
    @State private var autoDisengageValue: Double = 16
    @State private var wheelModeSelection: WheelMode = .ratchet

    var body: some View {
        Group {
            if showsDetail, model.device.isConnected {
                detailView
            } else {
                listView
            }
        }
        // Leaving the tab clears the drill-down: coming back should always start at the device
        // list instead of reopening whichever pane was last shown.
        .onDisappear {
            showsDetail = false
        }
        .onChange(of: rootRequest) { _, _ in
            showsDetail = false
        }
    }

    // MARK: - List

    private var listView: some View {
        @Bindable var images = model.deviceImages

        return Form {
            Section {
                if model.device.isConnected {
                    ConnectedDeviceRow(model: model) {
                        showsDetail = true
                    }
                } else {
                    DisconnectedDeviceRow(model: model)
                }

                AddDeviceRow(action: addDevice)
            } header: {
                Text("设备")
            }

            Section {
                ScrollSettingsView(model: model)

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text("资源管理")

                        Spacer(minLength: 8)

                        Picker("下载设备图片", selection: $images.autoDownload) {
                            Text("不下载").tag(false)
                            Text("自动下载设备图片").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .controlSize(.small)
                        .fixedSize()
                        .onChange(of: model.deviceImages.autoDownload) { _, enabled in
                            guard enabled, let name = model.device.productName else { return }
                            Task { await model.deviceImages.refresh(productName: name) }
                        }
                    }

                    HStack(spacing: 8) {
                        Text("设备图片来自 OpenLogi 资源库")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        Spacer(minLength: 8)

                        HStack(spacing: 10) {
                            Text(model.deviceImages.cacheSizeText)
                                .font(.caption)
                                .foregroundStyle(.secondary)

                            Button("刷新图片") {
                                Task {
                                    await model.deviceImages.refresh(productName: model.device.productName)
                                }
                            }
                            .controlSize(.small)
                            .disabled(model.deviceImages.isDownloading)

                            Button("打开缓存") {
                                model.deviceImages.revealDirectory()
                            }
                            .controlSize(.small)
                        }
                    }
                }
                .padding(.vertical, 2)

                if let message = model.deviceImages.message {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(model.deviceImages.isFailure ? Color.red : Color.secondary)
                }
            } header: {
                Text("设置")
            }
        }
        .formStyle(.grouped)
        .scrollIndicators(.never)
        .hidesScrollIndicator()
    }

    /// Pairing itself is the system's job; the button opens the Bluetooth pane and re-probes so a
    /// device paired while the app was open shows up without a relaunch.
    private func addDevice() {
        model.refreshDevice()
        if let url = URL(string: "x-apple.systempreferences:com.apple.Bluetooth") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Detail

    /// One page for the connected mouse: buttons, sensor and wheel are three sections of a single
    /// form, so there is no tab switch and no separate back button.
    private var detailView: some View {
        Form {
            Section {
                buttonsPanel
                    .frame(maxWidth: .infinity)
            } header: {
                Text("按键")
            }

            Section {
                HStack(spacing: 12) {
                    Text("DPI")

                    Slider(value: $dpiValue, in: dpiRange) { editing in
                        if !editing { applyDPI() }
                    }

                    Text("\(Int(dpiValue))")
                        .monospacedDigit()
                        .frame(width: 56, alignment: .trailing)
                }

                Text(dpiCaption)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Text("指针")
            }

            wheelSection
        }
        .formStyle(.grouped)
        .scrollIndicators(.never)
        .hidesScrollIndicator()
        .onAppear {
            syncDPI()
            syncAutoDisengage()
            if let mode = model.device.wheelMode {
                wheelModeSelection = mode
            }
            model.device.refreshWheelState()
        }
        .onChange(of: model.device.dpi) { _, _ in syncDPI() }
        .onChange(of: model.device.dpiList) { _, _ in syncDPI() }
        .onChange(of: model.device.autoDisengage) { _, _ in syncAutoDisengage() }
        .onChange(of: model.device.wheelMode) { _, newValue in
            guard let newValue else { return }
            wheelModeSelection = newValue
        }
    }

    private var buttonsPanel: some View {
        ZStack(alignment: .topLeading) {
            buttonArtwork

            // Leader lines sit above the artwork but below the cards and dots: each card reads
            // as a label routed to one point on the mouse. Every line bends on the same vertical
            // line so the bus of connectors stays visually tidy.
            Canvas { context, _ in
                for (index, button) in MouseButton.allCases.enumerated() {
                    let cardY = ButtonsLayout.cardCenterY(index)
                    let dot = dotPoint(for: button)

                    var path = Path()
                    path.move(to: CGPoint(x: ButtonsLayout.cardWidth, y: cardY))
                    path.addLine(to: CGPoint(x: ButtonsLayout.elbowX, y: cardY))
                    path.addLine(to: dot)
                    context.stroke(
                        path,
                        with: .color(.secondary.opacity(0.35)),
                        style: StrokeStyle(lineWidth: 1)
                    )
                }
            }
            .allowsHitTesting(false)

            VStack(spacing: ButtonsLayout.cardSpacing) {
                ForEach(MouseButton.allCases) { button in
                    if button == .gesture {
                        GestureCard(model: model)
                    } else {
                        ButtonCard(
                            button: button,
                            action: model.buttonRemaps.action(for: button)
                        ) { action in
                            model.buttonRemaps.set(action, for: button)
                        }
                    }
                }
            }
            .frame(width: ButtonsLayout.cardWidth)

            ForEach(Array(MouseButton.allCases.enumerated()), id: \.element) { _, button in
                Circle()
                    .fill(Color.white.opacity(0.92))
                    .overlay(Circle().strokeBorder(Color.black.opacity(0.25), lineWidth: 0.5))
                    .frame(width: 7, height: 7)
                    .shadow(color: .black.opacity(0.25), radius: 1, y: 0.5)
                    .position(dotPoint(for: button))
            }
            .allowsHitTesting(false)
        }
        .frame(width: ButtonsLayout.contentWidth, height: ButtonsLayout.panelHeight)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .center)
    }

    /// Where one control sits on the side render, in pane coordinates.
    ///
    /// The values are the calibration for the MX Master 3S side render, in artwork unit space
    /// (0…1 on both axes), so they track the image regardless of the panel size.
    private func dotPoint(for button: MouseButton) -> CGPoint {
        let unit: (x: CGFloat, y: CGFloat) = switch button {
        case .middle: (0.7099, 0.1841)
        case .modeShift: (0.8036, 0.3702)
        case .sideForward: (0.3587, 0.4373)
        case .thumbUp: (0.4810, 0.4363)
        case .thumbDown: (0.5081, 0.4978)
        case .gesture: (0.1686, 0.6701)
        case .sideBack: (0.4208, 0.5614)
        }
        return ButtonsLayout.imagePoint(x: unit.x, y: unit.y)
    }

    @ViewBuilder
    private var buttonArtwork: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 14)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.55))

            if let image = model.deviceImages.sideImage(for: model.device.productName) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(height: ButtonsLayout.imageHeight)
            } else {
                Image(systemName: "computermouse")
                    .font(.system(size: 44))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: ButtonsLayout.panelWidth, height: ButtonsLayout.panelHeight)
        .offset(x: ButtonsLayout.cardWidth + ButtonsLayout.gap)
    }

    @ViewBuilder
    private var wheelSection: some View {
        if model.device.wheelMode != nil {
            Section {
                // The picker owns the value so the click is reflected immediately. The
                // device read-back confirms it, or reverts the picker when the write fails.
                HStack(spacing: 12) {
                    Text("滚轮模式")

                    Spacer(minLength: 8)

                    Picker("滚轮模式", selection: $wheelModeSelection) {
                        Text("棘轮").tag(WheelMode.ratchet)
                        Text("自由滚动").tag(WheelMode.freespin)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .onChange(of: wheelModeSelection) { _, newValue in
                        guard newValue != model.device.wheelMode else { return }
                        model.device.setWheelMode(newValue) { applied in
                            if let applied {
                                wheelModeSelection = applied
                            } else {
                                wheelModeSelection = model.device.wheelMode ?? newValue
                            }
                        }
                    }
                }

                if wheelModeSelection == .ratchet {
                    HStack(spacing: 12) {
                        Text("自动切换阈值")

                        Slider(value: $autoDisengageValue, in: 8...50) { editing in
                            if !editing { applyAutoDisengage() }
                        }

                        Text("\(Int(autoDisengageValue))")
                            .monospacedDigit()
                            .frame(width: 30, alignment: .trailing)
                    }
                }
            } header: {
                Text("滚轮")
            }
        } else {
            Section {
                Text("未检测到可软件调节的滚轮模式。")
                    .foregroundStyle(.secondary)
            } header: {
                Text("滚轮")
            } footer: {
                Text("部分设备的滚轮模式只能通过鼠标上的物理按键切换。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Short, state-bearing explanation: the number range is what a user actually needs here.
    private var dpiCaption: String {
        let list = model.device.dpiList
        let range = list.count >= 2 ? "\(list.first!)–\(list.last!)" : "200–8000"
        return "DPI 是传感器灵敏度，数值越高指针越快。可调范围 \(range)。"
    }

    private var dpiRange: ClosedRange<Double> {
        let list = model.device.dpiList
        guard let first = list.first, let last = list.last, last > first else {
            return 200...8000
        }
        return Double(first)...Double(last)
    }

    /// Snaps to the closest DPI the device advertises before writing.
    private func applyDPI() {
        let list = model.device.dpiList
        let target = Int(dpiValue.rounded())
        let snapped = list.min { abs($0 - target) < abs($1 - target) } ?? target
        dpiValue = Double(snapped)
        guard snapped != model.device.dpi else { return }
        model.device.setDPI(snapped)
    }

    private func syncDPI() {
        guard let dpi = model.device.dpi else { return }
        dpiValue = min(max(Double(dpi), dpiRange.lowerBound), dpiRange.upperBound)
    }

    private func applyAutoDisengage() {
        let value = Int(autoDisengageValue.rounded())
        guard value != model.device.autoDisengage else { return }
        model.device.setAutoDisengage(value)
    }

    private func syncAutoDisengage() {
        guard let value = model.device.autoDisengage else { return }
        autoDisengageValue = min(max(Double(value), 8), 50)
    }
}

// MARK: - Cards

/// Fixed geometry for the button pane: a card column on the left and the side render on the right.
///
/// Both the leader lines and the dots are derived from these numbers, so the layout cannot drift
/// apart when a card grows.
private enum ButtonsLayout {
    static let cardWidth: CGFloat = 236
    static let cardHeight: CGFloat = 40
    static let cardSpacing: CGFloat = 5
    static let gap: CGFloat = 16
    static let panelWidth: CGFloat = 236
    static let panelHeight: CGFloat = 310
    static let contentWidth = cardWidth + gap + panelWidth

    /// Every leader line turns on this x. It sits in the gutter just before the artwork.
    static let elbowX: CGFloat = 301.2

    static func cardCenterY(_ index: Int) -> CGFloat {
        CGFloat(index) * (cardHeight + cardSpacing) + cardHeight / 2
    }

    /// The side render is fitted inside the panel; the artwork is 636×1024.
    static let imageHeight: CGFloat = panelHeight - 8
    private static let imageAspect: CGFloat = 636 / 1024
    private static let imageWidth = imageHeight * imageAspect
    private static let imageLeft = cardWidth + gap + (panelWidth - imageWidth) / 2

    /// Converts a point in the artwork's unit space (0…1 on both axes) to pane coordinates.
    static func imagePoint(x: CGFloat, y: CGFloat) -> CGPoint {
        CGPoint(x: imageLeft + x * imageWidth, y: 4 + y * imageHeight)
    }
}

/// A button row that opens the action picker on click.
///
/// A popover rather than a `Menu` so the list is anchored to the card itself: an `NSMenu` floats
/// its own width and position, which never lines up with a card in a custom layout.
private struct ButtonCard: View {
    let button: MouseButton
    let action: ButtonAction
    let onSelect: (ButtonAction) -> Void

    @State private var showsPicker = false

    var body: some View {
        Button {
            showsPicker = true
        } label: {
            CardSurface(title: button.title, actionTitle: action.title, icon: action.icon)
        }
        .buttonStyle(.plain)
        .help(button.detail)
        .popover(isPresented: $showsPicker, attachmentAnchor: .rect(.bounds), arrowEdge: .top) {
            ActionPicker(selected: action) { picked in
                onSelect(picked)
                showsPicker = false
            }
        }
    }
}

/// The gesture button's card: five independent direction slots, each with its own action.
private struct GestureCard: View {
    let model: AppModel

    @State private var showsPicker = false
    @State private var direction: GestureDirection?

    var body: some View {
        Button {
            direction = nil
            showsPicker = true
        } label: {
            CardSurface(
                title: MouseButton.gesture.title,
                actionTitle: "\(GestureDirection.allCases.count) 个方向",
                icon: "arrow.up.and.down.and.arrow.left.and.right"
            )
        }
        .buttonStyle(.plain)
        .help(MouseButton.gesture.detail)
        .popover(isPresented: $showsPicker, attachmentAnchor: .rect(.bounds), arrowEdge: .top) {
            if let direction {
                ActionPicker(
                    title: direction.title,
                    selected: model.gestureRemaps.action(for: direction)
                ) { picked in
                    model.gestureRemaps.set(picked, for: direction)
                    showsPicker = false
                } onBack: {
                    self.direction = nil
                }
            } else {
                GestureDirectionPicker(model: model) { picked in
                    direction = picked
                }
            }
        }
    }
}

/// The grouped action list shown inside a card's popover.
///
/// Fixed-size on purpose: a popover does not resize when its content swaps, so the gesture
/// card's direction step and action step must both reserve the same box.
private struct ActionPicker: View {
    var title: String?
    let selected: ButtonAction
    let onSelect: (ButtonAction) -> Void
    var onBack: (() -> Void)?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 1) {
                if let title, let onBack {
                    Button(action: onBack) {
                        HStack(spacing: 6) {
                            Image(systemName: "chevron.left")
                                .font(.caption.weight(.semibold))
                            Text(title)
                                .font(.headline)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 30)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Divider()
                        .padding(.vertical, 3)
                }

                ForEach(ButtonAction.groups) { group in
                    Text(group.title)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 12)
                        .padding(.top, 8)
                        .padding(.bottom, 2)

                    ForEach(group.actions) { action in
                        ActionRow(action: action, isSelected: action == selected) {
                            onSelect(action)
                        }
                    }
                }
            }
            .padding(6)
        }
        .frame(width: ButtonsLayout.cardWidth, height: 300)
    }
}

/// First step of the gesture card: pick which of the five slots to edit.
private struct GestureDirectionPicker: View {
    let model: AppModel
    let onSelect: (GestureDirection) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text("手势按钮")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .padding(.bottom, 2)

            ForEach(GestureDirection.allCases) { direction in
                Button {
                    onSelect(direction)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: direction.icon)
                            .font(.caption)
                            .frame(width: 16)
                            .foregroundStyle(.secondary)
                        Text(direction.title)
                            .font(.callout)
                        Spacer(minLength: 4)
                        Text(model.gestureRemaps.action(for: direction).title)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 30)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            Spacer(minLength: 0)

            Text("选择一个方向后即可为它指定动作。")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
        }
        .padding(6)
        .frame(width: ButtonsLayout.cardWidth, height: 300, alignment: .top)
    }
}

/// One selectable action inside the picker.
private struct ActionRow: View {
    let action: ButtonAction
    let isSelected: Bool
    let onTap: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 8) {
                Image(systemName: action.icon)
                    .font(.caption)
                    .frame(width: 16)
                    .foregroundStyle(.secondary)
                Text(action.title)
                    .font(.callout)
                Spacer(minLength: 4)
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.semibold))
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isHovering ? Color.accentColor.opacity(0.12) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}

/// Shared card chrome: control name on top, current action below, chevron on the right.
private struct CardSurface: View {
    let title: String
    let actionTitle: String
    let icon: String

    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    Image(systemName: icon)
                        .font(.caption)
                        .frame(width: 16)
                    Text(actionTitle)
                        .font(.callout)
                        .lineLimit(1)
                }
                .foregroundStyle(.primary)
            }

            Spacer(minLength: 6)

            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: ButtonsLayout.cardHeight)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(isHovering ? Color.accentColor.opacity(0.08) : Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(
                    isHovering ? Color.accentColor : Color.secondary.opacity(0.25),
                    lineWidth: 1
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: 10))
        .onHover { isHovering = $0 }
    }
}

/// The connected mouse as a native settings line: artwork on the leading edge, name and transport
/// in the label column, connection state on the trailing edge.
private struct ConnectedDeviceRow: View {
    let model: AppModel
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                artwork

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    Text(subtitle)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                VStack(alignment: .trailing, spacing: 3) {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(Color.green)
                            .frame(width: 7, height: 7)
                        Text("已连接")
                            .foregroundStyle(.secondary)
                    }

                    if let batteryPercent = model.device.batteryPercent {
                        HStack(spacing: 4) {
                            Image(systemName: batterySymbol(batteryPercent))
                                .font(.caption)
                            Text("\(batteryPercent)%")
                                .monospacedDigit()
                        }
                        .foregroundStyle(.secondary)
                    }
                }

                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var title: String {
        model.device.productName ?? "Logitech 设备"
    }

    private var subtitle: String {
        if let transportName = model.device.transportName {
            return "鼠标 · \(transportName)"
        }
        return "鼠标"
    }

    @ViewBuilder
    private var artwork: some View {
        if let image = model.deviceImages.frontImage(for: model.device.productName) {
            Image(nsImage: image)
                .resizable()
                .scaledToFit()
                .frame(width: 44, height: 44)
        } else {
            Image(systemName: "computermouse.fill")
                .font(.system(size: 24))
                .foregroundStyle(.secondary)
                .frame(width: 44, height: 44)
        }
    }

    private func batterySymbol(_ percent: Int) -> String {
        if model.device.isCharging { return "battery.100.bolt" }
        switch percent {
        case 75...: return "battery.100"
        case 50...: return "battery.75"
        case 25...: return "battery.50"
        case 10...: return "battery.25"
        default: return "battery.0"
        }
    }
}

private struct DisconnectedDeviceRow: View {
    let model: AppModel

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "computermouse")
                .font(.system(size: 22))
                .foregroundStyle(.secondary)
                .frame(width: 44, height: 44)

            VStack(alignment: .leading, spacing: 2) {
                Text("未连接设备")
                Text("请确认鼠标已开机，并已连接到这台 Mac。")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            Button("重新探测") {
                model.refreshDevice()
            }
            .controlSize(.small)
            .disabled(model.device.phase == .probing)
        }
        .padding(.vertical, 4)
    }
}

private struct AddDeviceRow: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: "plus")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 44, height: 44)
                    .background(
                        Color.accentColor.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 10)
                    )

                VStack(alignment: .leading, spacing: 2) {
                    Text("添加设备")
                    Text("在系统蓝牙设置中配对新的鼠标")
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
