import Foundation

/// Turns the gesture button's diverted HID++ stream into one gesture action per hold.
///
/// The device reports a press through `divertedButtonsEvent` and movement through `rawXYEvent`.
/// The rules mirror Logi Options+ (and OpenLogi's `SwipeAccumulator`):
///
/// - the first raw sample of a hold is discarded — it carries travel from before the press;
/// - a direction needs a 160 ms hold before it may commit, so a quick click whose pointer drifted
///   is not read as a swipe;
/// - the dominant axis must pass 50 raw units while staying inside `max(40, 35% of dominant)`;
/// - one direction per hold; a hold that never commits is a plain click on release.
final class GestureRecognizer {
    /// Delivers the committed gesture. Called on the HID++ pump thread.
    var onGesture: ((GestureDirection) -> Void)?

    private var heldSince: CFAbsoluteTime?
    private var travelX = 0
    private var travelY = 0
    private var didFire = false
    private var skipFirstSample = false

    private static let holdGate: CFAbsoluteTime = 0.160
    private static let commitThreshold = 50
    private static let crossDeadzone = 40

    /// Marks the start of a hold. A repeated press without a release restarts it cleanly.
    func press() {
        heldSince = CFAbsoluteTimeGetCurrent()
        travelX = 0
        travelY = 0
        didFire = false
        skipFirstSample = true
    }

    func rawXY(dx: Int16, dy: Int16) {
        guard let heldSince else { return }

        if skipFirstSample {
            skipFirstSample = false
            return
        }
        guard !didFire else { return }

        travelX += Int(dx)
        travelY += Int(dy)

        guard CFAbsoluteTimeGetCurrent() - heldSince >= Self.holdGate,
              let direction = Self.classify(dx: travelX, dy: travelY)
        else { return }

        didFire = true
        onGesture?(direction)
    }

    func release() {
        guard heldSince != nil else { return }
        let wasClick = !didFire
        heldSince = nil
        travelX = 0
        travelY = 0
        skipFirstSample = false
        if wasClick {
            onGesture?(.click)
        }
    }

    private static func classify(dx: Int, dy: Int) -> GestureDirection? {
        let absX = abs(dx)
        let absY = abs(dy)
        let dominant = max(absX, absY)
        guard dominant >= commitThreshold else { return nil }

        let crossLimit = max(crossDeadzone, dominant * 35 / 100)
        if absX > absY {
            guard absY <= crossLimit else { return nil }
            return dx > 0 ? .right : .left
        } else {
            guard absX <= crossLimit else { return nil }
            return dy > 0 ? .down : .up
        }
    }
}
