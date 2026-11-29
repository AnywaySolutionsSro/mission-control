import Foundation
import MCProtocol
import Testing
@testable import MCHost

private extension StreamRecorder {
    func lifecycle(of id: String) -> SessionLifecycleState? {
        messages.reversed().lazy.compactMap { message -> SessionLifecycleState? in
            if case .sessionLifecycle(let state) = message, state.sessionId == id { return state }
            return nil
        }.first
    }

    func loggedIn(_ agent: AgentKind) -> Bool? {
        messages.reversed().lazy.compactMap { message -> [AgentStatus]? in
            if case .agentInventory(let statuses) = message { return statuses }
            return nil
        }.first?.first { $0.agent == agent }?.loggedIn
    }
}

@Suite struct LifecycleDetectionTests {
    @Test func otherStopFailuresAreNotSignIns() async throws {
        try await withLifecycle { h in
            try await h.addSession()
            let recorder = await h.subscribe()
            for payload: JSONValue in [.object(["error": .string("rate_limit")]), .object([:])] {
                _ = await h.engine.handleHook(HookEnvelope(kind: .stopFailure, sessionId: Fake.claudeId, requestId: UUID(), payload: payload))
            }
            _ = await h.engine.handleHook(HookEnvelope(
                kind: .stopFailure, sessionId: "unknown", requestId: UUID(), payload: .object(["error": .string("authentication_failed")])))
            try await Task.sleep(for: .milliseconds(20))
            #expect(recorder.lifecycle(of: Fake.claudeId) == nil)
        }
    }

    @Test func pollingFlagsAndClearsSignInPerAgent() async throws {
        try await withLifecycle { h in
            try await h.addSession()
            try await h.addSession(id: "c", agent: .codex)
            let recorder = await h.subscribe()
            h.cli.answer([Fake.claude, "auth", "status", "--json"], .ok(#"{"loggedIn":false}"#, status: 1))
            h.cli.answer([h.codex, "login", "status"], .ok(status: 1))
            await h.engine.lifecycleTick()
            #expect(await recorder.waitFor { _ in recorder.lifecycle(of: Fake.claudeId)?.needsLogin == true })
            #expect(await eventually { recorder.lifecycle(of: "c")?.needsLogin == true })
            #expect(await eventually { recorder.loggedIn(.claude) == false && recorder.loggedIn(.codex) == false })
            // Within the interval nothing is probed again.
            let probes = h.cli.calls.count
            await h.engine.lifecycleTick()
            #expect(h.cli.calls.count == probes)
            // The next probe finds Claude signed in again (after another app's login).
            h.clock.advance(by: 61)
            LifecycleHarness.answerHealthy(h.cli, codex: h.codex)
            await h.engine.lifecycleTick()
            #expect(await eventually { recorder.lifecycle(of: Fake.claudeId)?.needsLogin == false })
            #expect(await eventually { recorder.lifecycle(of: "c")?.needsLogin == false })
        }
    }

    @Test func aNewClientHearsTheLiveSessionsStates() async throws {
        try await withLifecycle { h in
            try await h.addSession()
            try await h.addSession(id: "gone")
            await h.engine.announceLifecycle(of: [Fake.claudeId, "gone"])
            try h.store.removeSession(id: "gone")
            let greeting = await h.engine.lifecycleGreeting()
            #expect(greeting.count == 1)
            #expect(greeting.first == .sessionLifecycle(SessionLifecycleState(
                sessionId: Fake.claudeId, needsLogin: false, model: nil, effort: nil, restartAvailable: false, busy: false)))
        }
    }
}

