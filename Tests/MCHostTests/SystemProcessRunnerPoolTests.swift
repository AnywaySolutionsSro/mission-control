import Foundation
import Synchronization
import Testing
@testable import MCHost

/// Holds every thread of Dispatch's shared global pool, as many long-running children
/// once did when each run waited on one: blocks parked on `DispatchQueue.global()` until
/// `release()` or, at the latest, `limit`. `expired` says whether any block outlived the
/// test's own release, which means something the test awaited had to wait for the pool.
private final class PoolHold: Sendable {
    /// More blocks than the pool may ever have threads (`kern.wq_max_constrained_threads`,
    /// read now), so some must wait for one.
    let blocks: Int
    private let gate = DispatchSemaphore(value: 0)
    private let state = Mutex((parked: 0, timedOut: false))
    private let finished = DispatchGroup()

    init(limit: Duration) throws {
        blocks = try #require(Self.poolLimit()) + 16
        let seconds = Double(limit.components.seconds)
        for _ in 0..<blocks {
            finished.enter()
            DispatchQueue.global().async { self.park(seconds: seconds) }
        }
    }

    /// The most threads Dispatch's shared pool runs at once in this process.
    static func poolLimit() -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.wq_max_constrained_threads", &value, &size, nil, 0) == 0, value > 0 else { return nil }
        return Int(value)
    }

    private func park(seconds: Double) {
        state.withLock { $0.parked += 1 }
        let expired = gate.wait(timeout: .now() + seconds) == .timedOut
        state.withLock { $0.timedOut = $0.timedOut || expired }
        finished.leave()
    }

    var parked: Int { state.withLock { $0.parked } }
    var expired: Bool { state.withLock { $0.timedOut } }

    /// Waits until the pool stops giving threads to the parked blocks (no new one for 50 polls
    /// in a row), then requires that some are still waiting for one: the pool is full, and
    /// stays full until `release()`. A pool with room is let go and fails the test here.
    func requireSaturated() async throws {
        var (last, steady, polls) = (-1, 0, 0)
        while steady < 50, polls < 6_000 {
            try await Task.sleep(for: .milliseconds(10))
            let now = parked
            (last, steady, polls) = (now, now == last ? steady + 1 : 0, polls + 1)
        }
        let full = parked < blocks
        if !full { await release() }
        try #require(full, "the pool ran all \(blocks) blocks: it was never full")
    }

    /// Lets every block go and waits until they have, so no later test finds the pool held.
    func release() async {
        for _ in 0..<blocks { gate.signal() }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            Thread.detachNewThread { [finished] in
                finished.wait()
                done.resume()
            }
        }
    }
}

/// A run's wait, deadline and kill never queue on the shared pool: with it held, a run
/// starts, finishes, times out and escalates to SIGKILL on its own clock.
@Suite(.realProcesses, .serialized, .timeLimit(.minutes(15))) struct SystemProcessRunnerPoolTests {
    /// Far beyond any run below: a run that needed the pool would come back only after it.
    static let hold: Duration = .seconds(120)

    @Test func aRunFinishesWhileTheSharedPoolIsHeld() async throws {
        let hold = try PoolHold(limit: Self.hold)
        try await hold.requireSaturated()
        let runner = SystemProcessRunner(timeout: .seconds(60))
        let result = await Result { try await runner.run(URL(fileURLWithPath: "/bin/echo"), ["ran"], stdin: nil) }
        let expired = hold.expired
        await hold.release()
        #expect(try result.get().stdout == Data("ran\n".utf8))
        #expect(!expired, "the run waited for the shared pool")
    }

    @Test func theDeadlineAndTheKillFireWhileTheSharedPoolIsHeld() async throws {
        let hold = try PoolHold(limit: Self.hold)
        try await hold.requireSaturated()
        // The child ignores SIGTERM once its trap is set: the run comes back through the
        // deadline, and then SIGKILL. Short, because every other suite's Dispatch work waits while the pool is held.
        let runner = SystemProcessRunner(timeout: .seconds(1), killGrace: .milliseconds(500))
        let result = await Result {
            try await runner.run(URL(fileURLWithPath: "/bin/sh"), ["-c", "trap '' TERM; while :; do :; done"], stdin: nil)
        }
        let expired = hold.expired
        await hold.release()
        #expect(throws: ProcessRunnerError.timedOut) { try result.get() }
        #expect(!expired, "the deadline or the kill waited for the shared pool")
    }
}

private extension Result where Failure == any Error {
    init(catching body: () async throws -> Success) async {
        do { self = .success(try await body()) } catch { self = .failure(error) }
    }
}
