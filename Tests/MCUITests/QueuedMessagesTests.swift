import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// Messages the agent has not read yet: queued until the timeline has them.
struct QueuedMessagesValueTests {
    typealias F = TimelineFixtures

    static func queued(_ text: String, at seconds: TimeInterval = 0) -> QueuedMessage {
        QueuedMessage(text: text, queuedAt: F.at(seconds))
    }

    @Test func normalizingTrimsAndFoldsWhitespace() {
        #expect(QueuedMessages.normalize("  fix\n\n the   bug\t ") == "fix the bug")
        #expect(QueuedMessages.normalize(" \n ").isEmpty)
    }

    @Test func aMatchingUserMessageDeliversTheOldestQueuedOneFirst() {
        let first = Self.queued("yes")
        let second = Self.queued("yes", at: 5)
        let messages = QueuedMessages().adding(first, to: "s").adding(second, to: "s")
        let after = messages.matching([F.user("u-1", 10, " yes\n")], in: "s")
        #expect(after.messages(for: "s") == [second])
        // The same item sent again (a reset) never matches twice.
        #expect(after.matching([F.user("u-1", 10, "yes")], in: "s") == after)
        #expect(after.matching([F.user("u-2", 11, "yes")], in: "s").messages(for: "s").isEmpty)
    }

    @Test func onlyUserMessagesWithTheSameTextFromAfterTheQueueTimeMatch() {
        let message = Self.queued("run the tests", at: 100)
        let messages = QueuedMessages().adding(message, to: "s")
        let unrelated: [TimelineItem] = [
            F.assistant("a-1", 120, "run the tests"),
            F.user("u-old", 100 - QueuedMessages.clockTolerance - 1, "run the tests"),
            F.user("u-2", 120, "run the linter"),
        ]
        #expect(messages.matching(unrelated, in: "s") == messages)
        // Another session's timeline never matches it.
        #expect(messages.matching([F.user("u-3", 120, "run the tests")], in: "t") == messages)
        // A host clock a little behind still matches.
        let skewed = messages.matching([F.user("u-4", 100 - QueuedMessages.clockTolerance, "run the tests")], in: "s")
        #expect(skewed.messages(for: "s").isEmpty)
        #expect(skewed.bySession["s"] == nil)
    }

    @Test func aSessionKeepsItsNewestQueuedMessages() {
        var messages = QueuedMessages()
        for n in 0...QueuedMessages.perSession {
            messages = messages.adding(Self.queued("m\(n)", at: TimeInterval(n)), to: "s")
        }
        #expect(messages.messages(for: "s").count == QueuedMessages.perSession)
        #expect(messages.messages(for: "s").first?.text == "m1")
    }

    @Test func keepingDropsOtherSessions() {
        let messages = QueuedMessages().adding(Self.queued("a"), to: "s").adding(Self.queued("b"), to: "t")
            .matching([F.user("u-1", 1, "a")], in: "s")
        let kept = messages.keeping { $0 == "t" }
        #expect(kept.messages(for: "t").map(\.text) == ["b"])
        #expect(kept.messages(for: "s").isEmpty)
    }

    @Test func aMessageIsStaleAfterFiveMinutes() {
        let message = Self.queued("hi")
        #expect(!message.isStale(now: F.at(QueuedMessages.staleAfter - 1)))
        #expect(message.isStale(now: F.at(QueuedMessages.staleAfter)))
    }

    @Test func captionsNameTheAgent() {
        #expect(QueuedText.caption(agentName: "Codex") == "Queued — Codex will read it after the current step")
        #expect(QueuedText.accessibilityLabel("hi", stale: false, agentName: "Claude") == "Queued, not yet read by Claude: hi")
        #expect(QueuedText.accessibilityLabel("hi", stale: true, agentName: "Claude")
            == "May not have been received, not yet read by Claude: hi")
    }
}

@MainActor
struct QueuedMessagesModelTests {
    typealias F = TimelineFixtures
    let sent = SentMessages()
    let clock = ManualClock()

    func makeModel(connection: ConnectionState = .connected) -> AppModel {
        let sent = sent
        let clock = clock
        let model = AppModel(now: Fixtures.now, clock: { clock.now })
        model.onSend = { sent.record($0) }
        model.apply(connection)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        return model
    }

