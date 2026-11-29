import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// Spec §7a row 7: the agent is logged out. Every session of that agent says "Login
/// required"; once the agent is signed in again they continue, without a restart.
@Suite(.timeLimit(.minutes(1))) struct LogoutTests {
    @Test func aLogoutFlagsEverySessionOfThatAgentAndClearsAfterSignIn() async throws {
        let stubs = StubDrivers((0..<2).map { _ in StubAgent() })
        let h = try LifecycleHarness(drivers: stubs.drivers)
        defer { h.cleanup() }
        let lifecycle = try #require(await h.engine.lifecycle)
        await h.engine.refreshInventory(lifecycle)
        let id = try await start(h, .claude)
        let other = try await start(h, .claude)
        let codex = try await h.addSession(id: "0f8e2c1a-6b1d-4c4e-9a37-5d2f1e8b7c91", agent: .codex).id
        await h.engine.announceLifecycle(of: [codex])
        let launchesBefore = stubs.launched.count

        // The CLI says its sign-in ended; the inventory still thinks it is signed in.
        stubs.launched[0].emit(.notice(.authRequired))
        #expect(await eventually { await h.engine.lifecycleState(id)?.needsLogin == true })
        #expect(await h.engine.lifecycleState(other)?.needsLogin == true)
        #expect(await h.engine.lifecycleState(codex)?.needsLogin == false)

        // The user signs in (in a terminal, or from the banner): the next probe clears it.
        await h.engine.refreshInventory(lifecycle)
        #expect(await h.engine.lifecycleState(id)?.needsLogin == false)
        #expect(await h.engine.lifecycleState(other)?.needsLogin == false)

        // Same process: nothing restarts, and the message reaches the agent that runs.
        #expect(await h.engine.handle(.sendText(sessionId: id, text: "continue")).allSatisfy { !$0.isError })
        #expect(await eventually { stubs.launched[0].calls.sends == ["continue"] })
        #expect(stubs.launched.count == launchesBefore)
    }

    @Test func aProbeThatStillFindsTheAgentSignedOutKeepsTheFlag() async throws {
        let stubs = StubDrivers([StubAgent()])
        let h = try LifecycleHarness(drivers: stubs.drivers)
        defer { h.cleanup() }
        let lifecycle = try #require(await h.engine.lifecycle)
        await h.engine.refreshInventory(lifecycle)
        let id = try await start(h, .claude)
        h.cli.answer([Fake.claude, "auth", "status", "--json"], .ok(#"{"loggedIn":false}"#))
        stubs.launched[0].emit(.notice(.authRequired))
        #expect(await eventually { await h.engine.lifecycleState(id)?.needsLogin == true })
        await h.engine.refreshInventory(lifecycle)
        #expect(await h.engine.lifecycleState(id)?.needsLogin == true)
    }

    private func start(_ h: LifecycleHarness, _ agent: AgentKind) async throws -> String {
        let before = Set(try h.store.sessions().map(\.id))
        let reply = await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: nil, permissionMode: .rules, agent: agent))
        #expect(reply == [])
        let id = try #require(try h.store.sessions().first { !before.contains($0.id) }?.id)
        #expect(await eventually { await h.engine.liveSessionIds.contains(id) })
        return id
    }
}

extension HostEngine {
    /// What clients were last told of the session's lifecycle.
    func lifecycleState(_ sessionId: String) -> SessionLifecycleState? {
        lifecycleRuntime.sessions[sessionId]
    }
}

extension ServerMessage {
    var isError: Bool {
        if case .error = self { true } else { false }
    }
}
