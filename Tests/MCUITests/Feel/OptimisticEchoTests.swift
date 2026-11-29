import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// The user's bubble is drawn the moment Return is pressed, as a local row keyed by the
/// message's `clientId`; the host's item takes that row over in place (spec §8a.1).
@MainActor
struct OptimisticEchoTests {
    static let clientId = UUID(uuidString: "00000000-0000-4000-8000-0000000000AB")!
    static var echoId: String { clientId.uuidString.lowercased() }
    static let sentAt = Fixtures.now
    static let hostTime = Fixtures.now.addingTimeInterval(1)

    var echo: TimelineItem { OptimisticEcho.item(clientId: Self.clientId, text: "also do this", at: Self.sentAt) }

    func hostItem(_ text: String = "also do this", id: String = echoId) -> TimelineItem {
        TimelineItem(id: id, at: Self.hostTime, kind: .userMessage(text: text))
    }

    func assistant(_ id: String, _ text: String = "ok") -> TimelineItem {
        TimelineItem(id: id, at: Self.hostTime, kind: .assistantText(text: text))
    }

    @Test func theEchoIsAUserItemKeyedByTheClientId() {
        #expect(echo == TimelineItem(id: Self.echoId, at: Self.sentAt, kind: .userMessage(text: "also do this")))
        #expect(OptimisticEcho.unconfirmedAfter == 2)
        #expect(AppModel.sendingAfter == OptimisticEcho.unconfirmedAfter)
    }

    @Test func aLocalRowIsDrawnAtOnceButIsNoWatchCursor() {
        let store = TimelineStore(sessionId: "a")
        store.merge([assistant("a1")])
        store.addEcho(echo)
        #expect(store.visibleRows.map(\.id) == ["a1", Self.echoId])
        #expect(store.isLocal(Self.echoId))
        #expect(store.rowCount == 2)
        #expect(store.rows.map(\.id) == ["a1", Self.echoId])
        // The host has not sent it: the next watch must not skip past it.
        #expect(store.lastId == "a1")
        // Shown once, however often it is asked for.
        store.addEcho(echo)
        #expect(store.rowCount == 2)
    }

    /// Mid-turn: the agent's rows go above the echo; the host's item lands where the host
    /// puts it, and is no new row (it was drawn already).
    @Test func theHostsItemTakesTheHostsPlace() {
        let store = TimelineStore(sessionId: "a")
        store.merge([assistant("a1")])
        store.addEcho(echo)
        store.merge([assistant("a2")])
        #expect(store.visibleRows.map(\.id) == ["a1", "a2", Self.echoId])
        store.merge([hostItem(), assistant("a3")])
        #expect(store.visibleRows.map(\.id) == ["a1", "a2", Self.echoId, "a3"])
        #expect(store.visibleRows[2] == .user(id: Self.echoId, at: Self.hostTime, text: "also do this"))
        #expect(!store.isLocal(Self.echoId))
        #expect(store.rowIdentityChanges == 0)
        #expect(store.lastId == "a3")
        #expect(store.lastBatchCount == 1)
    }

    @Test func removingAnEchoCountsAndLeavesHostRows() {
        let store = TimelineStore(sessionId: "a")
        store.addEcho(echo)
        store.merge([hostItem(id: "host-named")])
        store.removeEchoes([Self.echoId, "host-named"])
        #expect(store.visibleRows.map(\.id) == ["host-named"])
        #expect(store.rowIdentityChanges == 1)
        store.removeEchoes([Self.echoId])
        #expect(store.rowIdentityChanges == 1)
    }

    @Test func aResetKeepsTheEchoesTheHostHasNotSent() {
        let store = TimelineStore(sessionId: "a")
        let other = OptimisticEcho.item(clientId: Fixtures.id(7), text: "second", at: Self.sentAt)
        store.addEcho(echo)
        store.addEcho(other)
        store.replaceAll([assistant("a1"), hostItem()])
        #expect(store.visibleRows.map(\.id) == ["a1", Self.echoId, other.id])
        #expect(store.echoIds == [other.id])
        #expect(store.lastId == Self.echoId)
    }

