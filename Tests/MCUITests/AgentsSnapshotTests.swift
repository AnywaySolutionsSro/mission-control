import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// U11: the Agents view, its "Stop all?" bar and the strip above the composer, dark and
/// light; a hostile title stays one plain, bounded line.
@MainActor
struct AgentsSnapshotTests {
    typealias F = AgentsFixtures
    static let size = CGSize(width: 720, height: 420)
    let sent = SentMessages()

    func view(_ model: AppModel) -> some View {
        let open = model.agentsView.open!
        let rows = model.agentRows(for: open.sessionId)
        let selected = model.agentsView.selectedIndex(in: rows).map { rows[$0].id }
        return Canvas(alignment: .top) {
            AgentsView(
                rows: rows, selectedId: selected, confirmingStopAll: open.confirmingStopAll, now: Fixtures.now,
                actions: AgentsActions(model: model),
                note: model.isInTerminal(open.sessionId) ? AppModel.inTerminalNote : nil)
        }
    }

    /// Only the main agent runs: the question is only about the turn.
    @Test func agentsViewAsksToInterruptTheMainAgentOnly() {
        let model = opened(tasks: [], items: [])
        model.agentsView.open?.confirmingStopAll = true
        assertAppearances(of: view(model), size: CGSize(width: 720, height: 220), named: "agents-stop-main-only")
    }

    /// In a terminal: no row offers a stop, and the view says where to stop it.
    @Test func agentsViewInATerminal() {
        let model = opened()
        model.apply(.event(seq: 5, .sessionUpdated(F.session(tasks: [F.shell, F.reviewer]).with(drive: .terminal))))
        assertAppearances(of: view(model), size: Self.size, named: "agents-in-terminal")
    }

    func opened(tasks: [BackgroundTaskInfo] = [F.shell, F.reviewer], items: [TimelineItem] = F.conversation) -> AppModel {
        let model = F.model(sessions: [F.session(tasks: tasks)], items: items, sent: sent)
        #expect(model.toggleAgents())
        return model
    }

    /// U12: tokens on the rows, and a background subagent as one row that stops alone.
    @Test func agentsViewWithTokens() {
        let counted = TimelineItem(id: "t4", at: Fixtures.ago(30), kind: .toolCall(ToolCall(
            toolUseId: "tu-t4", name: "Task", summary: "Count the call sites", status: .running, tokens: 12_345)))
        let model = opened(
            tasks: [F.shell, AgentsTokensTests.launched], items: F.conversation + AgentsTokensTests.launch + [counted])
        assertAppearances(of: view(model), size: Self.size, named: "agents-tokens")
    }

    @Test func agentsView() {
        let model = opened()
        model.stopBackgroundTask(F.reviewer.id, sessionId: F.claudeId)
        assertAppearances(of: view(model), size: Self.size, named: "agents-view")
    }

    @Test func agentsViewAsksBeforeStoppingAll() {
        let model = opened()
        model.agentsView.open?.confirmingStopAll = true
        assertAppearances(of: view(model), size: Self.size, named: "agents-stop-all")
    }

    /// Escape codes, a right-to-left override, a bell, a zero-width space, a line break and
    /// 400 more characters: drawn as one plain line, cut at the limit.
    @Test func agentsViewWithAHostileTitle() {
        let hostile = "\u{1B}[31mrm -rf /\u{1B}[0m \u{202E}gnp.exe\u{202C}\u{07}\u{200B}\nnext" + String(repeating: "é", count: 400)
        let task = BackgroundTaskInfo(id: "h1", kind: .agent, summary: hostile)
        let model = opened(tasks: [task], items: [F.task("t1", hostile)])
        let subject = HostErrorSubject(request: RequestName.runCommand, sessionId: F.claudeId, itemId: "stopTask")
        model.stopBackgroundTask("h1", sessionId: F.claudeId)
        model.apply(.failure(HostError(.failed, message: "refused\u{1B}[2J by the agent", subject: subject)))
        assertAppearances(of: view(model), size: CGSize(width: 720, height: 300), named: "agents-hostile")
    }

    @Test func agentsViewWithNothingRunning() {
        let model = opened(tasks: [], items: [])
        #expect(AgentsView.summary(model.agentRows(for: F.claudeId)) == "No subagents or background tasks")
        assertAppearances(of: view(model), size: CGSize(width: 720, height: 220), named: "agents-empty")
    }

    @Test func agentsStrip() {
        let strip = Canvas(alignment: .topLeading) { AgentsStrip(count: 2, onOpen: {}).frame(width: 600) }
        assertAppearances(of: strip, size: CGSize(width: 640, height: 80), named: "agents-strip")
    }

    @Test func theViewSaysWhatEachRowIs() {
        let model = opened()
        let rows = model.agentRows(for: F.claudeId)
        #expect(AgentsView.summary(rows) == "3 running · 1 finished")
        #expect(AgentsView.keysLine == "↑↓ move · ↩ open · X stop · ⌃X ⌃K stop all · esc close")
        #expect(AgentRowView.detail(rows[1], now: Fixtures.now) == "Subagent · started 3 min 0 s ago · ran 42 s · 2 steps")
        #expect(AgentRowView.detail(rows[2], now: Fixtures.now)
            == "Subagent · started 1 min 30 s ago · 1 step · X: Interrupt turn")
        #expect(AgentRowView.detail(rows[3], now: Fixtures.now) == "Background shell · started 0 s ago · X: Stop")
        #expect(AgentRowView.symbol(.main) == "sparkle")
        #expect(AgentRowView.symbol(.subagent) == "person.2")
        #expect(AgentRowView.symbol(.task(.shell)) == "terminal")
        #expect(AgentRowView.tone(.running) == .accent)
        #expect(AgentRowView.tone(.waiting(shells: 1)) == .neutral)
        #expect(AgentRowView.tone(.needsYou) == .signal)
        #expect(AgentRowView.tone(.done) == .success)
        #expect(AgentRowView.tone(.failed) == .danger)
        #expect(AgentRowView.tone(.stopped) == .violet)
        #expect(AgentRowView.accessibilityText(rows[0], now: Fixtures.now).hasPrefix("Ship the gallery grid, Running"))
    }

    @Test func aClickOpensTheRowAndTheBarsButtonsAnswer() {
        var opened: [String] = []
        var answers: [String] = []
        let actions = AgentsActions(open: { opened.append($0.id) }, confirmStopAll: { answers.append("stop") }, close: { answers.append("keep") })
        let model = F.model(sent: sent)
        let row = model.agentRows(for: F.claudeId)[1]
        AgentRowView(row: row, isSelected: false, now: Fixtures.now, onOpen: actions.open).open()
        actions.confirmStopAll()
        actions.close()
        #expect(opened == ["call:t1"])
        #expect(answers == ["stop", "keep"])
    }

    /// The session with the strip above the composer, then with the view open over it.
    @Test func sessionWithTheStripAndTheView() {
        let model = F.model(sessions: [F.session(tasks: [F.shell])], sent: sent)
        let window = RootView(model: model, terminalHost: SessionViewSnapshotTests.studio)
        assertAppearances(of: window, size: SnapshotSize.window, named: "session-agents-strip")
        let session = SessionView(model: model, session: SessionRowModel(F.session(tasks: [F.shell])), host: nil)
        session.openAgents()
        #expect(model.agentsView.open?.sessionId == F.claudeId)
        assertAppearances(of: window, size: SnapshotSize.window, named: "session-agents-open")
    }
}
