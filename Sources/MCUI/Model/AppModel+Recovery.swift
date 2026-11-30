import MCProtocol

/// Sessions a restart of the Studio or its host interrupted, and resuming them.
extension AppModel {
    /// Interrupted sessions, as rows, in the host's order.
    public var interruptedSessions: [SessionRowModel] {
        sessions.filter { $0.status == .interrupted }.map(SessionRowModel.init)
    }

    static let resumeReason = "resume a session that does not ask first"

    /// Asks the host to resume one interrupted or crashed session's conversation. Nothing is
    /// re-sent to the agent; approvals are asked again.
    public func resume(sessionId: String) {
        guard let session = sessions.first(where: { $0.id == sessionId && Self.resumable.contains($0.status) }) else { return }
        sendResume(session)
    }

    static let resumable: Set<SessionStatus> = [.interrupted, .errored]

    /// Resumes every interrupted session.
    public func resumeAllInterrupted() {
        let interrupted = sessions.filter { $0.status == .interrupted }
        guard !interrupted.isEmpty else { return }
        interrupted.forEach(sendResume)
        showToast(.info, interrupted.count == 1 ? "Resuming 1 session" : "Resuming \(interrupted.count) sessions")
    }

    /// A session whose mode does more without asking than `rules` is resumed with a proof
    /// from a laptop (one Touch ID; declined, nothing is sent); any other as before.
    private func sendResume(_ session: SessionInfo) {
        let id = session.id
        guard PermissionMode.rules.isNarrower(than: session.permissionMode) else {
            onSend(.resumeSession(sessionId: id))
            return
        }
        sendProven(.resume(sessionId: id, mode: session.permissionMode), reason: Self.resumeReason) { proof in
            .resumeSession(sessionId: id, proof: proof)
        }
    }
}
