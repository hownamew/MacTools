import CoreGraphics
import Foundation

/// The display the pointer is on, plus its pixel size.
///
/// Every animation and acceleration curve is tuned for the screen the user is looking at, not
/// for whatever macOS considers the main display. On a mixed setup (a laptop next to a 4K
/// monitor) that is the difference between a comfortable flick and one that overshoots.
enum ScrollDisplay {
    private static var cachedDisplay: CGDirectDisplayID = CGMainDisplayID()
    private static var cachedAt: Double = 0
    private static let cacheDuration: Double = 0.1

    /// Display under the mouse pointer, cached briefly because it is read on every tick.
    static func underMouse() -> CGDirectDisplayID {
        let now = ProcessInfo.processInfo.systemUptime
        if now - cachedAt < cacheDuration { return cachedDisplay }

        cachedAt = now
        guard let location = CGEvent(source: nil)?.location else {
            cachedDisplay = CGMainDisplayID()
            return cachedDisplay
        }

        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else {
            cachedDisplay = CGMainDisplayID()
            return cachedDisplay
        }

        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success else {
            cachedDisplay = CGMainDisplayID()
            return cachedDisplay
        }

        for display in displays.prefix(Int(count)) where CGDisplayBounds(display).contains(location) {
            cachedDisplay = display
            return display
        }

        cachedDisplay = CGMainDisplayID()
        return cachedDisplay
    }

    /// Physical pixel height, which is what the acceleration curve's display scaling expects.
    static func pixelHeight(_ display: CGDirectDisplayID = underMouse()) -> Double {
        Double(CGDisplayPixelsHigh(display))
    }

    /// Physical pixel width.
    static func pixelWidth(_ display: CGDirectDisplayID = underMouse()) -> Double {
        Double(CGDisplayPixelsWide(display))
    }
}
