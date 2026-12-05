import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// ZF1 (Z0 I-3): a presence check that cannot read the store refuses a laptop's request; it
/// never reads the failure as "no proof needed".
@Suite(.timeLimit(.minutes(1))) struct PresenceStoreTests {
    private func remote(_ key: LaptopKey?, features: Set<ClientFeature> = ClientFeature.current) -> ClientOutbox {
        let outbox = ClientOutbox()
        outbox.setFeatures(features)
        outbox.setPresence(.remote(key: key?.raw))
        return outbox
    }

    @Test func anApprovalWhoseRecordCannotBeReadIsRefusedToALaptop() async throws {
        let h = try EngineHarness(agents: StubPool())
        defer { h.cleanup() }
        let (agent, record) = try await pendingRequest(h, request: Asked.bash("git push origin main", id: "r"))
        let approve = ClientMessage.decide(id: record.id, verdict: .allow, message: nil)
        try h.store.rawDatabase.execute("ALTER TABLE decisions RENAME TO gone")
        #expect(await h.engine.presenceRefusal(approve, client: remote(LaptopKey())) == .error(HostErrorText.storeFailure))
        // The Studio's own window needs no proof: the decision itself reads the store.
        #expect(await h.engine.presenceRefusal(approve, client: ClientOutbox()) == nil)
        #expect(await h.engine.presenceRefusal(approve, client: nil) == nil)
        try h.store.rawDatabase.execute("ALTER TABLE gone RENAME TO decisions")
        // Read again, it is escalated: a proof is asked as always.
        #expect(await h.engine.presenceRefusal(approve, client: remote(LaptopKey())) == .error(PresenceGate.Refusal.missing.message))
        #expect(await h.engine.handle(.decide(id: record.id, verdict: .deny, message: nil), client: remote(nil)) == [])
        #expect(await agent.value.verdict == .deny)
    }

    @Test func aClientThatCannotShowNotesCannotApproveWhenTheStoreCannotSayIfThereAreAny() async throws {
        let h = try EngineHarness(agents: StubPool())
        defer { h.cleanup() }
        let (agent, record) = try await pendingRequest(h, request: Asked.bash("npm test unit", id: "n"))
        #expect(record.notes.isEmpty)
        let approve = ClientMessage.decide(id: record.id, verdict: .allow, message: nil)
        let old = ClientOutbox()
        try h.store.rawDatabase.execute("ALTER TABLE decisions RENAME TO gone")
        #expect(await h.engine.notesRefusal(approve, client: old) == .error(HostErrorText.storeFailure))
        // A client that draws notes is not asked about them.
        old.setFeatures([.notesCards])
        #expect(await h.engine.notesRefusal(approve, client: old) == nil)
        try h.store.rawDatabase.execute("ALTER TABLE gone RENAME TO decisions")
        old.setFeatures([])
        #expect(await h.engine.notesRefusal(approve, client: old) == nil)
        #expect(await h.engine.handle(approve, client: old) == [])
        #expect(await agent.value.verdict == .allow)
    }

    @Test func aReturnFromATerminalIsRefusedToALaptopWhenTheStoreCannotSayWhereTheSessionIs() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        let session = try await t.started()
        #expect(await t.open(session.id) == [])
        try t.h.store.rawDatabase.execute("ALTER TABLE sessions RENAME TO gone")
        let refused = await t.engine.handle(.returnFromTerminal(sessionId: session.id), client: remote(LaptopKey()))
        #expect(refused == [HostEngine.handoffError(.store)])
        // The Studio's own window is not asked for a proof; the hand-off reads the store itself.
        #expect(await t.engine.handle(.returnFromTerminal(sessionId: session.id), client: ClientOutbox()) != [])
        try t.h.store.rawDatabase.execute("ALTER TABLE gone RENAME TO sessions")
        // Nothing was closed: the terminal's agent still runs, and a proof is asked now.
        #expect(t.tmux.windows == [session.name])
        #expect(t.drive(session.id) == .terminal)
        let required: [ServerMessage] = [.failure(HostError(.presenceRequired, message: PresenceGate.Refusal.missing.message))]
        #expect(await t.engine.handle(.returnFromTerminal(sessionId: session.id), client: remote(LaptopKey())) == required)
    }
}

