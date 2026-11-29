import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// Return draws the user's bubble before the host answers (spec §8a.1): the echo stays at
/// the tail of the conversation until the host's item for it comes, which then takes the
/// host's place for it. Nothing about an echo can be rewound to or forked from.
@MainActor
struct EchoModelTests {
    /// A working Codex session and an idle Claude one (`Fixtures.sessions`).
    static let working = ComposerIsolationTests.working
    let sent = SentMessages()
    let clock = TestClock()

    /// Connected, showing `working` with its conversation watched and answered.
    func makeModel() -> AppModel {
        let (sent, clock) = (sent, clock)
        let model = AppModel(now: clock.date, clock: { clock.date })
        model.onSend = { sent.record($0) }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.show(.sessions)
        model.select(session: Self.working)
        model.apply(.timeline(sessionId: Self.working, items: TimelineFixtures.short, reset: true))
        return model
    }

    func send(_ text: String, on model: AppModel) throws -> UUID {
        model.setComposerDraft(text, for: Self.working)
        model.sendComposer()
        return try #require(sent.all.last?.sentClientId)
    }

    func ids(_ model: AppModel) -> [String] {
        model.timelines[Self.working]?.visibleRows.map(\.id) ?? []
    }

    func store(_ model: AppModel) throws -> TimelineStore {
        try #require(model.timelines[Self.working])
    }

    func user(_ id: UUID, _ text: String) -> TimelineItem {
        TimelineItem(id: id.uuidString.lowercased(), at: clock.date, kind: .userMessage(text: text))
    }

    func assistant(_ id: String) -> TimelineItem {
        TimelineItem(id: id, at: clock.date, kind: .assistantText(text: "working on it"))
    }

    func tool(_ id: String) -> TimelineItem {
        TimelineItem(id: id, at: clock.date, kind: .toolCall(ToolCall(toolUseId: id, name: "Bash", summary: "ls", status: .succeeded)))
    }

    func timeline(_ items: [TimelineItem], reset: Bool = false, on model: AppModel) {
        model.apply(.timeline(sessionId: Self.working, items: items, reset: reset))
    }

    // MARK: Drawing

    @Test func theBubbleAppearsBeforeTheHostAnswers() throws {
        let model = makeModel()
        let before = sent.all.count
        let id = try send("also do this", on: model)
        let echo = id.uuidString.lowercased()
        #expect(try store(model).visibleRows.last == .user(id: echo, at: clock.date, text: "also do this"))
        #expect(try store(model).isLocal(echo))
        // One message; nothing waited for.
        #expect(sent.all.count == before + 1)
        #expect(model.composerDraft(for: Self.working).isEmpty)
    }

    /// Mid-turn: the agent's rows arrive above the echo; the host's own order wins once it
    /// confirms (`a1, a2, user`).
    @Test func theHostsItemTakesTheHostsPlace() throws {
        let model = makeModel()
        let id = try send("also do this", on: model)
        let echo = id.uuidString.lowercased()
        timeline([assistant("a1")], on: model)
        #expect(ids(model).suffix(2) == ["a1", echo])
        timeline([assistant("a2"), user(id, "also do this")], on: model)
        #expect(ids(model).suffix(3) == ["a1", "a2", echo])
        #expect(try !store(model).isLocal(echo))
        #expect(try store(model).rowIdentityChanges == 0)
        #expect(try store(model).lastId == echo)
        #expect(model.pendingChips(for: Self.working).isEmpty)
    }

    /// Two messages waiting: the host's item for the first ends its echo only.
    @Test func eachEchoWaitsForItsOwnItem() throws {
        let model = makeModel()
        let first = try send("one", on: model)
        let second = try send("two", on: model)
        timeline([user(first, "one")], on: model)
        #expect(try !store(model).isLocal(first.uuidString.lowercased()))
        #expect(try store(model).isLocal(second.uuidString.lowercased()))
        #expect(model.pendingChips(for: Self.working).map(\.id) == [second])
    }

