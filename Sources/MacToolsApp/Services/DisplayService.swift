import AppKit
import CoreAudio
import CoreGraphics
import Foundation
import IOKit
import Observation
import os

/// One display as the control layer sees it.
struct ManagedDisplay: Identifiable, Equatable {
    enum ControlMethod: String {
        case ddc = "硬件（DDC）"
        case apple = "硬件（Apple）"
        case unavailable = "不可用"

        var isHardware: Bool { self != .unavailable }

        /// Compact form for the menu bar panel, where a full-width label would clip.
        var shortLabel: String {
            switch self {
            case .ddc: return "DDC"
            case .apple: return "Apple"
            case .unavailable: return "不可用"
            }
        }
    }

    let id: CGDirectDisplayID
    var name: String
    var isBuiltin: Bool
    var method: ControlMethod
    var brightness: Float
    var supportsVolume: Bool
    /// Physical port for an external panel (`HDMI`, `DisplayPort`, `Type-C`), when the system
    /// exposes it.
    var connection: String?
}

/// Controls display brightness and volume the way MonitorControl does: DDC/CI over the
/// DisplayPort AUX channel for external monitors, DisplayServices for Apple panels, with a
/// gamma-table fallback for displays that do not answer DDC.
///
/// Reads and writes share one serial queue: an I2C transaction is slow (tens of milliseconds),
/// and two overlapping writes make some monitors drop the reply entirely.
@Observable
final class DisplayService: @unchecked Sendable {
    private(set) var displays: [ManagedDisplay] = []
    private(set) var isRefreshing = false

    /// Fades brightness towards the new value instead of jumping.
    var smoothBrightness = true {
        didSet { UserDefaults.standard.set(smoothBrightness, forKey: PreferenceKey.displaySmoothBrightness) }
    }

    /// Applies the same brightness to the Apple panels (built-in and Apple external) whenever
    /// any display is adjusted.
    var syncBrightness = false {
        didSet { UserDefaults.standard.set(syncBrightness, forKey: PreferenceKey.displaySyncBrightness) }
    }

    @ObservationIgnored private let workQueue = DispatchQueue(label: "MacTools.display.control", qos: .userInitiated)
    @ObservationIgnored private var links: [CGDirectDisplayID: OpaquePointer] = [:]
    @ObservationIgnored private var volumeSupport: [CGDirectDisplayID: (current: UInt16, max: UInt16)] = [:]
    @ObservationIgnored private var gammaDefaults: [CGDirectDisplayID: GammaTable] = [:]

    /// VCP 0x10's maximum per display, read once while enumerating instead of on every write: an
    /// extra I2C round trip inside a key press is what makes the OSD feel sluggish.
    @ObservationIgnored private var brightnessMaximum: [CGDirectDisplayID: UInt16] = [:]

    /// Displays whose DDC link was confirmed to follow VCP 0x10 writes, and displays that
    /// acknowledge the write without moving. The latter are dimmed through the gamma ramp so the
    /// key still has a visible effect — some panels accept the packet and ignore the value.
    @ObservationIgnored private var ddcVerified: Set<CGDirectDisplayID> = []
    @ObservationIgnored private var ddcIgnored: Set<CGDirectDisplayID> = []

    /// Consecutive read-backs that disagreed with the value that was written. One slow sample on a
    /// lossy AUX link must not move a working panel onto the gamma ramp for the rest of the session.
    @ObservationIgnored private var ddcMismatches: [CGDirectDisplayID: Int] = [:]

    /// Final writes spent on the gamma fallback, so a display flagged by a bad read-back gets its
    /// DDC link tried again later instead of staying dimmed through gamma until the next refresh.
    @ObservationIgnored private var ddcIgnoredWrites: [CGDirectDisplayID: Int] = [:]

    /// Pending brightness targets, one per display, plus whether the pump is already running.
    ///
    /// Every request only records the newest target; the single pump drains whatever is queued and
    /// eases towards it. Pressing the key eight times quickly therefore writes eight steps instead
    /// of queueing eight full transactions — that queue was what made the external panel feel a
    /// beat behind the key.
    private struct BrightnessJob {
        var value: Float
        var animated: Bool
        var from: Float
        var method: ManagedDisplay.ControlMethod
        var link: OpaquePointer?
        var gamma: GammaTable?
    }

    private let writeLock = NSLock()
    private var pendingBrightness: [CGDirectDisplayID: BrightnessJob] = [:]
    private var writtenBrightness: [CGDirectDisplayID: Float] = [:]
    private var isPumping = false

    @ObservationIgnored private var autoBrightnessTimer: Timer?
    @ObservationIgnored private var lastBuiltinBrightness: Float?
    @ObservationIgnored private var eventTap: CFMachPort?
    @ObservationIgnored private var eventTapSource: CFRunLoopSource?
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?
    @ObservationIgnored private var screensWakeObserver: NSObjectProtocol?
    @ObservationIgnored private var screenObserver: NSObjectProtocol?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    /// How many extra `refresh()` attempts are left for a monitor whose DDC proxy is not in the
    /// IORegistry yet. Bounded so an unsupported panel is not polled forever.
    @ObservationIgnored private var missingLinkRetries = 0

    private struct GammaTable {
        var red: [CGGammaValue]
        var green: [CGGammaValue]
        var blue: [CGGammaValue]
        var sampleCount: UInt32
    }

    init() {
        if let stored = UserDefaults.standard.object(forKey: PreferenceKey.displaySmoothBrightness) as? Bool {
            smoothBrightness = stored
        }
        if let stored = UserDefaults.standard.object(forKey: PreferenceKey.displaySyncBrightness) as? Bool {
            syncBrightness = stored
        }
    }

    // MARK: - Enumeration

