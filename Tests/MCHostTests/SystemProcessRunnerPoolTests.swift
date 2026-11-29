import Foundation
import Synchronization
import Testing
@testable import MCHost

/// Holds every thread of Dispatch's shared global pool, as many long-running children
/// once did when each run waited on one: blocks parked on `DispatchQueue.global()` until
/// `release()` or, at the latest, `limit`. `expired` says whether any block outlived the
/// test's own release, which means something the test awaited had to wait for the pool.
private final class PoolHold: Sendable {
    /// Above `kern.wq_max_constrained_threads` (90 on an 18-core Studio).
    static let blocks = 256
    private let gate = DispatchSemaphore(value: 0)
    private let timedOut = Mutex(false)
    private let finished = DispatchGroup()

    init(limit: Duration) {
        let seconds = Double(limit.components.seconds)
        for _ in 0..<Self.blocks {
            finished.enter()
            DispatchQueue.global().async { self.park(seconds: seconds) }
        }
    }

    private func park(seconds: Double) {
        if gate.wait(timeout: .now() + seconds) == .timedOut { timedOut.withLock { $0 = true } }
        finished.leave()
    }

    var expired: Bool { timedOut.withLock { $0 } }

    /// Lets every block go and waits until they have, so no later test finds the pool held.
    func release() async {
        for _ in 0..<Self.blocks { gate.signal() }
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
        let hold = PoolHold(limit: Self.hold)
        let runner = SystemProcessRunner(timeout: .seconds(60))
        let result = await Result { try await runner.run(URL(fileURLWithPath: "/bin/echo"), ["ran"], stdin: nil) }
        let expired = hold.expired
        await hold.release()
        #expect(try result.get().stdout == Data("ran\n".utf8))
        #expect(!expired, "the run waited for the shared pool")
    }

    @Test func theDeadlineAndTheKillFireWhileTheSharedPoolIsHeld() async {
        let hold = PoolHold(limit: Self.hold)
        // The child ignores SIGTERM: the run comes back only through the deadline and SIGKILL.
        let runner = SystemProcessRunner(timeout: .seconds(2), killGrace: .seconds(1))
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
