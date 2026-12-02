import AppKit
import CoreGraphics
import Foundation
import os

/// Shared logger for the event layer.
///
/// The subsystem matches the app's bundle identifier so that
/// `log stream --predicate 'subsystem == "com.mactools.app"'` picks up both this and the
/// device layer.
let eventLayerLog = Logger(subsystem: "com.mactools.app", category: "EventLayer")

/// What the event layer is currently able to do. Drives the status text in the UI.
public enum ScrollEngineStatus: Sendable, Equatable {
    /// Neither smoothing nor inversion is switched on, so no tap is installed.
    case idle
    /// The user asked for a feature but Accessibility has not been granted yet.
    case waitingForPermission
    /// The tap is live and wheel events are being reshaped.
    case active
}

/// The event layer: watches raw wheel events and re-emits them as smooth, optionally
/// inverted pixel scrolls.
///
/// ## What this deliberately does not do
///
/// No button remapping and no gesture recognition. Those need a completely different
/// mechanism (diverting HID++ control IDs in the device layer) and were explicitly cut
/// from v1, so the tap stays as cheap as possible.
///
/// ## Two paths, on purpose
///
/// - **Smoothing off, inversion on** → the original event is negated *in place* and passed
///   through. Highest fidelity: units, phase and momentum are all preserved untouched.
/// - **Smoothing on (normal or high)** → the original event is swallowed and its distance is
///   replayed through Mac Mouse Fix's scroll pipeline: tick cadence → acceleration curve →
///   hybrid animation (linear ramp + drag tail). Inversion, if requested, is applied to the
///   direction before that pipeline so both features compose.
///
/// Both features off → no tap at all. Trackpad-style gestures are always passed through,
/// whichever path is active.
public final class ScrollEngine {
    /// Current tuning. Change it through `update(configuration:)`, not directly.
    public private(set) var configuration: ScrollConfiguration

    /// Whether the tap is installed and wheel events are being reshaped.
    public var isRunning: Bool { tap.isInstalled }

    public var status: ScrollEngineStatus {
        if !configuration.isActive { return .idle }
        return isRunning ? .active : .waitingForPermission
    }

    private let tap = ScrollEventTap()
    private let animator = ScrollAnimator()
    private let analyzer = ScrollAnalyzer()
    private let accelerationCurves = AccelerationCurveCache()
    private var permissionWatchdog: DispatchSourceTimer?
    private let eventSource = CGEventSource(stateID: .hidSystemState)

    // MARK: Handlers

    /// Handles extra mouse buttons that the app layer wants to remap.
    ///
    /// Forwarded to the tap rather than stored here so the engine keeps owning the event stream
    /// while the app keeps owning the mapping.
    public var mouseButtonHandler: ((Int, Bool) -> Bool)? {
        get { tap.mouseButtonHandler }
        set { tap.mouseButtonHandler = newValue }
    }

    /// Handles thumb-wheel rotation; `true` swallows the horizontal scroll it replaced.
    public var thumbwheelHandler: ((Int) -> Bool)? {
        get { tap.thumbwheelHandler }
        set { tap.thumbwheelHandler = newValue }
    }

    // MARK: Output state

    /// Whether the running animation sends gesture phases, and whether it splits into a
    /// momentum tail. Captured at animation start so `post(_:)` never has to guess.
    private var outputUsesGesturePhases = false
    private var outputUsesMomentumPhases = false
    private var lastMomentumHint: ScrollMomentumHint?
    /// Window under the pointer when the current glide started. Synthetic wheel events land on
    /// whatever window is under the pointer, so a glide that outlives a move to another window
    /// would otherwise keep scrolling the newly hovered page.
    private var glideWindow = 0
    /// System uptime of the last window lookup made while posting frames.
    private var lastGlideWindowCheck: TimeInterval = 0

