import Foundation
import MCProtocol

/// A session control card pressed with a host that runs proposed controls
/// (`HostFeature.runsProposedControls`): the client sends only `recordProposalControl`, and
/// the host claims the card once and runs the control. The claim carries what the control's
/// own request would: its presence proof, signed through the same path (`sendProven`), and a
/// stop's request id. This client shows the control's effect as its own intent does (a model
/// change as switching, a stop as stopping) once the claim goes, and undoes it when the host
/// refuses the claim.
extension AppModel {
    /// Sends the claim of `proposal`'s card, signed with `statement` when the control's own
    /// request signs one (`controlStatement`). A declined Touch ID sends nothing and the card
    /// can be pressed again.
    func claim(_ proposal: SessionControlProposalModel, messageId: UUID, thread: String, signing statement: PresenceStatement?) {
        let requestId: UUID? = if case .stopTask = proposal.control { UUID() } else { nil }
        let make: @MainActor (PresenceProof?) -> ClientMessage = { [weak self] proof in
            self?.showSending(proposal, requestId: requestId)
            let claim = ClientMessage.recordProposalControl(messageId: messageId, projectPath: thread, proof: proof, requestId: requestId)
            // A claim the host refuses because it would wake a wide-mode session goes again after the wake.
            self?.rememberForWake(claim, sessionId: proposal.sessionId, id: messageId)
            return claim
        }
        guard let statement else { return onSend(make(nil)) }
        sendProven(statement, reason: Self.commandReason, declined: { [weak self] in
            self?.controlledProposals.remove(messageId)
        }, make)
    }

    /// The presence statement the control's own request signs; nil when it signs none. As
    /// `sendCommand`: compact and stop sign `.command` when the command needs presence.
    /// (Interrupt and a model change sign nothing; resume signs what `resume(sessionId:)` does:
    /// `.resume` for a session whose mode is wider than `rules`.)
    func controlStatement(_ proposal: SessionControlProposalModel) -> PresenceStatement? {
        switch proposal.control {
        case .compact(let instructions): Self.commandStatement(.compact(instructions: instructions), proposal.sessionId)
        case .stopTask(let id): Self.commandStatement(.stopTask(id: id), proposal.sessionId)
        case .resume:
            sessions.first { $0.id == proposal.sessionId }.flatMap { session in
                PermissionMode.rules.isNarrower(than: session.permissionMode)
                    ? .resume(sessionId: session.id, mode: session.permissionMode) : nil
            }
        case .interrupt, .setModel: nil
        }
    }

    /// `.command` for a command that needs presence (as `sendCommand` signs it); nil otherwise.
    static func commandStatement(_ command: SessionCommand, _ sessionId: String) -> PresenceStatement? {
        command.needsPresence ? .command(sessionId: sessionId, command: command) : nil
    }

    /// What the control's own intent shows while the host works on it.
    private func showSending(_ proposal: SessionControlProposalModel, requestId: UUID?) {
        switch proposal.control {
        case .setModel(let model, let effort):
            agents.markSwitching(proposal.sessionId, ModelChange(model: model, effort: effort))
        case .stopTask(let task):
            // A stop's claim always carries its request id (`claim`).
            if let requestId { agentsView = agentsView.stopping(task, in: proposal.sessionId, requestId: requestId, at: clock()) }
        case .interrupt, .compact, .resume:
            break
        }
    }

    /// The host refused the claim of `messageId` (claimed elsewhere, or the control refused):
    /// the card follows the host's record again, and what this client showed is undone.
    func controlClaimFailed(_ messageId: UUID, _ message: String) {
        controlledProposals.remove(messageId)
        guard let proposal = controlProposal(messageId) else { return }
        switch proposal.control {
        case .setModel:
            agents.requestFailed(HostErrorSubject(request: RequestName.setSessionModel, sessionId: proposal.sessionId))
        case .stopTask:
            agentStopAnswered(in: proposal.sessionId, requestId: nil, refusal: message)
        case .interrupt, .compact, .resume:
            break
        }
    }
}
