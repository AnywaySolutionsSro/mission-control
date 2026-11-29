import AppKit
import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// The per-frame gate (spec §8a.2: "the client applies at most one update per frame").
struct FrameCoalescerTests {
    typealias F = TimelineFixtures

    let t0 = Fixtures.now

    func grow(_ id: String, _ step: Int) -> TimelineItem {
        F.assistant(id, 0, "text " + String(repeating: "x", count: step))
    }

    @Test func updatesFasterThanTheDisplayCollapseToOnePerFrame() {
        var coalescer = FrameCoalescer<TimelineItem>()
        for step in 0..<10 { coalescer.push(grow("m1", step), at: t0 + Double(step) * 0.001) }
        #expect(coalescer.count == 1)
        // Inside the frame.
        #expect(coalescer.drain(at: t0 + 0.012).isEmpty)
        // One update, the latest text.
        let drained = coalescer.drain(at: t0 + 0.017)
        #expect(drained == [grow("m1", 9)])
        #expect(coalescer.isEmpty && coalescer.deadline == nil)
        #expect(coalescer.drain(at: t0 + 1).isEmpty)
    }

    @Test func heldUpdatesKeepTheirOrderOfArrival() {
        var coalescer = FrameCoalescer<TimelineItem>()
        coalescer.push(grow("m1", 1), at: t0)
        coalescer.push(F.user("u1", 0, "hello"), at: t0)
        coalescer.push(grow("m1", 2), at: t0)
        coalescer.push(grow("m2", 1), at: t0)
        #expect(coalescer.flush(at: t0).map(\.id) == ["m1", "u1", "m2"])
        #expect(coalescer.flush(at: t0).isEmpty)
    }

    @Test func aFrameIsNeverShorterThanOneSinceTheLastHandOut() throws {
        var coalescer = FrameCoalescer<TimelineItem>(frame: .milliseconds(20))
        #expect(coalescer.frame == 0.02)
        coalescer.push(grow("m1", 1), at: t0)
        #expect(coalescer.deadline == t0 + 0.02)
        #expect(coalescer.drain(at: t0 + 0.02).count == 1)
        // Held right after a hand-out: due one frame after that hand-out.
        coalescer.push(grow("m1", 2), at: t0 + 0.021)
        // (A `Date` this far from its reference keeps microseconds, not more.)
        #expect(abs(try #require(coalescer.deadline).timeIntervalSince(t0) - 0.04) < 1e-5)
        #expect(coalescer.drain(at: t0 + 0.039).isEmpty)
        #expect(coalescer.drain(at: t0 + 0.041).count == 1)
        // Held long after one: due at once.
        coalescer.push(grow("m1", 3), at: t0 + 5)
        #expect(coalescer.drain(at: t0 + 5).count == 1)
    }

    /// A wall clock can be set back. Nothing held waits more than a frame, and a hand-out
    /// time that now lies in the future is not believed.
    @Test func aClockThatMovesBackNeverStallsTheStream() throws {
        var coalescer = FrameCoalescer<TimelineItem>()
        let frame = coalescer.frame
        var passed = [coalescer.passes(at: t0)]
        // An hour back, right after a hand-out: the update passes, it is not held for an hour.
        passed.append(coalescer.passes(at: t0 - 3_600))
        #expect(passed == [true, true])
        // Held after a hand-out that is now in the future: due within one frame of now.
        _ = coalescer.flush(at: t0)
        coalescer.push(grow("m1", 1), at: t0 - 7_200)
        #expect(abs(try #require(coalescer.deadline).timeIntervalSince(t0 - 7_200) - frame) < 1e-5)
        #expect(abs(try #require(coalescer.delay(at: t0 - 7_200)) - frame) < 1e-5)
        // The clock moves back again while it is held: the frame is over, and the wait to
        // schedule is still at most one frame.
        #expect(try #require(coalescer.delay(at: t0 - 9_000)) == frame)
        #expect(coalescer.drain(at: t0 - 9_000) == [grow("m1", 1)])
        // Forward by a day while something is held: due at once.
        coalescer.push(grow("m1", 2), at: t0)
        #expect(coalescer.delay(at: t0 + 86_400) == 0)
        #expect(coalescer.drain(at: t0 + 86_400).count == 1)
        #expect(coalescer.delay(at: t0) == nil)
    }

