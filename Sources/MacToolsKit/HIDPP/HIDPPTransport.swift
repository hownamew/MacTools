import Foundation
import IOKit
import IOKit.hid

public enum HIDPPTransportError: Error, CustomStringConvertible {
    case deviceOpenFailed(IOReturn)
    case writeFailed(IOReturn)
    case noResponse(featureIndex: UInt8, function: UInt8)
    case unexpectedClose
    case unsupported

    public var description: String {
        switch self {
        case .deviceOpenFailed(let r): return "IOHIDDeviceOpen failed (0x\(String(r, radix: 16)))"
        case .writeFailed(let r): return "IOHIDDeviceSetReport failed (0x\(String(r, radix: 16)))"
        case .noResponse(let f, let fn): return "no response for feature 0x\(String(f, radix: 16)) function \(fn)"
        case .unexpectedClose: return "device closed unexpectedly"
        case .unsupported: return "unsupported"
        }
    }
}

/// Wire-level tuning knobs. Defaults target the Logi Bolt / direct HID++ convention,
/// but every value is discoverable at runtime because BLE endpoints vary.
public struct HIDPPWireFormat: Sendable, Equatable {
    public var shortReportID: UInt8
    public var longReportID: UInt8
    /// Whether `IOHIDDeviceSetReport` expects the report ID inside the buffer.
    public var includeReportIDInBuffer: Bool
    /// Always encode the 20-byte long report, even for requests whose payload would fit short.
    ///
    /// Needed on BLE endpoints that declare only the long report: a short write is addressed to a
    /// report ID that does not exist there and is silently dropped.
    public var forceLongReport: Bool
    /// Which HID report type carries HID++ on this endpoint.
    public var reportType: IOHIDReportType
    /// Whether to seize the device exclusively when opening.
    public var seizeDevice: Bool

    public init(
        shortReportID: UInt8 = HIDPP.ReportID.short,
        longReportID: UInt8 = HIDPP.ReportID.long,
        includeReportIDInBuffer: Bool = false,
        forceLongReport: Bool = false,
        reportType: IOHIDReportType = kIOHIDReportTypeOutput,
        seizeDevice: Bool = false
    ) {
        self.shortReportID = shortReportID
        self.longReportID = longReportID
        self.includeReportIDInBuffer = includeReportIDInBuffer
        self.forceLongReport = forceLongReport
        self.reportType = reportType
        self.seizeDevice = seizeDevice
    }

    public static let bolt = HIDPPWireFormat()

    public static let bluetoothCandidates: [HIDPPWireFormat] = [
        HIDPPWireFormat(shortReportID: 0x10, longReportID: 0x11, includeReportIDInBuffer: false),
        HIDPPWireFormat(shortReportID: 0x10, longReportID: 0x11, includeReportIDInBuffer: true),
        HIDPPWireFormat(shortReportID: 0x20, longReportID: 0x21, includeReportIDInBuffer: false),
        HIDPPWireFormat(shortReportID: 0x20, longReportID: 0x21, includeReportIDInBuffer: true),
        HIDPPWireFormat(shortReportID: 0x10, longReportID: 0x11, includeReportIDInBuffer: true, reportType: kIOHIDReportTypeFeature),
        HIDPPWireFormat(shortReportID: 0x20, longReportID: 0x21, includeReportIDInBuffer: true, reportType: kIOHIDReportTypeFeature),
    ]
}

/// A candidate HID++ endpoint discovered in the HID tree.
public struct HIDPPInterface {
    public let device: IOHIDDevice
    public let usagePage: Int
    public let usage: Int
    public let product: String
    public let manufacturer: String
    public let transport: String
    public let vendorID: Int
    public let productID: Int
    public let locationID: Int
    public let maxOutputReportSize: Int

    public var summary: String {
        "\(product) [\(transport)] page=0x\(String(usagePage, radix: 16)) usage=0x\(String(usage, radix: 16)) vid=0x\(String(vendorID, radix: 16)) pid=0x\(String(productID, radix: 16))"
    }
}

