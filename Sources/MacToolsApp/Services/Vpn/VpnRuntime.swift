import Foundation
import Observation

/// The three modes mihomo exposes; the strings are what `PATCH /configs` expects.
enum ProxyMode: String, CaseIterable, Identifiable {
    case rule
    case global
    case direct

    var id: String { rawValue }

    var title: String {
        switch self {
        case .rule: "规则"
        case .global: "全局"
        case .direct: "直连"
        }
    }
}

/// A selectable group the kernel reports, with the node it currently points at.
struct ProxyGroup: Identifiable, Equatable {
    let name: String
    let type: String
    let now: String?
    let nodes: [String]

    var id: String { name }

    var isSelectable: Bool { type == "Selector" }
}

/// One second of kernel traffic, kept for the chart.
struct TrafficSample: Identifiable, Equatable {
    let time: Date
    let up: Int
    let down: Int

    /// Derived from the timestamp so a point keeps its identity between refreshes; a fresh UUID
    /// per rebuild made every mark look new to Swift Charts, which then rebuilt all of them.
    var id: Int { Int((time.timeIntervalSince1970 * 1000).rounded()) }
}

/// The windows the traffic chart can show. Each one is bucketed into about sixty points so the
/// line stays readable at every zoom level.
enum TrafficWindow: String, CaseIterable, Identifiable {
    case oneMinute
    case fiveMinutes
    case tenMinutes
    case thirtyMinutes

    var id: String { rawValue }

    var title: String {
        switch self {
        case .oneMinute: "1 分钟"
        case .fiveMinutes: "5 分钟"
        case .tenMinutes: "10 分钟"
        case .thirtyMinutes: "30 分钟"
        }
    }

    var duration: TimeInterval {
        switch self {
        case .oneMinute: 60
        case .fiveMinutes: 5 * 60
        case .tenMinutes: 10 * 60
        case .thirtyMinutes: 30 * 60
        }
    }

    /// Always about sixty points, so every refresh slides the plot by the same 1/60 of its width
    /// instead of jumping a whole wider bucket.
    var bucketSeconds: TimeInterval { max(1, duration / 60) }
}

/// Chart-ready points for one window, with the axis cap they were measured against.
struct TrafficSeries {
    let points: [TrafficSample]
    let upper: Double
}

/// Something on screen that actually reads the live traffic. The sampling loops are stopped when
/// nothing subscribes, which removes the WebSocket and the `/connections` polling entirely.
enum TrafficConsumer: Hashable {
    case settingsWindow
    case menuBarPanel
    case menuBarRates
}

/// Live kernel state for the node picker, the mode switch and the traffic readout.
///
/// Everything here is read from the kernel API rather than parsed from subscriptions: the group
/// list, the selected node, delays and the per-second rates all come over HTTP / WebSocket. The
/// service attaches this object once the kernel is up and detaches it on stop, so the UI never
/// holds state from a dead process.
@Observable
@MainActor
final class VpnRuntime {
    private(set) var groups: [ProxyGroup] = []
    private(set) var mode: ProxyMode = .rule
    private(set) var uploadRate = 0
    private(set) var downloadRate = 0
    /// Node name → delay in milliseconds; `-1` means the last test failed.
    private(set) var delays: [String: Int] = [:]
    private(set) var isTestingDelays = false
    private(set) var lastError: String?

    /// Rolling per-second samples, newest last. Bounded so a long session cannot grow forever.
    private(set) var samples: [TrafficSample] = []
    /// Cumulative transfer since the kernel started.
    private(set) var totalUpload: Int64 = 0
    private(set) var totalDownload: Int64 = 0

    /// Half an hour at one sample per second, with a small margin.
    private static let maxSamples = 35 * 60

    /// Chart series per window, rebuilt only when a new sample arrives.
    @ObservationIgnored private var seriesCache: [TrafficWindow: TrafficSeries] = [:]
    /// Axis caps are sticky: raising is immediate, lowering waits for a sustained lull.
    @ObservationIgnored private var axisCaps: [TrafficWindow: Double] = [:]
    @ObservationIgnored private var capLowSince: [TrafficWindow: Date] = [:]