    func send(_ text: String, from model: AppModel) {
        model.composerDraft = text
        model.sendComposer()
    }

    @Test func aSentMessageIsQueuedUntilTheTimelineHasIt() {
        let model = makeModel()
        model.openLiveView(sessionId: "s-7f3a")
        model.apply(.timeline(sessionId: "s-7f3a", items: F.short, reset: true))
        clock.now = F.at(60)
        send("Also check\n/blog", from: model)
        #expect(sent.all.last == .sendText(sessionId: "s-7f3a", text: "Also check\n/blog"))
        #expect(model.queuedBubbles(for: "s-7f3a").map(\.text) == ["Also check\n/blog"])
        #expect(model.queuedBubbles(for: "s-7f3a").first?.isStale == false)

        // The agent's own reply does not deliver it; its reading the message does.
        model.apply(.timeline(sessionId: "s-7f3a", items: [F.assistant("a-9", 70, "Working on it")], reset: false))
        #expect(model.queuedBubbles(for: "s-7f3a").count == 1)
        model.apply(.timeline(sessionId: "s-7f3a", items: [F.user("u-9", 80, "Also check /blog")], reset: false))
        #expect(model.queuedBubbles(for: "s-7f3a").isEmpty)
    }

    @Test func aQueuedMessageSurvivesSwitchingSessionsAndMatchesOnReturn() {
        let model = makeModel()
        model.openLiveView(sessionId: "s-7f3a")
        model.apply(.timeline(sessionId: "s-7f3a", items: F.short, reset: true))
        send("next step", from: model)
        model.select(session: "s-21c9")
        // A late answer for the session no longer watched is dropped, and matches nothing.
        model.apply(.timeline(sessionId: "s-7f3a", items: [F.user("u-9", 5, "next step")], reset: false))
        #expect(model.queuedBubbles(for: "s-7f3a").count == 1)
        model.select(session: "s-7f3a")
        model.apply(.timeline(sessionId: "s-7f3a", items: [F.user("u-9", 5, "next step")], reset: false))
        #expect(model.queuedBubbles(for: "s-7f3a").isEmpty)
    }

    @Test func anUnmatchedMessageTurnsStaleAfterFiveMinutes() {
        let model = makeModel()
        model.openLiveView(sessionId: "s-7f3a")
        send("hello", from: model)
        clock.now = F.at(QueuedMessages.staleAfter)
        model.tick()
        #expect(model.queuedBubbles(for: "s-7f3a").first?.isStale == true)
    }

    @Test func endedSessionsLoseTheirQueuedMessages() throws {
        let model = makeModel()
        model.sendText(sessionId: "s-7f3a", text: "one")
        model.sendText(sessionId: "s-21c9", text: "two")
        let session = try #require(Fixtures.sessions.first { $0.id == "s-21c9" })
        model.apply(.event(seq: 2, .sessionUpdated(session.with(status: .done, lastActivity: Fixtures.now))))
        #expect(model.queuedBubbles(for: "s-21c9").isEmpty)
        #expect(model.queuedBubbles(for: "s-7f3a").count == 1)
        model.apply(.event(seq: 3, .sessionRemoved(id: "s-7f3a")))
        #expect(model.queuedMessages == QueuedMessages())
    }

    @Test func aMessageWaitingForTheConnectionIsQueuedOnceSent() {
        let model = makeModel(connection: .reconnecting(attempt: 1))
        model.sendText(sessionId: "s-7f3a", text: "later")
        // Still the offline queue's chip: not sent, so not queued in the agent either.
        #expect(model.queuedBubbles(for: "s-7f3a").isEmpty)
        model.apply(.connected)
        model.apply(.event(seq: 2, .snapshot(sessions: Fixtures.sessions, pending: [])))
        #expect(sent.all.last == .sendText(sessionId: "s-7f3a", text: "later"))
        #expect(model.queuedBubbles(for: "s-7f3a").map(\.text) == ["later"])
    }

    @Test func queuedMessagesShowTheConversationEvenWithoutRows() {
        let model = makeModel()
        model.openLiveView(sessionId: "s-7f3a")
        model.apply(.timeline(sessionId: "s-7f3a", items: [], reset: true))
        #expect(ConversationPhase.of(model.selectedTimeline) == .empty)
        #expect(ConversationPhase.of(model.selectedTimeline, hasQueued: true) == .rows)
    }
}