/// Synchronous HID++ 2.0 transport over a single `IOHIDDevice` endpoint.
///
/// Responses arrive asynchronously as HID input reports, so a dedicated run-loop
/// thread pumps the device and hands decoded reports to a condition-guarded inbox.
public final class HIDPPTransport {
    public let interface: HIDPPInterface
    public var wire: HIDPPWireFormat
    public let deviceIndex: UInt8

    private let condition = NSCondition()
    private var inbox: [HIDPPReport] = []
    private var rawInbox: [[UInt8]] = []
    private var nextSoftwareID: UInt8 = 1
    private var runLoop: CFRunLoop?
    private var thread: Thread?
    private var isOpen = false
    private let verbose: Bool

    /// Called on the pump thread for every unsolicited notification.
    ///
    /// The callback runs on the run-loop thread that owns the device, so it must not start a
    /// synchronous HID++ request — doing so would deadlock the pipe that delivers the answer.
    /// Handlers that need to talk back to the device enqueue the work on another queue.
    public var notificationHandler: ((HIDPPReport) -> Void)?

    private var inputBuffer: UnsafeMutablePointer<UInt8>?
    private let inputBufferSize = 256
    /// Signalled when the pump thread has stopped and unscheduled the device.
    private var pumpDone: DispatchSemaphore?

    public init(interface: HIDPPInterface, wire: HIDPPWireFormat = .bolt, deviceIndex: UInt8 = HIDPP.directDeviceIndex, verbose: Bool = false) {
        self.interface = interface
        self.wire = wire
        self.deviceIndex = deviceIndex
        self.verbose = verbose
    }

    deinit { close() }

    // MARK: - Lifecycle

    public func open() throws {
        let options = IOOptionBits(wire.seizeDevice ? kIOHIDOptionsTypeSeizeDevice : kIOHIDOptionsTypeNone)
        let result = IOHIDDeviceOpen(interface.device, options)
        guard result == kIOReturnSuccess else {
            throw HIDPPTransportError.deviceOpenFailed(result)
        }

        let context = Unmanaged.passUnretained(self).toOpaque()
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: inputBufferSize)
        buffer.initialize(repeating: 0, count: inputBufferSize)
        inputBuffer = buffer

        IOHIDDeviceRegisterInputReportCallback(
            interface.device,
            buffer,
            CFIndex(inputBufferSize),
            { context, _, _, _, reportID, report, reportLength in
                guard let context else { return }
                let transport = Unmanaged<HIDPPTransport>.fromOpaque(context).takeUnretainedValue()
                let bytes = Array(UnsafeBufferPointer(start: report, count: reportLength))
                transport.ingest(bytes: bytes, reportID: UInt8(truncatingIfNeeded: reportID))
            },
            context
        )

