import Foundation
import MCProtocol

/// Session controls the user sent from a supervisor's card (spec §8.4). The client sends only
/// `recordProposalControl`; the engine claims the message here and, on the first claim, runs
/// the control itself (`HostEngine.runProposedControl`). The claim is a record in the proposal
/// ledger, like a start (`supervisor_proposal_starts`, kind `control`), checked and written
/// without a suspension in this actor: of two clients pressing at once, one claims and the other
/// is refused, so the control runs once. A control the engine refuses gives its claim back
/// (`releaseControl`). Every client draws a claimed card as "Sent", also after a relaunch.
extension SupervisorService {
    static let unknownControl = "unknown session control"
    static let alreadyControlled = "that session control was already sent"

    /// Claims the session control of message `messageId`, in the thread of `projectPath`
    /// (`globalKey` for the panel): records it and pushes the message with its `started`.
    /// Returns the session and the control the message proposes, or why it can't be claimed:
    /// not a supervisor's session control of that thread, or claimed already.
    func claimControl(_ messageId: UUID, projectPath: String) -> Result<ClaimedControl, ToolRefusal> {
        do {
            guard let message = try controlMessage(messageId, projectPath: projectPath),
                  message.role == .supervisor, case .sessionControl(let sessionId, let control, _)? = message.action
            else { return .failure(ToolRefusal(Self.unknownControl)) }
            guard message.started == nil else { return .failure(ToolRefusal(Self.alreadyControlled)) }
            let start = ProposalStart(sessionId: sessionId, at: clock())
            try ledger.recordStart(messageId, kind: .control, projectPath: projectPath, sessionId: sessionId, at: start.at)
            broadcast(.threadMessage(message.with(started: start)), to: projectPath)
            return .success(ClaimedControl(sessionId: sessionId, control: control))
        } catch {
            log("supervisor: recording a session control failed: \(error)")
            return .failure(ToolRefusal(HostErrorText.storeFailure))
        }
    }

    /// Gives a claim back after the engine refused its control: the record goes, and the
    /// message is pushed without it, so the card can be pressed again.
    func releaseControl(_ messageId: UUID, projectPath: String) {
        do {
            try ledger.removeStart(messageId, kind: .control, projectPath: projectPath)
            if let message = try controlMessage(messageId, projectPath: projectPath) {
                broadcast(.threadMessage(message), to: projectPath)
            }
        } catch {
            log("supervisor: releasing a session control failed: \(error)")
        }
    }

    /// The message with its recorded start, from the panel's thread or a project's.
    private func controlMessage(_ messageId: UUID, projectPath: String) throws -> ThreadMessage? {
        guard projectPath == Self.globalKey else { return try ledger.message(id: messageId, projectPath: projectPath) }
        let starts = try ledger.starts(projectPath: Self.globalKey)
        return try ledger.globalThread().first { $0.id == messageId }.map { SupervisorStore.decorate($0, with: starts) }
    }
}

/// A session control one client claimed: what the engine runs for it.
struct ClaimedControl: Sendable, Equatable {
    let sessionId: String
    let control: SessionControl

    /// What the client's `recordProposalControl` carries for the control's own request.
    struct Carried: Sendable, Equatable {
        var proof: PresenceProof?
        var requestId: UUID?
    }

    /// The client request the control is, with the client's proof and request id, so the engine
    /// runs it through the same checks as a client's own: `interrupt`, `runCommand(.compact)`,
    /// `setSessionModel`, `runCommand(.stopTask)` or `resumeSession`, which carries the
    /// client's `resume` proof. A request without a proof field (`interrupt`,
    /// `setSessionModel`) needs none.
    func request(_ carried: Carried = Carried()) -> ClientMessage {
        switch control {
        case .interrupt:
            .interrupt(sessionId: sessionId)
        case .compact(let instructions):
            .runCommand(sessionId: sessionId, command: .compact(instructions: instructions), proof: carried.proof, requestId: carried.requestId)
        case .setModel(let model, let effort):
            .setSessionModel(sessionId: sessionId, model: model, effort: effort)
        case .stopTask(let id):
            .runCommand(sessionId: sessionId, command: .stopTask(id: id), proof: carried.proof, requestId: carried.requestId)
        case .resume:
            .resumeSession(sessionId: sessionId, proof: carried.proof)
        }
    }
}
