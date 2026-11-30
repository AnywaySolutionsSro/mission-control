import CryptoKit
import Foundation
import MCAccess
import MCHost
import MCProtocol
import Testing
@testable import MCUI

/// A software P-256 key standing in for the Enclave's.
struct UIApprovalKey: PresenceKeyMaterial {
    let key: P256.Signing.PrivateKey

    var publicKey: P256.Signing.PublicKey { key.publicKey }
    var dataRepresentation: Data { key.rawRepresentation }

    func signature<D: DataProtocol>(for data: D) throws -> P256.Signing.ECDSASignature {
        try key.signature(for: data)
    }

    static let fixed = try! P256.Signing.PrivateKey(rawRepresentation: Data(repeating: 7, count: 32))

    static func store(_ paths: AppKeyPaths) -> PresenceKeyStore {
        PresenceKeyStore(
            // One fixed key, so snapshots of the line are stable.
            paths: paths, flags: [.privateKeyUsage], make: { _, _, _ in UIApprovalKey(key: fixed) },
            load: { data, _ in UIApprovalKey(key: try P256.Signing.PrivateKey(rawRepresentation: data)) })
    }
}

/// Signs with a software key, or declines; records what it was asked.
@MainActor
final class FakePresenceSigner: PresenceSigning {
    var hasKey = true
    var declines = false
    private(set) var signed: [PresenceStatement] = []
    let key = P256.Signing.PrivateKey()

    func sign(_ statement: PresenceStatement, reason: String) async -> PresenceProof? {
        signed.append(statement)
        guard !declines else { return nil }
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        return PresenceProof(signedAt: at, signature: try! key.signature(for: statement.message(signedAt: at)).derRepresentation)
    }
}

/// W4-SEC2 on the laptop: sensitive requests are signed with the approval key (one Touch ID
/// prompt, from the Enclave) and carry the proof; a declined prompt sends nothing.
@MainActor
struct PresenceClientTests {
    let sent = SentMessages()

