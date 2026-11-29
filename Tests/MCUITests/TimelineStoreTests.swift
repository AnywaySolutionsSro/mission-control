import Foundation
import MCProtocol
import Testing
@testable import MCUI

@MainActor
struct TimelineStoreTests {
    typealias F = TimelineFixtures

    func store(_ items: [TimelineItem] = []) -> TimelineStore {
        let store = TimelineStore(sessionId: "s-1")
        store.replaceAll(items)
        return store
    }

    func call(_ id: String, _ status: ToolCall.Status = .succeeded) -> ToolCall {
        ToolCall(toolUseId: id, name: "Bash", summary: "run \(id)", status: status)
    }

    // MARK: Rows

    @Test func startsIdleAndEmpty() {
        let store = TimelineStore(sessionId: "s-1")
        #expect(store.sessionId == "s-1")
        #expect(store.state == .idle)
        #expect(store.rows.isEmpty && store.visibleRows.isEmpty)
        #expect(store.lastId == nil)
        #expect(store.now == NowModel(plan: nil))
        #expect(store.hiddenCount == 0)
        #expect(store.version == 0)
    }

    @Test func groupsConsecutiveToolCallsIntoOneStrip() {
        let store = store(F.toolHeavy)
        #expect(store.rows.map(\.id) == ["u-1", "a-1", "t-1", "a-2"])
        guard case .tools(_, let calls) = store.rows[2] else { Issue.record("no strip"); return }
        #expect(calls.map(\.id) == ["toolu-read", "toolu-grep", "toolu-edit", "toolu-test", "toolu-mcp", "toolu-lint"])
        #expect(calls[5].status == .running)
        #expect(store.lastId == "a-2")
        #expect(store.state == .ready)
        #expect(store.lastBatchCount == 9)
    }

    @Test func aFinishedToolCallReplacesItsRunningOneInPlace() {
        let store = store(F.toolHeavy)
        let version = store.version
        store.merge([F.updatedToolCall])
        guard case .tools(let id, let calls) = store.rows[2] else { Issue.record("no strip"); return }
        #expect(id == "t-1")
        #expect(calls.count == 6)
        #expect(calls[5].status == .succeeded && calls[5].durationMs == 4_210)
        #expect(store.lastId == "a-2")
        #expect(store.lastBatchCount == 0)
        #expect(store.version == version + 1)
    }