    public init(configuration: ScrollConfiguration = .default) {
        self.configuration = configuration
        // `weak` so the tap does not keep the engine alive; the engine owns the tap.
        tap.handler = { [weak self] tick in
            self?.handle(tick) ?? .passThrough
        }
        tap.shouldZoom = { [weak self] tick in
            guard let self, let flag = self.configuration.modifiers.zoom.flag else { return false }
            return tick.modifiers.contains(flag)
        }
        animator.emit = { [weak self] frame in
            guard let self else { return }
            if frame.phase != .cancelled, self.stopGlideAtNewWindow() { return }
            self.post(frame)
        }
    }

    deinit {
        // The engine is expected to live for the whole app lifetime, but clean up anyway so
        // a deallocated engine can never leave a callback pointing at freed memory.
        stop()
    }

    // MARK: - Public API

    /// Applies new tuning and installs or removes the tap to match.
    public func update(configuration newValue: ScrollConfiguration) {
        guard newValue != configuration else { return }
        configuration = newValue

        // Any change to the feel invalidates in-flight state: the old animation was computed
        // from the old curve, and leaving it running would mix two different physics. The
        // cancellation is announced so a trackpad-style stream still gets its closing phase.
        animator.cancel(notifyCancelled: true)
        analyzer.reset()
        accelerationCurves.invalidate()
        lastMomentumHint = nil

        // TEMP DIAGNOSTIC: proves what the engine actually received from the UI, which is the
        // only way to tell a settings-plumbing bug from a scroll-feel bug.
        eventLayerLog.notice(
            "configuration smoothing=\(newValue.smoothingLevel.rawValue, privacy: .public) speed=\(newValue.speed.rawValue, privacy: .public) inversion=\(newValue.inversionEnabled, privacy: .public) modifiers=\(newValue.modifiers.horizontal.rawValue, privacy: .public)/\(newValue.modifiers.zoom.rawValue, privacy: .public)/\(newValue.modifiers.fine.rawValue, privacy: .public)/\(newValue.modifiers.quick.rawValue, privacy: .public)"
        )

        reconcile()
    }

    /// Whether the app has button remaps that need the tap even when scrolling is untouched.
    ///
    /// The tap is the only place side-button events can be intercepted, so switching smoothing
    /// and inversion both off must not uninstall it while a remap exists.
    public var needsTapForButtonRemaps = false

    /// Brings the tap in line with the current permission and preference state.
    ///
    /// Cheap and idempotent, so it is safe to call on every UI refresh — which is how the
    /// app notices that the user just flipped the Accessibility switch.
    public func reconcile() {
        let permitted = AccessCheck.accessibilityGranted
        let shouldRun = permitted && (configuration.isActive || needsTapForButtonRemaps)

        if shouldRun, !isRunning {
            if tap.install() {
                // Snapshot first: the log message is built in an escaping autoclosure, so
                // reading `self.configuration` inline there is not allowed without `self.`.
                let smoothing = configuration.smoothingLevel.rawValue
                let inversion = configuration.inversionEnabled
                // `.notice`, not `.info`: info-level messages are memory-only and never reach
                // the persisted log store, so `log show` could not tell an active layer from
                // a dead one. These transitions are exactly what needs to survive.
                eventLayerLog.notice("event layer installed (smoothing=\(smoothing, privacy: .public) inversion=\(inversion, privacy: .public))")
            } else {
                eventLayerLog.error("CGEvent.tapCreate refused although Accessibility is granted")
            }
        } else if !shouldRun, isRunning {
            stop()
            eventLayerLog.notice("event layer removed")
        }

        updatePermissionWatchdog()
    }

    /// Tears the event layer down and leaves the event stream untouched.
    public func stop() {
        animator.cancel()
        analyzer.reset()
        lastMomentumHint = nil
        outputUsesGesturePhases = false
        outputUsesMomentumPhases = false
        glideWindow = 0
        tap.uninstall()
    }

    // MARK: - Event handling

