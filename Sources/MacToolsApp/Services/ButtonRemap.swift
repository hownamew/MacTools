import AppKit
import CoreGraphics
import Foundation
import MacToolsKit
import Observation

/// One user-facing control on the mouse.
///
/// The first three are ordinary OS mouse buttons intercepted through the event tap; the rest are
/// HID++ controls that only exist once `REPROG_CONTROLS_V4` diversion is armed.
enum MouseButton: String, CaseIterable, Identifiable {
    case middle
    case modeShift
    case sideForward
    case thumbUp
    case thumbDown
    case gesture
    case sideBack

    var id: String { rawValue }

    /// `mouseEventButtonNumber` for controls the OS reports, `nil` for HID++-only controls.
    var cgButtonNumber: Int? {
        switch self {
        case .middle: return 2
        case .sideBack: return 3
        case .sideForward: return 4
        case .modeShift, .thumbUp, .thumbDown, .gesture: return nil
        }
    }

    var title: String {
        switch self {
        case .middle: return "中键"
        case .modeShift: return "灵敏度切换"
        case .sideForward: return "前进"
        case .thumbUp: return "拇指滚轮向上"
        case .thumbDown: return "拇指滚轮向下"
        case .gesture: return "手势按钮"
        case .sideBack: return "后退"
        }
    }

    var detail: String {
        switch self {
        case .middle: return "滚轮按下"
        case .modeShift: return "滚轮后方按键"
        case .sideForward: return "拇指前侧键"
        case .thumbUp: return "侧向滚轮向前"
        case .thumbDown: return "侧向滚轮向后"
        case .gesture: return "拇指托上方按键"
        case .sideBack: return "拇指后侧键"
        }
    }

    /// Action used until the user picks one.
    var defaultAction: ButtonAction {
        switch self {
        case .modeShift: return .cycleDPI
        case .gesture: return .missionControl
        case .middle, .sideForward, .thumbUp, .thumbDown, .sideBack: return .none
        }
    }
}

/// One of the gesture button's five slots.
enum GestureDirection: String, CaseIterable, Identifiable {
    case click
    case up
    case down
    case left
    case right

    var id: String { rawValue }

    var title: String {
        switch self {
        case .click: return "单击"
        case .up: return "向上"
        case .down: return "向下"
        case .left: return "向左"
        case .right: return "向右"
        }
    }

    var icon: String {
        switch self {
        case .click: return "cursorarrow.click"
        case .up: return "arrow.up"
        case .down: return "arrow.down"
        case .left: return "arrow.left"
        case .right: return "arrow.right"
        }
    }
}

/// One section of the action picker.
struct ActionGroup: Identifiable {
    let title: String
    let actions: [ButtonAction]

    var id: String { title }
}

/// What a remapped control does instead of its original action.
///
/// The first seven cases keep their original order: the mapping store migrates older builds by
/// index, so reordering them would silently change an existing mapping.
enum ButtonAction: String, CaseIterable, Identifiable {
    case none
    case back
    case forward
    case middleClick
    case missionControl
    case copy
    case paste
    case toggleWheelMode
    case cycleDPI

    case cut
    case undo
    case redo
    case selectAll

    case newTab
    case closeTab
    case reopenTab
    case refresh
    case homePage
    case zoomIn
    case zoomOut

    case openBrowser
    case openMail
    case openEditor
    case openTerminal
    case openFinder

