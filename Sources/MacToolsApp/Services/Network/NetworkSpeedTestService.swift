import Foundation
import Observation

/// One point on the live chart. Both directions share a timestamp so the two charts stay aligned.
struct SpeedSample: Identifiable, Equatable {
    let time: Date
    let downloadMbps: Double
    let uploadMbps: Double

    var id: Int { Int((time.timeIntervalSince1970 * 1000).rounded()) }
}

/// The newest finished network test, persisted so the pane reports something after a relaunch.
struct NetworkTestResult: Codable, Equatable {
    var date: Date
    var pingMilliseconds: Double?
    var jitterMilliseconds: Double?
    var downloadMbps: Double
    var uploadMbps: Double
    var interfaceName: String
    var backend: String
    var publicIP: String?
    var organization: String?
    var asn: String?
    var location: String?
    var nodeLocation: String?
}

/// Drives one broadband speed test.
///
/// Throughput comes from a mainland CDN edge reached with several parallel flows — `networkQuality`
/// steers its own test to Apple's Tokyo edge on some mainland links and then reports a fraction of
/// the line's capacity. The system tool and Cloudflare remain as fallbacks, and the live curve comes
/// from the kernel's interface counters because every backend reports only a final summary.
@Observable
@MainActor
final class NetworkSpeedTestService {
    enum Phase: Equatable {
        case idle
        case measuringLatency
        case downloading
        case finished
        case failed(String)
    }

    private(set) var phase: Phase = .idle
    private(set) var pingMilliseconds: Double?
    private(set) var jitterMilliseconds: Double?
    private(set) var downloadMbps: Double?
    private(set) var uploadMbps: Double?
    private(set) var liveDownloadMbps: Double = 0
    private(set) var liveUploadMbps: Double = 0
    private(set) var samples: [SpeedSample] = []
    private(set) var elapsed: TimeInterval = 0
    private(set) var interfaceName: String
    private(set) var localAddress: String?
    private(set) var backendLabel = "直连 CDN"
    private(set) var linkInfo: NetworkLinkInfo?
    private(set) var isLoadingLinkInfo = false
    private(set) var statusText = "准备就绪"
    private(set) var isShowingLastResult = false
    private(set) var lastResult: NetworkTestResult?

    @ObservationIgnored private let domestic = DomesticThroughputTester()
    @ObservationIgnored private let runner = NetworkQualityRunner()
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var lastCounters: InterfaceCounters?
    @ObservationIgnored private var startedAt: Date?
    @ObservationIgnored private var isCancelled = false

    var isRunning: Bool {
        phase == .measuringLatency || phase == .downloading
    }

    /// What the needle follows: the finished download figure, otherwise whichever direction is
    /// currently being measured.
    var gaugeMbps: Double {
        if let downloadMbps, phase == .finished { return downloadMbps }
        if let downloadMbps, !isRunning { return downloadMbps }
        return phase == .downloading ? liveDownloadMbps : liveUploadMbps
    }

    init() {
        interfaceName = InterfaceThroughputSampler.defaultInterface()
        localAddress = InterfaceThroughputSampler.ipv4Address(of: interfaceName)
        if let data = UserDefaults.standard.data(forKey: PreferenceKey.speedTestNetworkResult),
           let result = try? JSONDecoder().decode(NetworkTestResult.self, from: data) {
            lastResult = result
            show(result)
            isShowingLastResult = true
            statusText = "上次测速 · \(Self.timestamp(result.date))"
        }
    }

    func start() {
        guard !isRunning else { return }
        isCancelled = false
        isShowingLastResult = false
        samples.removeAll()
        phase = .measuringLatency
        elapsed = 0
        startedAt = Date()
        pingMilliseconds = nil
        jitterMilliseconds = nil
        downloadMbps = nil
        uploadMbps = nil
        liveDownloadMbps = 0
        liveUploadMbps = 0
        backendLabel = "直连 CDN"
        statusText = "正在测量时延…"

        interfaceName = InterfaceThroughputSampler.defaultInterface()
        localAddress = InterfaceThroughputSampler.ipv4Address(of: interfaceName)
        lastCounters = InterfaceThroughputSampler.counters(for: interfaceName)
        startTimer()

        task = Task { [weak self] in
            guard let self else { return }
            await self.runTest()
        }
    }

