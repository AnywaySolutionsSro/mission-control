import Foundation
import MCProtocol

/// Serving session conversations to the clients that watch them.
extension HostEngine {
    static let timelineUnavailable = "timeline not available"

    func watchTimeline(sessionId: String, after: String?, client: TimelineClient?) async -> [ServerMessage] {
        guard let timeline, let client else { return [.error(Self.timelineUnavailable)] }
        let found: SessionInfo?
        do {
            found = try session(sessionId)
        } catch {
            return [.error("store failure")]
        }
        guard let found else { return [.error("unknown session")] }
        await timeline.watch(found, after: after, client: client)
        return []
    }

    /// Unwatching what is not watched (or no longer exists) is not an error.
    func unwatchTimeline(sessionId: String, client: TimelineClient?) async -> [ServerMessage] {
        guard let timeline, let client else { return [.error(Self.timelineUnavailable)] }
        await timeline.unwatch(sessionId: sessionId, clientId: client.id)
        return []
    }

    /// The connection of `clientId` closed: its watches end.
    public func timelineClientGone(_ clientId: UUID) async {
        await timeline?.clientGone(clientId)
    }

    /// The session's agent moved to another transcript (Claude Code's SessionStart hook
    /// reports `transcript_path` after `/clear`, a fork or a resume). Accepted only for a
    /// known session and a path of the form `<allowed root>/<project>/<uuid>.jsonl`.
    @discardableResult
    public func transcriptMoved(sessionId: String, path: String) async -> Bool {
        guard let timeline,
              let transcript = ClaudeTranscriptPath.validate(path, root: timeline.allowedRoot),
              let session = try? session(sessionId)
        else {
            log("host: ignored a transcript path for session \(sessionId)")
            return false
        }
        await timeline.move(session, to: transcript)
        return true
    }
}
