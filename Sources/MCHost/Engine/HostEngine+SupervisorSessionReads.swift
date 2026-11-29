import Foundation
import MCProtocol

/// What the supervisor's live session reads ask the engine (`session_state`,
/// `session_activity`). Reads only, of what the engine already holds: the store, the catalog
/// and MCP servers its agents last reported (`ComposeState`), the timeline it was fed and the
/// lifecycle flags. Nothing here calls an `AgentSession` method or starts an agent, so a
/// read never resumes, messages or changes a session.
extension HostEngine {
    /// The session's live state; nil for a session the store does not hold (or cannot read).
    public func supervisorSessionState(sessionId: String) -> SupervisorSessionState? {
        guard let session = (try? session(sessionId)) ?? nil else { return nil }
        let catalog = compose.catalogs[sessionId]
        let pending = ((try? store.pendingDecisions()) ?? []).count { $0.sessionId == sessionId }
        return SupervisorSessionState(
            session: flagged(session), mcp: compose.mcp[sessionId] ?? catalog?.mcp ?? [], pendingApprovals: pending,
            needsLogin: lifecycleRuntime.needsLogin.contains(sessionId), models: catalog?.models.map(\.id) ?? [],
            effort: storedLaunch(sessionId).effort)
    }

    /// The session's latest tool calls and notices, oldest first, at most `limit` (and at most
    /// `SessionReadTools.maxActivity`). Only a timeline `TimelineService` already holds is read
    /// (`heldItems`): a session whose conversation was never fed or opened in this run has
    /// none, and no transcript is located for it here. A held timeline that tails a transcript
    /// (a session a client opened) reads that transcript's new lines first.
    public func supervisorSessionActivity(sessionId: String, limit: Int) async -> [TimelineItem] {
        let count = min(limit, SessionReadTools.maxActivity)
        guard count > 0, let timeline, ((try? session(sessionId)) ?? nil) != nil,
              let items = await timeline.heldItems(sessionId) else { return [] }
        return Array(items.filter(SessionReadTools.isActivity).suffix(count))
    }
}
