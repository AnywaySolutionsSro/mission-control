import Foundation
import MCProtocol

/// Session controls the user sent from a supervisor's card (spec §8.4). The client sends the
/// control's own request and `recordProposalControl`; the host records the message as acted on
/// in the proposal ledger, like a start (`supervisor_proposal_starts`, kind `control`), and
/// pushes the message back with its `started`. Every client then draws the card as "Sent",
/// also after a relaunch or a reconnect. The record changes nothing in the session.
extension SupervisorService {
    static let unknownControl = "unknown session control"
    static let alreadyControlled = "that session control was already sent"

    /// Records that the session control of message `messageId`, in the thread of `projectPath`
    /// (`globalKey` for the panel), was sent. Only a supervisor's session control message of that
    /// thread is recorded, once; a second record is refused.
    func recordControl(_ messageId: UUID, projectPath: String) -> [ServerMessage] {
        do {
            guard let message = try controlMessage(messageId, projectPath: projectPath),
                  message.role == .supervisor, case .sessionControl(let sessionId, _, _)? = message.action
            else { return [.error(Self.unknownControl)] }
            guard message.started == nil else { return [.error(Self.alreadyControlled)] }
            let start = ProposalStart(sessionId: sessionId, at: clock())
            try ledger.recordStart(messageId, kind: .control, projectPath: projectPath, sessionId: sessionId, at: start.at)
            broadcast(.threadMessage(message.with(started: start)), to: projectPath)
            return []
        } catch {
            log("supervisor: recording a session control failed: \(error)")
            return [.error(HostErrorText.storeFailure)]
        }
    }

    /// The message with its recorded start, from the panel's thread or a project's.
    private func controlMessage(_ messageId: UUID, projectPath: String) throws -> ThreadMessage? {
        guard projectPath == Self.globalKey else { return try ledger.message(id: messageId, projectPath: projectPath) }
        let starts = try ledger.starts(projectPath: Self.globalKey)
        return try ledger.globalThread().first { $0.id == messageId }.map { SupervisorStore.decorate($0, with: starts) }
    }
}
