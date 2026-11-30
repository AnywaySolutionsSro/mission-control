import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// Z0 review (ruling on Minor 1): input the Studio refused because it would wake a
/// wide-mode session is signed once, then sent again behind a `wakeSession`.
@MainActor
@Suite(.timeLimit(.minutes(15))) struct WakeModelTests {
    private static let id = "s-wake"

    private func model(mode: PermissionMode = .bypass) -> (AppModel, SentMessages, FakePresenceSigner) {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.apply(ConnectionState.connected)
        let session = SessionInfo(
            id: Self.id, name: "mc-atelier-s-wake", projectPath: "/Users/someone/code/atelier", status: .idle,
            lastActivity: Fixtures.now, task: nil, agent: .claude, permissionMode: mode)
        model.apply(.event(seq: 1, .snapshot(sessions: [session], pending: [])))
        let sent = SentMessages()
        model.onSend = { sent.record($0) }
        let signer = FakePresenceSigner()
        model.presenceSigner = signer
        return (model, sent, signer)
    }

    private func required(_ request: String, itemId: String? = nil, requestId: UUID? = nil) -> ServerMessage {
        .failure(HostError(.presenceRequired, message: "Not done: confirm it with Touch ID on the laptop.", subject: HostErrorSubject(
            request: request, sessionId: Self.id, itemId: itemId, requestId: requestId)))
    }

    @Test func refusedInputIsSentAgainBehindOneSignedWake() async {
        let (model, sent, signer) = model()
        let first = UUID(), second = UUID(), command = UUID()
        model.deliver("go on", to: Self.id, clientId: first)
        model.deliver("and this", to: Self.id, clientId: second)
        model.sendCommand(.memoryFiles, sessionId: Self.id, requestId: command)
        let before = sent.all.count
        model.apply(required(RequestName.sendText, itemId: first.uuidString))
        model.apply(required(RequestName.sendText, itemId: second.uuidString))
        model.apply(required(RequestName.runCommand, requestId: command))
        #expect(await eventually { sent.all.count == before + 4 })
        #expect(signer.signed == [.resume(sessionId: Self.id, mode: .bypass)])
        let again = Array(sent.all.dropFirst(before))
        guard case .wakeSession(Self.id, _?) = again.first else {
            Issue.record("expected a proven wake first")
            return
        }
        #expect(Array(again.dropFirst()) == [
            .sendText(sessionId: Self.id, text: "go on", clientId: first), .sendText(sessionId: Self.id, text: "and this", clientId: second),
            .runCommand(sessionId: Self.id, command: .memoryFiles, requestId: command),
        ])
        #expect(model.toast?.message != "Not done: confirm it with Touch ID on the laptop.")
    }

    @Test func aRefusedMessageGoesAgainWithItsMentions() async {
        let (model, sent, _) = model()
        let file = Mention(kind: .file, name: "README.md", path: "README.md")
        let input = UUID()
        model.deliver("see @README.md", to: Self.id, clientId: input, mentions: [file])
        let before = sent.all.count
        model.apply(required(RequestName.sendText, itemId: input.uuidString))
        #expect(await eventually { sent.all.count == before + 2 })
        #expect(sent.all.last == .sendText(sessionId: Self.id, text: "see @README.md", clientId: input, mentions: [file]))
    }

    @Test func aDeclinedWakeSendsNothingAndOffersTheMessagesAgain() async {
        let (model, sent, signer) = model()
        let input = UUID(), command = UUID()
        model.deliver("go on", to: Self.id, clientId: input)
        model.sendCommand(.memoryFiles, sessionId: Self.id, requestId: command)
        let before = sent.all.count
        signer.declines = true
        model.apply(required(RequestName.sendText, itemId: input.uuidString))
        model.apply(required(RequestName.runCommand, requestId: command))
        #expect(await eventually { signer.signed.count == 1 })
        #expect(await eventually { model.wakes.isEmpty })
        #expect(sent.all.count == before)
        // The held message reads as not delivered, so the composer offers "Send again".
        #expect(model.sentInputs.input(input, in: Self.id)?.state == .dropped)
    }

    /// A restart, and a supervisor control's claim, refused for a wake go again after it.
    @Test func aRestartAndAControlClaimGoAgainAfterTheWake() async {
        let (model, sent, signer) = model()
        let card = UUID()
        let claim = ClientMessage.recordProposalControl(messageId: card, projectPath: "/Users/someone/code/atelier")
        model.rememberForWake(claim, sessionId: Self.id, id: card)
        let before = sent.all.count
        model.apply(required(RequestName.restartSession))
        model.apply(.failure(HostError(.presenceRequired, message: "m", subject: HostErrorSubject(
            request: RequestName.recordProposalControl, path: "/Users/someone/code/atelier", itemId: card.uuidString))))
        #expect(await eventually { sent.all.count == before + 3 })
        #expect(signer.signed == [.resume(sessionId: Self.id, mode: .bypass)])
        #expect(Array(sent.all.dropFirst(before + 1)) == [.restartSession(sessionId: Self.id), claim])
        // A command whose refusal names another session is not sent again.
        let other = UUID()
        model.rememberForWake(.runCommand(sessionId: Self.id, command: .memoryFiles, requestId: other), sessionId: Self.id, id: other)
        #expect(model.proveWake(HostErrorSubject(request: RequestName.runCommand, sessionId: "s-else", requestId: other)) == false)
    }

    @Test func whatCannotBeSentAgainIsOnlyShown() {
        let (model, sent, signer) = model()
        let before = sent.all.count
        // Unknown input, a command this Mac did not keep, a rules session, no key.
        model.apply(required(RequestName.sendText, itemId: UUID().uuidString))
        model.apply(required(RequestName.runCommand, requestId: UUID()))
        model.apply(required(RequestName.interrupt))
        let (rules, _, _) = self.model(mode: .rules)
        let kept = UUID()
        rules.deliver("go on", to: Self.id, clientId: kept)
        #expect(rules.proveWake(HostErrorSubject(request: RequestName.sendText, sessionId: Self.id, itemId: kept.uuidString)) == false)
        signer.hasKey = false
        model.deliver("x", to: Self.id, clientId: kept)
        #expect(model.proveWake(HostErrorSubject(request: RequestName.sendText, sessionId: Self.id, itemId: kept.uuidString)) == false)
        #expect(sent.all.count == before + 1)
        #expect(signer.signed.isEmpty)
        // The kept commands stay bounded.
        for _ in 0..<(AppModel.maxWakeResends + 1) { model.rememberForWake(.interrupt(sessionId: Self.id), sessionId: Self.id, id: UUID()) }
        #expect(model.wakeResends.count <= AppModel.maxWakeResends)
    }
}