        isOpen = true
        startPumpThread()
    }

    public func close() {
        guard isOpen else { return }
        isOpen = false

        // The run loop has to be stopped and *joined* before the device is closed and the input
        // buffer freed. An input report callback can be in flight on the pump thread, and it
        // dereferences both — freeing them first is a use-after-free.
        if let rl = runLoop { CFRunLoopStop(rl) }
        thread?.cancel()
        _ = pumpDone?.wait(timeout: .now() + 2)
        pumpDone = nil

        // The callback registration outlives `IOHIDDeviceClose`, so it has to be removed
        // explicitly. Leaving it registered leaves a C function pointer holding an unretained
        // `self`; if this transport is deallocated, the next input report jumps into freed memory.
        if let buffer = inputBuffer {
            IOHIDDeviceRegisterInputReportCallback(interface.device, buffer, CFIndex(inputBufferSize), nil, nil)
        }

        IOHIDDeviceClose(interface.device, IOOptionBits(kIOHIDOptionsTypeNone))
        inputBuffer?.deinitialize(count: inputBufferSize)
        inputBuffer?.deallocate()
        inputBuffer = nil
        thread = nil
        runLoop = nil
    }

    private func startPumpThread() {
        let done = DispatchSemaphore(value: 0)
        let ready = DispatchSemaphore(value: 0)
        pumpDone = done

        let t = Thread { [weak self] in
            defer { done.signal() }
            guard let self, let rl = CFRunLoopGetCurrent() else {
                ready.signal()
                return
            }
            self.runLoop = rl
            IOHIDDeviceScheduleWithRunLoop(self.interface.device, rl, CFRunLoopMode.defaultMode.rawValue)
            ready.signal()

            while self.isOpen && !Thread.current.isCancelled {
                CFRunLoopRunInMode(.defaultMode, 0.05, false)
            }
            IOHIDDeviceUnscheduleFromRunLoop(self.interface.device, rl, CFRunLoopMode.defaultMode.rawValue)
        }
        t.name = "MacTools.HIDPP.pump"
        t.qualityOfService = QualityOfService.userInitiated
        thread = t
        t.start()
        // `open()` must not return before the pump thread owns the run loop, otherwise a send
        // issued immediately afterwards can find a device that is not yet scheduled.
        ready.wait()
    }

    // MARK: - Ingest

    fileprivate func ingest(bytes: [UInt8], reportID: UInt8) {
        guard isOpen else { return }
        if verbose {
            let hex = bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
            print("[hid-in] rid=0x\(String(format: "%02X", reportID)) len=\(bytes.count) :: \(hex)")
        }
        condition.lock()
        rawInbox.append([reportID] + bytes)
        if rawInbox.count > 256 { rawInbox.removeFirst(rawInbox.count - 256) }
        condition.unlock()

        if let report = HIDPPReport.decode(body: bytes, reportID: reportID) {
            condition.lock()
            inbox.append(report)
            if inbox.count > 256 { inbox.removeFirst(inbox.count - 256) }
            condition.broadcast()
            condition.unlock()

            // Delivered after the lock is released: a handler that ends up waiting on the
            // inbox would otherwise deadlock the thread that fills it.
            if report.isNotification {
                notificationHandler?(report)
            }
        }
    }

    // MARK: - Send / receive

    @discardableResult
    public func send(_ report: HIDPPReport, timeout: TimeInterval = 0.6) throws -> HIDPPReport? {
        let useLong = wire.forceLongReport || report.requiresLongReport
        let rid = useLong ? wire.longReportID : wire.shortReportID
        var buffer = wire.includeReportIDInBuffer
            ? report.encodedWithReportID(rid, forceLong: useLong)
            : report.encodedBody(forceLong: useLong)

        if verbose {
            let hex = buffer.map { String(format: "%02X", $0) }.joined(separator: " ")
            print("[hid-out] rid=0x\(String(format: "%02X", rid)) :: \(hex)")
        }

        let length = buffer.count
        let result = buffer.withUnsafeMutableBufferPointer { ptr -> IOReturn in
            IOHIDDeviceSetReport(interface.device, wire.reportType, CFIndex(rid), ptr.baseAddress!, length)
        }
        guard result == kIOReturnSuccess else { throw HIDPPTransportError.writeFailed(result) }

        // Note: function 0 is a legitimate request function (e.g. FEATURE_SET.getCount),
        // so every request waits for its response. Unsolicited notifications are
        // separated by software ID, which the device selects independently.
        return try waitForResponse(
            featureIndex: report.featureIndex,
            function: report.function,
            softwareID: report.softwareID,
            timeout: timeout
        )
    }

    public func nextSoftwareIDValue() -> UInt8 {
        condition.lock()
        defer { condition.unlock() }
        let v = nextSoftwareID
        nextSoftwareID = (nextSoftwareID % 0x0F) + 1
        return v
    }

    private func waitForResponse(featureIndex: UInt8, function: UInt8, softwareID: UInt8, timeout: TimeInterval) throws -> HIDPPReport? {
        let deadline = Date().addingTimeInterval(timeout)
        condition.lock()
        defer { condition.unlock() }
        while true {
            if let idx = inbox.firstIndex(where: {
                $0.featureIndex == featureIndex
                    && $0.function == function
                    && $0.softwareID == softwareID
            }) {
                return inbox.remove(at: idx)
            }
            if !condition.wait(until: deadline) { return nil }
            if Date() > deadline { return nil }
        }
    }

    public func snapshotRawInbox() -> [[UInt8]] {
        condition.lock()
        defer { condition.unlock() }
        return rawInbox
    }

    public func clearInboxes() {
        condition.lock()
        defer { condition.unlock() }
        inbox.removeAll()
        rawInbox.removeAll()
    }
}

