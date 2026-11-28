import Foundation
import IOKit
import IOKit.hid
import IOKit.hidsystem
import MacToolsKit

// MARK: - Diagnostics

func hex(_ bytes: [UInt8]) -> String {
    bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
}

func heading(_ title: String) {
    print("")
    print(String(repeating: "─", count: 74))
    print("  \(title)")
    print(String(repeating: "─", count: 74))
}

let shouldSweep = CommandLine.arguments.contains("--sweep")
let doBootstrap = !CommandLine.arguments.contains("--no-bootstrap")

// MARK: - 1. Permissions

heading("1. HID access")

let listenAccess = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)
let postAccess = IOHIDCheckAccess(kIOHIDRequestTypePostEvent)

func describe(_ access: IOHIDAccessType) -> String {
    if access == kIOHIDAccessTypeGranted { return "granted" }
    if access == kIOHIDAccessTypeDenied { return "DENIED" }
    return "unknown(\(access.rawValue))"
}

print("Input Monitoring (ListenEvent): \(describe(listenAccess))")
print("Post Event                     : \(describe(postAccess))")

if listenAccess != kIOHIDAccessTypeGranted {
    _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
    print("→ requested Input Monitoring; re-run the probe after granting it.")
}

// MARK: - 2. Device inventory

heading("2. HID device inventory")

let inventory = HIDPPDiscovery.describeAllDevices()
print("discovered \(inventory.count) HID device(s):")
for line in inventory { print("  \(line)") }

// MARK: - 3. HID++ candidates

heading("3. HID++ candidate endpoints")

let allInterfaces = HIDPPDiscovery.interfaces(matchingLogitechOnly: false)
let candidates = HIDPPDiscovery.interfaces(matchingLogitechOnly: true)

print("vendor page endpoints (any vendor): \(allInterfaces.count)")
for interface in allInterfaces { print("  \(interface.summary)") }

print("")
print("Logitech endpoints: \(candidates.count)")
for interface in candidates { print("  \(interface.summary)") }

guard !candidates.isEmpty else {
    print("")
    print("✗ No Logitech HID++ endpoint found.")
    print("  The mouse must be powered on and connected (Easy-Switch) for this probe to run.")
    print("  Bluetooth status:")
    let status = Process()
    status.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
    status.arguments = ["SPBluetoothDataType"]
    let pipe = Pipe()
    status.standardOutput = pipe
    try? status.run()
    status.waitUntilExit()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    if let text = String(data: data, encoding: .utf8) {
        for line in text.split(separator: "\n") where line.contains("MX Master") || line.contains("Connected") {
            print("    \(line.trimmingCharacters(in: .whitespaces))")
        }
    }
    exit(2)
}

// MARK: - 4. Wire-format sweep

/// Every plausible combination of report IDs, buffer convention and report type.
func sweepCandidates() -> [HIDPPWireFormat] {
    var formats: [HIDPPWireFormat] = []
    let idPairs: [(UInt8, UInt8)] = [(0x10, 0x11), (0x20, 0x21), (0x11, 0x11), (0x21, 0x21)]
    let types: [IOHIDReportType] = [kIOHIDReportTypeOutput, kIOHIDReportTypeFeature]

    for (short, long) in idPairs {
        for includeInBuffer in [false, true] {
            for type in types {
                formats.append(
                    HIDPPWireFormat(
                        shortReportID: short,
                        longReportID: long,
                        includeReportIDInBuffer: includeInBuffer,
                        reportType: type
                    )
                )
            }
        }
    }
    return formats
}

struct SweepResult {
    let wire: HIDPPWireFormat
    let featureSetIndex: UInt8
}

heading("4. Wire-format sweep")

var winner: SweepResult?
let formats = shouldSweep ? sweepCandidates() : HIDPPWireFormat.bluetoothCandidates

