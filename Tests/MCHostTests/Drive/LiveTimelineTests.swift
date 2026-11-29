import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// F4: `LiveTimeline` turns a session's `item` and `textDelta` events into the items the
/// timeline stores. The first delta of an item goes out at once, later ones are coalesced
/// (spec §8a.2); text is sanitized and bounded; a dying turn closes what still runs.
struct LiveTimelineTests {
    static let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    static let t1 = t0 + 5

    private var t0: Date { Self.t0 }
    private var t1: Date { Self.t1 }

    private func running(_ id: String, name: String = "Bash") -> TimelineItem {
        TimelineItem(id: id, at: t0, kind: .toolCall(ToolCall(
            toolUseId: id, name: name, summary: "ls", detail: "out", status: .running, durationMs: 3,
            filePath: "/tmp/a", linesAdded: 1, linesRemoved: 2, parentToolUseId: "task-1", userModified: true)))
    }

    private func text(_ id: String, _ text: String, at: Date? = nil) -> TimelineItem {
        TimelineItem(id: id, at: at ?? t0, kind: .assistantText(text: text))
    }

    // MARK: Coalescing

    @Test func deltasCoalesceIntoOneGrowingItem() {
        var live = LiveTimeline()
        #expect(live.apply(.textDelta(itemId: "m1", text: "Hel"), at: t0) == [text("m1", "Hel")])   // first token: at once
        #expect(live.apply(.textDelta(itemId: "m1", text: "l"), at: t0 + 0.01).isEmpty)
        #expect(live.apply(.textDelta(itemId: "m1", text: "o"), at: t0 + 0.02).isEmpty)
        #expect(live.flush(at: t0 + 0.04).isEmpty)
        #expect(live.flush(at: t0 + 0.05) == [text("m1", "Hello")])
        // Nothing new since: nothing to flush.
        #expect(live.flush(at: t0 + 1).isEmpty)
    }

    @Test func aDeltaThatArrivesWhenDueGoesOutAtOnce() {
        var live = LiveTimeline()
        _ = live.apply(.textDelta(itemId: "m1", text: "a"), at: t0)
        #expect(live.apply(.textDelta(itemId: "m1", text: "b"), at: t0 + 0.06) == [text("m1", "ab")])
        #expect(live.flush(at: t0 + 1).isEmpty)
    }

    @Test func eachStreamIsCoalescedOnItsOwnClockInOrder() {
        var live = LiveTimeline()
        _ = live.apply(.textDelta(itemId: "a", text: "1"), at: t0)
        _ = live.apply(.textDelta(itemId: "b", text: "1"), at: t0 + 0.03)
        _ = live.apply(.textDelta(itemId: "a", text: "2"), at: t0 + 0.031)
        _ = live.apply(.textDelta(itemId: "b", text: "2"), at: t0 + 0.032)
        #expect(live.flush(at: t0 + 0.05) == [text("a", "12")])
        #expect(live.flush(at: t0 + 0.09) == [text("b", "12", at: t0 + 0.03)])
    }

    @Test func theFinalItemReplacesTheStreamedOne() {
        var live = LiveTimeline()
        _ = live.apply(.textDelta(itemId: "m1", text: "Hel"), at: t0)
        _ = live.apply(.textDelta(itemId: "m1", text: "lo"), at: t0 + 0.01)
        let final = text("m1", "Hello.", at: t0 + 0.02)
        #expect(live.apply(.item(final), at: t0 + 0.02) == [final])
        #expect(live.flush(at: t0 + 1).isEmpty)
        // A stray delta after the final item does not grow it again.
        #expect(live.apply(.textDelta(itemId: "m1", text: "x"), at: t0 + 2).isEmpty)
        #expect(live.flush(at: t0 + 3).isEmpty)
    }

    @Test func otherEventsAddNothing() {
        var live = LiveTimeline()
        #expect(live.apply(.turnStarted(id: "t"), at: t0).isEmpty)
        #expect(live.apply(.notice(.compacting), at: t0).isEmpty)
        #expect(live.flush(at: t1).isEmpty)
    }

