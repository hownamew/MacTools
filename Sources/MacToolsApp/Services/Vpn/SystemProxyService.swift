import Foundation
import Observation
import SystemConfiguration

/// One HTTP / HTTPS / SOCKS proxy entry as reported by `networksetup`.
struct SystemProxySetting: Codable, Equatable {
    var enabled: Bool
    var server: String?
    var port: Int?
}

/// What the active network service used before MacTools took it over, so it can be put back.
struct SystemProxySnapshot: Codable {
    let serviceName: String
    let web: SystemProxySetting
    let secure: SystemProxySetting
    let socks: SystemProxySetting
}

/// Writes the kernel's mixed port into the active network service and restores whatever was
/// there before.
///
/// macOS keeps a separate HTTP, HTTPS and SOCKS entry per service, so all three are pointed at
/// the mixed port; a snapshot of the previous three is stored first because many users already
/// run another proxy client (Clash Verge, Surge…) and switching MacTools off must not leave
/// them without one. `networksetup` usually succeeds without elevation; when it refuses, the
/// same commands are retried through an administrator prompt.
@Observable
@MainActor
final class SystemProxyService {
    /// Whether the proxies currently point at this app's kernel.
    private(set) var isEnabled = false
    private(set) var isBusy = false
    private(set) var serviceName: String?
    private(set) var lastError: String?

    @ObservationIgnored private var snapshot: SystemProxySnapshot?

    nonisolated static let snapshotURL = VpnPaths.supportDirectory.appendingPathComponent("system-proxy.json")

    init() {
        loadSnapshot()
    }

    /// True when a previous run left a snapshot behind (crash or force quit).
    var hasPendingRestore: Bool { snapshot != nil }

    // MARK: - Public actions

    /// Points all three proxy entries at `127.0.0.1:<port>` after saving the current values.
    func enable(port: Int) async {
        guard !isBusy else { return }
        isBusy = true
        lastError = nil
        defer { isBusy = false }

        do {
            let service = try Self.primaryServiceName()
            serviceName = service

            if snapshot == nil || snapshot?.serviceName != service {
                snapshot = try await Self.readSnapshot(service)
                saveSnapshot()
            }

            try await Self.apply(service: service, host: "127.0.0.1", port: port)

            let web = try await Task.detached {
                try Self.readSetting("-getwebproxy", service: service)
            }.value
            guard web.enabled, web.server == "127.0.0.1", web.port == port else {
                throw SystemProxyError.verificationFailed
            }

            isEnabled = true
            UserDefaults.standard.set(true, forKey: PreferenceKey.vpnSystemProxy)
        } catch {
            lastError = error.localizedDescription
            isEnabled = false
            // Put the user's old setting back so a failed attempt does not leave a dead proxy.
            await Self.restore(snapshot)
            snapshot = nil
            Self.removeSnapshotFile()
        }
    }