for interface in candidates {
    print("")
    print("▸ \(interface.summary)")

    for wire in formats {
        let transport = HIDPPTransport(interface: interface, wire: wire, verbose: false)
        let label = "rids=0x\(String(format: "%02X", wire.shortReportID))/0x\(String(format: "%02X", wire.longReportID)) idInBuffer=\(wire.includeReportIDInBuffer ? "Y" : "N") type=\(wire.reportType == kIOHIDReportTypeOutput ? "output" : "feature")"

        do {
            try transport.open()
        } catch {
            print("   ✗ \(label) → open failed: \(error)")
            transport.close()
            continue
        }

        transport.clearInboxes()
        let report = HIDPPReport(
            deviceIndex: transport.deviceIndex,
            featureIndex: 0x00,
            function: 0x00,
            softwareID: transport.nextSoftwareIDValue(),
            parameters: HIDPPBytes.be16(HIDPPFeatureID.featureSet.rawValue)
        )

        let response: HIDPPReport?
        do {
            response = try transport.send(report, timeout: 0.8)
        } catch {
            print("   ✗ \(label) → send failed: \(error)")
            transport.close()
            continue
        }

        if let response {
            let raw = transport.snapshotRawInbox()
            print("   ✓ \(label) → \(response.hexDescription)")
            if !raw.isEmpty {
                print("        raw inbound: \(raw.map { "rid=0x\(String(format: "%02X", $0[0])) [\(hex(Array($0.dropFirst())))]" }.joined(separator: " | "))")
            }
            if let index = response.returnValues.first, index != 0x00, winner == nil {
                winner = SweepResult(wire: wire, featureSetIndex: index)
                print("        FEATURE_SET index = 0x\(String(format: "%02X", index))")
            }
        } else {
            let raw = transport.snapshotRawInbox()
            if raw.isEmpty {
                print("   · \(label) → no reply")
            } else {
                print("   ? \(label) → unsolicited: \(raw.map { "rid=0x\(String(format: "%02X", $0[0])) [\(hex(Array($0.dropFirst())))]" }.joined(separator: " | "))")
            }
        }

        transport.close()
    }
}

guard let winner else {
    heading("Result")
    print("✗ No wire format produced a valid HID++ response from any endpoint.")
    print("  Either the device exposes no usable HID++ interface over this transport,")
    print("  or the framing differs from every candidate above.")
    exit(3)
}

heading("Winning wire format")
print("shortReportID        = 0x\(String(format: "%02X", winner.wire.shortReportID))")
print("longReportID         = 0x\(String(format: "%02X", winner.wire.longReportID))")
print("includeReportIDInBuf = \(winner.wire.includeReportIDInBuffer)")
print("reportType           = \(winner.wire.reportType == kIOHIDReportTypeOutput ? "output" : "feature")")
print("FEATURE_SET index    = 0x\(String(format: "%02X", winner.featureSetIndex))")

// MARK: - 5. Feature table

guard doBootstrap else { exit(0) }

heading("5. Feature table")

var featureTable: [HIDPPFeatureDescriptor] = []

for interface in candidates {
    let transport = HIDPPTransport(interface: interface, wire: winner.wire)
    do {
        try transport.open()
    } catch {
        continue
    }
    let device = HIDPPDevice(transport: transport)
    do {
        featureTable = try device.bootstrap(timeout: 1.0)
        print("▸ \(interface.summary)")
        for descriptor in featureTable {
            print("   \(descriptor.summary)")
        }
        print("")
        print("   \(featureTable.count) feature(s) enumerated")

        heading("6. Target feature availability")
        let targets: [HIDPPFeatureID] = [
            .unifiedBattery, .batteryStatus, .deviceName, .deviceFriendlyName,
            .adjustableDPI, .pointerSpeed, .smartShift, .smartShiftEnhanced,
            .hiResScrolling, .thumbWheel, .reprogControlsV4, .changeHost, .hostsInfo,
            .onboardProfiles, .deviceFirmwareVersion,
        ]
        for target in targets {
            if let descriptor = device.descriptor(target) {
                print("   ✓ 0x\(String(format: "%04X", descriptor.id)) \(descriptor.label) @ index 0x\(String(format: "%02X", descriptor.index)) v\(descriptor.version)")
            } else {
                print("   · 0x\(String(format: "%04X", target.rawValue)) \(target.displayName) — absent")
            }
        }
        transport.close()
        exit(0)
    } catch {
        print("   ✗ bootstrap failed on \(interface.summary): \(error)")
        transport.close()
    }
}

heading("Result")
print("✗ Bootstrap did not succeed on any endpoint.")
exit(4)
