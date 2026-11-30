import Foundation
import ServiceManagement

/// Launch-at-login through a per-user LaunchAgent.
///
/// `SMAppService.mainApp` was the original implementation, but it does not survive this app's
/// distribution model: the bundle is ad-hoc signed, so every rebuild has a new cdhash. After the
/// app is replaced the login item stays listed as enabled in System Settings while login stops
/// starting it. A LaunchAgent only carries the executable path, so it keeps working across
/// rebuilds and in-place upgrades, and its state can be checked with `launchctl`.
enum LoginItemController {
    /// Written under `~/Library/LaunchAgents`, where launchd loads agents at login.
    private static let label = "com.mactools.app"

    private static var agentURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
            .appendingPathComponent("\(label).plist", isDirectory: false)
    }

    static var isAvailable: Bool {
        Bundle.main.bundleIdentifier != nil && Bundle.main.executablePath != nil
    }

    /// The agent exists and points at the executable of the running bundle.
    static var isEnabled: Bool {
        guard let executable = Bundle.main.executablePath,
              let data = try? Data(contentsOf: agentURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let program = plist["ProgramArguments"] as? [String] else {
            return false
        }
        return program.first == executable
    }

    static func setEnabled(_ enabled: Bool) throws {
        guard isAvailable, let executable = Bundle.main.executablePath else {
            throw LoginItemError.notBundled
        }
        if enabled {
            try writeAgent(executable: executable)
        } else {
            removeAgent()
        }
    }

    /// Repairs the agent at launch so an in-place upgrade that changed the bundle path, or a
    /// preference left behind by an older build, does not need the toggle to be touched again.
    ///
    /// Only the installed app repairs the agent: a development build running out of `dist/` must
    /// not repoint the user's login item at a throwaway bundle.
    static func reconcile() {
        guard Bundle.main.bundlePath.hasPrefix("/Applications/") else { return }

        // Older builds registered an `SMAppService` login item. A stale entry both stays visible
        // in System Settings and would double-launch the app if the system ever honoured it, so
        // drop it now that the LaunchAgent owns launch-at-login.
        if SMAppService.mainApp.status != .notRegistered {
            try? SMAppService.mainApp.unregister()
        }

        let enabled = UserDefaults.standard.object(forKey: PreferenceKey.launchAtLogin) as? Bool ?? false
        guard enabled, let executable = Bundle.main.executablePath else {
            removeAgent()
            return
        }
        if !isEnabled {
            try? writeAgent(executable: executable)
        }
    }

    private static func writeAgent(executable: String) throws {
        let directory = agentURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let plist: [String: Any] = [
                "Label": label,
                "ProgramArguments": [executable],
                "RunAtLoad": true,
                "LimitLoadToSessionType": "Aqua",
                "ProcessType": "Interactive",
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            // Atomic write: launchd must never read a half-written plist at login.
            try data.write(to: agentURL, options: .atomic)
        } catch {
            throw LoginItemError.writeFailed
        }
    }

    /// Removing the plist is enough to stop the next login; the job already loaded in this
    /// session is left alone so the running app is not terminated.
    private static func removeAgent() {
        try? FileManager.default.removeItem(at: agentURL)
    }
}

enum LoginItemError: LocalizedError {
    case notBundled
    case writeFailed

    var errorDescription: String? {
        switch self {
        case .notBundled:
            return "开机自启需要以 .app 形式运行"
        case .writeFailed:
            return "无法写入登录项，请检查对 ~/Library/LaunchAgents 的访问权限"
        }
    }
}
