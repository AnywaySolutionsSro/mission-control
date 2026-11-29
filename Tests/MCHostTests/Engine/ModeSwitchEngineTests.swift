import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// Switching a session's permission mode over the drivers (spec §4.4, R3 as amended in §13).
@Suite struct ModeSwitchEngineTests {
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

    @Test func breadthOrdersTheModes() {
        #expect(PermissionMode.plan.isNarrower(than: .rules))
        #expect(PermissionMode.rules.isNarrower(than: .acceptEdits))
        #expect(PermissionMode.acceptEdits.isNarrower(than: .bypass))
        #expect(!PermissionMode.bypass.isNarrower(than: .plan))
        #expect(!PermissionMode.rules.isNarrower(than: .rules))
    }
}
