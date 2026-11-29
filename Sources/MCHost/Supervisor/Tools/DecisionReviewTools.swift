import Foundation
import MCProtocol

/// The decision review proposal: a pending request put in front of the user. It holds no tools yet.
enum DecisionReviewTools {
    static let group = SupervisorToolGroup(name: "decisionReview", tools: [], guidance: "")
}
