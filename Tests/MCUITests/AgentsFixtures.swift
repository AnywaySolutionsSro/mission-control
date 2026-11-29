import Foundation
import MCProtocol
@testable import MCUI

/// Sessions, subagent calls and background tasks for the Agents view's tests (U11).
@MainActor
enum AgentsFixtures {
    static let claudeId = "s-a11c"
    static let codexId = "s-c0de"

    static let shell = BackgroundTaskInfo(id: "bk2wftbu9", kind: .shell, summary: "npm run dev")
    static let watcher = BackgroundTaskInfo(id: "b7", kind: .shell, summary: "gh run watch 46160570800")
    static let reviewer = BackgroundTaskInfo(id: "a8319d", kind: .agent, summary: "Review the layout change")

    static func session(
        _ id: String = claudeId, status: SessionStatus = .working, tasks: [BackgroundTaskInfo]? = nil,
        agent: AgentKind = .claude
    ) -> SessionInfo {
        Fixtures.session(id, project: "atelier", status: status, age: 30, task: "Ship the gallery grid", agent: agent)
            .with(backgroundTasks: tasks)
    }

    /// A subagent's `Task` call, started `age` seconds ago.
    static func task(
        _ id: String, _ summary: String, status: ToolCall.Status = .running, age: TimeInterval = 90,
        durationMs: Int? = nil, name: String = "Task"
    ) -> TimelineItem {
        TimelineItem(id: id, at: Fixtures.ago(age), kind: .toolCall(ToolCall(
            toolUseId: "tu-" + id, name: name, summary: summary, status: status, durationMs: durationMs)))
    }

    /// A call the subagent `parent` made.
    static func step(_ id: String, under parent: String, status: ToolCall.Status = .succeeded) -> TimelineItem {
        TimelineItem(id: id, at: Fixtures.now, kind: .toolCall(ToolCall(
            toolUseId: "tu-" + id, name: "Read", summary: "Sources/App.swift", status: status,
            parentToolUseId: "tu-" + parent)))
    }

    static let conversation: [TimelineItem] = [
        TimelineItem(id: "u1", at: Fixtures.ago(300), kind: .userMessage(text: "Fix the grid and review it")),
        TimelineItem(id: "a1", at: Fixtures.ago(200), kind: .assistantText(text: "Starting two agents.")),
        task("t1", "Find every grid breakpoint", status: .succeeded, age: 180, durationMs: 42_000),
        step("t1s1", under: "t1"), step("t1s2", under: "t1"),
        task("t2", "Check the layout on small screens", age: 90),
        step("t2s1", under: "t2", status: .running),
    ]

    /// A model with `sessions` listed, `shown` open and connected, its conversation answered
    /// with `items`, and every message it sends recorded in `sent`.
    static func model(
        sessions: [SessionInfo] = [session(tasks: [shell])], shown: String = claudeId,
        items: [TimelineItem] = conversation, sent: SentMessages, clock: TestClock = TestClock()
    ) -> AppModel {
        let model = AppModel(now: Fixtures.now, clock: { clock.date })
        model.focusClock.announcer = { _ in }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: sessions, pending: [])))
        model.show(.sessions)
        model.select(session: shown)
        model.apply(.timeline(sessionId: shown, items: items, reset: true))
        model.onSend = { sent.record($0) }
        return model
    }
}

extension SentMessages {
    var commands: [SessionCommand] {
        all.compactMap { if case .runCommand(_, let command, _, _) = $0 { command } else { nil } }
    }

    /// The request id each `runCommand` went with.
    var commandRequests: [UUID?] {
        all.compactMap { if case .runCommand(_, _, _, let requestId) = $0 { requestId } else { nil } }
    }

    var interrupts: Int {
        all.filter { if case .interrupt = $0 { true } else { false } }.count
    }
}
