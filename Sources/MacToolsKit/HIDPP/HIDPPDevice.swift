import Foundation

/// One entry of the device's resolved feature table.
public struct HIDPPFeatureDescriptor: Sendable, Equatable {
    /// Runtime index (0x00 is always ROOT).
    public let index: UInt8
    /// The 16-bit feature identifier.
    public let id: UInt16
    /// Feature flags byte as reported by the device (`FEATURE_SET.getFeatureId` byte 2).
    public let flags: UInt8
    /// Feature version as reported by the device (`FEATURE_SET.getFeatureId` byte 3).
    public let version: UInt8

    public var knownID: HIDPPFeatureID? { HIDPPFeatureID(rawValue: id) }

    /// Prefer our own table; fall back to the raw identifier so unknown features stay visible.
    public var label: String {
        if let known = knownID?.displayName { return known }
        return String(format: "UNKNOWN(0x%04X)", id)
    }

    public var summary: String {
        String(format: "[%02X] 0x%04X %@ v%u flags=0x%02X", index, id, label, version, flags)
    }
}

/// A logical HID++ device: owns a transport and the resolved feature table.
///
/// Discovered feature indices are cached, so feature access is O(1) after bootstrap.
public final class HIDPPDevice {
    public let transport: HIDPPTransport
    public private(set) var featureTable: [HIDPPFeatureDescriptor] = []

    private var indexByFeatureID: [UInt16: UInt8] = [:]
    private var descriptorByIndex: [UInt8: HIDPPFeatureDescriptor] = [:]

    public init(transport: HIDPPTransport) {
        self.transport = transport
    }

    public var deviceIndex: UInt8 { transport.deviceIndex }

    // MARK: - Bootstrap

    /// Walks ROOT -> FEATURE_SET to build the full feature table.
    ///
    /// `FEATURE_SET.getCount` excludes ROOT, so the reachable index range is
    /// `0...count`. `FEATURE_SET.getFeatureId(i)` already returns id + flags +
    /// version, which means no `FEATURE_INFO` round-trip is required.
    @discardableResult
    public func bootstrap(timeout: TimeInterval = 0.6) throws -> [HIDPPFeatureDescriptor] {
        let rootIndex = try resolveRootFeatureIndex(
            of: .featureSet,
            timeout: timeout,
            missing: .unsupported
        )

        guard let countValues = try call(featureIndex: rootIndex, function: HIDPPFeatureSetFunction.getCount, timeout: timeout),
              let highestIndex = countValues.first
        else {
            throw HIDPPTransportError.unsupported
        }

        var table: [HIDPPFeatureDescriptor] = []
        var byID: [UInt16: UInt8] = [:]
        var byIndex: [UInt8: HIDPPFeatureDescriptor] = [:]

        // ROOT is index 0 and is never listed by the device, so seed it manually.
        let rootDescriptor = HIDPPFeatureDescriptor(index: 0, id: HIDPPFeatureID.root.rawValue, flags: 0, version: 0)
        table.append(rootDescriptor)
        byID[HIDPPFeatureID.root.rawValue] = 0
        byIndex[0] = rootDescriptor

        for index in 1...highestIndex {
            guard let values = try call(featureIndex: rootIndex, function: HIDPPFeatureSetFunction.getFeatureID, parameters: [index], timeout: timeout),
                  values.count >= 2
            else { continue }

            let id = UInt16(values[0]) << 8 | UInt16(values[1])
            // An all-zero id marks a hole in the index space; skip it.
            guard id != 0x0000 else { continue }

            let descriptor = HIDPPFeatureDescriptor(
                index: index,
                id: id,
                flags: values.count > 2 ? values[2] : 0,
                version: values.count > 3 ? values[3] : 0
            )
            table.append(descriptor)
            byID[id] = index
            byIndex[index] = descriptor
        }

        featureTable = table
        indexByFeatureID = byID
        descriptorByIndex = byIndex
        return table
    }

    /// `ROOT.getFeature(featureID)` -> `[featureIndex, flags, version, ...]`.
    private func resolveRootFeatureIndex(of id: HIDPPFeatureID, timeout: TimeInterval, missing: HIDPPTransportError) throws -> UInt8 {
        guard let values = try call(
            featureIndex: HIDPPFeatureRootIndex,
            function: HIDPPFeatureRootFunction.getFeature,
            parameters: HIDPPBytes.be16(id.rawValue),
            timeout: timeout
        ), let index = values.first, index != 0x00
        else {
            throw missing
        }
        return index
    }

    // MARK: - Feature access

    public func featureIndex(_ id: HIDPPFeatureID) -> UInt8? {
        if let cached = indexByFeatureID[id.rawValue] { return cached }
        // BLE mice routinely take longer than the old 0.4 s window to answer a ROOT lookup, and a
        // timeout here is indistinguishable from "feature absent" to callers.
        guard let resolved = try? resolveRootFeatureIndex(of: id, timeout: 1.2, missing: .unsupported)
        else { return nil }
        indexByFeatureID[id.rawValue] = resolved
        return resolved
    }

    public func descriptor(_ id: HIDPPFeatureID) -> HIDPPFeatureDescriptor? {
        guard let index = featureIndex(id) else { return nil }
        return descriptorByIndex[index]
    }

    public func has(_ id: HIDPPFeatureID) -> Bool { featureIndex(id) != nil }

    public func version(of id: HIDPPFeatureID) -> UInt8? { descriptor(id)?.version }

    // MARK: - Calling

    /// Sends a feature request and returns the response's return parameters.
    ///
    /// Returns `nil` when the feature is absent, the device reports an error via
    /// function `0x8`, or no answer arrives before `timeout`.
    @discardableResult
    public func call(
        featureIndex: UInt8,
        function: UInt8,
        parameters: [UInt8] = [],
        timeout: TimeInterval = 0.6
    ) throws -> [UInt8]? {
        let report = HIDPPReport(
            deviceIndex: transport.deviceIndex,
            featureIndex: featureIndex,
            function: function,
            softwareID: transport.nextSoftwareIDValue(),
            parameters: parameters
        )
        guard let response = try transport.send(report, timeout: timeout) else { return nil }
        return response.returnValues
    }

    @discardableResult
    public func call(
        _ id: HIDPPFeatureID,
        function: UInt8,
        parameters: [UInt8] = [],
        timeout: TimeInterval = 0.6
    ) throws -> [UInt8]? {
        guard let index = featureIndex(id) else { return nil }
        return try call(featureIndex: index, function: function, parameters: parameters, timeout: timeout)
    }
}

/// ROOT always lives at feature index 0.
let HIDPPFeatureRootIndex: UInt8 = 0x00

enum HIDPPFeatureRootFunction {
    /// `getFeature(featureID: UInt16)` -> `[featureIndex, flags, version, ...]`
    static let getFeature: UInt8 = 0x0
    /// `ping()` -> echo of the payload.
    static let ping: UInt8 = 0x1
}

enum HIDPPFeatureSetFunction {
    /// `getCount()` -> `[highestIndex]` (ROOT excluded).
    static let getCount: UInt8 = 0x0
    /// `getFeatureId(index)` -> `[idHigh, idLow, flags, version]`.
    static let getFeatureID: UInt8 = 0x1
}
