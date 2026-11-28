import Foundation
import MCProtocol
import Testing
@testable import MCHost

private func message(_ id: String, _ text: String = "") -> TimelineItem {
    TimelineItem(id: id, at: Date(timeIntervalSince1970: 0), kind: .userMessage(text: text))
}

private func plan(_ id: String) -> TimelineItem {
    TimelineItem(id: id, at: Date(timeIntervalSince1970: 0), kind: .plan([]))
}

private extension TimelineStore {
    var ids: [String] { all.map(\.item.id) }

    mutating func add(_ items: TimelineItem...) {
        for item in items { apply(item, bytes: 1) }
    }
}

@Suite struct TimelineStoreTests {
    @Test func aReplacementKeepsItsPosition() {
        var store = TimelineStore(capacity: 10)
        store.add(message("a"), message("b"), message("c"), message("b", "done"))
        #expect(store.ids == ["a", "b", "c"])
        #expect(store.entry("b")?.item.kind == .userMessage(text: "done"))
        #expect(store.count == 3)
    }

    @Test func theOldestItemsGoPastCapacity() {
        var store = TimelineStore(capacity: 3)
        for index in 0..<20 { store.add(message("m\(index)")) }
        #expect(store.ids == ["m17", "m18", "m19"])
        #expect(store.entry("m3") == nil)
    }

    @Test func theNewestPlanStays() {
        var store = TimelineStore(capacity: 3)
        store.add(plan("p1"), message("a"), message("b"), message("c"), message("d"))
        #expect(store.ids == ["p1", "c", "d"])
        store.add(plan("p2"), message("e"))
        // p2 is the newest plan now, so p1 may go.
        #expect(store.ids == ["d", "p2", "e"])
        store.add(message("f"), message("g"))
        #expect(store.ids == ["p2", "f", "g"])
    }

    @Test func aReplacedOlderPlanDoesNotTakeOver() {
        var store = TimelineStore(capacity: 4)
        store.add(plan("p1"), plan("p2"), plan("p1"), message("a"), message("b"), message("c"))
        #expect(store.ids == ["p2", "a", "b", "c"])
    }

    @Test func aReplacedNewestPlanStaysTheNewest() {
        var store = TimelineStore(capacity: 2)
        store.add(plan("p1"), plan("p1"), message("a"), message("b"))
        #expect(store.ids == ["p1", "b"])
    }

    @Test func anItemReplacedByAPlanBecomesTheNewestPlan() {
        var store = TimelineStore(capacity: 2)
        store.add(message("x"), plan("x"), message("a"), message("b"))
        #expect(store.ids == ["x", "b"])
    }

    @Test func aPlanReplacedByAnotherKindLosesItsPlace() {
        var store = TimelineStore(capacity: 2)
        store.add(plan("p1"), message("p1"), message("a"), message("b"))
        #expect(store.ids == ["a", "b"])
    }

    @Test func changesAfterAnItemIncludeLaterReplacements() {
        var store = TimelineStore(capacity: 10)
        store.add(message("a"), message("b"), message("c"))
        store.add(message("a", "again"))
        #expect(store.changes(after: "b")?.map(\.item.id) == ["a", "c"])
        #expect(store.changes(after: "c")?.map(\.item.id) == ["a"])
        #expect(store.changes(after: "zz") == nil)
    }

    @Test func aDroppedAnchorIsUnknown() {
        var store = TimelineStore(capacity: 2)
        store.add(message("a"), message("b"), message("c"))
        #expect(store.changes(after: "a") == nil)
        #expect(store.changes(after: "b")?.map(\.item.id) == ["c"])
    }
}
