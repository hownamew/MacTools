import AppKit
import Foundation
import MacToolsKit
import Observation

/// Runtime state shared by the menu bar panel and the settings window.
///
/// Only live, non-persistent state lives here. User preferences are stored with
/// `@AppStorage` at the view that owns them.
@Observable
final class AppModel {
    private(set) var access: AccessReport
    private(set) var lastAccessCheck: Date

    /// The scroll event layer, owned for the whole app lifetime.
    ///
    /// Created here rather than in the App struct so that the menu bar panel and the
    /// settings window talk to exactly one engine. Two engines would mean two event taps,
    /// and two taps would double-smooth every wheel notch.
    let scrollEngine: ScrollEngine

    /// The HID++ device layer. Probing is deferred until the first main-run-loop turn so the
    /// menu bar extra is on screen before the HID endpoint is opened.
    let device: DeviceService

    /// Per-button actions for the extra mouse buttons (middle and side buttons).
    let buttonRemaps: ButtonRemapStore

    /// Per-direction actions for the gesture button.
    let gestureRemaps: GestureMappingStore

    /// Cached device artwork. Lives here rather than in the general pane so the menu bar panel
    /// and a later in-app device view share one copy instead of downloading their own.
    let deviceImages: DeviceImageStore

    /// Brightness and volume for every attached display, including the media-key takeover.
    let displayControl: DisplayService

    /// The VPN module: owns the Mihomo kernel process and (later) the subscriptions behind it.
    let vpn: VpnService

    /// Whether the menu bar item is inserted.
    ///
    /// Lives here rather than in `@AppStorage` at the `App` because that binding loops the status
    /// item's layout. Writing through `didSet` keeps `UserDefaults` in step, so the settings
    /// toggle and the next launch see the same value.
    var showInMenuBar: Bool {
        didSet {
            UserDefaults.standard.set(showInMenuBar, forKey: PreferenceKey.showInMenuBar)
        }
    }

    /// Whether the menu bar label carries the kernel's live transfer rates.
    var menuBarTrafficEnabled: Bool {
        didSet {
            UserDefaults.standard.set(menuBarTrafficEnabled, forKey: PreferenceKey.menuBarTraffic)
        }
    }

    /// Whether the rates are hidden while nothing is being transferred.
    var menuBarHideWhenIdle: Bool {
        didSet {
            UserDefaults.standard.set(
                menuBarHideWhenIdle,
                forKey: PreferenceKey.menuBarHideIdleTraffic
            )
        }
    }

    /// Held so the launch hooks can be torn down if this model is ever replaced.
    @ObservationIgnored private var launchObservers: [NSObjectProtocol] = []

    /// Debounces thumb-wheel actions; the wheel reports a whole roll as many scroll events.
    @ObservationIgnored private var lastThumbwheelAction = Date.distantPast

    /// Guards the Accessibility registration so the system alert appears at most once.
    @ObservationIgnored private var hasRegisteredWithAccessibility = false

    /// Copies the settings once from the pre-rename bundle identifier.
    ///
    /// Renaming the product changes the bundle identifier, and `UserDefaults` keys are scoped to
    /// it, so without this the scroll tuning and button mappings would silently reset. Only keys
    /// the new domain does not already have are copied; the marker makes the copy one-time.
    private static func migratePreferencesFromPreviousName() {
        let defaults = UserDefaults.standard
        let marker = "app.migratedFromMacMouse"
        guard defaults.object(forKey: marker) == nil else { return }
        defaults.set(true, forKey: marker)

        guard let legacy = UserDefaults(suiteName: "com.macmouse.app") else { return }
        for (key, value) in legacy.dictionaryRepresentation() {
            guard !key.hasPrefix("NS"), !key.hasPrefix("com.apple"), defaults.object(forKey: key) == nil else {
                continue
            }
            defaults.set(value, forKey: key)
        }
    }

