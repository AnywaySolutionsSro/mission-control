import Foundation

/// The time the Mac has been awake: it stands still while the system sleeps (spec §7a row 5).
///
/// The drivers measure their request deadlines on it, not on the wall clock. While the
/// Studio sleeps no agent can answer anything, so an hour of sleep must not turn every open
/// request into a timeout the moment the Mac wakes.
///
/// Its instants are `Date`s so that deadlines keep their arithmetic, but only the difference
/// between two of them means anything: they are not dates of the calendar.
public struct SleepSafeClock: Sendable {
    /// The current instant on the awake timeline.
    public let now: @Sendable () -> Date

    public init(now: @escaping @Sendable () -> Date) {
        self.now = now
    }

    /// `CLOCK_UPTIME_RAW`: monotonic, and it does not count the time the system sleeps.
    public static let system = SleepSafeClock {
        Date(timeIntervalSinceReferenceDate: Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000_000)
    }

    /// Follows `clock` exactly. A driver that is given no clock of its own measures its
    /// deadlines on its `clock`, as a test's fake clock expects.
    public static func following(_ clock: @escaping @Sendable () -> Date) -> SleepSafeClock {
        SleepSafeClock(now: clock)
    }
}
