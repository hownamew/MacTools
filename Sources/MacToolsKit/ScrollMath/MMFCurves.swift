import CoreGraphics
import Foundation

// Derived from Mac Mouse Fix (https://github.com/noah-nuebling/mac-mouse-fix).
// Original files: Shared/Math/{Math.swift}, Shared/Math/Curves/{Curve,Line,Bezier,
// AccelerationBezier,BezierCappedAccelerationCurve,DragCurve,HybridCurves}.swift
// Licensed under the MMF License. Ported to Swift for MacTools's event layer.
//
// The curve maths is what gives wheel scrolling Mac Mouse Fix's feel: the input tick rate
// is turned into a pixel distance by an acceleration curve, and that distance is played out
// by a hybrid animation curve (a short linear ramp followed by a physically-solved drag
// tail). Only the parts MacTools needs are ported; the bezier-based hybrid init is omitted
// because every curve this app uses reduces to a straight line.

// MARK: - Interval

/// A directed interval. `lower`/`upper` are always ordered, `start`/`end` keep direction.
struct MFInterval {
    let start: Double
    let end: Double

    init(start: Double, end: Double) {
        self.start = start
        self.end = end
    }

    init(_ a: Double, _ b: Double) {
        self.init(start: a, end: b)
    }

    static let unit = MFInterval(0, 1)

    var lower: Double { start < end ? start : end }
    var upper: Double { start < end ? end : start }
    var length: Double { upper - lower }
    var isDescending: Bool { end < start }

    func contains(_ value: Double) -> Bool { lower <= value && value <= upper }
}

enum MFMath {
    /// Maps `value` from one interval onto another, flipping orientation when the intervals
    /// point in opposite directions.
    static func scale(_ value: Double, from origin: MFInterval, to target: MFInterval) -> Double {
        guard origin.length > 0 else { return target.start }
        var unit = (value - origin.lower) / origin.length
        if origin.isDescending != target.isDescending {
            unit = unit - 2 * (unit - 0.5)
        }
        return target.lower + unit * target.length
    }

    /// Bisection search for `f(t) == target` inside `range`.
    static func bisect(
        in range: MFInterval,
        target: Double,
        epsilon: Double,
        sampling f: (Double) -> Double
    ) -> Double? {
        var lower = range.lower
        var upper = range.upper
        var t = (lower + upper) / 2
        var iterations = 0
        while upper - lower > 1e-9 {
            let sample = f(t)
            if abs(sample - target) < epsilon { return t }
            if sample < target { lower = t } else { upper = t }
            t = (lower + upper) / 2
            iterations += 1
            if iterations > 100 { return t }
        }
        return t
    }

    static func factorial(_ n: Int) -> Int {
        n <= 1 ? 1 : (2...n).reduce(1, *)
    }
}

/// A running mean over the last `capacity` values. Used to smooth tick intervals so a single
/// irregular HID report cannot make the speed curve jump.
struct MFRollingAverage {
    private let capacity: Int
    private var values: [Double] = []

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    mutating func reset() {
        values.removeAll(keepingCapacity: true)
    }

    mutating func add(_ value: Double) -> Double {
        values.append(value)
        if values.count > capacity {
            values.removeFirst(values.count - capacity)
        }
        return values.reduce(0, +) / Double(values.count)
    }
}

// MARK: - Curves

protocol MFCurve {
    func evaluate(at x: Double) -> Double
}

struct MFClosureCurve: MFCurve {
    let body: (Double) -> Double

    func evaluate(at x: Double) -> Double { body(x) }
}

/// `y = a * x + b`.
struct MFLine: MFCurve {
    let a: Double
    let b: Double

    var slope: Double { a }

    func evaluate(at x: Double) -> Double { a * x + b }

    /// Inverse of ``evaluate(at:)``. Used by the animation curve to place the transition
    /// between the linear ramp and the drag tail at an exact distance.
    func evaluate(atY y: Double) -> Double {
        a == 0 ? 0 : (y - b) / a
    }
}

