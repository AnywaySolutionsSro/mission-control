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
        // Signed out again, then a turn completes: the inventory hears it is signed in.
        stubs.launched[1].emit(.notice(.authRequired))
        #expect(await eventually { await lifecycle.inventory.probe(.claude)?.loggedIn == false })
        stubs.launched[1].emit(.turnEnded(TurnEnd(outcome: .completed, startedByAgent: false)))
        #expect(await eventually { await lifecycle.inventory.probe(.claude)?.loggedIn == true })
        #expect(await h.engine.lifecycleState(id)?.needsLogin == false)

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

    /// A probe that was under way when the agent said it was signed out does not undo that.
    @Test func aProbeInFlightDoesNotOverwriteANewerSignOut() async throws {
        let runner = HeldAuthRunner()
        let inventory = AgentInventory(
            runner: runner, environment: AgentInventory.Environment(home: "/nonexistent-octopod-home", isExecutable: { $0 == Fake.claude }),
            configured: [.claude: Fake.claude])
        await inventory.refresh()
        #expect(await inventory.probe(.claude)?.loggedIn == true)
        runner.hold()
        let probing = Task { await inventory.refreshClaudeAuth() }
        #expect(await eventually { runner.isHolding })
        await inventory.setLoggedIn(.claude, false)
        runner.release()
        #expect(await probing.value == false)
        #expect(await inventory.probe(.claude)?.loggedIn == false)
        // With nothing told meanwhile, the probe's answer stands.
        #expect(await inventory.refreshClaudeAuth() == true)
    }

    private func start(_ h: LifecycleHarness, _ agent: AgentKind) async throws -> String {
        let before = Set(try h.store.sessions().map(\.id))
        let reply = await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: nil, permissionMode: .rules, agent: agent))
        #expect(reply.isStarted)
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

/// Answers Claude's version and sign-in; `hold()` makes the next sign-in question wait.
final class HeldAuthRunner: ProcessRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: CheckedContinuation<Void, Never>?
    private var held = false

    var isHolding: Bool { lock.withLock { waiting != nil } }
    func hold() { lock.withLock { held = true } }
    func release() { lock.withLock { () -> CheckedContinuation<Void, Never>? in defer { waiting = nil }; return waiting }?.resume() }

    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        if args == ["--version"] { return .ok("2.1.332 (Claude Code)\n") }
        if lock.withLock({ defer { held = false }; return held }) {
            await withCheckedContinuation { continuation in lock.withLock { waiting = continuation } }
        }
        return .ok(#"{"loggedIn":true}"#)
    }
}
