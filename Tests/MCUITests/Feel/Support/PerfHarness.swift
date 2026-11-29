import Foundation
@testable import MCUI

/// Timings for the feel budgets. Wall-clock numbers say as much about the machine as about
/// the code, so every test that uses one multiplies its budget by `FeelBudget.headroom`,
/// or compares two timings as a ratio; the counts in `StreamingWorkTests` carry the proof.
struct PerfHarness {
    /// Each of `runs` timings of `body`, in the order taken.
    static func timings(of runs: Int, _ body: () -> Void) -> [Duration] {
        let clock = ContinuousClock()
        return (0..<runs).map { _ in clock.measure(body) }
    }

    static func median(of runs: Int = 20, _ body: () -> Void) -> Duration {
        timings(of: runs, body).sorted()[runs / 2]
    }

    static func worst(of runs: Int = 20, _ body: () -> Void) -> Duration {
        timings(of: runs, body).max() ?? .zero
    }

    /// The fastest of `runs`: other work on the machine only ever adds time, so the minimum
    /// is the closest to what the work itself costs. For ratios.
    static func fastest(of runs: Int = 20, _ body: () -> Void) -> Duration {
        timings(of: runs, body).min() ?? .zero
    }

    /// How long each of `count` frames took; `body` gets the frame's number.
    static func frames(_ count: Int, _ body: (Int) -> Void) -> [Duration] {
        let clock = ContinuousClock()
        return (0..<count).map { frame in clock.measure { body(frame) } }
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