// MARK: - Discovery

public enum HIDPPDiscovery {
    /// Enumerates every HID endpoint that could plausibly carry HID++.
    public static func interfaces(matchingLogitechOnly: Bool = true) -> [HIDPPInterface] {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(manager, nil)
        guard IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess,
              let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>
        else {
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            return []
        }
        defer { IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone)) }

        var out: [HIDPPInterface] = []
        for device in devices {
            let vid = intProp(device, kIOHIDVendorIDKey) ?? -1
            if matchingLogitechOnly && vid != HIDPP.logitechVendorID { continue }

            let pairs = usagePairs(device)
            for pair in pairs where pair.page == HIDPP.VendorUsagePage.logitech || pair.page == HIDPP.VendorUsagePage.logitechAlt {
                out.append(
                    HIDPPInterface(
                        device: device,
                        usagePage: pair.page,
                        usage: pair.usage,
                        product: stringProp(device, kIOHIDProductKey) ?? "?",
                        manufacturer: stringProp(device, kIOHIDManufacturerKey) ?? "?",
                        transport: stringProp(device, kIOHIDTransportKey) ?? "?",
                        vendorID: vid,
                        productID: intProp(device, kIOHIDProductIDKey) ?? -1,
                        locationID: intProp(device, kIOHIDLocationIDKey) ?? -1,
                        maxOutputReportSize: intProp(device, kIOHIDMaxOutputReportSizeKey) ?? 0
                    )
                )
            }
        }
        return out
    }

    /// Flat dump of all HID devices, for diagnostics when discovery comes up empty.
    public static func describeAllDevices() -> [String] {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(manager, nil)
        guard IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess,
              let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>
        else {
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            return ["<failed to open IOHIDManager>"]
        }
        defer { IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone)) }

        return devices.map { device in
            let vid = intProp(device, kIOHIDVendorIDKey) ?? -1
            let pid = intProp(device, kIOHIDProductIDKey) ?? -1
            let name = stringProp(device, kIOHIDProductKey) ?? "?"
            let transport = stringProp(device, kIOHIDTransportKey) ?? "?"
            let pairs = usagePairs(device)
                .map { "0x\(String($0.page, radix: 16))/0x\(String($0.usage, radix: 16))" }
                .joined(separator: " ")
            return "vid=0x\(String(vid, radix: 16)) pid=0x\(String(pid, radix: 16)) transport=\(transport) name=\(name) pairs=[\(pairs)]"
        }.sorted()
    }

    struct UsagePair { let page: Int; let usage: Int }

    static func usagePairs(_ device: IOHIDDevice) -> [UsagePair] {
        guard let raw = IOHIDDeviceGetProperty(device, kIOHIDDeviceUsagePairsKey as CFString) as? [[String: Any]] else {
            return []
        }
        return raw.map {
            UsagePair(
                page: ($0[kIOHIDDeviceUsagePageKey] as? NSNumber)?.intValue ?? -1,
                usage: ($0[kIOHIDDeviceUsageKey] as? NSNumber)?.intValue ?? -1
            )
        }
    }

    static func intProp(_ device: IOHIDDevice, _ key: String) -> Int? {
        (IOHIDDeviceGetProperty(device, key as CFString) as? NSNumber)?.intValue
    }

    static func stringProp(_ device: IOHIDDevice, _ key: String) -> String? {
        IOHIDDeviceGetProperty(device, key as CFString) as? String
    }
}