    @ObservationIgnored private var port: Int?
    @ObservationIgnored private var secret = ""
    @ObservationIgnored private var isAttached = false
    @ObservationIgnored private var trafficTask: Task<Void, Never>?
    @ObservationIgnored private var statsTask: Task<Void, Never>?
    /// Whoever currently shows live traffic. Kept across detach so a re-attach resumes sampling
    /// for whatever is still visible.
    @ObservationIgnored private var trafficConsumers: Set<TrafficConsumer> = []

    // MARK: - Attachment

    func attach(port: Int, secret: String) {
        detach()
        self.port = port
        self.secret = secret
        isAttached = true
        updateTrafficLoops()
        Task { await refresh() }
    }

    /// Registers or unregisters a live-traffic consumer. Sampling only runs while at least one is
    /// registered, so a closed settings window and a hidden menu bar item cost nothing.
    func setTrafficConsumer(_ consumer: TrafficConsumer, active: Bool) {
        let changed = active
            ? trafficConsumers.insert(consumer).inserted
            : trafficConsumers.remove(consumer) != nil
        guard changed else { return }
        updateTrafficLoops()
    }

    private func updateTrafficLoops() {
        guard isAttached else { return }
        if trafficConsumers.isEmpty {
            trafficTask?.cancel()
            trafficTask = nil
            statsTask?.cancel()
            statsTask = nil
            uploadRate = 0
            downloadRate = 0
        } else {
            if trafficTask == nil { startTrafficLoop() }
            if statsTask == nil { startStatsLoop() }
        }
    }

    func detach() {
        isAttached = false
        port = nil
        secret = ""
        trafficTask?.cancel()
        trafficTask = nil
        statsTask?.cancel()
        statsTask = nil
        groups = []
        mode = .rule
        uploadRate = 0
        downloadRate = 0
        delays = [:]
        isTestingDelays = false
        lastError = nil
        samples = []
        seriesCache = [:]
        axisCaps = [:]
        capLowSince = [:]
        totalUpload = 0
        totalDownload = 0
    }

    // MARK: - Reading

    func refresh() async {
        guard isAttached else { return }

        do {
            let data = try await request("/proxies")
            let decoded = try JSONDecoder().decode(ProxiesPayload.self, from: data)
            groups = decoded.proxies.compactMap { name, proxy in
                // Built-in groups are not part of the subscription and cannot be pinned to a
                // node in a way that survives a reload, so they are left out.
                guard name != "GLOBAL",
                      ["Selector", "URLTest", "Fallback", "LoadBalance"].contains(proxy.type)
                else { return nil }
                return ProxyGroup(
                    name: name,
                    type: proxy.type,
                    now: proxy.now,
                    nodes: (proxy.all ?? []).filter { !Self.isInfoNode($0) }
                )
            }
            .sorted { $0.name < $1.name }
            lastError = nil
        } catch {
            lastError = "读取节点失败：\(error.localizedDescription)"
        }

        if let data = try? await request("/configs"),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let raw = object["mode"] as? String,
           let parsed = ProxyMode(rawValue: raw) {
            mode = parsed
        }
    }

    // MARK: - Writing

    /// Providers inject banner rows into the node list — quota, reset countdown, expiry and
    /// upgrade reminders. They carry a real server address but are not nodes to pick.
    static func isInfoNode(_ name: String) -> Bool {
        ["剩余流量", "距离下次重置剩余", "套餐到期", "如果很少节点可用", "建议每天更新一次订阅"]
            .contains { name.contains($0) }
    }

    /// The picker's synthetic first entry.
    static let automaticNode = "自动切换"

    /// Tests the group, then pins the select group to the fastest reachable node.
    func selectAutomatic(in group: ProxyGroup) async {
        await testDelays(in: group.name)

        let best = group.nodes
            .compactMap { node -> (node: String, delay: Int)? in
                guard let delay = delays[node], delay > 0 else { return nil }
                return (node, delay)
            }
            .min { $0.delay < $1.delay }

        guard let best else {
            lastError = "自动切换失败：没有可用节点"
            return
        }
        await select(node: best.node, in: group.name)
    }

