import Foundation
import Testing
import MCProtocol
@testable import MCHost

/// N2, spec §8a.7: squashing in a client's outbox.
@Suite struct OutboxSquashTests {
    typealias Slot = OutboxSquash.Slot

    static let date = Date(timeIntervalSince1970: 0)

    static func text(_ id: String, _ text: String, session: String = "a") -> ServerMessage {
        .timeline(sessionId: session, items: [item(id, text)], reset: false)
    }

    static func item(_ id: String, _ text: String) -> TimelineItem {
        TimelineItem(id: id, at: date, kind: .assistantText(text: text))
    }

    static func append(_ id: String, _ offset: Int, _ text: String, session: String = "a") -> ServerMessage {
        .timelineAppend(sessionId: session, itemId: id, offset: offset, text: text)
    }

    static func decision(_ seq: Int64) -> ServerMessage {
        .event(seq: seq, .decisionCreated(DecisionRecord(
            id: UUID(uuidString: "00000000-0000-0000-0000-00000000000\(seq)")!, sessionId: "a", requestId: "r", toolName: "Bash", headline: "h", detail: "d", status: .pending,
            decidedBy: nil, reason: nil, createdAt: date, decidedAt: nil)))
    }

    static func squash(_ messages: [ServerMessage]) -> [ServerMessage] {
        var queue: [ServerMessage] = []
        for message in messages { OutboxSquash.enqueue(message, into: &queue) }
        return queue
    }

    @Test func appendsMergeAndReplaceStaleOnesInTheQueue() {
        var q: [ServerMessage] = []
        OutboxSquash.enqueue(.timelineAppend(sessionId: "a", itemId: "m", offset: 0, text: "He"), into: &q)
        OutboxSquash.enqueue(.timelineAppend(sessionId: "a", itemId: "m", offset: 2, text: "llo"), into: &q)
        #expect(q == [.timelineAppend(sessionId: "a", itemId: "m", offset: 0, text: "Hello")])
    }

    @Test func decisionsOvertakeQueuedText() {
        var q: [ServerMessage] = []
        for index in 0..<5 {
            OutboxSquash.enqueue(Self.append("m", index * 2, "ab"), into: &q)
            OutboxSquash.enqueue(Self.append("n\(index)", 0, "x"), into: &q)
        }
        let (first, second) = (Self.decision(1), Self.decision(2))
        OutboxSquash.enqueue(first, into: &q)
        OutboxSquash.enqueue(.inputState(sessionId: "a", clientId: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!, state: .delivered), into: &q)
        OutboxSquash.enqueue(second, into: &q)
        #expect(q.first == first)
        #expect(q[2] == second)
        #expect(q[1].isPriority)
        // The five appends to `m` became one; each other item kept its own.
        #expect(Array(q.dropFirst(3)) == [Self.append("m", 0, "ababababab")] + (0..<5).map { Self.append("n\($0)", 0, "x") })
    }

    @Test func appendsThatDoNotMeetStayApart() {
        // A gap, another session, and a merge that would grow past the bound.
        let big = String(repeating: "x", count: OutboxSquash.maxMergedBytes)
        let queue = Self.squash([
            Self.append("m", 0, "He"), Self.append("m", 3, "lo"),
            Self.append("m", 5, "!", session: "b"),
            Self.append("k", 0, big), Self.append("k", big.count, "y"),
        ])
        #expect(queue.count == 5)
    }

    @Test func aNewerItemReplacesItsOlderOneInPlaceAndDropsTheAppendsBetween() {
        let queue = Self.squash([
            Self.text("m", "He"), Self.text("z", "next row"), Self.append("m", 2, "llo"), Self.text("m", "Hello!"),
        ])
        #expect(queue == [Self.text("m", "Hello!"), Self.text("z", "next row")])
    }

    @Test func anItemInASharedMessageIsNotMovedOnlySentAgainLater() {
        let shared = ServerMessage.timeline(sessionId: "a", items: [Self.item("m", "He"), Self.item("z", "z")], reset: false)
        let queue = Self.squash([shared, Self.append("m", 2, "llo"), Self.text("m", "Hello")])
        #expect(queue == [shared, Self.text("m", "Hello")])
    }

    @Test func aMessageOfSeveralItemsKeepsThoseNotReplaced() {
        let queue = Self.squash([
            Self.text("m", "He"),
            .timeline(sessionId: "a", items: [Self.item("m", "Hello"), Self.item("n", "new")], reset: false),
        ])
        #expect(queue == [Self.text("m", "Hello"), Self.text("n", "new")])
    }

    @Test func aResetDropsWhatWaitsForThatSessionOnly() {
        let reset = ServerMessage.timeline(sessionId: "a", items: [Self.item("m", "Hello")], reset: true)
        let queue = Self.squash([
            Self.text("m", "He"), Self.append("m", 2, "l"), Self.text("o", "other", session: "b"), reset,
        ])
        #expect(queue == [Self.text("o", "other", session: "b"), reset])
    }

    @Test func nothingIsReplacedAcrossAReset() {
        let reset = ServerMessage.timeline(sessionId: "a", items: [Self.item("m", "Hel")], reset: true)
        let queue = Self.squash([reset, Self.text("m", "Hello"), Self.append("m", 5, "!")])
        #expect(queue == [reset, Self.text("m", "Hello"), Self.append("m", 5, "!")])
        // A whole item after a reset that carries it is not put into the reset.
        let after = Self.squash([reset, Self.text("m", "Hello")])
        #expect(after == [reset, Self.text("m", "Hello")])
    }

    @Test func otherMessagesQueueInOrder() {
        let queue = Self.squash([.projects([]), Self.text("m", "a"), .projects([])])
        #expect(queue == [.projects([]), Self.text("m", "a"), .projects([])])
    }

    @Test func opaqueSlotsAreNeverChangedOrDropped() {
        var slots = [Slot(message: nil, origin: .queued(0)), Slot(message: Self.text("m", "He"), origin: .queued(1))]
        OutboxSquash.enqueue(.timeline(sessionId: "a", items: [], reset: true), into: &slots)
        #expect(slots.map(\.message) == [nil, .timeline(sessionId: "a", items: [], reset: true)])
        OutboxSquash.enqueue(Self.decision(1), into: &slots)
        #expect(slots.first?.message == Self.decision(1))
        #expect(slots.map(\.origin) == [.incoming, .queued(0), .incoming])
    }

    @Test func changedSlotsAreMarked() {
        var slots = [Slot(message: Self.append("m", 0, "a"), origin: .queued(0))]
        OutboxSquash.enqueue(Self.append("m", 1, "b"), into: &slots)
        #expect(slots == [Slot(message: Self.append("m", 0, "ab"), origin: .changed)])
        var replaced = [Slot(message: Self.text("m", "a"), origin: .queued(0))]
        OutboxSquash.enqueue(.timeline(sessionId: "a", items: [Self.item("m", "ab"), Self.item("n", "n")], reset: false), into: &replaced)
        #expect(replaced == [Slot(message: Self.text("m", "ab"), origin: .changed), Slot(message: Self.text("n", "n"), origin: .changed)])
    }
}
