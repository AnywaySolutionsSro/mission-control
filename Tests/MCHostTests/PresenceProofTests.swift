import CryptoKit
import Foundation
import MCProtocol
import MCSocket
import Testing
@testable import MCHost

/// A laptop's approval key, in software for the tests (the real one is in the Enclave).
struct LaptopKey {
    let key = P256.Signing.PrivateKey()

    var raw: Data { key.publicKey.rawRepresentation }
    var text: String { PresenceKeyText.encode(raw) }

    func proof(_ statement: PresenceStatement, at date: Date) throws -> PresenceProof {
        PresenceProof(signedAt: date, signature: try key.signature(for: statement.message(signedAt: date)).derRepresentation)
    }
}

/// W4-SEC2 (R1 cross-cutting): the host, not the laptop's window, enforces presence. From
/// a connection that came through `mc-relay`, a sensitive request without a fresh proof
/// from that line's approval key is refused, whoever holds the SSH key or the connection.
@Suite(.timeLimit(.minutes(2))) struct PresenceProofTests {
    /// A laptop's connection: a current client, which draws notes.
    private func remote(_ key: LaptopKey?) -> ClientOutbox {
        let outbox = ClientOutbox()
        outbox.setFeatures(ClientFeature.current)
        outbox.setPresence(.remote(key: key?.raw))
        return outbox
    }

    /// A pending decision for `command` (escalated by the rules for `git push`), asked by a
    /// stub agent of a session of its own.
    private func pending(_ h: EngineHarness, _ command: String = "git push origin main") async throws -> (Task<AgentVerdict, Never>, DecisionRecord) {
        try await pendingRequest(h, request: Asked.bash(command, id: UUID().uuidString))
    }

    @Test func aDangerousApprovalFromALaptopNeedsAValidFreshProof() async throws {
        let h = try EngineHarness(agents: StubPool())
        defer { h.cleanup() }
        let laptop = LaptopKey()
        let (task, record) = try await pending(h)
        let client = remote(laptop)
        func approve(_ proof: PresenceProof?) async -> [ServerMessage] {
            await h.engine.handle(.decide(id: record.id, verdict: .allow, message: nil, proof: proof), client: client)
        }
        // A refusal leaves the decision pending, and hands it back to the client that asked.
        let back = ServerMessage.decisionState(record)
        // A copied SSH key or a ridden connection: no proof.
        #expect(await approve(nil) == [.error(PresenceGate.Refusal.missing.message), back])
        // Another key's proof, a proof for another request, an old one, one from the future.
        #expect(await approve(try LaptopKey().proof(.approve(record), at: h.clock.now)) == [.error(PresenceGate.Refusal.invalid.message), back])
        let other = PresenceStatement.approve(id: record.id, detailHash: PresenceStatement.hash("git push origin evil"))
        #expect(await approve(try laptop.proof(other, at: h.clock.now)) == [.error(PresenceGate.Refusal.invalid.message), back])
        let old = h.clock.now.addingTimeInterval(-PresenceGate.maxAge - 1)
        #expect(await approve(try laptop.proof(.approve(record), at: old)) == [.error(PresenceGate.Refusal.stale.message), back])
        let future = h.clock.now.addingTimeInterval(PresenceGate.maxSkew + 1)
        #expect(await approve(try laptop.proof(.approve(record), at: future)) == [.error(PresenceGate.Refusal.stale.message), back])
        #expect(await approve(PresenceProof(signedAt: h.clock.now, signature: Data("junk".utf8))) == [.error(PresenceGate.Refusal.invalid.message), back])
        #expect(try h.store.pendingDecisions().map(\.id) == [record.id])
        // The person confirmed: approved.
        #expect(await approve(try laptop.proof(.approve(record), at: h.clock.now)).isEmpty)
        #expect(await task.value.verdict == .allow)
    }

    @Test func aLaptopWithoutAnEnrolledKeyCannotApproveDangerousRequests() async throws {
        let h = try EngineHarness(agents: StubPool())
        defer { h.cleanup() }
        let (task, record) = try await pending(h)
        let proof = try LaptopKey().proof(.approve(record), at: h.clock.now)
        let replies = await h.engine.handle(.decide(id: record.id, verdict: .allow, message: nil, proof: proof), client: remote(nil))
        #expect(replies == [.error(PresenceGate.Refusal.notEnrolled.message), .decisionState(record)])
        // Deny never needs a proof.
        #expect(await h.engine.handle(.decide(id: record.id, verdict: .deny, message: nil), client: remote(nil)).isEmpty)
        #expect(await task.value.verdict == .deny)
    }

    @Test func ordinaryApprovalsAndTheStudiosOwnWindowNeedNoProof() async throws {
        let h = try EngineHarness(agents: StubPool())
        defer { h.cleanup() }
        // Not covered by the rules: an ordinary approval.
        let (first, ordinary) = try await pending(h, "npm test unit")
        #expect(ordinary.ruleReason == HostEngine.undecidedReason)
        #expect(await h.engine.handle(.decide(id: ordinary.id, verdict: .allow, message: nil), client: remote(LaptopKey())).isEmpty)
        #expect(await first.value.verdict == .allow)
        // A local connection (no relay hello): the account boundary, as before.
        let (second, dangerous) = try await pending(h)
        #expect(await h.engine.handle(.decide(id: dangerous.id, verdict: .allow, message: nil), client: ClientOutbox()).isEmpty)
        #expect(await second.value.verdict == .allow)
        // An unknown decision is the engine's to answer.
        #expect(await h.engine.handle(.decide(id: UUID(), verdict: .allow, message: nil), client: remote(nil)) == [.error("unknown decision")])
    }

    @Test func sessionsThatDoNotAskNeedAProofFromALaptop() async throws {
        let h = try EngineHarness(agents: StubPool())
        defer { h.cleanup() }
        let laptop = LaptopKey()
        let client = remote(laptop)
        for mode in [PermissionMode.bypass, .acceptEdits] {
            let start = ClientMessage.startSession(projectPath: h.projectPath, prompt: nil, permissionMode: mode)
            #expect(await h.engine.handle(start, client: client) == [.error(PresenceGate.Refusal.missing.message)])
            let resume = ClientMessage.resumeConversation(
                projectPath: h.projectPath, agent: .claude, conversationId: UUID().uuidString, permissionMode: mode)
            #expect(await h.engine.handle(resume, client: client) == [.error(PresenceGate.Refusal.missing.message)])
        }
        #expect(try h.store.sessions().isEmpty)
        // The terminal engine's trust answer grants nothing any more: refused with a code,
        // with or without a proof.
        let trust = ClientMessage.answerTrustPrompt(sessionId: "s-1", trust: true)
        #expect(await h.engine.handle(trust, client: client) == [.error(HostEngine.structuredUnavailable)])
        #expect(try await h.engine.presenceStatement(for: trust) == nil)
        // A proof for a bypass session in another project does not start this one.
        let elsewhere = try laptop.proof(
            .start(projectPath: "/elsewhere", mode: .bypass, agent: .claude, prompt: nil, conversationId: nil), at: h.clock.now)
        let wrong = ClientMessage.startSession(projectPath: h.projectPath, prompt: nil, permissionMode: .bypass, proof: elsewhere)
        #expect(await h.engine.handle(wrong, client: client) == [.error(PresenceGate.Refusal.invalid.message)])
        // Proven: the request reaches the engine.
        let proof = try laptop.proof(
            .start(projectPath: h.projectPath, mode: .bypass, agent: .claude, prompt: nil, conversationId: nil), at: h.clock.now)
        let proven = ClientMessage.startSession(projectPath: h.projectPath, prompt: nil, permissionMode: .bypass, proof: proof)
        #expect(await h.engine.handle(proven, client: client) != [.error(PresenceGate.Refusal.invalid.message)])
        // The same proof again is a replay.
        #expect(await h.engine.handle(proven, client: client) == [.error(PresenceGate.Refusal.replayed.message)])
        // Rules mode, an old client's start (no mode) and declining trust need nothing.
        #expect(try await h.engine.presenceStatement(for: .startSession(projectPath: h.projectPath, prompt: nil)) == nil)
        #expect(try await h.engine.presenceStatement(for: .startSession(projectPath: h.projectPath, prompt: nil, permissionMode: .rules)) == nil)
        // Z3 M-8: `plan` lets the agent do less than `rules`. A start or a resume in it needs
        // no proof, as resuming a stored `plan` session does not (one rule on both sides).
        #expect(try await h.engine.presenceStatement(for: .startSession(projectPath: h.projectPath, prompt: nil, permissionMode: .plan)) == nil)
        #expect(try await h.engine.presenceStatement(for: .resumeConversation(
            projectPath: h.projectPath, agent: .claude, conversationId: UUID().uuidString, permissionMode: .plan)) == nil)
        #expect(PermissionMode.allCases.filter(\.runNeedsPresence) == [.acceptEdits, .bypass])
        #expect(try await h.engine.presenceStatement(for: .answerTrustPrompt(sessionId: "s-1", trust: false)) == nil)
        #expect(try await h.engine.presenceStatement(for: .listProjects) == nil)
    }

    /// The proof is for the approval as it is asked: a proof for "once" does not approve
    /// "for this session", and one for another mode or other form values fits nothing.
    @Test func aProofCoversTheScopeTheModeAndTheFormValuesOfItsApproval() async throws {
        let h = try EngineHarness(agents: StubPool())
        defer { h.cleanup() }
        let laptop = LaptopKey()
        let client = remote(laptop)
        func decide(_ record: DecisionRecord, _ proof: PresenceProof, scope: DecisionScope? = nil,
                    form: [String: JSONValue]? = nil, switchMode: PermissionMode? = nil) async -> ServerMessage? {
            await h.engine.handle(
                .decide(id: record.id, verdict: .allow, message: nil, proof: proof, scope: scope, form: form, switchMode: switchMode),
                client: client).first
        }
        let invalid = ServerMessage.error(PresenceGate.Refusal.invalid.message)
        let session = try await h.start()
        // Scope: an allow "for this session" needs a proof even for a request the rules
        // merely do not cover, and the proof names the scope and the rule text it adds.
        let (tool, test) = try await pendingRequest(h, request: Asked.bash("npm test unit", id: "a", sessionScope: true), session: session)
        #expect(test.ruleReason == HostEngine.undecidedReason && test.notes == [Asked.sessionNote])
        let missing = await h.engine.handle(.decide(id: test.id, verdict: .allow, message: nil, scope: .session), client: client).first
        #expect(missing == .error(PresenceGate.Refusal.missing.message))
        #expect(await decide(test, try laptop.proof(.approve(test), at: h.clock.now), scope: .session) == invalid)
        // A proof made for the card without its rule text does not fit either.
        let unnoted = DecisionRecord(
            id: test.id, sessionId: test.sessionId, requestId: test.requestId, toolName: test.toolName, headline: test.headline,
            detail: test.detail, status: .pending, decidedBy: nil, reason: nil, createdAt: test.createdAt, decidedAt: nil)
        #expect(await decide(test, try laptop.proof(.approve(unnoted, scope: .session), at: h.clock.now), scope: .session) == invalid)
        #expect(await decide(test, try laptop.proof(.approve(test, scope: .session), at: h.clock.now), scope: .session) == nil)
        #expect(await tool.value.answer == .allow(scope: .session, switchMode: nil))
        // Allowed once, the same request needs no proof.
        let (once, again) = try await pendingRequest(h, request: Asked.bash("npm test unit", id: "b", sessionScope: true), session: session)
        #expect(await h.engine.handle(.decide(id: again.id, verdict: .allow, message: nil), client: client) == [])
        #expect(await once.value.answer == .allow(scope: .once, switchMode: nil))
        // Mode: the proof names the mode the plan continues in.
        let (planned, plan) = try await pendingRequest(h, request: Asked.plan(), session: session)
        #expect(await decide(plan, try laptop.proof(.approve(plan), at: h.clock.now), switchMode: .acceptEdits) == invalid)
        #expect(await decide(plan, try laptop.proof(.approve(plan, switchMode: .rules), at: h.clock.now), switchMode: .acceptEdits) == invalid)
        #expect(await decide(plan, try laptop.proof(.approve(plan, switchMode: .acceptEdits), at: h.clock.now), switchMode: .acceptEdits) == nil)
        // The plan is allowed; the engine then asks the agent for the mode.
        #expect(await planned.value.answer == .allow(scope: .once, switchMode: nil))
        #expect(h.agents.agent(of: session)?.calls.applied == [.mode(.acceptEdits)])
        // Form values: signed as sent.
        let (filled, form) = try await pendingRequest(h, request: Asked.form(), session: session)
        let values: [String: JSONValue] = ["name": "Ada"]
        #expect(await decide(form, try laptop.proof(.approve(form), at: h.clock.now), form: values) == invalid)
        #expect(await decide(form, try laptop.proof(.approve(form, form: ["name": "Eve"]), at: h.clock.now), form: values) == invalid)
        #expect(await decide(form, try laptop.proof(.approve(form, form: values), at: h.clock.now), form: values) == nil)
        #expect(await filled.value.answer == .form(accepted: true, values: values))
    }

    /// Switching a session to a mode that lets its agent do more without asking needs a
    /// proof from a laptop, for that session and that mode; a narrower mode needs none. A
    /// refusal names the session.
    @Test func wideningASessionsModeFromALaptopNeedsAProof() async throws {
        let h = try EngineHarness(agents: StubPool())
        defer { h.cleanup() }
        try h.addSession(id: "s-1", status: .idle)
        let laptop = LaptopKey()
        let client = remote(laptop)
        func switchTo(_ mode: PermissionMode, _ proof: PresenceProof? = nil) async -> [ServerMessage] {
            await h.engine.handle(.setSessionMode(sessionId: "s-1", mode: mode, proof: proof), client: client)
        }
        let named = { (refusal: PresenceGate.Refusal) in [ServerMessage.error(refusal.message + " (session s-1)")] }
        #expect(await switchTo(.bypass) == named(.missing))
        #expect(await switchTo(.acceptEdits) == named(.missing))
        #expect(await h.engine.handle(.setSessionMode(sessionId: "s-1", mode: .bypass), client: remote(nil)) == named(.notEnrolled))
        let other = try laptop.proof(.setMode(sessionId: "s-2", mode: .bypass), at: h.clock.now)
        #expect(await switchTo(.bypass, other) == named(.invalid))
        let softer = try laptop.proof(.setMode(sessionId: "s-1", mode: .acceptEdits), at: h.clock.now)
        #expect(await switchTo(.bypass, softer) == named(.invalid))
        // Proven: the mode is switched (the session has no live agent, so it is stored).
        let proof = try laptop.proof(.setMode(sessionId: "s-1", mode: .bypass), at: h.clock.now)
        #expect(await switchTo(.bypass, proof).isEmpty)
        #expect(try h.session("s-1")?.permissionMode == .bypass)
        // Narrower needs none; at the Studio itself none is asked.
        #expect(await switchTo(.plan).isEmpty)
        #expect(await h.engine.handle(.setSessionMode(sessionId: "s-1", mode: .bypass), client: ClientOutbox()).isEmpty)
    }

    /// A client that does not announce that it draws a request's notes cannot approve it;
    /// one inside the host (no connection) and one that announced `notesCards` can.
    @Test func approvingARequestWithNotesNeedsAClientThatShowsThem() async throws {
        let h = try EngineHarness(agents: StubPool())
        defer { h.cleanup() }
        let noted = Asked.tool("Bash", ["command": "npm test unit", "timeout": 600_000], id: "t")
        let (agent, record) = try await pendingRequest(h, request: noted)
        #expect(!record.notes.isEmpty)
        let approve = ClientMessage.decide(id: record.id, verdict: .allow, message: nil)
        let back = ServerMessage.decisionState(record)
        let old = ClientOutbox()
        #expect(old.features.isEmpty)
        for features in [[], [ClientFeature.structuredErrors]] as [Set<ClientFeature>] {
            old.setFeatures(features)
            #expect(await h.engine.handle(approve, client: old) == [.error(HostEngine.notesNeedUpdate), back])
        }
        // Without notes the same client approves as before; and it may always deny.
        let (plainAgent, plain) = try await pendingRequest(h, request: Asked.bash("npm test unit", id: "p"), session: record.sessionId)
        #expect(await h.engine.handle(.decide(id: plain.id, verdict: .allow, message: nil), client: old) == [])
        #expect(await plainAgent.value.verdict == .allow)
        #expect(await h.engine.notesRefusal(.decide(id: record.id, verdict: .deny, message: nil), client: old) == nil)
        #expect(await h.engine.notesRefusal(approve, client: nil) == nil)
        #expect(await h.engine.notesRefusal(.listProjects, client: old) == nil)
        old.setFeatures([.notesCards])
        #expect(await h.engine.handle(approve, client: old) == [])
        #expect(await agent.value.verdict == .allow)
    }

    @Test func theGateForgetsOldProofsAndCapsWhatItRemembers() throws {
        let laptop = LaptopKey()
        var gate = PresenceGate()
        let now = Date(timeIntervalSince1970: 10_000)
        let connection = ConnectionPresence.remote(key: laptop.raw)
        let statement = PresenceStatement.trust(sessionId: "s-1")
        let proof = try laptop.proof(statement, at: now)
        #expect(gate.check(proof, for: statement, from: connection, now: now) == nil)
        #expect(gate.check(proof, for: statement, from: connection, now: now) == .replayed)
        // A rewritten signature for the same message is the same proof.
        #expect(gate.check(try laptop.proof(statement, at: now), for: statement, from: connection, now: now) == .replayed)
        // A key that is not a P-256 point is no key.
        #expect(gate.check(proof, for: statement, from: .remote(key: Data([1, 2, 3])), now: now) == .notEnrolled)
        #expect(gate.check(proof, for: statement, from: .remote(key: Data(repeating: 0, count: 64)), now: now) == .notEnrolled)
        #expect(gate.check(nil, for: statement, from: .local, now: now) == nil)
        // Full: refused until old entries age out.
        var full = PresenceGate()
        for index in 0..<PresenceGate.maxSpent {
            let each = PresenceStatement.trust(sessionId: "s-\(index)")
            #expect(full.check(try laptop.proof(each, at: now), for: each, from: connection, now: now) == nil)
        }
        let more = PresenceStatement.trust(sessionId: "more")
        #expect(full.check(try laptop.proof(more, at: now), for: more, from: connection, now: now) == .replayed)
        let later = now.addingTimeInterval(PresenceGate.maxAge + PresenceGate.maxSkew + 1)
        #expect(full.check(try laptop.proof(more, at: later), for: more, from: connection, now: later) == nil)
    }

    /// End to end: `mc-relay`'s hello names the approval key, and the connection is held to it.
    @Test func theRelayHelloEnrollsTheConnectionsKey() async throws {
        let h = try EngineHarness(agents: StubPool())
        let control = try ControlServer(engine: h.engine, path: h.paths.controlSocket.path, relay: .thisProcess)
        try control.start()
        defer {
            control.stop()
            h.cleanup()
        }
        let laptop = LaptopKey()
        let (task, record) = try await pending(h)
        let connection = try await UnixSocketClient.connect(path: h.paths.controlSocket.path)
        try await send(ClientMessage.relayHello(address: "100.64.0.9", keyFingerprint: nil, presenceKey: laptop.text), on: connection)
        try await send(ClientMessage.decide(id: record.id, verdict: .allow, message: nil), on: connection)
        // The refusal, and the decision handed back still pending (events travel in a lane of their own).
        var answers: [ServerMessage?] = []
        for _ in 0..<2 { answers.append(try await readMessage(ServerMessage.self, from: connection)) }
        #expect(answers.contains(.error(PresenceGate.Refusal.missing.message)))
        #expect(answers.contains { $0?.decisionState == record })
        let proof = try laptop.proof(.approve(record), at: h.clock.now)
        try await send(ClientMessage.decide(id: record.id, verdict: .allow, message: nil, proof: proof), on: connection)
        #expect(await task.value.verdict == .allow)
        await connection.close()
    }
}