    case launchpad
    case spotlight
    case appSwitcher
    case screenshot
    case lockScreen

    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: return "默认"
        case .back: return "后退"
        case .forward: return "前进"
        case .middleClick: return "中键点击"
        case .missionControl: return "调度中心"
        case .copy: return "复制"
        case .paste: return "粘贴"
        case .toggleWheelMode: return "切换滚轮模式"
        case .cycleDPI: return "循环灵敏度"
        case .cut: return "剪切"
        case .undo: return "撤销"
        case .redo: return "重做"
        case .selectAll: return "全选"
        case .newTab: return "新建标签页"
        case .closeTab: return "关闭标签页"
        case .reopenTab: return "恢复标签页"
        case .refresh: return "刷新页面"
        case .homePage: return "主页"
        case .zoomIn: return "放大"
        case .zoomOut: return "缩小"
        case .openBrowser: return "打开浏览器"
        case .openMail: return "打开邮件"
        case .openEditor: return "打开编辑器"
        case .openTerminal: return "打开终端"
        case .openFinder: return "打开访达"
        case .launchpad: return "启动台"
        case .spotlight: return "聚焦搜索"
        case .appSwitcher: return "程序切换器"
        case .screenshot: return "截屏"
        case .lockScreen: return "锁定屏幕"
        }
    }

    /// Actions that need the HID++ device rather than a synthesised event.
    var isDeviceAction: Bool {
        self == .toggleWheelMode || self == .cycleDPI
    }

    var icon: String {
        switch self {
        case .none: return "circle.dashed"
        case .back: return "arrow.left"
        case .forward: return "arrow.right"
        case .middleClick: return "computermouse"
        case .missionControl: return "rectangle.3.group"
        case .copy: return "doc.on.doc"
        case .paste: return "doc.on.clipboard"
        case .toggleWheelMode: return "dial.high"
        case .cycleDPI: return "speedometer"
        case .cut: return "scissors"
        case .undo: return "arrow.uturn.backward"
        case .redo: return "arrow.uturn.forward"
        case .selectAll: return "selection.pin.in.out"
        case .newTab: return "plus.rectangle.on.rectangle"
        case .closeTab: return "xmark.rectangle"
        case .reopenTab: return "arrow.counterclockwise"
        case .refresh: return "arrow.clockwise"
        case .homePage: return "house"
        case .zoomIn: return "plus.magnifyingglass"
        case .zoomOut: return "minus.magnifyingglass"
        case .openBrowser: return "globe"
        case .openMail: return "envelope"
        case .openEditor: return "chevron.left.forwardslash.chevron.right"
        case .openTerminal: return "terminal"
        case .openFinder: return "face.smiling"
        case .launchpad: return "square.grid.3x3"
        case .spotlight: return "magnifyingglass"
        case .appSwitcher: return "rectangle.on.rectangle"
        case .screenshot: return "camera.viewfinder"
        case .lockScreen: return "lock"
        }
    }

    /// Every action, grouped the way the picker presents them.
    static let groups: [ActionGroup] = [
        ActionGroup(title: "基本", actions: [.none, .middleClick, .back, .forward]),
        ActionGroup(title: "编辑", actions: [.copy, .paste, .cut, .undo, .redo, .selectAll]),
        ActionGroup(
            title: "浏览器",
            actions: [.newTab, .closeTab, .reopenTab, .refresh, .homePage, .zoomIn, .zoomOut]
        ),
        ActionGroup(
            title: "应用",
            actions: [.openBrowser, .openMail, .openEditor, .openTerminal, .openFinder]
        ),
        ActionGroup(
            title: "系统",
            actions: [.missionControl, .launchpad, .spotlight, .appSwitcher, .screenshot, .lockScreen]
        ),
        ActionGroup(title: "设备", actions: [.toggleWheelMode, .cycleDPI]),
    ]

    /// Runs the action. Called on the main thread from the event tap or the HID++ event queue.
    func perform() {
        switch self {
        case .none, .toggleWheelMode, .cycleDPI:
            break
        case .back:
            Self.postKey(0x21, flags: .maskCommand) // ⌘[
        case .forward:
            Self.postKey(0x1E, flags: .maskCommand) // ⌘]
        case .middleClick:
            Self.postOtherClick()
        case .missionControl:
            Self.postKey(0x7E, flags: .maskControl) // ⌃↑
        case .copy:
            Self.postKey(0x08, flags: .maskCommand) // ⌘C
        case .paste:
            Self.postKey(0x09, flags: .maskCommand) // ⌘V
        case .cut:
            Self.postKey(0x07, flags: .maskCommand) // ⌘X
        case .undo:
            Self.postKey(0x06, flags: .maskCommand) // ⌘Z
        case .redo:
            Self.postKey(0x06, flags: [.maskCommand, .maskShift]) // ⇧⌘Z
        case .selectAll:
            Self.postKey(0x00, flags: .maskCommand) // ⌘A
        case .newTab:
            Self.postKey(0x11, flags: .maskCommand) // ⌘T
        case .closeTab:
            Self.postKey(0x0D, flags: .maskCommand) // ⌘W
        case .reopenTab:
            Self.postKey(0x11, flags: [.maskCommand, .maskShift]) // ⇧⌘T
        case .refresh:
            Self.postKey(0x0F, flags: .maskCommand) // ⌘R
        case .homePage:
            Self.postKey(0x04, flags: [.maskCommand, .maskShift]) // ⇧⌘H
        case .zoomIn:
            Self.postKey(0x18, flags: .maskCommand) // ⌘=
        case .zoomOut:
            Self.postKey(0x1B, flags: .maskCommand) // ⌘-
        case .openBrowser:
            Self.activateDefaultApplication(for: "https://www.apple.com")
        case .openMail:
            Self.activateDefaultApplication(for: "mailto:")
        case .openEditor:
            Self.openApplication(at: [
                "/Applications/Visual Studio Code.app",
                "/Applications/Cursor.app",
                "/System/Applications/TextEdit.app",
            ])
        case .openTerminal:
            Self.openApplication(at: [
                "/System/Applications/Utilities/Terminal.app",
                "/Applications/iTerm.app",
            ])
        case .openFinder:
            NSWorkspace.shared.open(FileManager.default.homeDirectoryForCurrentUser)
        case .launchpad:
            Self.postSystemKey(160) // NX_KEYTYPE_LAUNCHPAD
        case .spotlight:
            Self.postKey(0x31, flags: .maskCommand) // ⌘Space
        case .appSwitcher:
            Self.postKey(0x30, flags: .maskCommand) // ⌘Tab
        case .screenshot:
            Self.postKey(0x15, flags: [.maskCommand, .maskShift]) // ⇧⌘4
        case .lockScreen:
            Self.postKey(0x0C, flags: [.maskCommand, .maskControl]) // ⌃⌘Q
        }
    }

    /// Launches or activates the user's handler for `url` without opening the URL itself.
    private static func activateDefaultApplication(for urlString: String) {
        guard let probe = URL(string: urlString),
              let appURL = NSWorkspace.shared.urlForApplication(toOpen: probe)
        else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: appURL, configuration: configuration)
    }

    /// Opens the first installed app among `paths`.
    private static func openApplication(at paths: [String]) {
        for path in paths where FileManager.default.fileExists(atPath: path) {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            NSWorkspace.shared.openApplication(
                at: URL(fileURLWithPath: path),
                configuration: configuration
            )
            return
        }
    }

    /// Posts a media/system key such as Launchpad, which has no virtual key code.
    private static func postSystemKey(_ keyType: Int) {
        for isDown in [true, false] {
            let state = isDown ? 0xA00 : 0xB00
            guard let event = NSEvent.otherEvent(
                with: .systemDefined,
                location: .zero,
                modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(state)),
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                subtype: 8,
                data1: (keyType << 16) | state,
                data2: -1
            ) else { continue }
            event.cgEvent?.post(tap: .cghidEventTap)
        }
    }

    private static func postKey(_ keyCode: CGKeyCode, flags: CGEventFlags) {
        let source = CGEventSource(stateID: .hidSystemState)
        let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
        down?.flags = flags
        up?.flags = flags
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }

    private static func postOtherClick() {
        let location = CGEvent(source: nil)?.location ?? .zero
        let source = CGEventSource(stateID: .hidSystemState)
        let down = CGEvent(
            mouseEventSource: source,
            mouseType: .otherMouseDown,
            mouseCursorPosition: location,
            mouseButton: .center
        )
        let up = CGEvent(
            mouseEventSource: source,
            mouseType: .otherMouseUp,
            mouseCursorPosition: location,
            mouseButton: .center
        )
        // Tag the events so the tap lets its own output through instead of remapping it again.
        down?.setIntegerValueField(.eventSourceUserData, value: SyntheticEventTag.value)
        up?.setIntegerValueField(.eventSourceUserData, value: SyntheticEventTag.value)
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }
}

