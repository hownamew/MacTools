import Foundation

/// Measures the broadband line against the mainland edge of Apple's speed-test CDN.
///
/// `networkQuality` steers its own flows to Apple's Tokyo edge on some mainland links: it then
/// reports roughly a tenth of the line's capacity even though the same CDN host answers from a
/// domestic edge in tens of milliseconds. This tester keeps the same endpoint but lets the system
/// resolver pick the nearest edge and opens one connection per flow — the parallel pattern phone
/// speed tests use — so the figure tracks what the carrier link really carries.
///
/// Both requests are plain HTTPS with an empty proxy dictionary, so the numbers describe the
/// carrier link rather than a proxy's exit. Anything unexpected throws and the caller falls back
/// to `networkQuality`.
final class DomesticThroughputTester {
    struct Measurement {
        let downloadBitsPerSecond: Double
        let uploadBitsPerSecond: Double
    }

    private enum Endpoint {
        static let download = URL(string: "https://mensura.cdn-apple.com/api/v1/gm/large")!
        static let upload = URL(string: "https://mensura.cdn-apple.com/api/v1/gm/slurp")!
    }

    /// The download endpoint streams 4 GB, so a whole flow never completes; the test cuts the
    /// connections after a fixed window and counts what arrived.
    private static let downloadFlows = 4
    private static let warmUp: TimeInterval = 1
    private static let downloadWindow: TimeInterval = 7

    /// The upload endpoint caps a single connection, so several flows are needed to reach the
    /// line's real upload rate.
    private static let uploadFlows = 8
    private static let uploadBytesPerFlow = 5 * 1024 * 1024
    private static let uploadDeadline: TimeInterval = 16

    private let stateLock = NSLock()
    private var stopped = false
    private var activeSessions: [URLSession] = []

    /// Download first, then upload, matching how broadband speed tests report the two directions.
    func measure() async throws -> Measurement {
        reset()
        let download = try await measureDownload()
        let upload = try await measureUpload()
        return Measurement(downloadBitsPerSecond: download, uploadBitsPerSecond: upload)
    }

    /// Cancels every flow; the pending `measure()` then throws `.cancelled`.
    func stop() {
        stateLock.lock()
        stopped = true
        let sessions = activeSessions
        activeSessions = []
        stateLock.unlock()
        sessions.forEach { $0.invalidateAndCancel() }
    }

    // MARK: - Directions

    private func measureDownload() async throws -> Double {
        let counter = ReceiveCounter()
        let sessions = (0..<Self.downloadFlows).map { _ in
            URLSession(configuration: Self.configuration(), delegate: counter, delegateQueue: nil)
        }
        try store(sessions)

        let tasks = sessions.map { session -> URLSessionDataTask in
            var request = URLRequest(url: Endpoint.download)
            request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
            return session.dataTask(with: request)
        }
        tasks.forEach { $0.resume() }

        do {
            // The first second covers TCP/TLS setup and slow start; measuring after it keeps the
            // ramp out of the reported rate.
            try await sleep(seconds: Self.warmUp)
            let baseline = counter.received
            try await sleep(seconds: Self.downloadWindow)
            let total = counter.received
            tasks.forEach { $0.cancel() }
            clearSessions()

            let bytes = total - baseline
            guard bytes > 0 else { throw NetworkSpeedTestError.malformedOutput }
            return Double(bytes) * 8 / Self.downloadWindow
        } catch {
            tasks.forEach { $0.cancel() }
            clearSessions()
            throw error
        }
    }

    private func measureUpload() async throws -> Double {
        let tracker = UploadTracker()
        // A fixed zero payload: random bytes would burn CPU that the upload itself needs.
        let payload = Data(count: Self.uploadBytesPerFlow)
        let sessions = (0..<Self.uploadFlows).map { _ in
            URLSession(configuration: Self.configuration(), delegate: tracker, delegateQueue: nil)
        }
        try store(sessions)

        var tasks: [URLSessionUploadTask] = []
        for session in sessions {
            var request = URLRequest(url: Endpoint.upload)
            request.httpMethod = "POST"
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            tasks.append(session.uploadTask(with: request, from: payload))
        }

        let start = Date()
        tasks.forEach { $0.resume() }

        do {
            while true {
                if isStopped() { throw NetworkSpeedTestError.cancelled }
                if tracker.completed >= Self.uploadFlows { break }
                if tracker.didFail { throw NetworkSpeedTestError.malformedOutput }
                if Date().timeIntervalSince(start) > Self.uploadDeadline { break }
                try await sleep(seconds: 0.1)
            }
        } catch {
            tasks.forEach { $0.cancel() }
            clearSessions()
            throw error
        }

        let elapsed = Date().timeIntervalSince(start)
        let sent = tracker.sent
        tasks.forEach { $0.cancel() }
        clearSessions()

        guard sent > 0, elapsed > 0.3 else { throw NetworkSpeedTestError.malformedOutput }
        return Double(sent) * 8 / elapsed
    }

    // MARK: - Session bookkeeping

    private static func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        // An empty proxy dictionary opts these flows out of the system proxy, so a configured
        // proxy cannot answer the test from its own exit.
        configuration.connectionProxyDictionary = [:]
        configuration.httpMaximumConnectionsPerHost = 1
        configuration.waitsForConnectivity = false
        return configuration
    }

    private func reset() {
        stateLock.lock()
        stopped = false
        activeSessions = []
        stateLock.unlock()
    }

    private func store(_ sessions: [URLSession]) throws {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !stopped else {
            sessions.forEach { $0.invalidateAndCancel() }
            throw NetworkSpeedTestError.cancelled
        }
        activeSessions = sessions
    }

    private func clearSessions() {
        stateLock.lock()
        let sessions = activeSessions
        activeSessions = []
        stateLock.unlock()
        sessions.forEach { $0.invalidateAndCancel() }
    }

    private func isStopped() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return stopped
    }

    /// Sleeps, and turns both an explicit `stop()` and task cancellation into `.cancelled` so the
    /// caller's fallback chain never mistakes a user cancel for a broken backend.
    private func sleep(seconds: TimeInterval) async throws {
        do {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        } catch {
            throw NetworkSpeedTestError.cancelled
        }
        if isStopped() { throw NetworkSpeedTestError.cancelled }
    }
}

/// Counts bytes delivered across every download flow.
private final class ReceiveCounter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var total = 0

    var received: Int {
        lock.lock()
        defer { lock.unlock() }
        return total
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        total += data.count
        lock.unlock()
    }
}

/// Tracks how many upload flows finished and how many bytes reached the network.
private final class UploadTracker: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var sentBytes = 0
    private var finished = 0
    private var failed = false

    var sent: Int {
        lock.lock()
        defer { lock.unlock() }
        return sentBytes
    }

    var completed: Int {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }

    var didFail: Bool {
        lock.lock()
        defer { lock.unlock() }
        return failed
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        lock.lock()
        sentBytes += Int(bytesSent)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        finished += 1
        if error != nil { failed = true }
        lock.unlock()
    }
}
