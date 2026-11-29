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
    static let notInterrupted = "session is not interrupted"
    /// Statuses a resume starts an agent from: a turn a restart cut short, and a crash.
    static let resumable: Set<SessionStatus> = [.interrupted, .errored]
    /// Statuses in which a turn was running when the host went away.
    static let midTurn: Set<SessionStatus> = [.working, .waitingOnMe]

    static func restartNotice(_ cause: RestartCause) -> String {
        switch cause {
        case .reboot: "The Studio restarted during this turn. Send a message or resume the session to continue."
        case .hostCrash, .clean: "Octopod restarted during this turn. Send a message or resume the session to continue."
        }
    }

    /// Kills the agents an earlier run left running (`OrphanReaper`: only a process that
    /// still matches everything recorded for it), then forgets every recorded process: none
    /// of them belongs to this run. The sessions in `claimed` are left alone: a broker
    /// speaks for their agent, which outlives the host by design (`reattachSessions`).
    func reapOrphans(except claimed: Set<String> = []) {
        do {
            let recorded = try store.recordedProcesses().filter { !claimed.contains($0.sessionId) }
            OrphanReaper.reap(recorded, probe: orphanProbe, log: log)
            for entry in recorded {
                try store.saveProcess(nil, executable: nil, sessionId: entry.sessionId)
            }
        } catch {
            log("host: looking for orphaned agents failed: \(error)")
        }
    }

    /// At start a stored session has no agent unless a live broker runs it (`keeping`):
    /// quitting without brokers stops agents, a crash leaves at most orphans (just reaped),
    /// and a reboot ends everything. So every pending decision of another session expires
    /// (nothing waits on it; approvals are asked again), and such a session that was
    /// mid-turn is interrupted, with a notice in its conversation. Every other session keeps
    /// its status and gets its agent back when it is next used (`ensureRunning`). The
    /// decisions of a kept session are settled by its restore (`settleRestore`).
    func recoverSessions(after cause: RestartCause, keeping kept: Set<String> = []) async throws {
        for decision in try store.pendingDecisions() where !kept.contains(decision.sessionId) {
            try store.expire(id: decision.id, at: clock(), reason: Self.interruptedReason)
            if let expired = try store.decision(id: decision.id) { try emit(.decisionResolved(expired)) }
        }
        for session in try store.sessions() where Self.midTurn.contains(session.status) && !kept.contains(session.id) {
            try transition(session, to: .interrupted)
            // Its conversation first, then the notice: the notice alone would hide the rest.
            await seedColdHistory(of: session)
            await closeTimeline(of: session.id, reason: Self.restartNotice(cause))
            log("host: session \(session.id) was interrupted (\(cause.rawValue)); it can be resumed")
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

    /// Starts the session's agent again on its conversation, with the launch settings it
    /// was started with. Its handshake makes the session idle. A second resume while the
    /// first is under way waits for the same launch, so the agent is spawned once; a
    /// session that is neither interrupted nor errored is refused.
    public func resumeInterrupted(_ sessionId: String) async -> [ServerMessage] {
        var refused = false
        let replies = await withSession(sessionId) { session in
            guard Self.resumable.contains(session.status) else {
                refused = true
                return
            }
            // The user asks for it: whatever its agent did before, it gets another try.
            self.drive.crashes[session.id] = nil
            _ = try await self.ensureRunning(session)
            self.log("host: resumed session \(session.id)")
        }
        return refused ? [.error(Self.notInterrupted)] : replies
    }
}