@Suite struct LifecycleUpdateTests {
    /// Z0 I-4: an update replaces the program every session runs, so a laptop needs a proof
    /// bound to the agent; the Studio's own window needs none.
    @Test func aRemoteUpdateNeedsPresence() async throws {
        try await withLifecycle { h in
            let key = LaptopKey()
            let laptop = ClientOutbox()
            laptop.setPresence(.remote(key: key.raw))
            #expect(await h.engine.handle(.updateAgent(agent: .codex), client: laptop) == [.error(PresenceGate.Refusal.missing.message)])
            let claudes = try key.proof(.updateAgent(agent: .claude), at: h.clock.now)
            #expect(await h.engine.handle(.updateAgent(agent: .codex, proof: claudes), client: laptop)
                == [.error(PresenceGate.Refusal.invalid.message)])
            // A suggestion's update is bound to its facts: a proof without them does not fit.
            let plain = try key.proof(.updateAgent(agent: .codex), at: h.clock.now.addingTimeInterval(-1))
            #expect(await h.engine.handle(.updateAgent(agent: .codex, facts: "0.172.1->0.172.3", proof: plain), client: laptop)
                == [.error(PresenceGate.Refusal.invalid.message)])
            #expect(h.updater.calls.isEmpty)
            let proof = try key.proof(.updateAgent(agent: .codex), at: h.clock.now)
            #expect(await h.engine.handle(.updateAgent(agent: .codex, proof: proof), client: laptop).isEmpty)
            #expect(!h.updater.calls.isEmpty)
            #expect(PresenceStatement.updateAgent(agent: .codex).message(signedAt: Date(timeIntervalSince1970: 5))
                == Data("mc-presence-1|agent-update|codex|5".utf8))
        }
    }

    @Test func refusals() async throws {
        try await withLifecycle { h in
            #expect(await h.engine.handle(.updateAgent(agent: .unknown)) == [.error("unknown agent")])
            let recorder = await h.subscribe()
            try await h.addSession(id: "c", agent: .codex, status: .working)
            #expect(await h.engine.handle(.updateAgent(agent: .codex)).isEmpty)
            #expect(await recorder.waitForMessage {
                $0 == .agentUpdate(agent: .codex, phase: .failed, message: "1 Codex session(s) are working; update once they are idle.")
            })
            #expect(h.updater.calls.isEmpty)
        }
    }

    @Test func codexNotInstalledCannotUpdate() async throws {
        try await withLifecycle(codexInstalled: false) { h in
            let recorder = await h.subscribe()
            #expect(await h.engine.handle(.updateAgent(agent: .codex)).isEmpty)
            #expect(await recorder.waitForMessage { $0 == .agentUpdate(agent: .codex, phase: .failed, message: "Codex is not installed.") })
        }
    }

    @Test func anUpdatedCodexThatDoesNotAnswerNamesNoVersion() async throws {
        let cli = SharedCLI()
        try await withLifecycle(updateRunner: ActionRunner { cli.value?.answer([cli.codex, "--version"], .ok(status: 1)) }) { h in
            cli.set(h.cli, codex: h.codex)
            let recorder = await h.subscribe()
            _ = await h.engine.handle(.updateAgent(agent: .codex))
            #expect(await recorder.waitForMessage { $0 == .agentUpdate(
                agent: .codex, phase: .succeeded, message: "Codex the new version; restarted 0 running session(s).") })
        }
    }

    @Test func aFailedCodexUpdateReportsItsOutputTail() async throws {
        try await withLifecycle { h in
            let recorder = await h.subscribe()
            h.updater.answer([h.codex, "update"], .ok(status: 1, stderr: "curl: \u{1B}[31m(6) Could not resolve host"))
            _ = await h.engine.handle(.updateAgent(agent: .codex))
            #expect(await recorder.waitForMessage { $0 == .agentUpdate(agent: .codex, phase: .failed, message: "curl: (6) Could not resolve host") })
            h.updater.fail([h.codex, "update"])
            _ = await h.engine.handle(.updateAgent(agent: .codex))
            #expect(await recorder.waitForMessage { $0 == .agentUpdate(agent: .codex, phase: .failed, message: "The update did not finish.") })
        }
    }

    @Test func failureMessagesAreBounded() {
        #expect(HostEngine.updateFailure(.ok(status: 1)) == "The update failed.")
        #expect(HostEngine.updateFailure(.ok("out", status: 1)) == "out")
        #expect(HostEngine.updateFailure(.ok(String(repeating: "x", count: 5_000), status: 1)).count == HostEngine.maxUpdateMessage)
    }

    @Test func oneUpdateAtATime() async throws {
        let gate = GateRunner()
        try await withLifecycle(updateRunner: gate) { h in
            _ = await h.engine.handle(.listAgents)
            async let first = h.engine.handle(.updateAgent(agent: .codex))
            #expect(await eventually { gate.calls == 1 })
            #expect(await h.engine.handle(.updateAgent(agent: .codex)) == [.error("update already running")])
            gate.open()
            #expect(await first.isEmpty)
        }
    }

    @Test func aClaudeThatIsNotThereNamesNoVersion() async throws {
        try await withLifecycle { h in
            let recorder = await h.subscribe()
            h.cli.answer([Fake.claude, "--version"], .ok(status: 1))
            _ = await h.engine.handle(.updateAgent(agent: .claude))
            #expect(await recorder.waitForMessage { $0 == .agentUpdate(
                agent: .claude, phase: .succeeded, message: "Restarted 0 session(s) on the installed version.") })
        }
    }
}

/// Hands a harness's CLI fake to a runner created before the harness.
private final class SharedCLI: @unchecked Sendable {
    private let lock = NSLock()
    private var runner: CLIRunner?
    private var path = ""

    var value: CLIRunner? { lock.withLock { runner } }
    var codex: String { lock.withLock { path } }

    func set(_ runner: CLIRunner, codex: String) {
        lock.withLock {
            self.runner = runner
            path = codex
        }
    }
}