/// ZF1 (Z0 M-6): a used proof stays used after the host restarts, until it expires.
@Suite(.timeLimit(.minutes(1))) struct SpentPresenceTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func aProofUsedBeforeARestartIsRefusedAfterIt() throws {
        let store = try Store(path: ":memory:")
        let laptop = LaptopKey()
        let connection = ConnectionPresence.remote(key: laptop.raw)
        let statement = PresenceStatement.trust(sessionId: "s-1")
        let proof = try laptop.proof(statement, at: Self.now)
        var before = PresenceGate.kept(in: store)
        #expect(before.check(proof, for: statement, from: connection, now: Self.now) == nil)
        // A new host: nothing in memory, the store remembers.
        var after = PresenceGate.kept(in: store)
        #expect(after.check(proof, for: statement, from: connection, now: Self.now.addingTimeInterval(1)) == .replayed)
        #expect(after.check(try laptop.proof(statement, at: Self.now), for: statement, from: connection, now: Self.now) == .replayed)
        // A fresh proof for the same request is a new one.
        let fresh = try laptop.proof(statement, at: Self.now.addingTimeInterval(2))
        #expect(after.check(fresh, for: statement, from: connection, now: Self.now.addingTimeInterval(2)) == nil)
    }

    @Test func theStoreForgetsExpiredProofsAndCapsWhatItKeeps() throws {
        let store = try Store(path: ":memory:")
        func count() throws -> Int64 { try store.rawDatabase.query("SELECT COUNT(*) FROM spent_presence") { $0.int(0) }.first ?? -1 }
        let window = PresenceGate.maxAge + PresenceGate.maxSkew
        #expect(try store.spendPresence(Data("a".utf8), signedAt: Self.now, forgetBefore: Self.now.addingTimeInterval(-window), limit: 2))
        #expect(try !store.spendPresence(Data("a".utf8), signedAt: Self.now, forgetBefore: Self.now.addingTimeInterval(-window), limit: 2))
        #expect(try store.spendPresence(Data("b".utf8), signedAt: Self.now, forgetBefore: Self.now.addingTimeInterval(-window), limit: 2))
        // Full: refused until old entries age out.
        #expect(try !store.spendPresence(Data("c".utf8), signedAt: Self.now, forgetBefore: Self.now.addingTimeInterval(-window), limit: 2))
        #expect(try count() == 2)
        let later = Self.now.addingTimeInterval(window + 1)
        #expect(try store.spendPresence(Data("c".utf8), signedAt: later, forgetBefore: later.addingTimeInterval(-window), limit: 2))
        #expect(try count() == 1)
    }

    @Test func aProofTheStoreCannotRecordIsRefused() throws {
        let store = try Store(path: ":memory:")
        let laptop = LaptopKey()
        let statement = PresenceStatement.updateAgent(agent: .codex)
        try store.rawDatabase.execute("ALTER TABLE spent_presence RENAME TO gone")
        var gate = PresenceGate.kept(in: store)
        let proof = try laptop.proof(statement, at: Self.now)
        #expect(gate.check(proof, for: statement, from: .remote(key: laptop.raw), now: Self.now) == .unrecorded)
        #expect(PresenceGate.Refusal.unrecorded.message == "Not done: the Studio could not record the confirmation. Try again.")
        // It was not taken as used: once the store records it, it is accepted.
        try store.rawDatabase.execute("ALTER TABLE gone RENAME TO spent_presence")
        #expect(gate.check(proof, for: statement, from: .remote(key: laptop.raw), now: Self.now) == nil)
    }

    @Test func aRestartedHostRefusesAProofItsPredecessorTook() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        let laptop = LaptopKey()
        let client = ClientOutbox()
        client.setPresence(.remote(key: laptop.raw))
        let proof = try laptop.proof(.setMode(sessionId: id, mode: .acceptEdits), at: rig.clock.now)
        let widen = ClientMessage.setSessionMode(sessionId: id, mode: .acceptEdits, proof: proof)
        #expect(await first.engine.handle(widen, client: client) == [])
        #expect(await first.engine.handle(.setSessionMode(sessionId: id, mode: .rules), client: client) == [])
        let second = try await rig.host()
        #expect(await second.engine.handle(widen, client: client) != [])
        #expect(try rig.store.sessions().first { $0.id == id }?.permissionMode == .rules)
    }
}

