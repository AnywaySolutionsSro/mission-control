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
    /// The edit was sent; the sheet waits for the Studio's answer, with the edits kept.
    public internal(set) var submitting = false
    /// Why the Studio refused the edit; the sheet stays open with what was typed.
    public internal(set) var refusal: String?

    public var id: UUID { proposalId }

    init(proposalId: UUID, brief: SessionBrief) {
        self.proposalId = proposalId
        original = brief
        title = brief.title
        prompt = brief.prompt
        mode = brief.mode
        isolation = brief.isolation
    }

    /// The brief the sheet would start, title and prompt trimmed; nil when a field is out of
    /// its bounds.
    var revised: SessionBrief? {
        SessionBrief(
            title: title.trimmingCharacters(in: .whitespacesAndNewlines), prompt: prompt.trimmingCharacters(in: .whitespacesAndNewlines), workflow: original.workflow, agent: original.agent, model: original.model,
            effort: original.effort, mode: mode, isolation: isolation, stepId: original.stepId)
    }
}

/// One presence proof for the ticked briefs of a batch: the rows in the order it signed them,
/// and the rows that used it already.
struct BatchProof: Equatable, Sendable {
    let rows: [Int]
    let proof: PresenceProof?
    var used: Set<Int> = []

    /// Seconds a batch proof is used for: inside the host's two minutes, with room for the link.
    static let maxAge: TimeInterval = 90

    /// Whether row `row` may start with this proof now: listed, not used, and fresh. Otherwise
    /// the row is proven on its own again, so a retry never meets "already used".
    func fits(_ row: Int, now: Date) -> Bool {
        rows.contains(row) && !used.contains(row) && (proof.map { now.timeIntervalSince($0.signedAt) <= Self.maxAge } ?? true)
    }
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
        // `prove` holds the model until the prompt ends.
        prove(statement, reason: Self.startReason, declined: { [weak self] in self?.assistantCards.refused(id) }) { [self] proof in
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
        let last = rows.isEmpty
        // `sending` stays until the last start went (or its Touch ID was declined).
        let finish = { [weak self] in
            guard last, let self else { return }
            assistantCards.sending.remove(id)
            assistantCards.batchProofs[id] = nil
            assistantCards.revisions[id] = nil
            if assistantCards.briefSheet?.proposalId == id { assistantCards.briefSheet = nil }
        }
        let start = { (proof: PresenceProof?, origin: StartOrigin) -> ClientMessage in
            .startSession(
                projectPath: projectPath, prompt: brief.prompt, permissionMode: brief.mode, agent: brief.agent, model: brief.model,
                effort: brief.effort, isolation: brief.isolation == .worktree ? .worktree : nil, proof: proof, origin: origin,
                title: brief.title)
        }
        if let batch, origin.revision == nil, batch.fits(index, now: clock()) {
            assistantCards.batchProofs[id]?.used.insert(index)
            onSend(start(batch.proof, origin.with(batch: batch.rows)))
            finish()
            return true
        }
        let statement = PresenceStatement.startBrief(proposalId: id, brief: index, content: brief)
        prove(statement, reason: Self.startReason, declined: { [weak self] in
            self?.assistantCards.refused(id)
            self?.assistantCards.briefSheet = nil
        }) { [weak self] proof in
            self?.onSend(start(proof, origin))
            finish()
        }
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
              case .startBrief(let brief) = record.action,
              let kind = assistantCard(messageId: record.messageId, action: record.action), canAct(kind, id: id) else { return }
        assistantCards.briefSheet = BriefSheetDraft(proposalId: id, brief: brief)
    }

    public func updateBriefSheet(_ draft: BriefSheetDraft) {
        guard let current = assistantCards.briefSheet, current.proposalId == draft.proposalId, draft.original == current.original,
              !current.submitting else { return }
        var next = draft
        next.refusal = nil
        assistantCards.briefSheet = next
    }

    /// The Studio refused the edit: the sheet stays open with what was typed, and says why.
    func briefRevisionRefused(_ id: UUID, _ reason: String) {
        guard assistantCards.briefSheet?.proposalId == id else { return }
        assistantCards.briefSheet?.submitting = false
        assistantCards.briefSheet?.refusal = reason
    }

    public func closeBriefSheet() {
        assistantCards.briefSheet = nil
    }

    /// Start on the sheet. Unedited, it is the card's own one-step start. Edited, the revision
    /// is sent for the host to check and store; the sheet stays open (its fields held) until
    /// the revision's draft starts it or the Studio refuses it. A field out of its bounds keeps
    /// the sheet open.
    public func startBriefSheet() {
        guard let draft = assistantCards.briefSheet, !draft.submitting, let revised = draft.revised else { return }
        let id = draft.proposalId
        guard revised != draft.original else {
            assistantCards.briefSheet = nil
            return actOnCard(id)
        }
        guard let record = assistantCards.record(id: id), availability(of: record) == .ready,
              sendAssistant(.reviseBrief(proposalId: id, brief: 0, revised: revised)) else { return }
        assistantCards.briefSheet?.submitting = true
        assistantCards.revisions[id] = revised
        assistantCards.briefStarts[id] = [0]
        assistantCards.sending.insert(id)
    }
}
