import Foundation
import MCProtocol
import Testing
@testable import MCUI

extension ClientMessage {
    /// A `sendText` with its `clientId` left out (nil), so tests can compare what was sent
    /// without knowing the fresh id; every other message as it is.
    var withoutClientId: ClientMessage {
        guard case .sendText(let sessionId, let text, _, let mentions, let queue) = self else { return self }
        return .sendText(sessionId: sessionId, text: text, clientId: nil, mentions: mentions, queue: queue)
    }

    /// A `sendText`'s `clientId`, nil for anything else.
    var sentClientId: UUID? {
        guard case .sendText(_, _, let clientId, _, _) = self else { return nil }
        return clientId
    }
}

/// The composer always sends: into the running turn while the agent works, and the
/// session's `inputState` tells what became of it (spec §8, §8a.1).
@MainActor
struct ComposeModelTests {
    /// A working Codex session and an idle Claude one (`Fixtures.sessions`).
    static let working = "s-9b10"
    static let waiting = "s-c04e"
    let sent = SentMessages()

    func makeModel(connection: ConnectionState = .connected) -> AppModel {
        let sent = sent
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.onSend = { sent.record($0) }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.apply(connection)
        model.show(.sessions)
        model.select(session: Self.working)
        return model
    }

    /// Sends `text` from the composer and returns its `clientId`.
    func send(_ text: String, on model: AppModel) throws -> UUID {
        model.composerDraft = text
        model.sendComposer()
        return try #require(sent.all.last?.sentClientId)
    }

    func item(_ clientId: UUID, _ text: String = "x") -> TimelineItem {
        TimelineItem(id: clientId.uuidString.lowercased(), at: Fixtures.now, kind: .userMessage(text: text))
    }

    // MARK: Sending

