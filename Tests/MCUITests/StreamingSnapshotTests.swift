import AppKit
import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// Which rows a store built again in its last update (spec §8a.2: "one delta invalidates
/// exactly one row"). A row taken from the store's cache is not counted.
@MainActor
struct RowProbe {
    let store: TimelineStore

    init(_ store: TimelineStore) {
        self.store = store
    }

    var recomputedRows: [String] { store.lastBuiltRowIds }
    var visibleRowCount: Int { store.visibleRows.count }
}

/// Structured sessions in the conversation: notices as thin centred rows, subagent work
/// nested under its parent capsule, "edited" calls (spec §4.5, §8).
@MainActor
struct StructuredTimelineTests {
    typealias F = TimelineFixtures

    static func notice(_ id: String, _ seconds: TimeInterval, _ text: String) -> TimelineItem {
        TimelineItem(id: id, at: F.at(seconds), kind: .notice(text: text))
    }

    static func call(
        _ id: String, name: String = "Read", summary: String = "file.swift", status: ToolCall.Status = .succeeded,
        parent: String? = nil, userModified: Bool? = nil, question: QuestionPrompt? = nil
    ) -> ToolCall {
        ToolCall(
            toolUseId: id, name: name, summary: summary, status: status, question: question, parentToolUseId: parent,
            userModified: userModified)
    }

    static func tool(_ id: String, _ call: ToolCall) -> TimelineItem {
        F.tool(id, 10, call)
    }

    static let subagent: [TimelineItem] = [
        F.user("u-1", 0, "Find every caller of the old API and fix them."),
        tool("t-task", call("toolu-task", name: "Task", summary: "Find the callers", status: .running)),
        tool("t-c1", call("toolu-c1", name: "Grep", summary: "legacyFetch(", parent: "toolu-task")),
        tool("t-c2", call("toolu-c2", name: "Read", summary: "Sources/Net/Client.swift", parent: "toolu-task")),
    ]

    // MARK: Notices

    @Test func aNoticeBecomesACentredRowOfItsOwn() {
        let store = TimelineStore(sessionId: "a")
        store.merge(F.short + [Self.notice("n-1", 9, "Interrupted \u{1B}[31mby you")])
        guard case .notice("n-1", F.at(9), let text)? = store.visibleRows.last else { Issue.record("no notice"); return }
        #expect(text.hasPrefix("Interrupted") && !text.contains("\u{1B}"))
        #expect(store.lastId == "n-1")
        #expect(store.lastBatchCount == 3)
        // A notice ends a tool strip: the next call starts a new one.
        store.merge([Self.tool("t-1", Self.call("toolu-1")), Self.notice("n-2", 11, "Compacted"), Self.tool("t-2", Self.call("toolu-2"))])
        #expect(store.visibleRows.suffix(3).map(\.id) == ["t-1", "n-2", "t-2"])
    }

    @Test func aNoticeIsBoundedAndReplacedInPlace() {
        let store = TimelineStore(sessionId: "a")
        store.merge([Self.notice("n-1", 1, String(repeating: "x", count: 5_000))])
        guard case .notice(_, _, let text) = store.visibleRows.first else { Issue.record("no notice"); return }
        #expect(text.count <= TimelineStore.Limits.noticeText)
        store.merge([Self.notice("n-1", 1, "Resumed")])
        #expect(store.visibleRows == [.notice(id: "n-1", at: F.at(1), text: "Resumed")])
    }

    @Test func aNoticeArrivingRebuildsOnlyItsOwnRow() {
        let store = TimelineStore(sessionId: "a")
        store.merge(F.toolHeavy)
        let probe = RowProbe(store)
        store.merge([Self.notice("n-1", 40, "Interrupted")])
        #expect(probe.recomputedRows == ["n-1"])
        #expect(probe.recomputedRows.count == 1)
    }

    // MARK: Nesting

    @Test func toolCallsWithTheSameParentNestUnderItsCapsule() {
        let store = TimelineStore(sessionId: "a")
        store.merge(Self.subagent)
        #expect(store.visibleRows.map(\.id) == ["u-1", "t-task"])
        guard case .tools(_, let calls) = store.visibleRows.last else { Issue.record("no strip"); return }
        #expect(calls.map(\.id) == ["toolu-task"])
        #expect(calls[0].children.map(\.id) == ["toolu-c1", "toolu-c2"])
        #expect(store.lastId == "t-c2")
    }

    @Test func aNestedCallArrivingRebuildsOnlyItsParentsRow() {
        let store = TimelineStore(sessionId: "a")
        store.merge(F.toolHeavy + Self.subagent.suffix(3))
        let probe = RowProbe(store)
        store.merge([Self.tool("t-c3", Self.call("toolu-c3", name: "Edit", summary: "Client.swift", parent: "toolu-task"))])
        #expect(probe.recomputedRows == ["t-task"])
    }

