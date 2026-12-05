import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// Messages sent to a session that its conversation does not show yet, as a value.
struct SentInputsTests {
    static let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    static func input(_ n: Int, _ text: String = "go on", at seconds: TimeInterval = 0) -> SentInput {
        SentInput(id: Fixtures.id(n), text: text, sentAt: t0.addingTimeInterval(seconds))
    }

    static func user(_ id: String, _ text: String, at seconds: TimeInterval = 1) -> TimelineItem {
        TimelineItem(id: id, at: t0.addingTimeInterval(seconds), kind: .userMessage(text: text))
    }

    @Test func addedInputsArePendingOldestFirstPerSession() {
        let inputs = SentInputs()
            .adding(Self.input(1, "one"), to: "a")
            .adding(Self.input(2, "two"), to: "a")
            .adding(Self.input(3, "other"), to: "b")
        #expect(inputs.pending(for: "a").map(\.text) == ["one", "two"])
        #expect(inputs.pending(for: "b").map(\.text) == ["other"])
        #expect(inputs.pending(for: "c").isEmpty)
        #expect(inputs.pending(for: "a").allSatisfy { $0.state == nil })
    }

    @Test func onlyTheNewestArePendingPastTheLimit() {
        var inputs = SentInputs()
        for n in 0..<(SentInputs.perSession + 3) {
            inputs = inputs.adding(Self.input(n, "m\(n)"), to: "a")
        }
        #expect(inputs.pending(for: "a").count == SentInputs.perSession)
        #expect(inputs.pending(for: "a").first?.text == "m3")
    }

    /// Past the limit the oldest chip goes, but a dropped one (it still offers "Send again") last.
    @Test func aDroppedInputIsEvictedLast() {
        var inputs = SentInputs().adding(Self.input(100, "dropped"), to: "a").applying(.dropped, clientId: Fixtures.id(100), in: "a")
        for n in 0..<SentInputs.perSession {
            inputs = inputs.adding(Self.input(n, "m\(n)"), to: "a")
        }
        #expect(inputs.pending(for: "a").count == SentInputs.perSession)
        #expect(inputs.pending(for: "a").first?.text == "dropped")
        #expect(inputs.pending(for: "a").last?.text == "m19")
        var allDropped = SentInputs()
        for n in 0..<SentInputs.perSession {
            allDropped = allDropped.adding(Self.input(n, "d\(n)"), to: "a").applying(.dropped, clientId: Fixtures.id(n), in: "a")
        }
        allDropped = allDropped.adding(Self.input(50, "new"), to: "a")
        #expect(allDropped.pending(for: "a").first?.text == "d1")
        #expect(allDropped.pending(for: "a").last?.text == "new")
    }

    /// REV1 I1: a message that may not have been sent still offers "Send again": evicted last.
    @Test func anUncertainInputIsEvictedLastAndKeepsItsMark() {
        var inputs = SentInputs().adding(Self.input(100, "unsure"), to: "a").markingUncertain(Fixtures.id(100), in: "a")
        for n in 0..<SentInputs.perSession {
            inputs = inputs.adding(Self.input(n, "m\(n)"), to: "a")
        }
        #expect(inputs.pending(for: "a").first?.text == "unsure")
        #expect(inputs.input(Fixtures.id(100), in: "a")?.isUncertain == true)
        let unsure = SentInput(id: Fixtures.id(7), text: "x", sentAt: Self.t0, state: .queued, isUncertain: true)
        let reset = SentInputs().adding(unsure, to: "b").takingBack(Fixtures.id(7), in: "b").withoutTakeBacks()
        #expect(reset.input(Fixtures.id(7), in: "b") == unsure)
    }

    @Test func aChipBeingTakenBackIsEvictedLast() {
        var inputs = SentInputs().adding(Self.input(100, "back"), to: "a")
            .applying(.queued, clientId: Fixtures.id(100), in: "a").takingBack(Fixtures.id(100), in: "a")
        for n in 0..<SentInputs.perSession {
            inputs = inputs.adding(Self.input(n, "m\(n)"), to: "a")
        }
        #expect(inputs.pending(for: "a").first?.text == "back")
    }

    @Test func forgettingTakeBacksKeepsEverythingElse() {
        let inputs = SentInputs().adding(Self.input(1), to: "a").adding(Self.input(2), to: "b")
            .applying(.queued, clientId: Fixtures.id(1), in: "a").takingBack(Fixtures.id(1), in: "a")
        let reset = inputs.withoutTakeBacks()
        #expect(reset.input(Fixtures.id(1), in: "a") == SentInput(id: Fixtures.id(1), text: "go on", sentAt: Self.t0, state: .queued))
        #expect(reset.pending(for: "b") == inputs.pending(for: "b"))
    }

    @Test func aTakeBackLastsUntilTheHostDecides() {
        let inputs = SentInputs().adding(Self.input(1), to: "a").applying(.queued, clientId: Fixtures.id(1), in: "a")
            .takingBack(Fixtures.id(1), in: "a")
        #expect(inputs.input(Fixtures.id(1), in: "a")?.isTakingBack == true)
        #expect(inputs.applying(.queued, clientId: Fixtures.id(1), in: "a").input(Fixtures.id(1), in: "a")?.isTakingBack == true)
        #expect(inputs.applying(.delivered, clientId: Fixtures.id(1), in: "a").input(Fixtures.id(1), in: "a")?.isTakingBack == false)
        #expect(inputs.takingBack(Fixtures.id(9), in: "a") == inputs)
    }

