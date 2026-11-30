import Foundation
import MCProtocol
import Synchronization

/// The Supervisor's side of `GrantExecutor.perform`: when a proposal is offered to the gate,
/// and how a session's message or control is claimed, given back and marked done under a grant.
///
/// A brief is a proposal record already (`isRecorded`); the grant claims its start here, as a
/// click's start is claimed (`ProposalStore.claim`), and only the engine request carrying that
/// grant's id may use the claim (`claimBriefStart(_:brief:projectPath:grant:)`). So whichever
/// claims first, the user's click or the grant, is the one start, and the proposal is labelled
/// by it. A message to a session or a control has no record of its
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

    /// Claims what grant `grant` is about to carry out, without suspending: a brief's start (held
    /// for that grant in `grantClaims`), or a session's message or control, which gets its record
    /// and its message's mark. Nil when claimed; else why not.
    func claimGranted(_ record: ProposalStore.Record, grant: UUID) -> String? {
        let kind: SupervisorStore.ProposalKind
        let sessionId: String
        switch record.proposal.action {
        case .replyToSession(let id, _): (kind, sessionId) = (.reply, id)
        case .sessionControl(let id, _, _): (kind, sessionId) = (.control, id)
        default: return claimGrantedStart(record, grant: grant)
        }
        do {
            guard let message = try ledger.message(id: record.proposal.messageId, projectPath: record.thread),
                  message.role == .supervisor, message.action == record.proposal.action
            else { return Self.unknownProposal }
            guard message.started == nil else { return kind == .reply ? Self.replyAlreadySent : Self.grantClaimed }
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

    /// Claims the start of a brief for `grant`: refused when the brief is not open or its start
    /// is claimed already (by a click, or the engine's own).
    private func claimGrantedStart(_ record: ProposalStore.Record, grant: UUID) -> String? {
        do {
            guard let current = try proposals.record(record.proposal.id), current.proposal.state == .open else {
                return Self.proposalDone
            }
            guard try proposals.claim(record.proposal.id, brief: 0, at: clock()) else { return Self.alreadyStarted }
            grantClaims[record.proposal.id] = grant
            return nil
        } catch {
            log("supervisor: cannot claim a brief's start for a grant: \(error)")
            return HostErrorText.storeFailure
        }
    }

    /// Gives back a claim whose request was not sent or was refused. A brief's start claim goes
    /// while its record is still open (a launch the engine abandoned keeps it: the record is
    /// stale then). A message's or control's mark goes, so the user can still send it from its
    /// card, and its record turns stale.
    func releaseGranted(_ record: ProposalStore.Record) {
        let kind: SupervisorStore.ProposalKind
        switch record.proposal.action {
        case .replyToSession: kind = .reply
        case .sessionControl: kind = .control
        default:
            grantClaims[record.proposal.id] = nil
            if (try? proposals.record(record.proposal.id))??.proposal.state == .open {
                releaseBriefStart(record.proposal.id, brief: 0)
            }
            return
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
        if case .replyToSession(let session, let text) = record.proposal.action {
            grantedReplies.note(sessionId: session, text: text, at: clock())
        }
        broadcastGrants()
    }

    /// The act on proposal `id` by `grant` has settled: it is no longer in flight. Once the
    /// grant has none left, it leaves `interruptOnStart`, which so only ever holds grants with
    /// a start still on its way.
    func settleAct(_ id: UUID, grant: UUID) {
        grantActs[id] = nil
        if !grantActs.values.contains(grant) { interruptOnStart.remove(grant) }
    }

    /// Who carried out a proposal that is now done: the grant acting on it, else the user.
    func doneBy(_ id: UUID) -> SupervisorProposal.Actor {
        grantActs[id].map { .grant($0) } ?? .user
    }
}

/// Messages a standing grant sent, for a short while. An older client draws a proposed message
/// without the host's "sent" mark and sends its text as a plain `sendText`; the engine refuses
/// such a send of exactly that text to that session within `window` (`HostEngine.handle`).
/// Thread-safe, so the engine asks it without waiting on the Supervisor's actor.
final class GrantedReplies: Sendable {
    static let window: TimeInterval = 600
    static let maxKept = 64

    private let sent = Mutex<[(sessionId: String, text: String, at: Date)]>([])

    func note(sessionId: String, text: String, at: Date) {
        sent.withLock { list in
            list.append((sessionId, text, at))
            if list.count > Self.maxKept { list.removeFirst(list.count - Self.maxKept) }
        }
    }

    /// Whether a grant sent exactly `text` to `sessionId` within `window` before `now`.
    func sentRecently(sessionId: String, text: String, now: Date) -> Bool {
        sent.withLock { list in
            list.contains { $0.sessionId == sessionId && $0.text == text && now.timeIntervalSince($0.at) < Self.window }
        }
    }
}
