import CoreGraphics
import Foundation

/// Which way a scroll tick points. Only one axis is animated at a time, along MMF's model:
/// the dominant axis of the tick wins and the other one is dropped.
enum ScrollDirection {
    case none
    case up
    case down
    case left
    case right
}

enum ScrollAxis {
    case vertical
    case horizontal
}

/// Constants ported from Mac Mouse Fix's ScrollConfig.
enum ScrollTuning {
    /// A gap longer than this starts a new scroll sequence instead of continuing one.
    static let tickIntervalMax = 0.16
    /// Quick mode widens the window, because a range of flick speeds should still count as
    /// one continuous gesture.
    static let quickTickIntervalMax = 0.2
    /// Floor for measured tick intervals, so a burst of reports cannot imply infinite speed.
    static let tickIntervalMin = 0.001
    /// Below this interval the acceleration curve has nothing left to add.
    static let accelerationEnd = 0.015
    /// Longest an animation may run, regardless of how far it has to travel.
    static let maxAnimationDuration = 1.5
    /// Display scaling: sensitivity is tuned for a 1080p-tall screen and only 10% of the
    /// correction is applied, so a big monitor does not become wildly faster.
    static let displayScalingWeight = 0.1
    static let baseDisplayHeight = 1080.0
    static let baseDisplayWidth = 1920.0
    /// First part of a trackpad-simulated glide that is still sent as a gesture.
    ///
    /// Apps such as Xcode ignore a momentum event that arrives before any gesture event,
    /// so the hand-off is delayed by one tick window.
    static let minimumGesturePhaseDuration = 0.16
}

/// Timing thresholds the analyzer needs. They vary by smoothness because a heavier glide
/// tolerates a slower flick before it counts as a new swipe.
struct ScrollAnalysisTuning {
    let tickIntervalMax: Double
    /// Gap between the last tick of one swipe and the first tick of the next.
    let swipeMaxInterval: Double
    /// A swipe sequence below this tick rate is too slow to feed the speed-up curve.
    let swipeMinTickSpeed: Double
    /// Ticks needed before a sequence counts as a swipe at all.
    let swipeThresholdInTicks: Int
}

/// The controlled start of the animation and the drag tail appended to it.
struct ScrollAnimationParameters {
    /// Fixed ramp length, or `nil` to derive it from the tick interval.
    let fixedBaseDuration: Double?
    let baseDurationCurve: MFCurve?
    let dragCoefficient: Double
    let dragExponent: Double
    let stopSpeed: Double
    /// Send the glide as real gesture events instead of continuous scroll events.
    let sendGestureScrolls: Bool
    /// Split the glide into a gesture phase followed by a momentum phase.
    let sendMomentumScrolls: Bool

    /// How long the controlled start of the animation should take for this input speed.
    ///
    /// Faster ticks get a shorter ramp, so repeated notches do not feel like they queue up.
    func baseDuration(forTickInterval interval: Double?) -> Double {
        if let fixedBaseDuration { return fixedBaseDuration }
        guard let curve = baseDurationCurve else { return 0.18 }

        let tick = min(max(interval ?? ScrollTuning.tickIntervalMax, ScrollTuning.tickIntervalMin), ScrollTuning.tickIntervalMax)
        let unit = MFMath.scale(
            tick,
            from: MFInterval(ScrollTuning.tickIntervalMax, ScrollTuning.tickIntervalMin),
            to: .unit
        )
        return curve.evaluate(at: unit) / 1000
    }
}

/// MMF's swipe-count → distance multiplier.
///
/// Starts at 1, then grows exponentially with every further swipe. `swipeThreshold` is how
/// many swipes must happen before anything changes at all.
struct ScrollSpeedupCurve {
    private let a: Double
    private let b = 1.1
    private let c: Double
    private let threshold: Double

    init(swipeThreshold: Int, initialSpeedup: Double, exponentialSpeedup: Double) {
        let t = Double(max(swipeThreshold, 1))
        self.a = (initialSpeedup - 1) / (pow(1.1, exponentialSpeedup) - 1)
        self.c = exponentialSpeedup
        self.threshold = t
    }

    /// `x` is the swipe number, starting at 1 for the first detected swipe.
    func evaluate(at x: Double) -> Double {
        guard x >= threshold else { return 1 }
        return a * pow(b, (x - threshold) * c) + 1 - a
    }
}

enum ScrollPhysics {
    // MARK: - Animation

    /// Animation parameters for a resolved input mode.
    ///
    /// Order of precedence matches MMF: Quick wins over Precise, and both win over the
    /// smoothness level because they exist to temporarily change the feel.
    static func animationParameters(
        for level: ScrollSmoothingLevel,
        precision: ScrollPrecision,
        quick: Bool
    ) -> ScrollAnimationParameters {
        if quick {
            // kMFScrollAnimationCurveNameQuickScroll: linear 300 ms ramp, long light tail,
            // sent as a full trackpad gesture plus momentum.
            return ScrollAnimationParameters(
                fixedBaseDuration: 0.3,
                baseDurationCurve: nil,
                dragCoefficient: 30,
                dragExponent: 0.7,
                stopSpeed: 1,
                sendGestureScrolls: true,
                sendMomentumScrolls: true
            )
        }

        if precision == .modifier {
            // kMFScrollAnimationCurveNamePreciseScroll: a short ramp with a firm stop.
            return ScrollAnimationParameters(
                fixedBaseDuration: 0.14,
                baseDurationCurve: nil,
                dragCoefficient: 15,
                dragExponent: 1.05,
                stopSpeed: 50,
                sendGestureScrolls: false,
                sendMomentumScrolls: false
            )
        }

        switch level {
        case .off, .normal:
            let denominator = exp(4.0) - 1
            // Exponential ease from 180 ms at a slow tick rate down to 110 ms at a fast one.
            let ramp = MFClosureCurve { x in
                let normalized = (exp(x * 4) - 1) / denominator
                return 180 + (110 - 180) * normalized
            }
            return ScrollAnimationParameters(
                fixedBaseDuration: nil,
                baseDurationCurve: ramp,
                dragCoefficient: 23,
                dragExponent: 1,
                stopSpeed: 30,
                sendGestureScrolls: false,
                sendMomentumScrolls: false
            )
        case .high:
            return ScrollAnimationParameters(
                fixedBaseDuration: 0.22,
                baseDurationCurve: nil,
                dragCoefficient: 40,
                dragExponent: 0.7,
                stopSpeed: 30,
                sendGestureScrolls: true,
                sendMomentumScrolls: true
            )
        }
    }

