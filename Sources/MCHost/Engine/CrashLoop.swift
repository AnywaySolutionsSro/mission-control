import Foundation

/// When one session's agent crashed lately (spec §6.6, §7a row 6). Three crashes within a
/// minute stop automatic resuming: nothing starts the agent again by itself, and only the
/// user's own Resume does (it forgets the count, `HostEngine.resumeInterrupted`).
///
/// At most `limit` crashes are kept, so the count stays small however often an agent
/// crashes. A clock that goes back keeps what it already counted.
struct CrashLoop: Sendable, Equatable {
    /// Three crashes within this long stop automatic resuming.
    static let window: TimeInterval = 60
    static let limit = 3

    private(set) var crashes: [Date] = []

    /// Counts a crash at `now`, forgetting the ones outside the window. True while automatic
    /// resuming may go on; false when this crash is the `limit`th within `window`.
    mutating func note(at now: Date) -> Bool {
        crashes = Array((recent(at: now) + [now]).suffix(Self.limit))
        return !isLooping(at: now)
    }

    /// The agent crashed `limit` times within `window` before `now`.
    func isLooping(at now: Date) -> Bool {
        recent(at: now).count >= Self.limit
    }

    private func recent(at now: Date) -> [Date] {
        crashes.filter { now.timeIntervalSince($0) < Self.window }
    }
}