/// S10 review: resuming a session whose mode asks less than `rules` needs the user, as
/// starting one in that mode does.
@Suite(.timeLimit(.minutes(1))) struct ResumePresenceTests {
    @Test func aLaptopResumesASessionThatDoesNotAskOnlyWithAProof() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let host = try await rig.host()
        let id = try await rig.startSession(on: host)
        _ = await host.engine.stopAgent(of: id)
        let stored = try #require(try rig.store.sessions().first { $0.id == id })
        try rig.store.upsert(stored.with(permissionMode: .acceptEdits).with(status: .interrupted, lastActivity: rig.clock.now))
        let key = LaptopKey()
        let laptop = ClientOutbox()
        laptop.setPresence(.remote(key: key.raw))
        let launches = rig.agents.all.count
        #expect(await host.engine.handle(.resumeSession(sessionId: id), client: laptop) == [.error(PresenceGate.Refusal.missing.message)])
        let narrower = try key.proof(.resume(sessionId: id, mode: .rules), at: rig.clock.now)
        #expect(await host.engine.handle(.resumeSession(sessionId: id, proof: narrower), client: laptop)
            == [.error(PresenceGate.Refusal.invalid.message)])
        #expect(rig.agents.all.count == launches)
        // A store that cannot say the session's mode refuses a laptop.
        try rig.store.rawDatabase.execute("ALTER TABLE sessions RENAME TO gone")
        #expect(await host.engine.presenceRefusal(.resumeSession(sessionId: id), client: laptop) == .error(HostErrorText.storeFailure))
        try rig.store.rawDatabase.execute("ALTER TABLE gone RENAME TO sessions")
        let proof = try key.proof(.resume(sessionId: id, mode: .acceptEdits), at: rig.clock.now)
        #expect(await host.engine.handle(.resumeSession(sessionId: id, proof: proof), client: laptop) == [])
        #expect(rig.agents.all.count == launches + 1)
        #expect(PresenceStatement.resume(sessionId: "s", mode: .bypass).message(signedAt: Date(timeIntervalSince1970: 5))
            == Data("mc-presence-1|resume|bypass|\(PresenceStatement.hash("s"))|5".utf8))
    }

    @Test func aSessionInRulesOrPlanOrNoneAtAllNeedsNoProof() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let host = try await rig.host()
        let id = try await rig.startSession(on: host)
        let laptop = ClientOutbox()
        laptop.setPresence(.remote(key: LaptopKey().raw))
        #expect(try await host.engine.presenceStatement(for: .resumeSession(sessionId: id)) == nil)
        let stored = try #require(try rig.store.sessions().first { $0.id == id })
        try rig.store.upsert(stored.with(permissionMode: .plan))
        #expect(try await host.engine.presenceStatement(for: .resumeSession(sessionId: id)) == nil)
        #expect(try await host.engine.presenceStatement(for: .resumeSession(sessionId: "nobody")) == nil)
        #expect(await host.engine.presenceRefusal(.resumeSession(sessionId: id), client: laptop) == nil)
    }

    @Test func anUpdateProofIsBoundToTheFactsItCarries() throws {
        let plain = PresenceStatement.updateAgent(agent: .codex).message(signedAt: Date(timeIntervalSince1970: 5))
        let facts = PresenceStatement.updateAgent(agent: .codex, facts: "0.99.0 → 1.0.0").message(signedAt: Date(timeIntervalSince1970: 5))
        #expect(plain == Data("mc-presence-1|agent-update|codex|5".utf8))
        #expect(facts == Data("mc-presence-1|agent-update|codex|\(PresenceStatement.hash("0.99.0 → 1.0.0"))|5".utf8))
    }
}

