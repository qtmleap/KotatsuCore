import Foundation

/// Jellyfin's position unit: 100 ns ticks, 10 million to the second.
enum PlaybackTicks {
    static let perSecond: Double = 10_000_000

    /// The nearest tick, for any input: a position comes from a player or a server
    /// and may be anything, while `Int64(_: Double)` traps on what it cannot hold.
    /// Negative and non-finite positions become 0, too large ones `Int64.max`.
    static func ticks(fromSeconds seconds: TimeInterval) -> Int64 {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        let scaled = (seconds * perSecond).rounded()
        // `Double(Int64.max)` rounds up to 2^63, which itself does not fit.
        guard scaled.isFinite, scaled < Double(Int64.max) else { return .max }
        return Int64(scaled)
    }
}