    func cancel() {
        guard isRunning else { return }
        isCancelled = true
        domestic.stop()
        runner.stop()
        task?.cancel()
        task = nil
        stopTimer()
        phase = .idle
        statusText = "已取消"
    }

    /// Populates the node cards as soon as the pane appears, so IP and ISP are never blank before
    /// the first run. Refreshes again naturally after a test changes the backend.
    func loadLinkInfo() {
        guard !isRunning, !isLoadingLinkInfo else { return }
        isLoadingLinkInfo = true
        Task {
            let info = await NetworkLinkInfoLoader.fetch(serverHost: serverHost)
            if let info {
                linkInfo = info
            }
            isLoadingLinkInfo = false
        }
    }

    private var serverHost: String {
        backendLabel.contains("Cloudflare")
            ? NetworkLinkInfoLoader.cloudflareHost
            : NetworkLinkInfoLoader.appleHost
    }

    private func runTest() async {
        // The metadata request runs beside the latency probe; it only decorates the result, so a
        // slow or blocked endpoint never delays the measurement itself.
        async let metadataTask = NetworkLinkInfoLoader.fetch(serverHost: serverHost)

        if let latency = await NetworkLatencyProbe.measure() {
            guard !isCancelled else { return }
            pingMilliseconds = latency.average
            jitterMilliseconds = latency.jitter
        }

        guard !isCancelled else { return }
        phase = .downloading
        statusText = "正在测速（约 20–40 秒）…"

        let metadata = await metadataTask
        if let metadata {
            linkInfo = metadata
        }

        var result: NetworkTestResult?

        // Primary backend: the same CDN host the system tool uses, but left to the system resolver
        // so it lands on the nearest mainland edge, with one proxy-free connection per flow.
        do {
            let measured = try await domestic.measure()
            result = NetworkTestResult(
                date: Date(),
                pingMilliseconds: pingMilliseconds,
                jitterMilliseconds: jitterMilliseconds,
                downloadMbps: measured.downloadBitsPerSecond / 1_000_000,
                uploadMbps: measured.uploadBitsPerSecond / 1_000_000,
                interfaceName: interfaceName,
                backend: "直连 CDN",
                publicIP: metadata?.publicIP,
                organization: metadata?.organization,
                asn: metadata?.asn,
                location: metadata?.location,
                nodeLocation: metadata?.nodeLocation
            )
        } catch NetworkSpeedTestError.cancelled {
            return
        } catch {
            domestic.stop()
            backendLabel = "系统 networkQuality"
        }

        if result == nil, runner.isAvailable {
            do {
                let measured = try await runner.run()

                // Apple picks the measurement endpoint per run, so resolve the one actually used
                // instead of the host guessed from the config domain.
                var nodeLocation = metadata?.nodeLocation
                if let endpoint = measured.testEndpoint,
                   let place = await NetworkLinkInfoLoader.nodeLocation(host: endpoint) {
                    nodeLocation = place
                }

                result = NetworkTestResult(
                    date: Date(),
                    pingMilliseconds: pingMilliseconds,
                    jitterMilliseconds: jitterMilliseconds,
                    downloadMbps: measured.downloadBitsPerSecond / 1_000_000,
                    uploadMbps: measured.uploadBitsPerSecond / 1_000_000,
                    interfaceName: measured.interfaceName ?? interfaceName,
                    backend: "系统 networkQuality",
                    publicIP: metadata?.publicIP,
                    organization: metadata?.organization,
                    asn: metadata?.asn,
                    location: metadata?.location,
                    nodeLocation: nodeLocation
                )
            } catch NetworkSpeedTestError.cancelled {
                return
            } catch {
                // A missing or failing system tool is not fatal; the fallback still measures.
                runner.stop()
            }
        }

        guard !isCancelled else { return }

        if result == nil {
            backendLabel = "Cloudflare 备用节点"
            statusText = "系统测速不可用，正在使用备用节点…"

            // The fallback talks to a different server, so refresh its location for the node card.
            let fallbackInfo = await NetworkLinkInfoLoader.fetch(serverHost: NetworkLinkInfoLoader.cloudflareHost)
            let merged = NetworkLinkInfo(
                publicIP: fallbackInfo?.publicIP ?? metadata?.publicIP,
                organization: fallbackInfo?.organization ?? metadata?.organization,
                asn: fallbackInfo?.asn ?? metadata?.asn,
                location: fallbackInfo?.location ?? metadata?.location,
                nodeLocation: fallbackInfo?.nodeLocation ?? metadata?.nodeLocation
            )
            linkInfo = merged

            do {
                let measured = try await CloudflareThroughputTester.measure()
                result = NetworkTestResult(
                    date: Date(),
                    pingMilliseconds: pingMilliseconds,
                    jitterMilliseconds: jitterMilliseconds,
                    downloadMbps: measured.downloadBitsPerSecond / 1_000_000,
                    uploadMbps: measured.uploadBitsPerSecond / 1_000_000,
                    interfaceName: interfaceName,
                    backend: backendLabel,
                    publicIP: merged.publicIP,
                    organization: merged.organization,
                    asn: merged.asn,
                    location: merged.location,
                    nodeLocation: merged.nodeLocation
                )
            } catch {
                guard !isCancelled else { return }
                finish(with: error.localizedDescription)
                return
            }
        }

        guard !isCancelled, let result else { return }
        finish(with: result)
    }

