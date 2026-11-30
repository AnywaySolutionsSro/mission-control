import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// N2 (spec §8a.7, R25): a growing message arrives as appended text. The client adds it
/// where the offset says, and asks again when the offset does not match what it holds.
@MainActor
@Suite struct TimelineAppendTests {
    static let a = LoopHarness.shown
    static let at = LoopHarness.start.addingTimeInterval(20)

    static func item(_ id: String, _ text: String) -> TimelineItem {
        TimelineItem(id: id, at: at, kind: .assistantText(text: text))
    }

    static func append(_ id: String, _ offset: Int, _ text: String, session: String = a) -> ServerMessage {
        .timelineAppend(sessionId: session, itemId: id, offset: offset, text: text)
    }

    /// The harness, with the streamed answer `m` ("Hello") after its conversation.
    func harness() -> LoopHarness {
        let h = LoopHarness()
        h.model.apply(.timeline(sessionId: Self.a, items: [Self.item("m", "Hello")], reset: false))
        h.clearOutbox()
        return h
    }

    func text(of id: String, in h: LoopHarness) -> String? {
        h.model.timelines[Self.a]?.visibleRows.lazy.compactMap { row -> String? in
            switch row {
            case .assistant(let rowId, _, let text), .user(let rowId, _, let text), .notice(let rowId, _, let text):
                rowId == id ? text : nil
            case .tools: nil
            }
        }.first
    }

    @Test func anAppendExtendsTheItemInPlace() {
        let h = harness()
        h.model.apply(Self.append("m", 5, ", café"))
        h.model.apply(Self.append("m", 11, "!"))
        #expect(text(of: "m", in: h) == "Hello, café!")
        #expect(h.model.timelines[Self.a]?.visibleRows.last?.id == "m")
        #expect(h.outbox.isEmpty)
    }

    @Test func aClientThatMissesAnAppendRepairsItself() {
        let h = harness()
        let model = h.model
        model.apply(.timelineAppend(sessionId: "a", itemId: "m", offset: 7, text: "x"))   // it holds 5 characters
        #expect(h.outbox.last == .watchTimeline(sessionId: "a", after: "x-2"))
        #expect(text(of: "m", in: h) == "Hello")
        // Further appends to it are dropped until it comes back whole; then they apply again.
        model.apply(Self.append("m", 8, "y"))
        #expect(h.outbox.count == 1)
        model.apply(.timeline(sessionId: Self.a, items: [Self.item("m", "Hello, x")], reset: false))
        model.apply(Self.append("m", 8, "y"))
        #expect(text(of: "m", in: h) == "Hello, xy")
        #expect(h.outbox.count == 1)
    }

    @Test func anItemNeverSeenIsAskedForWithTheWholeConversation() {
        let h = harness()
        h.model.apply(Self.append("ghost", 0, "boo"))
        #expect(h.outbox == [.watchTimeline(sessionId: Self.a, after: nil)])
        // The first item has none before it either.
        h.model.apply(Self.append("u-1", 0, "x"))
        #expect(h.outbox.last == .watchTimeline(sessionId: Self.a, after: nil))
    }

    @Test func appendsCountFromTextTheFrameStillHolds() {
        let h = harness()
        var frames: [@MainActor () -> Void] = []
        h.model.timelineFlow.schedule = { _, body in frames.append(body) }
        h.model.coalesceTimelineFrames()
        h.model.apply(Self.append("m", 5, " wor"))
        h.model.apply(Self.append("m", 9, "ld"))
        // Both wait for the frame's end; the second counted from the first.
        #expect(text(of: "m", in: h) == "Hello")
        #expect(!frames.isEmpty)
        frames.forEach { $0() }
        #expect(text(of: "m", in: h) == "Hello world")
        #expect(h.outbox.isEmpty)
    }

    @Test func aResetForgetsTheTextsHeld() {
        let h = harness()
        h.model.apply(.timeline(sessionId: Self.a, items: [Self.item("n", "other")], reset: true))
        h.model.apply(Self.append("m", 5, "!"))
        #expect(h.outbox == [.watchTimeline(sessionId: Self.a, after: nil)])
    }

    @Test func appendsToAnotherSessionAreDropped() {
        let h = harness()
        h.model.apply(Self.append("m", 5, "!", session: LoopHarness.next))
        #expect(h.outbox.isEmpty)
        #expect(text(of: "m", in: h) == "Hello")
    }