    private func model(_ pending: [DecisionRecord] = [], signer: FakePresenceSigner?) -> AppModel {
        let sent = sent
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.onSend = { sent.record($0) }
        model.presenceSigner = signer
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: pending)))
        return model
    }

    private func record(ruleReason: String?) -> DecisionRecord {
        let base = Fixtures.decision(1, session: "s-7f3a", tool: "Bash", headline: "h", detail: "git push origin main", age: 10)
        return DecisionRecord(
            id: base.id, sessionId: base.sessionId, requestId: base.requestId, toolName: base.toolName, headline: base.headline,
            detail: base.detail, status: .pending, decidedBy: nil, reason: nil, createdAt: base.createdAt, decidedAt: nil,
            ruleReason: ruleReason)
    }

    private var proofs: [PresenceProof?] {
        sent.all.compactMap { if case .decide(_, .allow, _, let proof, _, _, _) = $0 { proof } else { nil } }
    }

    /// A test waits for the model's own confirmations, never for a time or a count of turns:
    /// one resume, however busy the main actor is (`docs/technical/testing.md`).
    @Test func confirmationsSettledWaitsForEveryPromptAndWhatItStarts() async throws {
        let signer = FakePresenceSigner()
        let dangerous = record(ruleReason: "git push")
        let model = model([dangerous], signer: signer)
        await model.confirmationsSettled()
        model.decide(id: dangerous.id, verdict: .allow)
        model.sendProven(.returnFromTerminal(sessionId: "s-1"), reason: AppModel.returnFromTerminalReason) { proof in
            // A confirmation that starts another: the wait covers that one too.
            model.sendProven(.openInTerminal(sessionId: "s-2", interrupt: false), reason: AppModel.openInTerminalReason) {
                .openInTerminal(sessionId: "s-2", interrupt: false, proof: $0)
            }
            return .returnFromTerminal(sessionId: "s-1", proof: proof)
        }
        #expect(sent.all.isEmpty && !model.confirmations.isEmpty)
        await model.confirmationsSettled()
        #expect(model.confirmations.isEmpty)
        #expect(proofs.count == 1)
        #expect(sent.all.contains { if case .returnFromTerminal("s-1", .some) = $0 { true } else { false } })
        #expect(sent.all.contains { if case .openInTerminal("s-2", false, .some) = $0 { true } else { false } })
        // Declined: the refusal is shown by the time the wait returns.
        signer.declines = true
        model.sendProven(.returnFromTerminal(sessionId: "s-3"), reason: AppModel.returnFromTerminalReason) { .returnFromTerminal(sessionId: "s-3", proof: $0) }
        await model.confirmationsSettled()
        #expect(model.toast?.message == AppModel.presenceRefusedMessage)
    }

    @Test func aDangerousApprovalIsSignedAndCarriesTheProof() async throws {
        let signer = FakePresenceSigner()
        let dangerous = record(ruleReason: "git push")
        let model = model([dangerous], signer: signer)
        model.decide(id: dangerous.id, verdict: .allow)
        #expect(await until { !proofs.isEmpty })
        #expect(signer.signed == [.approve(dangerous)])
        #expect(proofs.first??.signedAt == Date(timeIntervalSince1970: 1_800_000_000))
    }

    @Test func aDeclinedPromptSendsNothing() async throws {
        let signer = FakePresenceSigner()
        signer.declines = true
        let dangerous = record(ruleReason: "git push")
        let model = model([dangerous], signer: signer)
        model.decide(id: dangerous.id, verdict: .allow)
        model.decide(id: dangerous.id, verdict: .allow) // one prompt at a time
        #expect(await until { model.toast?.message == AppModel.authenticationRequiredMessage })
        #expect(signer.signed.count == 1)
        #expect(proofs.isEmpty)
        #expect(model.pending.map(\.id) == [dangerous.id])
    }

    @Test func ordinaryApprovalsAndMacsWithoutAKeyAreNotSigned() async throws {
        let signer = FakePresenceSigner()
        let ordinary = record(ruleReason: "not covered by rules")
        model([ordinary], signer: signer).decide(id: ordinary.id, verdict: .allow)
        #expect(proofs == [nil])
        signer.hasKey = false
        let dangerous = record(ruleReason: "git push")
        let keyless = model([dangerous], signer: signer)
        keyless.decide(id: dangerous.id, verdict: .allow)
        #expect(signer.signed.isEmpty)
        #expect(proofs == [nil, nil])
        #expect(!keyless.signsApproval(of: dangerous))
    }

    @Test func aSignedApprovalIsNeverQueuedWhileReconnecting() {
        let dangerous = record(ruleReason: "git push")
        let model = model([dangerous], signer: FakePresenceSigner())
        model.apply(ConnectionState.reconnecting(attempt: 1))
        model.decide(id: dangerous.id, verdict: .allow)
        #expect(model.toast?.message == AppModel.reconnectToApproveMessage)
        #expect(proofs.isEmpty)
    }

    @Test func sessionsThatDoNotAskAreSignedAndRulesSessionsAreNot() async throws {
        let signer = FakePresenceSigner()
        let model = model(signer: signer)
        model.startSession(projectPath: "/p", prompt: nil, permissionMode: .bypass)
        #expect(await until { sent.all.contains { if case .startSession(_, _, .bypass, _, _, _, _, .some, _, _) = $0 { true } else { false } } })
        model.startSession(projectPath: "/p", prompt: nil, permissionMode: .rules)
        #expect(sent.all.contains { if case .startSession(_, _, .rules, _, _, _, _, nil, _, _) = $0 { true } else { false } })
        model.newSessionPermissionMode = .acceptEdits
        model.resume(projectPath: "/p", agent: .claude, conversationId: "c", mode: .acceptEdits)
        #expect(await until { sent.all.contains { if case .resumeConversation(_, _, _, .acceptEdits, _, _, .some) = $0 { true } else { false } } })
        #expect(signer.signed == [.start(projectPath: "/p", mode: .bypass), .start(projectPath: "/p", mode: .acceptEdits)])
        // Declined: nothing starts.
        signer.declines = true
        let before = sent.all.count
        model.startSession(projectPath: "/p", prompt: nil, permissionMode: .bypass)
        #expect(await until { model.toast?.message == AppModel.presenceRefusedMessage })
        #expect(sent.all.count == before)
    }

    @Test func openingInATerminalIsSigned() async throws {
        let signer = FakePresenceSigner()
        let model = model(signer: signer)
        model.sendProven(.openInTerminal(sessionId: "s-1", interrupt: false), reason: AppModel.openInTerminalReason) { .openInTerminal(sessionId: "s-1", interrupt: false, proof: $0) }
        #expect(await until { sent.all.contains { if case .openInTerminal("s-1", false, .some) = $0 { true } else { false } } })
        model.presenceSigner = nil
        model.sendProven(.openInTerminal(sessionId: "s-2", interrupt: false), reason: AppModel.openInTerminalReason) { .openInTerminal(sessionId: "s-2", interrupt: false, proof: $0) }
        #expect(sent.all.contains { if case .openInTerminal("s-2", false, nil) = $0 { true } else { false } })
    }

    @Test func returningFromATerminalIsSigned() async throws {
        let signer = FakePresenceSigner()
        let model = model(signer: signer)
        model.sendProven(.returnFromTerminal(sessionId: "s-1"), reason: AppModel.returnFromTerminalReason) { .returnFromTerminal(sessionId: "s-1", proof: $0) }
        #expect(await until { sent.all.contains { if case .returnFromTerminal("s-1", .some) = $0 { true } else { false } } })
        #expect(signer.signed == [.returnFromTerminal(sessionId: "s-1")])
        model.presenceSigner = nil
        model.sendProven(.returnFromTerminal(sessionId: "s-2"), reason: AppModel.returnFromTerminalReason) { .returnFromTerminal(sessionId: "s-2", proof: $0) }
        #expect(sent.all.contains { $0 == .returnFromTerminal(sessionId: "s-2") })
    }
}

