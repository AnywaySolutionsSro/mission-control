import Foundation
import Testing
@testable import MCHost

private let sleepURL = URL(fileURLWithPath: "/bin/sleep")
private let shURL = URL(fileURLWithPath: "/bin/sh")

@Test func runKillsChildAtDeadline() async {
    let runner = SystemProcessRunner(timeout: .milliseconds(300))
    let start = ContinuousClock.now
    await #expect(throws: ProcessRunnerError.timedOut) {
        try await runner.run(sleepURL, ["30"], stdin: nil)
    }
    #expect(ContinuousClock.now - start < .seconds(5))
}

@Test func runEscalatesToKillWhenChildIgnoresTerm() async {
    let runner = SystemProcessRunner(timeout: .milliseconds(300), killGrace: .milliseconds(200))
    let start = ContinuousClock.now
    await #expect(throws: ProcessRunnerError.timedOut) {
        try await runner.run(shURL, ["-c", "trap '' TERM; while :; do :; done"], stdin: nil)
    }
    #expect(ContinuousClock.now - start < .seconds(5))
}

@Test func runTerminatesChildOnCancellation() async throws {
    let runner = SystemProcessRunner(timeout: .seconds(60))
    let start = ContinuousClock.now
    let task = Task { try await runner.run(sleepURL, ["30"], stdin: nil) }
    try await Task.sleep(for: .milliseconds(300))
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(ContinuousClock.now - start < .seconds(5))
}

@Test func runStopsPromptlyIfAlreadyCancelled() async {
    let runner = SystemProcessRunner(timeout: .seconds(60))
    let start = ContinuousClock.now
    let task = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await runner.run(sleepURL, ["30"], stdin: nil)
    }
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(ContinuousClock.now - start < .seconds(5))
}

@Test(arguments: ["yes", "yes >&2"])
func runCapsOutput(script: String) async {
    let runner = SystemProcessRunner(timeout: .seconds(20), outputLimit: 1000)
    await #expect(throws: ProcessRunnerError.outputTooLarge) {
        try await runner.run(shURL, ["-c", script], stdin: nil)
    }
}

@Test func runAllowsOutputAtTheLimit() async throws {
    let runner = SystemProcessRunner(outputLimit: 4)
    let result = try await runner.run(URL(fileURLWithPath: "/bin/echo"), ["abc"], stdin: nil)
    #expect(result.stdout == Data("abc\n".utf8))
}