    @Test func aStateIsAppliedToItsInputOnly() {
        let inputs = SentInputs().adding(Self.input(1), to: "a").adding(Self.input(2), to: "a")
        let next = inputs.applying(.queued, clientId: Fixtures.id(2), in: "a")
        #expect(next.pending(for: "a").map(\.state) == [nil, .queued])
        let dropped = next.applying(.dropped, clientId: Fixtures.id(2), in: "a")
        #expect(dropped.pending(for: "a").map(\.state) == [nil, .dropped])
        let delivered = dropped.applying(.delivered, clientId: Fixtures.id(1), in: "a")
        #expect(delivered.pending(for: "a").map(\.state) == [.delivered, .dropped])
    }

    @Test func aStateForAnUnknownInputOrSessionChangesNothing() {
        let inputs = SentInputs().adding(Self.input(1), to: "a")
        #expect(inputs.applying(.dropped, clientId: Fixtures.id(9), in: "a") == inputs)
        #expect(inputs.applying(.dropped, clientId: Fixtures.id(1), in: "b") == inputs)
    }

    @Test func removingTakesOneInputBack() {
        let inputs = SentInputs().adding(Self.input(1), to: "a").adding(Self.input(2), to: "a")
        #expect(inputs.removing(Fixtures.id(1), from: "a").pending(for: "a").map(\.id) == [Fixtures.id(2)])
        #expect(inputs.removing(Fixtures.id(1), from: "a").removing(Fixtures.id(2), from: "a") == SentInputs())
        #expect(inputs.removing(Fixtures.id(9), from: "a") == inputs)
        #expect(inputs.removing(Fixtures.id(1), from: "b") == inputs)
        #expect(inputs.input(Fixtures.id(2), in: "a")?.id == Fixtures.id(2))
        #expect(inputs.input(Fixtures.id(2), in: "b") == nil)
    }

    /// The drivers name the user's item by its `clientId`, so the timeline showing it is exact.
    @Test func theTimelineShowingAnInputByItsIdRemovesIt() {
        let inputs = SentInputs().adding(Self.input(1), to: "a").adding(Self.input(2), to: "a")
        let item = Self.user(Fixtures.id(2).uuidString.lowercased(), "anything")
        #expect(inputs.shown(by: [item], in: "a", matchingText: false).pending(for: "a").map(\.id) == [Fixtures.id(1)])
        #expect(inputs.shown(by: [item], in: "b", matchingText: false) == inputs)
        #expect(SentInputs().shown(by: [item], in: "a", matchingText: true) == SentInputs())
    }

    /// A host that names user items its own way: the same text, sent no earlier than the
    /// input (within the clock tolerance), matches the oldest input once.
    @Test func newItemsMatchByTextOldestFirst() {
        let inputs = SentInputs()
            .adding(Self.input(1, "yes", at: 10), to: "a")
            .adding(Self.input(2, "  yes \n", at: 20), to: "a")
            .adding(Self.input(3, "no", at: 30), to: "a")
        let next = inputs.shown(by: [Self.user("u-1", "yes", at: 12)], in: "a", matchingText: true)
        #expect(next.pending(for: "a").map(\.id) == [Fixtures.id(2), Fixtures.id(3)])
        let early = inputs.shown(by: [Self.user("u-0", "no", at: 30 - SentInputs.clockTolerance - 1)], in: "a", matchingText: true)
        #expect(early == inputs)
        #expect(inputs.shown(by: [Self.user("u-1", "yes", at: 12)], in: "a", matchingText: false) == inputs)
        let notUser = TimelineItem(id: "x", at: Self.t0.addingTimeInterval(40), kind: .assistantText(text: "yes"))
        #expect(inputs.shown(by: [notUser], in: "a", matchingText: true) == inputs)
    }

    @Test func aDroppedInputIsNeverMatchedByText() {
        let inputs = SentInputs().adding(Self.input(1, "yes"), to: "a").applying(.dropped, clientId: Fixtures.id(1), in: "a")
        #expect(inputs.shown(by: [Self.user("u-1", "yes")], in: "a", matchingText: true) == inputs)
    }

    @Test func settlingDropsDeliveredInputsOnly() {
        let inputs = SentInputs()
            .adding(Self.input(1), to: "a").adding(Self.input(2), to: "a").adding(Self.input(3), to: "a")
            .applying(.delivered, clientId: Fixtures.id(1), in: "a")
            .applying(.dropped, clientId: Fixtures.id(2), in: "a")
        #expect(inputs.settled(in: "a").pending(for: "a").map(\.id) == [Fixtures.id(2), Fixtures.id(3)])
        #expect(inputs.settled(in: "b") == inputs)
        let onlyDelivered = SentInputs().adding(Self.input(1), to: "a").applying(.delivered, clientId: Fixtures.id(1), in: "a")
        #expect(onlyDelivered.settled(in: "a") == SentInputs())
    }

    @Test func keepingDropsOtherSessions() {
        let inputs = SentInputs().adding(Self.input(1), to: "a").adding(Self.input(2), to: "b")
        let kept = inputs.keeping { $0 == "a" }
        #expect(kept.pending(for: "a").count == 1)
        #expect(kept.pending(for: "b").isEmpty)
        #expect(SentInputs.normalize("  a \n\t b ") == "a b")
    }

    @Test func anInputKnowsItsTimelineItemId() {
        #expect(Self.input(1).itemId == Fixtures.id(1).uuidString.lowercased())
        #expect(Self.input(1).with(state: .queued).state == .queued)
    }
}
