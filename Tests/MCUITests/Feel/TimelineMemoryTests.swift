import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// Spec §8a.2, memory: a session at the cap fits its budget, an idle one keeps its last
/// window, and one over its budget loses its oldest rows.
@MainActor
struct TimelineMemoryTests {
    typealias F = TimelineFixtures
    typealias L = LongConversation

    let clock = FeelClock()
    let sent = SentMessages()

    func model(items: Int, textBytes: Int? = nil) -> AppModel {
        let model = L.model(items: items, textBytes: textBytes, clock: clock)
        let sent = sent
        model.onSend = { sent.record($0) }
        return model
    }

    @Test func aSessionAtTheCapStaysUnderItsMemoryBudget() {
        let store = L.model(items: 5_000, textBytes: 4_096).timeline(for: L.sessionId)
        let bytes = TimelineMemory.bytes(of: store)
        #expect(bytes <= FeelBudget.clientBytesPerSession)
        // The estimate counts what is held: at least every message's text once.
        #expect(bytes >= 4_999 * 4_096)
    }

    @Test func theEstimateCountsTextCopiesAndCalls() {
        #expect(TimelineMemory.messageBytes("héllo", isUser: false) == TimelineMemory.rowOverhead + 6)
        #expect(TimelineMemory.messageBytes("héllo", isUser: true) == TimelineMemory.rowOverhead + 12)
        let call = ToolCall(
            toolUseId: "toolu-1", name: "Read", summary: "a.swift", detail: "12345", status: .succeeded,
            filePath: "a.swift", parentToolUseId: "toolu-0")
        #expect(TimelineMemory.callBytes(call) == TimelineMemory.callOverhead + 2 * (7 + 4 + 7 + 5 + 7 + 7))
        let question = QuestionPrompt(items: [])
        let asking = ToolCall(toolUseId: "q", name: "AskUserQuestion", summary: "", status: .running, question: question)
        #expect(TimelineMemory.callBytes(asking) > TimelineMemory.callOverhead + 2 * 16)
        // A store's estimate is the sum over its rows, the calls under a call included.
        let store = TimelineStore(sessionId: "s")
        store.merge([
            F.user("u", 0, "hi"), F.assistant("a", 1, "hello"),
            TimelineItem(id: "n", at: F.at(2), kind: .notice(text: "Compacted")),
            F.tool("t", 3, call), F.tool("c", 4, ToolCall(toolUseId: "child", name: "Read", summary: "", status: .running, parentToolUseId: "toolu-1")),
        ])
        let child = TimelineMemory.callOverhead + 2 * (5 + 4 + 7)
        #expect(store.footprint == (256 + 4) + (256 + 5) + (256 + 9) + 256 + TimelineMemory.callBytes(call) + child)
    }

    @Test func anIdleSessionKeepsOnlyItsLastWindow() {
        let model = model(items: 2_000)
        let store = model.timeline(for: L.sessionId)
        let lastId = store.lastId
        let total = store.rowCount
        #expect(total > 1_000)
        model.select(session: L.otherSessionId)
        // Nine minutes: nothing goes.
        clock.advance(9 * 60)
        model.tick()
        #expect(store.rowCount == total)
        clock.advance(61)
        model.tick()
        #expect(store.rowCount == 200)
        #expect(store.visibleRows.count == 200)
        #expect(store.visibleRows.last?.id == "m-last")
        #expect(store.setAsideCount == total - 200)
        #expect(store.hiddenCount == total - 200)
        // The cursor stays: reopening asks only for what came after.
        #expect(store.lastId == lastId)
        model.tick()
        #expect(store.rowCount == 200)
        model.select(session: L.sessionId)
        #expect(sent.all.last == .watchTimeline(sessionId: L.sessionId, after: lastId))
        // An update of a row set aside is not a new row at the bottom.
        model.apply(.timeline(sessionId: L.sessionId, items: [F.user("u-0", 0, "edited long ago")], reset: false))
        #expect(store.rowCount == 200)
    }

    @Test func theShownSessionIsNeverTrimmedForBeingIdle() {
        let model = model(items: 2_000)
        let store = model.timeline(for: L.sessionId)
        let total = store.rowCount
        // The link drops: the conversation is shown, not watched.
        model.apply(ConnectionState.reconnecting(attempt: 1))
        clock.advance(3_600)
        model.tick()
        #expect(store.rowCount == total)
        #expect(model.timelineFlow.idleSince.isEmpty)
        // Another area over it: idle from the next tick on.
        model.show(.home)
        model.tick()
        #expect(model.timelineFlow.idleSince[L.sessionId] == clock.now)
        clock.advance(601)
        model.tick()
        #expect(store.rowCount == 200)
        // A conversation that is gone leaves no clock behind.
        model.timelines[L.sessionId] = nil
        model.tick()
        #expect(model.timelineFlow.idleSince.isEmpty)
    }