    init() {
        Self.migratePreferencesFromPreviousName()
        access = .current()
        lastAccessCheck = Date()
        showInMenuBar = UserDefaults.standard.object(forKey: PreferenceKey.showInMenuBar) as? Bool ?? true
        menuBarTrafficEnabled = UserDefaults.standard
            .object(forKey: PreferenceKey.menuBarTraffic) as? Bool ?? true
        menuBarHideWhenIdle = UserDefaults.standard
            .object(forKey: PreferenceKey.menuBarHideIdleTraffic) as? Bool ?? true
        buttonRemaps = ButtonRemapStore()
        gestureRemaps = GestureMappingStore()
        scrollEngine = ScrollEngine(configuration: Self.persistedScrollConfiguration())
        device = DeviceService()
        deviceImages = DeviceImageStore()
        displayControl = DisplayService()
        // The model is built on the main thread during app launch, so the main-actor service can
        // be created synchronously here instead of making the whole model main-actor isolated.
        vpn = MainActor.assumeIsolated { VpnService() }

        // Side buttons are only remapped when a mapping exists; otherwise the tap lets the click
        // through so the button keeps its native behaviour.
        scrollEngine.mouseButtonHandler = { [weak self] button, isDown in
            self?.buttonRemaps.handle(buttonNumber: button, isDown: isDown) ?? false
        }

        // Device-backed actions (wheel mode, DPI) are executed by the HID++ layer.
        buttonRemaps.deviceActionHandler = { [weak self] action in
            switch action {
            case .toggleWheelMode: self?.device.toggleWheelMode()
            case .cycleDPI: self?.device.cycleDPI()
            default: break
            }
        }

        // The thumb wheel arrives as a horizontal-only scroll. One action per gesture, not per
        // event: the wheel emits a burst of events for a single roll.
        scrollEngine.thumbwheelHandler = { [weak self] direction in
            guard let self else { return false }
            let button: MouseButton = direction > 0 ? .thumbUp : .thumbDown
            let action = self.buttonRemaps.action(for: button)
            guard action != .none else { return false }

            let now = Date()
            guard now.timeIntervalSince(self.lastThumbwheelAction) >= 0.3 else { return true }
            self.lastThumbwheelAction = now
            self.buttonRemaps.perform(action)
            return true
        }

        // Diverted HID++ controls report through the device layer; run their mapped action here.
        device.onModeShiftPress = { [weak self] in
            guard let self else { return }
            self.buttonRemaps.perform(self.buttonRemaps.action(for: .modeShift))
        }
        device.onGesture = { [weak self] direction in
            guard let self else { return }
            self.buttonRemaps.perform(self.gestureRemaps.action(for: direction))
        }

        // A remap needs the tap even when the scroll layer is switched off, so the engine's
        // install condition has to follow the mapping as well as the scroll configuration.
        scrollEngine.needsTapForButtonRemaps = buttonRemaps.needsEventTap
        buttonRemaps.onChange = { [weak self] in
            guard let self else { return }
            self.scrollEngine.needsTapForButtonRemaps = self.buttonRemaps.needsEventTap
            self.scrollEngine.reconcile()
        }

        // Artwork follows the device rather than the settings window: the first successful probe
        // is the earliest moment the product name is known, including on a launch that never
        // opens Settings.
        device.onDeviceConnected = { [weak self] name in
            Task { @MainActor [weak self] in
                guard let self, self.deviceImages.autoDownload else { return }
                await self.deviceImages.refresh(productName: name)
            }
        }

        scrollEngine.reconcile()
        observeLaunch()
        DispatchQueue.main.async { [weak self] in
            self?.refreshDevice()
            self?.displayControl.refresh()
            self?.startDisplayKeysIfPermitted()
        }
    }

    /// Re-runs the HID++ probe, but only once the Input Monitoring grant is in place — otherwise
    /// `IOHIDManagerOpen` fails and the log fills with permission noise instead of device data.
    func refreshDevice() {
        guard access.isReadyForDeviceLayer else { return }
        device.probe()
    }

    /// Reads the persisted scroll settings into a configuration.
    private static func persistedScrollConfiguration() -> ScrollConfiguration {
        var configuration = ScrollConfiguration.default
        configuration.smoothingLevel = persistedSmoothingLevel()
        configuration.inversionEnabled = storedBool(forKey: PreferenceKey.scrollInversion, fallback: false)
        configuration.speed = persistedScrollSpeed()
        configuration.modifiers = persistedModifierBindings()
        return configuration
    }

    /// Reads the smoothing level, migrating the plain on/off switch older builds stored.
    ///
    /// The migration writes the new key immediately, so the `@AppStorage` properties in the
    /// panel and the settings window — which read the default `.normal` when the key is absent —
    /// agree with the engine from the first launch rather than only after the user touches the
    /// control.
    private static func persistedSmoothingLevel() -> ScrollSmoothingLevel {
        let defaults = UserDefaults.standard

        if let raw = defaults.object(forKey: PreferenceKey.scrollSmoothingLevel) as? Int,
           let level = ScrollSmoothingLevel(rawValue: raw) {
            return level
        }

        let wasOn = storedBool(forKey: PreferenceKey.legacyScrollSmoothing, fallback: true)
        let level: ScrollSmoothingLevel = wasOn ? .normal : .off
        defaults.set(level.rawValue, forKey: PreferenceKey.scrollSmoothingLevel)
        return level
    }

