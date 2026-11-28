import Foundation
import MCProtocol

/// The session view's inline approvals: the pending decisions of the shown session, and the
/// decision keys scoped to it. Every verdict still goes through `decide(id:verdict:)`, so the
/// inbox's rules hold here unchanged: online only, never while settling, at most one verdict
/// per decision, and Approve only for a request whose full detail could be (and was) seen.
extension AppModel {
    /// The pending approvals of one session, oldest first. The search query never hides
    /// them: what the agent is blocked on is always on screen.
    public func sessionDecisions(for sessionId: String) -> [DecisionCardModel] {
        pendingCards.filter { $0.sessionId == sessionId }
    }

    /// The session whose approvals the decision keys act on: the one the Sessions area shows.
    var decisionSessionId: String? {
        guard selection.area == .sessions else { return nil }
        return selectedSession?.id
    }

    /// The card shown in front in the session view (its oldest), the only one with actions.
    var sessionFrontCard: DecisionCardModel? {
        decisionSessionId.flatMap { sessionDecisions(for: $0).first }
    }

    /// The front card, unless a reply in progress belongs to another card (it was decided
    /// elsewhere, or an older one arrived): a reply then never lands on a card it wasn't for.
    var sessionDecisionCard: DecisionCardModel? {
        guard let front = sessionFrontCard, !isReplying || selection.decisionId == front.id else { return nil }
        return front
    }

    /// The card the decision keys would act on before a rebuild, to tell whether a change
    /// from the host swapped it for another (see `settlesAfterHostChange(from:)`).
    var focusedDecisionId: UUID? {
        decisionSessionId == nil ? selectedCard?.id : sessionFrontCard?.id
    }

    /// Whether a host change removed or replaced the card the keys acted on while another is
    /// now in its place, so decision keys pause briefly.
    func settlesAfterHostChange(from focused: UUID?) -> Bool {
        guard let focused else { return false }
        guard decisionSessionId != nil else {
            return !cards.contains { $0.id == focused } && !cards.isEmpty
        }
        return sessionFrontCard.map { $0.id != focused } ?? false
    }

    /// `a`, `d` and `r` in the session view, on the session's front card only.
    func performOnSession(_ intent: KeyIntent) -> Bool {
        guard decidableCard != nil else { return false }
        switch intent {
        case .approve: approveSelected()
        case .deny: denySelected(message: nil)
        default: beginReply()
        }
        return true
    }
}
