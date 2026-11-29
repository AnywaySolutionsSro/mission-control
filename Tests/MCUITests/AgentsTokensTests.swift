import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// U12: the Agents view with what a newer host says. Rows show tokens; tasks use the host's
/// start time; a subagent run in the background is one row (its task, matched to its launching
/// call by tool-use id) that stops alone; an error naming its request settles that stop. An
/// older host's lists read as in U11.
@MainActor
struct AgentsTokensTests {
    typealias F = AgentsFixtures
    let sent = SentMessages()

    /// A background agent launched by the `Agent` call `t3` (done once launched), with one step.
    static let launch = [
        F.task("t3", "Review the layout change", status: .succeeded, age: 120, durationMs: 500, name: "Agent"),
        F.step("t3s1", under: "t3"),
    ]
    static let launched = BackgroundTaskInfo(
        id: "a8319d", kind: .agent, summary: "Review the layout change", startedAt: Fixtures.ago(120), toolUseId: "tu-t3",
        tokens: 6_021)

    @Test func rowsShowTokensWhenReported() {
        let counted = TimelineItem(id: "t4", at: Fixtures.ago(30), kind: .toolCall(ToolCall(
            toolUseId: "tu-t4", name: "Task", summary: "Count", status: .running, tokens: 1_234)))
        let shell = BackgroundTaskInfo(id: "bk1", kind: .shell, summary: "npm test", tokens: 12)
        let model = F.model(sessions: [F.session(tasks: [shell])], items: F.conversation + [counted], sent: sent)
        let rows = model.agentRows(for: F.claudeId)
        #expect(rows.map(\.tokens) == [nil, nil, nil, 1_234, 12])
        #expect(rows[3].tokensText == "1.2k tokens")
        #expect(AgentRowView.detail(rows[3], now: Fixtures.now).contains("· 1.2k tokens ·"))
        #expect(!AgentRowView.detail(rows[1], now: Fixtures.now).contains("token"))
    }

    @Test func tokenCountsReadShortly() {
        #expect(AgentRow.tokens(0) == "0 tokens")
        #expect(AgentRow.tokens(1) == "1 token")
        #expect(AgentRow.tokens(999) == "999 tokens")
        #expect(AgentRow.tokens(1_000) == "1.0k tokens")
        #expect(AgentRow.tokens(12_345) == "12.3k tokens")
        #expect(AgentRow.tokens(1_234_567) == "1.2M tokens")
        #expect(AgentRow.tokens(999_949) == "999.9k tokens")
        #expect(AgentRow.tokens(999_950) == "1.0M tokens")
        #expect(AgentRow.tokens(999_999) == "1.0M tokens")
        #expect(AgentRow.tokens(TokenCount.max).hasSuffix("M tokens"))
        let row = AgentRows.task(
            AgentTaskRecord(id: "t", kind: .shell, summary: "s", firstSeen: Fixtures.now, endedAt: nil, tokens: -4),
            agent: .claude, stops: [], now: Fixtures.now)
        #expect(row.tokens == nil && row.tokensText == nil)
    }

    @Test func aTaskStartsWhenTheHostSaysAndAnOlderHostsWhenFirstSeen() {
        let clock = TestClock()
        clock.advance(40)
        let dated = BackgroundTaskInfo(id: "bk1", kind: .shell, summary: "npm run dev", startedAt: Fixtures.ago(600))
        let model = F.model(sessions: [F.session(tasks: [dated, F.watcher])], sent: sent, clock: clock)
        let rows = model.agentRows(for: F.claudeId)
        #expect(rows[3].startedAt == Fixtures.ago(600))
        #expect(rows[3].elapsed == 640)
        #expect(rows[4].startedAt == clock.date && rows[4].elapsed == 0)
    }

    @Test func aBackgroundAgentIsOneRowWithItsStepsAndItStopsAlone() throws {
        let model = F.model(sessions: [F.session(tasks: [Self.launched])], items: F.conversation + Self.launch, sent: sent)
        #expect(model.toggleAgents())
        let rows = model.agentRows(for: F.claudeId)
        #expect(rows.map(\.id) == ["main", "call:t1", "call:t2", "task:a8319d"])
        let merged = try #require(rows.last)
        #expect(merged.kind == .task(.agent) && merged.steps == 1 && merged.tokens == 6_021)
        #expect(merged.startedAt == Fixtures.ago(120))
        #expect(merged.stop == .task("a8319d") && merged.stopLabel == "Stop")
        // A foreground subagent still stops only with its turn.
        #expect(rows[2].stopLabel == "Interrupt turn")
        model.stopAgent(merged)
        #expect(sent.commands == [.stopTask(id: "a8319d")])
        #expect(sent.interrupts == 0)
    }