    private func finish(with result: NetworkTestResult) {
        stopTimer()
        downloadMbps = result.downloadMbps
        uploadMbps = result.uploadMbps
        liveDownloadMbps = result.downloadMbps
        liveUploadMbps = result.uploadMbps
        backendLabel = result.backend
        samples.append(
            SpeedSample(time: Date(), downloadMbps: result.downloadMbps, uploadMbps: result.uploadMbps)
        )
        phase = .finished
        lastResult = result
        isShowingLastResult = false
        if let info = Self.linkInfo(from: result) {
            linkInfo = info
        }
        elapsed = startedAt.map { Date().timeIntervalSince($0) } ?? elapsed
        statusText = "测速完成"

        if let data = try? JSONEncoder().encode(result) {
            UserDefaults.standard.set(data, forKey: PreferenceKey.speedTestNetworkResult)
        }
    }

    private func finish(with message: String) {
        stopTimer()
        phase = .failed(message)
        statusText = message
    }

    private func show(_ result: NetworkTestResult) {
        pingMilliseconds = result.pingMilliseconds
        jitterMilliseconds = result.jitterMilliseconds
        downloadMbps = result.downloadMbps
        uploadMbps = result.uploadMbps
        liveDownloadMbps = result.downloadMbps
        liveUploadMbps = result.uploadMbps
        backendLabel = result.backend
        if let info = Self.linkInfo(from: result) {
            linkInfo = info
        }
    }

    private static func linkInfo(from result: NetworkTestResult) -> NetworkLinkInfo? {
        guard result.publicIP != nil || result.organization != nil
            || result.asn != nil || result.location != nil || result.nodeLocation != nil
        else { return nil }
        return NetworkLinkInfo(
            publicIP: result.publicIP,
            organization: result.organization,
            asn: result.asn,
            location: result.location,
            nodeLocation: result.nodeLocation
        )
    }

    // MARK: - Live sampling

    private func startTimer() {
        stopTimer()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tick()
            }
        }
        timer.tolerance = 0.05
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func tick() {
        if let startedAt {
            elapsed = Date().timeIntervalSince(startedAt)
        }

        guard let counters = InterfaceThroughputSampler.counters(for: interfaceName),
              let previous = lastCounters
        else {
            lastCounters = InterfaceThroughputSampler.counters(for: interfaceName)
            return
        }
        lastCounters = counters

        // Counters are 64-bit and monotonic per boot, but a VPN can swap the interface identity
        // mid-test; a negative delta is therefore treated as zero rather than a wild spike.
        let received = counters.received >= previous.received ? counters.received - previous.received : 0
        let sent = counters.sent >= previous.sent ? counters.sent - previous.sent : 0
        liveDownloadMbps = Double(received) * 8 / 1_000_000
        liveUploadMbps = Double(sent) * 8 / 1_000_000

        samples.append(
            SpeedSample(time: Date(), downloadMbps: liveDownloadMbps, uploadMbps: liveUploadMbps)
        )
        if samples.count > 90 {
            samples.removeFirst(samples.count - 90)
        }
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter.string(from: date)
    }
}
