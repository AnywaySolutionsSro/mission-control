import MCProtocol
import SwiftUI

/// A pending request the supervisor puts in front of the user (spec §8.5): its suggestion as
/// a chip, its reason as its opinion, and below them the Inbox's own `DecisionCard` for the
/// client's own record of that request. The action carries only the request's id, so what
/// the card shows is what the host recorded, with the Inbox's truncation and deny-only rules,
/// and its buttons are the Inbox's: `AppModel.decide`, with App Lock and the presence proof.
/// Nothing is selected, focused or bound to a key here. A request that is no longer pending
/// reads as already decided, with its outcome, and has no buttons.
struct DecisionReviewCard: View {
    let model: AppModel
    let proposal: DecisionReviewProposalModel

    /// What the card shows for the request.
    enum State: Equatable {
        /// Pending: the Inbox's card for it.
        case pending(DecisionCardModel)
        /// The user's answer is on its way (sent, or queued while the link comes back).
        case sending
        /// No longer pending: how it ended.
        case decided(String)
        /// The client lists it no more.
        case gone
    }

    static let goneText = "This request is no longer listed"
    static let sendingText = "Your answer is on its way"

    var state: State {
        Self.state(proposal.decisionId, in: model)
    }

    var body: some View {
        ActionCardFrame {
            HStack(spacing: Metrics.xs + 2) {
                Chip(text: "Review request", tone: .accent, symbol: "checkmark.shield")
                if let suggestion = Self.shownSuggestion(proposal, in: model) {
                    Chip(text: Self.suggestion(suggestion), tone: .neutral, symbol: nil)
                        .help("The supervisor's suggestion. The decision is yours.")
                }
            }
            if Self.droppedApproval(proposal, in: model) {
                Label(Self.droppedText, systemImage: "exclamationmark.shield")
                    .font(Typography.small)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            SupervisorOpinion(reason: proposal.reason)
            request
        }
    }

    @ViewBuilder private var request: some View {
        switch state {
        case .pending(let card):
            inner(card)
        case .sending:
            CardFact(text: Self.sendingText)
        case .decided(let outcome):
            HStack(spacing: Metrics.xs + 2) {
                Chip(text: "Already decided", tone: .neutral, symbol: "checkmark.circle")
                CardFact(text: outcome + " · " + Self.request(proposal.decisionId, in: model))
            }
        case .gone:
            CardFact(text: Self.goneText)
        }
    }

    /// The Inbox's card for `card`: never drawn selected, replying only on its own request,
    /// and once only: no "for this session", and a tap selects it as once only for the keys too.
    func inner(_ card: DecisionCardModel) -> DecisionCard {
        DecisionCard(
            model: model, card: card, isSelected: false, isReplying: model.isReplyingOnReview(of: card.id),
            canDecide: model.canDecide, allowsSessionScope: false)
    }

    /// The Inbox's Approve, while the request is pending; `decide` refuses what the Inbox would.
    func approve() {
        guard case .pending(let card) = state else { return }
        inner(card).approve()
    }

    /// The Inbox's Deny, while the request is pending.
    func deny() {
        guard case .pending(let card) = state else { return }
        inner(card).deny()
    }

    static func state(_ id: UUID, in model: AppModel) -> State {
        if let card = model.pendingCards.first(where: { $0.id == id }) { return .pending(card) }
        if model.isResolving(id) || model.queue.decisionIds.contains(id) { return .sending }
        if let record = model.decided.first(where: { $0.id == id }) { return .decided(outcome(record)) }
        return .gone
    }

    /// "Denied by you", "Approved by the rule “read-only tools”", "Expired".
    static func outcome(_ record: DecisionRecord) -> String {
        let verb: String
        switch record.status {
        case .allowed: verb = "Approved"
        case .denied: verb = "Denied"
        case .expired: return "Expired"
        case .pending: return "Still pending"
        }
        switch record.decidedBy {
        case .user?: return verb + " by you"
        case .phone?: return verb + " on your phone"
        case .rule(let name)?: return verb + " by the rule “" + CardText.plain(name, maxLength: AppModel.Limits.name) + "”"
        case nil: return verb
        }
    }

    static let droppedText = "The supervisor suggested approving this, but it needs your own judgement, so the suggestion is not shown."

    /// The suggestion to show: "approve" only while the client's own pending record of the
    /// request may get one (`DecisionRecord.mayGetAllowSuggestion`), checked here again rather
    /// than taken from the host. A request no longer pending shows none.
    static func shownSuggestion(_ proposal: DecisionReviewProposalModel, in model: AppModel) -> Verdict? {
        guard proposal.suggestion == .allow else { return proposal.suggestion }
        return model.pending.first { $0.id == proposal.decisionId }?.mayGetAllowSuggestion == true ? .allow : nil
    }

    /// An "approve" suggestion for a pending request that may not get one: the card says so.
    static func droppedApproval(_ proposal: DecisionReviewProposalModel, in model: AppModel) -> Bool {
        guard proposal.suggestion == .allow, let record = model.pending.first(where: { $0.id == proposal.decisionId }) else {
            return false
        }
        return !record.mayGetAllowSuggestion
    }

    static func suggestion(_ verdict: Verdict) -> String {
        switch verdict {
        case .allow: "Supervisor suggests: approve"
        case .deny: "Supervisor suggests: deny"
        }
    }

    /// `Tool · Session “name”` for a request the client lists, sanitized.
    static func request(_ id: UUID, in model: AppModel) -> String {
        guard let record = (model.pending + model.decided).first(where: { $0.id == id }) else {
            return goneText
        }
        let tool = CardText.plain(record.toolName, maxLength: AppModel.Limits.name)
        let session = ActionCardFacts.session(record.sessionId, in: model)?.name ?? "session ended"
        return tool + " · Session “" + session + "”"
    }
}
