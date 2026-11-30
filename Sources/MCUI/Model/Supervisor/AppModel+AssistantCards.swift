import Foundation
import MCProtocol

/// What a proposal card can do now, for the card to draw.
public enum AssistantCardAvailability: Equatable, Sendable {
    /// Its button works (once its whole payload was opened).
    case ready
    /// Sent; the host has not answered yet.
    case sending
    /// The link is down: "Waiting for the Studio".
    case waiting
    /// The host is older, or the record has not arrived: shown, never acted on.
    case inert
    /// The record was carried out, dismissed or went stale.
    case past(SupervisorProposal.State)
}

/// The assistant's proposal cards (spec §4.3, §8.4, §8.5). A click or a key acts on the host's
/// record by its id (`actOnProposal`, `dismissProposalRecord`), once: the client never sends
/// what a card shows. A card never takes the keyboard by itself; ⌥↑ / ⌥↓ in a thread's composer
/// move it to a card, Return does the card's main action, `x` dismisses, Escape goes back.
extension AppModel {
    /// The host serves the assistant's requests (`HostFeature.supervisorAssistant`).
    public var hostServesAssistant: Bool {
        ClientMessage.openBoard.isServed(by: hostFeatures)
    }

    /// Sends `message` when the link is up and the host serves it; false otherwise.
    @discardableResult
    func sendAssistant(_ message: ClientMessage) -> Bool {
        guard connection == .connected, message.isServed(by: hostFeatures) else { return false }
        onSend(message)
        return true
    }

    // MARK: Cards

    /// The card of message `messageId`'s `action`, when it is one of the assistant's. A note
    /// is the assistant's only with a record (an older host's note keeps its own card).
    public func assistantCard(messageId: UUID, action: ThreadAction?) -> AssistantCardKind? {
        guard let kind = action.flatMap({ AssistantCardKind($0, board: board.goals, notes: knownNotes) }) else { return nil }
        if case .note = kind, assistantCards.records[messageId] == nil { return nil }
        return kind
    }

    /// The record of message `messageId`, when the host sent one.
    public func proposalRecord(messageId: UUID) -> SupervisorProposal? {
        assistantCards.records[messageId]
    }

    /// What the card of `record` can do now.
    public func availability(of record: SupervisorProposal?) -> AssistantCardAvailability {
        guard let record, hostServesAssistant else { return .inert }
        guard record.state == .open else { return .past(record.state) }
        guard connection == .connected else { return .waiting }
        return assistantCards.sending.contains(record.id) ? .sending : .ready
    }

    /// Whether the payload `row` of record `id` was opened with "Show all".
    public func isOpened(_ id: UUID, row: Int = 0) -> Bool {
        assistantCards.opened.contains(PayloadKey(id: id, row: row))
    }

    public func openPayload(_ id: UUID, row: Int = 0) {
        assistantCards.opened.insert(PayloadKey(id: id, row: row))
    }

    /// The gate on brief `row`'s prompt of record `id`.
    func briefGate(_ brief: BriefCardModel, id: UUID, row: Int = 0) -> FullTextGate {
        FullTextGate.opened(brief.prompt, openedText: isOpened(id, row: row) ? brief.prompt : nil, intact: brief.intact)
    }

    /// A text payload of record `id` may be acted on: drawn in full, intact, and fitting.
    private func textGate(_ text: String, id: UUID, intact: Bool) -> Bool {
        FullTextGate.opened(text, openedText: isOpened(id) ? text : nil, intact: intact).allowsAction
    }

    /// Everything the card of `kind` would act on is shown in full and as it is.
    func canAct(_ kind: AssistantCardKind, id: UUID) -> Bool {
        guard kind.intact else { return false }
        switch kind {
        case .plan(let plan): return !plan.needsExpanding || isOpened(id)
        case .brief(let brief): return briefGate(brief, id: id).allowsAction
        case .batch(let briefs):
            let rows = assistantCards.ticked(id, count: briefs.count)
            return !rows.isEmpty && rows.allSatisfy { briefGate(briefs[$0], id: id, row: $0).allowsAction }
        case .retire(let retire): return retire.oldText != nil && (retire.replacement.map { textGate($0, id: id, intact: retire.intact) } ?? true)
        case .note(let note): return textGate(note.text, id: id, intact: note.intact)
        }
    }

