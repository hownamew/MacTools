import Foundation
import Observation

/// Support-directory layout, kept outside the main-actor stores so the model struct can resolve
/// its own file path without hopping actors.
enum VpnPaths {
    static let supportDirectory = FileManager.default
        .homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/MacTools/vpn", isDirectory: true)
    static let profilesDirectory = supportDirectory.appendingPathComponent("profiles", isDirectory: true)
}

/// One saved subscription: where it came from, where its downloaded copy lives, and when that
/// copy was last refreshed.
struct VpnSubscription: Codable, Identifiable, Equatable {
    let id: UUID
    var name: String
    var url: String
    var updatedAt: Date?

    /// Traffic and expiry reported by the provider's `subscription-userinfo` header. All nil
    /// when the provider does not send one, in which case the row simply omits the quota.
    var upload: Int64?
    var download: Int64?
    var total: Int64?
    var expire: Date?

    /// When the provider's quota resets, derived from the 「距离下次重置剩余：N 天」 info node in
    /// the downloaded profile. Nil for providers that do not publish one.
    var resetAt: Date?

    /// The downloaded YAML inside the VPN support directory. The kernel reads it as a
    /// file-backed proxy provider, so the file name never has to follow the subscription title.
    var profileURL: URL {
        VpnPaths.profilesDirectory.appendingPathComponent("\(id.uuidString).yaml")
    }

    /// Upload plus download, when the provider reports a quota at all.
    var used: Int64? {
        guard let total, total > 0 else { return nil }
        return (upload ?? 0) + (download ?? 0)
    }

    var usedFraction: Double? {
        guard let used, let total, total > 0 else { return nil }
        return min(max(Double(used) / Double(total), 0), 1)
    }
}

/// The `subscription-userinfo` response header, e.g.
/// `upload=1234; download=5678; total=1000000; expire=1767225600`.
struct SubscriptionUserInfo: Equatable {
    var upload: Int64?
    var download: Int64?
    var total: Int64?
    var expire: Date?

    init(header: String?) {
        guard let header else { return }
        for pair in header.split(separator: ";") {
            let parts = pair.split(separator: "=", maxSplits: 1)
            guard parts.count == 2,
                  let value = Int64(parts[1].trimmingCharacters(in: .whitespaces))
            else { continue }
            switch parts[0].trimmingCharacters(in: .whitespaces).lowercased() {
            case "upload": upload = value
            case "download": download = value
            case "total": total = value > 0 ? value : nil
            case "expire": expire = value > 0 ? Date(timeIntervalSince1970: TimeInterval(value)) : nil
            default: break
            }
        }
    }
}

/// The subscription list and the downloads behind it.
///
/// Mihomo treats each saved subscription as a *proxy provider* (`type: file`), which is why the
/// YAML is stored verbatim and never parsed here: node names, groups and options all come back
/// from the kernel API. This store only owns the list, the files and their refresh schedule.
@Observable
@MainActor
final class VpnSubscriptionStore {
    private(set) var items: [VpnSubscription] = []
    private(set) var activeID: UUID?
    private(set) var isUpdating = false
    /// The result of the last add / update / delete, shown as a caption under the section.
    private(set) var message: String?
    private(set) var isFailure = false

    /// Signals that the profile the kernel should be using has changed.
    var onChange: (() -> Void)?

    /// How often saved subscriptions are refreshed while the app runs.
    static let autoUpdateInterval: TimeInterval = 12 * 60 * 60

    static let profilesDirectory = VpnPaths.profilesDirectory

    private static var indexURL: URL {
        VpnPaths.supportDirectory.appendingPathComponent("subscriptions.json")
    }

    @ObservationIgnored private var autoUpdateTask: Task<Void, Never>?

    init() {
        load()
    }

    // MARK: - Reading

    var active: VpnSubscription? {
        items.first { $0.id == activeID }
    }

