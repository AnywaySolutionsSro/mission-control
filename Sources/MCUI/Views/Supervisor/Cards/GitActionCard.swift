import MCProtocol
import SwiftUI

/// A git action the supervisor proposes: the action's name, the branch the client last read
/// for its target, and the target. Never a command (spec §8.2). "Review and confirm…" opens
/// the Git sheet and asks the host for a preview; the confirmation sheet then shows exactly
/// what will run, and only its Run sends the host's token.
struct GitActionCard: View {
    let model: AppModel
    let messageId: UUID
    let proposal: GitActionProposalModel

    var body: some View {
        ActionCardFrame {
            HStack(spacing: Metrics.xs + 2) {
                Chip(text: "Proposed git action", tone: .accent, symbol: "arrow.triangle.branch")
                CardFact(text: Self.headline(proposal, in: model))
            }
            CardFact(text: Self.targetLabel(proposal, in: model))
            Button(action: review) {
                PillLabel(title: "Review and confirm…", symbol: "eye", key: nil)
            }
            .buttonStyle(PillStyle(kind: .primary))
            .fixedSize()
            .disabled(!model.canReviewGitAction(proposal))
            .help("Shows the exact command first; nothing runs until you click Run there")
        }
    }

    func review() {
        model.reviewProposedGitAction(messageId: messageId)
    }

    static func actionLabel(_ action: GitAction) -> String {
        switch action {
        case .push: "push"
        case .createDraftPR: "draft pull request"
        case .removeWorktree: "remove worktree"
        }
    }

    /// "push · branch main": the action, with the branch while the client knows it.
    static func headline(_ proposal: GitActionProposalModel, in model: AppModel) -> String {
        let label = actionLabel(proposal.action)
        guard let branch = branch(proposal, in: model) else { return label }
        return label + " · branch " + CardText.plain(branch, maxLength: AppModel.Limits.name)
    }

    /// The branch of the target as the client last read it: a kept worktree's from the
    /// project's git state, else the target's own.
    private static func branch(_ proposal: GitActionProposalModel, in model: AppModel) -> String? {
        switch (proposal.action, proposal.target) {
        case (.removeWorktree, .session(let id)):
            model.projectPage.flatMap { model.keptWorktree(id, of: $0.projectPath) }?.branch
        default:
            model.git.info[proposal.target]?.branch
        }
    }

    /// The target; for a worktree removal, that it is an ended session's kept worktree, with
    /// its changed files and unmerged commits while the project's git state lists it.
    static func targetLabel(_ proposal: GitActionProposalModel, in model: AppModel) -> String {
        guard proposal.action == .removeWorktree, case .session(let id) = proposal.target else {
            return targetLabel(proposal.target, in: model)
        }
        let label = "Kept worktree of an ended session"
        guard let kept = model.projectPage.flatMap({ model.keptWorktree(id, of: $0.projectPath) }) else { return label }
        return label + " · " + GitStyle.changedLine(kept.changedFiles) + " · \(kept.unmergedCommits) unmerged"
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
