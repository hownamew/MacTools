import CoreVideo
import Foundation

/// One frame of synthetic scrolling, already rounded to whole pixels.
///
/// Only the pixel amount is carried. The line and fixed-point fields of the event are derived
/// from it at posting time: writing them independently would overwrite the pixel field, which
/// is the one AppKit's `scrollingDeltaY` reads.
struct ScrollFrame {
    let pixel: ScrollDelta
    /// Where this frame sits in the animation's lifecycle.
    let phase: ScrollAnimationPhase
    /// Whether the frame belongs to the finger-driven part or the coasting tail.
    let momentumHint: ScrollMomentumHint
}

/// Plays an accumulated scroll distance out over time, MMF's `TouchAnimatorBase` reduced to
/// one axis.
///
/// A new tick does not queue up behind the previous one: the animation restarts with the
/// distance that is left plus the new distance, and the hybrid curve is rebuilt for that
/// total. That is what makes a burst of notches feel like one continuous glide instead of a
/// series of separate flicks.
final class ScrollAnimator {
    /// Called on the main queue for every frame that produces movement, plus one final frame
    /// per animation so the output layer can send the closing phase event.
    var emit: ((ScrollFrame) -> Void)?

    /// Pixels left to emit from the current animation.
    var valueLeft: Double { max(0, total - lastValue) }

    var isRunning: Bool { pacing.isRunning }

    /// Speed of the last emitted frame, in pixels per second. Used to decide whether a
    /// direction change should visibly cancel a glide, and to keep the new ramp's starting
    /// speed matched when another tick lands mid-animation.
    private(set) var lastSpeed: Double = 0

    private var curve: MFHybridCurve?
    private var parameters: ScrollAnimationParameters?
    private var total: Double = 0
    private var lastValue: Double = 0
    private var duration: Double = 0
    private var startTime: Double = 0
    private var lastFrameTime: Double = 0
    private var direction: ScrollDirection = .none
    private var isFirstFrame = true

    private var pixelator = MFBiasedSubpixelator()

    private let pacing = ScrollDisplayPacing()

    init() {
        pacing.tick = { [weak self] in self?.step() }
    }

    // MARK: - Control

    /// Starts, or restarts, the animation toward `direction`.
    ///
    /// A tick that lands while a glide is still running does not start over from zero speed.
    /// The remaining distance and the new distance are played out by a ramp whose length is
    /// chosen so its starting speed matches the speed the picture already has. Restarting from
    /// a standing start once per notch is what makes a replayed wheel look steppier than a
    /// trackpad: the motion pulses fast-slow-fast at every tick.
    func start(
        distance: Double,
        direction: ScrollDirection,
        baseDuration: Double,
        parameters: ScrollAnimationParameters
    ) {
        guard distance > 0, direction != .none else { return }

        let continuing = isRunning
        let remaining = continuing ? valueLeft : 0
        if !continuing {
            pixelator.reset()
            isFirstFrame = true
        }

        let target = remaining + distance
        guard target > 0 else { return }

        // `target / ramp` is the curve's initial speed, so solving for the ramp keeps velocity
        // continuous across the restart. The floor keeps a near-stopped glide from stretching
        // one notch over a whole second.
        var ramp = baseDuration
        if continuing {
            let speed = max(lastSpeed, 120)
            ramp = min(max(target / speed, 0.05), 0.6)
        }

        let hybrid = MFHybridCurve(
            baseDuration: ramp,
            distance: target,
            dragCoefficient: parameters.dragCoefficient,
            dragExponent: parameters.dragExponent,
            stopSpeed: parameters.stopSpeed
        )

        curve = hybrid
        self.parameters = parameters
        total = target
        duration = min(max(hybrid.duration, 1.0 / 240.0), ScrollTuning.maxAnimationDuration)
        lastValue = 0
        self.direction = direction
        startTime = Self.now()
        lastFrameTime = startTime
        pacing.start()
    }

    /// Stops immediately and drops whatever distance was left.
    ///
    /// - Parameter notifyCancelled: Pass `true` when the user changed direction mid-glide, so
    ///   the destination app receives an explicit cancelled phase instead of a gesture that
    ///   never ends.
    func cancel(notifyCancelled: Bool = false) {
        if notifyCancelled, isRunning {
            let frame = ScrollFrame(
                pixel: .zero,
                phase: .cancelled,
                momentumHint: .gesture
            )
            emit?(frame)
        }
        stop()
    }

    private func stop() {
        pacing.stop()
        curve = nil
        parameters = nil
        total = 0
        lastValue = 0
        duration = 0
        direction = .none
        lastSpeed = 0
        isFirstFrame = true
        pixelator.reset()
    }

    // MARK: - Frames