/// The laptop shares its approval key with its SSH key; the Studio puts both on the line.
@MainActor
struct PresenceAccessSetupTests {
    @Test func theSharedKeyCarriesTheApprovalKeyOntoTheStudiosLine() async throws {
        let rig = try AccessRig()
        let setup = rig.setup()
        #expect(setup.sharedKeyText == nil)
        await setup.generateKey()
        let key = try #require(setup.appKey)
        do {
            let presence = try #require(setup.presenceKey)
            #expect(setup.sharedKeyText == key.text + " mc-presence:" + presence)
            #expect(try setup.laptopLine(client: rig.client)?.get().presenceKey == presence)
            // On the Studio: the pasted text becomes a line with the approval key.
            let studio = rig.setup()
            #expect(studio.presenceKey == presence)
            studio.pastedKey = "  " + (setup.sharedKeyText ?? "") + "\n"
            let line = try #require(try studio.studioLine(paths: HostPaths(root: rig.base.appendingPathComponent("host")))?.get())
            #expect(line.presenceKey == presence && line.key == key)
        }
        // A key pasted alone still works, without an approval key.
        let plain = rig.setup()
        plain.pastedKey = key.text
        #expect(try plain.studioLine(paths: HostPaths(root: rig.base.appendingPathComponent("host")))?.get().presenceKey == nil)
        plain.pastedKey = key.text + " mc-presence:broken"
        #expect(plain.studioLine(paths: HostPaths(root: rig.base.appendingPathComponent("host"))).map { if case .failure = $0 { true } else { false } } == true)
        #expect(AccessSetup.splitShared("a b mc-presence:x c") == ("a b c", "x"))
        // A Mac whose Enclave makes no key shares the SSH key alone.
        var keyless = rig.environment
        keyless.presenceKeys = PresenceKeyStore(paths: rig.keyPaths, make: { _, _, _ in throw CancellationError() })
        let noEnclave = AccessSetup(environment: keyless, preferences: rig.preferences, authenticator: rig.authenticator)
        await noEnclave.generateKey()
        #expect(noEnclave.presenceKey == nil)
        #expect(noEnclave.sharedKeyText == key.text)
    }

    @Test func theEnclaveSignerSignsOffTheMainActor() async throws {
        let rig = try AccessRig()
        #expect(await EnclavePresenceSigner(store: rig.environment.presenceKeys).sign(.trust(sessionId: "s"), reason: "t") == nil)
        let signer = EnclavePresenceSigner(store: rig.environment.presenceKeys, now: { Date(timeIntervalSince1970: 7) })
        #expect(!signer.hasKey)
        await rig.setup().generateKey()
        #expect(signer.hasKey)
        let proof = try #require(await signer.sign(.trust(sessionId: "s"), reason: "test"))
        #expect(proof.signedAt == Date(timeIntervalSince1970: 7))
    }
}