    @MainActor
    func refresh() {
        guard !isRefreshing else { return }
        isRefreshing = true

        var count: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetOnlineDisplayList(count, &ids, &count)
        ids = Array(ids.prefix(Int(count)))

        let names = Self.screenNames()
        let connections = Self.portTypes()
        // Keep what is already known about each display until the probe below confirms it. Building
        // the list from scratch set every external panel back to `.unavailable` for the length of
        // the probe, and a brightness key pressed in that window was consumed with nothing to
        // write to — which is what made the keys fail intermittently while a panel was open.
        let known = Dictionary(uniqueKeysWithValues: displays.map { ($0.id, $0) })
        let found = ids.map { id -> ManagedDisplay in
            let builtin = CGDisplayIsBuiltin(id) != 0
            let name = names[id] ?? (builtin ? "内置显示器" : "显示器 \(id)")
            let previous = known[id]
            return ManagedDisplay(
                id: id,
                name: name,
                isBuiltin: builtin,
                method: builtin ? .apple : (previous?.method ?? .unavailable),
                brightness: builtin ? Self.appleBrightness(id) : (previous?.brightness ?? 0),
                supportsVolume: builtin ? false : (previous?.supportsVolume ?? false),
                connection: builtin ? nil : connections[name]
            )
        }
        displays = found.sorted { $0.id < $1.id }

        let externals = found.filter { !$0.isBuiltin }.map(\.id)
        // Addresses rather than the pointers themselves: `OpaquePointer` is not `Sendable`, and
        // only identity is needed to tell a rebuilt endpoint from the one already probed.
        let previousLinkAddresses = links.mapValues { UInt(bitPattern: $0) }
        let previousMaximum = brightnessMaximum
        let previousVolume = volumeSupport
        workQueue.async { [weak self] in
            guard let self else { return }
            let matched = Self.matchDDCLinks(externalDisplayIDs: externals)
            var brightness: [CGDirectDisplayID: Float] = [:]
            var maximum: [CGDirectDisplayID: UInt16] = [:]
            var volume: [CGDirectDisplayID: (current: UInt16, max: UInt16)] = [:]
            var maximums = previousMaximum
            var volumes = previousVolume

            for (id, service) in matched {
                let linkChanged = previousLinkAddresses[id] != UInt(bitPattern: service)
                // Probing a link that did not change costs an I2C round trip per VCP while the
                // brightness keys wait behind it on this queue. Only a new endpoint, or a value
                // that was never read, is worth the transaction.
                let probe = linkChanged
                    || previousMaximum[id] == nil
                    || (known[id]?.brightness ?? 0) == 0
                if probe, let values = Self.ddcRead(service, command: 0x10) {
                    brightness[id] = Float(values.current) / Float(max(values.max, 1))
                    maximum[id] = values.max
                }
                if probe, let values = Self.ddcRead(service, command: 0x62), values.max > 0 {
                    volume[id] = values
                }
                maximums[id] = maximum[id] ?? maximums[id] ?? 100
                if let read = volume[id] { volumes[id] = read }
            }

            // A rebuilt endpoint invalidates everything learned about the old one, and only then:
            // clearing this state on every refresh also re-triggered the read-back check and threw
            // away the last written value, so the next key press started from the wrong base.
            for (id, service) in matched where previousLinkAddresses[id] != UInt(bitPattern: service) {
                self.ddcVerified.remove(id)
                self.ddcIgnored.remove(id)
                self.ddcMismatches[id] = nil
                self.ddcIgnoredWrites[id] = nil
                self.writeLock.lock()
                self.writtenBrightness[id] = nil
                self.writeLock.unlock()
            }

            DispatchQueue.main.async {
                self.links = matched
                self.volumeSupport = volumes
                self.brightnessMaximum = maximums
                self.displays = self.displays.map { display in
                    var display = display
                    if matched[display.id] != nil {
                        display.method = .ddc
                        display.supportsVolume = volumes[display.id] != nil
                        display.brightness = brightness[display.id] ?? display.brightness
                    } else if !display.isBuiltin {
                        display.method = .unavailable
                        display.brightness = self.gammaBrightness(display.id)
                    }
                    if display.isBuiltin {
                        display.brightness = Self.appleBrightness(display.id)
                    }
                    return display
                }
                self.captureGammaTables()
                for display in self.displays {
                    self.preferences[display.id] = Self.loadPreferences(display)
                }
                self.isRefreshing = false
                self.updateAutoBrightnessMonitor()

                // A monitor that is still powering on has no `DCPAVServiceProxy` yet, so the
                // match above can come back empty and leave its keys dead until the next manual
                // refresh. Retry a few times rather than waiting for the user to reopen a panel.
                let unmatched = self.displays.contains { !$0.isBuiltin && self.links[$0.id] == nil }
                if unmatched, self.missingLinkRetries < 3 {
                    self.missingLinkRetries += 1
                    self.scheduleRefresh(resetRetries: false)
                } else if !unmatched {
                    self.missingLinkRetries = 0
                }
            }
        }
    }