    @Test func aNestedCallIsUpdatedInPlaceAndItsParentKeepsItsChildren() {
        let store = TimelineStore(sessionId: "a")
        store.merge(Self.subagent)
        store.merge([
            Self.tool("t-c1", Self.call("toolu-c1", name: "Grep", summary: "legacyFetch(", status: .failed, parent: "toolu-task")),
            Self.tool("t-task", Self.call("toolu-task", name: "Task", summary: "Find the callers")),
        ])
        guard case .tools(_, let calls) = store.visibleRows.last else { Issue.record("no strip"); return }
        #expect(calls[0].status == .succeeded)
        #expect(calls[0].children.map(\.status) == [.failed, .succeeded])
    }

    @Test func aGrandchildNestsUnderTheTopLevelCall() {
        let store = TimelineStore(sessionId: "a")
        store.merge(Self.subagent + [Self.tool("t-g", Self.call("toolu-g", parent: "toolu-c1"))])
        guard case .tools(_, let calls) = store.visibleRows.last else { Issue.record("no strip"); return }
        #expect(calls[0].children.map(\.id) == ["toolu-c1", "toolu-c2", "toolu-g"])
    }

    @Test func nothingNestsUnderAQuestion() {
        let store = TimelineStore(sessionId: "a")
        let question = QuestionPrompt(items: [])
        store.merge([
            Self.tool("t-q", Self.call("toolu-q", name: "AskUserQuestion", question: question)),
            Self.tool("t-1", Self.call("toolu-1", parent: "toolu-q")),
        ])
        #expect(store.visibleRows.map(\.id) == ["t-q", "t-1"])
        guard case .tools(_, let calls) = store.visibleRows.first else { Issue.record("no strip"); return }
        #expect(calls[0].children.isEmpty)
    }

    @Test func aCallWhoseParentIsUnknownOrAQuestionStandsAlone() {
        let store = TimelineStore(sessionId: "a")
        let question = QuestionPrompt(items: [])
        store.merge([
            Self.tool("t-1", Self.call("toolu-1", parent: "toolu-missing")),
            Self.tool("t-q", Self.call("toolu-q", name: "AskUserQuestion", parent: "toolu-1", question: question)),
        ])
        guard case .tools(_, let calls) = store.visibleRows.first else { Issue.record("no strip"); return }
        #expect(calls.map(\.id) == ["toolu-1"])
        #expect(calls[0].children.isEmpty)
        #expect(store.visibleRows.map(\.id) == ["t-1", "t-q"])
    }

    @Test func anEndedSessionStopsItsRunningNestedCalls() {
        let store = TimelineStore(sessionId: "a")
        store.merge(Self.subagent + [Self.tool("t-c3", Self.call("toolu-c3", status: .running, parent: "toolu-task"))])
        store.markEnded()
        guard case .tools(_, let calls) = store.visibleRows.last else { Issue.record("no strip"); return }
        #expect(calls[0].status == .failed)
        #expect(calls[0].children.map(\.status) == [.succeeded, .succeeded, .failed])
    }

    @Test func nestingSurvivesARebuild() {
        let store = TimelineStore(sessionId: "a")
        store.merge(Self.subagent)
        // A known id that changes its shape (a call becoming a message) rebuilds the layout.
        store.merge([F.user("t-task", 1, "now a message")])
        // Its children have no parent any more: they are a strip of their own.
        #expect(store.visibleRows.map(\.id) == ["u-1", "t-task", "t-c1"])
        store.merge([F.assistant("u-1", 1, "the user's row is now the agent's")])
        #expect(store.visibleRows.first?.id == "u-1")
        let rebuilt = TimelineStore(sessionId: "b")
        rebuilt.merge(Self.subagent)
        rebuilt.merge([F.assistant("u-1", 1, "reply")])
        guard case .tools(_, let calls) = rebuilt.visibleRows.last else { Issue.record("no strip"); return }
        #expect(calls[0].children.count == 2)
    }

    @Test func aNoticeIsNoStopForTheTurnCursor() {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.show(.sessions)
        model.select(session: "s-9b10")
        model.apply(.timeline(sessionId: "s-9b10", items: F.short + [Self.notice("n-1", 20, "Compacted")], reset: true))
        #expect(model.turnIds == ["u-1", "a-1"])
    }

    /// Control-Return is a line break: there is no "send now" any more.
    @Test func controlReturnIsALineBreak() {
        #expect(EditorCommand(#selector(NSResponder.insertLineBreak(_:)), shift: false, option: false) == .newline)
    }