    // MARK: Replacement

    @Test func anItemSeenWithAnotherKindReplacesIt() {
        var live = LiveTimeline()
        _ = live.apply(.textDelta(itemId: "x", text: "streamed"), at: t0)
        let tool = running("x")
        #expect(live.apply(.item(tool), at: t0 + 0.01) == [tool])
        #expect(live.flush(at: t1).isEmpty)
        // A delta on a running tool's id turns it into text: the tool no longer runs.
        _ = live.apply(.item(running("y")), at: t0)
        #expect(live.apply(.textDelta(itemId: "y", text: "now text"), at: t0) == [text("y", "now text")])
        let user = TimelineItem(id: "z", at: t0, kind: .userMessage(text: "hi"))
        _ = live.apply(.item(running("z")), at: t0)
        #expect(live.apply(.item(user), at: t0) == [user])
        // Only the tool that replaced the stream still runs.
        #expect(live.closeOpenItems(reason: "Interrupted", at: t1).map(\.id) == ["x", "notice-1"])
    }

    @Test func aFinishedToolIsNoLongerOpen() {
        var live = LiveTimeline()
        _ = live.apply(.item(running("t1")), at: t0)
        let done = TimelineItem(id: "t1", at: t0, kind: .toolCall(ToolCall(toolUseId: "t1", name: "Bash", summary: "ls", status: .succeeded)))
        #expect(live.apply(.item(done), at: t0) == [done])
        #expect(live.closeOpenItems(reason: "Interrupted", at: t1).map(\.id) == ["notice-1"])
    }

    // MARK: Closing

    @Test func aDyingTurnClosesRunningToolsAndSaysSo() {
        var live = LiveTimeline()
        _ = live.apply(.item(running("t1")), at: t0)
        let closed = live.closeOpenItems(reason: "Interrupted", at: t1)
        #expect(closed.map(\.id) == ["t1", "notice-1"])              // a per-session counter: a replay rebuilds the same ids
        #expect(closed[0].toolCall?.status == .failed)
        #expect(closed[1] == TimelineItem(id: "notice-1", at: t1, kind: .notice(text: "Interrupted")))
        // Everything else about the call stays as it was.
        let call = closed[0].toolCall
        #expect(call?.name == "Bash"); #expect(call?.summary == "ls"); #expect(call?.detail == "out")
        #expect(call?.durationMs == 3); #expect(call?.filePath == "/tmp/a")
        #expect(call?.linesAdded == 1); #expect(call?.linesRemoved == 2)
        #expect(call?.parentToolUseId == "task-1"); #expect(call?.userModified == true)
        #expect(closed[0].at == t0)
        // Closed once: the next close has only its notice.
        #expect(live.closeOpenItems(reason: "Crashed", at: t1).map(\.id) == ["notice-2"])
    }

    @Test func closingPushesUnsentTextAndEndsTheStream() {
        var live = LiveTimeline()
        _ = live.apply(.textDelta(itemId: "sent", text: "all sent"), at: t0)
        _ = live.apply(.textDelta(itemId: "m1", text: "Hel"), at: t0)
        _ = live.apply(.textDelta(itemId: "m1", text: "lo"), at: t0 + 0.01)
        _ = live.apply(.item(running("t1")), at: t0)
        #expect(live.closeOpenItems(reason: "Interrupted", at: t1).map(\.id) == ["m1", "t1", "notice-1"])
        #expect(live.flush(at: t1 + 1).isEmpty)
        #expect(live.apply(.textDelta(itemId: "m1", text: "late"), at: t1 + 1).isEmpty)
    }

    @Test func theNoticeIsPlainBoundedText() {
        var live = LiveTimeline()
        let closed = live.closeOpenItems(reason: "\u{1B}[31mCrashed:\n" + String(repeating: "x", count: 500), at: t1)
        guard case .notice(let text) = closed[0].kind else { Issue.record("not a notice"); return }
        #expect(text.hasPrefix("Crashed: x"))
        #expect(text.count <= LiveTimeline.maxNoticeLength)
    }

