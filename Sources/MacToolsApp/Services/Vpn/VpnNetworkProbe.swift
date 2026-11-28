import CFNetwork
import Foundation
import Observation

/// One site on the test board. The four defaults are fixed; anything the user adds is stored
/// separately and can be removed again.
struct SiteProbeTarget: Identifiable, Codable, Equatable {
    let name: String
    let url: String

    var id: String { url }

    static let defaults = [
        SiteProbeTarget(name: "Google", url: "https://www.google.com"),
        SiteProbeTarget(name: "GitHub", url: "https://github.com"),
        SiteProbeTarget(name: "ChatGPT", url: "https://chatgpt.com"),
        SiteProbeTarget(name: "TikTok", url: "https://www.tiktok.com"),
    ]
}

/// One column of a site row: idle, in flight, a latency, or why it failed.
enum ProbeOutcome: Equatable {
    case idle
    case running
    case success(Int)
    case failure(String)
}

/// What the geo-IP lookup reports for the current exit node.
struct ExitInfo: Equatable {
    let ip: String
    let countryCode: String
    let countryName: String
    let region: String
    let city: String
    let isp: String?
    let organization: String?
    let asn: Int?
    let asnOrganization: String?
    let timezone: String?

    /// "香港" — the country code resolved to the user's language.
    var origin: String {
        Locale.current.localizedString(forRegionCode: countryCode)
            ?? (countryName.isEmpty ? "未知" : countryName)
    }

    /// Region and city, e.g. "Hong Kong · Central".
    var position: String {
        let places = [region, city].filter { !$0.isEmpty }
        return places.isEmpty ? "—" : places.joined(separator: " · ")
    }

    /// Country plus region/city on one line.
    var location: String {
        let place = position
        return place == "—" ? origin : "\(origin) · \(place)"
    }

}

/// Site reachability and exit-IP lookups.
///
/// The two columns mean exactly what they say: "直连" forces an empty proxy dictionary so the
/// system proxy is ignored, while "代理" talks to the kernel's mixed port directly, so the
/// result is valid even when the system proxy toggle is off.
@Observable
@MainActor
final class VpnNetworkProbe {
    struct SiteResult: Equatable {
        var direct: ProbeOutcome = .idle
        var proxy: ProbeOutcome = .idle
    }

    private(set) var results: [String: SiteResult] = [:]
    private(set) var isTestingAll = false
    private(set) var exitInfo: ExitInfo?
    private(set) var isFetchingExit = false
    private(set) var exitError: String?
    private(set) var exitUpdatedAt: Date?

    /// Sites the user added on top of the fixed defaults.
    private(set) var customTargets: [SiteProbeTarget]

    /// Every site on the board, defaults first.
    var targets: [SiteProbeTarget] { SiteProbeTarget.defaults + customTargets }