    private static func persistedScrollSpeed() -> ScrollSpeed {
        // `integer(forKey:)` reports 0 for a missing key, and 0 is a real level (`.system`), so
        // the presence check is what keeps a fresh install on `.normal` instead of silently
        // dropping it to system speed.
        let defaults = UserDefaults.standard
        guard let raw = defaults.object(forKey: PreferenceKey.scrollSpeed) as? Int,
              let speed = ScrollSpeed(rawValue: raw)
        else {
            return .normal
        }
        return speed
    }

    private static func persistedModifierBindings() -> ScrollModifierBindings {
        let defaults = ScrollModifierBindings.default
        return ScrollModifierBindings(
            horizontal: storedModifier(PreferenceKey.scrollModifierHorizontal, fallback: defaults.horizontal),
            zoom: storedModifier(PreferenceKey.scrollModifierZoom, fallback: defaults.zoom),
            fine: storedModifier(PreferenceKey.scrollModifierFine, fallback: defaults.fine),
            quick: storedModifier(PreferenceKey.scrollModifierQuick, fallback: defaults.quick)
        )
    }

    private static func storedModifier(_ key: String, fallback: ScrollModifierKey) -> ScrollModifierKey {
        let defaults = UserDefaults.standard
        guard let raw = defaults.object(forKey: key) as? Int,
              let stored = ScrollModifierKey(rawValue: raw)
        else {
            return fallback
        }
        return stored
    }

