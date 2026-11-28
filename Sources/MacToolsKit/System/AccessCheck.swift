import ApplicationServices
import CoreBluetooth
import Foundation
import IOKit.hidsystem

/// Which TCC grant is being queried.
///
/// The two layers of MacTools need two different grants:
/// - the **device layer** (HID++ over `IOHIDDevice`) needs Input Monitoring (`listenEvent`)
/// - the **event layer** (`CGEventTap`) needs Accessibility
public enum HIDRequestKind: Sendable {
    /// Read HID input reports — gates `IOHIDDeviceOpen` for the device layer.
    case listenEvent
    /// Post synthetic events through the `IOHIDPostEvent` API.
    case postEvent

    fileprivate var cValue: IOHIDRequestType {
        switch self {
        case .listenEvent: return kIOHIDRequestTypeListenEvent
        case .postEvent: return kIOHIDRequestTypePostEvent
        }
    }
}

public enum HIDAccessStatus: String, Sendable {
    case granted
    case denied
    case unknown

    public var isGranted: Bool { self == .granted }
}

/// Thin, shared wrapper over the TCC APIs used by both the app and `hidprobe`.
///
/// `IOHIDCheckAccess` only reports — it never prompts. The prompt is triggered by
/// `IOHIDRequestAccess` (which is also implicitly invoked by `IOHIDDeviceOpen`), and the
/// grant only takes effect after the user approves it in System Settings.
public enum AccessCheck {
    public static func status(for kind: HIDRequestKind) -> HIDAccessStatus {
        let raw = IOHIDCheckAccess(kind.cValue)
        if raw == kIOHIDAccessTypeGranted { return .granted }
        if raw == kIOHIDAccessTypeDenied { return .denied }
        return .unknown
    }

    /// Asks the system to prompt for `kind`. Returns whether access is granted *right now*,
    /// which is normally `false` on the first call because the user has not answered yet.
    @discardableResult
    public static func request(_ kind: HIDRequestKind) -> Bool {
        IOHIDRequestAccess(kind.cValue)
    }

    // MARK: - Accessibility (event layer)

    /// True when the process may create an active `CGEventTap`.
    public static var accessibilityGranted: Bool { AXIsProcessTrusted() }

    /// Prompts once for Accessibility. As with the HID grants, this returns immediately and
    /// the user must flip the switch in System Settings before events start flowing.
    @discardableResult
    public static func requestAccessibility() -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    // MARK: - Bluetooth

    /// Whether CoreBluetooth is allowed to run.
    ///
    /// `notDetermined` reports as not granted: macOS only lists an app under Bluetooth after it
    /// has asked for the grant, so "never asked" and "denied" look the same to the user.
    public static var bluetoothGranted: Bool {
        CBManager.authorization == .allowedAlways
    }

    /// Creates the central manager that makes macOS list the app under Bluetooth.
    ///
    /// A read-only `CBManager.authorization` check never registers the app with TCC, so System
    /// Settings would show a Bluetooth panel without MacTools in it. Touching a manager does the
    /// registration; `NSBluetoothAlwaysUsageDescription` in Info.plist covers the resulting
    /// first-use prompt. The manager is kept for the process lifetime because Core Bluetooth
    /// drops the registration once the last manager is released.
    @MainActor
    public static func prepareBluetooth() {
        guard bluetoothCentral == nil else { return }
        let central = CBCentralManager(delegate: nil, queue: nil)
        // Reading `state` forces the manager to connect to the Bluetooth daemon; a manager with a
        // nil delegate can otherwise stay inert and never reach TCC.
        _ = central.state
        bluetoothCentral = central
    }

    @MainActor private static var bluetoothCentral: CBCentralManager?
}

/// Everything the app needs to know before it can do any work.
public struct AccessReport: Sendable {
    public let listenEvent: HIDAccessStatus
    public let postEvent: HIDAccessStatus
    public let accessibility: Bool
    public let bluetooth: Bool

    public var isReadyForDeviceLayer: Bool { listenEvent.isGranted }
    public var isReadyForEventLayer: Bool { accessibility }
    public var isBluetoothGranted: Bool { bluetooth }

    public static func current() -> AccessReport {
        AccessReport(
            listenEvent: AccessCheck.status(for: .listenEvent),
            postEvent: AccessCheck.status(for: .postEvent),
            accessibility: AccessCheck.accessibilityGranted,
            bluetooth: AccessCheck.bluetoothGranted
        )
    }

}
