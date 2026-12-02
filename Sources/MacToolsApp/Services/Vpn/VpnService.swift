import AppKit
import CFNetwork
import Foundation
import Observation

/// Owns the bundled Mihomo kernel: unpacks it on first use, keeps one process alive, and
/// publishes what the settings page shows.
///
/// The kernel ships as an LZMA-compressed resource (`Resources/mihomo.lzma`) instead of a raw
/// binary: the arm64 build is 56 MB uncompressed and 20 MB gzipped, while LZMA brings it down to
/// about 13 MB. Decompression happens once, into Application Support, and the extracted binary is
/// ad-hoc signed on the way out because a signed *archive* cannot vouch for what it contains.
@Observable
@MainActor
final class VpnService {
    enum Phase: Equatable {
        case notInstalled
        case installing
        case stopped
        case starting
        case running
        case failed(String)
    }

    private(set) var phase: Phase = .notInstalled
    private(set) var kernelVersion: String?
    private(set) var mixedPort: Int?
    private(set) var controllerPort: Int?

    /// The newest kernel GitHub reports, and the state of the check / update around it.
    private(set) var latestKernelVersion: String?
    private(set) var isCheckingKernelUpdate = false
    private(set) var isUpdatingKernel = false
    private(set) var kernelUpdateError: String?

    /// Whether the release GitHub reports is newer than the installed kernel.
    var hasKernelUpdate: Bool {
        guard let latestKernelVersion, let kernelVersion else { return false }
        return Self.compareVersions(latestKernelVersion, kernelVersion) > 0
    }

    var isRunning: Bool { phase == .running }

    /// SHA-256 of the kernel binary this build expects. A mismatch means the archive was replaced,
    /// so the kernel is refused rather than run.
    /// The subscription list and the downloaded profiles the kernel reads.
    let subscriptions = VpnSubscriptionStore()

    /// Live kernel state behind the node picker, mode switch and traffic readout.
    let runtime = VpnRuntime()

    /// The system-wide HTTP / HTTPS / SOCKS switch for the active network service.
    let systemProxy = SystemProxyService()

    /// Site reachability and exit-IP probes used by the test board.
    let probe = VpnNetworkProbe()

    /// Sites that always go out directly instead of through the active node.
    let directRules = VpnDirectRuleStore()

    private static let expectedKernelSHA256 =
        "a55a9073f9b7b1fa596a82c034d2dae3407ec34732102b6e42c5513ce3033f34"

    /// Root for the kernel binary, its runtime config and the downloaded profiles.
    static let supportDirectory = VpnPaths.supportDirectory

    private static var kernelDirectory: URL { supportDirectory.appendingPathComponent("kernel", isDirectory: true) }
    private static var kernelURL: URL { kernelDirectory.appendingPathComponent("mihomo") }
    private static var configURL: URL { supportDirectory.appendingPathComponent("config.yaml") }
    private static var logURL: URL { supportDirectory.appendingPathComponent("kernel.log") }

    @ObservationIgnored private var process: Process?
    @ObservationIgnored private var logHandle: FileHandle?
    @ObservationIgnored private var secret = ""
    @ObservationIgnored private var desiredRunning = false
    @ObservationIgnored private var restartAttempts = 0
    @ObservationIgnored private var terminateObserver: NSObjectProtocol?
    @ObservationIgnored private var pendingKernelRelease: KernelRelease?

