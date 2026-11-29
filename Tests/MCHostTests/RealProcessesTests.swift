import Foundation
import Testing
@testable import MCHost

/// The tripwire itself. `RealProcesses.$decided` fixes its answer for the task, so these
/// tests do not depend on which other suite happens to be inside `allowing`.
@Suite struct RealProcessesTests {
    @Test func onlyATestRunnerThatDidNotOptInIsRefused() {
        #expect(RealProcesses.refuses(inTestRunner: true, optedInByVariable: false, scopes: 0))
        #expect(!RealProcesses.refuses(inTestRunner: true, optedInByVariable: true, scopes: 0))
        #expect(!RealProcesses.refuses(inTestRunner: true, optedInByVariable: false, scopes: 2))
        // The app itself is never refused.
        #expect(!RealProcesses.refuses(inTestRunner: false, optedInByVariable: false, scopes: 0))
    }

    @Test func aTestRunnerIsKnownByItsNameOrItsEnvironment() {
        #expect(RealProcesses.isTestRunner(processName: "xctest", environment: [:]))
        #expect(RealProcesses.isTestRunner(processName: "swiftpm-testing-helper", environment: [:]))
        #expect(RealProcesses.isTestRunner(processName: "MCHostTests", environment: ["XCTestBundlePath": "/x"]))
        #expect(!RealProcesses.isTestRunner(processName: "Octopod", environment: ["PATH": "/usr/bin"]))
        #expect(!RealProcesses.isTestRunner(processName: "octopod-agentd", environment: [:]))
        // This process is one.
        #expect(RealProcesses.inTestRunner)
    }

    @Test func allowingOpensTheTripwireForItsLength() async {
        await RealProcesses.allowing {
            #expect(!RealProcesses.refused)
        }
        #expect(RealProcesses.optInVariable == "OCTOPOD_TEST_REAL_PROCESSES")
        #expect(!RealProcesses.refusal.isEmpty)
    }

    @Test func aRefusedRunnerStartsNothing() async throws {
        try await RealProcesses.$decided.withValue(true) {
            await #expect(throws: ProcessRunnerError.refusedInTests) {
                _ = try await SystemProcessRunner().run(URL(fileURLWithPath: "/usr/bin/true"), [], stdin: nil)
            }
            // What never launches anything is still answered as before.
            await #expect(throws: ProcessRunnerError.invalidArgument) {
                _ = try await SystemProcessRunner().run(URL(fileURLWithPath: "/usr/bin/true"), ["\u{0}"], stdin: nil)
            }
            let transport = SubprocessTransport(TransportSpec(
                executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["300"], environment: [:],
                workingDirectory: URL(fileURLWithPath: realTemporaryDirectory())))
            #expect(throws: TransportFailure.spawnFailed(errno: EPERM)) { _ = try transport.start() }
            #expect(await transport.identity() == nil)
            // The spawn under it refuses on its own (a check's runner calls it directly), and
            // so does the broker's launcher.
            let spec = TransportSpec(
                executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["300"], environment: [:],
                workingDirectory: URL(fileURLWithPath: realTemporaryDirectory()))
            #expect(throws: TransportFailure.spawnFailed(errno: EPERM)) { _ = try Spawn.process(spec) }
            let request = BrokerLaunchRequest(
                executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["sleep", "300"], environment: [:])
            #expect(await BrokerLauncher.run(request) == .failure(.spawnFailed(errno: EPERM)))
        }
        try await RealProcesses.$decided.withValue(false) {
            let result = try await SystemProcessRunner().run(URL(fileURLWithPath: "/usr/bin/true"), [], stdin: nil)
            #expect(result.status == 0)
        }
    }

    @Test func aRefusedProbeKillsNothing() async throws {
        let transport = SubprocessTransport(TransportSpec(
            executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["300"], environment: [:],
            workingDirectory: URL(fileURLWithPath: realTemporaryDirectory())))
        let stream = try RealProcesses.$decided.withValue(false) { try transport.start() }
        let identity = try #require(await transport.identity())
        let live = OrphanReaper.Probe.live
        RealProcesses.$decided.withValue(true) { live.killGroup(identity.pgid, SIGKILL) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(live.startTime(identity.pid) != nil)
        #expect(await transport.identity() != nil)
        RealProcesses.$decided.withValue(false) { live.killGroup(identity.pgid, SIGKILL) }
        var signal: Int32?
        for await event in stream {
            if case .exited(let exit) = event { signal = exit.signal }
        }
        #expect(signal == SIGKILL)
    }
}
