import Foundation
import MCClient
import MCProtocol
import Synchronization
import Testing
@testable import MCUI

/// A wall clock the test moves by hand.
final class OfflineTestClock: Sendable {
    private let date = Mutex(Fixtures.now)
    var now: Date { date.withLock { $0 } }
    func advance(_ seconds: TimeInterval) { date.withLock { $0 += seconds } }
}

@Suite struct OfflineQueueTests {
    private func text(_ n: Int, at date: Date = Fixtures.now, session: String = "s-1") -> QueuedAction {
        QueuedAction(kind: .sendText(sessionId: session, text: "m\(n)", clientId: Fixtures.id(n)), queuedAt: date, label: "m\(n)")
    }

    private func verdict(_ n: Int) -> QueuedAction {
        let record = Fixtures.decision(n, session: "s-1", headline: "h", detail: "d", age: 0)
        return QueuedAction(kind: .decide(record, verdict: .allow, message: nil), queuedAt: Fixtures.now, label: "v\(n)")
    }

    @Test func keepsOrderAndRefusesBeyondCapacity() throws {
        var queue = OfflineQueue()
        for n in 0..<OfflineQueue.capacity {
            queue = try #require(queue.adding(text(n)))
        }
        #expect(queue.isFull)
        #expect(queue.adding(text(99)) == nil)
        #expect(queue.items.map(\.label) == (0..<OfflineQueue.capacity).map { "m\($0)" })
        let shorter = queue.removing(queue.items[3].id)
        #expect(shorter.items.count == OfflineQueue.capacity - 1)
        #expect(!shorter.items.contains { $0.label == "m3" })
    }

    @Test func prunesExpiredMessagesStaleVerdictsAndGoneSessions() {
        let old = text(1, at: Fixtures.ago(OfflineQueue.messageLifetime))
        let fresh = text(2, at: Fixtures.ago(OfflineQueue.messageLifetime - 1))
        let gone = text(3, session: "s-gone")
        let live = verdict(4)
        let stale = verdict(5)
        let queue = OfflineQueue(items: [old, live, fresh, gone, stale])
        let (kept, dropped) = queue.pruned(
            now: Fixtures.now, isPending: { $0 == Fixtures.id(4) }, hasSession: { $0 == "s-1" })
        #expect(kept.items == [live, fresh])
        #expect(dropped == [old, gone, stale])
        #expect(kept.decisionIds == [Fixtures.id(4)])
        #expect(OfflineQueue().pruned(now: Fixtures.now, isPending: { _ in true }, hasSession: { _ in true }).dropped.isEmpty)
    }

    @Test func eachActionKnowsWhatItSends() {
        #expect(text(1).message == .sendText(sessionId: "s-1", text: "m1", clientId: Fixtures.id(1)))
        // A message's mentions go with it.
        let file = Mention(kind: .file, name: "README.md", path: "README.md")
        let mentioned = QueuedAction(
            kind: .sendText(sessionId: "s-1", text: "see @README.md", clientId: Fixtures.id(2), mentions: [file]),
            queuedAt: Fixtures.now, label: "see")
        #expect(mentioned.message == .sendText(sessionId: "s-1", text: "see @README.md", clientId: Fixtures.id(2), mentions: [file]))
        #expect(text(1).decisionId == nil)
        #expect(verdict(4).message == .decide(id: Fixtures.id(4), verdict: .allow, message: nil))
        #expect(verdict(4).sessionId == "s-1")
    }
}

/// G3: what the user does while the host is unreachable.
@MainActor
struct OfflineModelTests {
    let sent = SentMessages()
    let clock = OfflineTestClock()

