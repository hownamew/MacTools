enum PreferenceKey {
    /// Raw value of `ScrollSmoothingLevel` — an `Int`, not a flag.
    static let scrollSmoothingLevel = "scroll.smoothingLevel"
    /// Superseded by ``scrollSmoothingLevel``; still read once so an existing on/off choice
    /// survives the upgrade as normal/off.
    static let legacyScrollSmoothing = "scroll.smoothing"
    static let scrollInversion = "scroll.inversion"
    /// Raw value of `ScrollSpeed`.
    static let scrollSpeed = "scroll.speed"
    /// Raw value of `ScrollModifierKey`, one per scroll function.
    static let scrollModifierHorizontal = "scroll.modifier.horizontal"
    static let scrollModifierZoom = "scroll.modifier.zoom"
    static let scrollModifierFine = "scroll.modifier.fine"
    static let scrollModifierQuick = "scroll.modifier.quick"
    static let launchAtLogin = "app.launchAtLogin"
    static let showInMenuBar = "app.showInMenuBar"
    /// Whether device artwork is fetched automatically once a device is known.
    static let deviceImagesAutoDownload = "resources.deviceImagesAutoDownload"
    /// Fade display brightness towards the new value instead of jumping.
    static let displaySmoothBrightness = "display.smoothBrightness"
    /// Mirror brightness changes onto the Apple panels.
    static let displaySyncBrightness = "display.syncBrightness"
    /// Whether the VPN kernel should be running; kept so a relaunch resumes the previous state.
    static let vpnEnabled = "vpn.enabled"
    /// Expose the mixed port to other machines on the LAN.
    static let vpnAllowLan = "vpn.allowLan"
    /// Refresh saved subscriptions every twelve hours while the app runs.
    static let vpnAutoUpdate = "vpn.autoUpdate"
    /// The user wants the system proxy pointed at the kernel whenever it is running.
    static let vpnSystemProxy = "vpn.systemProxy"
    /// Show the kernel's live transfer rates next to the menu bar icon.
    static let menuBarTraffic = "menubar.traffic"
    /// Hide those rates while both directions are idle.
    static let menuBarHideIdleTraffic = "menubar.trafficHideIdle"
    /// Which half of the speed tab is showing: `0` network, `1` disk.
    static let speedTestSection = "speedTest.section"
    /// Mount point of the volume the disk benchmark last ran against.
    static let speedTestVolume = "speedTest.disk.volume"
    /// Size of the sustained-write run, in GB.
    static let speedTestSustainedSize = "speedTest.disk.sustainedSize"
    /// JSON of the newest network result, so the pane can show it again after a relaunch.
    static let speedTestNetworkResult = "speedTest.lastNetworkResult"
    /// JSON of the newest disk result.
    static let speedTestDiskResult = "speedTest.lastDiskResult"
}
