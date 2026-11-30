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

    /// Z3 I-2: an item a seed stored is no anchor; one stored after the seed is.
    @Test func aSeededAnchorIsUnknown() {
        var store = TimelineStore(capacity: 10)
        for id in ["a", "b"] { store.apply(TimelineItem(id: id, at: Date(timeIntervalSince1970: 0), kind: .notice(text: id)), bytes: 1) }
        #expect(store.changes(after: "a")?.map(\.item.id) == ["b"])
        store.markSeeded()
        #expect(store.seededThrough == 2)
        #expect(store.changes(after: "a") == nil && store.changes(after: "b") == nil)
        store.apply(TimelineItem(id: "c", at: Date(timeIntervalSince1970: 0), kind: .notice(text: "c")), bytes: 1)
        store.apply(TimelineItem(id: "b", at: Date(timeIntervalSince1970: 0), kind: .notice(text: "b2")), bytes: 1)
        #expect(store.changes(after: "c")?.map(\.item.id) == ["b"])
    }

    @Test func aDroppedAnchorIsUnknown() {
        var store = TimelineStore(capacity: 2)
        store.add(message("a"), message("b"), message("c"))
        #expect(store.changes(after: "a") == nil)
        #expect(store.changes(after: "b")?.map(\.item.id) == ["c"])
    }

    /// N2, spec §8a.2: at most 32 MB of items per session in the host.
    @Test func theOldestItemsGoPastTheByteBudgetButThePlanStays() {
        #expect(TimelineStore(capacity: 1).maxBytes == 32 * 1_024 * 1_024)
        var store = TimelineStore(capacity: 100, maxBytes: 10)
        store.apply(plan("p"), bytes: 2)
        store.apply(message("a"), bytes: 4)
        store.apply(message("b"), bytes: 4)
        #expect(store.totalBytes == 10)
        store.apply(message("c"), bytes: 4)
        #expect(store.ids == ["p", "b", "c"])
        // A replacement counts its new size; the plan moves up, the item behind it goes.
        store.apply(message("b", "longer"), bytes: 7)
        #expect(store.ids == ["p", "c"])
        #expect(store.totalBytes == 6)
        // One item larger than the budget stays: something must be shown.
        var single = TimelineStore(capacity: 100, maxBytes: 10)
        single.apply(message("a"), bytes: 4)
        single.apply(message("huge"), bytes: 50)
        #expect(single.ids == ["huge"])
    }

    @Test func anUpdateThatOnlyAddsTextKeepsItsRewriteCount() {
        var store = TimelineStore(capacity: 10)
        store.add(message("a", "He"))
        #expect(store.entry("a")?.scalars == 2)
        store.add(message("a", "Hello"))
        #expect(store.entry("a")?.rewrites == 0)
        #expect(store.entry("a")?.scalars == 5)
        store.add(message("a", "Help"))
        #expect(store.entry("a")?.rewrites == 1)
        store.add(plan("a"))
        #expect(store.entry("a")?.rewrites == 2)
        #expect(store.entry("a")?.scalars == 0)
    }
}
