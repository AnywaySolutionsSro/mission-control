import Foundation
import MCProtocol

/// Proposals as records (spec §4.3, AR13). A supervisor message whose action is carried out by
/// id gets a record (`ProposalStore`); the client acts on it with `actOnProposal(id:)`, never by
/// sending the action back, so what is carried out is what the host stored. Each act checks
/// the proposal again against the state at the click: the plan's revision, the brief's
/// catalog and step, the note it retires. A proposal that no longer holds turns `stale` and
/// does nothing. v1 and v2 cards (a session, a logo, a reply, a clean-up, a git action, a
/// session control, a decision review) keep their own click paths and get no record.
extension SupervisorService {
    static let unknownProposal = "unknown proposal"
    static let proposalDone = "that proposal was already carried out"
    static let proposalDismissed = "that proposal was dismissed"
    static let proposalStale = "that proposal is out of date; ask the Supervisor again"
    static let planChanged = "the plan changed since this was drafted; ask the Supervisor to draft it again"
    static let grantsUnavailable = "a grant is given from its sheet, not from the card"
    static let badSelection = "choose which sessions to start"
    static let briefsStarted = "those sessions were already started"
    static let otherProject = "that proposal is for another project"

    var proposals: ProposalStore { ProposalStore(store: sessions) }

    /// Whether proposals of this action are records acted on by id.
    static func isRecorded(_ action: ThreadAction?) -> Bool {
        switch action {
        case .saveNote, .savePlan, .startBrief, .startBriefs, .retireNote, .giveGrant: true
        default: false
        }
    }

    /// Records the proposal of a supervisor message just stored in `thread`, and pushes it to
    /// the thread's clients after the message. A failure is logged: the card then has no
    /// record, and nothing can carry it out.
    ///
    /// Then the proposal is offered to the standing grants (`considerGrant`): a brief, a message
    /// to a session or a control a live grant covers is carried out by `GrantExecutor`. A message
    /// or a control gets a record only then.
    func recordProposal(of message: ThreadMessage, thread: String) {
        guard message.role == .supervisor, let action = message.action else { return }
        let proposal = SupervisorProposal(id: UUID(), messageId: message.id, action: action, state: .open)
        guard Self.isRecorded(action) else { return considerGrant(proposal, thread: thread) }
        do {
            try proposals.insert(proposal, thread: thread, at: clock())
            broadcast(.proposalUpdated(proposal), to: thread)
        } catch {
            log("supervisor: cannot record a proposal: \(error)")
            return
        }
        considerGrant(proposal, thread: thread)
    }

    /// The records of the messages a client is shown, after the thread itself.
    func proposalReplies(for thread: [ThreadMessage], in key: String) -> [ServerMessage] {
        // A message or a control has a record only when a grant carried it out.
        let shown = Set(thread.filter { Self.isRecorded($0.action) || $0.action.map(GrantExecutor.isGrantable) == true }.map(\.id))
        guard !shown.isEmpty else { return [] }
        do {
            return try proposals.records(messages: Array(shown)).filter { $0.thread == key }.map { .proposalUpdated($0.proposal) }
        } catch {
            log("supervisor: cannot read the proposals: \(error)")
            return []
        }
    }

    // MARK: - Acting

    /// Carries out the proposal `id` names, as the user's click: refused when it is unknown or
    /// not open, or when it no longer holds against the current state (then it turns
    /// `stale`). `proof` was checked by the engine before this runs, for the actions that need
    /// presence (`actNeedsPresence`): the engine's presence gate is the only reader of it.
    func actOnProposal(_ id: UUID, selection: [Int]?, proof: PresenceProof?, client: ClientOutbox?) async -> [ServerMessage] {
        let record: ProposalStore.Record
        switch openRecord(id) {
        case .failure(let refusal): return [.error(refusal.reason)]
        case .success(let found): record = found
        }
        switch record.proposal.action {
        case .savePlan(let draft):
            return await savePlan(draft, record)
        case .startBrief(let brief):
            return await draftBriefs([brief], selection: selection, record)
        case .startBriefs(let briefs):
            return await draftBriefs(briefs, selection: selection, record)
        case .retireNote(let noteId, _, let replacement):
            return retireNote(noteId, replacement: replacement, record)
        case .saveNote(let path, let text, let kind, let reason, let scope):
            let key = scope == .global ? SupervisorNotesStore.globalScope : path
            return await saveProposedNote(text, kind: kind ?? .fact, reason: reason, scope: key, record)
        case .giveGrant:
            return [.error(Self.grantsUnavailable)]
        default:
            return [.error(Self.unknownProposal)]
        }
    }

