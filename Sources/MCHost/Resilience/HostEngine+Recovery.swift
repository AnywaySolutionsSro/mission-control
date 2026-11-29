import Foundation
import MCProtocol

/// Resumes interrupted sessions. `HostEngine` is one; the auto-resume at host start and the
/// UI's "Resume" go through it, so other resume plumbing can stand in for it.
public protocol SessionResumer: Sendable {
    /// The ids of the sessions a restart interrupted, oldest first.
    func interruptedSessionIds() async -> [String]
    /// Starts the session's agent again on its conversation; errors as `ServerMessage.error`.
    func resumeInterrupted(_ sessionId: String) async -> [ServerMessage]
}

public enum SessionRecovery {
    /// Resumes every interrupted session, one after the other. Returns how many resumed.
    @discardableResult
    public static func resumeAll(using resumer: any SessionResumer, log: @Sendable (String) -> Void) async -> Int {
        var resumed = 0
        for id in await resumer.interruptedSessionIds() {
            let reply = await resumer.resumeInterrupted(id)
            if reply.isEmpty {
                resumed += 1
            } else {
                log("host: auto-resume of session \(id) failed: \(reply)")
            }
        }
        return resumed
    }
}

/// Sessions a restart took away: found at start, offered for resume, resumed on request.
extension HostEngine: SessionResumer {
    static let interruptedReason = "session interrupted by a restart"

    /// At start, every stored session that tmux no longer has either ended (removed, as
    /// `reconcileSessions` does) or was interrupted: after a reboot always, after a host
    /// crash only when the tmux server went too (none of its sessions is left). A session
    /// that is done never comes back. Interrupted sessions keep their row and settings and
    /// lose their pending decisions: approvals are asked again after a resume.
    func recoverSessions(after cause: RestartCause) async throws {
        let live = Set(try await tmux.list())
        let interrupts = cause == .reboot || (cause == .hostCrash && live.isEmpty)
        let now = clock()
        for session in try store.sessions() where !live.contains(session.name) && session.status != .interrupted {
            if interrupts && session.status != .done {
                try expirePending(of: session, reason: Self.interruptedReason)
                try transition(session, to: .interrupted)
                log("host: session \(session.id) was interrupted (\(cause.rawValue)); it can be resumed")
            } else if now.timeIntervalSince(session.lastActivity) >= Self.sessionStartGrace {
                try await end(session)
            }
        }
    }

    public func interruptedSessionIds() -> [String] {
        do {
            return try store.sessions().filter { $0.status == .interrupted }.map(\.id)
        } catch {
            log("host: listing interrupted sessions failed: \(error)")
            return []
        }
    }

    /// Starts the agent again in the session's tmux session, on the same conversation with
    /// the same launch settings. The session is claimed (`working`) before tmux starts, so a
    /// second resume is refused; if tmux fails it is interrupted again.
    public func resumeInterrupted(_ sessionId: String) async -> [ServerMessage] {
        let session: SessionInfo
        let command: [String]
        let cwd: String
        do {
            guard let found = try self.session(sessionId) else { return [.error(HostErrorText.unknownSession)] }
            guard found.status == .interrupted else { return [.error("session is not interrupted")] }
            let launch = try store.launchRecord(sessionId: sessionId) ?? LaunchRecord.assumed(for: found)
            command = try ResumeCommand.arguments(
                for: launch, mode: found.permissionMode,
                tools: .init(claudePath: config.claudePath, codexPath: config.codexPath, hookBinary: hookBinary),
                settings: { try self.resumeSettings(for: sessionId) })
            cwd = launch.workingDirectory
            try transition(found, to: .working)
            session = found
        } catch let error as ResumeError {
            return [.error(error.message)]
        } catch {
            log("host: preparing to resume session \(sessionId) failed: \(error)")
            return [.error("could not resume session")]
        }
        do {
            try await tmux.start(
                name: session.name, cwd: URL(fileURLWithPath: cwd), env: await sessionEnvironment(session),
                command: command)
        } catch {
            log("host: resuming session \(session.id) failed: \(error)")
            try? transition(session.with(status: .working, lastActivity: clock()), to: .interrupted)
            return [.error("could not resume session")]
        }
        noteActivity(of: session.id)
        watchLaunch(of: session)
        log("host: resumed session \(session.id)")
        return []
    }

    /// Stores what a resume repeats (best effort, as the lifecycle's `saveLaunch`: a session
    /// without it runs, and resumes as far as its row allows).
    func saveLaunch(_ record: LaunchRecord) {
        do {
            try store.saveLaunch(record)
        } catch {
            log("host: storing how session \(record.sessionId) was launched failed: \(error)")
        }
    }

    /// The session's settings file, written again if it went missing.
    private func resumeSettings(for sessionId: String) throws -> URL {
        let url = try paths.settingsURL(sessionId: sessionId)
        guard !FileManager.default.fileExists(atPath: url.path) else { return url }
        return try paths.writeSettings(try WorkerSettings.make(hookBinary: hookBinary), sessionId: sessionId)
    }

    /// Remembers the agent's own conversation id from a hook (`session_id`), which changes
    /// when Claude restarts a session that had no messages yet. Best effort.
    func bindConversation(of envelope: HookEnvelope) {
        guard let conversation = envelope.payload["session_id"]?.stringValue,
              LaunchRecord.isSafeId(conversation)
        else { return }
        do {
            guard let session = try session(envelope.sessionId) else { return }
            let current = try store.launchRecord(sessionId: session.id)
            guard current?.conversationId != conversation else { return }
            try store.saveLaunch((current ?? LaunchRecord.assumed(for: session)).with(conversationId: conversation))
        } catch {
            log("host: recording the conversation of session \(envelope.sessionId) failed: \(error)")
        }
    }
}