    private func handle(_ tick: ScrollTick) -> ScrollEventTap.Action {
        // Trackpads and the Magic Mouse already produce a smooth, phased gesture. Smoothing
        // them again would double-apply momentum, and flipping their direction is almost never
        // what someone asking to "fix my mouse wheel" wants, so they are never touched.
        if tick.isGesture {
            return .passThrough
        }

        // A wheel tick is the first sign that the pointer is somewhere new; stop the old glide
        // before its distance is added on top of the page the user is now pointing at.
        if animator.isRunning {
            cancelGlideIfPointerLeftWindow()
        }

        let timestamp = Double(tick.timestamp) / 1_000_000_000
        let config = configuration

        let signed = config.inversionEnabled ? tick.inverted() : tick

        guard config.smoothingLevel.isOn else {
            // Smoothing can be switched off while the previous glide is still running, so the
            // stream is closed before the raw event is handed back.
            if animator.isRunning {
                animator.cancel(notifyCancelled: true)
                lastMomentumHint = nil
            }
            // Inversion alone: let the system do everything else itself. With neither feature on
            // there is nothing to do, and the tap is not installed in that state anyway.
            guard config.inversionEnabled else { return .passThrough }
            return .invertInPlace
        }

        // MMF only takes over line-based wheel events. An event whose distance lives in the
        // pixel fields comes from a stream that is already continuous and dense, and
        // re-animating it would add lag without removing any staircase.
        guard !tick.usesPixelUnits else { return .passThrough }

        var vertical = signed.lineVertical
        var horizontal = signed.lineHorizontal
        if let flag = config.modifiers.horizontal.flag, signed.modifiers.contains(flag) {
            swap(&vertical, &horizontal)
        }
        guard vertical != 0 || horizontal != 0 else { return .swallow }

        // MMF animates one axis at a time: the dominant axis of the tick wins and the other
        // one is dropped. Mixing both would need a 2D animator for a case a wheel rarely makes.
        let axis: ScrollAxis = abs(vertical) >= abs(horizontal) ? .vertical : .horizontal
        let amount = axis == .vertical ? vertical : horizontal

        let direction: ScrollDirection
        switch (axis, amount > 0) {
        case (.vertical, true): direction = .up
        case (.vertical, false): direction = .down
        case (.horizontal, true): direction = .right
        case (.horizontal, false): direction = .left
        }

        // Input modifications are resolved once per tick, exactly like MMF: Quick wins over
        // Precise, and both win over the smoothness level for the duration of the hold.
        let quick = isHeld(config.modifiers.quick, in: tick.modifiers)
        let precision: ScrollPrecision = isHeld(config.modifiers.fine, in: tick.modifiers) ? .modifier : .none

        let tuning = ScrollPhysics.analysisTuning(level: config.smoothingLevel, quick: quick)
        let analysis = analyzer.update(
            timestamp: timestamp,
            direction: direction,
            tuning: tuning,
            prefillSmoothedInterval: config.smoothingLevel == .high && precision == .none && !quick
        )

        // Reversing the wheel mid-glide should stop the old motion, not scroll back and forth
        // at the same time. The reversal tick itself is swallowed; the next one starts clean.
        if analysis.directionChanged, animator.lastSpeed > 0 {
            animator.cancel(notifyCancelled: true)
            lastMomentumHint = nil
            return .swallow
        }

        let distance = pixelDistance(
            along: axis,
            amount: amount,
            analysis: analysis,
            configuration: config,
            precision: precision,
            quick: quick
        )
        guard distance > 0 else { return .swallow }

        let parameters = ScrollPhysics.animationParameters(
            for: config.smoothingLevel,
            precision: precision,
            quick: quick
        )

        // Switching from a gesture-style glide to a plain one mid-flight would leave the
        // destination waiting for an end phase, so close whatever is open first.
        if !parameters.sendGestureScrolls, lastMomentumHint != nil {
            closeActiveOutput()
        }
        outputUsesGesturePhases = parameters.sendGestureScrolls
        outputUsesMomentumPhases = parameters.sendMomentumScrolls

        if !animator.isRunning {
            glideWindow = windowNumberUnderPointer()
            lastGlideWindowCheck = ProcessInfo.processInfo.systemUptime
        }

        animator.start(
            distance: distance,
            direction: direction,
            baseDuration: parameters.baseDuration(forTickInterval: analysis.timeBetweenTicks),
            parameters: parameters
        )
        return .swallow
    }

