import AppKit
import Foundation
import ImageIO
import Observation

/// Local cache for the device artwork published by the OpenLogi asset library.
///
/// The library is a plain static tree: `index.json` lists every device, and each entry names an
/// `asset_path` plus the files it ships. Only the product image is cached here — the rest is
/// configuration data this app has no use for — so a "refresh" costs one small JSON read and at
/// most one PNG download.
///
/// The class itself is not actor-isolated so `AppModel` can own it from its initializer; every
/// method that mutates state is `@MainActor`, which is where both the settings window and the
/// device hook call it from.
@Observable
final class DeviceImageStore {
    enum Phase: Equatable {
        case idle
        case downloading
        case ready
        case unavailable(String)
    }

    /// Outcome of the last refresh, rendered below the resource rows.
    private(set) var phase: Phase = .idle

    /// Whether artwork is fetched automatically as soon as a device is seen.
    ///
    /// Written through `didSet` so `UserDefaults` and the toggle can never disagree after a
    /// relaunch.
    var autoDownload: Bool {
        didSet {
            UserDefaults.standard.set(autoDownload, forKey: PreferenceKey.deviceImagesAutoDownload)
        }
    }

    /// Files currently on disk, kept in step with the cache directory.
    private(set) var cachedFileNames: [String] = []

    /// Total size of the cached files, shown next to the cache controls.
    private(set) var cachedBytes: Int64 = 0

    let directory: URL

    @ObservationIgnored private var isRefreshing = false

    private static let indexURL = URL(string: "https://assets.openlogi.org/index.json")!

    init() {
        // Same layout as the OpenLogi library, but under this app's own name so the two caches
        // can never overwrite each other.
        directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/MacTools/assets", isDirectory: true)
        autoDownload = UserDefaults.standard.object(forKey: PreferenceKey.deviceImagesAutoDownload) as? Bool ?? true

        // Inlined rather than `reloadCacheState()`: this initializer is nonisolated so `AppModel`
        // can own the store, and the actor-isolated helper is not callable from here.
        let state = Self.scanCache(in: directory)
        cachedFileNames = state.names
        cachedBytes = state.bytes
    }

    var isDownloading: Bool {
        if case .downloading = phase { return true }
        return false
    }

    var isFailure: Bool {
        if case .unavailable = phase { return true }
        return false
    }

    /// Progress or failure text; nil when there is nothing worth saying.
    var message: String? {
        switch phase {
        case .idle, .ready:
            return nil
        case .downloading:
            return "正在下载设备图片…"
        case .unavailable(let text):
            return text
        }
    }

    /// "缓存占用：161 KB", or "缓存占用：无缓存" for an empty directory.
    var cacheSizeText: String {
        guard cachedBytes > 0 else { return "缓存占用：无缓存" }
        return "缓存占用：" + ByteCountFormatter.string(fromByteCount: cachedBytes, countStyle: .file)
    }

    /// Downloads the image for `productName` unless an intact copy is already cached.
    ///
    /// The index is re-read on every call so a refresh picks up newly published artwork; a cached
    /// file whose byte count still matches the index is reused rather than downloaded again.
    @MainActor
    func refresh(productName: String?) async {
        guard !isRefreshing else { return }
        guard let productName, !productName.isEmpty else {
            phase = .unavailable("未检测到设备，连接后即可下载设备图片")
            return
        }

        isRefreshing = true
        phase = .downloading
        defer { isRefreshing = false }

        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

            let index = try await Self.fetchIndex()
            guard let entry = index.entry(matching: productName) else {
                phase = .unavailable("资源库中没有「\(productName)」的图片")
                return
            }
            guard entry.frontImage != nil || entry.sideImage != nil else {
                phase = .unavailable("「\(entry.displayName)」没有可用的图片")
                return
            }

            // The button page needs the front and side renders; the library's other files
            // (hotspot metadata, overlays) are not read by this app. Each device gets its own
            // folder so the cache reads as one directory per model.
            let folder = directory.appendingPathComponent(Self.folderName(entry.displayName), isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

            for file in entry.displayFiles where file.name.lowercased().hasSuffix(".png") {
                let destination = folder.appendingPathComponent(file.name)
                if Self.cachedBytes(at: destination) == file.bytes { continue }
                let data = try await Self.fetchData(from: try entry.url(for: file))
                try data.write(to: destination, options: .atomic)
            }

            // Files this app wrote before the per-device folders existed.
            Self.removeLegacyFiles(for: entry.displayName, in: directory)

            phase = .ready
            reloadCacheState()
        } catch {
            phase = .unavailable("下载失败：\(error.localizedDescription)")
        }
    }