    @Test func anEditedCallSaysSo() {
        let edited = ToolCallRow(Self.call("toolu-e", name: "Edit", userModified: true))
        #expect(edited.isEdited)
        #expect(!ToolCallRow(Self.call("toolu-f", userModified: false)).isEdited)
        #expect(!ToolCallRow(Self.call("toolu-g")).isEdited)
        #expect(ToolCapsule.editedLabel == "edited")
    }

    @Test func noticesAreNoTurnStopsAndNoActivity() {
        let rows: [TimelineRow] = [.notice(id: "n", at: F.at(0), text: "Interrupted")]
        #expect(HomeModel.latestActivity(rows) == nil)
        #expect(TailFollowLogic.callCount(rows[0]) == 0)
        #expect(SupervisorContextBuilder.turn(rows[0]) == "notice: Interrupted")
    }

    @Test func nestedCallsCountForTheTail() {
        let child = ToolCallRow(Self.call("c"))
        let parent = ToolCallRow(Self.call("p"), children: [child, child])
        #expect(TailFollowLogic.callCount(.tools(id: "p", calls: [parent])) == 3)
    }
}

/// The conversation's new rows and the pending chip, in light and dark.
@MainActor
struct StreamingSnapshotTests {
    typealias T = StructuredTimelineTests
    static let size = CGSize(width: 960, height: 520)

    static func rows(_ items: [TimelineItem]) -> [TimelineRow] {
        let store = TimelineStore(sessionId: "snap")
        store.merge(items)
        return store.visibleRows
    }

    static func list(_ items: [TimelineItem], pending: [PendingChip] = []) -> some View {
        ConversationList(
            rows: rows(items), hasEarlier: false, follow: .following, pending: pending,
            pendingActions: PendingInputActions(takeBack: { _ in }, sendAgain: { _ in }),
            expansion: .expanded, onShowEarlier: {}
        )
        .background(ConversationSnapshotTests.backdrop)
    }

    static let streamingItems: [TimelineItem] = TimelineFixtures.short + [
        T.tool("t-1", T.call("toolu-1", name: "Edit", summary: "Sources/App.swift", userModified: true)),
        T.tool("t-2", T.call("toolu-2", name: "Bash", summary: "swift test", status: .running)),
        TimelineFixtures.assistant("a-2", 30, "The tests are running. So far **12 of 40** pass and the next"),
    ]

    @Test func streaming() {
        assertAppearances(of: Self.list(Self.streamingItems), size: Self.size, named: "streaming")
    }

    static func chip(_ n: Int, _ text: String, _ phase: PendingPhase, offers: Bool = true) -> PendingChip {
        PendingChip(input: SentInput(id: Fixtures.id(n), text: text, sentAt: Fixtures.now), phase: phase, offersSendAgain: offers)
    }

    @Test func pendingInput() {
        let pending = [
            Self.chip(1, "Also check the pricing page", .queued),
            Self.chip(2, "Use the staging database", .delivered),
            Self.chip(3, "Then open a PR", .dropped),
            Self.chip(4, "And the changelog", .unconfirmed),
            Self.chip(5, "Thanks", .sending),
            Self.chip(6, "Just sent", .fresh),
        ]
        assertAppearances(of: Self.list(TimelineFixtures.short, pending: pending), size: CGSize(width: 960, height: 640), named: "pending-input")
    }

    @Test func nestedSubagent() {
        assertAppearances(of: Self.list(T.subagent), size: CGSize(width: 960, height: 360), named: "nested-subagent")
    }

    @Test func noticeRow() {
        let items = TimelineFixtures.short + [T.notice("n-1", 9, "Interrupted · the turn was stopped")]
        assertAppearances(of: Self.list(items), size: CGSize(width: 960, height: 360), named: "notice-row")
    }

    /// The bubble's buttons call back with its own message.
    @Test func thePendingChipsActionsNameTheirMessage() {
        var taken: [UUID] = []
        var again: [UUID] = []
        let actions = PendingInputActions(takeBack: { taken.append($0) }, sendAgain: { again.append($0) })
        for chip in [Self.chip(1, "x", .queued), Self.chip(2, "y", .dropped), Self.chip(3, "z", .unconfirmed),
                     Self.chip(4, "w", .delivered), Self.chip(5, "v", .takingBack),
                     Self.chip(8, "s", .unconfirmed, offers: false)] {
            PendingInputBubble(chip: chip, agentName: "Claude", actions: actions).act()
        }
        PendingInputBubble(chip: Self.chip(6, "u", .dropped), agentName: "Claude", actions: nil).act()
        #expect(taken == [Fixtures.id(1)])
        #expect(again == [Fixtures.id(2), Fixtures.id(3)])
        #expect(renders(PendingInputBubble(chip: Self.chip(7, "t", .takingBack), agentName: "Claude", actions: actions)))
    }

    func renders(_ view: some View) -> Bool {
        renderPNG(NSHostingController(rootView: view), size: CGSize(width: 600, height: 200)) != nil
    }
}
