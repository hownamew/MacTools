import Foundation
import IOKit.hid
import MacToolsKit
import Observation

/// Scroll-wheel ratchet state as reported by `SMART_SHIFT_ENHANCED`.
///
/// The raw values are the wire values: 1 is frictionless free-spin, 2 is the clicky ratchet.
enum WheelMode: Int, Hashable {
    case freespin = 1
    case ratchet = 2

    var label: String {
        switch self {
        case .freespin: return "自由滚动"
        case .ratchet: return "棘轮"
        }
    }
}

/// Live state of the HID++ device layer.
///
/// The probe opens the vendor HID endpoint, negotiates the wire format, walks the `FEATURE_SET`
/// table and reads the battery. Every step is recorded in `log`, so a failure names the step that
/// failed instead of only reporting that the device is unreachable.
///
/// A probe alone cannot keep the state honest: a mouse that is switched off, unplugged or dropped
/// from Bluetooth stays "connected" forever. The removal callback of a matching `IOHIDManager`
/// catches an endpoint leaving the HID tree, and a small heartbeat re-checks the device so a
/// powered-off mouse is reported as unavailable.
///
/// The device is opened with `kIOHIDOptionsTypeNone`, never seizing it, so probing does not take
/// the mouse away from the system.
@Observable
final class DeviceService {
    enum Phase: Equatable {
        case idle
        case probing
        case connected
        case unavailable
    }

    private(set) var phase: Phase = .idle
    private(set) var productName: String?
    private(set) var transportName: String?
    private(set) var batteryPercent: Int?
    private(set) var isCharging = false
    private(set) var dpi: Int?
    private(set) var dpiList: [Int] = []
    private(set) var wheelMode: WheelMode?
    private(set) var autoDisengage: Int?
    private(set) var log: [String] = []

    /// Retained so the layer keeps a working endpoint once the probe has succeeded.
    @ObservationIgnored private var device: HIDPPDevice?
    @ObservationIgnored private var isProbing = false
    /// True while a wheel write is queued or in flight. Reads are held back so a stale read
    /// cannot overwrite the mode the user just picked.
    @ObservationIgnored private var isWritingWheel = false
    @ObservationIgnored private let queue = DispatchQueue(label: "MacTools.device.probe", qos: .userInitiated)
    private static let queueKey = DispatchSpecificKey<Void>()

    /// Connection monitoring. The timer runs on the main queue; the flag keeps one heartbeat in
    /// flight at a time, and the two IDs identify the endpoint the probe actually opened.
    @ObservationIgnored private var healthTimer: DispatchSourceTimer?
    @ObservationIgnored private var removalMonitor: IOHIDManager?
    @ObservationIgnored private var healthFailures = 0
    @ObservationIgnored private var isCheckingHealth = false
    @ObservationIgnored private var idleChecks = 0
    @ObservationIgnored private var connectedLocationID = -1
    @ObservationIgnored private var connectedProductID = -1

    /// Diversion state for the control session. Written on the probe queue, read by the pump
    /// thread, reset from `apply` on the main queue — `@ObservationIgnored` because none of it is
    /// UI state.
    @ObservationIgnored private var armedReprog: ReprogControlsV4?
    @ObservationIgnored private var armedDiversions: [(cid: UInt16, rawXY: Bool)] = []
    @ObservationIgnored private var armedModeShiftCID: UInt16?
    @ObservationIgnored private var isGestureHeld = false
    @ObservationIgnored private var isModeShiftHeld = false

    /// Turns the diverted gesture button's raw stream into one action per hold.
    @ObservationIgnored private lazy var gestureRecognizer: GestureRecognizer = {
        let recognizer = GestureRecognizer()
        recognizer.onGesture = { [weak self] direction in
            DispatchQueue.main.async {
                self?.onGesture?(direction)
            }
        }
        return recognizer
    }()

    /// Called on the main queue when the gesture button completes a click or swipe.
    @ObservationIgnored var onGesture: ((GestureDirection) -> Void)?

    /// Called on the main queue on the physical press of the mode-shift button.
    @ObservationIgnored var onModeShiftPress: (() -> Void)?

    /// Called on the main queue whenever a probe finishes with a named device, so dependent
    /// services (the artwork cache) can follow the connection instead of polling for it.
    @ObservationIgnored var onDeviceConnected: ((String) -> Void)?

    init() {
        queue.setSpecific(key: Self.queueKey, value: ())
        startConnectionMonitoring()
    }

    deinit {
        healthTimer?.cancel()
        if let removalMonitor {
            IOHIDManagerUnscheduleFromRunLoop(removalMonitor, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            IOHIDManagerClose(removalMonitor, IOOptionBits(kIOHIDOptionsTypeNone))
        }
    }

    // MARK: - Connection monitoring

    /// Starts the two independent loss detectors.
    ///
    /// The removal monitor reacts the moment the endpoint disappears (receiver unplugged,
    /// Bluetooth link dropped). A USB receiver, however, stays in the HID tree after the paired
    /// mouse is switched off, so a heartbeat re-checks the device and declares it lost only after
    /// several consecutive misses, which avoids flapping while the mouse is asleep.
    private func startConnectionMonitoring() {
        installRemovalMonitor()

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 8, repeating: 8)
        timer.setEventHandler { [weak self] in
            self?.checkConnectionHealth()
        }
        healthTimer = timer
        timer.resume()
    }