    @Test func theFirstUpdateOfAFramePassesStraightThrough() {
        var coalescer = FrameCoalescer<TimelineItem>()
        var passed: [Bool] = []
        passed.append(coalescer.passes(at: t0))
        // The frame has had its hand-out: the next ones are held.
        passed.append(coalescer.passes(at: t0 + 0.005))
        coalescer.push(grow("m1", 1), at: t0 + 0.005)
        // Never past something held, however late.
        passed.append(coalescer.passes(at: t0 + 1))
        #expect(passed == [true, false, false])
        #expect(coalescer.drain(at: t0 + 0.016).isEmpty)
        #expect(coalescer.drain(at: t0 + 0.017).count == 1)
        passed = [coalescer.passes(at: t0 + 0.02), coalescer.passes(at: t0 + 0.034)]
        #expect(passed == [false, true])
    }

    @Test func anUpdateThatMayNotReplaceIsHeldAfterTheOneItFollows() {
        var coalescer = FrameCoalescer<TimelineItem> { old, new in old.at == new.at }
        coalescer.push(F.user("a", 1, "one"), at: t0)
        coalescer.push(F.user("a", 2, "two"), at: t0)
        coalescer.push(F.user("a", 2, "three"), at: t0)
        #expect(coalescer.flush(at: t0) == [F.user("a", 1, "one"), F.user("a", 2, "three")])
    }

    /// Only updates the store would treat alike may replace one another.
    @Test func timelineItemsReplaceOnlyTheirOwnKind() {
        func tool(_ use: String, parent: String? = nil, question: QuestionPrompt? = nil) -> TimelineItem {
            F.tool("x", 0, ToolCall(
                toolUseId: use, name: "Read", summary: "f", status: .running, question: question, parentToolUseId: parent))
        }
        let user = F.user("x", 0, "u"), reply = F.assistant("x", 0, "a")
        let notice = TimelineItem(id: "x", at: F.at(0), kind: .notice(text: "n"))
        let plan = F.plan("x", 0, []), unknown = TimelineItem(id: "x", at: F.at(0), kind: .unknown)
        let same: [(TimelineItem, TimelineItem)] = [
            (user, user), (user, reply), (reply, user), (reply, reply), (notice, notice), (plan, plan), (unknown, unknown),
            (tool("t"), tool("t")), (tool("t", parent: "p"), tool("t", parent: "p")),
        ]
        for (old, new) in same {
            #expect(TimelineFlow.replaces(old, new), "\(old.kind) then \(new.kind)")
        }
        let different: [(TimelineItem, TimelineItem)] = [
            (user, notice), (reply, plan), (plan, unknown), (unknown, user), (tool("t"), reply), (reply, tool("t")),
            (tool("t"), tool("other")), (tool("t"), tool("t", parent: "p")),
            (tool("t"), tool("t", question: QuestionPrompt(items: []))),
        ]
        for (old, new) in different {
            #expect(!TimelineFlow.replaces(old, new), "\(old.kind) then \(new.kind)")
        }
    }
}

/// The model behind the gate: what the store sees, and that nothing is lost or reordered.
@MainActor
struct TimelineFlowTests {
    typealias F = TimelineFixtures
    typealias L = LongConversation

    let clock = FeelClock()
    let frames = ManualFrames()

    /// A model behind the gate, a second after its conversation loaded (so the frame that
    /// loaded it is over).
    func model(items: Int) -> AppModel {
        let model = L.model(items: items, clock: clock, frames: frames)
        clock.advance(1)
        return model
    }

    func send(_ model: AppModel, _ items: [TimelineItem], reset: Bool = false) {
        model.apply(.timeline(sessionId: L.sessionId, items: items, reset: reset))
    }

