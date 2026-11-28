import Foundation

/// Identity and capability flags of one reprogrammable control (`0x1B04`).
public struct ReprogControlInfo: Sendable, Equatable {
    public let cid: UInt16
    public let taskID: UInt16
    /// Combined capability bitfield: byte 4 is the low half, byte 8 the high half.
    public let flags: UInt16

    /// The control can be temporarily diverted to HID++ events (bit 5).
    public var isDivertable: Bool { flags & 0x0020 != 0 }
    /// The control can stream raw XY while held (bit 8).
    public var supportsRawXY: Bool { flags & 0x0100 != 0 }
}

/// One decoded unsolicited `0x1B04` event.
public enum ReprogControlEvent: Sendable, Equatable {
    /// Function 0: the (up to four) control IDs currently held. A zero slot is unused.
    case buttons([UInt16])
    /// Function 1: signed raw movement while a raw-XY control is held. `+dx` is right, `+dy` down.
    case rawXY(dx: Int16, dy: Int16)
}

/// `REPROG_CONTROLS_V4` (feature `0x1B04`): temporary control diversion and raw-XY reporting.
///
/// Arming a control here is what makes a native button disappear from the OS and arrive as a
/// HID++ event instead. Diversion is deliberately never persisted: the device forgets it on a
/// power cycle and this app restores it on the way out.
public final class ReprogControlsV4 {
    /// Control ID of the dedicated MX gesture button.
    public static let gestureCID: UInt16 = 0x00C3
    /// "DPI / ModeShift" button family; whichever the device exposes.
    public static let modeShiftCIDs: [UInt16] = [0x00C4, 0x00ED, 0x00FD]

    public let device: HIDPPDevice
    public let featureIndex: UInt8

    public init(device: HIDPPDevice, featureIndex: UInt8) {
        self.device = device
        self.featureIndex = featureIndex
    }

    // MARK: - Requests

    /// Number of reprogrammable controls (`function 0`).
    public func getCount(timeout: TimeInterval = 0.8) -> Int? {
        guard let values = try? device.call(
            featureIndex: featureIndex,
            function: 0x00,
            parameters: [0x00, 0x00, 0x00],
            timeout: timeout
        ), let count = values.first else {
            return nil
        }
        return Int(count)
    }

    /// Identity and capabilities of the control at `index` (`function 1`, long request).
    public func getControlInfo(index: UInt8, timeout: TimeInterval = 0.8) -> ReprogControlInfo? {
        var parameters = [UInt8](repeating: 0x00, count: 16)
        parameters[0] = index

        guard let values = try? device.call(
            featureIndex: featureIndex,
            function: 0x01,
            parameters: parameters,
            timeout: timeout
        ), values.count >= 9,
              let cid = HIDPPBytes.u16(values, 0),
              let task = HIDPPBytes.u16(values, 2)
        else {
            return nil
        }

        let flags = UInt16(values[4]) | UInt16(values[8]) << 8
        return ReprogControlInfo(cid: cid, taskID: task, flags: flags)
    }

    /// Enables or disables diversion (and raw-XY) for one control (`function 3`, long request).
    ///
    /// Bits are written as value/valid pairs, so passing `nil` leaves that setting untouched.
    /// Persistence is always left off: a diversion must not survive the app that installed it.
    @discardableResult
    public func setReporting(
        cid: UInt16,
        diverted: Bool?,
        rawXY: Bool?,
        timeout: TimeInterval = 0.8
    ) -> Bool {
        var parameters = [UInt8](repeating: 0x00, count: 16)
        parameters[0] = UInt8(cid >> 8)
        parameters[1] = UInt8(cid & 0xFF)

        var bits: UInt8 = 0
        if let diverted {
            bits |= 0x02 // divert valid
            if diverted { bits |= 0x01 }
        }
        if let rawXY {
            bits |= 0x20 // raw XY valid
            if rawXY { bits |= 0x10 }
        }
        parameters[2] = bits

        guard let values = try? device.call(
            featureIndex: featureIndex,
            function: 0x03,
            parameters: parameters,
            timeout: timeout
        ) else {
            return false
        }
        // A successful setCidReporting echoes the new reporting block; an error returns nothing.
        return !values.isEmpty
    }

    // MARK: - Events

    /// Decodes a notification belonging to this feature, or `nil` for anything else.
    public func decode(_ report: HIDPPReport) -> ReprogControlEvent? {
        guard report.isNotification, report.featureIndex == featureIndex else { return nil }

        switch report.function {
        case 0x00:
            var cids: [UInt16] = []
            var cursor = 0
            while cursor + 1 < report.parameters.count {
                let cid = UInt16(report.parameters[cursor]) << 8 | UInt16(report.parameters[cursor + 1])
                if cid != 0 { cids.append(cid) }
                cursor += 2
            }
            return .buttons(cids)

        case 0x01:
            guard let dx = HIDPPBytes.i16(report.parameters, 0),
                  let dy = HIDPPBytes.i16(report.parameters, 2)
            else { return nil }
            return .rawXY(dx: dx, dy: dy)

        default:
            return nil
        }
    }
}
