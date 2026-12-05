import Foundation
import MCProtocol
import Testing
@testable import MCUI

extension ClientMessage {
    /// A `sendText` with its `clientId` left out (nil), so tests can compare what was sent
    /// without knowing the fresh id; every other message as it is.
    var withoutClientId: ClientMessage {
        guard case .sendText(let sessionId, let text, _, let mentions, let queue, _) = self else { return self }
        return .sendText(sessionId: sessionId, text: text, clientId: nil, mentions: mentions, queue: queue)
    }

    /// A `sendText`'s `clientId`, nil for anything else.
    var sentClientId: UUID? {
        guard case .sendText(_, _, let clientId, _, _, _) = self else { return nil }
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

    func makeModel(connection: ConnectionState = .connected, clock: TestClock = TestClock()) -> AppModel {
        let sent = sent
        let model = AppModel(now: clock.date, clock: { clock.date })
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
        #expect(model.pendingChips(for: Self.working).map(\.phase) == [.dropped])
        model.sendAgain(id, sessionId: Self.working)
        let again = try #require(sent.all.last?.sentClientId)
        #expect(again != id)
        #expect(sent.all.last?.withoutClientId == .sendText(sessionId: Self.working, text: "run it again"))
        #expect(model.pendingInputs(for: Self.working).map(\.id) == [again])
        // Only a dropped or unconfirmed message is sent again.
        let count = sent.all.count
        model.sendAgain(again, sessionId: Self.working)
        model.sendAgain(Fixtures.id(99), sessionId: Self.working)
        #expect(sent.all.count == count)
    }

    /// ZF3 review: the host could not say whether the message landed (its write timed out).
    /// The chip reads dropped, so "Send again" goes under a new id, which the host takes;
    /// the same id would only be answered "may not have been sent" again. A chip that has
    /// an answer, or another request's failure, changes nothing.
    @Test func aMessageTheHostCannotConfirmIsSentAgainUnderANewId() throws {
        let model = makeModel()
        let id = try send("deploy it", on: model)
        let answered = try send("and tell me", on: model)
        model.apply(.inputState(sessionId: Self.working, clientId: answered, state: .queued))
        for clientId in [id, answered] {
            model.apply(.failure(HostError(
                .failed, message: "The message may not have been sent. Check the conversation before sending it again.",
                subject: HostErrorSubject(request: RequestName.sendText, sessionId: Self.working, itemId: clientId.uuidString))))
        }
        model.apply(.failure(HostError(.failed, message: "x", subject: HostErrorSubject(request: RequestName.sendText, sessionId: Self.working))))
        #expect(model.pendingChips(for: Self.working).map(\.phase) == [.dropped, .queued])
        model.sendAgain(id, sessionId: Self.working)
        let again = try #require(sent.all.last?.sentClientId)
        #expect(again != id)
        #expect(sent.all.last?.withoutClientId == .sendText(sessionId: Self.working, text: "deploy it"))
    }

    /// REV1 I1: a host that says it cannot know whether the message reached the agent
    /// (`outcomeUnknown`) never gets a "Not delivered" chip: it reads "May not have been
    /// sent", offers "Send again" under a new id, and the agent's later word replaces it.
    @Test func aMessageWhoseOutcomeIsUnknownIsNeverShownAsNotDelivered() throws {
        let model = makeModel()
        let (id, later, answered) = (try send("deploy it", on: model), try send("and test", on: model), try send("and tell me", on: model))
        model.apply(.inputState(sessionId: Self.working, clientId: answered, state: .queued))
        for clientId in [id, later, answered] {
            model.apply(.failure(HostError(
                .outcomeUnknown, message: "The message may not have been sent. Check the conversation before sending it again.",
                subject: HostErrorSubject(request: RequestName.sendText, sessionId: Self.working, itemId: clientId.uuidString))))
        }
        let chips = model.pendingChips(for: Self.working)
        #expect(chips.map(\.phase) == [.uncertain, .uncertain, .queued])
        #expect(chips.first?.offersSendAgain == true)
        #expect(PendingInputText.status(for: .uncertain, agentName: "Claude") == "May not have been sent: check the conversation")
        // The agent's word settles it.
        model.apply(.inputState(sessionId: Self.working, clientId: later, state: .delivered))
        #expect(model.pendingChips(for: Self.working).map(\.phase) == [.uncertain, .delivered, .queued])
        model.sendAgain(id, sessionId: Self.working)
        let again = try #require(sent.all.last?.sentClientId)
        #expect(again != id)
        #expect(sent.all.last?.withoutClientId == .sendText(sessionId: Self.working, text: "deploy it"))
    }

    /// Ruling: no answer for 2 s says "Sending…"; for 30 s, "Not confirmed". A host that
    /// has confirmed a message on this link gets "Send again" under the same `clientId`
    /// (it takes a repeated id once).
    @Test func aConfirmingHostGetsSendAgainUnderTheSameId() throws {
        let clock = TestClock()
        let model = makeModel(clock: clock)
        let first = try send("hello", on: model)
        model.apply(.inputState(sessionId: Self.working, clientId: first, state: .delivered))
        #expect(model.hostConfirmsInputs)
        let id = try send("are you there", on: model)
        #expect(model.pendingChips(for: Self.working).last?.phase == .fresh)
        clock.advance(AppModel.sendingAfter)
        model.tick()
        #expect(model.pendingChips(for: Self.working).last?.phase == .sending)
        #expect(model.pendingChips(for: Self.working).last?.offersSendAgain == false)
        model.sendAgain(id, sessionId: Self.working)
        #expect(sent.all.filter { $0.sentClientId == id }.count == 1)
        clock.advance(AppModel.unconfirmedAfter)
        model.tick()
        let chip = try #require(model.pendingChips(for: Self.working).last)
        #expect(chip.phase == .unconfirmed && chip.offersSendAgain)
        #expect(PendingInputText.action(for: chip) == "Send again")
        model.sendAgain(id, sessionId: Self.working)
        #expect(sent.all.filter { $0.sentClientId == id }.count == 2)
        #expect(model.pendingChips(for: Self.working).last?.phase == .fresh)
    }

    /// CRITICAL (review round 2): a host that never answers with `inputState` (today's
    /// engine) ignores `clientId`, so sending again would type the message twice.
    @Test func anOldHostGetsNoSendAgainForAnUnconfirmedMessage() throws {
        let clock = TestClock()
        let model = makeModel(clock: clock)
        let id = try send("are you there", on: model)
        clock.advance(AppModel.unconfirmedAfter)
        model.tick()
        let chip = try #require(model.pendingChips(for: Self.working).first)
        #expect(chip.phase == .unconfirmed && !chip.offersSendAgain)
        #expect(PendingInputText.action(for: chip) == nil)
        #expect(PendingInputText.status(for: chip.phase, agentName: "Codex") == "Not confirmed")
        model.sendAgain(id, sessionId: Self.working)
        #expect(sent.all.filter { $0.sentClientId == id }.count == 1)
        // A host that announces it confirms every message gets it before any answer.
        model.apply(hostFeatures: [.structuredSessions, .confirmsInput])
        #expect(model.pendingChips(for: Self.working).first?.offersSendAgain == true)
    }

    /// What the host showed on one link is learnt anew on the next.
    @Test func confirmingIsLearntPerLink() throws {
        let model = makeModel()
        let id = try send("x", on: model)
        model.apply(.inputState(sessionId: Self.working, clientId: id, state: .queued))
        #expect(model.hostConfirmsInputs)
        model.apply(.reconnecting(attempt: 1))
        #expect(!model.hostConfirmsInputs)
        // A state for a message this client no longer shows still proves it.
        model.apply(.connected)
        model.apply(.inputState(sessionId: Self.working, clientId: Fixtures.id(77), state: .queued))
        #expect(model.hostConfirmsInputs)
    }

    @Test func aDroppedChipStillOffersSendAgainAfterALinkReset() throws {
        let model = makeModel()
        let id = try send("again", on: model)
        model.apply(.inputState(sessionId: Self.working, clientId: id, state: .dropped))
        model.apply(.reconnecting(attempt: 1))
        model.apply(.connected)
        model.apply(.event(seq: 2, .snapshot(sessions: Fixtures.sessions, pending: [])))
        #expect(!model.hostConfirmsInputs)
        #expect(model.pendingChips(for: Self.working).first?.offersSendAgain == true)
    }

    /// An answer arriving while the link is not live is not trusted.
    @Test func anInputStateOffTheLiveLinkIsIgnored() throws {
        let model = makeModel()
        let id = try send("x", on: model)
        model.apply(.reconnecting(attempt: 1))
        model.apply(.inputState(sessionId: Self.working, clientId: id, state: .dropped))
        #expect(!model.hostConfirmsInputs)
        #expect(model.pendingInputs(for: Self.working).first?.state == nil)
    }

    @Test func aFailedLinkHidesSendAgain() throws {
        let model = makeModel()
        let id = try send("again", on: model)
        model.apply(.inputState(sessionId: Self.working, clientId: id, state: .dropped))
        #expect(model.pendingChips(for: Self.working).first?.offersSendAgain == true)
        model.apply(.failed("gone"))
        #expect(model.pendingChips(for: Self.working).first?.offersSendAgain == false)
    }

    @Test func aMessageToAnUnwatchedSessionGoesUnconfirmedToo() throws {
        let clock = TestClock()
        let model = makeModel(clock: clock)
        model.sendText(sessionId: Self.waiting, text: "for later")
        #expect(model.watchedSessionId == Self.working)
        clock.advance(AppModel.unconfirmedAfter)
        model.tick()
        #expect(model.pendingChips(for: Self.waiting).map(\.phase) == [.unconfirmed])
        // An answered chip does not depend on the clock.
        let id = try #require(model.pendingInputs(for: Self.waiting).first?.id)
        model.apply(.inputState(sessionId: Self.waiting, clientId: id, state: .queued))
        #expect(model.pendingChips(for: Self.waiting).map(\.phase) == [.queued])
    }

    @Test func sendAgainKeepsTheChipWhenNothingCouldGo() throws {
        let model = makeModel()
        let id = try send("run it again", on: model)
        model.apply(.inputState(sessionId: Self.working, clientId: id, state: .dropped))
        // A failed link takes nothing.
        model.apply(.failed("gone"))
        model.sendAgain(id, sessionId: Self.working)
        #expect(model.pendingInputs(for: Self.working).map(\.id) == [id])
        // Too many held messages take nothing either.
        model.apply(.reconnecting(attempt: 1))
        for n in 0..<HeldSends.capacity {
            model.sendText(sessionId: Self.waiting, text: "m\(n)")
        }
        model.sendAgain(id, sessionId: Self.working)
        #expect(model.pendingInputs(for: Self.working).map(\.id) == [id])
        #expect(model.heldSends.items.count == HeldSends.capacity)
        #expect(model.toast?.message == HeldSends.fullMessage)
    }

    @Test func sendAgainWhileReconnectingHoldsItAndTheChipGoes() throws {
        let model = makeModel()
        let id = try send("run it again", on: model)
        model.apply(.inputState(sessionId: Self.working, clientId: id, state: .dropped))
        model.apply(.reconnecting(attempt: 1))
        model.sendAgain(id, sessionId: Self.working)
        #expect(model.pendingInputs(for: Self.working).isEmpty)
        #expect(model.held(for: Self.working).map(\.text) == ["run it again"])
        // Sent anew: under a new id.
        #expect(model.held(for: Self.working).first?.id != id)
    }

    @Test func takingBackWaitsForTheHostThenAppendsTheText() throws {
        let model = makeModel()
        let id = try send("never mind", on: model)
        model.apply(.inputState(sessionId: Self.working, clientId: id, state: .queued))
        model.composerDraft = "something new"
        model.cancelSent(id, sessionId: Self.working)
        #expect(sent.all.last == .cancelInput(sessionId: Self.working, clientId: id))
        #expect(model.pendingChips(for: Self.working).map(\.phase) == [.takingBack])
        // Asked twice, it is sent once.
        model.cancelSent(id, sessionId: Self.working)
        #expect(sent.all.filter { $0 == .cancelInput(sessionId: Self.working, clientId: id) }.count == 1)
        #expect(model.composerDraft == "something new")
        model.apply(.inputState(sessionId: Self.working, clientId: id, state: .dropped))
        #expect(model.pendingInputs(for: Self.working).isEmpty)
        #expect(model.composerDraft == "something new\nnever mind")
    }

    @Test func aTakenBackMessageFillsAnEmptyComposerAsItWas() throws {
        let model = makeModel()
        let id = try send("never mind", on: model)
        model.apply(.inputState(sessionId: Self.working, clientId: id, state: .queued))
        model.cancelSent(id, sessionId: Self.working)
        model.apply(.inputState(sessionId: Self.working, clientId: id, state: .dropped))
        #expect(model.composerDraft == "never mind")
    }

    @Test func aTakeBackTheAgentBeatKeepsTheChipAsDelivered() throws {
        let model = makeModel()
        let id = try send("never mind", on: model)
        model.apply(.inputState(sessionId: Self.working, clientId: id, state: .queued))
        model.cancelSent(id, sessionId: Self.working)
        model.apply(.inputState(sessionId: Self.working, clientId: id, state: .queued))
        #expect(model.pendingChips(for: Self.working).map(\.phase) == [.takingBack])
        model.apply(.inputState(sessionId: Self.working, clientId: id, state: .delivered))
        #expect(model.pendingChips(for: Self.working).map(\.phase) == [.delivered])
        #expect(model.composerDraft.isEmpty)
    }

    /// A take-back whose answer was lost with the link can be asked again.
    @Test func aTakeBackIsForgottenWhenTheLinkDropsOrASnapshotArrives() throws {
        let model = makeModel()
        let id = try send("never mind", on: model)
        model.apply(.inputState(sessionId: Self.working, clientId: id, state: .queued))
        model.cancelSent(id, sessionId: Self.working)
        model.apply(.reconnecting(attempt: 1))
        #expect(model.pendingChips(for: Self.working).map(\.phase) == [.queued])
        model.apply(.connected)
        model.cancelSent(id, sessionId: Self.working)
        #expect(model.pendingChips(for: Self.working).map(\.phase) == [.takingBack])
        model.apply(.event(seq: 2, .snapshot(sessions: Fixtures.sessions, pending: [])))
        #expect(model.pendingChips(for: Self.working).map(\.phase) == [.queued])
        #expect(sent.all.filter { $0 == .cancelInput(sessionId: Self.working, clientId: id) }.count == 2)
    }

    /// Review round 2: a refused send (too many held messages) never loses the text.
    @Test func tooManyHeldMessagesKeepTheDraft() throws {
        let model = makeModel()
        model.apply(.reconnecting(attempt: 1))
        for n in 0..<HeldSends.capacity {
            model.sendText(sessionId: Self.waiting, text: "m\(n)")
        }
        model.composerDraft = "keep me"
        model.sendComposer()
        #expect(model.composerDraft == "keep me")
        #expect(!model.sendText(sessionId: Self.working, text: "x"))
        #expect(!model.sendText(sessionId: Self.working, text: "  "))
    }

    @Test func takingBackNeedsAQueuedMessageAndALiveLink() throws {
        let model = makeModel()
        let id = try send("never mind", on: model)
        model.cancelSent(id, sessionId: Self.working)
        #expect(!sent.all.contains(.cancelInput(sessionId: Self.working, clientId: id)))
        model.apply(.inputState(sessionId: Self.working, clientId: id, state: .queued))
        model.apply(.reconnecting(attempt: 1))
        model.cancelSent(id, sessionId: Self.working)
        model.cancelSent(Fixtures.id(99), sessionId: Self.working)
        #expect(!sent.all.contains(.cancelInput(sessionId: Self.working, clientId: id)))
        #expect(model.pendingChips(for: Self.working).map(\.phase) == [.queued])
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
        #expect(PendingInputText.status(for: .fresh, agentName: "Claude") == nil)
        #expect(PendingInputText.status(for: .sending, agentName: "Claude") == "Sending…")
        #expect(PendingInputText.status(for: .unconfirmed, agentName: "Claude") == "Not confirmed")
        #expect(PendingInputText.status(for: .queued, agentName: "Codex") == "Codex reads it after the current step")
        #expect(PendingInputText.status(for: .delivered, agentName: "Claude") == "Delivered into the current step")
        #expect(PendingInputText.status(for: .dropped, agentName: "Claude") == "Not delivered: the turn was stopped")
        #expect(PendingInputText.status(for: .takingBack, agentName: "Claude") == "Taking back…")
        let chip = { (phase: PendingPhase, offers: Bool) in
            PendingChip(input: SentInput(id: Fixtures.id(1), text: "x", sentAt: Fixtures.now), phase: phase, offersSendAgain: offers)
        }
        #expect(PendingInputText.action(for: chip(.queued, false)) == "Take back")
        #expect(PendingInputText.action(for: chip(.dropped, true)) == "Send again")
        #expect(PendingInputText.action(for: chip(.dropped, false)) == nil)
        #expect(PendingInputText.action(for: chip(.unconfirmed, true)) == "Send again")
        #expect(PendingInputText.action(for: chip(.unconfirmed, false)) == nil)
        #expect(PendingInputText.action(for: chip(.uncertain, true)) == "Send again")
        #expect(PendingInputText.symbol(for: .uncertain) == "exclamationmark.circle")
        #expect(PendingInputText.isWarning(.uncertain))
        #expect([PendingPhase.fresh, .sending, .delivered, .takingBack].allSatisfy { PendingInputText.action(for: chip($0, true)) == nil })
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
        #expect(model.pendingChips(for: ComposeModelTests.working).map(\.phase) == [.takingBack])
    }
}

/// Review round 2: the other senders keep their text when the held messages refuse it.
@MainActor
struct RefusedSendTests {
    /// Fills the held messages while the link comes back.
    func fill(_ model: AppModel, session: String) {
        model.apply(.reconnecting(attempt: 1))
        for n in 0..<HeldSends.capacity {
            model.sendText(sessionId: session, text: "m\(n)")
        }
    }

