import Foundation

/// When each initiative check (spec §17.1) is next due. A check that never ran is due at
/// the start; then after its own interval; a failed run waits at least `failureRetry`, so a
/// broken tool never causes a retry storm. `lastRuns` is what a caller persists and passes
/// back to `init` after a restart.
struct CheckSchedule: Equatable, Sendable {
    /// One finished run of a check.
    struct Run: Equatable, Sendable {
        let at: Date
        let failed: Bool
    }

    /// The shortest wait after a failed run.
    static let failureRetry: TimeInterval = 6 * 3600

    private let intervals: [String: TimeInterval]
    /// When the schedule started (the app's launch).
    let startedAt: Date
    /// The last run of each check, by id: only checks with an interval.
    private(set) var lastRuns: [String: Run]

    /// `intervals` maps a check id to its interval. An interval that is not a positive,
    /// finite number is dropped: it would run the check without end, or never. `lastRuns`
    /// are runs recorded before a restart; one dated after `startedAt` (a clock that went
    /// back) counts as run at `startedAt`, so it cannot hold a check off for long.
    init(intervals: [String: TimeInterval], startedAt: Date, lastRuns: [String: Run] = [:]) {
        let usable = intervals.filter { $0.value.isFinite && $0.value > 0 }
        self.intervals = usable
        self.startedAt = startedAt
        self.lastRuns = lastRuns.filter { usable[$0.key] != nil }
            .mapValues { Run(at: min($0.at, startedAt), failed: $0.failed) }
    }

    /// When `id` (which has an interval) is next due.
    private func nextDue(_ id: String, interval: TimeInterval) -> Date {
        guard let run = lastRuns[id] else { return startedAt }
        return run.at.addingTimeInterval(run.failed ? max(interval, Self.failureRetry) : interval)
    }

    /// The checks due at `now`, the longest-waiting first (ties by id).
    func due(at now: Date) -> [String] {
        intervals.map { ($0.key, nextDue($0.key, interval: $0.value)) }
            .filter { $0.1 <= now }
            .sorted { ($0.1, $0.0) < ($1.1, $1.0) }
            .map(\.0)
    }

    /// Records a run of `id` at `now`. An id with no interval is ignored.
    mutating func ran(_ id: String, at now: Date, failed: Bool) {
        guard intervals[id] != nil else { return }
        lastRuns[id] = Run(at: now, failed: failed)
    }
}