    @Test func showEarlierOnRowsSetAsideAsksForTheConversationAgain() {
        let model = model(items: 2_000)
        let store = model.timeline(for: L.sessionId)
        let all = L.items(2_000, streaming: "m-last")
        model.select(session: L.otherSessionId)
        clock.advance(601)
        model.tick()
        model.select(session: L.sessionId)
        #expect(store.hiddenCount > 0)
        // The user reads history: the reload must not pull them down.
        store.follower.scrolled(isNearBottom: false, userInteracting: true)
        let before = sent.all.count
        store.showEarlier()
        #expect(sent.all.suffix(1) == [.watchTimeline(sessionId: L.sessionId, after: nil)])
        #expect(sent.all.count == before + 1)
        #expect(store.isReloadingEarlier)
        model.apply(.timeline(sessionId: L.sessionId, items: all, reset: true))
        #expect(!store.isReloadingEarlier)
        #expect(store.setAsideCount == 0)
        #expect(store.windowSize == 400)
        #expect(store.visibleRows.count == 400)
        #expect(!store.follower.isFollowing)
        // From here "Show earlier" grows the window as usual.
        store.showEarlier()
        #expect(store.windowSize == 600)
        #expect(sent.all.count == before + 1)
        // An ordinary reset (a resync after a drop) keeps a reader's window, and never pulls
        // them down (N1).
        model.apply(.timeline(sessionId: L.sessionId, items: all, reset: true))
        #expect(store.windowSize == 600)
        #expect(!store.follower.isFollowing)
    }

    @Test func aReloadIsAskedOnlyOfAHostThatIsWatchingTheSession() {
        let model = model(items: 10)
        let before = sent.all.count
        #expect(!model.reloadTimeline(L.otherSessionId))
        model.apply(ConnectionState.reconnecting(attempt: 1))
        #expect(!model.reloadTimeline(L.sessionId))
        #expect(sent.all.count == before)
        #expect(model.toast?.message == AppModel.reloadNeedsLinkMessage)
    }

    /// Without a connection "Show earlier" says so, and expects no answer: a later reset
    /// opens the usual window.
    @Test func showEarlierWithoutALinkSaysSoAndExpectsNothing() {
        let model = model(items: 2_000)
        let store = model.timeline(for: L.sessionId)
        model.select(session: L.otherSessionId)
        clock.advance(601)
        model.tick()
        model.select(session: L.sessionId)
        model.apply(ConnectionState.reconnecting(attempt: 1))
        model.dismissToast()
        store.showEarlier()
        #expect(model.toast?.message == AppModel.reloadNeedsLinkMessage)
        #expect(!store.isReloadingEarlier)
        #expect(store.windowSize == 200)
        // A store no model owns has nobody to ask.
        let lone = TimelineStore(sessionId: "s")
        lone.merge((0..<300).map { F.user("u-\($0)", 0, "x") })
        lone.keepLastWindow()
        lone.showEarlier()
        #expect(!lone.isReloadingEarlier)
    }

    @Test func aConversationOverItsByteBudgetSetsItsOldestRowsAside() {
        let store = TimelineStore(sessionId: "s")
        store.merge((0..<600).map { F.assistant("m-\($0)", TimeInterval($0), String(repeating: "x", count: 10_000)) })
        let each = TimelineMemory.messageBytes(String(repeating: "x", count: 10_000), isUser: false)
        #expect(store.footprint == 600 * each)
        // At its budget: nothing goes.
        store.shrink(toBytes: 600 * each)
        #expect(store.rowCount == 600)
        // One byte over: down to nine tenths, so the next rows do not shrink it again.
        store.shrink(toBytes: 600 * each - 1)
        #expect(store.rowCount == 539)
        #expect(store.rows.first?.id == "m-61")
        #expect(store.footprint <= Int(Double(600 * each - 1) * TimelineStore.shrinkTarget))
        store.merge((600..<640).map { F.assistant("m-\($0)", TimeInterval($0), String(repeating: "x", count: 10_000)) })
        store.shrink(toBytes: 600 * each - 1)
        #expect(store.rowCount == 579)
        // The rows are set aside, not lost: "Show earlier" counts them.
        #expect(store.setAsideCount == 61)
        #expect(store.hiddenCount == 61 + 379)
        // The open window always stays, whatever the budget.
        store.showEarlier()
        #expect(store.windowSize == 400)
        store.shrink(toBytes: 0)
        #expect(store.rowCount == 400)
        #expect(store.visibleRows.count == 400)
        #expect(store.setAsideCount == 240)
        // A late update of a row set aside is ignored.
        store.merge([F.assistant("m-0", 0, "late")])
        #expect(store.rowCount == 400)
    }

    @Test func theModelShrinksAnyConversationOverTheSessionBudget() {
        let model = model(items: 10)
        let store = model.timeline(for: L.sessionId)
        let big = String(repeating: "x", count: 60_000)
        let rows = FeelBudget.clientBytesPerSession / TimelineMemory.messageBytes(big, isUser: false) + 50
        let items = (0..<rows).map { F.assistant("big-\($0)", 0, big) }
        model.apply(.timeline(sessionId: L.sessionId, items: items, reset: true))
        #expect(TimelineMemory.bytes(of: store) > FeelBudget.clientBytesPerSession)
        model.tick()
        #expect(TimelineMemory.bytes(of: store) <= FeelBudget.clientBytesPerSession * 9 / 10)
        #expect(store.rowCount >= TimelineStore.Limits.window)
        #expect(store.visibleRows.last?.id == "big-\(rows - 1)")
        let aside = store.setAsideCount
        #expect(aside > 50)
        // Under its budget now: the next tick takes nothing more.
        model.tick()
        #expect(store.setAsideCount == aside)
        // "Show earlier" pages through the rows held, then brings the rest back from the host.
        while store.rowCount > store.visibleRows.count { store.showEarlier() }
        let before = sent.all.count
        store.showEarlier()
        #expect(sent.all.count == before + 1)
        #expect(store.isReloadingEarlier)
        let window = store.windowSize
        model.apply(.timeline(sessionId: L.sessionId, items: items, reset: true))
        #expect(store.windowSize == window + 200)
        #expect(store.setAsideCount == 0)
        // The rows just paged to stay, even over the budget.
        model.tick()
        #expect(store.visibleRows.count == rows)
    }
}