    /// Display names come from `NSScreen`; the CG display list does not carry them.
    private static func screenNames() -> [CGDirectDisplayID: String] {
        var names: [CGDirectDisplayID: String] = [:]
        for screen in NSScreen.screens {
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                continue
            }
            names[CGDirectDisplayID(truncating: number)] = screen.localizedName
        }
        return names
    }

    /// Connection type per external display, keyed by the product name CoreGraphics reports.
    ///
    /// CoreGraphics has no API for the physical port a display hangs off. The framebuffer nodes
    /// carry `Transport = { Upstream = "DP" | "HDMI" | … }` next to the EDID's product name, so the
    /// two are joined on that name.
    private static func portTypes() -> [String: String] {
        let link = displayLinkPort()
        var result: [String: String] = [:]

        for className in ["IOMobileFramebufferShim", "IOMobileFramebufferAP", "IOMobileFramebuffer"] {
            guard let matching = IOServiceMatching(className) else { continue }
            var iterator: io_iterator_t = 0
            guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS
            else { continue }

            while true {
                let service = IOIteratorNext(iterator)
                guard service != 0 else { break }
                defer { IOObjectRelease(service) }

                guard
                    let transport = property(service, "Transport") as? [String: Any],
                    let upstream = transport["Upstream"] as? String,
                    let attributes = property(service, "DisplayAttributes") as? [String: Any],
                    let product = attributes["ProductAttributes"] as? [String: Any],
                    let name = product["ProductName"] as? String
                else { continue }

                result[name] = portLabel(upstream, link: link)
            }
            IOObjectRelease(iterator)
        }
        return result
    }

    /// The connector carrying the display link: `Type-C` or `HDMI`.
    ///
    /// A USB-C display reaches the Mac as DisplayPort alt mode, so the framebuffer only reports
    /// `DP` whichever cable is used. The port controllers do distinguish them: the one carrying
    /// the link exposes an active `IOPortTransportStateDisplayPort` child — under `Port-USB-C@n`
    /// for alt mode, under `Port-HDMI@1` for an HDMI cable (whose transport sits idle otherwise).
    private static func displayLinkPort() -> String? {
        var iterator: io_iterator_t = 0
        guard IORegistryCreateIterator(
            kIOMainPortDefault,
            kIOServicePlane,
            IOOptionBits(kIORegistryIterateRecursively),
            &iterator
        ) == KERN_SUCCESS else { return nil }

        var usbc = 0
        var hdmi = 0
        while true {
            let entry = IOIteratorNext(iterator)
            guard entry != 0 else { break }
            defer { IOObjectRelease(entry) }

            guard let description = property(entry, "PortDescription") as? String,
                  description.hasPrefix("Port-USB-C") || description.hasPrefix("Port-HDMI"),
                  hasActiveDisplayPortLink(entry)
            else { continue }

            if description.hasPrefix("Port-USB-C") { usbc += 1 } else { hdmi += 1 }
        }
        IOObjectRelease(iterator)

        if usbc > 0, hdmi == 0 { return "Type-C" }
        if hdmi > 0, usbc == 0 { return "HDMI" }
        return nil
    }

    /// Whether a port currently carries a live DisplayPort link. The same port exposes the
    /// transport node even when idle, so the `Active` flag is what separates the two.
    private static func hasActiveDisplayPortLink(_ port: io_object_t) -> Bool {
        var iterator: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(port, kIOServicePlane, &iterator) == KERN_SUCCESS
        else { return false }

        var active = false
        while true {
            let child = IOIteratorNext(iterator)
            guard child != 0 else { break }
            defer { IOObjectRelease(child) }

            guard property(child, "TransportTypeDescription") as? String == "DisplayPort",
                  (property(child, "Active") as? NSNumber)?.boolValue == true
            else { continue }

            active = true
        }
        IOObjectRelease(iterator)
        return active
    }

    private static func portLabel(_ raw: String, link: String?) -> String {
        switch raw.uppercased() {
        case "HDMI": return "HDMI"
        case "DP", "DISPLAYPORT": return link ?? "DisplayPort"
        case "CC", "USBC", "USB-C", "TYPE-C": return "Type-C"
        default: return raw
        }
    }


    // MARK: - Per-display preferences

    /// The four switches shown for one display. Mirrored here so the settings pane redraws when
    /// a checkbox changes; `UserDefaults` stays the source of truth across launches.
    struct Preferences {
        var ddc = true
        var osd = true
        var gamma = false
        /// Mirrors the Mac's own (ambient-light) brightness onto this display.
        var autoBrightness = false
    }

    private(set) var preferences: [CGDirectDisplayID: Preferences] = [:]

    func preferences(for id: CGDirectDisplayID) -> Preferences {
        if let stored = preferences[id] { return stored }
        guard let display = displays.first(where: { $0.id == id }) else { return Preferences() }
        return Self.loadPreferences(display)
    }
    func usesHardwareDDC(_ id: CGDirectDisplayID) -> Bool {
        preferences(for: id).ddc
    }

    func hidesSystemVolumeOSD(_ id: CGDirectDisplayID) -> Bool {
        preferences(for: id).osd
    }

    func avoidsGamma(_ id: CGDirectDisplayID) -> Bool {
        preferences(for: id).gamma
    }

    func setUsesHardwareDDC(_ value: Bool, for id: CGDirectDisplayID) {
        update(id) { $0.ddc = value }
    }

    func setHidesSystemVolumeOSD(_ value: Bool, for id: CGDirectDisplayID) {
        update(id) { $0.osd = value }
    }

    func setAvoidsGamma(_ value: Bool, for id: CGDirectDisplayID) {
        update(id) { $0.gamma = value }
    }

    func syncsAutoBrightness(_ id: CGDirectDisplayID) -> Bool {
        preferences(for: id).autoBrightness
    }

    func setSyncsAutoBrightness(_ value: Bool, for id: CGDirectDisplayID) {
        update(id) { $0.autoBrightness = value }
        if value, let level = Self.builtinBrightness() {
            setBrightness(level, for: id, animated: true)
        }
        updateAutoBrightnessMonitor()
    }

    /// Restores this display's switches and puts its brightness back where it started.
    func reset(_ display: ManagedDisplay) {
        let defaults = UserDefaults.standard
        for field in ["ddc", "osd", "gamma", "autoBrightness"] {
            defaults.removeObject(forKey: Self.key(field, display.id))
        }
        preferences[display.id] = Preferences()
        setBrightness(display.isBuiltin ? Self.appleBrightness(display.id) : 0.5, for: display.id, animated: false)
        updateAutoBrightnessMonitor()
    }

    private func update(_ id: CGDirectDisplayID, _ change: (inout Preferences) -> Void) {
        var updated = preferences(for: id)
        change(&updated)
        preferences[id] = updated

        let defaults = UserDefaults.standard
        defaults.set(updated.ddc, forKey: Self.key("ddc", id))
        defaults.set(updated.osd, forKey: Self.key("osd", id))
        defaults.set(updated.gamma, forKey: Self.key("gamma", id))
        defaults.set(updated.autoBrightness, forKey: Self.key("autoBrightness", id))
    }

    private static func loadPreferences(_ display: ManagedDisplay) -> Preferences {
        // Defaults follow what the display can actually do: DDC only where a DDC link exists,
        // the OSD switch only for monitors that expose a volume control, and gamma untouched on
        // the Apple panel because its brightness is native.
        let defaults = UserDefaults.standard
        var prefs = Preferences(
            ddc: display.method == .ddc,
            osd: display.supportsVolume,
            // Gamma is the fallback for a DDC link that acknowledges writes without applying
            // them, so it stays available by default on external panels.
            gamma: false
        )
        if let value = defaults.object(forKey: key("ddc", display.id)) as? Bool { prefs.ddc = value }
        if let value = defaults.object(forKey: key("osd", display.id)) as? Bool { prefs.osd = value }
        if let value = defaults.object(forKey: key("gamma", display.id)) as? Bool { prefs.gamma = value }
        if let value = defaults.object(forKey: key("autoBrightness", display.id)) as? Bool {
            prefs.autoBrightness = value
        }
        return prefs
    }

    private static func key(_ field: String, _ id: CGDirectDisplayID) -> String {
        "display.\(id).\(field)"
    }

    // MARK: - Brightness

    func brightness(of id: CGDirectDisplayID) -> Float {
        displays.first { $0.id == id }?.brightness ?? 0
    }

    /// Writes brightness for one display, optionally animating towards the target.
    func setBrightness(_ value: Float, for id: CGDirectDisplayID, animated: Bool? = nil) {
        let target = min(max(value, 0), 1)
        guard let index = displays.firstIndex(where: { $0.id == id }) else { return }

        let previous = displays[index].brightness
        displays[index].brightness = target

        writeLock.lock()
        let from = writtenBrightness[id] ?? previous
        writeLock.unlock()

        let job = BrightnessJob(
            value: target,
            animated: animated ?? smoothBrightness,
            from: from,
            method: displays[index].method,
            link: links[id],
            gamma: gammaDefaults[id]
        )
        enqueue(job, for: id)
    }

    /// Records the newest target for a display and starts the pump if it is idle.
    private func enqueue(_ job: BrightnessJob, for id: CGDirectDisplayID) {
        writeLock.lock()
        pendingBrightness[id] = job
        let needsPump = !isPumping
        isPumping = true
        writeLock.unlock()

        guard needsPump else { return }
        workQueue.async { [weak self] in
            self?.pump()
        }
    }

    /// Drains the queued targets, easing each display towards its newest value.
    ///
    /// Runs on `workQueue`; the lock covers only the hand-off, so a key press never waits for an
    /// in-flight I2C transaction before its own value is recorded.
    private func pump() {
        while true {
            writeLock.lock()
            let batch = pendingBrightness
            pendingBrightness.removeAll()
            if batch.isEmpty {
                isPumping = false
                writeLock.unlock()
                return
            }
            writeLock.unlock()

            var stillMoving = false
            for (id, job) in batch {
                writeLock.lock()
                let current = writtenBrightness[id] ?? job.from
                writeLock.unlock()
                let next: Float
                if job.animated, abs(job.value - current) > 0.01 {
                    next = current + (job.value - current) * 0.5
                    stillMoving = true
                } else {
                    next = job.value
                }

                write(next, to: id, method: job.method, link: job.link, gamma: job.gamma)
                writeLock.lock()
                writtenBrightness[id] = next
                writeLock.unlock()

                if next != job.value {
                    writeLock.lock()
                    // A newer request may have arrived while this step was written; keep that one.
                    if pendingBrightness[id] == nil {
                        var resume = job
                        resume.from = next
                        pendingBrightness[id] = resume
                    }
                    writeLock.unlock()
                } else {
                    verifyDDCIfNeeded(id, job: job)
                }
            }

            if stillMoving { usleep(16_000) }
        }
    }

    /// One-time check that the panel actually follows the value it was sent.
    ///
    /// Some monitors acknowledge VCP 0x10 and keep the old brightness. That is invisible to the
    /// protocol, so the first write of a session is read back; a panel that does not echo the new
    /// value is dimmed through the gamma ramp from then on, which it always honours.
    private func verifyDDCIfNeeded(_ id: CGDirectDisplayID, job: BrightnessJob) {
        guard job.method == .ddc,
              let link = job.link,
              !ddcVerified.contains(id),
              !ddcIgnored.contains(id)
        else { return }

        let expected = UInt16((Float(brightnessMaximum[id] ?? 100) * job.value).rounded())
        // Panels apply a new brightness lazily, but the old loop of four blocking read-backs held
        // this serial queue for up to a second right after a key press, so the next press waited
        // behind a check it did not need. One read now, and a panel is only moved to gamma after
        // several ramps disagree — a single slow sample is not proof the link is dead.
        usleep(80_000)
        if let echoed = Self.ddcRead(link, command: 0x10),
           echoed.max > 0,
           abs(Int(echoed.current) - Int(expected)) <= 1 {
            ddcVerified.insert(id)
            ddcMismatches[id] = nil
            ddcIgnoredWrites[id] = nil
            return
        }

        let mismatches = (ddcMismatches[id] ?? 0) + 1
        ddcMismatches[id] = mismatches
        guard mismatches >= 2 else { return }
        ddcIgnored.insert(id)
        ddcIgnoredWrites[id] = 0
        applyGamma(job.value, to: id, table: job.gamma)
    }

    /// Media-key path: one notch (1/16) or a fine notch (1/64, with Option held).
    ///
    /// The display under the pointer is the one adjusted, matching what the keyboard keys mean
    /// on a multi-monitor desk: the hardware the mouse is currently on is the hardware the user
    /// is looking at.
    @discardableResult
    func stepBrightness(up: Bool, small: Bool) -> Bool {
        guard let target = displayUnderPointer() else { return false }

        // macOS drives only the built-in panel when a brightness key reaches it. Letting a press
        // fall through while the pointer is on an external monitor therefore dims the built-in
        // one instead, which reads as "the built-in display went black by itself". Consume the
        // key whenever the pointer sits on a display this app owns the press for.
        guard target.method.isHardware else {
            // The monitor is attached but its DDC endpoint was not matched — typically the second
            // right after waking, before the IORegistry settles. Consume the press and rebuild the
            // link so the next one lands, instead of leaving the keys dead until a manual refresh.
            if !target.isBuiltin {
                Task { @MainActor [weak self] in self?.refresh() }
            }
            return true
        }

        let step: Float = small ? 1.0 / 64 : 1.0 / 16
        // The Apple panel can be changed by the system or by another app between presses, so its
        // live value is read; DDC keeps the value this app last wrote, since a read costs an I2C
        // round trip inside the key handler.
        let base: Float = target.method == .apple ? Self.appleBrightness(target.id) : target.brightness
        let next = min(max(base + (up ? step : -step), 0), 1)
        setBrightness(next, for: target.id)
        Task { @MainActor in
            DisplayHUD.shared.show(symbol: "sun.max.fill", level: Double(next))
        }

        if syncBrightness, !target.isBuiltin {
            for display in displays where display.isBuiltin {
                setBrightness(next, for: display.id)
            }
        }
        return true
    }

    /// The topmost display containing the pointer; overlapping mirrors resolve to the smaller
    /// one so the built-in panel never wins over the monitor sitting in front of it.
    private func displayUnderPointer() -> ManagedDisplay? {
        guard let location = CGEvent(source: nil)?.location else { return nil }
        return displays
            .filter { CGDisplayBounds($0.id).contains(location) }
            .min { lhs, rhs in
                let left = CGDisplayBounds(lhs.id)
                let right = CGDisplayBounds(rhs.id)
                return left.width * left.height < right.width * right.height
            }
    }

    private func write(
        _ value: Float,
        to id: CGDirectDisplayID,
        method: ManagedDisplay.ControlMethod,
        link: OpaquePointer?,
        gamma: GammaTable?
    ) {
        switch method {
        case .apple:
            _ = DisplayServices.shared.setBrightness(id, value)
        case .ddc:
            if ddcIgnored.contains(id) {
                // The gamma fallback keeps the key working when the panel ignores VCP 0x10, but a
                // read-back that failed once is weak evidence. Give the hardware link another
                // chance after a handful of writes rather than keeping the panel on gamma until
                // the next refresh.
                let writes = (ddcIgnoredWrites[id] ?? 0) + 1
                if writes >= 32 {
                    ddcIgnored.remove(id)
                    ddcIgnoredWrites[id] = nil
                } else {
                    ddcIgnoredWrites[id] = writes
                }
            }
            guard let link, usesHardwareDDC(id), !ddcIgnored.contains(id) else {
                applyGamma(value, to: id, table: gamma)
                return
            }
            let maxValue = brightnessMaximum[id] ?? 100
            let raw = UInt16((Float(maxValue) * value).rounded())
            guard Self.ddcWrite(link, command: 0x10, value: raw) else {
                applyGamma(value, to: id, table: gamma)
                return
            }
        case .unavailable:
            applyGamma(value, to: id, table: gamma)
        }
    }

    // MARK: - Volume

    @discardableResult
    func stepVolume(up: Bool) -> Bool {
        guard let target = displayUnderPointer(),
              hidesSystemVolumeOSD(target.id),
              routesAudio(to: target),
              let service = links[target.id],
              volumeSupport[target.id] != nil
        else { return false }

        workQueue.async {
            guard let current = Self.ddcRead(service, command: 0x62), current.max > 0 else { return }
            let step = UInt16(max(Int(current.max) / 32, 1))
            let next: UInt16 = up
                ? min(current.current + step, current.max)
                : current.current > step ? current.current - step : 0
            _ = Self.ddcWrite(service, command: 0x62, value: next)
            let level = Double(next) / Double(current.max)
            Task { @MainActor in
                DisplayHUD.shared.show(symbol: "speaker.wave.2.fill", level: level)
            }
        }
        return true
    }

    @discardableResult
    func toggleMute() -> Bool {
        guard let target = displayUnderPointer(),
              hidesSystemVolumeOSD(target.id),
              routesAudio(to: target),
              let service = links[target.id],
              volumeSupport[target.id] != nil
        else { return false }

        workQueue.async {
            guard let mute = Self.ddcRead(service, command: 0x8D) else { return }
            let muted = mute.current == 1
            _ = Self.ddcWrite(service, command: 0x8D, value: muted ? 2 : 1)
            Task { @MainActor in
                DisplayHUD.shared.show(
                    symbol: muted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                    level: muted ? 0 : 0.5
                )
            }
        }
        return true
    }

    /// Whether macOS is currently playing through this panel's own speakers.
    ///
    /// The volume-key takeover belongs to the monitor's audio path only. With the MacBook
    /// speakers, AirPods or any other output selected, the press must fall through so the
    /// system keeps controlling that device and draws its own HUD.
    private func routesAudio(to display: ManagedDisplay) -> Bool {
        guard !display.isBuiltin, let output = Self.defaultAudioOutputName() else { return false }
        let outputName = Self.normalizedDeviceName(output)
        let displayName = Self.normalizedDeviceName(display.name)
        guard outputName.count >= 4, displayName.count >= 4 else { return false }
        return outputName.contains(displayName) || displayName.contains(outputName)
    }

    /// Name of the default output device, matching what Sound settings displays.
    private static func defaultAudioOutputName() -> String? {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID
        ) == noErr, deviceID != kAudioObjectUnknown else { return nil }

        var name: Unmanaged<CFString>?
        var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var nameAddress = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(
            deviceID, &nameAddress, 0, nil, &nameSize, &name
        ) == noErr, let name else { return nil }
        return name.takeRetainedValue() as String
    }

    /// Model names differ in spacing and punctuation between CoreAudio and IOKit, so the
    /// comparison ignores case and separators ("DELL U2723QE" vs "DELL-U2723QE").
    private static func normalizedDeviceName(_ name: String) -> String {
        name.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    // MARK: - Gamma fallback

    private func captureGammaTables() {
        for display in displays where !display.isBuiltin {
            guard gammaDefaults[display.id] == nil else { continue }
            var red = [CGGammaValue](repeating: 0, count: 256)
            var green = [CGGammaValue](repeating: 0, count: 256)
            var blue = [CGGammaValue](repeating: 0, count: 256)
            var count: UInt32 = 0
            if CGGetDisplayTransferByTable(display.id, 256, &red, &green, &blue, &count) == .success, count > 0 {
                gammaDefaults[display.id] = GammaTable(red: red, green: green, blue: blue, sampleCount: count)
            }
        }
    }

    private func gammaBrightness(_ id: CGDirectDisplayID) -> Float {
        guard let table = gammaDefaults[id] else { return 1 }
        var red = [CGGammaValue](repeating: 0, count: 256)
        var green = [CGGammaValue](repeating: 0, count: 256)
        var blue = [CGGammaValue](repeating: 0, count: 256)
        var count: UInt32 = 0
        guard CGGetDisplayTransferByTable(id, 256, &red, &green, &blue, &count) == .success else { return 1 }
        let peak = red.max() ?? 0
        let baseline = table.red.max() ?? 1
        return baseline > 0 ? min(max(Float(peak / baseline), 0), 1) : 1
    }

    private func applyGamma(_ value: Float, to id: CGDirectDisplayID, table: GammaTable?) {
        guard !avoidsGamma(id), let table else { return }
        let scaledRed = table.red.map { $0 * value }
        let scaledGreen = table.green.map { $0 * value }
        let scaledBlue = table.blue.map { $0 * value }
        CGSetDisplayTransferByTable(id, table.sampleCount, scaledRed, scaledGreen, scaledBlue)
    }

    private static func appleBrightness(_ id: CGDirectDisplayID) -> Float {
        DisplayServices.shared.brightness(id) ?? 1
    }

    // MARK: - Media keys

    /// Takes over the brightness and volume keys for the displays that opted in.
    ///
    /// The tap only swallows an event when a display actually handled it, so a Mac without any
    /// opted-in monitor keeps its native keys and OSDs.
    func startMediaKeyMonitoring() {
        guard eventTap == nil else { return }
        let mask = CGEventMask(1 << 14) // NX_SYSDEFINED
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let service = Unmanaged<DisplayService>.fromOpaque(userInfo).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    // A slow DDC read can make the system disable the tap; without re-enabling,
                    // every later key would fall through to macOS and only the built-in panel
                    // would react.
                    service.reenableMediaTap()
                    return Unmanaged.passUnretained(event)
                }
                return service.handleSystemDefined(event) ? nil : Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            return
        }
        eventTap = tap
        eventTapSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), eventTapSource, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.reenableMediaTap()
            Task { @MainActor in self?.scheduleRefresh() }
        }

        screensWakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.reenableMediaTap()
            Task { @MainActor in self?.scheduleRefresh() }
        }

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.scheduleRefresh() }
        }
    }

    /// Re-enumerates after a wake or a display change.
    ///
    /// Both transitions rebuild the displays and their `DCPAVServiceProxy` endpoints, so a link
    /// captured before them can point at a dead service: right after waking, external brightness
    /// keys would do nothing. Waiting a moment lets the IORegistry settle before refreshing.
    @MainActor
    private func scheduleRefresh(resetRetries: Bool = true) {
        if resetRetries { missingLinkRetries = 0 }
        refreshTask?.cancel()
        refreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled else { return }
            self?.refresh()
        }
    }

    private func reenableMediaTap() {
        guard let eventTap, !CGEvent.tapIsEnabled(tap: eventTap) else { return }
        CGEvent.tapEnable(tap: eventTap, enable: true)
    }

    private func handleSystemDefined(_ event: CGEvent) -> Bool {
        guard let nsEvent = NSEvent(cgEvent: event), nsEvent.type == .systemDefined else { return false }
        let data = nsEvent.data1
        var keyCode = (data & 0xffff_0000) >> 16

        // Hardware keyboards put the key state in bits 8–15 (0x0A down, 0x0B up); the value is
        // not the low word, which is why comparing the whole low 16 bits silently dropped every
        // physical press and let macOS adjust only the built-in panel.
        let keyState = (data & 0x0000_ff00) >> 8

        // Some keyboards and synthetic sources leave the key in the CG keycode field instead of
        // the NX data word, so fall back to it rather than dropping the press.
        if keyCode == 0 {
            keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
        }

        guard keyState == 0x0A else { return false }

        let small = event.flags.contains(.maskAlternate)
        switch keyCode {
        case 2: return stepBrightness(up: true, small: small)
        case 3: return stepBrightness(up: false, small: small)
        case 0: return stepVolume(up: true)
        case 1: return stepVolume(up: false)
        case 7: return toggleMute()
        default: return false
        }
    }

    // MARK: - DDC

    /// Matches each external CG display to its `DCPAVServiceProxy` I2C endpoint.
    ///
    /// The proxy carries the panel's product name and serial, so the match is by identity rather
    /// than by list order, which is not guaranteed to agree between IORegistry and CoreGraphics.
    private static func matchDDCLinks(externalDisplayIDs: [CGDirectDisplayID]) -> [CGDirectDisplayID: OpaquePointer] {
        guard !externalDisplayIDs.isEmpty else { return [:] }

        var candidates: [(name: String, serial: Int64, service: OpaquePointer)] = []
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        defer { IOObjectRelease(root) }

        var iterator = io_iterator_t()
        defer { IOObjectRelease(iterator) }
        guard IORegistryEntryCreateIterator(
            root, "IOService", IOOptionBits(kIORegistryIterateRecursively), &iterator
        ) == KERN_SUCCESS else {
            return [:]
        }

        while case let entry = IOIteratorNext(iterator), entry != IO_OBJECT_NULL {
            defer { IOObjectRelease(entry) }

            var nameBuffer = [CChar](repeating: 0, count: 128)
            guard IORegistryEntryGetName(entry, &nameBuffer) == KERN_SUCCESS,
                  String(cString: nameBuffer) == "DCPAVServiceProxy"
            else { continue }

            guard let location = property(entry, "Location") as? String, location == "External" else { continue }
            guard let service = ddcService(for: entry) else { continue }

            var productName = ""
            var serial: Int64 = 0
            if let attributes = property(entry, "DisplayAttributes") as? NSDictionary,
               let products = attributes["ProductAttributes"] as? NSDictionary {
                productName = products["ProductName"] as? String ?? ""
                serial = products["SerialNumber"] as? Int64 ?? 0
            }
            candidates.append((productName, serial, service))
        }

        var result: [CGDirectDisplayID: OpaquePointer] = [:]
        var unused = Set(candidates.indices)

        for displayID in externalDisplayIDs {
            let serial = Int64(CGDisplaySerialNumber(displayID))
            let screenName = NSScreen.screens
                .first {
                    ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?
                        .uint32Value == displayID
                }?
                .localizedName

            var best: (index: Int, score: Int)?
            for index in unused {
                let candidate = candidates[index]
                var score = 0
                if candidate.serial != 0, candidate.serial == serial { score += 4 }
                if let screenName, !candidate.name.isEmpty,
                   screenName.localizedCaseInsensitiveContains(candidate.name)
                    || candidate.name.localizedCaseInsensitiveContains(screenName)
                {
                    score += 2
                }
                if best == nil || score > best!.score {
                    best = (index, score)
                }
            }

            guard let best, best.score > 0 else { continue }
            unused.remove(best.index)
            result[displayID] = candidates[best.index].service
        }

        // Some monitors expose no product attributes at all, in which case name and serial both
        // come back empty. There is still one proxy per external display, so pair the leftovers
        // in enumeration order rather than leaving the display uncontrollable.
        for displayID in externalDisplayIDs where result[displayID] == nil {
            guard let index = unused.first else { break }
            unused.remove(index)
            result[displayID] = candidates[index].service
        }

        return result
    }

    private static func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(
            entry, key as CFString, kCFAllocatorDefault, IOOptionBits(kIORegistryIterateRecursively)
        )?.takeRetainedValue()
    }

    private static func ddcService(for entry: io_registry_entry_t) -> OpaquePointer? {
        guard let create = PrivateIOKit.createAVService,
              let raw = create(kCFAllocatorDefault, entry)
        else { return nil }
        // The service has to outlive every later I2C transaction; the reference is kept for the
        // lifetime of the process rather than released with the matched display.
        let service = raw.takeRetainedValue()
        retainedServices.append(service)
        return OpaquePointer(Unmanaged.passUnretained(service).toOpaque())
    }

    private static var retainedServices: [CFTypeRef] = []

    /// Live brightness of the built-in panel, or nil when the Mac has none.
    static func builtinBrightness() -> Float? {
        guard let id = builtinDisplayID() else { return nil }
        return appleBrightness(id)
    }

    private static func builtinDisplayID() -> CGDirectDisplayID? {
        var count: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetOnlineDisplayList(count, &ids, &count)
        return ids.prefix(Int(count)).first { CGDisplayIsBuiltin($0) != 0 }
    }

    /// Runs the mirror timer only while an external display asks to follow the panel.
    ///
    /// Polling the Apple panel is pointless when no connected display has the switch on, so the
    /// timer is created and torn down with that condition instead of ticking over an idle loop.
    private func updateAutoBrightnessMonitor() {
        let needed = displays.contains { !$0.isBuiltin && syncsAutoBrightness($0.id) }
        guard needed else {
            autoBrightnessTimer?.invalidate()
            autoBrightnessTimer = nil
            lastBuiltinBrightness = nil
            return
        }
        guard autoBrightnessTimer == nil else { return }
        let timer = Timer(timeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.mirrorAutoBrightness() }
        }
        RunLoop.main.add(timer, forMode: .common)
        autoBrightnessTimer = timer
        lastBuiltinBrightness = Self.builtinBrightness()
    }

    /// Follows the Mac's ambient-light brightness onto the displays that asked for it.
    ///
    /// The Apple panel's value is polled rather than observed: its brightness changes are not
    /// published through any public API, and the timer only runs while a display asks to follow it.
    private func mirrorAutoBrightness() {
        guard let level = Self.builtinBrightness() else { return }
        defer { lastBuiltinBrightness = level }
        guard let previous = lastBuiltinBrightness, abs(level - previous) > 0.004 else { return }

        for display in displays where !display.isBuiltin && syncsAutoBrightness(display.id) {
            setBrightness(level, for: display.id, animated: true)
        }
    }

    private static func ddcRead(_ service: OpaquePointer, command: UInt8) -> (current: UInt16, max: UInt16)? {
        var reply = [UInt8](repeating: 0, count: 11)
        guard performDDC(service, send: [command], reply: &reply) else { return nil }
        return (UInt16(reply[8]) << 8 | UInt16(reply[9]), UInt16(reply[6]) << 8 | UInt16(reply[7]))
    }

    private static func ddcWrite(_ service: OpaquePointer, command: UInt8, value: UInt16) -> Bool {
        var reply: [UInt8] = []
        return performDDC(service, send: [command, UInt8(value >> 8), UInt8(value & 0xFF)], reply: &reply)
    }

    /// DDC/CI framing: source address 0x51, 7-bit destination 0x37, checksum over the packet.
    ///
    /// The link this app talks to (DP alt mode over USB-C) drops the first packet, so every request
    /// is sent twice. A `Set VCP` is not waited on: the panel holds its (short) acknowledgement
    /// until the next read, and that read tears it apart from a real reply by length — replies
    /// carry their own length, so the checksum sits at `2 + len` rather than always at index 10.
    /// Skipping the acknowledgement is what keeps a key press from costing three round trips.
    private static func performDDC(_ service: OpaquePointer, send: [UInt8], reply: inout [UInt8]) -> Bool {
        guard let write = PrivateIOKit.writeAVI2C, let read = PrivateIOKit.readAVI2C else { return false }

        var packet: [UInt8] = [UInt8(0x80 | (send.count + 1)), UInt8(send.count)] + send + [0]
        let checksumSeed: UInt8 = send.count == 1 ? 0x37 << 1 : (0x37 << 1) ^ 0x51
        packet[packet.count - 1] = checksum(seed: checksumSeed, data: packet, end: packet.count - 2)

        func sendPacket() {
            for _ in 0..<2 {
                usleep(6_000)
                _ = packet.withUnsafeMutableBytes { buffer in
                    write(service, 0x37, 0x51, buffer.baseAddress, UInt32(buffer.count))
                }
            }
        }

        guard !reply.isEmpty else {
            sendPacket()
            return true
        }

        for _ in 0..<3 {
            sendPacket()
            usleep(45_000)
            var buffer = [UInt8](repeating: 0, count: 11)
            let status = buffer.withUnsafeMutableBytes { raw in
                read(service, 0x37, 0, raw.baseAddress, UInt32(raw.count))
            }
            if status == 0 {
                let length = Int(buffer[1] & 0x7F)
                let checksumIndex = 2 + length
                if length == 8, checksumIndex < buffer.count,
                   buffer[4] == send[0],
                   checksum(seed: 0x50, data: buffer, end: checksumIndex - 1) == buffer[checksumIndex] {
                    reply = buffer
                    return true
                }
            }
            usleep(20_000)
        }
        return false
    }

    private static func checksum(seed: UInt8, data: [UInt8], end: Int) -> UInt8 {
        var value = seed
        for index in 0...end { value ^= data[index] }
        return value
    }
}

