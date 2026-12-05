import Foundation
import MCProtocol
@testable import MCUI

/// An `AppModel` on a scripted host (spec §8a.1, §8a.6): three sessions of one project, a
/// catalog, a conversation and a virtual clock. Nothing waits on a real host: what the model
/// sends is recorded, and what the host would answer is applied by the test.
///
/// - `a`: the session on screen (Claude), with a conversation and a catalog.
/// - `b`: the next session in the sidebar's order (Claude, idle).
/// - `c`: a session that may wait on the user (`waiting: true`).
@MainActor
final class LoopHarness {
    static let project = "/work/loops"
    static let shown = "a"
    static let next = "b"
    static let waiting = "c"
    static let start = Fixtures.now

    /// The approval the tests decide (`pending`).
    static let approvalId = UUID(uuidString: "00000000-0000-4000-8000-00000000a001")!
    /// The question `asking` puts on the shown session.
    static let questionId = UUID(uuidString: "00000000-0000-4000-8000-00000000a002")!

    static let conversation: [TimelineItem] = [
        TimelineItem(id: "u-1", at: start, kind: .userMessage(text: "Run the crawl")),
        TimelineItem(id: "x-1", at: start.addingTimeInterval(4), kind: .assistantText(text: "Done.")),
        TimelineItem(id: "u-2", at: start.addingTimeInterval(8), kind: .userMessage(text: "Fix the worst page")),
        TimelineItem(id: "x-2", at: start.addingTimeInterval(12), kind: .assistantText(text: "Fixed.")),
    ]

    static let catalog = SessionCatalog(
        sessionId: shown,
        commands: [
            AgentCommandInfo(
                name: "compact", summary: "Summarise the conversation to free context", argumentHint: nil, aliases: [],
                source: .builtin, route: .passthrough, changesUserConfig: false),
            AgentCommandInfo(
                name: "context", summary: "Show what fills the context window", argumentHint: nil, aliases: [],
                source: .builtin, route: .native(.context), changesUserConfig: false),
        ],
        agents: ["Host-guard", "planner"], models: [], modes: [.rules, .acceptEdits, .plan], mcp: [])

    let model: AppModel
    /// Everything the model sent, watches included, in order.
    private(set) var outbox: [ClientMessage] = []
    let clock = TestClock()
    /// Mention searches wait on this; it never wakes unless a test moves it.
    let searchSleep = VirtualSleep()

    /// - Parameters:
    ///   - status: the shown session's status.
    ///   - waiting: whether `c` waits on an approval (`approvalId`).
    ///   - pending: whether the shown session has the approval instead.
    ///   - showing: the session on screen.
    ///   - tasks: the shown session's background tasks.
    init(
        status: SessionStatus = .idle, waiting: Bool = false, pending: Bool = false, showing: String = shown,
        tasks: [BackgroundTaskInfo]? = nil
    ) {
        let clock = clock
        model = AppModel(now: Self.start, clock: { clock.date })
        model.onSend = { [weak self] message in self?.outbox.append(message) }
        model.mentionSleep = { [searchSleep] duration in await searchSleep.sleep(duration) }
        model.apply(.connected)
        model.apply(hostFeatures: [.ping, .structuredSessions, .confirmsInput])
        let decisions = (waiting ? [Self.approval(in: Self.waiting)] : []) + (pending ? [Self.approval(in: Self.shown)] : [])
        let sessions = [
            Self.session(Self.shown, status: status, tasks: tasks),
            Self.session(Self.next, status: .idle),
            Self.session(Self.waiting, status: waiting ? .waitingOnMe : .idle),
        ]
        model.apply(.event(seq: 1, .snapshot(sessions: sessions, pending: decisions)))
        model.apply(.sessionCatalog(Self.catalog))
        model.apply(.projects([ProjectInfo(name: "loops", path: Self.project, hasGit: false)]))
        model.show(.sessions)
        model.select(session: showing)
        model.apply(.timeline(sessionId: Self.shown, items: Self.conversation, reset: true))
    }

    static func session(_ id: String, status: SessionStatus, tasks: [BackgroundTaskInfo]? = nil) -> SessionInfo {
        SessionInfo(
            id: id, name: "loops-\(id)", projectPath: project, status: status, lastActivity: start, task: "Task \(id)",
            agent: .claude, permissionMode: .rules, backgroundTasks: tasks, drive: .structured)
    }

    static func approval(in sessionId: String) -> DecisionRecord {
        DecisionRecord(
            id: approvalId, sessionId: sessionId, requestId: "r-1", toolName: "Bash", headline: "Run the tests",
            detail: "npm test", status: .pending, decidedBy: nil, reason: nil, createdAt: start.addingTimeInterval(-60),
            decidedAt: nil, offersSessionScope: true)
    }

    /// What was sent, without the timeline watches the model keeps up by itself.
    var sent: [ClientMessage] {
        outbox.filter { !$0.isWatch }
    }

    func clearOutbox() {
        outbox.removeAll()
    }
}

extension ClientMessage {
    /// A timeline watch or unwatch: bookkeeping the model does on its own.
    var isWatch: Bool {
        switch self {
        case .watchTimeline, .unwatchTimeline: true
        default: false
        }
    }

    var isSendText: Bool {
        if case .sendText = self { return true }
        return false
    }

    var isStartSession: Bool {
        if case .startSession = self { return true }
        return false
    }

    /// The text of a `sendText`.
    var sentText: String? {
        if case .sendText(_, let text, _, _, _, _) = self { return text }
        return nil
    }
}