    /// Tool strips on either side: the echo never splits or joins a strip while it waits,
    /// and the host's item ends one strip and the next call starts another.
    @Test func anEchoBetweenToolStripsKeepsThemApart() throws {
        let model = makeModel()
        timeline([tool("t1")], on: model)
        let id = try send("check the logs too", on: model)
        let echo = id.uuidString.lowercased()
        timeline([tool("t2")], on: model)
        // Waiting: one strip (the host has not placed the message yet), echo below it.
        #expect(ids(model).suffix(2) == ["t1", echo])
        timeline([user(id, "check the logs too"), tool("t3")], on: model)
        #expect(ids(model).suffix(3) == ["t1", echo, "t3"])
        guard case .tools(_, let calls) = try store(model).visibleRows.first(where: { $0.id == "t1" }) else {
            Issue.record("no strip")
            return
        }
        #expect(calls.map(\.id) == ["t1", "t2"])
    }

    /// A host that names the user's item its own way: the echo gives way to its row.
    @Test func aHostItemOfAnotherIdShowsTheMessageOnce() throws {
        let model = makeModel()
        _ = try send("also do this", on: model)
        timeline([TimelineItem(id: "host-1", at: clock.date, kind: .userMessage(text: "also do this"))], on: model)
        let users = try store(model).visibleRows.filter { if case .user(_, _, "also do this") = $0 { true } else { false } }
        #expect(users.map(\.id) == ["host-1"])
    }

    @Test func anEchoUnconfirmedForTwoSecondsSaysSo() throws {
        let model = makeModel()
        let id = try send("also do this", on: model)
        let echo = id.uuidString.lowercased()
        #expect(model.pendingChips(for: Self.working).first { $0.input.itemId == echo }?.phase == .fresh)
        clock.advance(2.1)
        model.tick()
        #expect(model.pendingChips(for: Self.working).first { $0.input.itemId == echo }?.phase == .sending)
        model.apply(.inputState(sessionId: Self.working, clientId: id, state: .dropped))
        let chip = try #require(model.pendingChips(for: Self.working).first { $0.input.itemId == echo })
        #expect(chip.phase == .dropped && chip.offersSendAgain)
        // Sent again under a new id: the old echo goes, the new one is drawn last.
        model.sendAgain(id, sessionId: Self.working)
        let again = try #require(sent.all.last?.sentClientId)
        #expect(again != id)
        #expect(!ids(model).contains(echo))
        #expect(ids(model).last == again.uuidString.lowercased())
    }

    /// Sent again under the same id (a confirming host), the echo stays where it is.
    @Test func sendingAgainUnderTheSameIdKeepsTheEcho() throws {
        let model = makeModel()
        let first = try send("first", on: model)
        model.apply(.inputState(sessionId: Self.working, clientId: first, state: .delivered))
        let id = try send("are you there", on: model)
        clock.advance(AppModel.unconfirmedAfter)
        model.tick()
        model.sendAgain(id, sessionId: Self.working)
        #expect(try store(model).rowIdentityChanges == 0)
        #expect(ids(model).last == id.uuidString.lowercased())
    }

    @Test func aTakenBackMessageLeavesTheConversation() throws {
        let model = makeModel()
        let id = try send("never mind", on: model)
        model.apply(.inputState(sessionId: Self.working, clientId: id, state: .queued))
        model.cancelSent(id, sessionId: Self.working)
        model.apply(.inputState(sessionId: Self.working, clientId: id, state: .dropped))
        #expect(!ids(model).contains(id.uuidString.lowercased()))
        #expect(model.composerDraft(for: Self.working) == "never mind")
    }