/// Persisted per-button action mapping.
///
/// Only explicit choices are stored. A control the user never touched keeps its canonical default,
/// so an upgrade can improve a default without overwriting a decision.
@Observable
final class ButtonRemapStore {
    private(set) var mapping: [MouseButton: ButtonAction] = [:]

    /// Called after every change so the event layer can install or drop its tap.
    @ObservationIgnored var onChange: (() -> Void)?

    /// Receives actions that only the device layer can perform (wheel mode, DPI).
    @ObservationIgnored var deviceActionHandler: ((ButtonAction) -> Void)?

    private static let storageKey = "buttons.remap"

    init() {
        let defaults = UserDefaults.standard
        if let stored = defaults.dictionary(forKey: Self.storageKey) as? [String: String] {
            for (rawButton, rawAction) in stored {
                guard let button = MouseButton(rawValue: rawButton),
                      let action = ButtonAction(rawValue: rawAction),
                      action != .none
                else { continue }
                mapping[button] = action
            }
        } else if let legacy = defaults.dictionary(forKey: Self.storageKey) as? [String: Int] {
            // Older builds keyed buttons by their CGEvent button number and actions by index.
            // Both orders still line up for the actions that existed then.
            let legacyButtons: [Int: MouseButton] = [2: .middle, 3: .sideBack, 4: .sideForward]
            for (rawButton, rawAction) in legacy {
                guard let number = Int(rawButton),
                      let button = legacyButtons[number],
                      ButtonAction.allCases.indices.contains(rawAction)
                else { continue }
                mapping[button] = ButtonAction.allCases[rawAction]
            }
            persist()
        }
    }