    @Test func replacesAMessageInPlaceAndKeepsOrder() {
        let store = store(F.short)
        store.merge([F.assistant("a-1", 9, "Edited"), F.user("u-2", 10, "Next")])
        #expect(store.rows == [
            .user(id: "u-1", at: F.at(0), text: "Run Unlighthouse on the staging site and summarise the worst pages."),
            .assistant(id: "a-1", at: F.at(9), text: "Edited"),
            .user(id: "u-2", at: F.at(10), text: "Next"),
        ])
        #expect(store.lastId == "u-2")
        #expect(store.lastBatchCount == 1)
    }

    @Test func aRowThatChangesShapeRebuildsTheRows() {
        let store = store([
            F.tool("t-1", 0, call("a")), F.assistant("x", 1, "between"), F.tool("t-2", 2, call("b")),
        ])
        #expect(store.rows.map(\.id) == ["t-1", "x", "t-2"])
        // The text between two tool calls becomes a call: the three join one strip.
        store.merge([F.tool("x", 1, call("x"))])
        guard case .tools(let id, let calls) = store.rows.first, store.rows.count == 1 else {
            Issue.record("not one strip"); return
        }
        #expect(id == "t-1")
        #expect(calls.map(\.id) == ["a", "x", "b"])
        // And back: a call turning into text splits the strip again.
        store.merge([F.user("x", 1, "split")])
        #expect(store.rows.map(\.id) == ["t-1", "x", "t-2"])
        // Its later replacement still finds it after the rebuild.
        store.merge([F.tool("t-2", 2, call("b", .failed))])
        guard case .tools(_, let last) = store.rows[2] else { Issue.record("no strip"); return }
        #expect(last.first?.status == .failed)
    }

    /// A notice is a row of its own; an id that later arrives as the other kind of row is
    /// laid out again in place.
    @Test func aNoticeIsARowAndAnIdThatChangesKindIsRebuilt() {
        let store = store([F.user("u-1", 0, "hi"), TimelineItem(id: "n-1", at: F.at(1), kind: .notice(text: "Interrupted"))])
        #expect(store.rows.map(\.id) == ["u-1", "n-1"])
        store.merge([F.user("n-1", 2, "now a message")])
        guard case .user("n-1", _, "now a message")? = store.rows.last else { Issue.record("no message"); return }
        store.merge([TimelineItem(id: "u-1", at: F.at(0), kind: .notice(text: "now a notice"))])
        guard case .notice("u-1", _, "now a notice")? = store.rows.first else { Issue.record("no notice"); return }
        #expect(store.rows.count == 2)
    }

    @Test func plansAndUnknownRecordsAreNotRows() {
        let store = store(F.withPlan + [TimelineItem(id: "?", at: F.at(50), kind: .unknown)])
        #expect(store.rows.map(\.id) == ["u-1", "a-1", "a-2"])
        // A plan does not break a tool strip either.
        store.merge([F.tool("t-1", 60, call("a")), F.plan("p-3", 61, []), F.tool("t-2", 62, call("b"))])
        guard case .tools(_, let calls) = store.rows.last else { Issue.record("no strip"); return }
        #expect(calls.count == 2)
        #expect(store.lastId == "t-2")
        #expect(store.lastBatchCount == 2)
    }

    @Test func theNewestPlanDrivesNow() {
        let store = store(F.withPlan)
        #expect(store.now.doneCount == 2)
        #expect(store.now.activeTitle == "Fix layout shifts on /pricing")
        #expect(store.lastId == "a-2")
        // An older plan updated later does not replace the newest one.
        store.merge([F.plan("p-1", 2, [PlanStep(title: "old", state: .active)])])
        #expect(store.now.activeTitle == "Fix layout shifts on /pricing")
        // The newest plan updated does.
        store.merge([F.plan("p-2", 40, [PlanStep(title: "done", state: .done)])])
        #expect(store.now.fraction == 1)
        #expect(store.lastId == "a-2")
    }

    @Test func anIdNeverChangesCategory() {
        let unknown = TimelineItem(id: "?", at: F.at(1), kind: .unknown)
        let store = store([F.user("u-1", 0, "hi"), unknown, F.plan("p-1", 2, [PlanStep(title: "a", state: .active)])])
        store.merge([
            F.plan("u-1", 3, []),                 // a row does not become a plan
            F.user("?", 4, "now a row"),          // an unknown record does not become a row
            F.user("p-1", 5, "nor a plan"),       // a plan does not become a row
            F.plan("?", 6, []),                   // an unknown record does not become the plan
            TimelineItem(id: "p-1", at: F.at(7), kind: .unknown),
        ])
        #expect(store.rows.map(\.id) == ["u-1"])
        #expect(store.now.activeTitle == "a")
        // A plan is never the cursor (R2 M-1).
        #expect(store.lastId == "?")
    }

    @Test func aPlanNeverBecomesTheWatchCursor() {
        let store = store([F.plan("plan", 0, [PlanStep(title: "a", state: .active)])])
        #expect(store.lastId == nil)
        store.merge([F.user("u-1", 1, "hi"), F.plan("plan", 2, [PlanStep(title: "b", state: .active)])])
        #expect(store.lastId == "u-1")
        #expect(store.now.activeTitle == "b")
    }

    @Test func resetReplacesEverything() {
        let store = store(F.withPlan)
        store.showEarlier()
        store.replaceAll(F.short)
        #expect(store.rows.map(\.id) == ["u-1", "a-1"])
        #expect(store.now == NowModel(plan: nil))
        #expect(store.lastId == "a-1")
        store.replaceAll([])
        #expect(store.rows.isEmpty)
        #expect(store.lastId == nil)
        #expect(store.state == .ready)
    }

    // MARK: Text

    @Test func sanitizesUserTextButKeepsItsLines() {
        let store = store(F.hostile)
        guard case .user(_, _, let text) = store.rows[0] else { Issue.record("no user row"); return }
        #expect(!text.unicodeScalars.contains { $0 == "\u{1B}" || $0 == "\u{07}" })
        #expect(text.contains("clear the screen"))
        let multi = TimelineText.user("one\r\ntwo\u{1B}[31m\n\n\u{202E}three")
        #expect(multi == "one\ntwo\n\nthree")
    }

    @Test func boundsUserAndAssistantText() {
        let huge = String(repeating: "x", count: TimelineStore.Limits.assistantText + 10)
        #expect(TimelineText.assistant(huge).count == TimelineStore.Limits.assistantText)
        #expect(TimelineText.assistant("**kept** as Markdown") == "**kept** as Markdown")
        let user = TimelineText.user(huge)
        #expect(user.count <= TimelineStore.Limits.userText)
        let lines = TimelineText.user(String(repeating: "ab\n", count: TimelineStore.Limits.userText))
        #expect(lines.count <= TimelineStore.Limits.userText)
        let blank = TimelineText.user(String(repeating: "\n", count: TimelineStore.Limits.userText * 2))
        #expect(blank.count < TimelineStore.Limits.userText)
    }

    // MARK: Window and cap

    @Test func windowsTheTailAndShowsEarlierOnRequest() {
        let store = store(F.long(count: 1_000))
        #expect(store.rows.count == 750)
        #expect(store.visibleRows == Array(store.rows.suffix(200)))
        #expect(store.hiddenCount == 550)
        store.showEarlier()
        #expect(store.visibleRows.count == 400)
        store.showEarlier()
        store.showEarlier()
        #expect(store.hiddenCount == 0)
        #expect(store.windowSize == 800)
        store.showEarlier()
        #expect(store.windowSize == 800)
        // New rows keep the grown window.
        store.merge([F.user("new", 9_999, "more")])
        #expect(store.visibleRows.count == 751)
        #expect(store.visibleRows.last?.id == "new")
    }

    @Test func capsTheItemsAndKeepsThePlan() {
        let plan = F.plan("p-1", 0, [PlanStep(title: "keep me", state: .active)])
        let store = store([plan] + F.long(count: 4_999))
        #expect(store.rows.count == 3_750)
        store.merge([F.user("u-last", 99_999, "one more")])
        // Past 5,000: trimmed to the newest 4,500 rows' items, the plan kept.
        #expect(store.rows.first?.id == "u-500")
        #expect(store.rows.last?.id == "u-last")
        #expect(store.now.activeTitle == "keep me")
        #expect(store.lastId == "u-last")
        store.merge([F.plan("p-1", 0, [PlanStep(title: "still the plan", state: .active)])])
        #expect(store.now.activeTitle == "still the plan")
    }

    @Test func aLateReplacementOfATrimmedRowIsIgnored() {
        let store = store([F.tool("t-old", 0, call("old", .running))] + F.long(count: 4_999))
        store.merge([F.user("u-last", 99_999, "one more")])
        #expect(!store.rows.contains { $0.id == "t-old" })
        // The background call it showed finishes long after (R2 M-2).
        store.merge([F.tool("t-old", 0, call("old"))])
        #expect(!store.rows.contains { $0.id == "t-old" })
        #expect(store.lastId == "u-last")
        #expect(store.lastBatchCount == 0)
        // A reset forgets what was trimmed.
        store.replaceAll([F.tool("t-old", 0, call("old"))])
        #expect(store.rows.map(\.id) == ["t-old"])
    }

    @Test func trimmedIdsAreBounded() {
        let store = TimelineStore(sessionId: "s-1")
        // Each round trims 501 rows' items; past `Limits.items` remembered, the oldest go.
        for round in 0..<12 {
            store.merge((0..<5_001).map { F.user("r\(round)-\($0)", TimeInterval($0), "x") })
        }
        store.merge([F.user("r0-0", 0, "back")])
        #expect(store.rows.last?.id == "r0-0")
        store.merge([F.user("r11-0", 0, "trimmed")])
        #expect(store.rows.last?.id == "r0-0")
    }

    @Test func unknownRecordsCountTowardsTheCapWithoutDroppingRows() {
        let unknowns = (0..<4_999).map { TimelineItem(id: "?\($0)", at: F.at(0), kind: .unknown) }
        let store = store([F.user("u-1", 0, "hi")] + unknowns)
        store.merge([TimelineItem(id: "?last", at: F.at(1), kind: .unknown)])
        #expect(store.rows.map(\.id) == ["u-1"])
        #expect(store.lastId == "?last")
    }

    /// The fastest of `runs` timings of `body`. Other work on the machine only ever adds
    /// time, so the minimum is the closest to what the work itself costs.
    func fastest(of runs: Int = 25, _ body: () -> Duration) -> Duration {
        (0..<runs).map { _ in body() }.min() ?? .zero
    }

    /// Scaling, not speed: how long a merge takes says more about the machine than about
    /// the store, but how the time grows with the input is the store's own.
    @Test func mergingFiveThousandItemsScalesLinearly() {
        let items = F.long(count: 5_000)
        let store = TimelineStore(sessionId: "s-1")
        store.merge(items)
        #expect(store.rowCount == 3_750)
        #expect(store.visibleRows.count == TimelineStore.Limits.window)
        let clock = ContinuousClock()
        func merging(_ count: Int) -> Duration {
            let part = Array(items.prefix(count))
            return fastest {
                let fresh = TimelineStore(sessionId: "s-1")
                return clock.measure { fresh.merge(part) }
            }
        }
        // Eight times the items can never take more than 8× the time while the work is linear
        // (today about 2×: a merge also has a part that does not grow, drawing the window).
        // Quadratic work breaks the bound once it costs about as much at 4000 items as the
        // 50 ms this test used to allow at 5000, whatever the machine's speed.
        let eighth = merging(500)
        let whole = merging(4_000)
        #expect(whole < eighth * 8, "merging 4000 items took \(whole), 500 took \(eighth)")
    }

    /// Appending to a large store costs what appending to a small one does (below the cap:
    /// no trim), so a long conversation does not slow down with every message.
    @Test func appendingToALargeStoreCostsNoMoreThanToASmallOne() {
        let items = F.long(count: 4_000)
        let clock = ContinuousClock()
        func appending(to count: Int) -> Duration {
            let part = Array(items.prefix(count))
            return fastest {
                let store = TimelineStore(sessionId: "s-2")
                store.merge(part)
                return clock.measure {
                    for index in 0..<200 { store.merge([F.user("u-next-\(index)", 1, "next")]) }
                }
            }
        }
        // Sixteen times the store. Today the two cost the same; an append that redoes real work
        // for every stored item (sorting, rebuilding the rows) costs many times more there.
        let small = appending(to: 250)
        let large = appending(to: 4_000)
        #expect(large < small * 4, "200 appends to 4000 items took \(large), to 250 took \(small)")
    }

    // MARK: States

    @Test func anEndedConversationStopsItsRunningCalls() {
        let store = store([F.tool("t-1", 0, call("a", .running)), F.tool("t-2", 1, call("b"))])
        store.markEnded()
        guard case .tools(_, let calls) = store.rows.first else { Issue.record("no strip"); return }
        #expect(calls.map(\.status) == [.failed, .succeeded])
        #expect(calls.first?.detail == ToolCall.stoppedDetail)
    }

    @Test func statesAreSetByTheModelAndEndedSticks() {
        let store = TimelineStore(sessionId: "s-1")
        store.markUnavailable("timeline \u{1B}[31mnot available")
        #expect(store.state == .unavailable("timeline not available"))
        store.merge([])
        #expect(store.state == .ready)
        store.markEnded()
        store.merge(F.short)
        #expect(store.state == .ended)
        #expect(store.rows.count == 2)
    }
}