    init() {
        refreshInstallState()

        // A subscription change (add / activate / delete / refresh) rewrites the active profile,
        // so a running kernel has to be told to pick it up.
        subscriptions.onChange = { [weak self] in
            self?.applyConfigChange()
        }
        subscriptions.startAutoUpdate()

        // The direct-connection list lives in the same generated config, so it reloads the same way.
        directRules.onChange = { [weak self] in
            self?.applyConfigChange()
        }

        // A snapshot left on disk means the last run ended without restoring the user's proxy
        // settings (crash or force quit). Put them back before anything else touches the system.
        if systemProxy.hasPendingRestore {
            systemProxy.restoreForStop()
        }

        // The kernel is a child of this process; quitting the app must not leave it running.
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.stopKernel()
            }
        }

        if UserDefaults.standard.bool(forKey: PreferenceKey.vpnEnabled) {
            start()
        }
    }

    // MARK: - Lifecycle

    func start() {
        guard !isRunning, phase != .starting, phase != .installing else { return }
        desiredRunning = true
        UserDefaults.standard.set(true, forKey: PreferenceKey.vpnEnabled)

        Task { await startKernel() }
    }

    func stop() {
        desiredRunning = false
        restartAttempts = 0
        UserDefaults.standard.set(false, forKey: PreferenceKey.vpnEnabled)
        stopKernel()
        phase = .stopped
    }

    func toggle() {
        isRunning || phase == .starting ? stop() : start()
    }

    func revealLog() {
        try? FileManager.default.createDirectory(at: Self.supportDirectory, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: Self.logURL.path) {
            FileManager.default.createFile(atPath: Self.logURL.path, contents: nil)
        }
        NSWorkspace.shared.activateFileViewerSelecting([Self.logURL])
    }

    private func refreshInstallState() {
        let installed = FileManager.default.isExecutableFile(atPath: Self.kernelURL.path)
        if installed {
            kernelVersion = try? Self.readVersion(Self.kernelURL)
            if phase == .notInstalled || phase == .installing {
                phase = .stopped
            }
        } else {
            kernelVersion = nil
        }
    }

    /// The system proxy is the only capture mode this build ships, so a missing preference means
    /// "route traffic". Treating it as off (the `bool(forKey:)` default) started the kernel while
    /// every app kept going direct, which looked connected but reached nothing. Choosing
    /// "关闭" writes `false` explicitly and is still honoured.
    private static var systemProxyPreferred: Bool {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: PreferenceKey.vpnSystemProxy) != nil else { return true }
        return defaults.bool(forKey: PreferenceKey.vpnSystemProxy)
    }

    private func startKernel() async {
        do {
            try ensureInstalled()
        } catch {
            desiredRunning = false
            phase = .failed(error.localizedDescription)
            return
        }

        phase = .starting
        // A force quit, a crash or `kill` on the app skips the terminate hook, so a kernel from
        // the previous run can still be holding the port. Clear it before probing for one.
        Self.terminateStaleKernels()
        let mixed = Self.freePort(preferred: 7890)
        let controller = Self.freePort(preferred: 9090)
        mixedPort = mixed
        controllerPort = controller
        secret = Self.makeSecret()

        do {
            try writeConfig(mixedPort: mixed, controllerPort: controller)
            try launch(mixedPort: mixed)
        } catch {
            desiredRunning = false
            phase = .failed(error.localizedDescription)
            return
        }

        if await waitForAPI() {
            phase = .running
            restartAttempts = 0
            runtime.attach(port: controller, secret: secret)
            probe.attach(port: mixed)

            if Self.systemProxyPreferred {
                let port = mixed
                Task { await systemProxy.enable(port: port) }
            }
        } else {
            stopKernel()
            desiredRunning = false
            phase = .failed("内核启动超时，详见日志。")
        }
    }

    // MARK: - Install

    private func ensureInstalled() throws {
        if FileManager.default.isExecutableFile(atPath: Self.kernelURL.path) {
            return
        }

        phase = .installing
        guard let archive = Bundle.main.url(forResource: "mihomo", withExtension: "lzma") else {
            throw VpnError.missingArchive
        }

        try FileManager.default.createDirectory(at: Self.kernelDirectory, withIntermediateDirectories: true)

        let decode = Process()
        decode.executableURL = URL(fileURLWithPath: "/usr/bin/compression_tool")
        decode.arguments = ["-decode", "-a", "lzma", "-i", archive.path, "-o", Self.kernelURL.path]
        try decode.run()
        decode.waitUntilExit()
        guard decode.terminationStatus == 0 else {
            throw VpnError.installationFailed("解压失败（\(decode.terminationStatus)）")
        }

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: Self.kernelURL.path)

        guard try Self.sha256(of: Self.kernelURL) == Self.expectedKernelSHA256 else {
            try? FileManager.default.removeItem(at: Self.kernelURL)
            throw VpnError.installationFailed("内核校验失败")
        }

        // The archive is data, so the signature inside it is gone; ad-hoc signing is what lets
        // Gatekeeper's hardened-runtime check pass for the child process.
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", Self.kernelURL.path]
        try sign.run()
        sign.waitUntilExit()
        guard sign.terminationStatus == 0 else {
            throw VpnError.installationFailed("签名失败（\(sign.terminationStatus)）")
        }

        kernelVersion = try? Self.readVersion(Self.kernelURL)
    }

    /// `Mihomo Meta v1.19.34 darwin arm64 …` → `v1.19.34`.
    private static func readVersion(_ url: URL) throws -> String? {
        let run = Process()
        run.executableURL = url
        run.arguments = ["-v"]
        let pipe = Pipe()
        run.standardOutput = pipe
        run.standardError = pipe
        try run.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        run.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        return text.split(separator: " ").first { $0.hasPrefix("v") }.map(String.init)
    }

    private static func sha256(of url: URL) throws -> String {
        let run = Process()
        run.executableURL = URL(fileURLWithPath: "/usr/bin/shasum")
        run.arguments = ["-a", "256", url.path]
        let pipe = Pipe()
        run.standardOutput = pipe
        try run.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        run.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        return text.split(separator: " ").first.map(String.init) ?? ""
    }

    // MARK: - Kernel update

    /// Reports whether GitHub has a newer kernel. Network errors land in `kernelUpdateError`
    /// instead of failing silently, because the row then shows the reason.
    func checkKernelUpdate() async {
        guard !isCheckingKernelUpdate, !isUpdatingKernel else { return }
        isCheckingKernelUpdate = true
        kernelUpdateError = nil
        defer { isCheckingKernelUpdate = false }

        do {
            let release = try await Self.fetchLatestKernelRelease(proxyPort: mixedPort)
            pendingKernelRelease = release
            latestKernelVersion = release.version
        } catch {
            kernelUpdateError = "检查内核更新失败：\(error.localizedDescription)"
        }
    }

    /// Downloads the newer kernel, swaps it in and restarts it if it was running.
    func updateKernel() async {
        guard !isUpdatingKernel else { return }
        isUpdatingKernel = true
        kernelUpdateError = nil
        defer { isUpdatingKernel = false }

        let wasRunning = isRunning || phase == .starting
        do {
            let release: KernelRelease
            if let pendingKernelRelease {
                release = pendingKernelRelease
            } else {
                release = try await Self.fetchLatestKernelRelease(proxyPort: mixedPort)
            }

            let binary = try await Self.downloadKernelBinary(release, proxyPort: mixedPort)
            defer { try? FileManager.default.removeItem(at: binary.deletingLastPathComponent()) }

            if wasRunning {
                stopKernel()
                phase = .stopped
            }
            try Self.replaceKernel(with: binary)
            kernelVersion = try? Self.readVersion(Self.kernelURL)
            latestKernelVersion = kernelVersion
            pendingKernelRelease = nil
            if wasRunning { start() }
        } catch {
            kernelUpdateError = "内核更新失败：\(error.localizedDescription)"
            // Never leave the user without a kernel because the download path failed after stop.
            if wasRunning, !isRunning, phase != .starting { start() }
        }
    }

    /// Asks GitHub for the latest release through its redirect rather than the REST API: the API is
