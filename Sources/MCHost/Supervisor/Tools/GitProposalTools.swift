import Foundation
import MCProtocol

/// The git action proposal (push, draft pull request, worktree removal). It holds no tools yet.
enum GitProposalTools {
    static let group = SupervisorToolGroup(name: "gitProposal", tools: [], guidance: "")
}
