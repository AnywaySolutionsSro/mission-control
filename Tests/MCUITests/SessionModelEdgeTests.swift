import AppKit
import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// The session side's models and views at their edges: a held message cancelled from the
/// session view, a session in a terminal, an empty palette, a timeline that trimmed a
/// subagent's call, and words for rare states.
@MainActor
@Suite(.timeLimit(.minutes(15))) struct SessionModelEdgeTests {
    @Test func aHeldMessageIsDrawnInTheSessionAndCancelledFromIt() throws {
        let model = Models.typical()
        let row = try #require(model.sessionRows.first)
        model.select(session: row.id)
        model.apply(.reconnecting(attempt: 1))
        model.setComposerDraft("wait for me", for: row.id)
        model.sendComposer()
        let held = try #require(model.held(for: row.id).first)
        let view = SessionView(model: model, session: row, host: nil)
        #expect(renderPNG(NSHostingController(rootView: view), size: CGSize(width: 900, height: 700)) != nil)
        view.cancelHeld(held.id)
        #expect(model.held(for: row.id).isEmpty && model.composerDraft(for: row.id) == "wait for me")
    }

    @Test func theAgentsViewOfASessionInATerminalSaysSo() throws {
        let terminal = SessionInfo(
            id: "s-term", name: "atelier", projectPath: "/Users/me/code/atelier", status: .working, lastActivity: Fixtures.ago(5),
            task: nil, agent: .claude, drive: .terminal)
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: [terminal], pending: [])))
        let view = SessionView(model: model, session: SessionRowModel(terminal), host: nil)
        #expect(view.agents(AgentsViewState.Open(sessionId: "s-term")).note == AppModel.inTerminalNote)
    }

    @Test func aPaletteWithNothingToListSaysSo() {
        let model = Models.typical()
        let state = PaletteState(sessionId: nil, index: PaletteIndex(rows: []), returnTo: .none)
        #expect(state.rows.isEmpty)
        let view = CommandPaletteView(state: state, actions: PaletteActions(model: model))
        #expect(renderPNG(NSHostingController(rootView: view), size: CGSize(width: 600, height: 300)) != nil)
    }

    @Test func aSubagentCallTrimmedAwayIsNoLongerListed() {
        let store = TimelineStore(sessionId: "s-1")
        let agent = TimelineItem(id: "t-agent", at: Fixtures.now, kind: .toolCall(ToolCall(
            toolUseId: "tu-agent", name: "Task", summary: "Explore", status: .running)))
        store.replaceAll([agent] + TimelineFixtures.long(count: 4_999))
        #expect(store.agentCalls.map(\.itemId) == ["t-agent"] && store.runningAgentCalls == 1)
        store.merge([TimelineFixtures.user("u-last", 99_999, "one more")])
        #expect(store.agentCalls.isEmpty && store.runningAgentCalls == 0)
    }

    @Test func onlyAKindWithTextTakesNewText() {
        let call = ToolCall(toolUseId: "tu-1", name: "Bash", summary: "ls", status: .running)
        #expect(TimelineItem.Kind.toolCall(call).replacingText(with: "x") == nil)
        #expect(TimelineItem.Kind.notice(text: "a").replacingText(with: "b") == .notice(text: "b"))
    }

    @Test func aHelperFolderIsNamedAsOne() {
        #expect(HousekeepingRowModel.label(.helperFolder) == "Helper folder")
    }

    @Test func oneDroppedActionIsNamed() {
        let record = Fixtures.decision(1, session: "s-7f3a", headline: "h", detail: "d", age: 1)
        let action = QueuedAction(kind: .decide(record, verdict: .allow, message: nil), queuedAt: Fixtures.now, label: "Approve ls")
        #expect(AppModel.droppedMessage([action]) == "Not sent: Approve ls (no longer possible).")
    }

    @Test func aThreadMessageOverItsLimitIsNotSent() {
        let model = Models.projectPage()
        let sent = SentMessages()
        model.onSend = { sent.record($0) }
        #expect(!model.sendThreadMessage(String(repeating: "x", count: AppModel.threadMessageLimit + 1)))
        #expect(sent.all.isEmpty)
    }

    @Test func revokingEveryGrantIsTakenFromAnywhereWhileOneIsLive() {
        let (idle, idleSent) = GrantUITests.model()
        idleSent.clear()
        #expect(!idle.perform(.revokeAllGrants))
        let (model, sent) = GrantUITests.model(live: [GrantUITests.grant()])
        sent.clear()
        #expect(model.perform(.revokeAllGrants) && sent.all == [.revokeGrants(id: nil)])
    }

    @Test func aTaskThatEndedStaysEndedWhileOthersAreListed() throws {
        let start = Fixtures.now
        func session(_ tasks: [BackgroundTaskInfo]) -> SessionInfo {
            SessionInfo(id: "s-1", name: "a", projectPath: "/p", status: .working, lastActivity: start, task: nil, backgroundTasks: tasks)
        }
        let one = BackgroundTaskInfo(id: "t1", kind: .shell, summary: "npm run dev")
        let two = BackgroundTaskInfo(id: "t2", kind: .shell, summary: "npm test")
        var state = AgentsViewState().noting([session([one])], now: start)
        state = state.noting([session([])], now: start.addingTimeInterval(10))
        state = state.noting([session([two])], now: start.addingTimeInterval(20))
        let first = try #require(state.tasks["s-1"]?.first { $0.id == "t1" })
        #expect(first.endedAt == start.addingTimeInterval(10))
    }

    @Test func aCallListedTwiceLaunchesItsTaskOnce() throws {
        let model = AgentsFixtures.model(items: [AgentsFixtures.task("t1", "One")], sent: SentMessages())
        let calls = try #require(model.timelines[AgentsFixtures.claudeId]?.agentCalls)
        let session = try #require(model.sessions.first { $0.id == AgentsFixtures.claudeId })
        let task = AgentTaskRecord(id: "bt-1", kind: .agent, summary: "One", firstSeen: Fixtures.now, endedAt: nil, toolUseId: calls[0].call.id)
        let rows = AgentRows.rows(session: session, from: AgentRows.Sources(calls: calls + calls, tasks: [task], now: Fixtures.now))
        #expect(rows.filter { $0.id.hasPrefix("task:") }.count == 1 && !rows.contains { $0.id.hasPrefix("call:") })
    }
}