    /// The turn ends before the host's item comes: the echo stays (as a plain bubble) until
    /// the item takes it over, so it never blinks out.
    @Test func aSettledMessageKeepsItsEchoUntilItsItem() throws {
        let model = makeModel()
        let id = try send("noted", on: model)
        let echo = id.uuidString.lowercased()
        model.apply(.inputState(sessionId: Self.working, clientId: id, state: .delivered))
        let idle = try #require(Fixtures.sessions.first { $0.id == Self.working })
            .with(status: .waitingOnMe, lastActivity: Fixtures.now)
        model.apply(.event(seq: 2, .sessionUpdated(idle)))
        #expect(model.pendingChips(for: Self.working).isEmpty)
        #expect(try store(model).isLocal(echo))
        timeline([user(id, "noted")], on: model)
        #expect(ids(model).filter { $0 == echo }.count == 1)
        #expect(try !store(model).isLocal(echo))
        // A reset drops an echo whose message has no chip any more.
        let other = try send("second", on: model)
        model.apply(.inputState(sessionId: Self.working, clientId: other, state: .delivered))
        model.apply(.event(seq: 3, .sessionUpdated(idle)))
        timeline(TimelineFixtures.short, reset: true, on: model)
        #expect(!ids(model).contains(other.uuidString.lowercased()))
    }

    /// An ended session's echoes go with its chips.
    @Test func anEndedSessionKeepsNoEcho() throws {
        let model = makeModel()
        _ = try send("bye", on: model)
        let rest = Fixtures.sessions.filter { $0.id != Self.working }
        model.apply(.event(seq: 2, .snapshot(sessions: rest, pending: [])))
        #expect(try store(model).echoIds.isEmpty)
    }

    // MARK: The link

    /// Queued while the link was coming back, sent on reconnect, then named by a reset:
    /// one row.
    @Test func aQueuedMessageFlushedOnReconnectIsShownOnce() throws {
        let model = makeModel()
        model.apply(.reconnecting(attempt: 1))
        model.setComposerDraft("while away", for: Self.working)
        model.sendComposer()
        #expect(try store(model).echoIds.isEmpty)
        model.apply(.connected)
        model.apply(.event(seq: 2, .snapshot(sessions: Fixtures.sessions, pending: [])))
        let id = try #require(sent.all.last?.sentClientId)
        let echo = id.uuidString.lowercased()
        #expect(try store(model).isLocal(echo))
        timeline(TimelineFixtures.short + [user(id, "while away")], reset: true, on: model)
        #expect(ids(model).filter { $0 == echo }.count == 1)
        #expect(try store(model).echoIds.isEmpty)
    }

    /// Sent, then the link dropped and a reset came back without it: it may never have
    /// arrived, so its echo stays with "Send again".
    @Test func aMessageLostWithTheLinkKeepsItsEchoAndSendAgain() throws {
        let model = makeModel()
        let id = try send("did this arrive", on: model)
        let echo = id.uuidString.lowercased()
        model.apply(.reconnecting(attempt: 1))
        model.apply(.connected)
        model.apply(.event(seq: 2, .snapshot(sessions: Fixtures.sessions, pending: [])))
        timeline(TimelineFixtures.short, reset: true, on: model)
        #expect(try store(model).isLocal(echo))
        // The host confirms messages on this link; with no answer for this one, Send again.
        model.apply(.inputState(sessionId: Self.working, clientId: Fixtures.id(99), state: .delivered))
        clock.advance(AppModel.unconfirmedAfter)
        model.tick()
        let chip = try #require(model.pendingChips(for: Self.working).first { $0.input.itemId == echo })
        #expect(chip.phase == .unconfirmed && chip.offersSendAgain)
    }

    // MARK: Rewind and fork

    @Test func anEchoIsNoRewindOrForkTarget() throws {
        let model = makeModel()
        model.apply(.event(seq: 2, .sessionUpdated(
            try #require(Fixtures.sessions.first { $0.id == Self.working }).with(status: .idle, lastActivity: Fixtures.now))))
        let id = try send("not yet in the agent's conversation", on: model)
        let echo = id.uuidString.lowercased()
        let before = sent.all.count
        model.rewindFiles(to: echo, sessionId: Self.working)
        model.rewindConversation(to: echo, sessionId: Self.working)
        model.fork(from: echo, sessionId: Self.working)
        #expect(sent.all.count == before)
        #expect(model.rewind == nil)
        // The rewind row goes back to the newest message the host has.
        #expect(model.rewind(.conversation, sessionId: Self.working))
        #expect(model.rewind?.itemId == "u-1")
        #expect(model.hostRows(of: "s-unknown").isEmpty)
    }
}