    private static let customTargetsKey = "vpn.probe.customTargets"

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.customTargetsKey),
           let saved = try? JSONDecoder().decode([SiteProbeTarget].self, from: data) {
            customTargets = saved
        } else {
            customTargets = []
        }
    }

    /// Adds a user site; returns an error message when the input cannot be used.
    @discardableResult
    func addTarget(name: String, urlString: String) -> String? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let urlString = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return "请填写名称" }
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host() != nil else {
            return "请输入以 http:// 或 https:// 开头的网址"
        }
        guard !targets.contains(where: { $0.url == urlString }) else { return "该网站已在列表中" }

        customTargets.append(SiteProbeTarget(name: name, url: urlString))
        saveTargets()
        return nil
    }

    func removeTarget(id: String) {
        customTargets.removeAll { $0.id == id }
        results[id] = nil
        saveTargets()
    }

    private func saveTargets() {
        guard let data = try? JSONEncoder().encode(customTargets) else { return }
        UserDefaults.standard.set(data, forKey: Self.customTargetsKey)
    }

    /// How often the exit IP is re-read while the kernel runs.
    static let exitRefreshInterval: TimeInterval = 300

    @ObservationIgnored private var port: Int?
    @ObservationIgnored private var exitRefreshTask: Task<Void, Never>?
    /// Whether the periodic exit lookup is wanted. The exit IP is only drawn on the dashboard,
    /// so the refresh stays off until that view reports it is on screen — a launch that never
    /// opens the window costs no network wakeups.
    @ObservationIgnored private var wantsExitRefresh = false

    var isAttached: Bool { port != nil }

    func attach(port: Int) {
        self.port = port
        if wantsExitRefresh {
            startExitRefresh()
        }
    }

    /// Stops or resumes the exit lookup without detaching from the kernel.
    ///
    /// Resuming reads immediately, so reopening the window shows a fresh node rather than the
    /// value from the last time it was on screen.
    func setExitRefreshActive(_ active: Bool) {
        guard wantsExitRefresh != active else { return }
        wantsExitRefresh = active
        if active {
            if port != nil {
                startExitRefresh()
            }
        } else {
            exitRefreshTask?.cancel()
            exitRefreshTask = nil
        }
    }

    func detach() {
        port = nil
        isTestingAll = false
        isFetchingExit = false
        exitRefreshTask?.cancel()
        exitRefreshTask = nil
    }

    /// Reads the exit IP now and then once every five minutes until detached.
    private func startExitRefresh() {
        exitRefreshTask?.cancel()
        exitRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.port != nil else { return }
                await self.fetchExitInfo()
                try? await Task.sleep(for: .seconds(Self.exitRefreshInterval))
            }
        }
    }

    func result(for target: SiteProbeTarget) -> SiteResult {
        results[target.id] ?? SiteResult()
    }

    // MARK: - Site tests

    func test(_ target: SiteProbeTarget) async {
        results[target.id] = SiteResult(direct: .running, proxy: .running)

        async let direct = measure(urlString: target.url, viaProxy: false)
        async let proxy = measure(urlString: target.url, viaProxy: true)
        results[target.id] = SiteResult(direct: await direct, proxy: await proxy)
    }

    /// Runs every target in parallel; each row fills in as soon as its two requests finish.
    func testAll(targets: [SiteProbeTarget]) async {
        guard !isTestingAll else { return }
        isTestingAll = true
        defer { isTestingAll = false }

        await withTaskGroup(of: Void.self) { group in
            for target in targets {
                group.addTask { await self.test(target) }
            }
        }
    }

    // MARK: - Exit IP

    func fetchExitInfo() async {
        guard let port else {
            exitError = "内核未运行"
            return
        }
        isFetchingExit = true
        exitError = nil
        defer { isFetchingExit = false }

        do {
            let (data, http) = try await fetch(
                url: URL(string: "https://api.ip.sb/geoip")!,
                port: port,
                timeout: 8
            )
            guard (200..<300).contains(http.statusCode) else {
                throw ProbeError.status(http.statusCode)
            }
            let payload = try JSONDecoder().decode(ExitPayload.self, from: data)
            exitInfo = ExitInfo(
                ip: payload.ip,
                countryCode: payload.countryCode ?? "",
                countryName: payload.country ?? "",
                region: payload.region ?? "",
                city: payload.city ?? "",
                isp: payload.isp,
                organization: payload.organization,
                asn: payload.asn,
                asnOrganization: payload.asnOrganization,
                timezone: payload.timezone
            )
            exitUpdatedAt = Date()
            exitError = nil
        } catch {
            exitError = "查询失败：\(error.localizedDescription)"
        }
    }

    // MARK: - Requests

    private func measure(urlString: String, viaProxy: Bool) async -> ProbeOutcome {
        guard let url = URL(string: urlString) else { return .failure("地址无效") }
        if viaProxy, port == nil { return .failure("内核未运行") }

        let start = Date()
        do {
            let (_, http) = try await fetch(url: url, port: viaProxy ? port : nil, timeout: viaProxy ? 8 : 4)
            let milliseconds = max(1, Int(Date().timeIntervalSince(start) * 1000))
            guard (200..<400).contains(http.statusCode) else {
                return .failure("HTTP \(http.statusCode)")
            }
            return .success(milliseconds)
        } catch let error as URLError where error.code == .timedOut {
            return .failure("超时")
        } catch {
            return .failure("失败")
        }
    }

    private func fetch(url: URL, port: Int?, timeout: TimeInterval) async throws -> (Data, HTTPURLResponse) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.waitsForConnectivity = false

        if let port {
            configuration.connectionProxyDictionary = [
                kCFNetworkProxiesHTTPEnable: true,
                kCFNetworkProxiesHTTPProxy: "127.0.0.1",
                kCFNetworkProxiesHTTPPort: port,
                kCFNetworkProxiesHTTPSEnable: true,
                kCFNetworkProxiesHTTPSProxy: "127.0.0.1",
                kCFNetworkProxiesHTTPSPort: port,
            ]
        } else {
            // An empty dictionary means "no proxy", so the direct column never borrows the
            // system proxy the kernel may be behind.
            configuration.connectionProxyDictionary = [:]
        }

        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: url)
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 "
                + "(KHTML, like Gecko) Version/17.0 Safari/605.1.15",
            forHTTPHeaderField: "User-Agent"
        )

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw ProbeError.noResponse }
        return (data, http)
    }

    private struct ExitPayload: Decodable {
        let ip: String
        let country: String?
        let countryCode: String?
        let region: String?
        let city: String?
        let isp: String?
        let organization: String?
        let asn: Int?
        let asnOrganization: String?
        let timezone: String?

        enum CodingKeys: String, CodingKey {
            case ip
            case country
            case countryCode = "country_code"
            case region
            case city
            case isp
            case organization
            case asn
            case asnOrganization = "asn_organization"
            case timezone
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            ip = try container.decode(String.self, forKey: .ip)
            country = try container.decodeIfPresent(String.self, forKey: .country)
            countryCode = try container.decodeIfPresent(String.self, forKey: .countryCode)
            region = try container.decodeIfPresent(String.self, forKey: .region)
            city = try container.decodeIfPresent(String.self, forKey: .city)
            isp = try container.decodeIfPresent(String.self, forKey: .isp)
            organization = try container.decodeIfPresent(String.self, forKey: .organization)
            asnOrganization = try container.decodeIfPresent(String.self, forKey: .asnOrganization)
            timezone = try container.decodeIfPresent(String.self, forKey: .timezone)

            // ip.sb reports the ASN as a number, but older mirrors send it as "AS13335".
            if let number = try? container.decodeIfPresent(Int.self, forKey: .asn) {
                asn = number
            } else if let text = try? container.decodeIfPresent(String.self, forKey: .asn) {
                asn = Int(text.replacingOccurrences(of: "AS", with: ""))
            } else {
                asn = nil
            }
        }
    }
}

enum ProbeError: LocalizedError {
    case noResponse
    case status(Int)

    var errorDescription: String? {
        switch self {
        case .noResponse: "没有收到 HTTP 响应"
        case let .status(code): "HTTP \(code)"
        }
    }
}