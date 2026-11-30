import Foundation
import MCProtocol

/// The Supervisor's side of `GrantExecutor.perform`: when a proposal is offered to the gate,
/// and how a session's message or control is claimed, given back and marked done under a grant.
///
/// A brief is a proposal record already (`isRecorded`); its start is claimed by the engine as a
/// click's is (`claimBriefStart`). A message to a session or a control has no record of its
/// own: one is made only when a grant carries it out, so its card can read "Done under your
/// grant", and its message is claimed like a sent control, so no client can send it again.
extension SupervisorService {
    static let grantClaimed = "that card was already sent"

    /// Offers a proposal just recorded (or, for a message or a control, just stored) to the
    /// grants, in its own task: the card is shown first either way. Nothing happens while
    /// grants are off, in the panel's thread, or for an action no grant could cover.
    func considerGrant(_ proposal: SupervisorProposal, thread: String) {
        guard config.grantsEnabled, thread != Self.globalKey, GrantExecutor.isGrantable(proposal.action) else { return }
        let record = ProposalStore.Record(proposal: proposal, thread: thread)
        grantTasks[proposal.id] = Task { [weak self] in
            await self?.runGrant(record)
        }
    }

    private func runGrant(_ record: ProposalStore.Record) async {
        let outcome = await GrantExecutor.perform(record, in: self)
        grantTasks[record.proposal.id] = nil
        if case .card(let reason) = outcome, reason != GrantExecutor.refused, reason != GrantExecutor.notGrantable {
            log("supervisor: a proposal stays a card: \(reason)")
        }
    }

    /// Waits for every proposal offered to the grants (tests).
    func waitForGrants() async {
        while let task = grantTasks.values.first {
            await task.value
        }
    }

    /// Claims what the grant is about to carry out, without suspending: a session's message or
    /// control gets its record and its message's mark. Nil when claimed; else why not.
    func claimGranted(_ record: ProposalStore.Record) -> String? {
        let kind: SupervisorStore.ProposalKind
        let sessionId: String
        switch record.proposal.action {
        case .replyToSession(let id, _): (kind, sessionId) = (.reply, id)
        case .sessionControl(let id, _, _): (kind, sessionId) = (.control, id)
        default: return nil
        }
        do {
            guard let message = try ledger.message(id: record.proposal.messageId, projectPath: record.thread),
                  message.role == .supervisor, message.action == record.proposal.action
            else { return Self.unknownProposal }
            guard message.started == nil else { return Self.grantClaimed }
            try proposals.insert(record.proposal, thread: record.thread, at: clock())
            let start = ProposalStart(sessionId: sessionId, at: clock())
            try ledger.recordStart(message.id, kind: kind, projectPath: record.thread, sessionId: sessionId, at: start.at)
            broadcast(.threadMessage(message.with(started: start)), to: record.thread)
            return nil
        } catch {
            log("supervisor: cannot claim a card for a grant: \(error)")
            settle(record, to: .stale)
            return HostErrorText.storeFailure
        }
    }

    /// Gives back a claim whose request was not sent or was refused: the message's mark goes,
    /// so the user can still send it from its card, and its record turns stale.
    func releaseGranted(_ record: ProposalStore.Record) {
        let kind: SupervisorStore.ProposalKind
        switch record.proposal.action {
        case .replyToSession: kind = .reply
        case .sessionControl: kind = .control
        default: return
        }
        settle(record, to: .stale)
        do {
            try ledger.removeStart(record.proposal.messageId, kind: kind, projectPath: record.thread)
            if let message = try ledger.message(id: record.proposal.messageId, projectPath: record.thread) {
                broadcast(.threadMessage(message), to: record.thread)
            }
        } catch {
            log("supervisor: cannot give back a grant's claim: \(error)")
        }
    }

    /// The proposal was carried out under grant `grantId`: it is done by the grant. A brief's
    /// is usually done already, when its session was recorded (`recordBriefStart`).
    func finishGranted(_ record: ProposalStore.Record, grantId: UUID) {
        settle(record, to: .done)
        broadcastGrants()
    }

    /// Who carried out a proposal that is now done: the grant acting on it, else the user.
    func doneBy(_ id: UUID) -> SupervisorProposal.Actor {
        grantActs[id].map { .grant($0) } ?? .user
    }
}