    @Test func sendingWhileTheAgentWorksSendsIntoTheTurnAtOnce() throws {
        let model = makeModel()
        #expect(model.sessions.first { $0.id == Self.working }?.status == .working)
        let before = sent.all.count
        let first = try send("  also update the README \n", on: model)
        // Exactly one message, and nothing waited for.
        #expect(sent.all.count == before + 1)
        #expect(sent.all.last == .sendText(
            sessionId: Self.working, text: "also update the README", clientId: first, mentions: nil, queue: nil))
        #expect(model.composerDraft.isEmpty)
        #expect(model.pendingInputs(for: Self.working).map(\.text) == ["also update the README"])
        #expect(model.pendingInputs(for: Self.working).first?.id == first)
        #expect(model.pendingInputs(for: Self.working).first?.state == nil)
        let second = try send("and the changelog", on: model)
        #expect(second != first)
        #expect(model.pendingInputs(for: Self.working).map(\.id) == [first, second])
    }

    @Test func aBlankDraftOrAGoneSessionSendsNothing() {
        let model = makeModel()
        model.composerDraft = " \n"
        model.sendComposer()
        model.select(session: "s-gone")
        model.sendComposer()
        #expect(!sent.all.contains { $0.sentClientId != nil })
    }

    // MARK: Input states

    @Test func deliveredRemovesTheChipOnceTheTimelineShowsIt() throws {
        let model = makeModel()
        let id = try send("check the logs", on: model)
        model.apply(.timeline(sessionId: Self.working, items: [item(id, "check the logs")], reset: false))
        #expect(model.pendingInputs(for: Self.working).isEmpty)
        model.apply(.inputState(sessionId: Self.working, clientId: id, state: .delivered))
        #expect(model.pendingInputs(for: Self.working).isEmpty)
    }

    @Test func deliveredBeforeTheTimelineShowsItKeepsADeliveredChipUntilItDoes() throws {
        let model = makeModel()
        let id = try send("check the logs", on: model)
        model.apply(.inputState(sessionId: Self.working, clientId: id, state: .queued))
        #expect(model.pendingInputs(for: Self.working).map(\.state) == [.queued])
        model.apply(.inputState(sessionId: Self.working, clientId: id, state: .delivered))
        #expect(model.pendingInputs(for: Self.working).map(\.state) == [.delivered])
        model.apply(.timeline(sessionId: Self.working, items: [item(id)], reset: false))
        #expect(model.pendingInputs(for: Self.working).isEmpty)
    }

    @Test func aDeliveredChipGoesWhenTheTurnEnds() throws {
        let model = makeModel()
        let id = try send("check the logs", on: model)
        let other = try send("then stop", on: model)
        model.apply(.inputState(sessionId: Self.working, clientId: id, state: .delivered))
        let session = try #require(model.sessions.first { $0.id == Self.working })
        model.apply(.event(seq: 2, .sessionUpdated(session.with(status: .idle, lastActivity: Fixtures.now))))
        #expect(model.pendingInputs(for: Self.working).map(\.id) == [other])
    }

    @Test func droppedKeepsTheChipAndSendAgainSendsItAnew() throws {
        let model = makeModel()
        let id = try send("run it again", on: model)
        model.apply(.inputState(sessionId: Self.working, clientId: id, state: .dropped))
        #expect(model.pendingInputs(for: Self.working).map(\.state) == [.dropped])
        #expect(PendingInputText.action(for: .dropped) == "Send again")
        model.sendAgain(id, sessionId: Self.working)
        let again = try #require(sent.all.last?.sentClientId)
        #expect(again != id)
        #expect(sent.all.last?.withoutClientId == .sendText(sessionId: Self.working, text: "run it again"))
        #expect(model.pendingInputs(for: Self.working).map(\.id) == [again])
        // Only a dropped message is sent again.
        let count = sent.all.count
        model.sendAgain(again, sessionId: Self.working)
        model.sendAgain(Fixtures.id(99), sessionId: Self.working)
        #expect(sent.all.count == count)
    }

    @Test func takingBackAQueuedMessageCancelsItAndReturnsItsText() throws {
        let model = makeModel()
        let id = try send("never mind", on: model)
        model.apply(.inputState(sessionId: Self.working, clientId: id, state: .queued))
        model.cancelSent(id, sessionId: Self.working)
        #expect(sent.all.last == .cancelInput(sessionId: Self.working, clientId: id))
        #expect(model.pendingInputs(for: Self.working).isEmpty)
        #expect(model.composerDraft == "never mind")
    }

    @Test func takingBackKeepsADraftTheUserStartedAndNeedsALiveLink() throws {
        let model = makeModel()
        let id = try send("never mind", on: model)
        model.composerDraft = "something new"
        model.cancelSent(id, sessionId: Self.working)
        #expect(model.composerDraft == "something new")
        let kept = try send("one more", on: model)
        model.apply(.reconnecting(attempt: 1))
        let count = sent.all.count
        model.cancelSent(kept, sessionId: Self.working)
        model.cancelSent(Fixtures.id(99), sessionId: Self.working)
        #expect(sent.all.count == count)
        #expect(model.pendingInputs(for: Self.working).map(\.id) == [kept])
    }

    @Test func aStateForAnotherSessionOrAnUnknownMessageIsIgnored() throws {
        let model = makeModel()
        let id = try send("x", on: model)
        model.apply(.inputState(sessionId: Self.waiting, clientId: id, state: .dropped))
        model.apply(.inputState(sessionId: Self.working, clientId: Fixtures.id(42), state: .dropped))
        #expect(model.pendingInputs(for: Self.working).map(\.state) == [nil])
        #expect(model.pendingInputs(for: Self.waiting).isEmpty)
    }

    /// A host that names user items its own way (the tmux engine) still clears the chip
    /// when the same text arrives, but a reset never matches by text.
    @Test func aNewUserMessageWithTheSameTextClearsTheChip() throws {
        let model = makeModel()
        _ = try send("ship it", on: model)
        let user = TimelineItem(id: "u-77", at: Fixtures.now, kind: .userMessage(text: "ship it"))
        model.apply(.timeline(sessionId: Self.working, items: [user], reset: true))
        #expect(model.pendingInputs(for: Self.working).count == 1)
        model.apply(.timeline(sessionId: Self.working, items: [user.with(id: "u-78")], reset: false))
        #expect(model.pendingInputs(for: Self.working).isEmpty)
    }

    @Test func chipsOfEndedSessionsGo() throws {
        let model = makeModel()
        _ = try send("x", on: model)
        model.apply(.event(seq: 2, .sessionRemoved(id: Self.working)))
        #expect(model.pendingInputs(for: Self.working).isEmpty)
    }

    // MARK: Other senders

    @Test func everySendCarriesAClientIdAndShowsAChip() {
        let model = makeModel()
        model.sendText(sessionId: Self.waiting, text: "from the review sheet")
        #expect(sent.all.last?.sentClientId != nil)
        #expect(model.pendingInputs(for: Self.waiting).map(\.text) == ["from the review sheet"])
    }

    @Test func aMessageQueuedOfflineGetsItsClientIdWhenItIsSent() throws {
        let model = makeModel(connection: .reconnecting(attempt: 1))
        try #require(model.isQueueing)
        model.composerDraft = "after the reconnect"
        model.sendComposer()
        #expect(!sent.all.contains { $0.sentClientId != nil })
        #expect(model.pendingInputs(for: Self.working).isEmpty)
        model.apply(.connected)
        model.apply(.event(seq: 2, .snapshot(sessions: Fixtures.sessions, pending: [])))
        let id = try #require(sent.all.last?.sentClientId)
        #expect(sent.all.last?.withoutClientId == .sendText(sessionId: Self.working, text: "after the reconnect"))
        #expect(model.pendingInputs(for: Self.working).map(\.id) == [id])
    }

    @Test func chipLabelsSayWhatBecameOfTheMessage() {
        #expect(PendingInputText.status(for: nil, agentName: "Claude") == "Sending to Claude")
        #expect(PendingInputText.status(for: .queued, agentName: "Codex") == "Codex reads it after the current step")
        #expect(PendingInputText.status(for: .delivered, agentName: "Claude") == "Delivered into the current step")
        #expect(PendingInputText.status(for: .dropped, agentName: "Claude") == "Not delivered: the turn was stopped")
        #expect(PendingInputText.action(for: .queued) == "Take back")
        #expect(PendingInputText.action(for: nil) == nil)
        #expect(PendingInputText.action(for: .delivered) == nil)
    }
}

extension TimelineItem {
    func with(id: String) -> TimelineItem {
        TimelineItem(id: id, at: at, kind: kind)
    }
}

/// The conversation's pending chips act on their own session's messages.
@MainActor
struct PendingInputViewTests {
    @Test func theChipsButtonsNameTheirSession() throws {
        let base = ComposeModelTests()
        let model = base.makeModel()
        let id = try base.send("wait", on: model)
        model.apply(.inputState(sessionId: ComposeModelTests.working, clientId: id, state: .dropped))
        let row = try #require(model.selectedSession)
        let body = ConversationBody(model: model, session: row, store: model.timelines[row.id])
        body.sendAgain(id)
        let again = try #require(base.sent.all.last?.sentClientId)
        model.apply(.inputState(sessionId: ComposeModelTests.working, clientId: again, state: .queued))
        body.takeBack(again)
        #expect(base.sent.all.last == .cancelInput(sessionId: ComposeModelTests.working, clientId: again))
        #expect(model.pendingInputs(for: ComposeModelTests.working).isEmpty)
    }
}
