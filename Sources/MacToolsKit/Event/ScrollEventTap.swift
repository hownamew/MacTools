import CoreGraphics
import Foundation

/// Marker stamped on events the app posts itself.
///
/// Public so the app layer can tag replacement events (for example a synthesised middle click)
/// with the same value the tap uses to recognise its own output.
public enum SyntheticEventTag {
    /// Spells "MacM" in ASCII; any stable constant would do.
    public static let value: Int64 = 0x4D_61_63_4D
}

/// Owns the low-level `CGEventTap` that intercepts scroll-wheel and extra mouse buttons.
///
/// The tap is intentionally narrow: it subscribes to `scrollWheel` plus the "other" mouse
/// button events (button 2 and up, which is where side buttons live) and nothing else.
/// Sitting in the event stream therefore costs one callback per wheel or side-button event,
/// and that callback does no work beyond reading a handful of fields.
///
/// ## Threading
///
/// The tap is scheduled on the **main** run loop rather than a private thread. That is a
/// deliberate trade: the callback is on the same thread as the replay timer, so the
/// accumulator is only ever touched from one thread and needs no locking. The callback is
/// trivially fast, so the risk of tripping the 0.25 s tap timeout is negligible — and
/// `tapDisabledByTimeout` is handled and re-armed anyway.
final class ScrollEventTap {
    /// What the engine wants done with a wheel event it has just been shown.
    enum Action {
        /// Let the original event continue to the focused app, unmodified.
        case passThrough
        /// Let the original event continue, but with both wheel axes negated.
        case invertInPlace
        /// Swallow the original event. The engine will synthesise a replacement.
        case swallow
    }

    /// Stamped on every event the engine posts, so the tap can tell its own output from
    /// the user's input. Without this the smoothed events would re-enter the tap and
    /// feed themselves back into the reservoir forever.
    ///
    /// The value spells "MacM" in ASCII; any constant would do, it just has to be stable.
    public static let syntheticTag: Int64 = SyntheticEventTag.value

    /// Invoked on the main thread for every wheel event.
    var handler: ((ScrollTick) -> Action)?

    /// Invoked before ``handler`` to decide whether this tick is the zoom binding.
    ///
    /// The tap owns the event and the engine owns the binding, so the question is asked per
    /// event instead of the tap holding a copy of the configuration.
    var shouldZoom: ((ScrollTick) -> Bool)?

    /// Invoked on the main thread for extra mouse buttons.
    ///
    /// - Parameters:
    ///   - button: `mouseEventButtonNumber`; 2 is the middle button, 3 and 4 the side buttons.
    ///   - isDown: `true` for the press, `false` for the release.
    /// - Returns: `true` to swallow the event (the handler performed a replacement action).
    var mouseButtonHandler: ((Int, Bool) -> Bool)?

    /// Invoked on the main thread for thumb-wheel rotation.
    ///
    /// The thumb wheel reaches macOS as a horizontal-only scroll event. The handler receives
    /// `+1` for a forward/up roll and `-1` for a backward/down roll, and returns `true` to
    /// swallow the event when the rotation was mapped to an action.
    var thumbwheelHandler: ((Int) -> Bool)?

    private var machPort: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    /// Whether the tap is currently live in the event stream.
    var isInstalled: Bool { machPort != nil }

    // MARK: - Lifecycle

    /// Inserts the tap at the head of the session event stream.
    ///
    /// - Returns: `false` when the process lacks Accessibility permission, which is the
    ///   only realistic reason for failure.
    @discardableResult
    func install() -> Bool {
        guard machPort == nil else { return true }

        // Wheel plus the extra mouse buttons; the tap still never sees key or left/right clicks.
        let mask: CGEventMask =
            (CGEventMask(1) << CGEventType.scrollWheel.rawValue)
            | (CGEventMask(1) << CGEventType.otherMouseDown.rawValue)
            | (CGEventMask(1) << CGEventType.otherMouseUp.rawValue)

        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: ScrollEventTap.callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)

