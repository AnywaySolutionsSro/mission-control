import Foundation
import MCProtocol

/// Serving session conversations to the clients that watch them.
extension HostEngine {
    static let timelineUnavailable = "timeline not available"
    /// Every answer to a watch starts with "timeline ": the client matches it to the
    /// watched session instead of showing a toast (R2 M-5).
    static let timelineUnknownSession = "timeline of an unknown session"
    static let timelineStoreFailure = "timeline store failure"

    func watchTimeline(sessionId: String, after: String?, client: TimelineClient?) async -> [ServerMessage] {
        guard let timeline, let client else { return [.error(Self.timelineUnavailable)] }
        do {
            guard let found = try session(sessionId) else { return [.error(Self.timelineUnknownSession)] }
            // A Codex rollout is found only through the path its SessionStart hook reports.
            // Until one is known there is no conversation to serve; the terminal shows it.
            if found.agent == .codex, try store.transcriptPath(sessionId: sessionId) == nil {
                return [.error(Self.timelineUnavailable)]
            }
            await timeline.watch(found, after: after, client: client)
            return []
        } catch {
            return [.error(Self.timelineStoreFailure)]
        }
    }

    /// Unwatching what is not watched (or no longer exists) is not an error.
    func unwatchTimeline(sessionId: String, client: TimelineClient?) async -> [ServerMessage] {
        guard let timeline, let client else { return [.error(Self.timelineUnavailable)] }
        await timeline.unwatch(sessionId: sessionId, clientId: client.id)
        return []
    }

    /// The connection of `clientId` closed: its timeline watches and its supervisor
    /// subscriptions end.
    public func clientGone(_ clientId: UUID) async {
        await timeline?.clientGone(clientId)
        await supervisor?.clientGone(clientId)
    }

    /// Messages per session the supervisor is shown.
    static let excerptsPerSession = 6

    /// Recent conversation excerpts of the project's sessions, most recently active session
    /// first, for the supervisor. Raw transcript text: `ProjectContextGatherer` keeps at
    /// most `ProjectContext.maxExcerpts`, cleans and cuts each, and the prompt fences them
    /// as untrusted data.
    public func timelineExcerpts(projectPath: String) async -> [String] {
        guard let timeline else { return [] }
        var excerpts: [String] = []
        let sessions = storedSessions().filter { $0.projectPath == projectPath }
        for session in sessions.sorted(by: { $0.lastActivity > $1.lastActivity }) {
            excerpts += await timeline.excerpts(of: session, limit: Self.excerptsPerSession)
        }
        return excerpts
    }

    /// The excerpts as the supervisor asks for them (through its own wiring); none without one.
    public func supervisorExcerpts(projectPath: String) async -> [String] {
        await supervisor?.timeline(projectPath) ?? []
    }

    /// The session's agent moved to another transcript (Claude Code's SessionStart hook
    /// reports `transcript_path` after `/clear`, a fork or a resume; a Codex session reports
    /// its rollout). Accepted only for a known session and a path its agent may write:
    /// `~/.claude/projects/<project>/<uuid>.jsonl`, or for Codex an existing
    /// `~/.codex/sessions/…/rollout-*.jsonl` regular file owned by this user.
    /// An accepted path is kept in the store, so the conversation is found again after a
    /// host restart (`restoreTranscripts`).
    @discardableResult
    public func transcriptMoved(sessionId: String, path: String) async -> Bool {
        guard let timeline, let session = try? session(sessionId), await timeline.move(session, to: path) else {
            log("host: ignored a transcript path for session \(sessionId)")
            return false
        }
        do {
            try store.setTranscriptPath(path, sessionId: sessionId)
        } catch {
            log("host: could not keep the transcript path of session \(sessionId): \(error)")
        }
        return true
    }

    /// At start: what earlier runs learned from the sessions' hooks. Which Codex sessions
    /// have reported one, and where each session's agent writes its conversation (validated
    /// again; a file that is gone is ignored and the agent's default applies).
    func restoreAgentState() async throws {
        codexHooksSeen = try store.sessionsWithHooksSeen()
        guard let timeline else { return }
        for session in try store.sessions() {
            guard let path = try store.transcriptPath(sessionId: session.id) else { continue }
            if await !timeline.move(session, to: path) {
                log("host: the kept transcript path of session \(session.id) is no longer usable")
            }
        }
    }
}
