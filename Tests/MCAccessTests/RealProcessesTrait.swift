import MCHost
import Testing

/// For a suite or a test whose subject is a real process (git in a temporary repository,
/// a scripted `/bin/sh`, a `/bin/sleep` to kill): opens `RealProcesses` for its length.
/// Without it, starting a real process from a test is refused.
struct RealProcessesTrait: SuiteTrait, TestTrait, TestScoping {
    let isRecursive = true

    func provideScope(
        for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
    ) async throws {
        try await RealProcesses.allowing(function)
    }
}

extension Trait where Self == RealProcessesTrait {
    static var realProcesses: Self { Self() }
}
