import Foundation
import MCProtocol

/// What Claude sessions run in the background (`BackgroundTaskWatch`), as
/// `SessionInfo.backgroundTasks`: an idle session with a shell still running is not
/// finished, Claude continues when the shell ends. Kept in memory like `needsTerminal` and
/// added to the sessions clients see (`flagged`); never a notification.
///
/// Read when a tool finishes, when a turn stops and on every maintenance tick; forgotten
/// when the agent (re)starts, ends, or the session goes.
extension HostEngine {
    /// Statuses in which a session's agent process runs, so its background work can.
    static let backgroundStatuses: Set<SessionStatus> = [.working, .idle, .waitingOnMe]

    /// Reads every running Claude session's transcript for background work.
    func refreshBackgroundTasks() async {
        guard background != nil else { return }
        let sessions: [SessionInfo]
        do {
            sessions = try store.sessions()
        } catch {
            log("host: reading sessions for background work failed: \(error)")
            return
        }
        for session in sessions {
            await refreshBackground(of: session.id)
        }
    }

    func refreshBackground(of sessionId: String) async {
        guard let background, let session = try? session(sessionId), session.agent == .claude else { return }
        guard Self.backgroundStatuses.contains(session.status) else {
            await forgetBackground(of: sessionId)
            return
        }
        let reported = (try? store.transcriptPath(sessionId: sessionId)) ?? nil
        setBackgroundTasks(await background.refresh(session, reportedPath: reported), of: sessionId)
    }

    /// The agent started afresh (startup, resume, `/clear`, fork): nothing it ran before
    /// still runs, and what its transcript holds so far is not read again.
    func restartBackground(of sessionId: String) async {
        guard let background, let session = try? session(sessionId), session.agent == .claude else { return }
        let reported = (try? store.transcriptPath(sessionId: sessionId)) ?? nil
        await background.restart(session, reportedPath: reported)
        setBackgroundTasks(nil, of: sessionId)
    }

    func forgetBackground(of sessionId: String) async {
        await background?.forget(sessionId)
        setBackgroundTasks(nil, of: sessionId)
    }

    /// Announces a change; a session that is gone keeps nothing.
    func setBackgroundTasks(_ tasks: [BackgroundTaskInfo]?, of sessionId: String) {
        guard backgroundTasks[sessionId] != tasks else { return }
        guard let session = try? session(sessionId) else {
            backgroundTasks[sessionId] = nil
            return
        }
        backgroundTasks[sessionId] = tasks
        do {
            try emit(.sessionUpdated(session))
        } catch {
            log("host: announcing the background work of session \(sessionId) failed: \(error)")
        }
    }

    /// The session's background work as last read.
    func hasBackgroundWork(_ sessionId: String) -> Bool {
        backgroundTasks[sessionId] != nil
    }

    // MARK: - Test hooks

    var backgroundTaskCount: Int { backgroundTasks.count }

    func flaggedSession(_ id: String) -> SessionInfo? {
        (try? session(id)).map(flagged)
    }
}