// MARK: - Private frameworks

/// `DisplayServices` is private; it is resolved at runtime so the app does not have to link a
/// framework that ships only with macOS.
private final class DisplayServices {
    typealias GetBrightness = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    typealias SetBrightness = @convention(c) (CGDirectDisplayID, Float) -> Int32

    static let shared = DisplayServices()

    private let get: GetBrightness?
    private let set: SetBrightness?

    private init() {
        guard let handle = dlopen(
            "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices",
            RTLD_LAZY
        ) else {
            get = nil
            set = nil
            return
        }
        get = dlsym(handle, "DisplayServicesGetBrightness").map {
            unsafeBitCast($0, to: GetBrightness.self)
        }
        set = dlsym(handle, "DisplayServicesSetBrightness").map {
            unsafeBitCast($0, to: SetBrightness.self)
        }
    }

    func brightness(_ id: CGDirectDisplayID) -> Float? {
        guard let get else { return nil }
        var value: Float = 0
        return get(id, &value) == 0 ? value : nil
    }

    func setBrightness(_ id: CGDirectDisplayID, _ value: Float) -> Bool {
        guard let set else { return false }
        return set(id, value) == 0
    }
}

/// The I2C helpers live in IOKit but are not in the public SDK headers, so they are resolved
/// through `dlsym` as well.
private enum PrivateIOKit {
    typealias CreateAVService = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    typealias WriteI2C = @convention(c) (OpaquePointer?, UInt32, UInt32, UnsafeMutableRawPointer?, UInt32) -> Int32
    typealias ReadI2C = @convention(c) (OpaquePointer?, UInt32, UInt32, UnsafeMutableRawPointer?, UInt32) -> Int32

    private static let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY)

    static let createAVService: CreateAVService? = handle.flatMap {
        dlsym($0, "IOAVServiceCreateWithService").map { unsafeBitCast($0, to: CreateAVService.self) }
    }
    static let writeAVI2C: WriteI2C? = handle.flatMap {
        dlsym($0, "IOAVServiceWriteI2C").map { unsafeBitCast($0, to: WriteI2C.self) }
    }
    static let readAVI2C: ReadI2C? = handle.flatMap {
        dlsym($0, "IOAVServiceReadI2C").map { unsafeBitCast($0, to: ReadI2C.self) }
    }
}
