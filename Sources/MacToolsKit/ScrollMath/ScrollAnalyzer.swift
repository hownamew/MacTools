import Foundation

/// What the analyzer learned from a tick, before any distance is calculated.
struct ScrollAnalysis {
    /// The wheel changed direction. The caller swallows this tick and cancels any animation,
    /// which is how MMF avoids scrolling both ways on a quick wobble.
    let directionChanged: Bool
    /// How many ticks in a row came fast enough to belong to the same scroll sequence.
    let consecutiveTickCounter: Int
    /// How many consecutive swipes (a quick burst of ticks) have happened.
    ///
    /// Feeds the speed-up curve: the first few swipes travel the plain distance, later ones
    /// grow exponentially.
    let consecutiveSwipeCounter: Int
    /// Smoothed interval since the last tick, or `nil` when this tick starts a new sequence.
    let timeBetweenTicks: Double?
}

/// Tracks scroll direction, tick cadence and swipe count, MMF's `ScrollAnalyzer` reduced to
/// what MacTools needs: no touch-phase state, no inversion, just the timing decisions.
final class ScrollAnalyzer {
    private var previousTimestamp: Double = 0
    private var previousDirection: ScrollDirection = .none
    private var consecutiveTickCounter = 0
    private var consecutiveSwipeCounter = 0
    private var ticksInCurrentSequence = 0
    private var sequenceStartTime: Double = -1
    private var tickTimeAverage = MFRollingAverage(capacity: 3)

    func reset() {
        previousTimestamp = 0
        previousDirection = .none
        consecutiveTickCounter = 0
        consecutiveSwipeCounter = 0
        ticksInCurrentSequence = 0
        sequenceStartTime = -1
        tickTimeAverage.reset()
    }

    /// - Parameters:
    ///   - timestamp: Event timestamp in seconds since boot.
    ///   - direction: Direction of the current tick.
    ///   - tuning: Thresholds for the resolved input mode.
    ///   - prefillSmoothedInterval: High smoothness starts its average from the maximum
    ///     interval, so a very short one-notch flick stays gentle instead of being
    ///     accelerated as if it were a continuous stream.
    func update(
        timestamp: Double,
        direction: ScrollDirection,
        tuning: ScrollAnalysisTuning,
        prefillSmoothedInterval: Bool
    ) -> ScrollAnalysis {
        var directionChanged = false
        if previousDirection != .none, previousDirection != direction {
            directionChanged = true
            reset()
        }
        previousDirection = direction

        let interval = max(timestamp - previousTimestamp, ScrollTuning.tickIntervalMin)
        let timeBetweenTicks: Double?

        // One more tick has landed in the current burst, whichever branch we take below.
        ticksInCurrentSequence += 1

        if interval > tuning.tickIntervalMax {
            // This tick starts a new sequence, so the previous one can be graded as a swipe.
            if tuning.swipeThresholdInTicks > consecutiveTickCounter {
                resetSwipeState(at: timestamp)
            } else if interval > tuning.swipeMaxInterval {
                resetSwipeState(at: timestamp)
            } else {
                let sequenceDuration = max(timestamp - sequenceStartTime, 0.001)
                let tickSpeed = Double(ticksInCurrentSequence) / sequenceDuration
                if tickSpeed < tuning.swipeMinTickSpeed {
                    resetSwipeState(at: timestamp)
                } else {
                    consecutiveSwipeCounter += 1
                }
            }
            consecutiveTickCounter = 0
        } else {
            consecutiveTickCounter += 1
        }

        if interval > tuning.tickIntervalMax {
            tickTimeAverage.reset()
            if prefillSmoothedInterval {
                _ = tickTimeAverage.add(tuning.tickIntervalMax)
            }
            timeBetweenTicks = nil
        } else {
            timeBetweenTicks = tickTimeAverage.add(interval)
        }

        previousTimestamp = timestamp

        return ScrollAnalysis(
            directionChanged: directionChanged,
            consecutiveTickCounter: consecutiveTickCounter,
            consecutiveSwipeCounter: consecutiveSwipeCounter,
            timeBetweenTicks: timeBetweenTicks
        )
    }

    /// Drops the swipe streak and starts counting the next burst from this tick.
    private func resetSwipeState(at timestamp: Double) {
        consecutiveSwipeCounter = 0
        ticksInCurrentSequence = 0
        sequenceStartTime = timestamp
    }
}
