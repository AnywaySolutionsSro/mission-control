import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// F4: `SessionReducer` maps one `AgentEvent` to what changes about the session: only what
/// differs from the session as stored, so an empty delta means "nothing to save".
struct SessionReducerTests {
    static func session(
        _ status: SessionStatus, mode: PermissionMode = .rules, model: String? = "Opus",
        context: Double? = 10, cost: Double? = 1, background: [BackgroundTaskInfo]? = nil
    ) -> SessionInfo {
        SessionInfo(
            id: "s-1", name: "mc-demo", projectPath: "/tmp/demo", status: status, lastActivity: Date(timeIntervalSince1970: 0),
            task: nil, permissionMode: mode, model: model, contextUsedPercent: context, costUSD: cost, backgroundTasks: background)
    }

    static let working = session(.working)
    static let waiting = session(.waitingOnMe)
    static let idle = session(.idle)
    static let crashed = AgentExit(status: nil, signal: 9, reason: .crashed, stderrTail: "boom")
    static let requested = AgentExit(status: 0, signal: nil, reason: .requested, stderrTail: "")
    static let ended = AgentExit(status: 0, signal: nil, reason: .endOfStream, stderrTail: "")

    private func reduce(_ event: AgentEvent, _ session: SessionInfo = working, pending: Bool = false) -> SessionDelta {
        SessionReducer.reduce(event, session: session, hasPendingDecision: pending, knownConversationId: nil)
    }

    // MARK: Status

    @Test func aPendingDecisionKeepsTheSessionWaiting() {
        let delta = SessionReducer.reduce(.turnStarted(id: nil), session: Self.waiting, hasPendingDecision: true, knownConversationId: nil)
        #expect(delta.status == nil)
        #expect(reduce(.turnStarted(id: nil), Self.working, pending: true).status == .waitingOnMe)
    }

    @Test func aTurnStartMakesTheSessionWork() {
        #expect(reduce(.turnStarted(id: "t1"), Self.idle).status == .working)
        #expect(reduce(.turnStarted(id: "t1"), Self.working) == SessionDelta())
    }

    @Test func outcomesMapToStatuses() {
        #expect(reduce(.turnEnded(.init(outcome: .completed, startedByAgent: false))).status == .idle)
        #expect(reduce(.turnEnded(.init(outcome: .failed(.auth, "x"), startedByAgent: false))).needsLogin == true)
        #expect(reduce(.exited(Self.crashed)).status == .errored)
        #expect(reduce(.exited(Self.requested)).status == nil)
    }