    func action(for button: MouseButton) -> ButtonAction {
        mapping[button] ?? button.defaultAction
    }

    func set(_ action: ButtonAction, for button: MouseButton) {
        if action == button.defaultAction {
            mapping.removeValue(forKey: button)
        } else {
            mapping[button] = action
        }
        persist()
        onChange?()
    }

    /// Whether any OS-reported control needs the event tap.
    ///
    /// The thumb-wheel directions are detected from horizontal scroll events, so they need the
    /// tap too; the gesture and mode-shift buttons arrive over HID++ and never pass through it.
    var needsEventTap: Bool {
        MouseButton.allCases.contains { button in
            let needsTap = button.cgButtonNumber != nil || button == .thumbUp || button == .thumbDown
            return needsTap && action(for: button) != .none
        }
    }

    /// Called by the event tap. Returns whether the click should be swallowed.
    func handle(buttonNumber: Int, isDown: Bool) -> Bool {
        guard let button = MouseButton.allCases.first(where: { $0.cgButtonNumber == buttonNumber }) else {
            return false
        }
        let action = action(for: button)
        guard action != .none else { return false }
        if isDown {
            perform(action)
        }
        return true
    }

    /// Runs a mapped action, routing the device-backed ones to the HID++ layer.
    func perform(_ action: ButtonAction) {
        guard action != .none else { return }
        if action.isDeviceAction {
            deviceActionHandler?(action)
        } else {
            action.perform()
        }
    }

    private func persist() {
        let stored = Dictionary(
            uniqueKeysWithValues: mapping.map { ($0.key.rawValue, $0.value.rawValue) }
        )
        UserDefaults.standard.set(stored, forKey: Self.storageKey)
    }
}

/// Persisted actions for the gesture button's five slots.
@Observable
final class GestureMappingStore {
    private(set) var mapping: [GestureDirection: ButtonAction] = [:]

    private static let storageKey = "gesture.remap"
    private static let defaultAction: ButtonAction = .missionControl

    init() {
        let stored = UserDefaults.standard.dictionary(forKey: Self.storageKey) as? [String: String] ?? [:]
        for (rawDirection, rawAction) in stored {
            guard let direction = GestureDirection(rawValue: rawDirection),
                  let action = ButtonAction(rawValue: rawAction)
            else { continue }
            mapping[direction] = action
        }
    }

    func action(for direction: GestureDirection) -> ButtonAction {
        if let stored = mapping[direction] { return stored }
        return direction == .click ? Self.defaultAction : .none
    }

    func set(_ action: ButtonAction, for direction: GestureDirection) {
        let isDefault = direction == .click ? action == Self.defaultAction : action == .none
        if isDefault {
            mapping.removeValue(forKey: direction)
        } else {
            mapping[direction] = action
        }
        persist()
    }

    private func persist() {
        let stored = Dictionary(
            uniqueKeysWithValues: mapping.map { ($0.key.rawValue, $0.value.rawValue) }
        )
        UserDefaults.standard.set(stored, forKey: Self.storageKey)
    }
}