    /// The card's main action (its button, or Return on it): carries out record `id` once.
    /// A brief's or a batch's drafts start their sessions as they arrive (`startProposedBrief`).
    public func actOnCard(_ id: UUID) {
        guard let record = assistantCards.record(id: id), availability(of: record) == .ready,
              let kind = assistantCard(messageId: record.messageId, action: record.action), canAct(kind, id: id) else { return }
        var selection: [Int]?
        switch kind {
        case .brief:
            assistantCards.briefStarts[id] = [0]
        case .batch(let briefs):
            let rows = assistantCards.ticked(id, count: briefs.count)
            selection = rows.count == briefs.count ? nil : rows
            assistantCards.briefStarts[id] = Set(rows)
        case .plan, .retire, .note:
            break
        }
        guard sendAssistant(.actOnProposal(id: id, selection: selection)) else {
            assistantCards.briefStarts[id] = nil
            return
        }
        assistantCards.sending.insert(id)
    }

    /// `x` on a card, or its Dismiss: the record can never be carried out after that.
    public func dismissCard(_ id: UUID) {
        guard let record = assistantCards.record(id: id), availability(of: record) == .ready,
              sendAssistant(.dismissProposalRecord(id: id)) else { return }
        assistantCards.sending.insert(id)
        if assistantCards.focused == id { leaveCard() }
    }

    /// A batch's row ticked or unticked.
    public func toggleBatchRow(_ row: Int, of id: UUID) {
        assistantCards.toggle(row, of: id)
    }

    /// The host refused an act or a dismissal: the card can be used again.
    func proposalRefused(_ subject: HostErrorSubject) {
        guard subject.answers(RequestName.actOnProposal, "dismissProposalRecord"),
              let id = subject.itemId.flatMap(UUID.init(uuidString:)) else { return }
        assistantCards.refused(id)
    }

    // MARK: Briefs

    /// A draft the host answered an act on a brief with: started at once, as the card showed
    /// it, with a proof of presence for exactly that brief. True when it was this client's.
    func startProposedBrief(projectPath: String, brief: SessionBrief, origin: StartOrigin) -> Bool {
        let index = origin.briefIndex ?? 0
        guard let id = origin.proposalId, var rows = assistantCards.briefStarts[id], rows.contains(index),
              let record = assistantCards.record(id: id), Self.briefs(of: record.action)?.dropFirst(index).first == brief
        else { return false }
        rows.remove(index)
        assistantCards.briefStarts[id] = rows.isEmpty ? nil : rows
        if rows.isEmpty { assistantCards.sending.remove(id) }
        let statement = PresenceStatement.startBrief(proposalId: id, brief: index, content: brief)
        sendProven(statement, reason: Self.startReason) { proof in
            .startSession(
                projectPath: projectPath, prompt: brief.prompt, permissionMode: brief.mode, agent: brief.agent, model: brief.model,
                effort: brief.effort, isolation: brief.isolation == .worktree ? .worktree : nil, proof: proof, origin: origin,
                title: brief.title)
        }
        return true
    }

    static func briefs(of action: ThreadAction) -> [SessionBrief]? {
        switch action {
        case .startBrief(let brief): [brief]
        case .startBriefs(let briefs): briefs
        default: nil
        }
    }

    /// The notes this client holds: the open project's and the global ones.
    var knownNotes: [KnownNote] {
        let project = (projectPage?.notes ?? []).map { KnownNote(id: $0.id, text: $0.text, isGlobal: false) }
        let global = assistantCards.globalNotes.map { note in
            KnownNote(id: note.id, text: ActionCardText.paragraph(note.text, maxBytes: SupervisorNoteLimits.maxBytes), isGlobal: true)
        }
        return project + global
    }
}
