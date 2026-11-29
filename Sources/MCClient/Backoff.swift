/// Reconnect delays. Attempt `n` (1-based) waits `delays[n - 1]`; the last delay repeats
/// until `slowAfter` attempts have failed in a row, then every attempt waits `slowDelay`.
public struct Backoff: Sendable, Equatable {
    /// Fast first retries, at most 3 s apart: a Studio that comes back with no change on
    /// this Mac (no wake, no network change to trigger a check) is found within seconds.
    /// After ten failures in a row (about half a minute) the Studio is taken to be away and
    /// an attempt is made every 20 s. A wake or a network change starts over at once
    /// (`HostConnection.checkNow`).
    public static let `default` = Backoff(
        checked: [250, 500, 1_000, 2_000, 3_000].map { .milliseconds($0) }, slowAfter: 10, slowDelay: .seconds(20))

    public let delays: [Duration]
    /// Failed attempts in a row after which `slowDelay` applies.
    public let slowAfter: Int
    public let slowDelay: Duration

    /// Nil unless there is at least one delay and every delay is positive, so a
    /// misconfigured backoff can never spin reconnecting in a tight loop. Without
    /// `slowDelay` the last delay repeats for good.
    public init?(delays: [Duration], slowAfter: Int = .max, slowDelay: Duration? = nil) {
        guard let last = delays.last, delays.allSatisfy({ $0 > .zero }), (slowDelay ?? last) > .zero else { return nil }
        self.delays = delays
        self.slowAfter = slowAfter
        self.slowDelay = slowDelay ?? last
    }

    private init(checked delays: [Duration], slowAfter: Int, slowDelay: Duration) {
        self.delays = delays
        self.slowAfter = slowAfter
        self.slowDelay = slowDelay
    }

    public func delay(forAttempt attempt: Int) -> Duration {
        guard attempt <= slowAfter else { return slowDelay }
        return delays[min(max(attempt, 1), delays.count) - 1]
    }
}
