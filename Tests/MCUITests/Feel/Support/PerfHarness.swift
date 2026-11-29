import Foundation
@testable import MCUI

/// Timings for the feel budgets (spec §8a.2: "main-thread cost per applied update").
///
/// The cost is measured as the CPU time of the calling thread (`CLOCK_THREAD_CPUTIME_ID`):
/// what the work itself took. Time the thread spent waiting for a processor is not in it,
/// so a busy machine does not make a run look slow, and no run has to be thrown away.
/// Every test still multiplies its budget by `FeelBudget.headroom` (the gate's build is
/// instrumented), and the counts in `StreamingWorkTests` carry the proof.
struct PerfHarness {
    /// CPU time the calling thread has used so far.
    static func threadTime() -> Duration {
        var time = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time)
        return .seconds(Int64(time.tv_sec)) + .nanoseconds(Int64(time.tv_nsec))
    }

    /// The CPU time `body` takes on this thread.
    static func cost(_ body: () -> Void) -> Duration {
        let start = threadTime()
        body()
        return threadTime() - start
    }

    /// Each of `runs` costs of `body`, in the order taken.
    static func timings(of runs: Int, _ body: () -> Void) -> [Duration] {
        (0..<runs).map { _ in cost(body) }
    }

    static func median(of runs: Int = 20, _ body: () -> Void) -> Duration {
        timings(of: runs, body).sorted()[runs / 2]
    }

    static func worst(of runs: Int = 20, _ body: () -> Void) -> Duration {
        timings(of: runs, body).max() ?? .zero
    }

    /// The cheapest of `runs`, for ratios.
    static func fastest(of runs: Int = 20, _ body: () -> Void) -> Duration {
        timings(of: runs, body).min() ?? .zero
    }

    /// What each of `count` frames cost; `body` gets the frame's number.
    static func frames(_ count: Int, _ body: (Int) -> Void) -> [Duration] {
        (0..<count).map { frame in cost { body(frame) } }
    }
}

/// A clock a test moves by hand.
final class FeelClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    init(_ start: Date = Fixtures.now) {
        value = start
    }

    var now: Date {
        lock.withLock { value }
    }

    func advance(_ seconds: TimeInterval) {
        lock.withLock { value = value.addingTimeInterval(seconds) }
    }
}

/// Collects the hand-outs a `TimelineFlow` asks for, so a test ends the frame itself.
@MainActor
final class ManualFrames {
    private(set) var delays: [TimeInterval] = []
    private var waiting: [@MainActor () -> Void] = []

    func schedule(_ delay: TimeInterval, _ body: @escaping @MainActor () -> Void) {
        delays.append(delay)
        waiting.append(body)
    }

    var isWaiting: Bool { !waiting.isEmpty }

    /// The frame ends: every hand-out asked for runs.
    func endFrame() {
        let due = waiting
        waiting = []
        due.forEach { $0() }
    }
}