    // MARK: Sanitizing and bounds

    @Test func textIsSanitizedAndBounded() {
        var live = LiveTimeline()
        let first = live.apply(.textDelta(itemId: "m1", text: "\u{1B}[31mred\u{202E}txt"), at: t0)
        #expect(first == [text("m1", "redtxt")])
        // An escape split across two deltas still goes.
        _ = live.apply(.textDelta(itemId: "m2", text: "a\u{1B}["), at: t0)
        _ = live.apply(.textDelta(itemId: "m2", text: "31mb"), at: t0 + 0.01)
        #expect(live.flush(at: t0 + 0.05) == [text("m2", "ab")])
        // 300 KiB of deltas → 256 KiB with the ellipsis.
        let chunk = String(repeating: "y", count: 1 << 10)
        for index in 0..<300 {
            _ = live.apply(.textDelta(itemId: "big", text: chunk), at: index == 0 ? t0 : t0 + 0.01)
        }
        let big = live.flush(at: t1)
        guard case .assistantText(let bounded) = big.first?.kind else { Issue.record("no text"); return }
        #expect(bounded.utf8.count <= LiveTimeline.maxTextBytes)
        #expect(bounded.utf8.count > LiveTimeline.maxTextBytes - 8)
        #expect(bounded.hasSuffix("…"))
    }

    @Test func rawTextStopsGrowingPastItsBound() {
        var live = LiveTimeline()
        _ = live.apply(.textDelta(itemId: "m1", text: "start"), at: t0)
        // Escapes vanish when sanitized, so they don't count against the shown text, but the
        // raw text kept for them is bounded too.
        let escapes = String(repeating: "\u{1B}[31m", count: 1 << 14)
        for _ in 0..<((LiveTimeline.maxRawBytes / escapes.utf8.count) + 2) {
            _ = live.apply(.textDelta(itemId: "m1", text: escapes), at: t0 + 0.01)
        }
        _ = live.apply(.textDelta(itemId: "m1", text: "never shown"), at: t0 + 0.02)
        #expect(live.flush(at: t1) == [text("m1", "start…")])
    }

    @Test func itemTextIsSanitizedToo() {
        var live = LiveTimeline()
        let hostile = TimelineItem(id: "u1", at: t0, kind: .userMessage(text: "\u{1B}[2Jhi\u{202E}"))
        #expect(live.apply(.item(hostile), at: t0) == [TimelineItem(id: "u1", at: t0, kind: .userMessage(text: "hi"))])
        let reply = text("a1", "ok\u{200B}")
        #expect(live.apply(.item(reply), at: t0) == [text("a1", "ok")])
        let notice = TimelineItem(id: "n1", at: t0, kind: .notice(text: "\u{1B}[1mCompacted"))
        #expect(live.apply(.item(notice), at: t0) == [TimelineItem(id: "n1", at: t0, kind: .notice(text: "Compacted"))])
        let plan = TimelineItem(id: "p1", at: t0, kind: .plan([PlanStep(title: "x", state: .active)]))
        #expect(live.apply(.item(plan), at: t0) == [plan])
        let unknown = TimelineItem(id: "k1", at: t0, kind: .unknown)
        #expect(live.apply(.item(unknown), at: t0) == [unknown])
    }

    @Test func trackingIsBounded() {
        var live = LiveTimeline()
        let count = LiveTimeline.maxTracked + 1
        for index in 0..<count {
            _ = live.apply(.item(running("t\(index)")), at: t0)
        }
        let closed = live.closeOpenItems(reason: "Interrupted", at: t1)
        // The oldest running tool was forgotten; the rest close.
        #expect(closed.count == LiveTimeline.maxTracked + 1)
        #expect(closed.first?.id == "t1")
    }
}