    /// Whether carrying out `action` needs presence from a laptop (Z3 M3, engine audit): a
    /// saved plan changes what a goal's grant covers, and a saved or retired note changes the
    /// Supervisor's durable memory. A brief only opens the start sheet; its start is proven.
    nonisolated static func actNeedsPresence(_ action: ThreadAction) -> Bool {
        switch action {
        case .savePlan, .saveNote, .retireNote: true
        default: false
        }
    }

    /// The action record `id` stores, whatever its state; nil when there is none.
    nonisolated func storedAction(_ id: UUID) throws -> ThreadAction? {
        try ProposalStore(store: sessions).record(id)?.proposal.action
    }

    /// Dismisses an open record: it can never be carried out after that.
    func dismissProposalRecord(_ id: UUID) -> [ServerMessage] {
        switch openRecord(id) {
        case .failure(let refusal): return [.error(refusal.reason)]
        case .success(let record): return settle(record, to: .dismissed) ? [] : [.error(HostErrorText.storeFailure)]
        }
    }

    /// The record, read now, when it is open; else why it cannot be acted on.
    func openRecord(_ id: UUID) -> Result<ProposalStore.Record, ToolRefusal> {
        do {
            guard let record = try proposals.record(id) else { return .failure(ToolRefusal(Self.unknownProposal)) }
            if let refusal = Self.refusal(of: record.proposal.state) { return .failure(ToolRefusal(refusal)) }
            // A record whose message the thread no longer holds is past: it turns stale.
            guard try ledger.message(id: record.proposal.messageId, projectPath: record.thread) != nil else {
                settle(record, to: .stale)
                return .failure(ToolRefusal(Self.proposalStale))
            }
            return .success(record)
        } catch {
            log("supervisor: cannot read a proposal: \(error)")
            return .failure(ToolRefusal(HostErrorText.storeFailure))
        }
    }

    static func refusal(of state: SupervisorProposal.State) -> String? {
        switch state {
        case .open: nil
        case .done: proposalDone
        case .dismissed: proposalDismissed
        case .stale: proposalStale
        }
    }

    /// Moves an open record to `state` (`done` by the user, or by the grant carrying it out:
    /// `doneBy`) and pushes it to its thread. True
    /// when it moved, or another act settled it first; false on a store failure (logged).
    @discardableResult
    func settle(_ record: ProposalStore.Record, to state: SupervisorProposal.State) -> Bool {
        do {
            let actor = state == .done ? doneBy(record.proposal.id) : nil
            let settled = try proposals.settle(record.proposal.id, to: state, doneBy: actor, at: clock())
            if let settled {
                broadcast(.proposalUpdated(settled.proposal), to: settled.thread)
                noteSettled(settled)
            }
            return true
        } catch {
            log("supervisor: cannot settle a proposal: \(error)")
            return false
        }
    }

    // MARK: - Plans

    /// Saves the drafted plan. A draft made against another revision of its goal's plan, or
    /// for a goal that is gone, turns the proposal stale: the user asks for a new draft.
    private func savePlan(_ draft: PlanDraft, _ record: ProposalStore.Record) async -> [ServerMessage] {
        if let path = draft.projectPath, await project(path) == nil { return [.error(HostErrorText.unknownProject)] }
        // Read again after the wait: another act may have carried it out meanwhile.
        let current: ProposalStore.Record
        switch openRecord(record.proposal.id) {
        case .failure(let refusal): return [.error(refusal.reason)]
        case .success(let found): current = found
        }
        do {
            let saved = try boardStore.save(draft, id: UUID(), at: clock())
            settle(current, to: .done)
            await goalChanged(saved.goal.id)
            return []
        } catch BoardStore.Failure.changed, BoardStore.Failure.unknownGoal {
            settle(current, to: .stale)
            return [.error(Self.planChanged)]
        } catch let failure as BoardStore.Failure {
            return [.error(Self.message(for: failure))]
        } catch {
            log("supervisor: cannot save a plan: \(error)")
            return [.error(HostErrorText.storeFailure)]
        }
    }

    /// Every open plan drafted for `goal` against a revision other than `revision` (nil: the
    /// goal is gone) turns stale. Called after each change of the board.
    func staleOpenPlans(goal: UUID, revision: Int?) {
        do {
            for record in try proposals.open() {
                guard case .savePlan(let draft) = record.proposal.action, draft.goalId == goal, draft.baseRevision != revision
                else { continue }
                settle(record, to: .stale)
            }
        } catch {
            log("supervisor: cannot read the open proposals: \(error)")
        }
    }
}