    @Test func aBurstOfUpdatesReachesTheStoreOncePerFrame() {
        let model = model(items: 40)
        let store = model.timeline(for: L.sessionId)
        let applied = model.timelineFlow.applied
        let version = store.version
        // The first one of a frame goes straight through (first token at once).
        send(model, [F.assistant("m-last", 0, "one")])
        #expect(store.version == version + 1)
        #expect(!frames.isWaiting)
        // Ten more within the frame: held, one hand-out asked for.
        for step in 0..<10 {
            clock.advance(0.001)
            send(model, [F.assistant("m-last", 0, "one" + String(repeating: "+", count: step + 1))])
        }
        #expect(store.version == version + 1)
        #expect(frames.delays.count == 1)
        #expect(abs(frames.delays[0] - (FeelBudget.frame.timeInterval - 0.001)) < 1e-5)
        clock.advance(0.016)
        frames.endFrame()
        #expect(store.version == version + 2)
        #expect(model.timelineFlow.applied == applied + 2)
        #expect(L.text(of: "m-last", in: model) == "one++++++++++")
        #expect(store.lastBuiltRowIds == ["m-last"])
        // Nothing held: the frame ending again does nothing.
        frames.endFrame()
        #expect(store.version == version + 2)
    }

    /// Holding updates changes when the store sees them, never what it ends up with.
    @Test func coalescedAndImmediateUpdatesEndInTheSameRows() {
        func call(_ use: String, parent: String? = nil, status: ToolCall.Status = .running) -> ToolCall {
            ToolCall(toolUseId: use, name: "Read", summary: use, status: status, parentToolUseId: parent)
        }
        // New rows, growth, a tool finishing, a call nesting under another, and ids that
        // come back as another kind of record (hostile).
        let stream: [TimelineItem] = [
            F.assistant("m-last", 0, "grown"), F.user("u-new", 1, "next"), F.tool("t-a", 2, call("a")),
            F.tool("t-b", 3, call("b", parent: "a")), F.assistant("m-new", 4, "re"), F.assistant("m-new", 4, "reply"),
            F.tool("t-a", 2, call("a", status: .succeeded)), F.tool("t-b", 3, call("b")),
            F.plan("p", 5, [PlanStep(title: "one", state: .active)]), F.plan("p", 5, [PlanStep(title: "one", state: .done)]),
            F.tool("m-new", 4, call("c")), F.assistant("t-a", 6, "now text"), F.user("p", 7, "a plan's id"),
            F.assistant("m-last", 0, "grown more"), TimelineItem(id: "n", at: F.at(8), kind: .notice(text: "Interrupted")),
            TimelineItem(id: "n", at: F.at(8), kind: .unknown), F.user("u-new", 1, "next, edited"),
        ]
        let immediate = L.model(items: 40)
        let held = model(items: 40)
        for item in stream {
            immediate.apply(.timeline(sessionId: L.sessionId, items: [item], reset: false))
            send(held, [item])
        }
        #expect(held.timelineFlow.coalescer.count > 1)
        frames.endFrame()
        let expected = immediate.timeline(for: L.sessionId)
        let actual = held.timeline(for: L.sessionId)
        #expect(actual.rows == expected.rows)
        #expect(actual.now == expected.now)
        #expect(actual.lastId == expected.lastId)
    }

    @Test func aResetDropsWhatIsHeldAndIsAppliedAtOnce() {
        let model = model(items: 40)
        send(model, [F.assistant("m-last", 0, "one")])
        send(model, [F.assistant("m-last", 0, "held and superseded")])
        #expect(model.timelineFlow.coalescer.count == 1)
        send(model, F.short, reset: true)
        #expect(model.timelineFlow.coalescer.isEmpty)
        #expect(model.timeline(for: L.sessionId).rows.map(\.id) == ["u-1", "a-1"])
        frames.endFrame()
        #expect(model.timeline(for: L.sessionId).rows.map(\.id) == ["u-1", "a-1"])
    }

    @Test func leavingTheSessionAppliesWhatIsHeldFirst() {
        let model = model(items: 40)
        send(model, [F.assistant("m-last", 0, "one")])
        send(model, [F.assistant("m-last", 0, "held"), F.user("u-held", 1, "also held")])
        #expect(L.text(of: "m-last", in: model) == "one")
        model.select(session: L.otherSessionId)
        let left = model.timeline(for: L.sessionId)
        #expect(left.rows.suffix(2).map(\.id) == ["m-last", "u-held"])
        #expect(left.lastId == "u-held")
        // The hand-out that was asked for finds nothing, and nothing lands in the new session.
        frames.endFrame()
        #expect(model.timeline(for: L.otherSessionId).rowCount == 0)
        // An answer for a session no longer watched is dropped, as before.
        send(model, [F.user("u-late", 2, "late")])
        #expect(left.lastId == "u-held")
    }

