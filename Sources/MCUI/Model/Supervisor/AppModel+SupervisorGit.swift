import Foundation
import MCProtocol

/// A git action the supervisor proposed (spec §8.2). The card's click does what the Git
/// panel's own buttons do: it opens the Git sheet and asks the host for a preview. Only the
/// confirmation sheet (`GitConfirmSheet`), which shows the host's exact command, directory
/// and destination, sends `confirmGitAction`. Nothing here ever sends it.
extension AppModel {
    /// "Review and confirm…" on a git action card. Re-checks the live proposal on the open
    /// project page (`canReviewGitAction`) before anything is sent. While a Git sheet or a
    /// confirmation is open, a second click asks for nothing: one preview at a time.
    public func reviewProposedGitAction(messageId: UUID) {
        guard git.sheet == nil, git.preview == nil, let page = projectPage,
              let proposal = page.thread.first(where: { $0.id == messageId })?.actions.gitAction,
              canReviewGitAction(proposal) else { return }
        // A kept worktree is listed on the project's own panel; the rest have a panel of their own.
        git.sheet = GitSheet(target: proposal.action == .removeWorktree ? .project(path: page.projectPath) : proposal.target)
        git.requestPreview(proposal.action, for: proposal.target)
    }

    /// Connected, on the proposal's project page, and its target still there: the project
    /// itself, a session of it the client lists and the host has not reported gone, or a
    /// worktree the project's last git state says is kept. A kept worktree's session has
    /// ended, so being gone does not matter there (its preview is never held back).
    func canReviewGitAction(_ proposal: GitActionProposalModel) -> Bool {
        guard connection == .connected, let page = projectPage else { return false }
        switch proposal.target {
        case .project(let path):
            return path == page.projectPath
        case .session(let id) where proposal.action == .removeWorktree:
            return keptWorktree(id, of: page.projectPath) != nil
        case .session(let id):
            return !isGone(id) && projectPageSessions.contains { $0.id == id }
        }
    }

    /// The kept worktree of session `id`, as the project's last git state lists it.
    func keptWorktree(_ id: String, of projectPath: String) -> KeptWorktree? {
        git.info[.project(path: projectPath)]?.keptWorktrees.first { $0.sessionId == id }
    }
}