    @Test func aTaskAndACallThatDoNotMatchStayTwoRows() {
        let other = BackgroundTaskInfo(id: "a8319d", kind: .agent, summary: "Other", toolUseId: "tu-elsewhere")
        let model = F.model(sessions: [F.session(tasks: [other])], items: F.conversation + Self.launch, sent: sent)
        #expect(model.agentRows(for: F.claudeId).map(\.id) == ["main", "call:t1", "call:t2", "call:t3", "task:a8319d"])
        // A shell its call launched is not a subagent: nothing is merged.
        let shell = BackgroundTaskInfo(id: "bk9", kind: .shell, summary: "sleep 9", toolUseId: "tu-t3")
        let shells = F.model(sessions: [F.session(tasks: [shell])], items: F.conversation + Self.launch, sent: sent)
        #expect(shells.agentRows(for: F.claudeId).map(\.id) == ["main", "call:t1", "call:t2", "call:t3", "task:bk9"])
        // An older host names no call: nothing is merged.
        let older = F.model(sessions: [F.session(tasks: [F.reviewer])], items: F.conversation + Self.launch, sent: sent)
        #expect(older.agentRows(for: F.claudeId).map(\.id) == ["main", "call:t1", "call:t2", "call:t3", "task:a8319d"])
        #expect(older.agentRows(for: F.claudeId).last?.steps == nil)
    }

    @Test func aRecordFollowsWhatTheHostSaysAndKeepsItAfterTheEnd() {
        let model = F.model(sessions: [F.session(tasks: [Self.launched.with(tokens: 100)])], sent: sent)
        model.apply(.event(seq: 2, .sessionUpdated(F.session(tasks: [Self.launched.with(tokens: 900)]))))
        #expect(model.agentsView.tasks[F.claudeId]?.first?.tokens == 900)
        // A list that no longer says keeps what was said.
        let bare = BackgroundTaskInfo(id: Self.launched.id, kind: .agent, summary: "Review the layout change")
        model.apply(.event(seq: 3, .sessionUpdated(F.session(tasks: [bare]))))
        let record = model.agentsView.tasks[F.claudeId]?.first
        #expect(record?.tokens == 900 && record?.toolUseId == "tu-t3" && record?.startedAt == Fixtures.ago(120))
        model.apply(.event(seq: 4, .sessionUpdated(F.session(tasks: []))))
        let ended = model.agentsView.tasks[F.claudeId]?.first
        #expect(ended?.isLive == false && ended?.tokens == 900)
        #expect(model.agentRows(for: F.claudeId).last?.tokens == 900)
    }

    @Test func anErrorThatNamesItsRequestRefusesThatStopOnly() throws {
        let model = F.model(sessions: [F.session(tasks: [F.shell, F.watcher])], sent: sent)
        model.stopBackgroundTask(F.shell.id, sessionId: F.claudeId)
        model.stopBackgroundTask(F.watcher.id, sessionId: F.claudeId)
        let second = try #require(sent.commandRequests.last ?? nil)
        func failure(_ requestId: UUID) -> ServerMessage {
            .failure(HostError(.failed, message: "not running", subject: HostErrorSubject(
                request: RequestName.runCommand, sessionId: F.claudeId, itemId: "stopTask", requestId: requestId)))
        }
        // An id this client never sent settles nothing.
        model.apply(failure(UUID()))
        #expect(model.agentsView.pending[F.claudeId]?.count == 2)
        model.apply(failure(second))
        #expect(model.agentsView.pending[F.claudeId]?.map(\.taskId) == [F.shell.id])
        let rows = model.agentRows(for: F.claudeId)
        #expect(rows[3].stopNote == .stopping)
        #expect(rows[4].stopNote == .refused("not running"))
    }

    @Test func codexCallsThatOnlyActOnSubagentsAreNotSubagents() {
        let items = [
            F.task("c1", "spawnAgent: Review", name: "Agent"), F.task("c2", "wait", name: "Agents"),
        ]
        let model = F.model(sessions: [F.session(F.codexId, agent: .codex)], shown: F.codexId, items: items, sent: sent)
        #expect(model.agentRows(for: F.codexId).map(\.id) == ["main", "call:c1"])
    }
}