/// Piecewise linear curve through `yValues`, spread evenly over `x` in 0...1.
struct MFCombinedLinearCurve: MFCurve {
    let yValues: [Double]

    init(yValues: [Double]) {
        self.yValues = yValues
    }

    func evaluate(at x: Double) -> Double {
        guard yValues.count > 1 else { return yValues.first ?? 0 }
        let position = min(max(x, 0), 1) * Double(yValues.count - 1)
        let lower = Int(position.rounded(.down))
        let upper = min(lower + 1, yValues.count - 1)
        let ratio = position - Double(lower)
        return yValues[lower] + (yValues[upper] - yValues[lower]) * ratio
    }
}

/// A polynomial bezier curve, solvable for `y` given `x`.
///
/// Used only as an acceleration curve here; animation curves are all straight lines.
struct MFBezier: MFCurve {
    let controlPoints: [CGPoint]
    let defaultEpsilon: Double
    let xValueRange: MFInterval

    private let coefficientsX: [Double]
    private let coefficientsY: [Double]
    private let straightLine: MFLine?

    var n: Int { controlPoints.count - 1 }

    init(controlPoints input: [CGPoint], defaultEpsilon: Double = 0.08) {
        // Consecutive duplicate points carry no information and break the derivative maths.
        var points: [CGPoint] = []
        for point in input {
            if let last = points.last, last == point { continue }
            points.append(point)
        }
        precondition(points.count >= 2, "A curve needs at least two distinct control points")

        self.controlPoints = points
        self.defaultEpsilon = defaultEpsilon
        self.xValueRange = MFInterval(start: points[0].x, end: points[points.count - 1].x)
        self.straightLine = MFBezier.makeLine(points)

        let degree = points.count - 1

        // Power-basis coefficients of the bezier polynomial, so sampling is a Horner loop.
        var cx = [Double](repeating: 0, count: points.count)
        var cy = [Double](repeating: 0, count: points.count)
        for j in 0...degree {
            var product = 1.0
            if j >= 1 {
                for m in 0...(j - 1) {
                    product *= Double(degree - m)
                }
            }
            var sumX = 0.0
            var sumY = 0.0
            for i in 0...j {
                let coefficient = pow(-1.0, Double(i + j)) / Double(MFMath.factorial(i) * MFMath.factorial(j - i))
                sumX += coefficient * points[i].x
                sumY += coefficient * points[i].y
            }
            cx[j] = product * sumX
            cy[j] = product * sumY
        }
        self.coefficientsX = cx
        self.coefficientsY = cy
    }

    private static func makeLine(_ points: [CGPoint]) -> MFLine? {
        guard points.count == 2 else { return nil }
        let dx = points[1].x - points[0].x
        guard dx != 0 else { return MFLine(a: 0, b: points[0].y) }
        let slope = (points[1].y - points[0].y) / dx
        return MFLine(a: slope, b: points[0].y - slope * points[0].x)
    }

    // MARK: Sampling

    func sample(xAtT t: Double) -> Double { sample(coefficientsX, at: t) }
    func sample(yAtT t: Double) -> Double { sample(coefficientsY, at: t) }

    private func sample(_ coefficients: [Double], at t: Double) -> Double {
        var sum = 0.0
        for j in stride(from: n, through: 1, by: -1) {
            sum += coefficients[j]
            sum *= t
        }
        sum += coefficients[0]
        return sum
    }

    private func derivative(of coefficients: [Double], at t: Double) -> Double {
        guard n >= 2 else { return coefficients[1] }
        var sum = 0.0
        for j in stride(from: n, through: 2, by: -1) {
            sum += coefficients[j] * Double(j)
            sum *= t
        }
        sum += coefficients[1]
        return sum
    }

    // MARK: Evaluation

    func evaluate(at x: Double) -> Double {
        evaluate(at: x, epsilon: defaultEpsilon)
    }

    func evaluate(at x: Double, epsilon: Double) -> Double {
        if let straightLine { return straightLine.evaluate(at: x) }
        return sample(yAtT: t(forX: x, epsilon: epsilon))
    }

