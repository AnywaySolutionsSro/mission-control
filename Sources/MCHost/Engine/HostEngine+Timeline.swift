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
            // A session without an agent shows what its agent left on disk.
            await seedColdHistory(of: found)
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
    /// first, for the supervisor. The agents' raw text: `ProjectContextGatherer` keeps at
    /// most `ProjectContext.maxExcerpts`, cleans and cuts each, and the prompt fences them
    /// as untrusted data.
    public func timelineExcerpts(projectPath: String) async -> [String] {
        var excerpts: [String] = []
        let sessions = storedSessions().filter { $0.projectPath == projectPath }
        for session in sessions.sorted(by: { $0.lastActivity > $1.lastActivity }) {
            // The gatherer keeps the first `maxExcerpts`: no older session's disk is read past them.
            guard excerpts.count < ProjectContext.maxExcerpts else { break }
            excerpts += await supervisorExcerpts(of: session, limit: Self.excerptsPerSession)
        }
        return excerpts
    }

    /// The session's latest `limit` messages for the supervisor. A cold session whose
    /// conversation no one loaded in this run gets it from what its agent left on disk first
    /// (`seedColdHistory`: `ColdHistory`, bounded, read off the engine's actor, once per run),
    /// as a watch would. The text is the agent's own: the caller cleans, cuts and fences it.
    func supervisorExcerpts(of session: SessionInfo, limit: Int) async -> [String] {
        guard let timeline else { return [] }
        await seedColdHistory(of: session)
        return await timeline.excerpts(of: session, limit: limit)
    }

    /// The excerpts as the supervisor asks for them (through its own wiring); none without one.
    public func supervisorExcerpts(projectPath: String) async -> [String] {
        await supervisor?.timeline(projectPath) ?? []
    }
}