    /// Stops the glide when the pointer has moved to another window since it started.
    ///
    /// Called from the animation callback, so it is throttled: a window lookup per frame would be
    /// wasted work when most glides never leave their window. Returns `true` when it cancelled,
    /// which means the frame that triggered the check must not be posted.
    private func stopGlideAtNewWindow() -> Bool {
        guard animator.isRunning, glideWindow != 0 else { return false }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastGlideWindowCheck >= 0.08 else { return false }
        lastGlideWindowCheck = now
        guard windowNumberUnderPointer() != glideWindow else { return false }
        animator.cancel(notifyCancelled: true)
        lastMomentumHint = nil
        return true
    }

    /// Unthrottled variant for the wheel-tick path, where the pointer position is authoritative.
    private func cancelGlideIfPointerLeftWindow() {
        guard glideWindow != 0, windowNumberUnderPointer() != glideWindow else { return }
        animator.cancel(notifyCancelled: true)
        lastMomentumHint = nil
    }

    private func windowNumberUnderPointer() -> Int {
        NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0)
    }

    /// Whether a binding is switched on and its key is held for this tick.
    private func isHeld(_ key: ScrollModifierKey, in flags: CGEventFlags) -> Bool {
        guard let flag = key.flag else { return false }
        return flags.contains(flag)
    }

    /// How far this tick should travel, in pixels.
    ///
    /// With `system` speed the wheel's own distance is replayed untouched, so the macOS
    /// scrolling-speed slider keeps working. Every other level ignores the incoming distance
    /// and asks the acceleration curve instead — that is the core of MMF's feel: distance is
    /// a function of how fast you flick, not of what one notch happens to report.
    private func pixelDistance(
        along axis: ScrollAxis,
        amount: Double,
        analysis: ScrollAnalysis,
        configuration config: ScrollConfiguration,
        precision: ScrollPrecision,
        quick: Bool
    ) -> Double {
        let displaySize = axis == .vertical
            ? ScrollDisplay.pixelHeight()
            : ScrollDisplay.pixelWidth()

        let pixels: Double
        let usesCurve = config.speed != .system || quick || precision == .modifier
        if !usesCurve {
            pixels = abs(amount) * config.pointsPerLine
        } else {
            let interval = max(analysis.timeBetweenTicks ?? ScrollTuning.tickIntervalMax, ScrollTuning.accelerationEnd)
            let curve = accelerationCurves.curve(
                level: config.smoothingLevel,
                speed: config.speed,
                axis: axis,
                displaySize: displaySize,
                precision: precision,
                quick: quick
            )
            pixels = max(curve?.evaluate(at: 1 / interval) ?? 0, 1)
        }

        var scale = 1.0

        // Swipe-to-accelerate. A sustained series of flicks grows the distance exponentially,
        // which is what makes long documents bearable with a notched wheel.
        if let speedup = ScrollPhysics.fastScrollCurve(level: config.smoothingLevel, precision: precision, quick: quick) {
            let factor = min(speedup.evaluate(at: Double(analysis.consecutiveSwipeCounter) + 1), 100_000)
            scale *= factor
        }

        return pixels * scale
    }

    // MARK: - Output

    private func post(_ frame: ScrollFrame) {
        guard outputUsesGesturePhases else {
            // Continuous path: phase-less pixel events. A closing frame with no movement has
            // nothing to say on this path.
            guard frame.pixel.vertical != 0 || frame.pixel.horizontal != 0 else { return }
            makeEvent(pixel: frame.pixel, phase: nil, momentum: nil)?
                .post(tap: .cgSessionEventTap)
            return
        }

        let isClosing = frame.phase == .ended || frame.phase == .cancelled
        if isClosing {
            closeStream(cancelled: frame.phase == .cancelled)
            return
        }

        let hint: ScrollMomentumHint = outputUsesMomentumPhases ? frame.momentumHint : .gesture
        if hint == .gesture {
            var phase: Int64 = frame.phase == .began ? 1 : 2
            if lastMomentumHint == .momentum {
                sendMomentumEnd()
                // MMF restarts the gesture phase after the coast instead of continuing it.
                phase = 1
            }
            makeEvent(pixel: frame.pixel, phase: phase, momentum: nil)?
                .post(tap: .cgSessionEventTap)
            lastMomentumHint = .gesture
        } else {
            if lastMomentumHint == .gesture {
                // Close the finger phase before the coast begins, otherwise apps keep
                // treating the scroll as live input and add their own inertia on top.
                makeEvent(pixel: .zero, phase: 4, momentum: nil)?
                    .post(tap: .cgSessionEventTap)
            }
            let momentum: Int64 = lastMomentumHint == .momentum ? 2 : 1
            makeEvent(pixel: frame.pixel, phase: nil, momentum: momentum)?
                .post(tap: .cgSessionEventTap)
            lastMomentumHint = .momentum
        }
    }

    /// Closes whatever phase stream is open when the animation ends or is cancelled.
    ///
    /// The tap simulation (`MayBegin` + `Cancelled`) is only sent for a momentum tail or an
    /// explicit cancel: that is the case where an app may start its own inertia. A gesture
    /// that simply ends should end quietly.
    private func closeStream(cancelled: Bool) {
        if lastMomentumHint == .momentum {
            sendMomentumEnd()
            suppressAutoMomentum()
        } else if lastMomentumHint == .gesture {
            makeEvent(pixel: .zero, phase: 4, momentum: nil)?
                .post(tap: .cgSessionEventTap)
            if cancelled {
                suppressAutoMomentum()
            }
        }
        lastMomentumHint = nil
    }

    /// Closes an open stream when the output mode changes mid-flight.
    private func closeActiveOutput() {
        switch lastMomentumHint {
        case .gesture:
            makeEvent(pixel: .zero, phase: 4, momentum: nil)?
                .post(tap: .cgSessionEventTap)
        case .momentum:
            makeEvent(pixel: .zero, phase: nil, momentum: 3)?
                .post(tap: .cgSessionEventTap)
        case nil:
            break
        }
        lastMomentumHint = nil
    }

    /// Simulates a two-finger tap, which is how a real trackpad tells apps that the coast is
    /// over. Xcode and iPad apps otherwise keep their own momentum scrolling.
    private func suppressAutoMomentum() {
        makeEvent(pixel: .zero, phase: 128, momentum: nil)?
            .post(tap: .cgSessionEventTap)
        makeEvent(pixel: .zero, phase: 8, momentum: nil)?
            .post(tap: .cgSessionEventTap)
    }

    private func sendMomentumEnd() {
        makeEvent(pixel: .zero, phase: nil, momentum: 3)?
            .post(tap: .cgSessionEventTap)
        lastMomentumHint = nil
    }

    private func makeEvent(
        pixel: ScrollDelta,
        phase: Int64?,
        momentum: Int64?
    ) -> CGEvent? {
        guard let event = CGEvent(
            scrollWheelEvent2Source: eventSource,
            units: .pixel,
            wheelCount: 2,
            wheel1: Int32(clamping: Int(pixel.vertical)),
            wheel2: Int32(clamping: Int(pixel.horizontal)),
            wheel3: 0
        ) else {
            return nil
        }

        // `isContinuous` is what makes AppKit report precise deltas, so the receiving app
        // scrolls by points instead of snapping a whole line at a time. Without it the
        // event would be treated as another notch and undo all the smoothing.
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)

        // The pixel field is the one precise-scrolling apps read. Writing the line field after
        // creation makes CGEvent *recompute* the pixel field as `lines × the system's line
        // height`; a 6 px frame then arrives as 0 or 8 px, which is exactly the stair-step and
        // stutter this layer exists to remove. So the line field is cleared and the pixel field
        // restored, while the fixed-point field carries the fractional line value that older
        // code paths expect. Order matters: line first, then pixel, then fixed-point.
        event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: 0)
        event.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: 0)
        event.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(pixel.vertical))
        event.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64(pixel.horizontal))
        event.setIntegerValueField(
            .scrollWheelEventFixedPtDeltaAxis1,
            value: Int64((pixel.vertical / 10 * 65_536).rounded())
        )
        event.setIntegerValueField(
            .scrollWheelEventFixedPtDeltaAxis2,
            value: Int64((pixel.horizontal / 10 * 65_536).rounded())
        )
        if let phase {
            event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
        }
        if let momentum {
            event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
        }
        event.setIntegerValueField(.eventSourceUserData, value: ScrollEventTap.syntheticTag)
        return event
    }

    // MARK: - Permission watchdog

    /// Polls for Accessibility only while a feature is wanted but not yet granted.
    ///
    /// macOS does not notify an app when the user flips a TCC switch, and granting it after
    /// launch would otherwise require a restart to take effect. The watchdog is fully
    /// cancelled the moment the tap goes live, so the steady state is zero wakeups.
    private func updatePermissionWatchdog() {
        let waiting = configuration.isActive && !isRunning

        if waiting, permissionWatchdog == nil {
            // Logged once, on entry to the waiting state, rather than on every 2 s poll.
            eventLayerLog.notice("event layer waiting: Accessibility permission not granted, retrying every 2s")
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now() + 2, repeating: 2)
            timer.setEventHandler { [weak self] in self?.reconcile() }
            timer.resume()
            permissionWatchdog = timer
        } else if !waiting, let timer = permissionWatchdog {
            timer.cancel()
            permissionWatchdog = nil
        }
    }
}

