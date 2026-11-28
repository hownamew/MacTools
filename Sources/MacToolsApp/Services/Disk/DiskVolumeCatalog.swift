import Foundation

/// One mounted volume the benchmark can target.
struct DiskVolume: Identifiable, Equatable, Hashable {
    let mountPath: String
    let name: String
    let isInternal: Bool
    let isRemovable: Bool
    let bus: String
    let isSolidState: Bool
    let fileSystem: String
    let freeBytes: Int64
    let totalBytes: Int64
    let isWritable: Bool
    /// Where test files are created. The read-only system snapshot mounts at "/", so the user's
    /// home directory stands in for it — same physical disk, writable location.
    let testBaseURL: URL

    var id: String { mountPath }

    var locationLabel: String {
        if isInternal { return "内置" }
        return isRemovable ? "可移除" : "外置"
    }

    var mediumLabel: String { isSolidState ? "固态" : "机械" }

    var busLabel: String {
        let lowered = bus.lowercased()
        if lowered.contains("usb") { return "USB" }
        if lowered.contains("thunderbolt") { return "雷雳" }
        if lowered.contains("pci") { return "PCIe" }
        if lowered.contains("apple fabric") || lowered.contains("sata") { return "内置总线" }
        return bus.isEmpty ? "未知接口" : bus
    }
}

/// Reads the mounted volumes and their hardware facts.
///
/// `FileManager` knows the capacity and whether a volume is internal, while the bus and the
/// solid-state flag only come from `diskutil info -plist`. Both are merged here so the pane can
/// say "外置 · USB · 固态 · APFS" in one line.
enum DiskVolumeCatalog {
    static func load() -> [DiskVolume] {
        let keys: [URLResourceKey] = [
            .volumeNameKey,
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeIsInternalKey,
            .volumeIsRemovableKey,
            .volumeIsLocalKey,
        ]

        let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys,
            options: [.skipHiddenVolumes]
        ) ?? []

        var volumes: [DiskVolume] = []
        for url in urls {
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.volumeIsLocal != false
            else { continue }

            let info = diskutilInfo(at: url.path)
            let isInternal = values.volumeIsInternal ?? (info?["Internal"] as? Bool ?? false)
            let isRemovable = values.volumeIsRemovable ?? (info?["RemovableMedia"] as? Bool ?? false)
            let freeBytes = Int64(
                values.volumeAvailableCapacityForImportantUsage
                    ?? Int64(values.volumeAvailableCapacity ?? 0)
            )
            let totalBytes = Int64(values.volumeTotalCapacity ?? 0)
            let testBase = url.path == "/"
                ? FileManager.default.homeDirectoryForCurrentUser
                : url

            let volume = DiskVolume(
                mountPath: url.path,
                name: values.volumeName ?? url.lastPathComponent,
                isInternal: isInternal,
                isRemovable: isRemovable,
                bus: info?["BusProtocol"] as? String ?? "",
                isSolidState: info?["SolidState"] as? Bool ?? false,
                fileSystem: info?["FilesystemName"] as? String
                    ?? (info?["FilesystemType"] as? String)?.uppercased()
                    ?? "未知",
                freeBytes: freeBytes,
                totalBytes: totalBytes,
                isWritable: probeWritability(of: testBase),
                testBaseURL: testBase
            )
            volumes.append(volume)
        }

        return volumes.sorted { lhs, rhs in
            if lhs.isInternal != rhs.isInternal { return !lhs.isInternal }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    /// `diskutil` returns an XML plist describing the physical store behind a mount point.
    private static func diskutilInfo(at path: String) -> [String: Any]? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        process.arguments = ["info", "-plist", path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) else {
            return nil
        }
        return plist as? [String: Any]
    }

    /// Writes a tiny file instead of trusting `WritableVolume`: the system snapshot reports false
    /// while its data volume is perfectly writable through the home directory.
    private static func probeWritability(of baseURL: URL) -> Bool {
        let probe = baseURL.appendingPathComponent(".mactools-write-check-\(UUID().uuidString)")
        do {
            try Data("ok".utf8).write(to: probe, options: .atomic)
            try FileManager.default.removeItem(at: probe)
            return true
        } catch {
            return false
        }
    }
}
