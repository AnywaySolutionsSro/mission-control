import Foundation
import MCProtocol

/// What one `AgentEvent` changes about a session. Every field is `nil` (or false) when it
/// stays as stored, so an empty delta means "nothing to save".
struct SessionDelta: Equatable, Sendable {
    var status: SessionStatus?
    /// The session's metrics after the event: what the event reported, merged into what the
    /// session already knew.
    var metrics: SessionMetrics?
    var conversationId: String?
    var mode: PermissionMode?
    /// `.some(nil)`: the session has no background work any more.
    var background: [BackgroundTaskInfo]??
    /// The agent's sign-in expired (`needsLogin` of its lifecycle state).
    var needsLogin: Bool?
    /// A turn ended: by its result, or because the process went while it ran.
    var finishedTurn = false
}

/// Maps a driver's events onto the session (spec §3, §6). Pure: the engine stores the delta.
///
/// Status follows the turn: `turnStarted` works (or waits, while a decision is pending),
/// `turnEnded` idles, the process going mid-turn interrupts or, when it crashed, errors.
/// Approvals do not set `waitingOnMe` here: only a request that became a pending decision
/// does, which the engine knows. A turn's end expires pending decisions (spec §5), so it
/// idles whether one was pending or not.
enum SessionReducer {
    /// A model name is shown in one chip.
    static let maxModelLength = 80

    /// - Parameter knownConversationId: the conversation the session is bound to, if any
    ///   (`SessionInfo` does not carry it); `ready` reports one only when it differs.
    static func reduce(
        _ event: AgentEvent, session: SessionInfo, hasPendingDecision: Bool, knownConversationId: String? = nil
    ) -> SessionDelta {
        switch event {
        case .ready(let ready):
            return readied(ready, session: session, known: knownConversationId)
        case .turnStarted:
            return SessionDelta(status: change(to: hasPendingDecision ? .waitingOnMe : .working, from: session))
        case .turnEnded(let end):
            let auth = if case .failed(.auth, _) = end.outcome { true } else { false }
            return SessionDelta(status: change(to: .idle, from: session), needsLogin: auth ? true : nil, finishedTurn: true)
        case .approvalCancelled:
            guard session.status == .waitingOnMe, !hasPendingDecision else { return SessionDelta() }
            return SessionDelta(status: .working)
        case .metrics(let metrics):
            return SessionDelta(metrics: merged(metrics, into: session))
        case .background(let tasks):
            return SessionDelta(background: background(tasks, session: session))
        case .notice(.authRequired):
            return SessionDelta(needsLogin: true)
        case .exited(let exit):
            return exited(exit, session: session)
        default:
            return SessionDelta()
        }
    }

    /// The handshake binds the conversation and reports the mode and model the agent really
    /// runs with. A session that had errored or was interrupted has a live agent again.
    private static func readied(_ ready: AgentReady, session: SessionInfo, known: String?) -> SessionDelta {
        let revived = session.status == .errored || session.status == .interrupted
        let reported = SessionMetrics(model: ready.model, contextUsedPercent: nil, costUSD: nil)
        return SessionDelta(
            status: revived ? .idle : nil, metrics: merged(reported, into: session), conversationId: ready.conversationId == known ? nil : ready.conversationId,
            mode: ready.mode == session.permissionMode ? nil : ready.mode)
    }

    private static func exited(_ exit: AgentExit, session: SessionInfo) -> SessionDelta {
        let midTurn = session.status == .working || session.status == .waitingOnMe
        let status: SessionStatus? = switch exit.reason {
        case .crashed: change(to: .errored, from: session)
        // It closed its output by itself while a turn ran: the turn was cut short.
        case .endOfStream: midTurn ? .interrupted : nil
        // The host stopped it and sets the status itself.
        case .requested: nil
        }
        return SessionDelta(status: status, finishedTurn: midTurn)
    }

    private static func change(to status: SessionStatus, from session: SessionInfo) -> SessionStatus? {
        status == session.status ? nil : status
    }

    /// What the agent reported, over what the session knew; `nil` when nothing changes.
    /// The agent's numbers are untrusted: a context share is clamped to 0...100, and a value
    /// that is not finite (or a negative cost) is ignored. The model name is plain, bounded text.
    private static func merged(_ reported: SessionMetrics, into session: SessionInfo) -> SessionMetrics? {
        let model = reported.model.map { TextSanitizer.plain($0, maxLength: maxModelLength) }.flatMap { $0.isEmpty ? nil : $0 }
        let context = reported.contextUsedPercent.flatMap { $0.isFinite ? min(max($0, 0), 100) : nil }
        let cost = reported.costUSD.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        let metrics = SessionMetrics(
            model: model ?? session.model, contextUsedPercent: context ?? session.contextUsedPercent,
            costUSD: cost ?? session.costUSD)
        let known = SessionMetrics(model: session.model, contextUsedPercent: session.contextUsedPercent, costUSD: session.costUSD)
        return metrics == known ? nil : metrics
    }

    /// The full set, bounded; `.some(nil)` when it became empty, `nil` when it is unchanged.
    private static func background(_ tasks: [BackgroundTaskInfo], session: SessionInfo) -> [BackgroundTaskInfo]?? {
        let bounded = tasks.isEmpty ? nil : Array(tasks.prefix(BackgroundTaskInfo.maxTasks))
        return bounded == session.backgroundTasks ? nil : .some(bounded)
    }
}
