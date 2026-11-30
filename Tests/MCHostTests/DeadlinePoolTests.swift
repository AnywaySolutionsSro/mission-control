import Foundation
import Testing
@testable import MCHost

/// Time limits and kill graces fire on their own serial queues: with Dispatch's shared pool
/// held (`PoolHold`), each still fires before the test lets the pool go. A deadline that
/// queued on the pool would fire only after the parked blocks gave up, which `expired` shows.
@Suite(.realProcesses, .serialized, .timeLimit(.minutes(15))) struct DeadlinePoolTests {
    /// Far beyond any deadline below: one that needed the pool would fire only after it.
    static let hold: Duration = .seconds(60)

    /// Runs `body` while the shared pool is held, and expects nothing in it waited for the pool.
    private func whileThePoolIsHeld<T>(_ body: () async throws -> T) async throws -> T {
        let hold = try PoolHold(limit: Self.hold)
        try await hold.requireSaturated()
        let result = await Result { try await body() }
        let expired = hold.expired
        await hold.release()
        #expect(!expired, "a deadline waited for the shared pool")
        return try result.get()
    }

    @Test func aBrokerDeadlineFiresWhileTheSharedPoolIsHeld() async throws {
        try await whileThePoolIsHeld {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                BrokerChannel.schedule(.milliseconds(10)) { done.resume() }
            }
        }
    }

    @Test func aHookIsKilledAtItsTimeLimitWhileTheSharedPoolIsHeld() async throws {
        let folder = try HookTestFolder()
        defer { folder.cleanup() }
        let call = HookProcessCall(
            executable: URL(fileURLWithPath: "/bin/sh"), args: ["-c", "sleep 300"], stdin: Data(),
            environment: ["PATH": "/usr/bin:/bin"], cwd: folder.base)
        let output = try await whileThePoolIsHeld {
            await SpawnedHookProcess().run(call, timeout: .seconds(1), maxOutputBytes: 1_024)
        }
        #expect(output.timedOut)
    }

    /// The child ends at SIGTERM: only the check's time limit is under test.
    @Test func aCheckTimesOutWhileTheSharedPoolIsHeld() async throws {
        try await expectCheckTimesOut("sleep 300")
    }

    /// The child ignores SIGTERM (and so does its `sleep`): only SIGKILL after the grace ends it.
    @Test func aCheckIsKilledAfterTheGraceWhileTheSharedPoolIsHeld() async throws {
        try await expectCheckTimesOut("trap '' TERM; sleep 300")
    }

    private func expectCheckTimesOut(_ script: String) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("flk12-check-\(UUID().uuidString)")
        try CheckEnvironment.prepare(folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        let runner = CheckProcessRunner(
            directory: folder, environment: CheckEnvironment.fixed(home: "/tmp/flk12-home", user: "someone", temporary: "/tmp/flk12-tmp/"),
            timeout: .seconds(1), outputLimit: 1_024, killGrace: .milliseconds(500), groups: ProcessGroups())
        let result = try await whileThePoolIsHeld {
            await Result { try await runner.run(URL(fileURLWithPath: "/bin/sh"), ["-c", script], stdin: nil) }
        }
        #expect(throws: ProcessRunnerError.timedOut) { try result.get() }
    }

    @Test func aStuckReadIsAnsweredWhileTheSharedPoolIsHeld() async throws {
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let reads = BlockingReads(label: "test.flk12.stuck", timeout: .milliseconds(100), maxWaiting: 1)
        let answer = try await whileThePoolIsHeld {
            await reads.run { gate.wait(); return 1 }
        }
        #expect(answer == nil)
    }
}

private extension Result where Failure == any Error {
    init(catching body: () async throws -> Success) async {
        do { self = .success(try await body()) } catch { self = .failure(error) }
    }
}
