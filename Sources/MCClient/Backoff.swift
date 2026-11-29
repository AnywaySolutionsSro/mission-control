/// Reconnect delays. Attempt `n` (1-based) waits `delays[n - 1]`; the last delay repeats.
public struct Backoff: Sendable, Equatable {
    /// Fast first retries, never more than 3 s apart: a Studio that comes back with no
    /// change on this Mac (no wake, no network change to trigger a check) is found within
    /// seconds. A failed attempt is one short-lived `ssh`.
    public static let `default` = Backoff(checked: [250, 500, 1_000, 2_000, 3_000].map { .milliseconds($0) })

    public let delays: [Duration]

    /// Nil unless there is at least one delay and every delay is positive, so a
    /// misconfigured backoff can never spin reconnecting in a tight loop.
    public init?(delays: [Duration]) {
        guard !delays.isEmpty, delays.allSatisfy({ $0 > .zero }) else { return nil }
        self.delays = delays
    }

    private init(checked delays: [Duration]) {
        self.delays = delays
    }

    public func delay(forAttempt attempt: Int) -> Duration {
        delays[min(max(attempt, 1), delays.count) - 1]
    }
}