    /// The downloaded copy the kernel should load, when the active subscription has one.
    var activeProfileURL: URL? {
        guard let active, FileManager.default.fileExists(atPath: active.profileURL.path) else {
            return nil
        }
        return active.profileURL
    }

    func host(of subscription: VpnSubscription) -> String {
        URL(string: subscription.url)?.host ?? subscription.url
    }

    // MARK: - Editing

    /// Downloads the subscription and makes it the active one.
    @discardableResult
    func add(urlString: String, name: String) async throws -> VpnSubscription {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host != nil
        else { throw VpnSubscriptionError.invalidURL }

        guard !items.contains(where: { $0.url == trimmed }) else {
            throw VpnSubscriptionError.alreadyExists
        }

        isUpdating = true
        defer { isUpdating = false }

        let download = try await download(url)
        let subscription = VpnSubscription(
            id: UUID(),
            name: name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? (url.host ?? "订阅")
                : name.trimmingCharacters(in: .whitespacesAndNewlines),
            url: trimmed,
            updatedAt: Date(),
            upload: download.userInfo.upload,
            download: download.userInfo.download,
            total: download.userInfo.total,
            expire: download.userInfo.expire,
            resetAt: download.resetAt
        )
        try writeProfile(download.text, for: subscription.id)

        items.append(subscription)
        activeID = subscription.id
        save()
        message = "已添加「\(subscription.name)」"
        isFailure = false
        onChange?()
        return subscription
    }

    func activate(id: UUID) {
        guard items.contains(where: { $0.id == id }), activeID != id else { return }
        activeID = id
        save()
        onChange?()
    }

    /// Removes the subscription and its downloaded copy.
    func remove(id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        let removed = items.remove(at: index)
        try? FileManager.default.removeItem(at: removed.profileURL)

        if activeID == id {
            activeID = items.first?.id
        }
        save()
        message = "已删除「\(removed.name)」"
        isFailure = false
        onChange?()
    }

    func update(id: UUID) async {
        guard let subscription = items.first(where: { $0.id == id }) else { return }
        do {
            try await fetchAndStore(subscription)
            message = nil
            isFailure = false
            onChange?()
        } catch {
            message = error.localizedDescription
            isFailure = true
        }
    }

    /// Refreshes every subscription; stops at the first failure but keeps what already succeeded.
    func updateAll() async {
        guard !items.isEmpty, !isUpdating else { return }
        isUpdating = true
        defer { isUpdating = false }

        var failures = 0
        for subscription in items {
            do {
                try await fetchAndStore(subscription)
            } catch {
                failures += 1
                message = error.localizedDescription
                isFailure = true
            }
        }

        if failures == 0 {
            message = nil
            isFailure = false
        }
        onChange?()
    }

    // MARK: - Auto update

    /// Checks once every five minutes whether the twelve-hour interval has elapsed.
    func startAutoUpdate() {
        guard autoUpdateTask == nil else { return }
        autoUpdateTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(300))
                guard let self, !self.items.isEmpty else { continue }
                guard UserDefaults.standard.object(forKey: PreferenceKey.vpnAutoUpdate) as? Bool ?? true
                else { continue }