    @MainActor
    func revealDirectory() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(directory)
    }

    @MainActor
    private func reloadCacheState() {
        let state = Self.scanCache(in: directory)
        cachedFileNames = state.names
        cachedBytes = state.bytes
    }

    /// Side render decoded at the size the button page actually draws.
    ///
    /// The cached file is a 1024 px render; handing that straight to `NSImage` keeps the full
    /// bitmap in memory for a 302 pt pane. ImageIO downsamples it once to a 2× thumbnail.
    @MainActor
    func sideImage(for productName: String?) -> NSImage? {
        cachedURL(for: productName, matching: "side").flatMap { thumbnail(at: $0, maxPixel: 620) }
    }

    /// Front render decoded for the 72 pt header artwork.
    @MainActor
    func frontImage(for productName: String?) -> NSImage? {
        cachedURL(for: productName, matching: "front").flatMap { thumbnail(at: $0, maxPixel: 144) }
    }

    @ObservationIgnored private var thumbnailCache: [String: NSImage] = [:]

    @MainActor
    private func thumbnail(at url: URL, maxPixel: Int) -> NSImage? {
        let key = "\(url.path)#\(maxPixel)"
        if let cached = thumbnailCache[key] { return cached }

        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }

        let image = NSImage(
            cgImage: cgImage,
            size: NSSize(width: cgImage.width / 2, height: cgImage.height / 2)
        )
        thumbnailCache[key] = image
        return image
    }

    private func cachedURL(for productName: String?, matching keyword: String) -> URL? {
        guard let productName else { return nil }
        let target = Self.normalize(productName)
        guard !target.isEmpty else { return nil }
        return cachedFileNames
            .first {
                let name = Self.normalize($0)
                return name.hasPrefix(target) && name.contains(keyword)
            }
            .map { directory.appendingPathComponent($0) }
    }

    private static func normalize(_ value: String) -> String {
        value.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    // MARK: - Cache helpers

    /// Every cached file, as a path relative to the cache root, plus the total byte count.
    /// Files sit one folder deep — `assets/MX Master 3S/front_core.png` — so the scan walks the
    /// tree instead of just listing the root.
    private static func scanCache(in directory: URL) -> (names: [String], bytes: Int64) {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return ([], 0)
        }

        let prefix = directory.path.hasSuffix("/") ? directory.path : directory.path + "/"
        var names: [String] = []
        var bytes: Int64 = 0

        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true else { continue }
            let path = url.path
            names.append(path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : url.lastPathComponent)
            bytes += Int64(values.fileSize ?? 0)
        }

        return (names.sorted(), bytes)
    }

    /// The folder name for one model: the library's display name, with the one character a path
    /// cannot carry replaced.
    private static func folderName(_ displayName: String) -> String {
        displayName.replacingOccurrences(of: "/", with: "-")
    }

    /// Deletes files written to the cache root before per-device folders existed.
    private static func removeLegacyFiles(for displayName: String, in directory: URL) {
        let prefix = Self.folderName(displayName) + "-"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix(prefix) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    private static func cachedBytes(at url: URL) -> Int? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return nil
        }
        return attributes[.size] as? Int
    }

    // MARK: - Network

    private static func fetchIndex() async throws -> ResourceIndex {
        let data = try await fetchData(from: indexURL)
        return try JSONDecoder().decode(ResourceIndex.self, from: data)
    }

    private static func fetchData(from url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.cachePolicy = .reloadIgnoringLocalCacheData

        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw DeviceImageError.httpStatus(http.statusCode)
        }
        return data
    }
}

private enum DeviceImageError: LocalizedError {
    case invalidURL
    case httpStatus(Int)

    var errorDescription: String? {
        switch self {
        case .invalidURL: return "资源地址无效"
        case .httpStatus(let code): return "服务器返回 HTTP \(code)"
        }
    }
}

// MARK: - Index schema

/// `{ schema_version, devices: { "<depot>": entry } }`. Unknown top-level keys are ignored.
private struct ResourceIndex: Decodable {
    let devices: [String: DeviceEntry]

    /// Finds the entry for a product reported by HID++ (for example "MX Master 3S").
    ///
    /// Names differ only in punctuation and spacing between the two sources, so both sides are
    /// reduced to lowercase alphanumerics. An exact match wins; otherwise the longest display name
    /// contained in the product string — "MX Master 3S" should never lose to "MX Master 3".
    func entry(matching productName: String) -> DeviceEntry? {
        let target = Self.normalize(productName)
        if let exact = devices.values.first(where: { Self.normalize($0.displayName) == target }) {
            return exact
        }
        return devices.values
            .map { ($0, Self.normalize($0.displayName)) }
            .filter { !$0.1.isEmpty && (target.contains($0.1) || $0.1.contains(target)) }
            .max { $0.1.count < $1.1.count }?
            .0
    }

    private static func normalize(_ value: String) -> String {
        value.lowercased().filter { $0.isLetter || $0.isNumber }
    }
}

private struct DeviceEntry: Decodable {
    let displayName: String
    let assetPath: String
    let files: [AssetFile]

    enum CodingKeys: String, CodingKey {
        case displayName
        case assetPath = "asset_path"
        case files
    }

    /// The product photo. Mice ship `front_core.png`; cameras only ship `front.png`.
    var frontImage: AssetFile? {
        if let core = files.first(where: { $0.name == "front_core.png" }) { return core }
        if let front = files.first(where: { $0.name == "front.png" }) { return front }
        return nil
    }

    /// The side render the button page draws its hotspot overlay on.
    var sideImage: AssetFile? {
        if let core = files.first(where: { $0.name == "side_core.png" }) { return core }
        if let side = files.first(where: { $0.name == "side.png" }) { return side }
        return nil
    }

    /// Hotspot geometry for the side render.
    var metadata: AssetFile? {
        files.first(where: { $0.name == "core_metadata.json" })
    }

    /// Everything this app caches for one device.
    var displayFiles: [AssetFile] {
        [frontImage, sideImage, metadata].compactMap { $0 }
    }

    func url(for file: AssetFile) throws -> URL {
        let base = assetPath.hasSuffix("/") ? assetPath : assetPath + "/"
        guard let url = URL(string: "https://assets.openlogi.org/" + base + file.name) else {
            throw DeviceImageError.invalidURL
        }
        return url
    }
}

private struct AssetFile: Decodable {
    let name: String
    let bytes: Int
}
