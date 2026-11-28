import Foundation
import MCProtocol

/// The writing actions, in two steps: a preview says exactly what will run and issues a
/// single-use token; only a confirmation with that token, before it expires and while the
/// checkout is still on the previewed branch, runs it. Nothing here forces, merges or
/// deletes unmerged work.
extension GitService {
    /// Where a target lives, as the engine resolved it.
    struct Place: Equatable, Sendable {
        let directory: String
        /// The session's worktree, when the target is a session that has (or had) one.
        let worktree: WorktreeRecord?
        /// False when the session ended (its kept worktree may then be removed).
        let isLive: Bool
    }

    func preview(_ action: GitAction, target: GitTarget, place: Place) async -> Result<GitActionPreview, GitServiceError> {
        let pending: PendingGitAction
        switch await plan(action, target: target, place: place) {
        case .success(let planned): pending = planned
        case .failure(let error): return .failure(error)
        }
        let token = confirmations.issue(pending)
        return .success(GitActionPreview(
            token: token, action: action, target: target, directory: pending.directory,
            command: pending.command, expiresAt: pending.expiresAt
        ))
    }

    private func plan(_ action: GitAction, target: GitTarget, place: Place) async -> Result<PendingGitAction, GitServiceError> {
        let expires = clock().addingTimeInterval(GitConfirmations.lifetime)
        if action == .removeWorktree {
            guard let record = place.worktree else { return .failure(.refused("This session has no worktree.")) }
            guard !place.isLive else { return .failure(.refused("End the session before removing its worktree.")) }
            return .success(PendingGitAction(
                action: action, target: target, directory: record.repoPath, branch: nil,
                command: ["git"] + GitCommands.worktreeRemove(path: record.path), expiresAt: expires
            ))
        }
        if action == .createDraftPR, reader.tools.gh == nil {
            return .failure(.refused("GitHub's gh is not installed on the host."))
        }
        let branch: String
        switch await currentBranch(in: place.directory) {
        case .success(let name): branch = name
        case .failure(let error): return .failure(error)
        }
        let command = action == .push ? ["git"] + GitCommands.push(branch: branch) : ["gh"] + GitCommands.ghCreateDraft
        return .success(PendingGitAction(
            action: action, target: target, directory: place.directory, branch: branch, command: command, expiresAt: expires
        ))
    }

    /// The branch checked out in `directory`, when it is one the host will act on.
    private func currentBranch(in directory: String) async -> Result<String, GitServiceError> {
        switch await status(in: directory) {
        case .failure(let error):
            return .failure(error)
        case .success(let summary):
            guard let branch = summary.rawBranch else { return .failure(.refused("HEAD is detached: check out a branch first.")) }
            guard BranchName.isSafe(branch) else { return .failure(.refused("This branch name is not one the app will push.")) }
            return .success(branch)
        }
    }

    /// Spends `token`: the previewed action, if the token is valid now.
    func redeem(_ token: UUID) -> Result<PendingGitAction, GitServiceError> {
        guard let pending = confirmations.redeem(token, now: clock()) else {
            return .failure(.refused("This confirmation expired or was already used: preview it again."))
        }
        return .success(pending)
    }

    /// Runs a redeemed action once. `place` is its target resolved again now.
    func execute(_ pending: PendingGitAction, place: Place?) async -> Result<GitActionResult, GitServiceError> {
        guard let place else { return .failure(.refused("The session or project is gone.")) }
        switch pending.action {
        case .removeWorktree:
            return await removeKept(pending, place: place)
        case .push, .createDraftPR:
            guard place.directory == pending.directory else {
                return .failure(.refused("The checkout changed since the preview: preview it again."))
            }
            return await run(pending)
        }
    }

    private func removeKept(_ pending: PendingGitAction, place: Place) async -> Result<GitActionResult, GitServiceError> {
        guard let record = place.worktree, !place.isLive, record.repoPath == pending.directory else {
            return .failure(.refused("The worktree is in use again or already gone."))
        }
        switch await removeIfClean(record) {
        case .success(let message): return .success(result(pending, succeeded: true, message: message, url: nil))
        case .failure(.refused(let message)): return .success(result(pending, succeeded: false, message: message, url: nil))
        }
    }

    private func run(_ pending: PendingGitAction) async -> Result<GitActionResult, GitServiceError> {
        guard case .success(let branch) = await currentBranch(in: pending.directory), branch == pending.branch else {
            return .failure(.refused("The branch changed since the preview: preview it again."))
        }
        let ran: ProcessResult
        do {
            ran = pending.action == .push
                ? try await writer.git(GitCommands.push(branch: branch), in: pending.directory)
                : try await writer.gh(GitCommands.ghCreateDraft, in: pending.directory)
        } catch {
            log("git: \(pending.action.rawValue) failed to run in \(pending.directory): \(error)")
            return .success(result(pending, succeeded: false, message: "The command could not be run.", url: nil))
        }
        log("git: \(pending.action.rawValue) of \(branch) in \(pending.directory) exited \(ran.status)")
        guard ran.status == 0 else {
            return .success(result(
                pending, succeeded: false, message: Self.problem(ran.stderrText, fallback: "The command failed."), url: nil))
        }
        if pending.action == .push {
            return .success(result(pending, succeeded: true, message: "Pushed \(branch) to origin.", url: nil))
        }
        return .success(result(
            pending, succeeded: true, message: "Draft pull request created.", url: GitHubParser.createdURL(ran.stdoutText)))
    }

    private func result(_ pending: PendingGitAction, succeeded: Bool, message: String, url: String?) -> GitActionResult {
        GitActionResult(action: pending.action, target: pending.target, succeeded: succeeded, message: message, url: url)
    }
}
