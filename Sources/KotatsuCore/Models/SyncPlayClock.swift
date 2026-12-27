import Foundation

/// How the server's clock relates to this device's. SyncPlay schedules
/// commands at a server wall-clock time, so members can only act together
/// after converting it.
public struct SyncPlayTimeSync: Sendable, Hashable {
    /// Server time minus local time; positive when the server is ahead.
    public let clockOffsetSeconds: TimeInterval
    /// Network round trip, excluding the server's processing time.
    public let roundTripSeconds: TimeInterval
    /// Local time at which the sample was completed.
    public let sampledAt: Date

    public init(clockOffsetSeconds: TimeInterval, roundTripSeconds: TimeInterval, sampledAt: Date) {
        self.clockOffsetSeconds = clockOffsetSeconds
        self.roundTripSeconds = roundTripSeconds
        self.sampledAt = sampledAt
    }

    public func localDate(forServerDate date: Date) -> Date {
        date.addingTimeInterval(-clockOffsetSeconds)
    }

    public func serverDate(forLocalDate date: Date = Date()) -> Date {
        date.addingTimeInterval(clockOffsetSeconds)
    }
}

/// NTP-style clock estimator over a sliding window of samples.
///
/// The offset formula assumes both directions take equally long. Queueing
/// breaks that and always lengthens the round trip, so the sample with the
/// shortest one is the most trustworthy.
public struct SyncPlayClockEstimator: Sendable {
    private let windowSize: Int
    private var samples: [SyncPlayTimeSync] = []

    public init(windowSize: Int = 5) {
        self.windowSize = max(1, windowSize)
    }

    /// The best sample in the window; the newest one on a tie.
    public var current: SyncPlayTimeSync? {
        samples.reversed().min { $0.roundTripSeconds < $1.roundTripSeconds }
    }

    /// Zero until the first sample arrives.
    public var clockOffsetSeconds: TimeInterval { current?.clockOffsetSeconds ?? 0 }

    /// Adds one exchange and returns the resulting best estimate, which is not
    /// necessarily the exchange just recorded.
    @discardableResult
    public mutating func recordSample(
        clientSend t0: Date, serverReceive t1: Date, serverTransmit t2: Date,
        clientReceive t3: Date
    ) -> SyncPlayTimeSync {
        let offset = (t1.timeIntervalSince(t0) + t2.timeIntervalSince(t3)) / 2
        let roundTrip = max(0, t3.timeIntervalSince(t0) - t2.timeIntervalSince(t1))
        let sample = SyncPlayTimeSync(
            clockOffsetSeconds: offset, roundTripSeconds: roundTrip, sampledAt: t3)
        samples.append(sample)
        samples.removeFirst(max(0, samples.count - windowSize))
        return current ?? sample
    }
}
