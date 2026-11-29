import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The app's runtime builds real drivers over real transports. Nothing here starts one: a
/// driver that is only made runs no process.
@Suite struct AgentRuntimeLiveTests {
    private let folder = URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("mc-live-" + UUID().uuidString.prefix(8))

    private func spec(_ agent: AgentKind, model: String? = nil) -> AgentLaunchSpec {
        AgentLaunchSpec(
            sessionId: DriveScripts.sessionId(1), agent: agent, executable: URL(fileURLWithPath: "/nonexistent-mc/bin/agent"),
            workingDirectory: folder, conversation: .new(id: DriveScripts.sessionId(1)), mode: .rules, model: model, effort: nil,
            extraDirectories: [], folderTrusted: true, environment: ["HOME": folder.path])
    }

    @Test func eachAgentGetsItsOwnDriverAndAnUnknownOneGetsNone() async throws {
        let lines = DriveLog()
        let runtime = AgentRuntime.live(log: lines.sink)
        for launch in [spec(.claude), spec(.codex), spec(.unknown), spec(.claude, model: "--dangerous")] {
            HomeGuard.assertIsolated(launch)
        }
        #expect(runtime.makeSession(spec(.claude), runtime.makeTransport) is ClaudeSession)
        #expect(runtime.makeSession(spec(.codex), runtime.makeTransport) is CodexSession)
        #expect(runtime.makeSession(spec(.unknown), runtime.makeTransport) == nil)
        // A value that could read as an option makes no session, and is not logged.
        #expect(runtime.makeSession(spec(.claude, model: "--dangerous"), runtime.makeTransport) == nil)
        #expect(lines.all == ["host: session \(DriveScripts.sessionId(1)) has an unsafe launch value (launch failed)"])
        // The clock moves: drivers measure their deadlines on it.
        #expect(abs(runtime.clock().timeIntervalSinceNow) < 60)
    }

    @Test func theRuntimeOfAnEngineBuiltWithoutOneRunsNothing() async throws {
        let runtime = AgentRuntime.unavailable
        #expect(runtime.makeSession(spec(.claude), runtime.makeTransport) == nil)
        let transport = runtime.makeTransport(TransportSpec(
            executable: URL(fileURLWithPath: "/nonexistent-mc/bin/agent"), arguments: [], environment: [:], workingDirectory: folder))
        #expect(throws: TransportFailure.notRunning) { _ = try transport.start() }
        await #expect(throws: TransportFailure.notRunning) { try await transport.write(Data()) }
        await transport.closeInput()
        #expect(await transport.identity() == nil)
        #expect(await transport.stop(grace: .zero) == NoTransport.exit)
        #expect(abs(runtime.clock().timeIntervalSinceNow) < 60)
    }
}