    @Test func anEchoNeverTakesAnIdTheStoreHoldsOrHeld() {
        let store = TimelineStore(sessionId: "a")
        store.merge([hostItem()])
        store.addEcho(OptimisticEcho.item(clientId: Self.clientId, text: "spoofed", at: Self.sentAt))
        #expect(store.visibleRows == [.user(id: Self.echoId, at: Self.hostTime, text: "also do this")])
        #expect(store.echoIds.isEmpty)
        // A plan's id, and an id trimmed away, are no echoes either.
        store.merge([TimelineItem(id: "plan", at: Self.hostTime, kind: .plan([]))])
        store.addEcho(TimelineItem(id: "plan", at: Self.sentAt, kind: .userMessage(text: "x")))
        #expect(store.echoIds.isEmpty)
    }

    @Test func onlyUserMessagesBecomeEchoes() {
        let store = TimelineStore(sessionId: "a")
        store.addEcho(assistant("not-mine"))
        #expect(store.rowCount == 0)
    }

    /// Echoes are never trimmed with the rows: a long burst of rows leaves the echo, and its
    /// item still takes it over afterwards.
    @Test func anEchoOutlivesATrimAndItsItemStillComes() {
        let store = TimelineStore(sessionId: "a")
        store.addEcho(echo)
        store.merge((0..<TimelineStore.Limits.items).map { assistant("a\($0)") })
        #expect(store.isLocal(Self.echoId))
        store.merge([hostItem()])
        #expect(!store.isLocal(Self.echoId))
        #expect(store.visibleRows.last?.id == Self.echoId)
    }

    @Test func echoesAreBounded() {
        let store = TimelineStore(sessionId: "a")
        for n in 0...TimelineStore.maxEchoes {
            store.addEcho(OptimisticEcho.item(clientId: Fixtures.id(n), text: "m\(n)", at: Self.sentAt))
        }
        #expect(store.echoIds.count == TimelineStore.maxEchoes)
        #expect(store.echoIds.first == Fixtures.id(1).uuidString.lowercased())
    }

    @Test func anEchoIsSanitizedLikeAnyUserRow() {
        let store = TimelineStore(sessionId: "a")
        store.addEcho(OptimisticEcho.item(clientId: Self.clientId, text: "hi\u{1B}[2J\u{202E}there", at: Self.sentAt))
        #expect(store.visibleRows == [.user(id: Self.echoId, at: Self.sentAt, text: "hithere")])
    }
}

/// An echo row is drawn as its pending bubble, in the conversation's order; a chip without
/// an echo row is drawn below the rows, as before.
@MainActor
struct OptimisticEchoSnapshotTests {
    @Test func anEchoIsDrawnInPlaceWithItsChip() {
        let echoed = PendingChip(
            input: SentInput(id: Fixtures.id(1), text: "Also check the pricing page", sentAt: Fixtures.now),
            phase: .sending, offersSendAgain: false)
        let loose = PendingChip(
            input: SentInput(id: Fixtures.id(2), text: "Then open a PR", sentAt: Fixtures.now),
            phase: .dropped, offersSendAgain: true)
        let items = TimelineFixtures.short
            + [OptimisticEcho.item(clientId: Fixtures.id(1), text: echoed.input.text, at: Fixtures.now)]
            + [TimelineItem(id: "a-after", at: Fixtures.now, kind: .assistantText(text: "Looking at it now."))]
        let list = ConversationList(
            rows: TimelineFixtures.rows(items), hasEarlier: false, follow: .following, pending: [echoed, loose],
            localIds: [echoed.input.itemId],
            pendingActions: PendingInputActions(takeBack: { _ in }, sendAgain: { _ in }), onShowEarlier: {})
        assertAppearances(
            of: list.background(ConversationSnapshotTests.backdrop), size: CGSize(width: 960, height: 640), named: "echo-in-place")
    }
}
