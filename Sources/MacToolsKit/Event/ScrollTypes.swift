import CoreGraphics
import Foundation

/// A signed scroll amount measured in **pixels**, on both wheel axes.
///
/// The event layer works in pixels rather than "lines" on purpose. A notched wheel reports
/// whole lines, and whole lines are exactly what makes macOS scroll in visible steps.
/// Converting to pixels up front is what lets the engine hand the system a continuous
/// stream instead of a staircase.
public struct ScrollDelta: Sendable, Equatable {
    public var vertical: Double
    public var horizontal: Double

    public init(vertical: Double = 0, horizontal: Double = 0) {
        self.vertical = vertical
        self.horizontal = horizontal
    }

    public static let zero = ScrollDelta()

    public static func + (lhs: ScrollDelta, rhs: ScrollDelta) -> ScrollDelta {
        ScrollDelta(vertical: lhs.vertical + rhs.vertical, horizontal: lhs.horizontal + rhs.horizontal)
    }

    public static func * (lhs: ScrollDelta, factor: Double) -> ScrollDelta {
        ScrollDelta(vertical: lhs.vertical * factor, horizontal: lhs.horizontal * factor)
    }

    public static prefix func - (value: ScrollDelta) -> ScrollDelta {
        ScrollDelta(vertical: -value.vertical, horizontal: -value.horizontal)
    }
}

/// One raw wheel event, exactly as the event tap saw it, before any reshaping.
///
/// Both representations are kept because neither flag alone says which one is meaningful. An
/// MX Master 3S over BLE, for instance, reports `isContinuous = 1` while still carrying its
/// distance in `lineVertical` — its fixed-point delta is 1 per notch, not a pixel count. Reading
/// the pixel field just because the event claimed to be continuous made one notch travel a
/// single pixel, which is why the speed setting had nothing to scale.
public struct ScrollTick: Sendable, Equatable {
    /// Signed line delta (`scrollWheelEventDeltaAxis1`), the unit a notched wheel speaks.
    public var lineVertical: Double
    /// Signed line delta on the horizontal wheel / Logi thumb wheel.
    public var lineHorizontal: Double
    /// Signed pixel delta, preferring `pointDelta` and falling back to the fixed-point field.
    ///
    /// Only meaningful when ``usesPixelUnits`` is true, but always captured so the decision can
    /// be made from the data rather than from the `isContinuous` flag.
    public var pixelVertical: Double
    /// Signed pixel delta on the horizontal wheel.
    public var pixelHorizontal: Double
    /// `true` when the device marks the event as continuous.
    public var isContinuous: Bool
    /// `true` for trackpads and the Magic Mouse, whose events carry a scroll or momentum phase.
    ///
    /// This is what tells a *gesture* apart from a high-resolution wheel: both report
    /// `isContinuous`, but only the gesture is something macOS already smooths and phases on our
    /// behalf, and only the gesture must be left alone.
    public var isGesture: Bool
    /// Modifier keys held while the wheel turned, already masked to the four that matter.
    ///
    /// Read off the event rather than polled, so it is always in sync with the tick it describes
    /// and costs nothing while the wheel is idle.
    public var modifiers: CGEventFlags
    /// Nanoseconds since boot, straight from `CGEvent.timestamp`.
    ///
    /// The engine needs this to measure how fast the user is flicking.
    public var timestamp: UInt64

    /// True when the event carries no line delta and therefore has to be read as pixels.
    ///
    /// This is the only case where `pointsPerLine` must not be applied: the driver has already
    /// done the conversion, so scaling again would multiply each event by 30.
    public var usesPixelUnits: Bool {
        isContinuous && lineVertical == 0 && lineHorizontal == 0
    }

    public init(
        lineVertical: Double,
        lineHorizontal: Double,
        pixelVertical: Double,
        pixelHorizontal: Double,
        isContinuous: Bool,
        isGesture: Bool = false,
        modifiers: CGEventFlags = [],
        timestamp: UInt64
    ) {
        self.lineVertical = lineVertical
        self.lineHorizontal = lineHorizontal
        self.pixelVertical = pixelVertical
        self.pixelHorizontal = pixelHorizontal
        self.isContinuous = isContinuous
        self.isGesture = isGesture
        self.modifiers = modifiers
        self.timestamp = timestamp
    }

    /// Mirrors the tick on both axes, which is all inversion really means.
    public func inverted() -> ScrollTick {
        ScrollTick(
            lineVertical: -lineVertical,
            lineHorizontal: -lineHorizontal,
            pixelVertical: -pixelVertical,
            pixelHorizontal: -pixelHorizontal,
            isContinuous: isContinuous,
            isGesture: isGesture,
            modifiers: modifiers,
            timestamp: timestamp
        )
    }
}

/// A modifier key that can be bound to one of the scroll functions.
///
/// `none` is a real option rather than a missing value: a binding that is switched off has to be
/// distinguishable from a stored zero, which is also what index 0 means for a picker.
public enum ScrollModifierKey: Int, Sendable, CaseIterable, Equatable {
    case none = 0
    case control = 1
    case option = 2
    case shift = 3
    case command = 4

    /// The flag to look for on a scroll event, or `nil` when the binding is switched off.
    public var flag: CGEventFlags? {
        switch self {
        case .none: return nil
        case .control: return .maskControl
        case .option: return .maskAlternate
        case .shift: return .maskShift
        case .command: return .maskCommand
        }
    }
}