    func makeModel() -> AppModel {
        let (sent, clock) = (sent, clock)
        let model = AppModel(now: Fixtures.now, clock: { clock.now })
        model.onSend = { sent.record($0) }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: Fixtures.decisions)))
        return model
    }

    func reconnect(_ model: AppModel, pending: [DecisionRecord] = Fixtures.decisions, sessions: [SessionInfo] = Fixtures.sessions) {
        model.apply(.connected)
        model.apply(.event(seq: 10, .snapshot(sessions: sessions, pending: pending)))
    }

    var session: String { Fixtures.sessions[0].id }

    @Test func verdictsAndMessagesWaitWhileReconnectingThenGoInOrder() {
        let model = makeModel()
        model.apply(.reconnecting(attempt: 1))
        #expect(model.isQueueing)
        #expect(model.canDecide)
        model.decide(id: Fixtures.id(1), verdict: .allow)
        model.sendText(sessionId: session, text: "keep going")
        model.decide(id: Fixtures.id(2), verdict: .deny, message: " not now ")
        #expect(sent.all.isEmpty)
        #expect(model.queuedActions.count == 3)
        #expect(model.queuedActions[0].label.hasPrefix("Approve “"))
        #expect(model.queuedActions[1].label.hasPrefix("Message to "))
        #expect(model.queuedActions[2].label.hasPrefix("Deny “"))
        #expect(!model.pending.contains { $0.id == Fixtures.id(1) })
        // A queued verdict cannot be given twice, and waits through the clock's ticks.
        model.decide(id: Fixtures.id(1), verdict: .deny)
        model.tick()
        #expect(model.queuedActions.count == 3)

        reconnect(model)
        #expect(sent.all.map(\.withoutClientId) == [
            .decide(id: Fixtures.id(1), verdict: .allow, message: nil),
            .sendText(sessionId: session, text: "keep going"),
            .decide(id: Fixtures.id(2), verdict: .deny, message: "not now"),
        ])
        #expect(model.queuedActions.isEmpty)
        #expect(model.inFlight[Fixtures.id(1)] == InFlightVerdict(
            record: Fixtures.decisions[0], verdict: .allow, message: nil, resendable: true))
        #expect(!model.pending.contains { $0.id == Fixtures.id(1) })
    }

    @Test func theSnapshotMayComeBeforeTheConnectedState() {
        let model = makeModel()
        model.apply(.reconnecting(attempt: 1))
        model.sendText(sessionId: session, text: "hi")
        model.apply(.event(seq: 10, .snapshot(sessions: Fixtures.sessions, pending: Fixtures.decisions)))
        #expect(sent.all.isEmpty)
        model.apply(.connected)
        #expect(sent.all.map(\.withoutClientId) == [.sendText(sessionId: session, text: "hi")])
    }

    @Test func aVerdictForADecisionResolvedMeanwhileIsDropped() throws {
        let model = makeModel()
        model.apply(.reconnecting(attempt: 1))
        model.decide(id: Fixtures.id(1), verdict: .allow)
        model.decide(id: Fixtures.id(2), verdict: .allow)
        reconnect(model, pending: Array(Fixtures.decisions.dropFirst(2)))
        #expect(sent.all.isEmpty)
        #expect(model.queuedActions.isEmpty)
        #expect(model.toast?.message == "2 queued actions were no longer possible and were not sent.")
    }

    @Test func aDecisionResolvedElsewhereDropsItsQueuedVerdict() throws {
        let model = makeModel()
        model.apply(.reconnecting(attempt: 1))
        model.decide(id: Fixtures.id(1), verdict: .deny)
        // A replay that it is still pending keeps it hidden and queued.
        model.apply(.event(seq: 2, .decisionCreated(Fixtures.decisions[0])))
        model.apply(.event(seq: 3, .decisionResolved(Fixtures.decisions[0])))
        #expect(!model.pending.contains { $0.id == Fixtures.id(1) })
        #expect(model.queuedActions.count == 1)
        let allowed = Fixtures.decision(1, session: Fixtures.decisions[0].sessionId, headline: "x", detail: "y", age: 0, status: .allowed)
        model.apply(.event(seq: 4, .decisionResolved(allowed)))
        #expect(model.queuedActions.isEmpty)
        #expect(try #require(model.toast?.message).hasSuffix("Your queued verdict was dropped."))
        // Resolving something that was never queued says nothing more.
        model.dismissToast()
        model.apply(.event(seq: 5, .decisionResolved(
            Fixtures.decision(2, session: Fixtures.decisions[1].sessionId, headline: "x", detail: "y", age: 0, status: .denied))))
        #expect(model.toast == nil)
    }

    @Test func messagesExpireAfterTenMinutesAndWithTheirSession() throws {
        let model = makeModel()
        model.apply(.reconnecting(attempt: 1))
        model.sendText(sessionId: session, text: "old")
        clock.advance(OfflineQueue.messageLifetime)
        model.tick()
        #expect(model.queuedActions.isEmpty)
        #expect(try #require(model.toast?.message).hasPrefix("Not sent: Message to "))

        model.sendText(sessionId: Fixtures.sessions[1].id, text: "bye")
        model.apply(.event(seq: 2, .sessionRemoved(id: Fixtures.sessions[1].id)))
        #expect(model.queuedActions.isEmpty)
        model.tick()
    }

    @Test func cancellingAQueuedVerdictBringsTheCardBack() {
        let model = makeModel()
        model.apply(.reconnecting(attempt: 1))
        model.decide(id: Fixtures.id(1), verdict: .allow)
        model.sendText(sessionId: session, text: "note")
        model.cancelQueued(model.queuedActions[0].id)
        #expect(model.pending.contains { $0.id == Fixtures.id(1) })
        model.cancelQueued(model.queuedActions[0].id)
        #expect(model.queuedActions.isEmpty)
        model.cancelQueued(UUID())
        reconnect(model)
        #expect(sent.all.isEmpty)
    }

    @Test func aFullQueueRefusesWithAToast() {
        let model = makeModel()
        model.apply(.reconnecting(attempt: 1))
        for n in 0..<OfflineQueue.capacity {
            model.sendText(sessionId: session, text: "m\(n)")
        }
        model.sendText(sessionId: session, text: "one too many")
        #expect(model.toast?.message == AppModel.queueFullMessage)
        model.dismissToast()
        model.decide(id: Fixtures.id(1), verdict: .allow)
        #expect(model.toast?.message == AppModel.queueFullMessage)
        #expect(model.pending.contains { $0.id == Fixtures.id(1) })
    }

    @Test func aFailedConnectionQueuesNothing() {
        let model = makeModel()
        model.apply(.failed("update"))
        #expect(!model.isQueueing)
        #expect(!model.canDecide)
        // Nothing is queued or sent, and the caller is told so (it keeps the text).
        #expect(!model.sendText(sessionId: session, text: "x"))
        #expect(model.queuedActions.isEmpty)
        #expect(sent.all.isEmpty)
    }

    @Test func offlineSinceMarksStateThatIsNoLongerLive() {
        let model = AppModel(now: Fixtures.now, clock: { [clock] in clock.now })
        model.apply(.reconnecting(attempt: 1))
        #expect(model.offlineSince == nil)
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.apply(latency: .milliseconds(30))
        #expect(model.latency == .milliseconds(30))
        clock.advance(60)
        model.apply(.reconnecting(attempt: 1))
        #expect(model.offlineSince == Fixtures.now.addingTimeInterval(60))
        #expect(model.latency == nil)
        model.apply(latency: .milliseconds(30))
        #expect(model.latency == nil)
        model.apply(.reconnecting(attempt: 2))
        #expect(model.offlineSince == Fixtures.now.addingTimeInterval(60))
        reconnect(model)
        #expect(model.offlineSince == nil)
    }

    @Test func aCachedStateShowsUntilTheHostAnswers() {
        let model = AppModel(now: Fixtures.now, clock: { [clock] in clock.now })
        let cached = CachedState(
            savedAt: Fixtures.ago(600), host: "studio", sessions: Fixtures.sessions, pending: Fixtures.decisions,
            resolved: Fixtures.decided, timelines: [CachedTimeline(sessionId: "s-1", items: [], viewedAt: Fixtures.now)]
        )
        model.restore(cached)
        #expect(model.offlineSince == Fixtures.ago(600))
        #expect(model.pending.count == Fixtures.decisions.count)
        #expect(model.decided.count == Fixtures.decided.count)

        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: [], pending: [])))
        model.restore(cached)
        #expect(model.sessions.isEmpty)
        #expect(model.offlineSince == nil)
    }

    @Test func theCacheHoldsWhatIsOnScreenIncludingQueuedCards() {
        let model = makeModel()
        model.apply(.reconnecting(attempt: 1))
        model.decide(id: Fixtures.id(1), verdict: .allow)
        model.sendText(sessionId: session, text: "later")
        let timeline = CachedTimeline(sessionId: "s-1", items: [], viewedAt: Fixtures.now)
        let state = model.cacheState(host: "studio", timelines: [timeline])
        #expect(state.savedAt == Fixtures.now)
        #expect(Set(state.pending.map(\.id)) == Set(Fixtures.decisions.map(\.id)))
        #expect(state.sessions == model.sessions)
        #expect(state.timelines == [timeline])
        #expect(state.host == "studio")
    }
}
