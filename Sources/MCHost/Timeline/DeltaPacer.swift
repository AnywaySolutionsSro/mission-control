import Foundation

/// How long one watcher waits between two timeline pushes (spec §8a.7, adaptive coalescing):
/// `fastest` while its client keeps up, wider while lines wait in that client's push lane,
/// up to `slowest`. A slow link then gets fewer, larger updates, each complete to that
/// moment, instead of a growing queue; once the lane drains it is fast again.
///
/// The step is by halves of the push lane's room: every `linesPerStep` lines waiting add
/// `step`, so the interval reaches `slowest` well before the client could be cut off
/// (`ClientOutbox.room`).
struct DeltaPacer: Sendable {
    static let fastest: TimeInterval = 0.05
    static let slowest: TimeInterval = 0.25
    /// Waiting lines that widen the interval by one `step`.
    static let linesPerStep = 2
    static let step: TimeInterval = 0.05

    /// The interval the last call gave.
    private(set) var current: TimeInterval = DeltaPacer.fastest

    /// The interval for a client with `backlog` lines waiting: `fastest` with none, one
    /// `step` wider per `linesPerStep` lines, at most `slowest`. It narrows as soon as the
    /// backlog shrinks. A negative backlog counts as none.
    mutating func interval(backlog: Int) -> TimeInterval {
        let steps = Double((max(backlog, 0) + Self.linesPerStep - 1) / Self.linesPerStep)
        current = min(Self.fastest + steps * Self.step, Self.slowest)
        return current
    }

    /// `interval(backlog:)` as a `Duration`.
    mutating func pace(backlog: Int) -> Duration {
        .milliseconds(Int((interval(backlog: backlog) * 1_000).rounded()))
    }
}