    @Test func theReviewAskKeepsItsTextAndStaysOpen() throws {
        let model = ReviewFixtures.openModel(sent: SentMessages())
        let review = try #require(model.review)
        fill(model, session: ReviewFixtures.session)
        review.askDraft = "rename this"
        model.sendReviewAsk()
        #expect(model.review != nil)
        #expect(review.askDraft == "rename this")
    }

    @Test func aFailedLinkKeepsTheReviewAskOpenWithItsText() throws {
        let model = ReviewFixtures.openModel(sent: SentMessages())
        let review = try #require(model.review)
        model.apply(.failed("gone"))
        review.askDraft = "rename this"
        model.sendReviewAsk()
        #expect(model.review != nil)
        #expect(review.askDraft == "rename this")
        #expect(!model.sendText(sessionId: ReviewFixtures.session, text: "x"))
    }

    @Test func anAttachmentMessageKeepsItsDraft() {
        let base = ComposeModelTests()
        let model = base.makeModel()
        model.composerDraft = "look"
        fill(model, session: ComposeModelTests.waiting)
        model.finishAttachmentSend(ComposeModelTests.working, draft: "look", paths: ["/studio/att/x.png"])
        #expect(model.composerDraft == "look")
    }
}

/// Text a take-back adds while the user types keeps their caret and selection.
@MainActor
struct ComposerAppendTests {
    func coordinator(_ text: String) -> ComposerEditorCoordinator {
        let editor = ComposerEditor(text: .constant(text), isFocused: .constant(false), onSubmit: {}, onCommand: { _ in false })
        return ComposerEditorCoordinator(parent: editor)
    }

    @Test func appendedTextKeepsTheSelection() {
        let coordinator = coordinator("hello world")
        coordinator.textView.setSelectedRange(NSRange(location: 2, length: 3))
        coordinator.show("hello world\nnever mind")
        #expect(coordinator.textView.string == "hello world\nnever mind")
        #expect(coordinator.textView.selectedRange() == NSRange(location: 2, length: 3))
    }

    @Test func otherTextReplacesWhatIsShown() {
        let coordinator = coordinator("hello")
        coordinator.show("bye")
        #expect(coordinator.textView.string == "bye")
        coordinator.show("bye")
        let empty = self.coordinator("")
        empty.show("first")
        #expect(empty.textView.string == "first")
    }
}