/// Caches the acceleration curve, which is expensive to build (polynomial coefficients) and
/// only changes when the settings or the display under the pointer change.
private final class AccelerationCurveCache {
    private struct Key: Equatable {
        let level: Int
        let speed: Int
        let precision: Int
        let quick: Bool
        let verticalDisplay: Double
        let horizontalDisplay: Double
    }

    private var key: Key?
    private var vertical: MFAccelerationCurve?
    private var horizontal: MFAccelerationCurve?

    func curve(
        level: ScrollSmoothingLevel,
        speed: ScrollSpeed,
        axis: ScrollAxis,
        displaySize: Double,
        precision: ScrollPrecision,
        quick: Bool
    ) -> MFAccelerationCurve? {
        let verticalSize = axis == .vertical ? displaySize : ScrollDisplay.pixelHeight()
        let horizontalSize = axis == .horizontal ? displaySize : ScrollDisplay.pixelWidth()
        let newKey = Key(
            level: level.rawValue,
            speed: speed.rawValue,
            precision: precision.cacheValue,
            quick: quick,
            verticalDisplay: verticalSize,
            horizontalDisplay: horizontalSize
        )

        if key != newKey {
            key = newKey
            vertical = ScrollPhysics.accelerationCurve(
                level: level,
                speed: speed,
                axis: .vertical,
                displaySize: verticalSize,
                precision: precision,
                quick: quick
            )
            horizontal = ScrollPhysics.accelerationCurve(
                level: level,
                speed: speed,
                axis: .horizontal,
                displaySize: horizontalSize,
                precision: precision,
                quick: quick
            )
        }

        return axis == .vertical ? vertical : horizontal
    }

    func invalidate() {
        key = nil
        vertical = nil
        horizontal = nil
    }
}

private extension ScrollPrecision {
    var cacheValue: Int {
        switch self {
        case .none: return 0
        case .modifier: return 1
        }
    }
}
