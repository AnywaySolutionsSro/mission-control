import MCProtocol
import SwiftUI

/// A request the supervisor puts in front of the user (spec §8.5): its suggestion as a chip,
/// its reason as its opinion, and the request as the client recorded it. Inert in this
/// build: the decision is made in the Inbox, never here.
struct DecisionReviewCard: View {
    let model: AppModel
    let proposal: DecisionReviewProposalModel

    var body: some View {
        ActionCardFrame {
            HStack(spacing: Metrics.xs + 2) {
                Chip(text: "Review request", tone: .accent, symbol: "checkmark.shield")
                if let suggestion = proposal.suggestion {
                    Chip(text: Self.suggestion(suggestion), tone: .neutral, symbol: nil)
                }
            }
            CardFact(text: Self.request(proposal.decisionId, in: model))
            SupervisorOpinion(reason: proposal.reason)
            InertCardLine()
        }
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
            return "This request is no longer listed"
        }
        let tool = CardText.plain(record.toolName, maxLength: AppModel.Limits.name)
        let session = ActionCardFacts.session(record.sessionId, in: model)?.name ?? "session ended"
        return tool + " · Session “" + session + "”"
    }
}
