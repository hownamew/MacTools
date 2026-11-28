import Darwin
import Foundation

/// The kernel's byte counters for one network interface.
struct InterfaceCounters: Equatable {
    var received: UInt64
    var sent: UInt64
}

/// Reads `NET_RT_IFLIST2` and turns two samples into a transfer rate.
///
/// The counters are cheap to read and cover every byte the interface carries, which is exactly
/// what the live chart needs: it does not depend on the test backend reporting progress, so the
/// curve keeps moving during `networkQuality`, which only prints a summary at the end.
enum InterfaceThroughputSampler {
    /// Counters for `name`, or nil when the interface is missing.
    static func counters(for name: String) -> InterfaceCounters? {
        let index = if_nametoindex(name)
        guard index > 0 else { return nil }

        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var length = 0
        guard sysctl(&mib, u_int(mib.count), nil, &length, nil, 0) == 0, length > 0 else {
            return nil
        }

        var buffer = [UInt8](repeating: 0, count: length)
        guard sysctl(&mib, u_int(mib.count), &buffer, &length, nil, 0) == 0 else {
            return nil
        }

        var counters: InterfaceCounters?
        buffer.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset + MemoryLayout<if_msghdr>.size <= length {
                let header = base.advanced(by: offset).assumingMemoryBound(to: if_msghdr.self)
                let messageLength = Int(header.pointee.ifm_msglen)
                guard messageLength > 0 else { break }

                if header.pointee.ifm_type == RTM_IFINFO2,
                   offset + MemoryLayout<if_msghdr2>.size <= length {
                    let header2 = base.advanced(by: offset).assumingMemoryBound(to: if_msghdr2.self)
                    if header2.pointee.ifm_index == index {
                        counters = InterfaceCounters(
                            received: header2.pointee.ifm_data.ifi_ibytes,
                            sent: header2.pointee.ifm_data.ifi_obytes
                        )
                        return
                    }
                }
                offset += messageLength
            }
        }
        return counters
    }

    /// The interface the default route leaves through, e.g. `en0`.
    ///
    /// Read from `route` rather than guessed: Wi-Fi, Ethernet and a TUN device all look the same
    /// to `getifaddrs`, and measuring the wrong one would draw an empty chart.
    static func defaultInterface() -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/sbin/route")
        process.arguments = ["-n", "get", "default"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return "en0" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces) == "interface" else {
                continue
            }
            let name = parts[1].trimmingCharacters(in: .whitespaces)
            if !name.isEmpty { return name }
        }
        return "en0"
    }

    /// The interface's IPv4 address, for the footer that says which link was measured.
    static func ipv4Address(of name: String) -> String? {
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return nil }
        defer { freeifaddrs(pointer) }

        var fallback: String?
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let address = entry.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET),
                  String(cString: entry.pointee.ifa_name) == name
            else { continue }

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(
                address,
                socklen_t(address.pointee.sa_len),
                &host,
                socklen_t(host.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard result == 0 else { continue }
            let value = String(cString: host)
            if value.hasPrefix("169.254.") {
                fallback = fallback ?? value
            } else {
                return value
            }
        }
        return fallback
    }
}
