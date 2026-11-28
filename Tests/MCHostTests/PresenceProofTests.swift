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
    private func remote(_ key: LaptopKey?) -> ClientOutbox {
        let outbox = ClientOutbox()
        outbox.setPresence(.remote(key: key?.raw))
        return outbox
    }

    /// A pending decision for `command` (escalated by the rules for `git push`).
    private func pending(_ h: EngineHarness, _ command: String = "git push origin main") async throws -> (Task<HookReply, Never>, DecisionRecord) {
        try h.addSession()
        let envelope = h.permission(input: .object(["command": .string(command)]))
        let engine = h.engine
        let task = Task { await engine.handleHook(envelope) }
        let id = envelope.requestId.uuidString
        #expect(await eventually { (try? h.store.decision(requestId: id)) != nil })
        return (task, try #require(try h.store.decision(requestId: id)))
    }

    @Test func aDangerousApprovalFromALaptopNeedsAValidFreshProof() async throws {
        let h = try EngineHarness()
        defer { h.cleanup() }
        let laptop = LaptopKey()
        let (task, record) = try await pending(h)
        let client = remote(laptop)
        func approve(_ proof: PresenceProof?) async -> [ServerMessage] {
            await h.engine.handle(.decide(id: record.id, verdict: .allow, message: nil, proof: proof), client: client)
        }
        // A copied SSH key or a ridden connection: no proof.
        #expect(await approve(nil) == [.error(PresenceGate.Refusal.missing.message)])
        // Another key's proof, a proof for another request, an old one, one from the future.
        #expect(await approve(try LaptopKey().proof(.approve(record), at: h.clock.now)) == [.error(PresenceGate.Refusal.invalid.message)])
        let other = PresenceStatement.approve(id: record.id, detailHash: PresenceStatement.hash("git push origin evil"))
        #expect(await approve(try laptop.proof(other, at: h.clock.now)) == [.error(PresenceGate.Refusal.invalid.message)])
        let old = h.clock.now.addingTimeInterval(-PresenceGate.maxAge - 1)
        #expect(await approve(try laptop.proof(.approve(record), at: old)) == [.error(PresenceGate.Refusal.stale.message)])
        let future = h.clock.now.addingTimeInterval(PresenceGate.maxSkew + 1)
        #expect(await approve(try laptop.proof(.approve(record), at: future)) == [.error(PresenceGate.Refusal.stale.message)])
        #expect(await approve(PresenceProof(signedAt: h.clock.now, signature: Data("junk".utf8))) == [.error(PresenceGate.Refusal.invalid.message)])
        #expect(try h.store.pendingDecisions().map(\.id) == [record.id])
        // The person confirmed: approved.
        #expect(await approve(try laptop.proof(.approve(record), at: h.clock.now)).isEmpty)
        #expect(await task.value.verdict == .allow)
    }

    @Test func aLaptopWithoutAnEnrolledKeyCannotApproveDangerousRequests() async throws {
        let h = try EngineHarness()
        defer { h.cleanup() }
        let (task, record) = try await pending(h)
        let proof = try LaptopKey().proof(.approve(record), at: h.clock.now)
        let replies = await h.engine.handle(.decide(id: record.id, verdict: .allow, message: nil, proof: proof), client: remote(nil))
        #expect(replies == [.error(PresenceGate.Refusal.notEnrolled.message)])
        // Deny never needs a proof.
        #expect(await h.engine.handle(.decide(id: record.id, verdict: .deny, message: nil), client: remote(nil)).isEmpty)
        #expect(await task.value.verdict == .deny)
    }

    @Test func ordinaryApprovalsAndTheStudiosOwnWindowNeedNoProof() async throws {
        let h = try EngineHarness()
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

    @Test func sessionsThatDoNotAskAndTrustNeedAProofFromALaptop() async throws {
        let h = try EngineHarness()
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
        let trust = ClientMessage.answerTrustPrompt(sessionId: "s-1", trust: true)
        #expect(await h.engine.handle(trust, client: client) == [.error(PresenceGate.Refusal.missing.message)])
        // A proof for a bypass session in another project does not start this one.
        let elsewhere = try laptop.proof(.start(projectPath: "/elsewhere", mode: .bypass), at: h.clock.now)
        let wrong = ClientMessage.startSession(projectPath: h.projectPath, prompt: nil, permissionMode: .bypass, proof: elsewhere)
        #expect(await h.engine.handle(wrong, client: client) == [.error(PresenceGate.Refusal.invalid.message)])
        // Proven: the request reaches the engine.
        let proof = try laptop.proof(.start(projectPath: h.projectPath, mode: .bypass), at: h.clock.now)
        let proven = ClientMessage.startSession(projectPath: h.projectPath, prompt: nil, permissionMode: .bypass, proof: proof)
        #expect(await h.engine.handle(proven, client: client) != [.error(PresenceGate.Refusal.invalid.message)])
        // The same proof again is a replay.
        #expect(await h.engine.handle(proven, client: client) == [.error(PresenceGate.Refusal.replayed.message)])
        // Rules mode, an old client's start (no mode) and declining trust need nothing.
        #expect(await h.engine.presenceStatement(for: .startSession(projectPath: h.projectPath, prompt: nil)) == nil)
        #expect(await h.engine.presenceStatement(for: .startSession(projectPath: h.projectPath, prompt: nil, permissionMode: .rules)) == nil)
        #expect(await h.engine.presenceStatement(for: .answerTrustPrompt(sessionId: "s-1", trust: false)) == nil)
        #expect(await h.engine.presenceStatement(for: .listProjects) == nil)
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
        let h = try EngineHarness()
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
        #expect(try await readMessage(ServerMessage.self, from: connection) == .error(PresenceGate.Refusal.missing.message))
        let proof = try laptop.proof(.approve(record), at: h.clock.now)
        try await send(ClientMessage.decide(id: record.id, verdict: .allow, message: nil, proof: proof), on: connection)
        #expect(await task.value.verdict == .allow)
        await connection.close()
    }
}
