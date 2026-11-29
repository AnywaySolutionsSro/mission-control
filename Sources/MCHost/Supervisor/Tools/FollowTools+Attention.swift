import Foundation
import MCProtocol

/// `attention`: one ranked list of what waits on the user, across projects (a project's own
/// thread: its project only). Built from the run's sessions and decisions, the board and the
/// engine's working spans; every row is a host line.
extension FollowTools {
    /// Lines listed at most (rows, or rows and a count of the rest), and the bytes of the answer.
    static let maxRows = 30, maxAttentionBytes = 6 << 10
    /// A session working this long, with nothing new for `quietFor`, may be stuck.
    static let workingFor: TimeInterval = 30 * 60, quietFor: TimeInterval = 10 * 60
    static let nothing = "Nothing needs you."

    @Sendable static func attentionList(_ input: JSONValue, _ context: ToolContext) async -> Result<String, ToolRefusal> {
        let board = await context.reads.board(context.isProjectThread ? context.projectPath : nil)
        return .success(describe(attention: context, board: board, facts: await context.app.attentionFacts()))
    }

    /// In order: pending decisions (oldest first), sessions waiting on the user, errored or
    /// interrupted sessions, steps ready for review, sessions that may be stuck. A session
    /// with a pending decision is not listed again as waiting. At most `maxRows` rows (a last
    /// line counts the rest) and `maxAttentionBytes`; `nothing` when the list is empty.
    static func describe(attention context: ToolContext, board: [GoalWithSteps], facts: SupervisorAttentionFacts) -> String {
        let sessions = context.readableSessions
        let decisions = pendingDecisions(context, now: facts.pendingDecisions)
        let deciding = Set(decisions.map(\.sessionId))
        let rows = decisions.map { decisionRow($0, context: context, now: facts.now) }
            + sessions.filter { !deciding.contains($0.id) && ($0.status == .waitingOnMe || $0.needsTerminal == true) }.map(waitingRow)
            + sessions.filter { $0.status == .errored || $0.status == .interrupted }.map { $0.status.rawValue + " · " + label($0) }
            + reviewRows(board, sessions: sessions)
            + sessions.compactMap { stuckRow($0, facts: facts) }
        guard !rows.isEmpty else { return nothing }
        // Over `maxRows`: the first rows and a last line counting the rest, `maxRows` lines in all.
        let shown = rows.count > maxRows ? Array(rows.prefix(maxRows - 1)) + ["… \(rows.count - maxRows + 1) more"] : rows
        return SupervisorText.bounded(shown.joined(separator: "\n"), maxBytes: maxAttentionBytes)
    }

    /// The run's pending decisions that are still pending `now` (when the store said),
    /// oldest first: a project's thread sees its sessions' only.
    private static func pendingDecisions(_ context: ToolContext, now pending: Set<UUID>?) -> [DecisionRecord] {
        let readable = Set(context.readableSessions.map(\.id))
        return context.decisions.filter { record in
            record.status == .pending && (pending?.contains(record.id) ?? true)
                && (!context.isProjectThread || readable.contains(record.sessionId))
        }
            .sorted { $0.createdAt < $1.createdAt }
    }

    /// `decision · "Bash: npm test" · "Login fix" in "demo" · waiting 12m`. A decision that
    /// touches secrets shows its tool only.
    private static func decisionRow(_ record: DecisionRecord, context: ToolContext, now: Date) -> String {
        let session = context.sessions.first { $0.id == record.sessionId }
        let headline = SupervisorContext.shownHeadline(record, sessions: context.sessions)
        let shown = SessionReadTools.touchesSecrets(headline) ? record.toolName : headline
        let who = session.map(label) ?? "session " + SessionReadTools.quoted(record.sessionId)
        return "decision · " + SessionReadTools.quoted(shown, maxBytes: SessionReadTools.maxSummaryBytes) + " · " + who
            + " · waiting " + age(record.createdAt, now: now)
    }

    private static func waitingRow(_ session: SessionInfo) -> String {
        (session.needsTerminal == true ? "needs the terminal · " : "waiting on you · ") + label(session)
    }

    /// A step whose session's work waits for the user's review: still to do, derived as
    /// needing the user, and its session ended its turn (done or idle) or is gone. Steps of
    /// goals that are done or dropped are left out.
    private static func reviewRows(_ board: [GoalWithSteps], sessions: [SessionInfo]) -> [String] {
        board.filter { $0.goal.status == .active || $0.goal.status == .paused }.flatMap { plan in
            plan.steps.sorted { $0.order < $1.order }.compactMap { step -> String? in
                guard step.manual == .todo, step.derived == .needsYou, let id = step.sessionId else { return nil }
                let session = sessions.first { $0.id == id }
                guard session.map({ [.done, .idle].contains($0.status) }) ?? true else { return nil }
                return "ready for review · step " + SessionReadTools.quoted(step.title) + " of " + SessionReadTools.quoted(plan.goal.title)
                    + " · " + (session.map(label) ?? "session " + SessionReadTools.quoted(id) + " (gone)")
            }
        }
    }

    /// `possibly stuck · "Login fix" in "demo" · working 42m, nothing new for 12m`.
    private static func stuckRow(_ session: SessionInfo, facts: SupervisorAttentionFacts) -> String? {
        guard session.status == .working, let span = facts.working[session.id],
              facts.now.timeIntervalSince(span.since) >= workingFor, facts.now.timeIntervalSince(span.lastItem) >= quietFor
        else { return nil }
        return "possibly stuck · " + label(session) + " · working " + age(span.since, now: facts.now) + ", nothing new for "
            + age(span.lastItem, now: facts.now)
    }

    /// `"Login fix" in "demo"`: the session's name and its project's folder name.
    static func label(_ session: SessionInfo) -> String {
        SessionReadTools.quoted(session.displayName) + " in "
            + SessionReadTools.quoted(URL(fileURLWithPath: session.projectPath).lastPathComponent)
    }
}
