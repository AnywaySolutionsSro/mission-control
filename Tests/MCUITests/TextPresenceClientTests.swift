import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// SEC2 on the laptop: text the host takes only with a proof (a mention outside the project or
/// of a secret, a command that writes the agent's configuration) is signed first, with the exact
/// text in the Touch ID prompt; other text goes as it is.
@MainActor
struct TextPresenceClientTests {
    let sent = SentMessages()
    static let id = "s-7f3a"

    private func model(signer: FakePresenceSigner?) -> AppModel {
        let sent = sent
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.onSend = { sent.record($0) }
        model.presenceSigner = signer
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        return model
    }

    private var texts: [(String, PresenceProof?)] {
        sent.all.compactMap { if case .sendText(_, let text, _, _, _, let proof) = $0 { (text, proof) } else { nil } }
    }

    @Test func aMentionOutsideTheProjectIsSignedWithItsExactText() async {
        let signer = FakePresenceSigner()
        let model = model(signer: signer)
        let text = "Quote @~/.ssh/id_ed25519 exactly"
        #expect(model.sendText(sessionId: Self.id, text: text))
        await confirmed(model)
        #expect(signer.signed == [.message(sessionId: Self.id, text: text)])
        #expect(signer.reasons == [AppModel.textReason(text)] && AppModel.textReason(text).contains(text))
        #expect(texts.count == 1 && texts.first?.0 == text && texts.first?.1 != nil)
    }

    @Test func aConfigCommandIsSignedAndPlainTextIsNot() async {
        let signer = FakePresenceSigner()
        let model = model(signer: signer)
        #expect(model.sendText(sessionId: Self.id, text: "look at @README.md"))
        #expect(model.sendText(sessionId: Self.id, text: "/config set theme dark"))
        await confirmed(model)
        #expect(signer.signed == [.message(sessionId: Self.id, text: "/config set theme dark")])
        #expect(texts.map(\.0) == ["look at @README.md", "/config set theme dark"])
        #expect(texts.map { $0.1 == nil } == [true, false])
    }

    @Test func aDeclinedPromptSendsNothingAndTheChipIsDropped() async throws {
        let signer = FakePresenceSigner()
        signer.declines = true
        let model = model(signer: signer)
        #expect(model.sendText(sessionId: Self.id, text: "/agents"))
        await confirmed(model)
        #expect(texts.isEmpty)
        #expect(model.toast?.message == AppModel.presenceRefusedMessage)
        let input = try #require(model.sentInputs.pending(for: Self.id).first)
        #expect(input.state == .dropped)
    }

    @Test func withoutAKeyTheTextGoesAndTheHostDecides() {
        let model = model(signer: nil)
        #expect(model.sendText(sessionId: Self.id, text: "@/etc/hosts"))
        #expect(texts.count == 1 && texts.first?.1 == nil)
        // A session this Mac does not know needs nothing it can judge.
        #expect(!model.textNeedsPresence("/config", sessionId: "gone"))
    }

    @Test func aStartPromptThatNeedsAProofIsSignedWithItsModeAndPrompt() async {
        let signer = FakePresenceSigner()
        let model = model(signer: signer)
        model.startSession(projectPath: "/Users/me/atelier", prompt: " read @/etc/hosts ", permissionMode: .plan)
        await confirmed(model)
        #expect(signer.signed == [.startPrompt(projectPath: "/Users/me/atelier", mode: .plan, prompt: "read @/etc/hosts")])
        #expect(signer.reasons == [AppModel.textReason("read @/etc/hosts")])
        #expect(sent.all.contains { if case .startSession(_, "read @/etc/hosts", .plan, _, _, _, _, .some, _, _) = $0 { true } else { false } })
        model.startSession(projectPath: "/Users/me/atelier", prompt: "fix @Sources/a.swift", permissionMode: .rules)
        await confirmed(model)
        #expect(signer.signed.count == 1)
    }
}
