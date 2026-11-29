import MCProtocol

/// Sessions a restart of the Studio or its host interrupted, and resuming them.
extension AppModel {
    /// Interrupted sessions, as rows, in the host's order.
    public var interruptedSessions: [SessionRowModel] {
        sessions.filter { $0.status == .interrupted }.map(SessionRowModel.init)
    }

    /// Asks the host to resume one interrupted or crashed session's conversation. Nothing is
    /// re-sent to the agent; approvals are asked again.
    public func resume(sessionId: String) {
        guard sessions.contains(where: { $0.id == sessionId && Self.resumable.contains($0.status) }) else { return }
        onSend(.resumeSession(sessionId: sessionId))
    }

    static let resumable: Set<SessionStatus> = [.interrupted, .errored]

    /// Resumes every interrupted session.
    public func resumeAllInterrupted() {
        let rows = interruptedSessions
        guard !rows.isEmpty else { return }
        for row in rows {
            onSend(.resumeSession(sessionId: row.id))
        }
        showToast(.info, rows.count == 1 ? "Resuming 1 session" : "Resuming \(rows.count) sessions")
    }
}