    @Test func everyTurnEndFinishesTheTurnAndIdles() {
        let outcomes: [TurnEnd.Outcome] = [.completed, .interrupted, .failed(.usageLimit, "x"), .failed(.context, "x"), .failed(.other, "x")]
        for outcome in outcomes {
            let delta = reduce(.turnEnded(.init(outcome: outcome, startedByAgent: true)), pending: true)
            #expect(delta == SessionDelta(status: .idle, finishedTurn: true))
        }
        #expect(reduce(.turnEnded(.init(outcome: .completed, startedByAgent: false)), Self.idle) == SessionDelta(finishedTurn: true))
        #expect(reduce(.turnEnded(.init(outcome: .failed(.auth, "x"), startedByAgent: false)))
            == SessionDelta(status: .idle, needsLogin: true, finishedTurn: true))
    }

    @Test func anExitEndsATurnThatWasRunning() {
        #expect(reduce(.exited(Self.crashed)) == SessionDelta(status: .errored, finishedTurn: true))
        #expect(reduce(.exited(Self.crashed), Self.waiting) == SessionDelta(status: .errored, finishedTurn: true))
        #expect(reduce(.exited(Self.crashed), Self.idle) == SessionDelta(status: .errored))
        #expect(reduce(.exited(Self.crashed), Self.session(.errored)) == SessionDelta())
        #expect(reduce(.exited(Self.requested)) == SessionDelta(finishedTurn: true))
        #expect(reduce(.exited(Self.requested), Self.idle) == SessionDelta())
        // It closed its output by itself: mid-turn, the turn was cut short.
        #expect(reduce(.exited(Self.ended)) == SessionDelta(status: .interrupted, finishedTurn: true))
        #expect(reduce(.exited(Self.ended), Self.idle) == SessionDelta())
    }

    @Test func aWithdrawnRequestLetsTheTurnGoOn() {
        #expect(reduce(.approvalCancelled(AgentRequestID(raw: "r1")), Self.waiting) == SessionDelta(status: .working))
        #expect(reduce(.approvalCancelled(AgentRequestID(raw: "r1")), Self.waiting, pending: true) == SessionDelta())
        #expect(reduce(.approvalCancelled(AgentRequestID(raw: "r1")), Self.idle) == SessionDelta())
    }

    // MARK: Handshake

    @Test func readyBindsTheConversationAndTheMode() {
        let ready = AgentReady(conversationId: "c1", model: "Sonnet", mode: .plan, cliVersion: "2.1", subscription: "max")
        #expect(reduce(.ready(ready), Self.idle) == SessionDelta(
            metrics: SessionMetrics(model: "Sonnet", contextUsedPercent: 10, costUSD: 1), conversationId: "c1", mode: .plan))
        let same = AgentReady(conversationId: "c1", model: nil, mode: .rules, cliVersion: nil, subscription: nil)
        #expect(reduce(.ready(same), Self.idle) == SessionDelta(conversationId: "c1"))
    }

    @Test func readyReportsTheConversationOnlyWhenItChanged() {
        let ready = AgentReady(conversationId: "c1", model: nil, mode: .rules, cliVersion: nil, subscription: nil)
        #expect(SessionReducer.reduce(.ready(ready), session: Self.idle, hasPendingDecision: false, knownConversationId: "c1") == SessionDelta())
        #expect(SessionReducer.reduce(.ready(ready), session: Self.idle, hasPendingDecision: false, knownConversationId: "c0")
            == SessionDelta(conversationId: "c1"))
    }

    @Test func readyAfterACrashOrARelaunchIsIdle() {
        let ready = AgentReady(conversationId: "c1", model: nil, mode: .rules, cliVersion: nil, subscription: nil)
        #expect(reduce(.ready(ready), Self.session(.errored)).status == .idle)
        #expect(reduce(.ready(ready), Self.session(.interrupted)).status == .idle)
        #expect(reduce(.ready(ready), Self.working).status == nil)
    }

    // MARK: Metrics

    @Test func metricsMergeIntoWhatIsKnown() {
        #expect(reduce(.metrics(SessionMetrics(model: nil, contextUsedPercent: 42, costUSD: nil))).metrics
            == SessionMetrics(model: "Opus", contextUsedPercent: 42, costUSD: 1))
        #expect(reduce(.metrics(SessionMetrics(model: "Haiku", contextUsedPercent: nil, costUSD: 2.5))).metrics
            == SessionMetrics(model: "Haiku", contextUsedPercent: 10, costUSD: 2.5))
        #expect(reduce(.metrics(SessionMetrics(model: "Opus", contextUsedPercent: 10, costUSD: 1))) == SessionDelta())
    }

    @Test func impossibleMetricsAreIgnored() {
        let blank = Self.session(.working, model: nil, context: nil, cost: nil)
        #expect(reduce(.metrics(SessionMetrics(model: nil, contextUsedPercent: .nan, costUSD: -1)), blank) == SessionDelta())
        #expect(reduce(.metrics(SessionMetrics(model: nil, contextUsedPercent: .infinity, costUSD: .nan)), blank) == SessionDelta())
        #expect(reduce(.metrics(SessionMetrics(model: nil, contextUsedPercent: 140, costUSD: nil)), blank).metrics?.contextUsedPercent == 100)
        #expect(reduce(.metrics(SessionMetrics(model: nil, contextUsedPercent: -3, costUSD: nil)), blank).metrics?.contextUsedPercent == 0)
        let model = reduce(.metrics(SessionMetrics(model: "\u{1B}[31mOpus\n" + String(repeating: "x", count: 300), contextUsedPercent: nil, costUSD: nil)), blank)
        #expect(model.metrics?.model?.hasPrefix("Opus x") == true)
        #expect((model.metrics?.model?.count ?? 0) <= SessionReducer.maxModelLength)
        #expect(reduce(.metrics(SessionMetrics(model: "\u{1B}[31m", contextUsedPercent: nil, costUSD: nil)), blank) == SessionDelta())
    }

    // MARK: Background, sign-in, the rest

    @Test func backgroundWorkIsALevel() {
        let tasks = [BackgroundTaskInfo(id: "b1", kind: .shell, summary: "gh run watch")]
        #expect(reduce(.background(tasks)).background == .some(tasks))
        #expect(reduce(.background(tasks), Self.session(.working, background: tasks)) == SessionDelta())
        #expect(reduce(.background([]), Self.session(.working, background: tasks)).background == .some(nil))
        #expect(reduce(.background([])) == SessionDelta())
        let many = (0..<100).map { BackgroundTaskInfo(id: "b\($0)", kind: .agent, summary: "") }
        #expect(reduce(.background(many)).background??.count == BackgroundTaskInfo.maxTasks)
    }

    @Test func anAuthNoticeNeedsALogin() {
        #expect(reduce(.notice(.authRequired)) == SessionDelta(needsLogin: true))
        #expect(reduce(.notice(.compacting)) == SessionDelta())
    }

    @Test func eventsTheReducerLeavesAloneChangeNothing() {
        let request = ApprovalRequest(
            id: AgentRequestID(raw: "r1"), kind: .tool(name: "Bash", input: .null), toolUseId: nil, cwd: nil,
            offersSessionScope: false, alwaysEscalate: false, readable: true)
        let events: [AgentEvent] = [
            .approval(request),
            .textDelta(itemId: "m", text: "x"),
            .item(TimelineItem(id: "m", at: Date(), kind: .assistantText(text: "x"))),
            .inputState(clientId: UUID(), .delivered),
            .limits(AgentLimits(windows: [], rejected: true, observedAt: Date())),
            .mcp([]),
            .catalog(SessionCatalog(sessionId: "s-1", commands: [], agents: [], models: [], modes: [], mcp: [])),
        ]
        for event in events {
            #expect(reduce(event, Self.waiting) == SessionDelta())
        }
    }
}