/// Which modifier key triggers which scroll function.
///
/// One binding per function, because a key does exactly one thing: two functions on the same key
/// would make the outcome depend on an arbitrary precedence order.
public struct ScrollModifierBindings: Sendable, Equatable {
    /// Turn vertical wheel movement into horizontal movement.
    public var horizontal: ScrollModifierKey
    /// Hand the wheel to the app's own zoom shortcut (Command + wheel).
    public var zoom: ScrollModifierKey
    /// Mac Mouse Fix's "Precise" input modification: a slow, heavily damped animation
    /// with a tiny acceleration curve, for stopping on an exact line.
    public var fine: ScrollModifierKey
    /// Mac Mouse Fix's "Quick" input modification: a long, inertial, trackpad-like glide
    /// that covers most of a window in one flick.
    public var quick: ScrollModifierKey

    public init(
        horizontal: ScrollModifierKey = .shift,
        zoom: ScrollModifierKey = .command,
        fine: ScrollModifierKey = .option,
        quick: ScrollModifierKey = .control
    ) {
        self.horizontal = horizontal
        self.zoom = zoom
        self.fine = fine
        self.quick = quick
    }

    /// Defaults that add the familiar conventions back and leave the unusual ones off.
    ///
    /// Shift for horizontal is what every desktop does; Command for zoom is what browsers and PDF
    /// viewers already do, and it is passed through rather than eaten.
    public static let `default` = ScrollModifierBindings()
}

/// How strongly wheel input is reshaped before it reaches the system.
///
/// Three levels rather than a switch, because "smooth" is a feel, not a fact: one person wants
/// the staircase gone and nothing else, another wants the long glide a trackpad has. The raw
/// values are what `@AppStorage` persists, so they must never be renumbered.
public enum ScrollSmoothingLevel: Int, Sendable, CaseIterable, Equatable {
    /// Original events, untouched by the replay path.
    case off = 0
    /// The staircase is gone, the input still feels immediate.
    case normal = 1
    /// A visible glide after the wheel stops, with trackpad-style gesture and momentum phases.
    case high = 2

    public var isOn: Bool { self != .off }
}

/// How far one turn of the wheel travels.
///
/// `system` is the reference point rather than another step on the ladder: it is tuned to what
/// the wheel does with MacTools out of the way, so the option reads as "leave my speed alone"
/// even while the event layer is reshaping the input. The raw values are persisted.
public enum ScrollSpeed: Int, Sendable, CaseIterable, Equatable {
    /// Whatever the wheel itself reports, untouched.
    ///
    /// This is not a calibrated constant: the driver has already applied the "Scrolling speed"
    /// slider from System Settings > Mouse when it fills in the pixel deltas, so replaying them
    /// as-is is what makes this option follow that slider instead of second-guessing it.
    case system = 0
    case low = 1
    case normal = 2
    case high = 3
}

/// How the user wants wheel input reshaped, plus the tuning constants for the curve.
public struct ScrollConfiguration: Sendable, Equatable {
    // MARK: Policy

    /// How much replay smoothing to apply.
    public var smoothingLevel: ScrollSmoothingLevel
    /// Flip the sign of the wheel on both axes.
    public var inversionEnabled: Bool
    /// How far one notch (or one pixel, on a high-resolution wheel) should travel.
    public var speed: ScrollSpeed

    // MARK: Feel

    /// Pixels one line of a notched wheel travels when the speed level is `system`.
    ///
    /// The other speed levels no longer use this: they take their distance from the
    /// acceleration curve, exactly like Mac Mouse Fix. Only `system` replays the wheel's own
    /// distance, and a line-based wheel reports that distance in lines.
    public var pointsPerLine: Double { 30 }

    /// Which modifier key triggers which scroll function.
    public var modifiers: ScrollModifierBindings

    public init(
        smoothingLevel: ScrollSmoothingLevel = .normal,
        inversionEnabled: Bool = false,
        speed: ScrollSpeed = .normal,
        modifiers: ScrollModifierBindings = .default
    ) {
        self.smoothingLevel = smoothingLevel
        self.inversionEnabled = inversionEnabled
        self.speed = speed
        self.modifiers = modifiers
    }

    /// Matches the defaults the settings UI shows on a fresh install.
    public static let `default` = ScrollConfiguration()

    /// True when the event layer has a reason to exist at all.
    ///
    /// When this is `false` the engine removes its tap entirely, so an install that wants
    /// neither feature costs nothing.
    public var isActive: Bool { smoothingLevel.isOn || inversionEnabled }
}

/// Which half of a trackpad-style animation a frame belongs to.
///
/// Mirrors Mac Mouse Fix's `MFMomentumHint`: the first part of the glide is still the finger
/// "holding" the surface (gesture phase), the tail is the surface coasting (momentum phase).
public enum ScrollMomentumHint: Sendable, Equatable {
    case gesture
    case momentum
}

/// The lifecycle of one animation, mapped to event phases when it is posted.
public enum ScrollAnimationPhase: Sendable, Equatable {
    case began
    case changed
    case ended
    case cancelled
}

/// How the precise mode was entered. MMF offers Precise only as a held modifier; the global
/// switch in its config model never shipped in its front end, so it is not supported here.
enum ScrollPrecision: Equatable {
    case none
    /// The precise modifier: acceleration and animation both change.
    case modifier
}