/// rate limited per IP (shared exit nodes hit 403 almost immediately), while the release page
/// redirect always works. Asset names follow a fixed pattern, so the download URL is derived
/// from the tag.
    private static func fetchLatestKernelRelease(proxyPort: Int?) async throws -> KernelRelease {
        guard let latest = URL(string: "https://github.com/MetaCubeX/mihomo/releases/latest") else {
            throw VpnError.updateFailed("更新地址无效")
        }
        var request = URLRequest(url: latest)
        request.timeoutInterval = 20
        request.setValue("MacTools/1.0", forHTTPHeaderField: "User-Agent")

        let (_, response) = try await session(proxyPort: proxyPort).data(for: request)
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let finalURL = http.url
        else {
            throw VpnError.updateFailed("无法读取最新版本")
        }

        let version = finalURL.lastPathComponent
        guard version.hasPrefix("v") else {
            throw VpnError.updateFailed("无法识别最新版本")
        }
        let asset = "https://github.com/MetaCubeX/mihomo/releases/download/"
            + "\(version)/mihomo-darwin-arm64-\(version).gz"
        guard let downloadURL = URL(string: asset) else {
            throw VpnError.updateFailed("下载地址无效")
        }
        return KernelRelease(version: version, downloadURL: downloadURL)
    }

    /// Fetches the `.gz` asset into a temporary directory and returns a signed, runnable binary.
    private static func downloadKernelBinary(_ release: KernelRelease, proxyPort: Int?) async throws -> URL {
        let (data, response) = try await session(proxyPort: proxyPort).data(from: release.downloadURL)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw VpnError.updateFailed("下载返回 HTTP \(http.statusCode)")
        }
        guard !data.isEmpty else { throw VpnError.updateFailed("下载内容为空") }

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mactools-kernel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let archive = directory.appendingPathComponent("mihomo.gz")
        try data.write(to: archive, options: .atomic)

        let binary = directory.appendingPathComponent("mihomo")
        FileManager.default.createFile(atPath: binary.path, contents: nil)
        let handle = try FileHandle(forWritingTo: binary)
        defer { try? handle.close() }

        let gunzip = Process()
        gunzip.executableURL = URL(fileURLWithPath: "/usr/bin/gunzip")
        gunzip.arguments = ["-c", archive.path]
        gunzip.standardOutput = handle
        gunzip.standardError = FileHandle.nullDevice
        try gunzip.run()
        gunzip.waitUntilExit()
        guard gunzip.terminationStatus == 0 else {
            throw VpnError.updateFailed("解压失败（\(gunzip.terminationStatus)）")
        }

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)

        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", binary.path]
        try sign.run()
        sign.waitUntilExit()
        guard sign.terminationStatus == 0 else {
            throw VpnError.updateFailed("签名失败（\(sign.terminationStatus)）")
        }

        let downloadedVersion = try readVersion(binary)
        guard downloadedVersion == release.version else {
            throw VpnError.updateFailed("新版内核版本校验失败")
        }
        return binary
    }

    private static func replaceKernel(with binary: URL) throws {
        try FileManager.default.createDirectory(at: kernelDirectory, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: kernelURL)
        try FileManager.default.moveItem(at: binary, to: kernelURL)
    }

    /// "v1.19.34" vs "v1.19.9" — numeric, component by component.
    private static func compareVersions(_ lhs: String, _ rhs: String) -> Int {
        let left = parseVersion(lhs)
        let right = parseVersion(rhs)
        for index in 0..<max(left.count, right.count) {
            let a = index < left.count ? left[index] : 0
            let b = index < right.count ? right[index] : 0
            if a != b { return a < b ? -1 : 1 }
        }
        return 0
    }

    private static func parseVersion(_ text: String) -> [Int] {
        text.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
            .split(separator: ".")
            .map { Int($0.prefix(while: { $0.isNumber })) ?? 0 }
    }

    /// Session used for the update check and download. It borrows the running kernel's mixed port
    /// when there is one, since GitHub is often only reachable through the proxy.
    private static func session(proxyPort: Int?) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        if let proxyPort {
            configuration.connectionProxyDictionary = [
                kCFNetworkProxiesHTTPEnable: true,
                kCFNetworkProxiesHTTPProxy: "127.0.0.1",
                kCFNetworkProxiesHTTPPort: proxyPort,
                kCFNetworkProxiesHTTPSEnable: true,
                kCFNetworkProxiesHTTPSProxy: "127.0.0.1",
                kCFNetworkProxiesHTTPSPort: proxyPort,
            ]
        }
        return URLSession(configuration: configuration)
    }

    private struct KernelRelease {
        let version: String
        let downloadURL: URL
    }

    // MARK: - Configuration

    /// The runtime configuration the kernel starts from.
    ///
    /// The active subscription is attached as a *file-backed proxy provider* rather than being
    /// copied in here: that keeps the downloaded YAML untouched and lets node names and groups
    /// come back from the kernel API. With no subscription the file only carries ports and DNS,
    /// which is enough for the kernel to serve its API in direct mode.
    private func writeConfig(mixedPort: Int, controllerPort: Int) throws {
        try FileManager.default.createDirectory(at: Self.supportDirectory, withIntermediateDirectories: true)

        let allowLan = UserDefaults.standard.bool(forKey: PreferenceKey.vpnAllowLan)
        var yaml = """
        mixed-port: \(mixedPort)
        allow-lan: \(allowLan)
        bind-address: "*"
        mode: rule
        log-level: info
        ipv6: true
        external-controller: 127.0.0.1:\(controllerPort)
        secret: "\(secret)"
        dns:
          enable: true
          enhanced-mode: fake-ip
          nameserver:
            - 223.5.5.5
            - 119.29.29.29
        """

        if let profile = subscriptions.activeProfileURL {
            let groupName = Self.nodeGroupName(for: subscriptions.active?.name)
            yaml += """

            proxy-providers:
              \(Self.providerName):
                type: file
                path: "\(profile.path)"
                health-check:
                  enable: true
                  url: https://www.gstatic.com/generate_204
                  interval: 300
            proxy-groups:
              - name: "\(groupName)"
                type: select
                use:
                  - \(Self.providerName)
            rules:
            """
            // Direct rules come before the catch-all, otherwise every host would already have
            // been handed to the proxy by `MATCH`.
            for rule in directRules.rules {
                yaml += "\n  - \(rule)"
            }
            yaml += "\n  - MATCH,\(groupName)\n"
        }

        try yaml.write(to: Self.configURL, atomically: true, encoding: .utf8)
    }

    /// The select group belongs to the active subscription, so switching subscriptions switches
    /// to that subscription's own node group. A comma would split the rule, so it is folded to
    /// its full-width form before the name goes into the config.
    static func nodeGroupName(for subscriptionName: String?) -> String {
        let name = subscriptionName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !name.isEmpty else { return "节点" }
        let safe = name
            .replacingOccurrences(of: ",", with: "，")
            .replacingOccurrences(of: "\"", with: "'")
        return "节点 · \(safe)"
    }

    static let providerName = "active"

    // MARK: - Reload

    /// Rewrites the config for a subscription or direct-rule change and hot-reloads a running
    /// kernel.
    ///
    /// `PUT /configs` re-reads the file in place; when the API refuses it (older builds, parse
    /// error) the kernel is restarted instead, which always lands on the new file.
    private func applyConfigChange() {
        guard isRunning else { return }
        Task { await reloadConfig() }
    }

    private func reloadConfig() async {
        guard phase == .running, let mixed = mixedPort, let controller = controllerPort else { return }

        do {
            try writeConfig(mixedPort: mixed, controllerPort: controller)
        } catch {
            phase = .failed(error.localizedDescription)
            return
        }

        if await requestConfigReload(controllerPort: controller) {
            await runtime.refresh()
            return
        }

        stopKernel()
        await startKernel()
    }

    private func requestConfigReload(controllerPort: Int) async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(controllerPort)/configs?force=true") else {
            return false
        }
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.timeoutInterval = 5
        request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["path": Self.configURL.path])

        guard let (_, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse
        else { return false }
        return (200..<300).contains(http.statusCode)
    }

    private func launch(mixedPort: Int) throws {
        let run = Process()
        run.executableURL = Self.kernelURL
        run.arguments = ["-d", Self.supportDirectory.path, "-f", Self.configURL.path]

        if !FileManager.default.fileExists(atPath: Self.logURL.path) {
            FileManager.default.createFile(atPath: Self.logURL.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: Self.logURL)
        handle.seekToEndOfFile()
        let stamp = ISO8601DateFormatter().string(from: Date())
        handle.write(Data("\n--- \(stamp) starting on port \(mixedPort) ---\n".utf8))
        run.standardOutput = handle
        run.standardError = handle
        logHandle = handle

        run.terminationHandler = { [weak self] finished in
            let code = finished.terminationStatus
            Task { @MainActor in
                self?.kernelExited(code: code)
            }
        }

        try run.run()
        process = run
    }

    /// Stops kernels left behind by a previous run.
    ///
    /// Only processes whose command line contains this app's kernel path are matched, so another
    /// Clash-family tool running its own kernel is untouched.
    private static func terminateStaleKernels() {
        let pgrep = Process()
        pgrep.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        pgrep.arguments = ["-f", kernelURL.path]
        let pipe = Pipe()
        pgrep.standardOutput = pipe
        pgrep.standardError = FileHandle.nullDevice
        guard (try? pgrep.run()) != nil else { return }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        pgrep.waitUntilExit()

        let pids = String(decoding: data, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .compactMap { Int32($0) }
            .filter { $0 != getpid() }
        guard !pids.isEmpty else { return }

        for pid in pids { kill(pid, SIGTERM) }
        for _ in 0..<20 {
            if pids.allSatisfy({ kill($0, 0) != 0 }) { return }
            usleep(50_000)
        }
        for pid in pids { kill(pid, SIGKILL) }
    }

    private func stopKernel() {
        runtime.detach()
        probe.detach()
        // System proxy has to go before the port disappears, otherwise the whole machine keeps
        // pointing at a dead socket.
        systemProxy.restoreForStop()
        process?.terminationHandler = nil
        if let process, process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
        process = nil
        try? logHandle?.close()
        logHandle = nil
    }

    private func kernelExited(code: Int32) {
        process = nil
        try? logHandle?.close()
        logHandle = nil

        guard desiredRunning else {
            phase = .stopped
            return
        }

        guard restartAttempts < 3 else {
            desiredRunning = false
            phase = .failed("内核反复退出（退出码 \(code)），详见日志。")
            return
        }

        restartAttempts += 1
        phase = .starting
        let delay = Double(restartAttempts)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, self.desiredRunning else { return }
            await self.startKernel()
        }
    }

    // MARK: - API readiness

    private func waitForAPI() async -> Bool {
        guard let controllerPort else { return false }
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(controllerPort)/version")!)
        request.timeoutInterval = 1
        request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")

        for _ in 0..<20 {
            if let (data, _) = try? await URLSession.shared.data(for: request),
               (try? JSONSerialization.jsonObject(with: data)) is [String: Any] {
                return true
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return false
    }

    // MARK: - Ports

    /// The preferred port when it is free, otherwise an ephemeral one the system hands out.
    private static func freePort(preferred: Int) -> Int {
        if canBind(preferred) { return preferred }
        return ephemeralPort() ?? preferred &+ 1
    }

    private static func canBind(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return result == 0
    }

    private static func ephemeralPort() -> Int? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length)
            }
        }
        guard bound == 0 else { return nil }
        _ = withUnsafeMutablePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        return Int(UInt16(bigEndian: addr.sin_port))
    }

    private static func makeSecret() -> String {
        (0..<24).map { _ in "0123456789abcdef".randomElement()! }.reduce(into: "") { $0.append($1) }
    }
}

enum VpnError: LocalizedError {
    case missingArchive
    case installationFailed(String)
    case updateFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingArchive:
            "安装包内未找到内核资源。"
        case let .installationFailed(reason):
            "内核安装失败：\(reason)"
        case let .updateFailed(reason):
            reason
        }
    }
}