import Foundation
import MCCore
import MCProtocol
import Testing
@testable import MCUI

/// SEC3 on the laptop: when the Studio answers text with `presenceRequired` (whatever rule fired
/// there, a link in the project that leads out included), this Mac asks for Touch ID with the
/// exact text and sends the same request again, signed. Declined, nothing is sent and the chip
/// says it needs Touch ID, never that a turn was stopped.
@MainActor
struct TextProofClientTests {
    let sent = SentMessages()
    static let id = "s-7f3a"
    static let required = TextPresence.refusalReason + " Not done: confirm it with Touch ID on the laptop."

    private func model(signer: FakePresenceSigner?) -> AppModel {
        let sent = sent
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.onSend = { sent.record($0) }
        model.presenceSigner = signer
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        return model
    }

    private func refuse(_ model: AppModel, _ request: ClientMessage, message: String = required) {
        model.apply(.failure(HostError(.presenceRequired, message: message, subject: request.errorSubject)))
    }

    private var lastText: (String, UUID?, PresenceProof?)? {
        sent.all.last.flatMap { if case .sendText(_, let text, let id, _, _, let proof) = $0 { (text, id, proof) } else { nil } }
    }

    @Test func aMessageTheHostWantsTouchIDForIsSignedAndSentAgain() async throws {
        let signer = FakePresenceSigner()
        let model = model(signer: signer)
        // Free by this Mac's rule (a link on the Studio leads out): sent unsigned first.
        #expect(model.sendText(sessionId: Self.id, text: "read @away/notes.txt"))
        let (text, clientId, proof) = try #require(lastText)
        #expect(proof == nil)
        refuse(model, .sendText(sessionId: Self.id, text: text, clientId: clientId))
        await confirmed(model)
        #expect(signer.signed == [.message(sessionId: Self.id, text: text)])
        #expect(signer.reasons == [AppModel.textReason(text)])
        let again = try #require(lastText)
        #expect(again.0 == text && again.1 == clientId && again.2 != nil)
    }

    @Test func aProvenMessageKeepsItsMentionsWhenSentAgain() async throws {
        let signer = FakePresenceSigner()
        let model = model(signer: signer)
        let file = Mention(kind: .file, name: "notes.txt", path: "away/notes.txt")
        #expect(model.sendText(sessionId: Self.id, text: "read @notes.txt", mentions: [file]))
        let (text, clientId, _) = try #require(lastText)
        refuse(model, .sendText(sessionId: Self.id, text: text, clientId: clientId))
        await confirmed(model)
        guard case .sendText(_, _, _, let mentions, _, let proof) = try #require(sent.all.last) else {
            Issue.record("no send"); return
        }
        #expect(mentions == [file] && proof != nil)
    }

    @Test func aDeclinedConfirmationMarksTheChipUnproven() async throws {
        let signer = FakePresenceSigner()
        signer.declines = true
        let model = model(signer: signer)
        #expect(model.sendText(sessionId: Self.id, text: "read @away/notes.txt"))
        let (text, clientId, _) = try #require(lastText)
        refuse(model, .sendText(sessionId: Self.id, text: text, clientId: clientId))
        await confirmed(model)
        #expect(model.sentInputs.pending(for: Self.id).first?.isUnproven == true)
    }

    @Test func aDeclinedOrKeylessConfirmationSaysItNeedsTouchID() async throws {
        let signer = FakePresenceSigner()
        signer.declines = true
        for maker in [signer, nil] as [FakePresenceSigner?] {
            sent.clear()
            let model = model(signer: maker)
            #expect(model.sendText(sessionId: Self.id, text: "read @away/notes.txt"))
            let (text, clientId, _) = try #require(lastText)
            refuse(model, .sendText(sessionId: Self.id, text: text, clientId: clientId))
            await confirmed(model)
            let input = try #require(model.sentInputs.pending(for: Self.id).first)
            let phase = AppModel.phase(of: input, now: Fixtures.now)
            #expect(phase == .unproven)
            #expect(PendingInputText.status(for: phase, agentName: "Claude") == "Not sent: it needs Touch ID on this Mac")
            #expect(PendingInputText.symbol(for: phase) == "exclamationmark.circle" && PendingInputText.isWarning(phase))
            #expect(model.canSendAgain(phase))
            #expect(sent.all.count == 1)
        }
        // An unproven chip is kept like a dropped one, and a new answer replaces the mark.
        let input = SentInput(id: UUID(), text: "t", sentAt: Fixtures.now).unproven()
        #expect(input.isUnproven && !input.with(state: .delivered).isUnproven)
        #expect(SentInputs().markingUnproven(UUID(), in: "s") == SentInputs())
    }

    @Test func otherRefusalsAreNotTextProofs() {
        let model = model(signer: FakePresenceSigner())
        let request = ClientMessage.sendText(sessionId: Self.id, text: "x", clientId: UUID())
        #expect(!model.proveText(HostError(.presenceRequired, message: "m"), subject: request.errorSubject))
        #expect(!model.proveText(HostError(.refused, message: Self.required), subject: request.errorSubject))
        // A message this Mac no longer holds, a request this Mac cannot send again.
        #expect(!model.proveText(HostError(.presenceRequired, message: Self.required), subject: request.errorSubject))
        #expect(!model.proveText(HostError(.presenceRequired, message: Self.required), subject: ClientMessage.interrupt(sessionId: Self.id).errorSubject))
        #expect(!model.proveText(HostError(.presenceRequired, message: Self.required),
                                 subject: ClientMessage.runCommand(sessionId: Self.id, command: .context, requestId: UUID()).errorSubject))
        #expect(!model.proveText(HostError(.presenceRequired, message: Self.required),
                                 subject: ClientMessage.sendProposedReply(messageId: UUID(), projectPath: "/p", text: "t").errorSubject))
        #expect(!model.proveText(HostError(.presenceRequired, message: Self.required),
                                 subject: ClientMessage.startSession(projectPath: "/p", prompt: "a b").errorSubject))
        // Without a key, only a message's chip is marked.
        let keyless = self.model(signer: nil)
        #expect(!keyless.proveText(HostError(.presenceRequired, message: Self.required),
                                   subject: ClientMessage.startSession(projectPath: "/p", prompt: "a b").errorSubject))
    }

    @Test func aCommandsTextIsSignedAtOnceOrWhenTheHostAsks() async throws {
        let signer = FakePresenceSigner()
        let model = model(signer: signer)
        let risky = SessionCommand.compact(instructions: "keep @/etc/hosts")
        model.sendCommand(risky, sessionId: Self.id)
        await confirmed(model)
        #expect(signer.signed == [.command(sessionId: Self.id, command: risky)])
        #expect(signer.reasons == [AppModel.textReason("keep @/etc/hosts")])
        // Free here, refused there: signed and sent again under its request id.
        let quiet = SessionCommand.goal("read @away/x")
        let requestId = UUID()
        model.sendCommand(quiet, sessionId: Self.id, requestId: requestId)
        #expect(sent.all.last == .runCommand(sessionId: Self.id, command: quiet, requestId: requestId))
        refuse(model, .runCommand(sessionId: Self.id, command: quiet, requestId: requestId))
        await confirmed(model)
        #expect(signer.signed.last == .command(sessionId: Self.id, command: quiet))
        guard case .runCommand(_, quiet, .some, requestId)? = sent.all.last else { Issue.record("not sent again signed"); return }
    }

    @Test func aStartsPromptIsSignedAndSentAgainWhenTheHostAsks() async throws {
        let signer = FakePresenceSigner()
        let model = model(signer: signer)
        model.startSession(projectPath: "/Users/me/atelier", prompt: "read @away/notes.txt", permissionMode: .rules)
        #expect(signer.signed.isEmpty)
        refuse(model, .startSession(projectPath: "/Users/me/atelier", prompt: "read @away/notes.txt"))
        await confirmed(model)
        #expect(signer.signed == [.startPrompt(projectPath: "/Users/me/atelier", mode: .rules, prompt: "read @away/notes.txt")])
        #expect(sent.all.contains { if case .startSession(_, "read @away/notes.txt", .rules, _, _, _, _, .some, _, _) = $0 { true } else { false } })
        // Asked for once: a second refusal is a failure like any other.
        #expect(model.textStartResend == nil)
    }
}

