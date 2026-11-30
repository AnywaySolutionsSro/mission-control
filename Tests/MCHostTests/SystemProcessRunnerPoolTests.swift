import Foundation
import Synchronization
import Testing
@testable import MCHost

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
