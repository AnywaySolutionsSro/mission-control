import Foundation
import MCProtocol

/// What the brief's start sheet holds while the user edits it (spec §6.1): the brief as
/// stored, and the fields the user may change. The workflow, the step, the agent, the model
/// and the effort stay the brief's.
public struct BriefSheetDraft: Equatable, Sendable, Identifiable {
    public let proposalId: UUID
    public let original: SessionBrief
    public var title: String
    public var prompt: String
    public var mode: PermissionMode
    public var isolation: SessionIsolation

    public var id: UUID { proposalId }

    init(proposalId: UUID, brief: SessionBrief) {
        self.proposalId = proposalId
        original = brief
        title = brief.title
        prompt = brief.prompt
        mode = brief.mode
        isolation = brief.isolation
    }

    /// The brief the sheet would start; nil when a field is out of its bounds.
    var revised: SessionBrief? {
        SessionBrief(
            title: title, prompt: prompt, workflow: original.workflow, agent: original.agent, model: original.model,
            effort: original.effort, mode: mode, isolation: isolation, stepId: original.stepId)
    }
}

/// One presence proof for the ticked briefs of a batch: the rows in the order it signed them.
struct BatchProof: Equatable, Sendable {
    let rows: [Int]
    let proof: PresenceProof?
}

/// Starting what a brief card proposes (spec §6.1, §6.2). Every start carries the brief's
/// content as the host stored it, and from a laptop a proof of exactly that content:
/// - a brief as proposed: `PresenceStatement.startBrief`, signed when its draft arrives;
/// - a brief the user edited on the sheet: stored first as a revision (`reviseBrief`), then
///   started as that revision, signed for its content;
/// - a batch: one `PresenceStatement.startBriefs` over the ticked briefs, in order, signed at
///   the click; each row's start carries it (`StartOrigin.batch`).
extension AppModel {
    /// The host serves revisions, the board's order and a batch's single proof.
    public var hostServesAssistantEdits: Bool {
        ClientMessage.orderGoals(ids: []).isServed(by: hostFeatures)
    }

    /// A batch's click: one proof over the ticked briefs, then the act. A declined prompt sends nothing.
    func actOnBatch(_ id: UUID, rows: [Int], briefs: [SessionBrief], selection: [Int]?) {
        assistantCards.sending.insert(id)
        let statement = PresenceStatement.startBriefs(proposalId: id, rows: rows, contents: briefs)
        prove(statement, reason: Self.startReason, declined: { [weak self] in self?.assistantCards.refused(id) }) { [weak self] proof in
            guard let self else { return }
            assistantCards.batchProofs[id] = BatchProof(rows: rows, proof: proof)
            if !sendAssistant(.actOnProposal(id: id, selection: selection)) { assistantCards.refused(id) }
        }
    }

    /// A draft the host answered an act or a revision with: started at once, as the card (or
    /// the sheet) showed it. True when it was this client's.
    func startProposedBrief(projectPath: String, brief: SessionBrief, origin: StartOrigin) -> Bool {
        let index = origin.briefIndex ?? 0
        guard let id = origin.proposalId, var rows = assistantCards.briefStarts[id], rows.contains(index),
              expected(id, index: index, revision: origin.revision) == brief else { return false }
        rows.remove(index)
        assistantCards.briefStarts[id] = rows.isEmpty ? nil : rows
        let batch = assistantCards.batchProofs[id]
        if rows.isEmpty {
            assistantCards.sending.remove(id)
            assistantCards.batchProofs[id] = nil
            assistantCards.revisions[id] = nil
        }
        let start = { (proof: PresenceProof?, origin: StartOrigin) -> ClientMessage in
            .startSession(
                projectPath: projectPath, prompt: brief.prompt, permissionMode: brief.mode, agent: brief.agent, model: brief.model,
                effort: brief.effort, isolation: brief.isolation == .worktree ? .worktree : nil, proof: proof, origin: origin,
                title: brief.title)
        }
        if let batch, origin.revision == nil {
            onSend(start(batch.proof, origin.with(batch: batch.rows)))
            return true
        }
        sendProven(.startBrief(proposalId: id, brief: index, content: brief), reason: Self.startReason) { start($0, origin) }
        return true
    }

    /// The brief a draft must carry: the revision this client asked for, or the record's brief.
    private func expected(_ id: UUID, index: Int, revision: Int?) -> SessionBrief? {
        guard revision == nil else { return assistantCards.revisions[id] }
        return assistantCards.record(id: id).flatMap { Self.briefs(of: $0.action)?.dropFirst(index).first }
    }

    // MARK: The start sheet

    /// "Edit…" on a brief card: the sheet opens with the brief as stored.
    public func openBriefSheet(_ id: UUID) {
        guard let record = assistantCards.record(id: id), availability(of: record) == .ready, hostServesAssistantEdits,
              case .startBrief(let brief) = record.action else { return }
        assistantCards.briefSheet = BriefSheetDraft(proposalId: id, brief: brief)
    }

    public func updateBriefSheet(_ draft: BriefSheetDraft) {
        guard assistantCards.briefSheet?.proposalId == draft.proposalId, draft.original == assistantCards.briefSheet?.original else { return }
        assistantCards.briefSheet = draft
    }

    public func closeBriefSheet() {
        assistantCards.briefSheet = nil
    }

    /// Start on the sheet. Unedited, it is the card's own one-step start. Edited, the revision
    /// is sent for the host to check and store; its draft then starts it. A field out of its
    /// bounds keeps the sheet open.
    public func startBriefSheet() {
        guard let draft = assistantCards.briefSheet, let revised = draft.revised else { return }
        let id = draft.proposalId
        guard revised != draft.original else {
            assistantCards.briefSheet = nil
            return actOnCard(id)
        }
        guard let record = assistantCards.record(id: id), availability(of: record) == .ready,
              sendAssistant(.reviseBrief(proposalId: id, brief: 0, revised: revised)) else { return }
        assistantCards.briefSheet = nil
        assistantCards.revisions[id] = revised
        assistantCards.briefStarts[id] = [0]
        assistantCards.sending.insert(id)
    }
}