    @Test func aFloodIsAppliedBeforeItCanGrowPastTheItemCap() {
        let model = model(items: 10)
        send(model, [F.user("first", 0, "passes")])
        let flood = (0..<TimelineStore.Limits.items).map { F.user("flood-\($0)", 1, "x") }
        send(model, flood)
        #expect(model.timelineFlow.coalescer.isEmpty)
        #expect(model.timeline(for: L.sessionId).lastId == "flood-\(TimelineStore.Limits.items - 1)")
    }

    @Test func whatIsHeldForAConversationThatIsGoneIsDropped() {
        let model = model(items: 10)
        send(model, [F.user("first", 0, "passes")])
        send(model, [F.user("held", 1, "held")])
        model.timelines[L.sessionId] = nil
        let applied = model.timelineFlow.applied
        model.flushTimeline()
        #expect(model.timelineFlow.applied == applied)
        #expect(model.timelineFlow.coalescer.isEmpty)
    }

    /// Without a window the gate is off: every batch is applied when it arrives.
    @Test func aModelNothingDrawsAppliesEveryBatchAtOnce() {
        let model = L.model(items: 10, clock: clock)
        #expect(!model.timelineFlow.isCoalescing)
        send(model, [F.assistant("m-last", 0, "one")])
        send(model, [F.assistant("m-last", 0, "two")])
        #expect(L.text(of: "m-last", in: model) == "two")
    }

    /// The model's clock is a wall clock. Set back in the middle of a stream, every update
    /// still reaches the store within one frame of real time.
    @Test func theStreamKeepsFlowingWhenTheClockMovesBack() {
        let model = model(items: 10)
        let store = model.timeline(for: L.sessionId)
        send(model, [F.assistant("m-last", 0, "one")])
        send(model, [F.assistant("m-last", 0, "two")])
        frames.endFrame()
        #expect(L.text(of: "m-last", in: model) == "two")
        // An hour back. The next update is applied at once: the last hand-out is in the future.
        clock.advance(-3_600)
        let version = store.version
        send(model, [F.assistant("m-last", 0, "three")])
        #expect(store.version == version + 1)
        // Back again while one is held: the hand-out is asked for within one frame.
        send(model, [F.assistant("m-last", 0, "four")])
        clock.advance(-3_600)
        send(model, [F.assistant("m-last", 0, "five")])
        #expect(frames.delays.allSatisfy { $0 >= 0 && $0 <= FeelBudget.frame.timeInterval })
        #expect(frames.delays.count == 2)
        frames.endFrame()
        #expect(L.text(of: "m-last", in: model) == "five")
        #expect(model.timelineFlow.coalescer.isEmpty)
    }

    @Test func theWindowTurnsTheGateOnAndTheFrameEndsByItself() async {
        let model = L.model(items: 10)
        #expect(!model.timelineFlow.isCoalescing)
        model.coalesceTimelineFrames()
        #expect(model.timelineFlow.isCoalescing)
        // The real scheduler: the held update is applied after the frame, with no help.
        // (The model's clock stands still, so the frame that loaded the conversation is open.)
        let version = model.timeline(for: L.sessionId).version
        send(model, [F.assistant("m-last", 0, "one")])
        send(model, [F.assistant("m-last", 0, "two")])
        send(model, [F.assistant("m-last", 0, "three")])
        #expect(model.timeline(for: L.sessionId).version == version)
        var turns = 0
        while model.timelineFlow.isScheduled, turns < 600 {
            try? await Task.sleep(for: .milliseconds(10))
            turns += 1
        }
        #expect(L.text(of: "m-last", in: model) == "three")
        #expect(model.timeline(for: L.sessionId).version == version + 1)
        var ran = false
        await TimelineFlow.run(after: -1) { ran = true }.value
        #expect(ran)
    }

    /// The window is what turns the gate on: a root view that appears.
    @Test func aRootViewThatAppearsTurnsTheGateOn() {
        let model = L.model(items: 10)
        let host = NSHostingView(rootView: RootView(model: model, terminalHost: nil))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1_000, height: 700), styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        #expect(model.timelineFlow.isCoalescing)
    }
}