    /// Newton's method, falling back to bisection when the curve is too flat for it.
    func t(forX x: Double, epsilon: Double) -> Double {
        var t = MFMath.scale(x, from: xValueRange, to: .unit)
        t = min(max(t, 0), 1)

        var converged = false
        for _ in 0..<8 {
            let shifted = sample(xAtT: t) - x
            if abs(shifted) < epsilon {
                converged = true
                break
            }
            let dx = derivative(of: coefficientsX, at: t)
            if abs(dx) < 1e-6 { break }
            t -= shifted / dx
            t = min(max(t, 0), 1)
        }
        if converged { return t }

        return MFMath.bisect(in: .unit, target: x, epsilon: epsilon) { t in
            self.sample(xAtT: t)
        } ?? t
    }

    var exitSlope: Double {
        slope(from: controlPoints.count - 1, direction: -1)
    }

    private func slope(from index: Int, direction: Int) -> Double {
        if let straightLine { return straightLine.slope }
        var other = index + direction
        while other >= 0, other < controlPoints.count, controlPoints[other] == controlPoints[index] {
            other += direction
        }
        guard other >= 0, other < controlPoints.count else { return 0 }
        let a = controlPoints[index]
        let b = controlPoints[other]
        let dx = b.x - a.x
        return dx == 0 ? 0 : (b.y - a.y) / dx
    }
}

/// A bezier that is linearly extrapolated outside its x range.
///
/// Below the first point it stays flat, above the last point it continues with the exit
/// slope. That is what keeps the acceleration curve usable for tick rates beyond the ones
/// the control points were tuned for.
struct MFAccelerationCurve: MFCurve {
    let bezier: MFBezier
    let preLine: MFLine
    let postLine: MFLine

    init(controlPoints: [CGPoint], defaultEpsilon: Double) {
        let bezier = MFBezier(controlPoints: controlPoints, defaultEpsilon: defaultEpsilon)
        self.bezier = bezier
        self.preLine = MFLine(a: 0, b: controlPoints[0].y)
        let slope = bezier.exitSlope
        let last = controlPoints[controlPoints.count - 1]
        self.postLine = MFLine(a: slope, b: last.y - slope * last.x)
    }

    func evaluate(at x: Double) -> Double {
        if bezier.xValueRange.contains(x) {
            return bezier.evaluate(at: x)
        }
        return x < bezier.xValueRange.lower ? preLine.evaluate(at: x) : postLine.evaluate(at: x)
    }

    /// Builds MMF's `BezierCappedAccelerationCurve`: `curvature + 1` control points along the
    /// x axis, flat at `yMax` after the first one at `yMin`.
    static func capped(
        xMin: Double,
        xMax: Double,
        yMin: Double,
        yMax: Double,
        curvature: Double,
        defaultEpsilon: Double
    ) -> MFAccelerationCurve {
        let degree = curvature + 1
        var points: [CGPoint] = []
        var i = 0
        while true {
            let isLast = Double(i) >= degree
            var x = MFMath.scale(Double(i) / degree, from: .unit, to: MFInterval(xMin, xMax))
            if x > xMax { x = xMax }
            if x < xMin { x = xMin }
            let y = i == 0 ? yMin : yMax
            points.append(CGPoint(x: x, y: y))
            if isLast { break }
            i += 1
        }
        return MFAccelerationCurve(controlPoints: points, defaultEpsilon: defaultEpsilon)
    }
}

// MARK: - Drag

/// Solves the drag differential equation `v'(t) = -a * v(t)^b` so the deceleration tail can be
/// evaluated analytically instead of integrated frame by frame.
struct MFDragCurve {
    let a: Double
    let b: Double
    let c: Double
    let k: Double
    let timeInterval: MFInterval
    let distanceInterval: MFInterval

    var duration: Double { timeInterval.length }