    /// Restores the previous proxy settings because the user switched the toggle off.
    func disable() async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }

        await Self.restore(snapshot)
        snapshot = nil
        Self.removeSnapshotFile()
        isEnabled = false
        lastError = nil
        UserDefaults.standard.set(false, forKey: PreferenceKey.vpnSystemProxy)
    }

    /// Restores the previous proxy settings when the kernel stops, without touching the user's
    /// intent: the next start applies the proxy again.
    func restoreForStop() {
        guard snapshot != nil || isEnabled else { return }
        Self.restoreSynchronously(snapshot)
        snapshot = nil
        Self.removeSnapshotFile()
        isEnabled = false
    }

    // MARK: - Snapshot storage

    private func loadSnapshot() {
        guard let data = try? Data(contentsOf: Self.snapshotURL) else { return }
        snapshot = try? JSONDecoder().decode(SystemProxySnapshot.self, from: data)
    }

    private func saveSnapshot() {
        guard let snapshot else { return }
        do {
            try FileManager.default.createDirectory(
                at: VpnPaths.supportDirectory,
                withIntermediateDirectories: true
            )
            try JSONEncoder().encode(snapshot).write(to: Self.snapshotURL, options: .atomic)
        } catch {
            lastError = "保存原代理设置失败：\(error.localizedDescription)"
        }
    }

    private static func removeSnapshotFile() {
        try? FileManager.default.removeItem(at: snapshotURL)
    }

    // MARK: - Reading

    nonisolated private static func readSnapshot(_ service: String) async throws -> SystemProxySnapshot {
        try await Task.detached {
            SystemProxySnapshot(
                serviceName: service,
                web: try readSetting("-getwebproxy", service: service),
                secure: try readSetting("-getsecurewebproxy", service: service),
                socks: try readSetting("-getsocksfirewallproxy", service: service)
            )
        }.value
    }

    nonisolated private static func readSetting(_ flag: String, service: String) throws -> SystemProxySetting {
        let output = try networksetup([flag, service])
        var enabled = false
        var server: String?
        var port: Int?

        for line in output.split(separator: "\n") {
            let parts = line.split(separator: ":", maxSplits: 1).map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            guard parts.count == 2 else { continue }
            switch parts[0] {
            case "Enabled":
                enabled = parts[1].lowercased() == "yes"
            case "Server":
                server = parts[1]
            case "Port":
                port = Int(parts[1])
            default:
                break
            }
        }
        return SystemProxySetting(enabled: enabled, server: server, port: port)
    }

    /// User-visible name of the service carrying the default route, e.g. "Wi-Fi".
    nonisolated private static func primaryServiceName() throws -> String {
        guard let store = SCDynamicStoreCreate(nil, "MacTools" as CFString, nil, nil),
              let state = SCDynamicStoreCopyValue(
                  store,
                  "State:/Network/Global/IPv4" as CFString
              ) as? [String: Any],
              let serviceID = state["PrimaryService"] as? String,
              let preferences = SCPreferencesCreate(nil, "MacTools" as CFString, nil),
              let services = SCNetworkServiceCopyAll(preferences)
        else {
            throw SystemProxyError.noActiveService
        }

        let count = CFArrayGetCount(services)
        for index in 0..<count {
            guard let raw = CFArrayGetValueAtIndex(services, index) else { continue }
            let service = unsafeBitCast(raw, to: SCNetworkService.self)
            guard SCNetworkServiceGetServiceID(service) as String? == serviceID,
                  let name = SCNetworkServiceGetName(service) as String?
            else { continue }
            return name
        }
        throw SystemProxyError.noActiveService
    }

    // MARK: - Writing

    nonisolated private static func apply(service: String, host: String, port: Int) async throws {
        let commands = [
            ["-setwebproxy", service, host, String(port)],
            ["-setsecurewebproxy", service, host, String(port)],
            ["-setsocksfirewallproxy", service, host, String(port)],
        ]
        try await run(commands)
    }

    nonisolated private static func restore(_ snapshot: SystemProxySnapshot?) async {
        guard let snapshot else { return }
        try? await run(restoreCommands(snapshot))
    }

    /// Turns the saved settings back into `networksetup` commands.
    ///
    /// A snapshot can be stale: the previous proxy client may have been quit since it was taken,
    /// and restoring a dead endpoint would leave the whole machine without network. Every
    /// enabled entry is therefore reachability-checked first, and a dead one is restored as
    /// "off" instead of being pointed at.
    nonisolated private static func restoreCommands(_ snapshot: SystemProxySnapshot) -> [[String]] {
        var commands: [[String]] = []

        func add(_ setFlag: String, _ stateFlag: String, _ setting: SystemProxySetting) {
            if setting.enabled,
               let server = setting.server,
               let port = setting.port,
               isReachable(host: server, port: port) {
                commands.append([setFlag, snapshot.serviceName, server, String(port)])
            } else {
                commands.append([stateFlag, snapshot.serviceName, "off"])
            }
        }

        add("-setwebproxy", "-setwebproxystate", snapshot.web)
        add("-setsecurewebproxy", "-setsecurewebproxystate", snapshot.secure)
        add("-setsocksfirewallproxy", "-setsocksfirewallproxystate", snapshot.socks)
        return commands
    }

    /// Quick TCP probe. Only literal IPv4 addresses are checked; anything else (a hostname, an
    /// IPv6 literal) is assumed reachable rather than risking a wrong "off".
    nonisolated private static func isReachable(host: String, port: Int) -> Bool {
        guard port > 0, port <= 65535 else { return false }

        var address = in_addr()
        guard inet_pton(AF_INET, host, &address) == 1 else { return true }

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var timeout = timeval(tv_sec: 0, tv_usec: 200_000)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var socketAddress = sockaddr_in()
        socketAddress.sin_family = sa_family_t(AF_INET)
        socketAddress.sin_port = in_port_t(UInt16(port).bigEndian)
        socketAddress.sin_addr = address

        let result = withUnsafePointer(to: &socketAddress) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return result == 0
    }

    /// Runs the batch, falling back to an administrator prompt when `networksetup` refuses.
    nonisolated private static func run(_ commands: [[String]]) async throws {
        try await Task.detached {
            do {
                for command in commands {
                    _ = try networksetup(command)
                }
            } catch {
                try runAsAdministrator(commands)
            }
        }.value
    }

    nonisolated private static func restoreSynchronously(_ snapshot: SystemProxySnapshot?) {
        guard let snapshot else { return }

        // Quitting must not raise an administrator prompt, so this path is best effort and
        // never escalates.
        for command in restoreCommands(snapshot) {
            _ = try? networksetup(command)
        }
    }

    nonisolated private static func networksetup(_ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        let output = String(decoding: data, as: UTF8.self)
        guard process.terminationStatus == 0 else {
            throw SystemProxyError.commandFailed(output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return output
    }

    nonisolated private static func runAsAdministrator(_ commands: [[String]]) throws {
        let line = commands
            .map { (["/usr/sbin/networksetup"] + $0).map(shellQuote).joined(separator: " ") }
            .joined(separator: " ; ")
        let escaped = line
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(escaped)\" with administrator privileges"

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let output = String(decoding: data, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw SystemProxyError.enrollmentDenied(output)
        }
    }

    nonisolated private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

enum SystemProxyError: LocalizedError {
    case noActiveService
    case commandFailed(String)
    case verificationFailed
    case enrollmentDenied(String)

    var errorDescription: String? {
        switch self {
        case .noActiveService:
            "找不到当前网络服务。"
        case let .commandFailed(output):
            output.isEmpty ? "写入系统代理失败。" : "写入系统代理失败：\(output)"
        case .verificationFailed:
            "系统代理没有接受新的设置。"
        case let .enrollmentDenied(output):
            output.isEmpty ? "管理员授权被取消。" : "管理员授权失败：\(output)"
        }
    }
}