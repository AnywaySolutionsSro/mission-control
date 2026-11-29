import Foundation
import MCProtocol

/// The supervisor's own records: a decision, the ideas, the summary and the budget. It holds no tools yet.
enum SelfReadTools {
    static let group = SupervisorToolGroup(name: "self", tools: [], guidance: "")
}