    /// Curve that starts at `initialSpeed` and is considered stopped at `stopSpeed`.
    init(coefficient: Double, exponent: Double, initialSpeed: Double, stopSpeed: Double) {
        let a = coefficient
        let b = exponent
        let c = Self.solveC(a: a, b: b, v: initialSpeed, t: 0)
        let timeToStop = Self.solveT(v: stopSpeed, c: c, a: a, b: b)
        let k = Self.solveK(a: a, b: b, d: 0, t: 0, c: c)
        let distanceToStop = Self.solveD(a: a, b: b, t: timeToStop, c: c, k: k)

        self.a = a
        self.b = b
        self.c = c
        self.k = k
        self.timeInterval = MFInterval(0, timeToStop)
        self.distanceInterval = MFInterval(0, distanceToStop)
    }

    /// Curve that covers exactly `distance` while decelerating to `stopSpeed`.
    init(coefficient: Double, exponent: Double, distance: Double, stopSpeed: Double) {
        let a = coefficient
        let b = exponent
        let tAtStop = Self.solveT(v: stopSpeed, c: 0, a: a, b: b)
        let k = Self.solveK(a: a, b: b, d: distance, t: tAtStop, c: 0)
        let c = Self.solveC(a: a, b: b, d: 0, t: 0, k: k)
        let timeToStop = tAtStop + c
        let distanceToStop = Self.solveD(a: a, b: b, t: timeToStop, c: c, k: k)

        self.a = a
        self.b = b
        self.c = c
        self.k = k
        self.timeInterval = MFInterval(0, timeToStop)
        self.distanceInterval = MFInterval(0, distanceToStop)
    }

    var isValid: Bool {
        timeInterval.length.isFinite && timeInterval.length > 0
            && distanceInterval.length.isFinite && distanceInterval.length > 0
    }

    func evaluate(at tUnit: Double) -> Double {
        let t = MFMath.scale(tUnit, from: .unit, to: timeInterval)
        let d = Self.solveD(a: a, b: b, t: t, c: c, k: k)
        return MFMath.scale(d, from: distanceInterval, to: .unit)
    }

    // MARK: Equations

    private static func solveT(v: Double, c: Double, a: Double, b: Double) -> Double {
        if b == 1 {
            return (a * c - log(v)) / a
        }
        return pow(v, 1 - b) / ((b - 1) * a) + c
    }

    private static func solveC(a: Double, b: Double, v: Double, t: Double) -> Double {
        if b == 1 {
            return (a * t + log(v)) / a
        }
        return t - (pow(v, 1 - b) / ((b - 1) * a))
    }

    private static func solveD(a: Double, b: Double, t: Double, c: Double, k: Double) -> Double {
        if b == 1 {
            return -exp(a * (c - t)) / a + k
        }
        if b == 2 {
            return log(t - c) / a + k
        }
        return pow(a * (b - 1) * (t - c), 1 / (1 - b) + 1) / (a * (b - 2)) + k
    }

    private static func solveT(d: Double, c: Double, a: Double, b: Double, k: Double) -> Double {
        if b == 1 {
            return c - log(a * k) / a
        }
        if b == 2 {
            return exp(-a * k) + c
        }
        return (pow(a * (2 - b) * k, -1 / (b - 2))
            * (-a * c * pow(a * (2 - b) * k, 1 / (b - 2))
                + a * b * c * pow(a * (2 - b) * k, 1 / (b - 2))
                + pow(a * (2 - b) * k, b / (b - 2))))
            / (a * (b - 1))
    }

    private static func solveC(a: Double, b: Double, d: Double, t: Double, k: Double) -> Double {
        let stopT = solveT(d: d, c: 0, a: a, b: b, k: k)
        return -(stopT - t)
    }

    private static func solveK(a: Double, b: Double, d: Double, t: Double, c: Double) -> Double {
        let value = solveD(a: a, b: b, t: t, c: c, k: 0)
        return -(value - d)
    }
}

// MARK: - Animation curve