    private func installRemovalMonitor() {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matching = [kIOHIDVendorIDKey as String: HIDPP.logitechVendorID] as CFDictionary
        IOHIDManagerSetDeviceMatching(manager, matching)

        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, device in
            guard let context else { return }
            let service = Unmanaged<DeviceService>.fromOpaque(context).takeUnretainedValue()
            let locationID = (IOHIDDeviceGetProperty(device, kIOHIDLocationIDKey as CFString) as? NSNumber)?.intValue ?? -1
            let productID = (IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? NSNumber)?.intValue ?? -1
            DispatchQueue.main.async {
                service.deviceWasRemoved(locationID: locationID, productID: productID)
            }
        }, Unmanaged.passUnretained(self).toOpaque())

        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        guard IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess else {
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            return
        }
        removalMonitor = manager
    }

    /// Handles an endpoint leaving the HID tree. Runs on the main queue.
    private func deviceWasRemoved(locationID: Int, productID: Int) {
        guard phase == .connected else { return }
        let matches = connectedLocationID > 0
            ? locationID == connectedLocationID
            : productID == connectedProductID
        guard matches else { return }
        markLost("设备端点已移除")
    }

    /// One heartbeat tick.
    ///
    /// While connected, a ROOT ping tells whether the device still answers. While unavailable, a
    /// cheap reachability check runs every few ticks so a reconnected mouse is picked up without
    /// flipping the pane through "probing" on every poll.
    private func checkConnectionHealth() {
        guard !isProbing, !isCheckingHealth else { return }

        switch phase {
        case .connected:
            guard let device else { return }
            isCheckingHealth = true
            queue.async { [weak self] in
                let alive = (try? device.call(
                    featureIndex: 0x00,
                    function: 0x01,
                    parameters: [0x00, 0x00, 0x00],
                    timeout: 0.8
                )) != nil
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.isCheckingHealth = false
                    guard self.phase == .connected else { return }
                    if alive {
                        self.healthFailures = 0
                    } else {
                        self.healthFailures += 1
                        if self.healthFailures >= 3 {
                            self.markLost("连续 \(self.healthFailures) 次心跳无响应")
                        }
                    }
                }
            }

        case .idle, .unavailable:
            idleChecks += 1
            guard idleChecks % 3 == 0 else { return }
            isCheckingHealth = true
            queue.async { [weak self] in
                let reachable = Self.hasReachableEndpoint()
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.isCheckingHealth = false
                    guard self.phase == .idle || self.phase == .unavailable else { return }
                    if reachable { self.probe() }
                }
            }

        case .probing:
            break
        }
    }

    /// Clears every piece of state that only a live device can provide, keeping the product name
    /// so the pane and the artwork still name the mouse the user owns.
    private func markLost(_ reason: String) {
        guard phase == .connected || phase == .probing else { return }
        let lostDevice = device
        device = nil
        phase = .unavailable
        batteryPercent = nil
        isCharging = false
        dpi = nil
        dpiList = []
        wheelMode = nil
        autoDisengage = nil
        transportName = nil
        healthFailures = 0
        connectedLocationID = -1
        connectedProductID = -1
        armedReprog = nil
        armedDiversions = []
        armedModeShiftCID = nil
        isGestureHeld = false
        isModeShiftHeld = false
        log.append("  ✗ 设备失联：\(reason)")

        if let lostDevice {
            queue.async {
                lostDevice.transport.notificationHandler = nil
                lostDevice.transport.close()
            }
        }
    }

    /// Opens the discovered endpoint just far enough to prove something answers a ROOT ping.
    /// Runs on the probe queue, so it never overlaps a real probe.
    private static func hasReachableEndpoint() -> Bool {
        for candidate in HIDPPDiscovery.interfaces(matchingLogitechOnly: true).prefix(2) {
            let transport = HIDPPTransport(interface: candidate, wire: .bolt)
            guard (try? transport.open()) != nil else { continue }

            let reports = describeReports(of: candidate)
            for wire in candidateWires(for: reports.reportIDs).prefix(4) {
                transport.wire = wire
                transport.clearInboxes()
                let request = HIDPPReport(
                    deviceIndex: transport.deviceIndex,
                    featureIndex: 0x00,
                    function: 0x01,
                    softwareID: transport.nextSoftwareIDValue(),
                    parameters: [0x00, 0x00, 0x00]
                )
                if (try? transport.send(request, timeout: 0.5)) != nil {
                    transport.close()
                    return true
                }
            }
            transport.close()
        }
        return false
    }

    var isConnected: Bool { phase == .connected }

    /// One-line state for the menu bar panel.
    var summary: String {
        switch phase {
        case .idle, .unavailable: return "设备未连接"
        case .probing: return "正在探测设备…"
        case .connected:
            guard let batteryPercent else { return "已连接" }
            return "已连接 · 电量 \(batteryPercent)%"
        }
    }

    func probe() {
        guard !isProbing else { return }
        isProbing = true
        phase = .probing

        // A new probe replaces the transport. The old endpoint's diverted controls have to be
        // handed back first: leaving them diverted would keep the buttons dead even though the
        // new session never sees their events.
        let previousReprog = armedReprog
        let previousDiversions = armedDiversions
        let previousDevice = device

        queue.async { [self] in
            if let previousReprog {
                for entry in previousDiversions {
                    previousReprog.setReporting(cid: entry.cid, diverted: false, rawXY: entry.rawXY)
                }
            }
            previousDevice?.transport.notificationHandler = nil

            let outcome = Self.runProbe()
            DispatchQueue.main.async {
                self.apply(outcome)
                self.isProbing = false
            }
        }
    }

    private func apply(_ outcome: Outcome) {
        device = outcome.device
        phase = outcome.phase
        productName = outcome.productName
        transportName = outcome.transportName
        batteryPercent = outcome.batteryPercent
        isCharging = outcome.isCharging
        dpi = outcome.dpi
        dpiList = outcome.dpiList
        wheelMode = outcome.wheelMode
        autoDisengage = outcome.autoDisengage
        log = outcome.log

        armedReprog = nil
        armedDiversions = []
        armedModeShiftCID = nil
        isGestureHeld = false
        isModeShiftHeld = false

        if outcome.phase == .connected {
            connectedLocationID = outcome.locationID
            connectedProductID = outcome.productID
            healthFailures = 0
            idleChecks = 0
        } else {
            connectedLocationID = -1
            connectedProductID = -1
            healthFailures = 0
        }

        if outcome.phase == .connected,
           let device = outcome.device,
           let index = outcome.reprogIndex,
           outcome.gestureArmed || outcome.modeShiftArmed {
            let reprog = ReprogControlsV4(device: device, featureIndex: index)
            armedReprog = reprog
            if outcome.gestureArmed, let cid = outcome.gestureCID {
                armedDiversions.append((cid, outcome.gestureRawXY))
            }
            if outcome.modeShiftArmed, let cid = outcome.modeShiftCID {
                armedDiversions.append((cid, false))
                armedModeShiftCID = cid
            }

            // Installed on the transport so events reach the handler the moment the device
            // starts emitting them; the handler itself runs on the pump thread.
            device.transport.notificationHandler = { [weak self] report in
                self?.handle(report)
            }
        }

        if outcome.phase == .connected, let name = outcome.productName {
            onDeviceConnected?(name)
        }
    }

    /// Routes one `REPROG_CONTROLS_V4` notification. Runs on the HID++ pump thread.
    private func handle(_ report: HIDPPReport) {
        guard let reprog = armedReprog, let event = reprog.decode(report) else { return }

        switch event {
        case .buttons(let cids):
            let gestureHeld = cids.contains(ReprogControlsV4.gestureCID)
            if gestureHeld, !isGestureHeld {
                gestureRecognizer.press()
            } else if !gestureHeld, isGestureHeld {
                gestureRecognizer.release()
            }
            isGestureHeld = gestureHeld

            if let modeShift = armedModeShiftCID {
                let held = cids.contains(modeShift)
                if held, !isModeShiftHeld {
                    DispatchQueue.main.async { [weak self] in
                        self?.onModeShiftPress?()
                    }
                }
                isModeShiftHeld = held
            }

        case .rawXY(let dx, let dy):
            gestureRecognizer.rawXY(dx: dx, dy: dy)
        }
    }

    /// Restores every diverted control synchronously. Called from the app's termination hook so
    /// the buttons work natively again as soon as MacTools quits.
    func restoreDiversionsSynchronously() {
        let work = { [self] in
            guard let reprog = armedReprog else { return }
            for entry in armedDiversions {
                reprog.setReporting(cid: entry.cid, diverted: false, rawXY: entry.rawXY)
            }
            armedReprog = nil
            armedDiversions = []
            armedModeShiftCID = nil
        }
        if DispatchQueue.getSpecific(key: Self.queueKey) != nil {
            work()
        } else {
            queue.sync(execute: work)
        }
    }

    // MARK: - Probe (background)

    private struct Outcome {
        var phase: Phase = .unavailable
        var productName: String?
        var transportName: String?
        var batteryPercent: Int?
        var isCharging = false
        var dpi: Int?
        var dpiList: [Int] = []
        var wheelMode: WheelMode?
        var autoDisengage: Int?
        var reprogIndex: UInt8?
        var gestureCID: UInt16?
        var gestureRawXY = false
        var gestureArmed = false
        var modeShiftCID: UInt16?
        var modeShiftArmed = false
        var log: [String] = []
        var device: HIDPPDevice?
        var locationID = -1
        var productID = -1
    }

    private static func runProbe() -> Outcome {
        var outcome = Outcome()

        let candidates = HIDPPDiscovery.interfaces(matchingLogitechOnly: true)
        guard !candidates.isEmpty else {
            outcome.log.append("未发现 Logitech HID++ 端点。")
            outcome.log.append("HID 设备清单：")
            outcome.log.append(contentsOf: HIDPPDiscovery.describeAllDevices().prefix(24).map { "  \($0)" })
            return outcome
        }

        for candidate in candidates {
            outcome.log.append("端点 \(candidate.summary)")

            guard let transport = openNegotiatedTransport(on: candidate, log: &outcome.log) else { continue }

            let device = HIDPPDevice(transport: transport)
            let table: [HIDPPFeatureDescriptor]
            do {
                table = try device.bootstrap(timeout: 1.0)
            } catch {
                outcome.log.append("  ✗ FEATURE_SET 遍历失败：\(error)")
                transport.close()
                continue
            }

            outcome.phase = .connected
            outcome.productName = candidate.product
            outcome.transportName = candidate.transport
            outcome.device = device
            outcome.locationID = candidate.locationID
            outcome.productID = candidate.productID
            outcome.log.append("  ✓ 枚举到 \(table.count) 项 HID++ 特性")

            let battery = readBattery(from: device, log: &outcome.log)
            outcome.batteryPercent = battery.percent
            outcome.isCharging = battery.isCharging
            outcome.dpi = readDPI(from: device, log: &outcome.log)
            outcome.dpiList = readDPIList(from: device, log: &outcome.log)
            if let wheel = readWheelMode(from: device, log: &outcome.log) {
                outcome.wheelMode = wheel.mode
                outcome.autoDisengage = wheel.autoDisengage
            }

            Self.armReprogControls(device: device, outcome: &outcome)
            return outcome
        }

        return outcome
    }

    /// Tries plausible BLE framings until the device answers `ROOT.getFeature(FEATURE_SET)`.
    ///
    /// The endpoint is reopened for every attempt, because a failed write can leave the HID
    /// queue wedged. Two passes are run: BLE mice stop answering HID++ while they sleep, so a
    /// first pass that times out completely says nothing about the framing, and the second pass
    /// runs after a short pause to give a just-woken device time to reply.
    ///
    /// The winning transport is returned still open, because the caller needs it for the
    /// `FEATURE_SET` walk; every losing candidate is closed before the next attempt.
    private static func openNegotiatedTransport(on interface: HIDPPInterface, log: inout [String]) -> HIDPPTransport? {
        // One open, many framings: the report ID and report type are per-call parameters, so
        // switching `wire` does not need the endpoint reopened. Reopening per attempt piled up
        // input-report callbacks on the same device, each holding a pointer to a transport that
        // had since been released — the next real input report then jumped into freed memory.
        let transport = HIDPPTransport(interface: interface, wire: .bolt)
        do {
            try transport.open()
        } catch {
            log.append("  ✗ 打开端点失败：\(error)")
            transport.close()
            return nil
        }

        let reports = describeReports(of: interface)
        log.append(contentsOf: reports.lines)

        for pass in 1...2 {
            if pass == 2 {
                log.append("  ↻ 第 2 轮重试（首轮全无响应通常意味着设备在休眠，请保持鼠标移动）")
                Thread.sleep(forTimeInterval: 0.6)
            }

            let wires = candidateWires(for: reports.reportIDs)

            for wire in wires {
                transport.wire = wire
                transport.clearInboxes()

                let request = HIDPPReport(
                    deviceIndex: transport.deviceIndex,
                    featureIndex: 0x00,
                    function: 0x00,
                    softwareID: transport.nextSoftwareIDValue(),
                    parameters: HIDPPBytes.be16(HIDPPFeatureID.featureSet.rawValue)
                )

                let response = try? transport.send(request, timeout: 0.8)
                if let response, response.isSuccessResponse,
                   let index = response.returnValues.first, index != 0x00 {
                    log.append("  ✓ \(describe(wire)) → FEATURE_SET @ 0x\(String(format: "%02X", index))")
                    return transport
                }

                let inbound = transport.snapshotRawInbox()
                let reason = response?.errorDescription ?? "无响应"
                log.append("  · \(describe(wire)) → \(reason)；入站 \(inbound.count) 条")
                if let first = inbound.first {
                    let body = first.dropFirst().map { String(format: "%02X", $0) }.joined(separator: " ")
                    log.append("      原始 rid=0x\(String(format: "%02X", first[0])) [\(body)]")
                }
            }
        }

        transport.close()
        return nil
    }

    /// Candidates ordered by how well they are grounded in what the device declares.
    ///
    /// The endpoint's own output report IDs come first. The MX Master 3S over BLE declares only
    /// `0x11`, which is the 20-byte long report — there is no short report on that endpoint, so
    /// the usual `0x10/0x11` short/long split ships every short request to a report ID that does
    /// not exist and is dropped without a reply. Any declared ID is therefore tried both as a
    /// forced long report and with the report ID inside the buffer.
    private static func candidateWires(for reportIDs: [Int]) -> [HIDPPWireFormat] {
        var wires: [HIDPPWireFormat] = []
        for id in reportIDs {
            let rid = UInt8(id & 0xFF)
            wires.append(HIDPPWireFormat(shortReportID: rid, longReportID: rid, forceLongReport: true))
            wires.append(HIDPPWireFormat(shortReportID: rid, longReportID: rid, includeReportIDInBuffer: true, forceLongReport: true))
        }
        wires.append(contentsOf: HIDPPWireFormat.bluetoothCandidates)
        return wires
    }

    /// Lists the report IDs the endpoint actually carries, so a framing mismatch is visible
    /// in the log instead of having to be guessed from silence.
    private static func describeReports(of interface: HIDPPInterface) -> (lines: [String], reportIDs: [Int]) {
        guard let raw = IOHIDDeviceCopyMatchingElements(interface.device, nil, IOOptionBits(kIOHIDOptionsTypeNone)) as? [IOHIDElement] else {
            return (["  ⓘ 无法枚举 HID 元素（输出报文上限 \(interface.maxOutputReportSize) 字节）"], [])
        }

        var outputIDs = Set<Int>()
        var inputIDs = Set<Int>()
        for element in raw {
            let id = Int(IOHIDElementGetReportID(element))
            switch IOHIDElementGetType(element) {
            case kIOHIDElementTypeOutput, kIOHIDElementTypeFeature:
                outputIDs.insert(id)
            case kIOHIDElementTypeInput_Misc, kIOHIDElementTypeInput_Button,
                 kIOHIDElementTypeInput_Axis, kIOHIDElementTypeInput_ScanCodes:
                inputIDs.insert(id)
            default:
                break
            }
        }

        let out = outputIDs.sorted().map { String(format: "0x%02X", $0) }.joined(separator: " ")
        let inp = inputIDs.sorted().map { String(format: "0x%02X", $0) }.joined(separator: " ")
        return (
            [
                "  ⓘ 输出报文上限 \(interface.maxOutputReportSize) 字节",
                "  ⓘ 输出 report id: \(out.isEmpty ? "—" : out)",
                "  ⓘ 输入 report id: \(inp.isEmpty ? "—" : inp)",
            ],
            Array(outputIDs.sorted())
        )
    }

    // MARK: - Feature lookup

    /// Resolves a feature from the bootstrap table, falling back to a ROOT lookup.
    ///
    /// The table is authoritative and already in memory, but enumeration can miss an entry when
    /// the device drops a response mid-bootstrap. A ROOT lookup then succeeds where the table is
    /// incomplete, so try it a couple of times before declaring the feature absent.
    private static func index(of feature: HIDPPFeatureID, in device: HIDPPDevice) -> UInt8? {
        if let index = device.featureTable.first(where: { $0.id == feature.rawValue })?.index {
            return index
        }
        for attempt in 1...2 {
            if let index = device.featureIndex(feature) { return index }
            if attempt < 2 { Thread.sleep(forTimeInterval: 0.15) }
        }
        return nil
    }

    /// Reads the pointer DPI of sensor 0 (`ADJUSTABLE_DPI.getSensorDpi`).
    ///
    /// The response is `[dpiLow, dpiHigh, defaultLow, defaultHigh]`, little-endian. A device
    /// without the feature or without a sensor simply reports nothing.
    private static func readDPI(from device: HIDPPDevice, log: inout [String]) -> Int? {
        guard let index = Self.index(of: .adjustableDPI, in: device) else { return nil }

        let response = (try? device.call(featureIndex: index, function: 0x02, parameters: [0x00], timeout: 0.8)) ?? nil
        guard let values = response, values.count >= 3 else {
            log.append("  · ADJUSTABLE_DPI 无有效返回")
            return nil
        }

        // Byte 0 echoes the sensor index; the DPI follows big-endian in bytes 1–2.
        let dpi = Int(values[1]) << 8 | Int(values[2])
        log.append("  ✓ ADJUSTABLE_DPI 当前 \(dpi) DPI raw=\(values.prefix(8).map { String(format: "%02X", $0) }.joined(separator: " "))")
        return dpi > 0 ? dpi : nil
    }

    /// Reads the supported DPI values (`ADJUSTABLE_DPI.getSensorDpiList`).
    ///
    /// The payload echoes the sensor index, then carries big-endian 16-bit entries terminated by
    /// `0x0000`. A value with its top three bits set is a range marker: its low 13 bits are the
    /// step, the preceding value is the range start and the next value the end.
    private static func readDPIList(from device: HIDPPDevice, log: inout [String]) -> [Int] {
        guard let index = Self.index(of: .adjustableDPI, in: device) else { return [] }

        let response = (try? device.call(featureIndex: index, function: 0x01, parameters: [0x00], timeout: 0.8)) ?? nil
        guard let values = response, values.count > 2 else { return [] }

        var entries: [Int] = []
        var cursor = 1
        while cursor + 1 < values.count {
            let value = Int(values[cursor]) << 8 | Int(values[cursor + 1])
            if value == 0 { break }
            entries.append(value)
            cursor += 2
        }

        var expanded: [Int] = []
        var rangeStep: Int?
        for entry in entries {
            if entry >> 13 == 0b111 {
                rangeStep = entry & 0x1FFF
                continue
            }
            if let step = rangeStep, step > 0, let start = expanded.last, entry > start {
                var next = start + step
                while next < entry {
                    expanded.append(next)
                    next += step
                }
                rangeStep = nil
            }
            expanded.append(entry)
        }

        let list = Array(Set(expanded)).sorted()
        log.append("  ✓ ADJUSTABLE_DPI 支持 \(list.count) 档 DPI\(list.isEmpty ? "" : "（\(list.first!)–\(list.last!)）")")
        return list
    }

    /// Reads the wheel mode and auto-disengage threshold.
    ///
    /// Current MX mice expose `SMART_SHIFT_ENHANCED`, while older ones only have the legacy
    /// `SMART_SHIFT` feature. Both answer with `[mode, threshold, …]`, so one parser covers both.
    private static func readWheelMode(
        from device: HIDPPDevice,
        log: inout [String]
    ) -> (mode: WheelMode, autoDisengage: Int)? {
        guard let feature = wheelFeature(in: device) else {
            log.append("  · SMART_SHIFT 特性不存在")
            return nil
        }

        let name = feature.enhanced ? "SMART_SHIFT_ENHANCED" : "SMART_SHIFT"
        var response: [UInt8]?
        for attempt in 1...3 {
            response = (try? device.call(
                featureIndex: feature.index,
                function: feature.enhanced ? 0x01 : 0x00,
                parameters: [0x00, 0x00, 0x00],
                timeout: 1.0
            )) ?? nil
            if response != nil { break }
            if attempt < 3 { Thread.sleep(forTimeInterval: 0.15) }
        }

        guard let values = response, values.count >= 2 else {
            log.append("  · \(name) 无有效返回")
            return nil
        }

        let raw = values.prefix(4).map { String(format: "%02X", $0) }.joined(separator: " ")
        guard let mode = WheelMode(rawValue: Int(values[0])) else {
            log.append("  · \(name) 未知模式 raw=\(raw)")
            return nil
        }

        log.append("  ✓ \(name) \(mode.label) raw=\(raw)")
        return (mode, Int(values[1]))
    }

    /// The wheel-mode feature, preferring the enhanced flavour and falling back to the legacy one.
    /// Resolves the SmartShift feature from the bootstrapped table only.
    ///
    /// A ROOT lookup for `0x2111` on this device sometimes answers with a bogus index (seen:
    /// `0x40`), because the response arrives while button notifications are in flight. Writing to
    /// that index silently times out and the UI snaps back, so the table — which is complete
    /// after `bootstrap` — is the only trustworthy source here.
    private static func wheelFeature(in device: HIDPPDevice) -> (index: UInt8, enhanced: Bool)? {
        if let descriptor = device.featureTable.first(where: { $0.id == HIDPPFeatureID.smartShiftEnhanced.rawValue }) {
            return (descriptor.index, true)
        }
        if let descriptor = device.featureTable.first(where: { $0.id == HIDPPFeatureID.smartShift.rawValue }) {
            return (descriptor.index, false)
        }
        return nil
    }

    // MARK: - Adjustments

    /// Writes the pointer DPI for sensor 0 and reads the value back.
    func setDPI(_ value: Int) {
        guard let device, let index = Self.index(of: .adjustableDPI, in: device), !isProbing else { return }

        queue.async { [self] in
            do {
                let high = UInt8((value >> 8) & 0xFF)
                let low = UInt8(value & 0xFF)
                _ = try device.call(featureIndex: index, function: 0x03, parameters: [0x00, high, low], timeout: 0.8)

                var scratch: [String] = []
                let updated = Self.readDPI(from: device, log: &scratch)
                DispatchQueue.main.async {
                    self.dpi = updated ?? value
                    self.log.append("  ✓ 已设置 DPI \(value)")
                }
            } catch {
                DispatchQueue.main.async {
                    self.log.append("  ✗ 设置 DPI 失败：\(error)")
                }
            }
        }
    }

    /// Switches the wheel between ratchet and free-spin.
    ///
    /// `completion` receives the mode the device actually reports, or nil when the write did not
    /// land, so the UI can snap back after an optimistic change.
    func setWheelMode(_ mode: WheelMode, completion: ((WheelMode?) -> Void)? = nil) {
        writeWheel(mode: mode, threshold: nil, completion: completion)
    }

    /// Sets the automatic-release threshold; the device only honours it in ratchet mode.
    func setAutoDisengage(_ threshold: Int) {
        writeWheel(mode: nil, threshold: threshold)
    }

    /// Reads the current SmartShift state, writes the requested fields, then verifies the echo.
    ///
    /// The write always carries a concrete mode and threshold: some firmware treats a zero
    /// threshold as an invalid request and drops the whole write, which is why a mode-only
    /// payload appeared to do nothing. This is the same read-modify-write OpenLogi performs.
    ///
    /// A probe can be running when the user flips the switch, and before the first probe there is
    /// no device at all. Both cases retry on the main queue instead of silently dropping the
    /// change; the retry re-reads `device` each time, so it uses the endpoint the probe installed.
    private func writeWheel(
        mode: WheelMode?,
        threshold: Int?,
        attemptIndex: Int = 0,
        completion: ((WheelMode?) -> Void)? = nil
    ) {
        // Mark the write as pending before the probe wait, otherwise a refresh that finishes
        // during that wait can read the old mode and pull the picker back to it.
        isWritingWheel = true

        if device == nil || isProbing {
            guard attemptIndex < 40 else {
                isWritingWheel = false
                completion?(nil)
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                self?.writeWheel(
                    mode: mode,
                    threshold: threshold,
                    attemptIndex: attemptIndex + 1,
                    completion: completion
                )
            }
            return
        }
        guard let device else {
            isWritingWheel = false
            completion?(nil)
            return
        }

        queue.async { [self] in
            guard let feature = Self.wheelFeature(in: device) else {
                DispatchQueue.main.async {
                    self.isWritingWheel = false
                    self.log.append("  ✗ 设备没有可写的滚轮模式特性")
                    completion?(nil)
                }
                return
            }
            let getFunction: UInt8 = feature.enhanced ? 0x01 : 0x00
            let setFunction: UInt8 = feature.enhanced ? 0x02 : 0x01

            func currentState() -> (mode: WheelMode, threshold: Int)? {
                guard let values = try? device.call(
                    featureIndex: feature.index,
                    function: getFunction,
                    parameters: [0x00, 0x00, 0x00],
                    timeout: 1.0
                ), values.count >= 2,
                      let current = WheelMode(rawValue: Int(values[0]))
                else { return nil }
                return (current, Int(values[1]))
            }

            let current = currentState()
            guard let desiredMode = mode ?? current?.mode else {
                DispatchQueue.main.async {
                    self.isWritingWheel = false
                    completion?(nil)
                }
                return
            }

            var desiredThreshold = threshold ?? current?.threshold ?? 16
            // 0 means "unchanged" on the wire but is rejected by some firmware; 255 is the
            // permanent-ratchet marker and must be preserved when only the mode changes.
            if desiredThreshold <= 0 { desiredThreshold = 16 }

            for _ in 1...6 {
                _ = try? device.call(
                    featureIndex: feature.index,
                    function: setFunction,
                    parameters: [
                        UInt8(desiredMode.rawValue),
                        UInt8(clamping: desiredThreshold),
                        0x00,
                    ],
                    timeout: 1.0
                )
                // Give the firmware a moment to latch the new mode before reading it back.
                Thread.sleep(forTimeInterval: 0.08)

                if let applied = currentState() {
                    DispatchQueue.main.async {
                        self.wheelMode = applied.mode
                        self.autoDisengage = applied.threshold
                    }
                    if applied.mode == desiredMode, applied.threshold == desiredThreshold {
                        DispatchQueue.main.async {
                            self.isWritingWheel = false
                            self.log.append("  ✓ 滚轮 \(applied.mode.label)，阈值 \(applied.threshold)")
                            completion?(applied.mode)
                        }
                        return
                    }
                }

                Thread.sleep(forTimeInterval: 0.25)
            }

            DispatchQueue.main.async {
                self.isWritingWheel = false
                self.log.append("  ✗ 滚轮设置写入后未生效")
                completion?(nil)
            }
        }
    }

    /// Re-reads the SmartShift state without writing anything.
    ///
    /// The device keeps this state in volatile memory and other software can change it, so the
    /// pointer pane refreshes on appearance instead of trusting the value read at probe time.
    func refreshWheelState(attemptIndex: Int = 0) {
        if device == nil || isProbing || isWritingWheel {
            guard attemptIndex < 40 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                self?.refreshWheelState(attemptIndex: attemptIndex + 1)
            }
            return
        }
        guard let device else { return }

        queue.async { [self] in
            guard let feature = Self.wheelFeature(in: device) else { return }
            guard let values = try? device.call(
                featureIndex: feature.index,
                function: feature.enhanced ? 0x01 : 0x00,
                parameters: [0x00, 0x00, 0x00],
                timeout: 1.0
            ), values.count >= 2,
                  let mode = WheelMode(rawValue: Int(values[0]))
            else { return }

            let threshold = Int(values[1])
            DispatchQueue.main.async {
                self.wheelMode = mode
                self.autoDisengage = threshold
            }
        }
    }

    /// Diverts the gesture and mode-shift buttons so their presses arrive as HID++ events.
    ///
    /// The gesture button is diverted with raw XY where the firmware advertises it; without that
    /// capability it is still diverted plainly, which gives a working click but no swipes. Any
    /// control that cannot be diverted keeps its native behaviour and is only logged.
    private static func armReprogControls(device: HIDPPDevice, outcome: inout Outcome) {
        guard let index = Self.index(of: .reprogControlsV4, in: device) else {
            outcome.log.append("  · REPROG_CONTROLS_V4 不存在，手势键保持原生行为")
            return
        }
        let reprog = ReprogControlsV4(device: device, featureIndex: index)
        guard let count = reprog.getCount(), count > 0 else {
            outcome.log.append("  · REPROG_CONTROLS_V4 控件表为空")
            return
        }
        outcome.reprogIndex = index

        var gesture: ReprogControlInfo?
        var modeShift: ReprogControlInfo?
        for row in 0..<count {
            guard let info = reprog.getControlInfo(index: UInt8(row)) else { continue }
            if info.cid == ReprogControlsV4.gestureCID, gesture == nil {
                gesture = info
            }
            if ReprogControlsV4.modeShiftCIDs.contains(info.cid), modeShift == nil {
                modeShift = info
            }
        }

        if let gesture {
            outcome.gestureCID = gesture.cid
            outcome.gestureRawXY = gesture.supportsRawXY
            if gesture.isDivertable {
                outcome.gestureArmed = reprog.setReporting(
                    cid: gesture.cid,
                    diverted: true,
                    rawXY: gesture.supportsRawXY
                )
                outcome.log.append(
                    "  \(outcome.gestureArmed ? "✓" : "✗") 手势键 0x\(String(format: "%04X", gesture.cid)) "
                        + "接管\(gesture.supportsRawXY ? "（含方向）" : "（仅单击，无原始方向）")"
                )
            } else {
                outcome.log.append("  · 手势键不可接管")
            }
        } else {
            outcome.log.append("  · 未找到手势键控件")
        }

        if let modeShift {
            outcome.modeShiftCID = modeShift.cid
            if modeShift.isDivertable {
                outcome.modeShiftArmed = reprog.setReporting(
                    cid: modeShift.cid,
                    diverted: true,
                    rawXY: false
                )
                outcome.log.append(
                    "  \(outcome.modeShiftArmed ? "✓" : "✗") 灵敏度切换键 0x\(String(format: "%04X", modeShift.cid)) 接管"
                )
            } else {
                outcome.log.append("  · 灵敏度切换键不可接管")
            }
        } else {
            outcome.log.append("  · 未找到灵敏度切换键控件")
        }
    }

    /// Advances to the next advertised DPI step, wrapping at the top.
    func cycleDPI() {
        guard !dpiList.isEmpty, !isProbing else { return }
        let current = dpi ?? dpiList[0]
        let next = dpiList.first(where: { $0 > current }) ?? dpiList[0]
        setDPI(next)
    }

    /// Flips the wheel between ratchet and free-spin.
    func toggleWheelMode() {
        guard let wheelMode else { return }
        setWheelMode(wheelMode == .ratchet ? .freespin : .ratchet)
    }

    /// Reads the charge level, preferring `UNIFIED_BATTERY` and falling back to `BATTERY_STATUS`.
    private static func readBattery(from device: HIDPPDevice, log: inout [String]) -> (percent: Int?, isCharging: Bool) {
        if device.has(.unifiedBattery) {
            let values: [UInt8]? = try? device.call(.unifiedBattery, function: 0x01, timeout: 0.8)
            if let values, values.count >= 2 {
                // byte 0 = level (percent when the device reports percentage),
                // byte 1 = level status (1 charging, 2 charging slowly, 3 full),
                // byte 2 = external power (1 connected).
                let level = Int(values[0])
                let status = values[1]
                let externalPower = values.count > 2 ? values[2] : 0
                // The status byte alone can keep reporting a charging state after the cable is
                // out on some firmware, so the external-power byte has the final say.
                let charging = (status == 1 || status == 2) && externalPower == 1
                log.append("  ✓ UNIFIED_BATTERY 电量 \(level)% raw=\(values.map { String(format: "%02X", $0) }.joined(separator: " "))")
                return (min(level, 100), charging)
            }
            log.append("  · UNIFIED_BATTERY 无有效返回")
        }

        if device.has(.batteryStatus) {
            let values: [UInt8]? = try? device.call(.batteryStatus, function: 0x00, timeout: 0.8)
            if let values, values.count >= 1 {
                let level = Int(values[0])
                let charging = values.count >= 3 && (values[2] & 0x01) != 0
                log.append("  ✓ BATTERY_STATUS 电量 \(level)%")
                return (min(level, 100), charging)
            }
        }

        return (nil, false)
    }

    private static func describe(_ wire: HIDPPWireFormat) -> String {
        let type = wire.reportType == kIOHIDReportTypeFeature ? "feature" : "output"
        return "rid=0x\(String(format: "%02X", wire.shortReportID))/0x\(String(format: "%02X", wire.longReportID)) idInBuffer=\(wire.includeReportIDInBuffer ? "Y" : "N") forceLong=\(wire.forceLongReport ? "Y" : "N") type=\(type)"
    }
}