/// Z0 review (ruling on Minor 1): a laptop's input that would wake a cold session in a wide
/// mode needs the `resume` proof, once per cold start.
@Suite(.timeLimit(.minutes(1))) struct WakePresenceTests {
    private func coldWideSession(_ rig: DurableRig) async throws -> (DurableRig.Host, String) {
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        let host = try await rig.host()
        let stored = try #require(try rig.store.sessions().first { $0.id == id })
        try rig.store.upsert(stored.with(permissionMode: .bypass))
        return (host, id)
    }

    @Test func aLaptopsMessageWakesAWideSessionOnlyWithAProofOnce() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let (host, id) = try await coldWideSession(rig)
        let key = LaptopKey()
        let laptop = ClientOutbox()
        laptop.setPresence(.remote(key: key.raw))
        let required: [ServerMessage] = [.failure(HostError(.presenceRequired, message: PresenceGate.Refusal.missing.message))]
        let launches = rig.agents.all.count
        #expect(await host.engine.handle(.sendText(sessionId: id, text: "go on"), client: laptop) == required)
        #expect(await host.engine.handle(.runCommand(sessionId: id, command: .memoryFiles), client: laptop) == required)
        #expect(rig.agents.all.count == launches)
        #expect(await host.engine.handle(.wakeSession(sessionId: id), client: laptop) == [.error(PresenceGate.Refusal.missing.message)])
        let proof = try key.proof(.resume(sessionId: id, mode: .bypass), at: rig.clock.now)
        #expect(await host.engine.handle(.wakeSession(sessionId: id, proof: proof), client: laptop) == [])
        #expect(rig.agents.all.count == launches + 1)
        // Awake: no more proofs for its input; and a second wake changes nothing.
        #expect(await host.engine.wakeRefusal(.sendText(sessionId: id, text: "more"), client: laptop) == nil)
        #expect(await host.engine.handle(.wakeSession(sessionId: id), client: ClientOutbox()) == [])
        #expect(rig.agents.all.count == launches + 1)
    }

    @Test func onlyAColdWideSessionFromALaptopAsks() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let (host, id) = try await coldWideSession(rig)
        let laptop = ClientOutbox()
        laptop.setPresence(.remote(key: LaptopKey().raw))
        let text = ClientMessage.sendText(sessionId: id, text: "go on")
        // The Studio's own window, other messages, unknown sessions: no question.
        #expect(await host.engine.wakeRefusal(text, client: ClientOutbox()) == nil)
        #expect(await host.engine.wakeRefusal(text, client: nil) == nil)
        #expect(await host.engine.wakeRefusal(.interrupt(sessionId: id), client: laptop) == nil)
        #expect(await host.engine.wakeRefusal(.sendText(sessionId: "nobody", text: "x"), client: laptop) == nil)
        // A command with a proof of its own is covered by it.
        #expect(await host.engine.wakeRefusal(.runCommand(sessionId: id, command: .mcpToggle(server: "s", enabled: true)), client: laptop) == nil)
        // A session in rules mode wakes by itself.
        let stored = try #require(try rig.store.sessions().first { $0.id == id })
        try rig.store.upsert(stored.with(permissionMode: .rules))
        #expect(await host.engine.wakeRefusal(text, client: laptop) == nil)
        // A store that cannot say is a refusal.
        try rig.store.rawDatabase.execute("ALTER TABLE sessions RENAME TO gone")
        #expect(await host.engine.wakeRefusal(text, client: laptop) == .error(HostErrorText.storeFailure))
    }
}

/// ZF1 re-review: a restart of a cold wide-mode session is a wake too.
@Suite(.timeLimit(.minutes(1))) struct WakeRestartTests {
    @Test func aLaptopsRestartOfAnInterruptedBypassSessionStartsNothingWithoutAProof() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        let host = try await rig.host()
        let stored = try #require(try rig.store.sessions().first { $0.id == id })
        try rig.store.upsert(stored.with(permissionMode: .bypass).with(status: .interrupted, lastActivity: rig.clock.now))
        let laptop = ClientOutbox()
        laptop.setPresence(.remote(key: LaptopKey().raw))
        let launches = rig.agents.all.count
        #expect(await host.engine.handle(.restartSession(sessionId: id), client: laptop)
            == [.failure(HostError(.presenceRequired, message: PresenceGate.Refusal.missing.message))])
        #expect(rig.agents.all.count == launches)
        #expect(rig.brokers.transports.count == launches)
    }
}