    func select(node: String, in group: String) async {
        do {
            _ = try await request(
                "/proxies/\(Self.encoded(group))",
                method: "PUT",
                body: ["name": node]
            )
            await refresh()
        } catch {
            lastError = "切换节点失败：\(error.localizedDescription)"
        }
    }

    func setMode(_ newMode: ProxyMode) async {
        let previous = mode
        mode = newMode
        do {
            _ = try await request("/configs", method: "PATCH", body: ["mode": newMode.rawValue])
            lastError = nil
        } catch {
            mode = previous
            lastError = "切换模式失败：\(error.localizedDescription)"
        }
    }

    /// Tests every node in the group in one call; results land in `delays`.
    func testDelays(in group: String) async {
        guard !isTestingDelays else { return }
        isTestingDelays = true
        defer { isTestingDelays = false }

        let path = "/group/\(Self.encoded(group))/delay"
            + "?url=http%3A%2F%2Fwww.gstatic.com%2Fgenerate_204&timeout=3000"
        do {
            let data = try await request(path)
            let result = try JSONDecoder().decode([String: Int].self, from: data)
            for (node, milliseconds) in result {
                delays[node] = milliseconds > 0 ? milliseconds : -1
            }
            lastError = nil
        } catch {
            lastError = "测速失败：\(error.localizedDescription)"
        }
    }

    // MARK: - Traffic

