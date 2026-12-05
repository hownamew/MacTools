import Foundation
import SystemConfiguration

struct NetworkQualityResult {
    let downloadBitsPerSecond: Double
    let uploadBitsPerSecond: Double
    let baseRTT: Double?
    let interfaceName: String?
    /// Host of the measurement endpoint Apple actually picked, e.g. "hkhkg1-edge-fx-010.aaplimg.com".
    let testEndpoint: String?
}

enum NetworkSpeedTestError: LocalizedError {
    case qualityToolMissing
    case qualityToolFailed(Int32)
    case malformedOutput
    case backendRejected(Int)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .qualityToolMissing:
            "系统缺少 /usr/bin/networkQuality，已切换到备用节点。"
        case .qualityToolFailed(let code):
            "networkQuality 退出码 \(code)。"
        case .malformedOutput:
            "无法解析测速结果。"
        case .backendRejected(let code):
            "测速节点返回 HTTP \(code)。"
        case .cancelled:
            "测速已取消。"
        }
    }
}

/// Runs Apple's `networkQuality` and reads its summary JSON.
///
/// This is the authoritative backend: it measures against Apple's own CDN with parallel flows and
/// reports throughput in bits per second, which is the same unit the gauge shows.
@MainActor
final class NetworkQualityRunner {
    private var process: Process?
    private var isCancelled = false

    var isAvailable: Bool {
        FileManager.default.isExecutableFile(atPath: "/usr/bin/networkQuality")
    }

    func run() async throws -> NetworkQualityResult {
        guard isAvailable else { throw NetworkSpeedTestError.qualityToolMissing }
        isCancelled = false

        return try await withCheckedThrowingContinuation { continuation in
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/networkQuality")
            // Broadband tests must not travel through the user's HTTP/SOCKS proxy, which
            // `networkQuality` otherwise honours and would report the proxy's far end instead of
            // the carrier link. When a proxy is configured the run is forced onto HTTP/3: QUIC
            // cannot be tunnelled by those proxies, so the flows egress the physical interface.
            // Without a proxy the regular HTTP/2 run is already direct and stays untouched.
            // If QUIC is blocked the run fails and the caller falls back to a direct Cloudflare test.
            //
            // No `-s`: that flag runs download and upload one after the other, which reports a
            // fraction of the link capacity. The default parallel flows are what phone speed
            // tests measure and what the gauge should show.
            task.arguments = proxyIsConfigured ? ["-c", "-f", "h3"] : ["-c"]

            let pipe = Pipe()
            task.standardOutput = pipe
            task.standardError = FileHandle.nullDevice

            task.terminationHandler = { [weak self] finished in
                // The summary is a few kilobytes, so draining the pipe after exit cannot block.
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                let status = finished.terminationStatus
                Task { @MainActor in
                    guard let self else { return }
                    self.process = nil
                    if self.isCancelled {
                        continuation.resume(throwing: NetworkSpeedTestError.cancelled)
                        return
                    }
                    guard status == 0 else {
                        continuation.resume(throwing: NetworkSpeedTestError.qualityToolFailed(status))
                        return
                    }
                    do {
                        continuation.resume(returning: try Self.parse(data))
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }

            do {
                try task.run()
                self.process = task
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    /// Terminates the child process; the continuation then resolves as cancelled.
    func stop() {
        isCancelled = true
        process?.terminate()
    }

    /// True when any system proxy is enabled, including PAC-based configurations.
    private var proxyIsConfigured: Bool {
        guard let proxies = SCDynamicStoreCopyProxies(nil) as? [String: Any] else { return false }
        let switches = [
            "HTTPEnable", "HTTPSEnable", "SOCKSEnable",
            "ProxyAutoConfigEnable", "ProxyAutoDiscoveryEnable",
        ]
        return switches.contains { (proxies[$0] as? Int) == 1 }
    }

    private static func parse(_ data: Data) throws -> NetworkQualityResult {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NetworkSpeedTestError.malformedOutput
        }

        func number(_ key: String) -> Double? {
            if let value = object[key] as? NSNumber { return value.doubleValue }
            if let value = object[key] as? Double { return value }
            return nil
        }

        guard let download = number("dl_throughput"), download > 0,
              let upload = number("ul_throughput"), upload > 0
        else {
            throw NetworkSpeedTestError.malformedOutput
        }

        return NetworkQualityResult(
            downloadBitsPerSecond: download,
            uploadBitsPerSecond: upload,
            baseRTT: number("base_rtt"),
            interfaceName: object["interface_name"] as? String,
            testEndpoint: object["test_endpoint"] as? String
        )
    }
}

/// Streaming upload/download against Cloudflare's speed endpoints.
///
/// Used only when `networkQuality` is unavailable or fails. The traffic is cross-border for many
/// users, so the numbers can understate a domestic broadband line; the pane says so.
enum CloudflareThroughputTester {
    private static let downloadBytes = 50_000_000
    private static let uploadBytes = 10_000_000

    static func measure() async throws -> (downloadBitsPerSecond: Double, uploadBitsPerSecond: Double) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        // An empty proxy dictionary opts this session out of the system proxy, so the fallback
        // also measures the carrier link rather than the proxy's exit.
        configuration.connectionProxyDictionary = [:]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        guard let downloadURL = URL(string: "https://speed.cloudflare.com/__down?bytes=\(downloadBytes)")
        else { throw NetworkSpeedTestError.malformedOutput }

        let downloadStart = DispatchTime.now().uptimeNanoseconds
        let (downloadData, downloadResponse) = try await session.data(from: downloadURL)
        let downloadSeconds = seconds(since: downloadStart)
        try validate(downloadResponse)
        guard !downloadData.isEmpty, downloadSeconds > 0 else {
            throw NetworkSpeedTestError.malformedOutput
        }
        let downloadBitsPerSecond = Double(downloadData.count) * 8 / downloadSeconds

        guard let uploadURL = URL(string: "https://speed.cloudflare.com/__up") else {
            throw NetworkSpeedTestError.malformedOutput
        }

        var request = URLRequest(url: uploadURL)
        request.httpMethod = "POST"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.httpBody = uploadPayload()

        let uploadStart = DispatchTime.now().uptimeNanoseconds
        let (_, uploadResponse) = try await session.data(for: request)
        let uploadSeconds = seconds(since: uploadStart)
        try validate(uploadResponse)
        guard uploadSeconds > 0 else { throw NetworkSpeedTestError.malformedOutput }
        let uploadBitsPerSecond = Double(uploadBytes) * 8 / uploadSeconds

        return (downloadBitsPerSecond, uploadBitsPerSecond)
    }

    private static func seconds(since start: UInt64) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
    }

    private static func validate(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard (200..<300).contains(http.statusCode) else {
            throw NetworkSpeedTestError.backendRejected(http.statusCode)
        }
    }

    /// A fixed payload: random bytes would cost more CPU than the upload itself on a fast line.
    private static func uploadPayload() -> Data {
        var block = [UInt8](repeating: 0, count: 64 * 1024)
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        for index in block.indices {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            block[index] = UInt8(truncatingIfNeeded: state)
        }
        let chunk = Data(block)
        let repeats = uploadBytes / chunk.count
        var payload = Data(capacity: repeats * chunk.count)
        for _ in 0..<repeats { payload.append(chunk) }
        return payload
    }
}
