import Foundation
import MCProtocol

/// Whether a proposed session control can be sent now, by the client's own state.
public enum ControlAvailability: Equatable, Sendable {
    /// The click sends it.
    case ready
    /// What it would do is already so: the card says this instead of its button.
    case done(String)
    /// The session's state no longer allows it: the card says why instead of its button.
    case unavailable(String)
}

/// A control of one session the supervisor proposed (spec §8.4), in a project's thread or in
/// the panel. The click sends the app's own request for it, through the same intent as the
/// session's own button or menu: `interrupt(sessionId:)`, `sendCommand(.compact)`, a model
/// change marked as switching, `stopBackgroundTask` or `resume(sessionId:)`. So presence
/// proofs and the terminal refusal apply as they do there. The click checks the session's
/// state again first (`controlAvailability`), and a card sends once.
extension AppModel {
    static let controlOffline = "Not connected to the Studio."
    static let controlEnded = "The session has ended."
    static let controlInTerminal = "The session is open in a terminal."
    static let controlNotWorking = "The session is not working any more."
    static let controlNotStructured = "This session can't be compacted."
    static let controlSameModel = "Already on this model."
    static let controlSameEffort = "Already on this model and effort."
    static let controlModelBusy = "The session can't change its model now."
    static let controlUnlistedModel = "That model is not offered for this session."
    static let controlUnlistedEffort = "That effort is not offered for this model."
    static let controlTaskGone = "That task has finished."
    static let controlTaskStopping = "Stopping…"
    static let controlNotInterrupted = "The session is not interrupted any more."

    /// The card's button: sends the proposal of `messageId` once, when it is ready and, for
    /// compact, its instructions kept every scalar. To a host that announces
    /// `HostFeature.runsProposedControls` it sends only `recordProposalControl`: the host claims
    /// the card once across clients and runs the control itself, with the same checks, and every
    /// client then reads the card as "Sent". To an older host it sends the control's own request.
    /// A second click, a card the host marked sent, a stale card or another message sends nothing.
    public func runProposedControl(messageId: UUID) {
        guard !controlledProposals.contains(messageId), let (proposal, thread) = controlThread(messageId), !proposal.sent,
              proposal.intact, controlAvailability(proposal) == .ready else { return }
        controlledProposals.insert(messageId)
        guard hostFeatures.contains(.runsProposedControls) else { return send(proposal) }
        claim(proposal, messageId: messageId, thread: thread, signing: controlStatement(proposal))
    }

    /// The card was sent: by this client in this run, or by any client as the host recorded.
    func isControlSent(_ proposal: SessionControlProposalModel, messageId: UUID) -> Bool {
        proposal.sent || controlledProposals.contains(messageId)
    }

    /// The session control proposed by `messageId`, in the open project's thread or the panel.
    func controlProposal(_ messageId: UUID) -> SessionControlProposalModel? {
        controlThread(messageId)?.proposal
    }

    /// The proposal and the thread it is in: the open project's path, or the panel's
    /// `ThreadMessage.globalThread`.
    func controlThread(_ messageId: UUID) -> (proposal: SessionControlProposalModel, thread: String)? {
        if let page = projectPage, let proposal = page.thread.first(where: { $0.id == messageId })?.actions.sessionControl {
            return (proposal, page.projectPath)
        }
        return supervisorPanel.thread.first { $0.id == messageId }?.actions.sessionControl.map { ($0, ThreadMessage.globalThread) }
    }

    /// Whether `proposal` can be sent now: connected, the session listed and not in a
    /// terminal, and its state as the control needs it (spec §8.4's "Enabled while").
    func controlAvailability(_ proposal: SessionControlProposalModel) -> ControlAvailability {
        guard connection == .connected else { return .unavailable(Self.controlOffline) }
        guard let session = liveSession(proposal.sessionId) else { return .unavailable(Self.controlEnded) }
        guard session.drive != .terminal else { return .unavailable(Self.controlInTerminal) }
        switch proposal.control {
        case .interrupt:
            return [.working, .waitingOnMe].contains(session.status) ? .ready : .unavailable(Self.controlNotWorking)
        case .compact:
            return session.drive == .structured ? .ready : .unavailable(Self.controlNotStructured)
        case .setModel(let model, let effort):
            return modelAvailability(session, model: model, effort: effort)
        case .stopTask(let id):
            guard session.backgroundTasks?.contains(where: { $0.id == id }) == true else { return .unavailable(Self.controlTaskGone) }
            return agentsView.isAwaiting(id, in: session.id) ? .done(Self.controlTaskStopping) : .ready
        case .resume:
            return session.status == .interrupted ? .ready : .unavailable(Self.controlNotInterrupted)
        }
    }

    /// A model change: done when the session already runs that pair; else the model and effort
    /// must be listed for the session, and the session must take a change now.
    private func modelAvailability(_ session: SessionInfo, model: String?, effort: String?) -> ControlAvailability {
        let lifecycle = menuChoices(for: SessionRowModel(session)).lifecycle
        let target = (model: model ?? lifecycle.model, effort: effort ?? lifecycle.effort)
        if target.model == lifecycle.model, target.effort == lifecycle.effort {
            return .done(effort == nil ? Self.controlSameModel : Self.controlSameEffort)
        }
        if let model, !lifecycle.models.contains(where: { $0.id == model }) { return .unavailable(Self.controlUnlistedModel) }
        let efforts = lifecycle.models.first { $0.id == target.model }?.efforts ?? lifecycle.efforts
        if let effort, !efforts.contains(effort) { return .unavailable(Self.controlUnlistedEffort) }
        return lifecycle.canChooseModel ? .ready : .unavailable(Self.controlModelBusy)
    }

    /// The one existing request for the control.
    private func send(_ proposal: SessionControlProposalModel) {
        let id = proposal.sessionId
        switch proposal.control {
        case .interrupt:
            interrupt(sessionId: id)
        case .compact(let instructions):
            sendCommand(.compact(instructions: instructions), sessionId: id)
        case .setModel(let model, let effort):
            changeModel(sessionId: id, ModelChange(model: model, effort: effort))
        case .stopTask(let task):
            stopBackgroundTask(task, sessionId: id)
        case .resume:
            resume(sessionId: id)
        }
    }
}