    private func step() {
        guard let curve, let parameters else {
            pacing.stop()
            return
        }

        let now = Self.now()
        let elapsed = now - startTime
        var unit = duration > 0 ? elapsed / duration : 1
        unit = min(max(unit, 0), 1)

        let finished = unit >= 1
        let value = finished ? total : curve.evaluate(at: unit) * total
        let delta = max(value - lastValue, 0)
        lastValue = finished ? total : value

        let frameDuration = max(now - lastFrameTime, 0.001)
        lastFrameTime = now
        lastSpeed = delta / frameDuration

        let phase: ScrollAnimationPhase
        if finished {
            phase = .ended
        } else if isFirstFrame {
            phase = .began
        } else {
            phase = .changed
        }

        // Nothing to say at this size: a frame that rounds to zero would only add a no-op to
        // the stream, and apps that derive velocity from consecutive deltas read those zeros
        // as a stutter. The closing frame is always sent so the phase can be closed.
        let pixels = pixelator.intDelta(delta)
        if pixels != 0 || finished {
            emitFrame(pixels: pixels, phase: phase, parameters: parameters, curve: curve, unit: unit)
        }
        isFirstFrame = false

        if finished {
            stop()
        }
    }

    private func emitFrame(
        pixels: Double,
        phase: ScrollAnimationPhase,
        parameters: ScrollAnimationParameters,
        curve: MFHybridCurve,
        unit: Double
    ) {
        guard direction != .none else { return }

        var momentumHint: ScrollMomentumHint = .gesture
        if parameters.sendMomentumScrolls {
            let sinceStart = Self.now() - startTime
            if sinceStart < ScrollTuning.minimumGesturePhaseDuration {
                // Apps like Xcode ignore momentum that arrives before any gesture event.
                momentumHint = .gesture
            } else {
                momentumHint = curve.isInDragTail(at: unit) ? .momentum : .gesture
            }
        }

        emit?(ScrollFrame(
            pixel: vector(pixels),
            phase: phase,
            momentumHint: momentumHint
        ))
    }

    private func vector(_ amount: Double) -> ScrollDelta {
        switch direction {
        case .none: return .zero
        case .up: return ScrollDelta(vertical: amount)
        case .down: return ScrollDelta(vertical: -amount)
        case .right: return ScrollDelta(horizontal: amount)
        case .left: return ScrollDelta(horizontal: -amount)
        }
    }

    private static func now() -> Double {
        ProcessInfo.processInfo.systemUptime
    }
}

/// Drives the animator from the display the pointer is on.
///
/// A fixed 120 Hz timer is visibly wrong on a 60 Hz panel (frames land between refreshes and
/// get coalesced) and wasteful on a 144 Hz one. A `CVDisplayLink` follows the actual refresh
/// rate and, more importantly, can be pointed at a specific display, so a laptop screen and a
/// high-refresh external monitor each get their own cadence.
///
/// The callback runs on a high-priority background thread; the animator must stay on the main
/// thread, so each tick is hopped over with `DispatchQueue.main.async`. If the link cannot be
/// created the class falls back to the old 120 Hz timer, which keeps the feature working on
/// virtual displays.
private final class ScrollDisplayPacing {
    var tick: (() -> Void)?

    var isRunning: Bool { link != nil || fallbackTimer != nil }

    private var link: CVDisplayLink?
    private var fallbackTimer: DispatchSourceTimer?
    private var targetDisplay: CGDirectDisplayID = 0

    deinit {
        // The output callback holds this object unretained; the link must never outlive it.
        stop()
    }

    func start() {
        let display = ScrollDisplay.underMouse()
        if link != nil, display == targetDisplay {
            if let link, !CVDisplayLinkIsRunning(link) {
                CVDisplayLinkStart(link)
            }
            return
        }

        stop()
        targetDisplay = display
        createLink(for: display)
    }

    func stop() {
        if let link {
            CVDisplayLinkStop(link)
        }
        link = nil
        fallbackTimer?.cancel()
        fallbackTimer = nil
    }

    private func createLink(for display: CGDirectDisplayID) {
        var newLink: CVDisplayLink?
        guard CVDisplayLinkCreateWithCGDisplay(display, &newLink) == kCVReturnSuccess,
              let newLink
        else {
            startFallbackTimer()
            return
        }

        let context = Unmanaged.passUnretained(self).toOpaque()
        CVDisplayLinkSetOutputCallback(newLink, { _, _, _, _, _, context in
            guard let context else { return kCVReturnSuccess }
            let pacing = Unmanaged<ScrollDisplayPacing>.fromOpaque(context).takeUnretainedValue()
            DispatchQueue.main.async { pacing.tick?() }
            return kCVReturnSuccess
        }, context)

        link = newLink
        CVDisplayLinkStart(newLink)
    }

    private func startFallbackTimer() {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .microseconds(8_333), leeway: .microseconds(750))
        timer.setEventHandler { [weak self] in self?.tick?() }
        timer.resume()
        fallbackTimer = timer
    }
}