    private static func storedBool(forKey key: String, fallback: Bool) -> Bool {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: key) != nil else { return fallback }
        return defaults.bool(forKey: key)
    }

    /// Pushes the scroll settings from the UI into the event layer.
    ///
    /// Each control passes only what it owns: the menu bar panel has no speed control, and an
    /// omitted argument must leave the engine's current value alone rather than pushing a stale
    /// copy of it. Everything goes through one comparison at the end, so a no-op update costs
    /// nothing.
    func updateScrollEngine(
        smoothingLevel: ScrollSmoothingLevel? = nil,
        inversion: Bool? = nil,
        speed: ScrollSpeed? = nil,
        modifiers: ScrollModifierBindings? = nil
    ) {
        var configuration = scrollEngine.configuration
        if let smoothingLevel { configuration.smoothingLevel = smoothingLevel }
        if let inversion { configuration.inversionEnabled = inversion }
        if let speed { configuration.speed = speed }
        if let modifiers { configuration.modifiers = modifiers }
        scrollEngine.update(configuration: configuration)
    }

    func refreshAccess() {
        let wasReadyForDeviceLayer = access.isReadyForDeviceLayer
        access = .current()
        lastAccessCheck = Date()
        // A freshly granted Accessibility permission is exactly what allows the event tap to
        // install, so refreshing access and reconciling the engine are the same operation.
        scrollEngine.reconcile()
        // The same applies to Input Monitoring: a grant that only just landed is the first moment
        // the HID endpoint can be opened, so retry rather than waiting for the next manual probe.
        if !wasReadyForDeviceLayer && access.isReadyForDeviceLayer {
            device.probe()
        }
        startDisplayKeysIfPermitted()
    }

    /// The brightness/volume tap needs the Accessibility grant, which can land at any time.
    private func startDisplayKeysIfPermitted() {
        guard access.isReadyForEventLayer else { return }
        displayControl.startMediaKeyMonitoring()
    }

    /// Triggers the Input Monitoring prompt. The grant only takes effect after the
    /// user flips the switch in System Settings, so the caller should refresh again.
    func requestInputMonitoring() {
        AccessCheck.request(.listenEvent)
        refreshAccess()
    }

    /// Triggers the Accessibility prompt used by the scroll engine's event tap.
    func requestAccessibility() {
        AccessCheck.requestAccessibility()
        refreshAccess()
    }

    /// Registers the app with the Bluetooth privacy list and re-reads the grant.
    ///
    /// Called when the general pane appears: before that moment a read-only status check leaves
    /// the app absent from System Settings, so the "open settings" button would point at a list
    /// without MacTools in it.
    @MainActor
    func prepareBluetooth() {
        AccessCheck.prepareBluetooth()
        refreshAccess()
    }

    // MARK: - Launch

    /// Makes the app register itself with TCC so it appears in the Accessibility list.
    ///
    /// `AccessCheck.accessibilityGranted` only *reports* the grant; it never adds the app to
    /// the list in System Settings. An app that has never prompted is therefore simply absent
    /// from that list, leaving the user nothing to switch on. Launch is the one moment where
    /// the prompting API is guaranteed to run, so it is called from here.
    private func observeLaunch() {
        let center = NotificationCenter.default

        launchObservers.append(
            center.addObserver(
                forName: NSApplication.didFinishLaunchingNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.registerWithAccessibility()
            }
        )

        launchObservers.append(
            center.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                // Covers coming back from System Settings: the grant has to be re-read and the
                // event layer re-armed, rather than idling until the engine's two second
                // watchdog next polls.
                self?.refreshAccess()
            }
        )

        launchObservers.append(
            center.addObserver(
                forName: NSApplication.willTerminateNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                // Diversion lives in the device until it is handed back, so a quit that skipped
                // this would leave the gesture and mode-shift buttons dead until the mouse sleeps.
                self?.device.restoreDiversionsSynchronously()
            }
        )

        // SwiftUI can build this model after `didFinishLaunching` has already been posted, in
        // which case the observer above would never fire. Reaching here with a running app
        // means the launch is already over, so register now rather than never.
        if NSApp?.isRunning == true {
            registerWithAccessibility()
        }
    }

    /// Asks macOS to list this app under Accessibility, at most once per launch.
    ///
    /// Deferred by one main-run-loop turn so the system alert lands on top of a finished
    /// launch instead of mid-setup.
    private func registerWithAccessibility() {
        guard !hasRegisteredWithAccessibility else { return }
        hasRegisteredWithAccessibility = true
        DispatchQueue.main.async { [weak self] in
            self?.requestAccessibility()
        }
    }

    func openPrivacySettings(_ anchor: PrivacyAnchor) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor.rawValue)") else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    var needsEventLayerPermission: Bool { !access.isReadyForEventLayer }
    var needsDeviceLayerPermission: Bool { !access.isReadyForDeviceLayer }

    /// Transfer rates for the menu bar label, or nil when the label should stay icon-only.
    ///
    /// The label stacks upload over download the way Clash Verge does. Each value is padded to
    /// five characters and the digits use tabular figures, so the item does not shift as the
    /// numbers change.
    @MainActor
    var menuBarRates: (up: String, down: String)? {
        guard menuBarTrafficEnabled, vpn.isRunning else { return nil }
        let up = vpn.runtime.uploadRate
        let down = vpn.runtime.downloadRate
        if menuBarHideWhenIdle, up == 0, down == 0 { return nil }
        return (Self.compactRate(up), Self.compactRate(down))
    }

    /// "  0B", " 12K", "7.8M" — always five characters so the label keeps one width.
    ///
    /// Padded with figure spaces rather than normal spaces: the menu bar renders the label with
    /// its own font, and ordinary spaces collapse to a different advance than digits there.
    static func compactRate(_ bytes: Int) -> String {
        let value: String
        if bytes < 1024 {
            value = "\(max(bytes, 0))B"
        } else {
            let kilobytes = Double(bytes) / 1024
            if kilobytes < 1024 {
                value = String(format: "%.0fK", kilobytes)
            } else {
                let megabytes = kilobytes / 1024
                if megabytes < 100 {
                    value = String(format: "%.1fM", megabytes)
                } else if megabytes < 1000 {
                    value = String(format: "%.0fM", megabytes)
                } else {
                    let gigabytes = megabytes / 1024
                    value = gigabytes < 100
                        ? String(format: "%.1fG", gigabytes)
                        : String(format: "%.0fG", gigabytes)
                }
            }
        }
        return String(repeating: "\u{2007}", count: max(0, 5 - value.count)) + value
    }

    /// The same value without the padding, for rows that are not width-constrained.
    static func shortRate(_ bytes: Int) -> String {
        compactRate(bytes).trimmingCharacters(in: .whitespaces)
    }

    var menuBarSymbol: String {
        // Four filled quadrants stand for the four modules (scroll, mouse, display, VPN). Filled
        // shapes stay legible at the 14pt size the status item draws, next to the two rate lines.
        "square.grid.2x2.fill"
    }

    /// Low charge on a connected, unplugged mouse. Used for the menu-bar badge and the panel.
    /// Only the last stretch matters: a warning at 20% fired too early to act on.
    var isLowBattery: Bool {
        guard device.isConnected,
              let percent = device.batteryPercent,
              !device.isCharging
        else { return false }
        return percent < 10
    }
}

enum PrivacyAnchor: String {
    case inputMonitoring = "Privacy_ListenEvent"
    case accessibility = "Privacy_Accessibility"
    case bluetooth = "Privacy_Bluetooth"
}
