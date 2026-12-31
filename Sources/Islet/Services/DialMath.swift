import Foundation

/// Geometry for the timer dial: one full turn is an hour, and turning on past 12 o'clock
/// keeps adding time, up to `maxMinutes`.
enum DialMath {
    static let minutesPerTurn = 60.0
    static let maxMinutes = 180.0

    /// Clockwise turn position of a point around the centre, 0..<1 with 0 at 12 o'clock.
    /// `nil` close to the centre, where tiny movements would spin the dial wildly.
    static func position(x: Double, y: Double, center: Double) -> Double? {
        let dx = x - center, dy = y - center
        guard dx * dx + dy * dy > 64 else { return nil }
        let turn = atan2(dx, -dy) / (2 * .pi)
        return turn < 0 ? turn + 1 : turn
    }

    /// Minutes after moving from one position to another the short way round.
    static func advance(_ minutes: Double, from: Double, to: Double) -> Double {
        var delta = to - from
        if delta > 0.5 { delta -= 1 }
        if delta < -0.5 { delta += 1 }
        return min(maxMinutes, max(1, minutes + delta * minutesPerTurn))
    }
}