    @Test func onlyTextKindsTakeAppendsAndNoneGrowsPastItsBound() {
        let h = harness()
        let call = ToolCall(toolUseId: "t", name: "Bash", summary: "ls", detail: nil, status: .running)
        h.model.apply(.timeline(sessionId: Self.a, items: [
            TimelineItem(id: "n", at: Self.at, kind: .notice(text: "Interrupted")),
            TimelineItem(id: "u", at: Self.at, kind: .userMessage(text: "go")),
            TimelineItem(id: "m", at: Self.at, kind: .toolCall(call)),
        ], reset: false))
        h.model.apply(Self.append("n", 11, "."))
        h.model.apply(Self.append("u", 2, " on"))
        #expect(text(of: "u", in: h) == "go on")
        #expect(h.outbox.isEmpty)
        // `m` is a tool call now: it has no text to add to.
        h.model.apply(Self.append("m", 5, "!"))
        #expect(h.outbox.count == 1)
        let big = String(repeating: "x", count: TimelineAppends.maxTextBytes)
        h.model.apply(Self.append("u", 5, big))
        #expect(h.outbox.count == 2)
    }

    @Test func onlyTheNewestTextsAreKept() {
        var appends = TimelineAppends()
        appends.note((0...TimelineAppends.keptTexts).map { Self.item("i\($0)", "x") })
        #expect(appends.apply(itemId: "i0", offset: 1, text: "y") == .mismatch)
        #expect(appends.apply(itemId: "i0", offset: 1, text: "y") == .ignored)
        #expect(appends.apply(itemId: "i1", offset: 1, text: "y") == .item(Self.item("i1", "xy")))
        #expect(appends.id(before: "i1") == "i0")
        // Ordered by last use: `i1` was just updated, so a new item pushes out `i2`.
        appends.note([Self.item("new", "x")])
        #expect(appends.apply(itemId: "i1", offset: 2, text: "z") == .item(Self.item("i1", "xyz")))
        #expect(appends.apply(itemId: "i2", offset: 1, text: "y") == .mismatch)
        #expect(TimelineAppends.keptTexts >= 32)
        // The repairs held are bounded too.
        for index in 0..<(TimelineAppends.keptTexts * 2) { _ = appends.apply(itemId: "gone\(index)", offset: 0, text: "") }
        #expect(appends.apply(itemId: "i0", offset: 1, text: "y") == .mismatch)
    }

    @Test func idsAreKeptInOrderWithinTheirBound() {
        var appends = TimelineAppends()
        appends.note((0...TimelineAppends.keptIds).map { Self.item("i\($0)", "") })
        appends.note([Self.item("i5", "again")])
        #expect(appends.id(before: "i1") == nil)
        #expect(appends.id(before: "i2") == "i1")
        #expect(appends.id(before: "i6") == "i5")
    }
}

/// Spec §8a.7: nothing local waits for the host. With the link stalled outright (nothing
/// the model sends is answered, nothing arrives), typing, the echo of a sent message, a warm
/// switch and the palette all complete.
@MainActor
@Suite struct LocalInteractionTests {
    @Test func localInteractionsDoNotDependOnTheLink() {
        let h = LoopHarness()
        h.model.switchToSession(LoopHarness.next)
        h.model.apply(.timeline(sessionId: LoopHarness.next, items: LoopHarness.conversation, reset: true))
        h.model.switchToSession(LoopHarness.shown)
        h.clearOutbox()
        // From here on the host answers nothing.
        _ = KeyScript.run([], typing: ["hello"], on: h.model)
        #expect(h.model.composerDraft(for: LoopHarness.shown) == "hello")
        h.model.sendComposer()
        #expect(h.model.timelines[LoopHarness.shown]?.echoIds.count == 1)
        #expect(h.model.composerDraft(for: LoopHarness.shown).isEmpty)
        h.model.switchToSession(LoopHarness.next)
        #expect(ConversationPhase.of(h.model.timelines[LoopHarness.next]) == .rows)
        #expect(h.model.focus.current == .composer(sessionId: LoopHarness.next))
        #expect(h.model.togglePalette())
        #expect(h.model.palette != nil)
        // All of it was sent or drawn without one answer.
        #expect(h.outbox.contains { $0.isSendText })
    }
}