/// SEC3: a proposed message sent from its card from a laptop carries a proof when its text
/// needs one; a host that asks for one gets it, and a declined prompt frees the card.
@MainActor
struct ProposedReplyProofTests {
    private func setUp(_ text: String, signer: FakePresenceSigner) throws -> (AppModel, SentMessages, ThreadMessage, String, String) {
        let model = Models.projectPage()
        let sent = SentMessages()
        model.onSend = { sent.record($0) }
        model.presenceSigner = signer
        let session = try #require(model.projectPageSessions.first)
        let message = LogoFixtures.proposal(7, .replyToSession(sessionId: session.id, text: text))
        model.apply(.threadMessage(message))
        model.apply(hostFeatures: [.supervisorAssistant, .grants])
        sent.clear()
        return (model, sent, message, try #require(model.projectPage?.projectPath), session.id)
    }

    @Test func aRiskyProposedMessageIsSignedWithItsTextAtSend() async throws {
        let signer = FakePresenceSigner()
        let text = "Read @/etc/hosts then carry on."
        let (model, sent, message, path, session) = try setUp(text, signer: signer)
        model.sendProposedReply(messageId: message.id)
        await confirmed(model)
        #expect(signer.signed == [.message(sessionId: session, text: text)])
        guard case .sendProposedReply(message.id, path, text, .some)? = sent.all.last else { Issue.record("not signed"); return }
    }

    @Test func aHostThatAsksGetsAProofAndADeclineFreesTheCard() async throws {
        let signer = FakePresenceSigner()
        let text = "Read @away/notes.txt then carry on."
        let (model, sent, message, path, session) = try setUp(text, signer: signer)
        model.sendProposedReply(messageId: message.id)
        #expect(sent.all == [.sendProposedReply(messageId: message.id, projectPath: path, text: text)])
        let request = ClientMessage.sendProposedReply(messageId: message.id, projectPath: path, text: text)
        model.apply(.failure(HostError(.presenceRequired, message: TextProofClientTests.required, subject: request.errorSubject)))
        await confirmed(model)
        #expect(signer.signed == [.message(sessionId: session, text: text)])
        guard case .sendProposedReply(message.id, path, text, .some)? = sent.all.last else { Issue.record("not sent again"); return }
        // Declined: nothing more is sent and the card can be used again.
        signer.declines = true
        model.apply(.failure(HostError(.presenceRequired, message: TextProofClientTests.required, subject: request.errorSubject)))
        await confirmed(model)
        #expect(sent.all.count == 2)
        #expect(!model.isReplySent(message.id))
    }
}
