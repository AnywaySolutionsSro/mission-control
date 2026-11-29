import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// Switching a session's permission mode over the drivers (spec §4.4, R3 as amended in §13).
@Suite(.timeLimit(.minutes(1))) struct ModeSwitchEngineTests {
    private func remote(_ key: LaptopKey) -> ClientOutbox {
        let outbox = ClientOutbox()
        outbox.setPresence(.remote(key: key.raw))
        return outbox
    }

    @Test func switchingToBypassNeedsPresenceAndRestartsClaude() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start(prompt: "fix the bug")
        let conversation = try #require(try h.store.launch(sessionId: id)?.conversationId)
        drivers.last?.applyFailures["mode"] = .unsupported("restart required")
        let laptop = LaptopKey()
        let refused = await h.engine.handle(.setSessionMode(sessionId: id, mode: .bypass, proof: nil), client: remote(laptop))
        #expect(refused == [.error(PresenceGate.Refusal.missing.message + " (session \(id))")])
        #expect(drivers.last?.calls.applied.isEmpty == true)
        #expect(try h.session(id)?.permissionMode == .rules)
        // Mid-turn the restart waits for the turn to end: nothing changes.
        #expect(try h.session(id)?.status == .working)
        #expect(await h.engine.handle(.setSessionMode(sessionId: id, mode: .bypass))
            == [.error(HostEngine.notBetweenTurns + " (session \(id))")])
        #expect(drivers.launched.count == 1)
        #expect(try h.session(id)?.permissionMode == .rules)
        try h.store.upsert(try #require(try h.session(id)).with(status: .idle, lastActivity: h.clock.now))
        _ = await h.engine.handle(.setSessionMode(sessionId: id, mode: .bypass))
        #expect(h.recorder.specs.last?.mode == .bypass)
        #expect(h.recorder.specs.last?.conversation == .resume(id: conversation))
        #expect(drivers.launched.count == 2)
        #expect(drivers.launched.first?.calls.stops == 1)
        #expect(try h.session(id)?.permissionMode == .bypass)
    }

    @Test func aLaptopWithAProofSwitchesWithoutARestartWhenTheAgentCan() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        let events = await h.subscribe()
        let laptop = LaptopKey()
        let proof = try laptop.proof(.setMode(sessionId: id, mode: .acceptEdits), at: h.clock.now)
        #expect(await h.engine.handle(.setSessionMode(sessionId: id, mode: .acceptEdits, proof: proof), client: remote(laptop)).isEmpty)
        #expect(drivers.last?.calls.applied == [.mode(.acceptEdits)])
        #expect(drivers.launched.count == 1)
        #expect(await events.waitFor { $0.contains { $0.updatedSession?.permissionMode == .acceptEdits } })
        events.cancel()
    }

    @Test func aNarrowerModeNeedsNoProof() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start(mode: .acceptEdits)
        let laptop = LaptopKey()
        for mode in [PermissionMode.rules, .plan] {
            #expect(await h.engine.handle(.setSessionMode(sessionId: id, mode: mode), client: remote(laptop)).isEmpty)
        }
        #expect(drivers.last?.calls.applied == [.mode(.rules), .mode(.plan)])
        // Back up to rules is wider than plan: it needs one.
        #expect(await h.engine.handle(.setSessionMode(sessionId: id, mode: .rules), client: remote(laptop))
            == [.error(PresenceGate.Refusal.missing.message + " (session \(id))")])
    }

    @Test func aSessionWithoutAnAgentOnlyStoresTheMode() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        await h.engine.stopAgent(of: id)
        #expect(await h.engine.handle(.setSessionMode(sessionId: id, mode: .plan)).isEmpty)
        #expect(try h.session(id)?.permissionMode == .plan)
        #expect(drivers.launched.count == 1)
        // The same mode again changes nothing.
        #expect(await h.engine.handle(.setSessionMode(sessionId: id, mode: .plan)).isEmpty)
    }

    @Test func aRefusedSwitchNamesTheSessionAndKeepsTheMode() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start(agent: .codex)
        drivers.last?.applyFailures["mode"] = .refused("untrusted folder")
        #expect(await h.engine.handle(.setSessionMode(sessionId: id, mode: .plan))
            == [.error("The agent refused the request. (session \(id))")])
        #expect(try h.session(id)?.permissionMode == .rules)
        // Codex never restarts for bypass: its refusal stands.
        drivers.last?.applyFailures["mode"] = .unsupported("bypass")
        #expect(await h.engine.handle(.setSessionMode(sessionId: id, mode: .bypass))
            == [.error("This agent cannot do that. (session \(id))")])
        #expect(drivers.launched.count == 1)
        try h.store.setDrive(.terminal, sessionId: id)
        #expect(await h.engine.handle(.setSessionMode(sessionId: id, mode: .plan))
            == [.error("this conversation is open in a terminal (session \(id))")])
        #expect(await h.engine.handle(.setSessionMode(sessionId: "nope", mode: .plan)) == [.error("unknown session")])
        try h.store.rawDatabase.execute("DROP TABLE sessions")
        #expect(await h.engine.handle(.setSessionMode(sessionId: id, mode: .plan)) == [.error("store failure (session \(id))")])
    }

    @Test func aSwitchThatCannotBeStoredSaysSo() async throws {
        let (h, _) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        try h.breakUpdates("sessions")
        #expect(await h.engine.handle(.setSessionMode(sessionId: id, mode: .plan)) == [.error("store failure (session \(id))")])
    }

    @Test func aBypassRestartThatFailsKeepsTheMode() async throws {
        let first = ComposeAgent()
        first.applyFailures["mode"] = .unsupported("restart required")
        let (h, _) = try await composeHarness([first])
        defer { h.cleanup() }
        let id = try await h.start()
        // The next launch finds no conversation it may hold.
        try h.store.setConversation("not-a-conversation", sessionId: id)
        #expect(await h.engine.handle(.setSessionMode(sessionId: id, mode: .bypass))
            == [.error("The agent refused the request. (session \(id))")])
        #expect(try h.session(id)?.permissionMode == .rules)
    }

    /// The switch is written onto the session as it is after the agent answered: a status
    /// that changed meanwhile is kept, and a session ended meanwhile is not written back.
    @Test func theSwitchKeepsWhatChangedWhileTheAgentAnswered() async throws {
        let agent = ComposeAgent()
        let (h, _) = try await composeHarness([agent])
        defer { h.cleanup() }
        let id = try await h.start()
        let store = h.store
        let clock = h.clock
        agent.duringApply = {
            if let session = try? store.sessions().first(where: { $0.id == id }) {
                try? store.upsert(session.with(status: .waitingOnMe, lastActivity: clock.now))
            }
        }
        #expect(await h.engine.handle(.setSessionMode(sessionId: id, mode: .plan)).isEmpty)
        #expect(try h.session(id)?.status == .waitingOnMe)
        #expect(try h.session(id)?.permissionMode == .plan)
        agent.duringApply = { try? store.removeSession(id: id) }
        #expect(await h.engine.handle(.setSessionMode(sessionId: id, mode: .rules)).isEmpty)
        #expect(try h.session(id) == nil)
    }

    @Test func oneSwitchAtATimePerSession() async throws {
        let agent = ComposeAgent()
        let (h, _) = try await composeHarness([agent])
        defer { h.cleanup() }
        let id = try await h.start()
        let engine = h.engine
        let second = Mutex<[ServerMessage]?>(nil)
        agent.duringApply = {
            let reply = await engine.handle(.setSessionMode(sessionId: id, mode: .acceptEdits))
            second.withLock { $0 = reply }
        }
        #expect(await h.engine.handle(.setSessionMode(sessionId: id, mode: .plan)).isEmpty)
        #expect(second.withLock { $0 } == [.error(HostEngine.busyReason + " (session \(id))")])
        #expect(try h.session(id)?.permissionMode == .plan)
    }

    /// A store that cannot say the session's mode, or its agent, asks a laptop for a proof.
    @Test func aStoreFailureAsksForProof() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        let laptop = LaptopKey()
        try h.store.rawDatabase.execute("DROP TABLE sessions")
        #expect(await h.engine.handle(.setSessionMode(sessionId: id, mode: .plan), client: remote(laptop))
            == [.error(PresenceGate.Refusal.missing.message + " (session \(id))")])
        #expect(await h.engine.handle(.runCommand(sessionId: id, command: .context), client: remote(laptop))
            == [.error(PresenceGate.Refusal.missing.message)])
        #expect(drivers.last?.calls.performed.isEmpty == true)
        #expect(drivers.last?.calls.applied.isEmpty == true)
    }

    @Test func breadthOrdersTheModes() {
        #expect(PermissionMode.plan.isNarrower(than: .rules))
        #expect(PermissionMode.rules.isNarrower(than: .acceptEdits))
        #expect(PermissionMode.acceptEdits.isNarrower(than: .bypass))
        #expect(!PermissionMode.bypass.isNarrower(than: .plan))
        #expect(!PermissionMode.rules.isNarrower(than: .rules))
    }
}

/// I2 re-review: "for this session" on a card that offered no session scope is allowed once,
/// and the client that asked is told so.
@Suite(.timeLimit(.minutes(1))) struct OnceOnlyScopeTests {
    @Test func aSessionScopeThatWasNotOfferedIsAllowedOnceAndSaysSo() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let record = try await rig.ask(Asked.bash("npm test unit", id: "a", sessionScope: false))
        let reply = await rig.engine.handle(.decide(id: record.id, verdict: .allow, message: nil, scope: .session))
        #expect(reply == [.error(HostEngine.onceOnlyNotice)])
        #expect(await eventually { rig.stub.calls.answers == [.allow(scope: .once, switchMode: nil)] })
        #expect(HostErrorCode(hostText: HostEngine.onceOnlyNotice) == .unsupported)
        #expect(HostEngine.scopeNotice(asked: .once, given: .allow(scope: .once, switchMode: nil)).isEmpty)
        #expect(HostEngine.scopeNotice(asked: .session, given: .allow(scope: .session, switchMode: nil)).isEmpty)
    }
}