/// A linear ramp followed by a drag tail. Passes through (0,0) and (1,1) and returns the
/// fraction of the total distance that should have been emitted by normalized time `x`.
final class MFHybridCurve: MFCurve {
    let baseDuration: Double
    let baseDistance: Double
    let dragCurve: MFDragCurve?
    let duration: Double
    let distance: Double

    /// - Parameters:
    ///   - baseDuration: How long the controlled start of the animation should take. The drag
    ///     tail is appended after it, so the total is longer.
    ///   - distance: Total distance the curve must cover.
    init(
        baseDuration minDuration: Double,
        distance targetDistance: Double,
        dragCoefficient: Double,
        dragExponent: Double,
        stopSpeed: Double
    ) {
        let minDuration = max(minDuration, 0.001)
        let targetDistance = max(targetDistance, 0.001)

        // All base curves used here are straight lines from (0,0) to (1,1), so their exit
        // slope is 1 and MMF's line-only fast path applies.
        var transitionDistance = targetDistance
        var transitionTime = minDuration
        var drag: MFDragCurve?

        let exitSpeed = targetDistance / minDuration
        if exitSpeed > stopSpeed {
            var curve = MFDragCurve(
                coefficient: dragCoefficient,
                exponent: dragExponent,
                initialSpeed: exitSpeed,
                stopSpeed: stopSpeed
            )
            if curve.isValid {
                var remaining = targetDistance - curve.distanceInterval.length
                if remaining < 0 {
                    // The drag tail alone overshoots; stretch it over the whole distance so
                    // the animation still ends exactly where the input asked for.
                    curve = MFDragCurve(
                        coefficient: dragCoefficient,
                        exponent: dragExponent,
                        distance: targetDistance,
                        stopSpeed: stopSpeed
                    )
                    remaining = 0
                }
                transitionDistance = remaining
                transitionTime = (remaining / targetDistance) * minDuration
                drag = curve
            }
        }

        self.baseDuration = transitionTime
        self.baseDistance = transitionDistance
        self.dragCurve = drag
        self.duration = max(transitionTime + (drag?.timeInterval.length ?? 0), 0.001)
        self.distance = transitionDistance + (drag?.distanceInterval.length ?? 0)
    }

    func evaluate(at x: Double) -> Double {
        let basePortion = baseDuration / duration
        let baseDistancePortion = baseDistance / distance

        if x <= basePortion {
            let scaled = MFMath.scale(x, from: MFInterval(0, basePortion), to: .unit)
            let ramp = min(scaled, 1)
            return MFMath.scale(ramp, from: .unit, to: MFInterval(0, baseDistancePortion))
        }

        guard let dragCurve else { return x }
        let scaled = MFMath.scale(x, from: MFInterval(basePortion, 1), to: .unit)
        return MFMath.scale(dragCurve.evaluate(at: scaled), from: .unit, to: MFInterval(baseDistancePortion, 1))
    }

    /// True when the normalized time `x` has moved past the controlled ramp and into the
    /// coasting tail. MMF uses this to decide when the trackpad gesture phase hands over to
    /// the momentum phase.
    func isInDragTail(at x: Double) -> Bool {
        guard dragCurve != nil else { return false }
        return x > baseDuration / duration
    }
}

// MARK: - Sub-pixel rounding

/// Rounds fractional deltas to whole pixels while carrying the remainder.
///
/// The first non-zero input always produces a non-zero output (biased rounding), which is what
/// makes a single-pixel scroll feel immediate instead of stalling for a frame. The carried
/// error makes the result unbiased over a run.
struct MFBiasedSubpixelator {
    private var accumulatedError: Double = 0
    private var roundsUp: Bool?

    mutating func reset() {
        accumulatedError = 0
        roundsUp = nil
    }

    mutating func intDelta(_ input: Double) -> Double {
        guard input != 0 else { return 0 }
        if roundsUp == nil {
            roundsUp = input > 0
        }
        let precise = input + accumulatedError
        let output = (roundsUp == true) ? ceil(precise) : floor(precise)
        accumulatedError = precise - output
        return output
    }
}
