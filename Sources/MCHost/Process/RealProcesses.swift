import Foundation
import Synchronization

/// A tripwire for tests: inside a test runner, the three places that start or kill a real
/// process refuse (`SystemProcessRunner.run`, `SubprocessTransport.start`, and the system
/// probe's `killGroup`) unless the test said that it means to.
///
/// A test that builds a host with a real runner by mistake then fails at once, instead of
/// running tmux, a login shell or an agent on the developer's machine.
///
/// The opt-in is for suites whose subject is a real process (git in a temporary
/// repository, a scripted `/bin/sh`): `allowing` for the length of a call, or the
/// variable `OCTOPOD_TEST_REAL_PROCESSES=1` for a whole run. The opt-in is the process's,
/// not the task's: real processes are run from threads and detached tasks that no
/// task-local value reaches. So while one suite is inside `allowing`, the tripwire is
/// open for the tests that run beside it; it catches a mistake whenever no such suite
/// runs at that moment, which is most of the time, and always in a filtered run.
///
/// Outside a test runner nothing is ever refused.
public enum RealProcesses {
    public static let optInVariable = "OCTOPOD_TEST_REAL_PROCESSES"
    /// What a refused call fails with.
    public static let refusal = "a test started a real process without opting in (RealProcesses.allowing)"

    private static let scopes = Mutex(0)
    static let inTestRunner = isTestRunner(
        processName: ProcessInfo.processInfo.processName, environment: ProcessInfo.processInfo.environment)
    static let optedInByVariable = ProcessInfo.processInfo.environment[optInVariable] == "1"

    /// For the tripwire's own tests: decides for the current task, whatever else runs. The
    /// three places that ask are all asked on the caller's task.
    @TaskLocal static var decided: Bool?

    /// True when the call must not start or kill a process.
    public static var refused: Bool {
        decided ?? refuses(inTestRunner: inTestRunner, optedInByVariable: optedInByVariable, scopes: scopes.withLock { $0 })
    }

    /// Refused only inside a test runner, and only while nobody opted in.
    static func refuses(inTestRunner: Bool, optedInByVariable: Bool, scopes: Int) -> Bool {
        inTestRunner && !optedInByVariable && scopes == 0
    }

    /// Runs `body` with real processes allowed.
    public static func allowing<Value>(_ body: () async throws -> Value) async rethrows -> Value {
        scopes.withLock { $0 += 1 }
        defer { scopes.withLock { $0 -= 1 } }
        return try await body()
    }

    /// A process that runs tests: `xctest`, SwiftPM's testing helper, or anything XCTest
    /// configured through the environment.
    static func isTestRunner(processName: String, environment: [String: String]) -> Bool {
        let name = processName.lowercased()
        return name.contains("xctest") || name.contains("swiftpm-testing-helper")
            || environment.keys.contains { $0.hasPrefix("XCTest") }
    }
}
