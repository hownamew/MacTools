import Foundation

/// HID++ 2.0 wire-level constants.
public enum HIDPP {
    /// Report IDs used by HID++ 2.0 on Logitech vendor-defined HID collections.
    public enum ReportID {
        public static let short: UInt8 = 0x10
        public static let long: UInt8 = 0x11
    }

    /// Device index used when talking to a directly-connected device (Bluetooth / cable).
    public static let directDeviceIndex: UInt8 = 0xFF

    /// Vendor-defined HID usage pages Logitech uses to carry HID++.
    public enum VendorUsagePage {
        public static let logitech = 0xFF00
        public static let logitechAlt = 0xFF43
    }

    public static let logitechVendorID = 0x046D

    public static let shortReportLength = 7
    public static let longReportLength = 20

    /// Response error codes carried in the first parameter byte.
    public enum ErrorCode: UInt8 {
        case success = 0x00
        case unknown = 0x01
        case invalidArgument = 0x02
        case outOfRange = 0x03
        case featureIndexOutOfRange = 0x04
        case featureNotFound = 0x05
        case invalidFunction = 0x06
        case busy = 0x07
        case unsupported = 0x08
        case invalidParameterValue = 0x09
        case connectionRequestFailed = 0x0A
        case tooManyDevices = 0x0B
        case unknownDevice = 0x0C
        case invalidResponse = 0x0D
        case featureIndexUnavailable = 0x0E
    }
}

/// HID++ 2.0 feature identifiers.
///
/// These are discovered at runtime rather than assumed: `HIDPPDevice` walks the
/// FEATURE_SET table and resolves each known ID to its per-device feature index.
public enum HIDPPFeatureID: UInt16, CaseIterable, Sendable {
    case root = 0x0000
    case featureSet = 0x0001
    case featureInfo = 0x0002
    case deviceFirmwareVersion = 0x0003
    case deviceUnitID = 0x0004
    case deviceName = 0x0005
    case deviceFriendlyName = 0x0007

    case batteryStatus = 0x1000
    case batteryVoltage = 0x1001
    case unifiedBattery = 0x1004
    case chargingControl = 0x1010

    case changeHost = 0x1814
    case hostsInfo = 0x1815

    case reprogControlsV4 = 0x1B04

    case smartShift = 0x2110
    case smartShiftEnhanced = 0x2111
    case hiResScrolling = 0x2121
    case thumbWheel = 0x2150
    case pointerSpeed = 0x2205
    case adjustableDPI = 0x2201

    case onboardProfiles = 0x8100
    case ledControl = 0x8070
    case rgbEffects = 0x8071

    /// Human-readable name, matching Solaar's `FEATURE` naming where known.
    public var displayName: String {
        switch self {
        case .root: return "ROOT"
        case .featureSet: return "FEATURE_SET"
        case .featureInfo: return "FEATURE_INFO"
        case .deviceFirmwareVersion: return "DEVICE_FW_VERSION"
        case .deviceUnitID: return "DEVICE_UNIT_ID"
        case .deviceName: return "DEVICE_NAME"
        case .deviceFriendlyName: return "DEVICE_FRIENDLY_NAME"
        case .batteryStatus: return "BATTERY_STATUS"
        case .batteryVoltage: return "BATTERY_VOLTAGE"
        case .unifiedBattery: return "UNIFIED_BATTERY"
        case .chargingControl: return "CHARGING_CONTROL"
        case .changeHost: return "CHANGE_HOST"
        case .hostsInfo: return "HOSTS_INFO"
        case .reprogControlsV4: return "REPROG_CONTROLS_V4"
        case .smartShift: return "SMART_SHIFT"
        case .smartShiftEnhanced: return "SMART_SHIFT_ENHANCED"
        case .hiResScrolling: return "HI_RES_SCROLLING"
        case .thumbWheel: return "THUMB_WHEEL"
        case .pointerSpeed: return "POINTER_SPEED"
        case .adjustableDPI: return "ADJUSTABLE_DPI"
        case .onboardProfiles: return "ONBOARD_PROFILES"
        case .ledControl: return "LED_CONTROL"
        case .rgbEffects: return "RGB_EFFECTS"
        }
    }
}
