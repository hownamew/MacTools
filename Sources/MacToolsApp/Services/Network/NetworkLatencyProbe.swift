import Foundation
import Network

/// Measures idle latency with real TCP handshakes.
///
/// `networkQuality` reports a base RTT, but only at the end of a run that takes the better part
/// of a minute. Five handshakes finish in a second, so the latency readout is populated while the
/// throughput phases are still going. The spread between consecutive handshakes is the jitter.
enum NetworkLatencyProbe {
    struct Measurement {
        let average: Double
        let jitter: Double
        let host: String
    }

    /// Hosts are tried in order: the Apple CDN edge is usually the closest, and the Cloudflare
    /// endpoint is the same one the fallback throughput backend uses.
    private static let hosts = ["www.apple.com", "speed.cloudflare.com"]

    static func measure(samples: Int = 5) async -> Measurement? {
        for host in hosts {
            var values: [Double] = []
            for _ in 0..<samples {
                if Task.isCancelled { break }
                if let milliseconds = await handshake(host: host) {
                    values.append(milliseconds)
                }
            }
            // A single lucky handshake is not a latency measurement; require at least three.
            guard values.count >= 3 else { continue }

            let average = values.reduce(0, +) / Double(values.count)
            let deltas = zip(values.dropFirst(), values).map { abs($0 - $1) }
            let jitter = deltas.reduce(0, +) / Double(deltas.count)
            return Measurement(average: average, jitter: jitter, host: host)
        }
        return nil
    }

    /// Both the state callback and the timeout can finish a handshake; only the first one may
    /// resume the continuation.
    private final class CompletionGate: @unchecked Sendable {
        private let lock = NSLock()
        private var hasFinished = false

        func claim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !hasFinished else { return false }
            hasFinished = true
            return true
        }
    }

    private static func handshake(host: String) async -> Double? {
        await withCheckedContinuation { continuation in
            guard let port = NWEndpoint.Port(rawValue: 443) else {
                continuation.resume(returning: nil)
                return
            }
            let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
            let start = DispatchTime.now().uptimeNanoseconds
            let gate = CompletionGate()

            @Sendable func finish(_ value: Double?) {
                guard gate.claim() else { return }
                connection.cancel()
                continuation.resume(returning: value)
            }

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
                    finish(elapsed)
                case .failed, .waiting:
                    finish(nil)
                default:
                    break
                }
            }
            connection.start(queue: .global(qos: .utility))

            // A handshake that needs more than two seconds is not a broadband measurement; the
            // timeout also keeps the pane responsive when the network is down.
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
                finish(nil)
            }
        }
    }
}