                let now = Date()
                let due = self.items.contains { subscription in
                    guard let updatedAt = subscription.updatedAt else { return true }
                    return now.timeIntervalSince(updatedAt) >= Self.autoUpdateInterval
                }
                if due {
                    await self.updateAll()
                }
            }
        }
    }

    // MARK: - Download

    private func fetchAndStore(_ subscription: VpnSubscription) async throws {
        guard let url = URL(string: subscription.url) else {
            throw VpnSubscriptionError.invalidURL
        }
        let download = try await download(url)
        try writeProfile(download.text, for: subscription.id)

        if let index = items.firstIndex(where: { $0.id == subscription.id }) {
            items[index].updatedAt = Date()
            items[index].upload = download.userInfo.upload
            items[index].download = download.userInfo.download
            items[index].total = download.userInfo.total
            items[index].expire = download.userInfo.expire
            items[index].resetAt = download.resetAt
            save()
        }
    }

    private struct DownloadedProfile {
        let text: String
        let userInfo: SubscriptionUserInfo
        let resetAt: Date?
    }

    private func download(_ url: URL) async throws -> DownloadedProfile {
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        // Providers hand back a full Clash YAML only to clients they recognise; without this
        // some links answer with the base64 share format instead.
        request.setValue("clash.meta", forHTTPHeaderField: "User-Agent")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw VpnSubscriptionError.downloadFailed(error.localizedDescription)
        }

        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw VpnSubscriptionError.downloadFailed("HTTP \(http.statusCode)")
        }
        guard !data.isEmpty else { throw VpnSubscriptionError.emptyResponse }
        guard let text = String(data: data, encoding: .utf8) else {
            throw VpnSubscriptionError.notYAML
        }
        guard isClashConfig(text) else { throw VpnSubscriptionError.notYAML }

        let header = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "subscription-userinfo")
        return DownloadedProfile(
            text: text,
            userInfo: SubscriptionUserInfo(header: header),
            resetAt: Self.resetDate(in: text)
        )
    }

    /// The quota reset day, published by many providers as a pseudo node named
    /// 「距离下次重置剩余：17 天」. The profile only carries the remaining days, so the date is
    /// anchored to the download time; a stale copy drifts by however long it has been sitting
    /// around, which is why the store refreshes every twelve hours.
    private static func resetDate(in text: String) -> Date? {
        guard let regex = resetPattern else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              let daysRange = Range(match.range(at: 1), in: text),
              let days = Int(text[daysRange])
        else { return nil }
        return Calendar.current.date(byAdding: .day, value: days, to: Date())
    }

    private static let resetPattern = try? NSRegularExpression(
        pattern: #"距离下次重置剩余\s*[：:]\s*(\d+)\s*天"#
    )

    /// A Clash profile always carries a `proxies:` or `proxy-providers:` block; anything else
    /// (a base64 share list, an HTML error page) cannot be used as a provider.
    private func isClashConfig(_ text: String) -> Bool {
        text.range(of: #"(?m)^\s*(proxies|proxy-providers)\s*:"#, options: .regularExpression) != nil
    }

    private func writeProfile(_ text: String, for id: UUID) throws {
        try FileManager.default.createDirectory(
            at: Self.profilesDirectory,
            withIntermediateDirectories: true
        )
        try text.write(to: VpnSubscriptionStore.profileURL(for: id), atomically: true, encoding: .utf8)
    }

    // MARK: - Persistence

    private struct Index: Codable {
        var activeID: UUID?
        var items: [VpnSubscription]
    }

    private func load() {
        guard let data = try? Data(contentsOf: Self.indexURL),
              let index = try? JSONDecoder().decode(Index.self, from: data)
        else { return }

        items = index.items
        activeID = index.activeID ?? index.items.first?.id
    }

    private func save() {
        let index = Index(activeID: activeID, items: items)
        do {
            try FileManager.default.createDirectory(
                at: VpnPaths.supportDirectory,
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(index).write(to: Self.indexURL, options: .atomic)
        } catch {
            message = "订阅列表保存失败：\(error.localizedDescription)"
            isFailure = true
        }
    }

    static func profileURL(for id: UUID) -> URL {
        profilesDirectory.appendingPathComponent("\(id.uuidString).yaml")
    }
}

enum VpnSubscriptionError: LocalizedError {
    case invalidURL
    case alreadyExists
    case emptyResponse
    case notYAML
    case downloadFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            "订阅链接无效，请粘贴 http 或 https 地址。"
        case .alreadyExists:
            "该订阅已在列表中。"
        case .emptyResponse:
            "订阅返回了空内容。"
        case .notYAML:
            "返回内容不是 Clash / Mihomo 配置，可能该链接需要转换为订阅格式。"
        case let .downloadFailed(reason):
            "下载失败：\(reason)"
        }
    }
}