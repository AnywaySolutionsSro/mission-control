import Foundation
import Testing
@testable import MCHost

/// Nothing the host waits on queues on Dispatch's shared pool: with the pool held
/// (`PoolHold`), every run, time limit and kill grace still ends on its own clock.
///
/// All of them run at once inside one hold, so a full run holds the pool once, for about
/// 2 s. A deadline that queued on the pool would fire only after the parked blocks gave up
/// (`hold`), which `expired` shows; the outcomes then say which one took that long.
@Suite(.realProcesses, .serialized, .timeLimit(.minutes(15))) struct SharedPoolTests {
    /// Far beyond every deadline below: one that needed the pool would come back only after it.
    static let hold: Duration = .seconds(60)

    /// What one check returned, and when.
    struct Outcome: Sendable, CustomStringConvertible {
        let name: String
        let passed: Bool
        let after: Duration
        var description: String { "\(name): \(passed ? "passed" : "failed") after \(after)" }
    }

    typealias Check = (name: String, run: @Sendable () async -> Bool)

    @Test func everyDeadlineEndsWhileTheSharedPoolIsHeld() async throws {
        let folders = try Folders()
        defer { folders.cleanup() }
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let checks = Self.processChecks(folders) + Self.queueChecks(gate)

        let hold = try PoolHold(limit: Self.hold)
        try await hold.requireSaturated()
        let started = ContinuousClock.now
        let outcomes = await withTaskGroup(of: Outcome.self) { group in
            for check in checks {
                group.addTask { Outcome(name: check.name, passed: await check.run(), after: ContinuousClock.now - started) }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }
        let expired = hold.expired
        await hold.release()
        #expect(outcomes.count == checks.count)
        for outcome in outcomes { #expect(outcome.passed, "\(outcome)") }
        #expect(!expired, "something waited for the shared pool: \(outcomes)")
    }

    /// Real children. Each would sleep 300 s, longer than the hold: only its deadline ends it.
    static func processChecks(_ folders: Folders) -> [Check] {
        let sh = URL(fileURLWithPath: "/bin/sh")
        let hook = HookProcessCall(
            executable: sh, args: ["-c", "sleep 300"], stdin: Data(), environment: ["PATH": "/usr/bin:/bin"], cwd: folders.hook)
        @Sendable func check(_ script: String) async -> Bool {
            let runner = CheckProcessRunner(
                directory: folders.check, environment: CheckEnvironment.fixed(home: "/tmp/flk12-home", user: "someone", temporary: "/tmp/flk12-tmp/"),
                timeout: .seconds(1), outputLimit: 1_024, killGrace: .milliseconds(500), groups: ProcessGroups())
            return await timesOut { try await runner.run(sh, ["-c", script], stdin: nil) }
        }
        return [
            ("a run", {
                let result = try? await SystemProcessRunner(timeout: .seconds(60)).run(URL(fileURLWithPath: "/bin/echo"), ["ran"], stdin: nil)
                return result?.stdout == Data("ran\n".utf8)
            }),
            // The child ignores SIGTERM and has no child of its own: the run comes back through
            // the deadline, then SIGKILL.
            ("a run's deadline and kill", {
                let runner = SystemProcessRunner(timeout: .seconds(1), killGrace: .milliseconds(500))
                return await timesOut { try await runner.run(sh, ["-c", "trap '' TERM; while :; do :; done"], stdin: nil) }
            }),
            ("a hook's time limit", { await SpawnedHookProcess().run(hook, timeout: .seconds(1), maxOutputBytes: 1_024).timedOut }),
            ("a check's time limit", { await check("sleep 300") }),
            // The child (and its `sleep`) ignores SIGTERM: only SIGKILL after the grace ends it.
            ("a check's kill grace", { await check("trap '' TERM; sleep 300") }),
            ("a hidden-change scan's deadline", {
                await !HiddenChangeScan(timeout: 1).showsNone(URL(fileURLWithPath: "/bin/sleep"), ["300"])
            }),
        ]
    }

    /// Deadlines with no child: a broker connection's and a stuck read's.
    static func queueChecks(_ gate: DispatchSemaphore) -> [Check] {
        let reads = BlockingReads(label: "test.flk12.stuck", timeout: .milliseconds(100), maxWaiting: 1)
        return [
            ("a broker deadline", {
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                    BrokerChannel.schedule(.milliseconds(10)) { done.resume() }
                }
                return true
            }),
            ("a stuck read's deadline", { await reads.run { gate.wait(); return 1 } == nil }),
        ]
    }

    static func timesOut(_ run: () async throws -> ProcessResult) async -> Bool {
        do {
            _ = try await run()
            return false
        } catch {
            return error as? ProcessRunnerError == .timedOut
        }
    }

    /// The hook's folder and the checks' folder, both temporary.
    struct Folders {
        let hook: URL
        let check: URL

        init() throws {
            let base = FileManager.default.temporaryDirectory.appendingPathComponent("flk12-pool-\(UUID().uuidString)")
            hook = base.appendingPathComponent("hook")
            check = base.appendingPathComponent("check")
            try FileManager.default.createDirectory(at: hook, withIntermediateDirectories: true)
            try CheckEnvironment.prepare(check)
        }

        func cleanup() { try? FileManager.default.removeItem(at: hook.deletingLastPathComponent()) }
    }
}
