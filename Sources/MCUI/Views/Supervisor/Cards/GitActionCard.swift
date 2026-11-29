import MCProtocol
import SwiftUI

/// A git action the supervisor proposes: the action's name and its target, never a command
/// (spec §8.2). Inert in this build: the facts and "Open this in a newer Octopod".
struct GitActionCard: View {
    let model: AppModel
    let proposal: GitActionProposalModel

    var body: some View {
        ActionCardFrame {
            HStack(spacing: Metrics.xs + 2) {
                Chip(text: "Proposed git action", tone: .accent, symbol: "arrow.triangle.branch")
                CardFact(text: Self.actionLabel(proposal.action))
            }
            CardFact(text: Self.targetLabel(proposal.target, in: model))
            InertCardLine()
        }
    }

    static func actionLabel(_ action: GitAction) -> String {
        switch action {
        case .push: "push"
        case .createDraftPR: "draft pull request"
        case .removeWorktree: "remove worktree"
        }
    }

    /// "Project: <name>" or "Session: <name>" ("session ended" once the client no longer lists it).
    static func targetLabel(_ target: GitTarget, in model: AppModel) -> String {
        switch target {
        case .project(let path):
            "Project: " + CardText.projectName(path)
        case .session(let id):
            "Session: " + (ActionCardFacts.session(id, in: model)?.name ?? "session ended")
        }
    }
}