    private func startTrafficLoop() {
        trafficTask?.cancel()
        trafficTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let url = self.trafficURL else { return }
                let socket = URLSession.shared.webSocketTask(with: url)
                socket.resume()

                while !Task.isCancelled {
                    do {
                        let message = try await socket.receive()
                        switch message {
                        case let .string(text):
                            self.ingestTraffic(Data(text.utf8))
                        case let .data(data):
                            self.ingestTraffic(data)
                        @unknown default:
                            break
                        }
                    } catch {
                        break
                    }
                }

                socket.cancel(with: .goingAway, reason: nil)
                // A kernel restart closes the socket; keep trying until detached.
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func ingestTraffic(_ data: Data) {
        guard let payload = try? JSONDecoder().decode(TrafficPayload.self, from: data) else { return }
        uploadRate = payload.up
        downloadRate = payload.down

        samples.append(TrafficSample(time: Date(), up: payload.up, down: payload.down))
        if samples.count > Self.maxSamples {
            samples.removeFirst(samples.count - Self.maxSamples)
        }
        seriesCache.removeAll(keepingCapacity: true)
    }

    /// Chart points and axis cap for one window. The inputs only change when a sample arrives, so
    /// the result is cached per window and recomputed on the next read after `ingestTraffic`.
    func trafficSeries(for window: TrafficWindow) -> TrafficSeries {
        if let cached = seriesCache[window] {
            return cached
        }
        let points = Self.fold(samples: samples, into: window)
        let peak = points.map { Double(max($0.up, $0.down)) }.max() ?? 0
        let upper = axisUpper(for: peak, window: window, at: points.last?.time ?? Date())
        let series = TrafficSeries(points: points, upper: upper)
        seriesCache[window] = series
        return series
    }

    /// Peak-per-bucket points for the closed buckets, then the still-open bucket as its raw
    /// samples. Folding the open bucket into a peak would make the newest point climb for a whole
    /// bucket and collapse at the next boundary; keeping the raw tail lets the plot reach `now`.
    private static func fold(samples: [TrafficSample], into window: TrafficWindow) -> [TrafficSample] {
        guard let newest = samples.last else { return [] }
        let cutoff = newest.time.addingTimeInterval(-window.duration)
        let recent = samples.filter { $0.time >= cutoff }
        guard let first = recent.first else { return [] }

        let bucket = window.bucketSeconds
        var points: [TrafficSample] = []
        var currentBucket = Int(first.time.timeIntervalSince1970 / bucket)
        var peakUp = first.up
        var peakDown = first.down
        var bucketEnd = first.time
        var open = [first]

        for sample in recent.dropFirst() {
            let index = Int(sample.time.timeIntervalSince1970 / bucket)
            if index != currentBucket {
                points.append(TrafficSample(time: bucketEnd, up: peakUp, down: peakDown))
                currentBucket = index
                peakUp = sample.up
                peakDown = sample.down
                bucketEnd = sample.time
                open = [sample]
            } else {
                peakUp = max(peakUp, sample.up)
                peakDown = max(peakDown, sample.down)
                bucketEnd = sample.time
                open.append(sample)
            }
        }
        points.append(contentsOf: open)
        return points
    }

    // MARK: - Axis cap

    /// 100K, 500K, 1M, 5M, 10M, 50M, 100M, 500M bytes per second.
    private static let axisTiers: [Double] = [
        102_400,
        512_000,
        1_048_576,
        5_242_880,
        10_485_760,
        52_428_800,
        104_857_600,
        524_288_000
    ]

    /// How long the peak has to stay below the next lower tier before the axis drops to it.
    private static let capHoldDown: TimeInterval = 10

    /// The smallest tier that still leaves headroom above `peak`. Raising is immediate so a burst
    /// is never clipped; lowering waits for a lull, because a single peak sliding out of the
    /// window otherwise re-scaled the whole plot (and re-laid out its labels) every few seconds.
    private func axisUpper(for peak: Double, window: TrafficWindow, at time: Date) -> Double {
        let needed = peak * 1.2
        let wanted = Self.axisTiers.first { $0 >= needed } ?? needed
        guard let current = axisCaps[window] else {
            axisCaps[window] = wanted
            return wanted
        }
        if wanted >= current {
            if wanted > current {
                axisCaps[window] = wanted
            }
            capLowSince[window] = nil
            return axisCaps[window] ?? current
        }
        if let since = capLowSince[window] {
            guard time.timeIntervalSince(since) >= Self.capHoldDown else { return current }
            axisCaps[window] = wanted
            capLowSince[window] = nil
            return wanted
        }
        capLowSince[window] = time
        return current
    }

    // MARK: - Connection stats

    /// Reads the cumulative totals; the chart gets its data from the WebSocket instead, so the
    /// poll only has to be fast enough for a readout that changes slowly.
    private func startStatsLoop() {
        statsTask?.cancel()
        statsTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.isAttached else { return }
                await self.refreshStats()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func refreshStats() async {
        if let data = try? await request("/connections"),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let value = object["uploadTotal"] as? NSNumber {
                totalUpload = value.int64Value
            }
            if let value = object["downloadTotal"] as? NSNumber {
                totalDownload = value.int64Value
            }
        }
    }

    private var trafficURL: URL? {
        guard let port else { return nil }
        var components = URLComponents()
        components.scheme = "ws"
        components.host = "127.0.0.1"
        components.port = port
        components.path = "/traffic"
        components.queryItems = [URLQueryItem(name: "token", value: secret)]
        return components.url
    }

    // MARK: - HTTP

    private func request(
        _ path: String,
        method: String = "GET",
        body: [String: Any]? = nil
    ) async throws -> Data {
        guard isAttached, let port else { throw VpnRuntimeError.notRunning }
        guard let url = URL(string: "http://127.0.0.1:\(port)\(path)") else {
            throw VpnRuntimeError.badURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 10
        request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw VpnRuntimeError.status(http.statusCode)
        }
        return data
    }

    /// Percent-encodes a group name for use as a single path segment.
    private static func encoded(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? value
    }

    private struct ProxiesPayload: Decodable {
        struct Proxy: Decodable {
            let type: String
            let now: String?
            let all: [String]?
        }

        let proxies: [String: Proxy]
    }

    private struct TrafficPayload: Decodable {
        let up: Int
        let down: Int
    }
}

enum VpnRuntimeError: LocalizedError {
    case notRunning
    case badURL
    case status(Int)

    var errorDescription: String? {
        switch self {
        case .notRunning: "内核未运行"
        case .badURL: "请求地址无效"
        case let .status(code): "内核返回 HTTP \(code)"
        }
    }
}