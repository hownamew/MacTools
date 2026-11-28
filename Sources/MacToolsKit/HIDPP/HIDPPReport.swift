import Foundation

/// A decoded HID++ 2.0 message (request, response or notification).
///
/// Wire layout (report ID excluded — it is carried separately by the HID layer):
///
///     short: [deviceIndex, featureIndex, function|swId, p0, p1, p2]           (6 bytes)
///     long:  [deviceIndex, featureIndex, function|swId, p0 ... p15]           (18 bytes)
///
/// HID++ 2.0 has **no status byte**. A request either gets a response with the
/// same function ID and the return parameters as-is, or an error report whose
/// function ID is `0x8` and whose first parameter is an ``HIDPP/ErrorCode``.
/// (Verified against Solaar's `hidpp20.py`, which reads `reply[0]` directly as
/// the return value of `ROOT.getFeature`.)
public struct HIDPPReport: Equatable, Sendable {
    public var deviceIndex: UInt8
    public var featureIndex: UInt8
    public var function: UInt8
    public var softwareID: UInt8
    public var parameters: [UInt8]

    public init(
        deviceIndex: UInt8,
        featureIndex: UInt8,
        function: UInt8,
        softwareID: UInt8,
        parameters: [UInt8]
    ) {
        self.deviceIndex = deviceIndex
        self.featureIndex = featureIndex
        self.function = function
        self.softwareID = softwareID
        self.parameters = parameters
    }

    /// True when the message needs the 20-byte long report.
    public var requiresLongReport: Bool { parameters.count > 3 }

    public var reportLength: Int { requiresLongReport ? HIDPP.longReportLength : HIDPP.shortReportLength }

    /// Encoded body **without** the leading report ID.
    ///
    /// `forceLong` pads a short request up to the 20-byte report. Some BLE endpoints expose the
    /// long report only — there is no short report to fall back to — so a 6-byte write to
    /// `0x10` simply goes nowhere.
    public func encodedBody(forceLong: Bool = false) -> [UInt8] {
        let payloadCount = (forceLong || requiresLongReport) ? 16 : 3
        var bytes: [UInt8] = [
            deviceIndex,
            featureIndex,
            (function << 4) | (softwareID & 0x0F),
        ]
        bytes.reserveCapacity(3 + payloadCount)
        for i in 0..<payloadCount {
            bytes.append(i < parameters.count ? parameters[i] : 0x00)
        }
        return bytes
    }

    /// Encoded body **with** the leading report ID, as required by `IOHIDDeviceSetReport`
    /// on some transports and by raw `hidraw` style writes.
    public func encodedWithReportID(_ reportID: UInt8, forceLong: Bool = false) -> [UInt8] {
        [reportID] + encodedBody(forceLong: forceLong)
    }

    /// Decodes a report body. The input may or may not include a leading report ID;
    /// `reportID` tells us whether it does.
    public static func decode(body: [UInt8], reportID: UInt8?) -> HIDPPReport? {
        var bytes = body
        if let rid = reportID, bytes.first == rid, bytes.count > 6 {
            bytes.removeFirst()
        }
        guard bytes.count >= 4 else { return nil }
        let deviceIndex = bytes[0]
        // 0x00 and 0xFF are not valid device indexes in a response body.
        guard deviceIndex != 0x00 || bytes.count >= 6 else { return nil }
        let function = (bytes[2] >> 4) & 0x0F
        let softwareID = bytes[2] & 0x0F
        let params = Array(bytes.dropFirst(3))
        return HIDPPReport(
            deviceIndex: deviceIndex,
            featureIndex: bytes[1],
            function: function,
            softwareID: softwareID,
            parameters: params
        )
    }

    /// HID++ 2.0 signals failure with function ID `0x8` instead of the requested one.
    public static let errorFunction: UInt8 = 0x8

    public var isError: Bool { function == HIDPPReport.errorFunction }

    /// Error code, only present on error reports (function `0x8`).
    public var errorCode: HIDPP.ErrorCode? {
        guard isError, let first = parameters.first else { return nil }
        return HIDPP.ErrorCode(rawValue: first)
    }

    /// True only for a successful response carrying no error.
    public var isSuccessResponse: Bool { !isError }

    /// True for an unsolicited device notification.
    ///
    /// HID++ multiplexes notifications and responses on one pipe and separates them by software
    /// ID: requests use 1…15, so a message carrying ID 0 was not asked for by anyone.
    public var isNotification: Bool { softwareID == 0 && !isError }

    /// Return parameters of a successful response, verbatim (no status byte to strip).
    public var returnValues: [UInt8] { isError ? [] : parameters }

    /// Human-readable failure description, for logging and diagnostics.
    public var errorDescription: String? {
        guard isError else { return nil }
        guard let code = errorCode else { return "HID++ error 0x\(String(format: "%02X", parameters.first ?? 0))" }
        return "HID++ error \(code)"
    }

    public var hexDescription: String {
        let body = encodedBody().map { String(format: "%02X", $0) }.joined(separator: " ")
        return "[\(body)]"
    }
}

/// Byte-level helpers used by the feature codecs.
public enum HIDPPBytes {
    public static func u16(_ bytes: [UInt8], _ offset: Int) -> UInt16? {
        guard bytes.count >= offset + 2 else { return nil }
        return UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
    }

    public static func i16(_ bytes: [UInt8], _ offset: Int) -> Int16? {
        guard let v = u16(bytes, offset) else { return nil }
        return Int16(bitPattern: v)
    }

    public static func be16(_ value: UInt16) -> [UInt8] {
        [UInt8(value >> 8), UInt8(value & 0xFF)]
    }
}
