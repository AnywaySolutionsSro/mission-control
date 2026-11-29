import Foundation

/// When each initiative check (spec §17.1) is next due. Every check is due once at the
/// start, then after its own interval; a failed run waits at least `failureRetry`, so a
/// broken tool never causes a retry storm. In memory only: a restart runs each check once.
struct CheckSchedule: Equatable, Sendable {
    /// The shortest wait after a failed run.
    static let failureRetry: TimeInterval = 6 * 3600

    private let intervals: [String: TimeInterval]
    private var nextDue: [String: Date]

    /// `intervals` maps a check id to its interval. An interval that is not a positive,
    /// finite number is dropped: it would run the check without end, or never.
    init(intervals: [String: TimeInterval], startedAt: Date) {
        let usable = intervals.filter { $0.value.isFinite && $0.value > 0 }
        self.intervals = usable
        nextDue = usable.mapValues { _ in startedAt }
    }

    /// The checks due at `now`, the longest-waiting first (ties by id).
    func due(at now: Date) -> [String] {
        nextDue.filter { $0.value <= now }
            .sorted { ($0.value, $0.key) < ($1.value, $1.key) }
            .map(\.key)
    }

    /// Records a run of `id` at `now`. An id with no interval is ignored.
    mutating func ran(_ id: String, at now: Date, failed: Bool) {
        guard let interval = intervals[id] else { return }
        nextDue[id] = now.addingTimeInterval(failed ? max(interval, Self.failureRetry) : interval)
    }
}