        machPort = port
        runLoopSource = source
        return true
    }

    /// Removes the tap and returns the process to a completely untouched event stream.
    func uninstall() {
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }
        if let machPort {
            CGEvent.tapEnable(tap: machPort, enable: false)
            CFMachPortInvalidate(machPort)
        }
        runLoopSource = nil
        machPort = nil
    }

    // MARK: - Callback

    private static let callback: CGEventTapCallBack = { _, type, event, userInfo in
        guard let userInfo else { return Unmanaged.passUnretained(event) }
        let tap = Unmanaged<ScrollEventTap>.fromOpaque(userInfo).takeUnretainedValue()
        return tap.dispatch(type: type, event: event)
    }

    private func dispatch(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        switch type {
        case .scrollWheel:
            // Never reshape our own output.
            guard event.getIntegerValueField(.eventSourceUserData) != ScrollEventTap.syntheticTag,
                  let handler
            else {
                return Unmanaged.passUnretained(event)
            }

            let tick = ScrollEventTap.tick(from: event)

            // A thumb-wheel roll is a horizontal-only scroll. It is claimed here, before the
            // smoothing path, so a mapped action replaces the sideways scroll instead of
            // running alongside it.
            if tick.lineVertical == 0, tick.lineHorizontal != 0, !tick.isGesture,
               let thumbwheelHandler,
               thumbwheelHandler(tick.lineHorizontal > 0 ? 1 : -1) {
                return nil
            }

            // Zoom is the one function that must not go through the engine: what it needs is the
            // app's own Command + scroll handling, so the event is retagged and passed straight
            // through. macOS has no public API for synthesising a pinch, and stealing the gesture
            // to fake one would only work in the apps that already implement this shortcut.
            if let shouldZoom, shouldZoom(tick) {
                event.flags = [.maskCommand]
                return Unmanaged.passUnretained(event)
            }

            switch handler(tick) {
            case .passThrough:
                return Unmanaged.passUnretained(event)
            case .invertInPlace:
                ScrollEventTap.negateWheelAxes(of: event)
                return Unmanaged.passUnretained(event)
            case .swallow:
                return nil
            }

        case .otherMouseDown, .otherMouseUp:
            guard event.getIntegerValueField(.eventSourceUserData) != ScrollEventTap.syntheticTag,
                  let mouseButtonHandler
            else {
                return Unmanaged.passUnretained(event)
            }

            let button = Int(event.getIntegerValueField(.mouseEventButtonNumber))
            let swallowed = mouseButtonHandler(button, type == .otherMouseDown)
            return swallowed ? nil : Unmanaged.passUnretained(event)

        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            // The system disarms the tap if it ever looks unresponsive. Re-arm immediately;
            // dropping the tap here would silently disable scrolling fixes until relaunch.
            if let machPort {
                CGEvent.tapEnable(tap: machPort, enable: true)
            }
            return Unmanaged.passUnretained(event)

        default:
            return Unmanaged.passUnretained(event)
        }
    }

    // MARK: - Field access

    private static func tick(from event: CGEvent) -> ScrollTick {
        let isContinuous = event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0

        // Both units are captured unconditionally. The `isContinuous` flag turned out not to be
        // a reliable statement about units: an MX Master 3S over BLE sets it while its distance
        // still lives in the line delta (its fixed-point delta is 1 per notch). Deciding from the
        // data — line delta first, pixels only when there are none — is what keeps one notch
        // worth a screenful instead of a single pixel.
        let lineVertical = Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis1))
        let lineHorizontal = Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis2))

        // `pointDelta` is the integer pixel field; the fixed-point one carries the fraction. Use
        // whichever actually says something, so a fractional-only stream is not lost.
        let pointVertical = event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)
        let pointHorizontal = event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2)
        let fixedVertical = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)
        let fixedHorizontal = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2)

        let pixelVertical = pointVertical != 0 ? Double(pointVertical) : fixedVertical
        let pixelHorizontal = pointHorizontal != 0 ? Double(pointHorizontal) : fixedHorizontal

        logTickIfNeeded(
            event,
            lineVertical: lineVertical,
            pixelVertical: pixelVertical
        )

        return ScrollTick(
            lineVertical: lineVertical,
            lineHorizontal: lineHorizontal,
            pixelVertical: pixelVertical,
            pixelHorizontal: pixelHorizontal,
            isContinuous: isContinuous,
            isGesture: isGesture(event),
            modifiers: event.flags.intersection([.maskShift, .maskControl, .maskAlternate, .maskCommand]),
            timestamp: event.timestamp
        )
    }

    /// TEMP DIAGNOSTIC: logs the raw fields of the first few ticks of a launch so the wheel's
    /// real shape (units, phase, continuous flag) can be read back from the unified log instead
    /// of guessed at.
    private static var diagnosticCount = 0

    private static func logTickIfNeeded(_ event: CGEvent, lineVertical: Double, pixelVertical: Double) {
        guard diagnosticCount < 10 else { return }
        diagnosticCount += 1
        eventLayerLog.notice(
            "tick continuous=\(event.getIntegerValueField(.scrollWheelEventIsContinuous), privacy: .public) phase=\(event.getIntegerValueField(.scrollWheelEventScrollPhase), privacy: .public) momentum=\(event.getIntegerValueField(.scrollWheelEventMomentumPhase), privacy: .public) line=\(lineVertical, privacy: .public) pixel=\(pixelVertical, privacy: .public) fixedPt=\(event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1), privacy: .public)"
        )
    }

    /// Whether the event belongs to a phased gesture (a trackpad, or the Magic Mouse).
    ///
    /// Both those devices and a high-resolution mouse wheel report `isContinuous`, so that flag
    /// alone cannot decide anything. A phase — including a momentum phase after the fingers
    /// lift — is what the gesture devices add and a plain wheel never has.
    private static func isGesture(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.scrollWheelEventScrollPhase) != 0
            || event.getIntegerValueField(.scrollWheelEventMomentumPhase) != 0
    }

    /// Negates both wheel axes on the event itself.
    ///
    /// This is the highest-fidelity way to invert scrolling: the event keeps its original
    /// units, phase and momentum exactly as the mouse produced them, and only its sign
    /// changes. Re-synthesising an equivalent event instead would mean guessing at all of
    /// those, which is why pure inversion deliberately avoids the smoothing path.
    ///
    /// All three representations are mirrored because different apps read different ones:
    /// AppKit's `deltaY` comes from the axis deltas, `scrollingDeltaY` from the point
    /// deltas, and some apps go straight to the fixed-point values.
    private static func negateWheelAxes(of event: CGEvent) {
        event.setIntegerValueField(
            .scrollWheelEventDeltaAxis1,
            value: -event.getIntegerValueField(.scrollWheelEventDeltaAxis1)
        )
        event.setIntegerValueField(
            .scrollWheelEventDeltaAxis2,
            value: -event.getIntegerValueField(.scrollWheelEventDeltaAxis2)
        )
        event.setIntegerValueField(
            .scrollWheelEventPointDeltaAxis1,
            value: -event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)
        )
        event.setIntegerValueField(
            .scrollWheelEventPointDeltaAxis2,
            value: -event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2)
        )
        event.setDoubleValueField(
            .scrollWheelEventFixedPtDeltaAxis1,
            value: -event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)
        )
        event.setDoubleValueField(
            .scrollWheelEventFixedPtDeltaAxis2,
            value: -event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2)
        )
    }
}