    // MARK: - Acceleration

    /// Maps tick rate (ticks per second) to pixels for the resolved input mode.
    ///
    /// Exactly MMF's table. `system` keeps the wheel's own pixel distance (no curve) unless a
    /// modifier forces a curve, which is why quick and the precise modifier still return one.
    static func accelerationCurve(
        level: ScrollSmoothingLevel,
        speed: ScrollSpeed,
        axis: ScrollAxis,
        displaySize: Double,
        precision: ScrollPrecision,
        quick: Bool
    ) -> MFAccelerationCurve? {
        guard level.isOn else { return nil }
        // MMF only drops the curve for `system` speed when no input modification is active.
        guard speed != .system || quick || precision == .modifier else { return nil }

        let speedValue: Double
        switch speed {
        case .system: speedValue = 0.5 // modifiers still need a table column; medium is MMF's fallback
        case .low: speedValue = 0
        case .normal: speedValue = 0.5
        case .high: speedValue = 1
        }

        let minSens: Double
        let maxSens: Double
        let curvature: Double

        if quick {
            // Quick scroll is sized against the window, not the screen, because one flick
            // should cross most of the visible document.
            let window = displaySize * 0.85
            minSens = window * 0.5
            maxSens = window * 1.5
            curvature = 0
        } else if precision == .modifier {
            minSens = 1
            maxSens = 20
            curvature = 2
        } else {
            switch level {
            case .off, .normal:
                minSens = MFCombinedLinearCurve(yValues: [30, 60, 120]).evaluate(at: speedValue)
                maxSens = MFCombinedLinearCurve(yValues: [90, 120, 180]).evaluate(at: speedValue)
                curvature = MFCombinedLinearCurve(yValues: [0.25, 0, 0]).evaluate(at: speedValue)
            case .high:
                minSens = MFCombinedLinearCurve(yValues: [60, 90, 150]).evaluate(at: speedValue)
                maxSens = MFCombinedLinearCurve(yValues: [120, 180, 240]).evaluate(at: speedValue)
                curvature = 0
            }
        }

        var scaledMax = maxSens
        if !quick, precision != .modifier {
            let reference = axis == .vertical ? ScrollTuning.baseDisplayHeight : ScrollTuning.baseDisplayWidth
            let displayFactor = 1 - ScrollTuning.displayScalingWeight
                + ScrollTuning.displayScalingWeight * (displaySize / reference)
            scaledMax *= displayFactor
        }

        return MFAccelerationCurve.capped(
            xMin: 1 / ScrollTuning.tickIntervalMax,
            xMax: 1 / ScrollTuning.accelerationEnd,
            yMin: minSens,
            yMax: scaledMax,
            curvature: curvature,
            defaultEpsilon: 0.05
        )
    }

    // MARK: - Analysis

    static func analysisTuning(level: ScrollSmoothingLevel, quick: Bool) -> ScrollAnalysisTuning {
        if quick {
            return ScrollAnalysisTuning(
                tickIntervalMax: ScrollTuning.quickTickIntervalMax,
                swipeMaxInterval: 0.725,
                swipeMinTickSpeed: 12,
                swipeThresholdInTicks: 2
            )
        }

        switch level {
        case .off, .normal:
            return ScrollAnalysisTuning(
                tickIntervalMax: ScrollTuning.tickIntervalMax,
                swipeMaxInterval: 0.375,
                swipeMinTickSpeed: 16,
                swipeThresholdInTicks: 2
            )
        case .high:
            return ScrollAnalysisTuning(
                tickIntervalMax: ScrollTuning.tickIntervalMax,
                swipeMaxInterval: 0.600,
                swipeMinTickSpeed: 12,
                swipeThresholdInTicks: 2
            )
        }
    }

    // MARK: - Speed-up

    /// Distance multiplier per consecutive swipe, or `nil` to switch the effect off.
    static func fastScrollCurve(level: ScrollSmoothingLevel, precision: ScrollPrecision, quick: Bool) -> ScrollSpeedupCurve? {
        if quick {
            return ScrollSpeedupCurve(swipeThreshold: 1, initialSpeedup: 2.0, exponentialSpeedup: 10)
        }
        // MMF turns speed-up off entirely for the precise modifier.
        if precision == .modifier { return nil }

        switch level {
        case .off:
            return ScrollSpeedupCurve(swipeThreshold: 6, initialSpeedup: 1.4, exponentialSpeedup: 3.0)
        case .normal:
            return ScrollSpeedupCurve(swipeThreshold: 3, initialSpeedup: 1.33, exponentialSpeedup: 7.5)
        case .high:
            return ScrollSpeedupCurve(swipeThreshold: 2, initialSpeedup: 1.33, exponentialSpeedup: 7.5)
        }
    }
}
