import Foundation
import Testing
@testable import MCHost

private let sleepURL = URL(fileURLWithPath: "/bin/sleep")
private let shURL = URL(fileURLWithPath: "/bin/sh")

/// The children below would run for an hour if nothing stopped them. A run that returns
/// within `stoppedEarly` was stopped: left alone it would take six times that. On an idle
/// machine these runs take about half a second; the bound is generous because a busy one
/// can take many seconds to schedule a signal, a reaper thread and two pipe readers, and
/// it stays meaningful because it is far below the child's own hour. The time limit ends
/// a run that is not stopped at all, instead of the test waiting out the hour.
private let hour = "3600"
private let stoppedEarly: Duration = .seconds(600)

@Test(.realProcesses, .timeLimit(.minutes(15))) func runKillsChildAtDeadline() async {
    let runner = SystemProcessRunner(timeout: .milliseconds(300))
    let start = ContinuousClock.now
    await #expect(throws: ProcessRunnerError.timedOut) {
        try await runner.run(sleepURL, [hour], stdin: nil)
    }
    let elapsed = ContinuousClock.now - start
    // Not before its deadline either.
    #expect(elapsed >= .milliseconds(300))
    #expect(elapsed < stoppedEarly)
}

@Test(.realProcesses, .timeLimit(.minutes(15))) func runEscalatesToKillWhenChildIgnoresTerm() async {
    // A deadline long enough that /bin/sh has run `trap '' TERM` before SIGTERM arrives,
    // even on a busy machine; otherwise TERM could end the child before the trap is set.
    let runner = SystemProcessRunner(timeout: .seconds(2), killGrace: .seconds(1))
    let start = ContinuousClock.now
    // This child ignores SIGTERM and never ends by itself: the run returns at all only
    // because SIGKILL followed.
    await #expect(throws: ProcessRunnerError.timedOut) {
        try await runner.run(shURL, ["-c", "trap '' TERM; while :; do :; done"], stdin: nil)
    }
    // And SIGKILL came only after the grace that follows the deadline.
    #expect(ContinuousClock.now - start >= .seconds(3))
}

@Test(.realProcesses, .timeLimit(.minutes(15))) func runTerminatesChildOnCancellation() async throws {
    let runner = SystemProcessRunner(timeout: .seconds(3_600))
    let start = ContinuousClock.now
    let task = Task { try await runner.run(sleepURL, [hour], stdin: nil) }
    try await Task.sleep(for: .milliseconds(300))
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(ContinuousClock.now - start < stoppedEarly)
}

@Test(.realProcesses, .timeLimit(.minutes(15))) func runStopsPromptlyIfAlreadyCancelled() async {
    let runner = SystemProcessRunner(timeout: .seconds(3_600))
    let start = ContinuousClock.now
    let task = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await runner.run(sleepURL, [hour], stdin: nil)
    }
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(ContinuousClock.now - start < stoppedEarly)
}

@Test(.realProcesses, arguments: ["yes", "yes >&2"])
func runCapsOutput(script: String) async {
    let runner = SystemProcessRunner(timeout: .seconds(20), outputLimit: 1000)
    await #expect(throws: ProcessRunnerError.outputTooLarge) {
        try await runner.run(shURL, ["-c", script], stdin: nil)
    }
}

@Test(.realProcesses) func runAllowsOutputAtTheLimit() async throws {
    let runner = SystemProcessRunner(outputLimit: 4)
    let result = try await runner.run(URL(fileURLWithPath: "/bin/echo"), ["abc"], stdin: nil)
    #expect(result.stdout == Data("abc\n".utf8))
}
