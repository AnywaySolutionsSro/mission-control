import Foundation
import MCProtocol

/// The writing actions, in two steps: a preview says exactly what will run and where it
/// publishes, and issues a single-use token; only a confirmation with that token, before
/// it expires and while everything previewed still holds, runs it. A push or pull request
/// is bound to the branch, to the commit HEAD was at and to the destination: a commit
/// added after the preview, or a remote pointed elsewhere, refuses the confirmation.
/// Nothing here forces, merges, deletes unmerged work or publishes a default branch.
extension GitService {
    /// Where a target lives, as the engine resolved it.
    struct Place: Equatable, Sendable {
        let directory: String
        /// The session's worktree, when the target is a session that has (or had) one.
        let worktree: WorktreeRecord?
        /// False when the session ended (its kept worktree may then be removed).
        let isLive: Bool
    }

    /// What a publishing action is bound to.
    struct Publication: Equatable, Sendable {
        /// HEAD, a full hash.
        let head: String
        /// The push URL as git resolved it, or the GitHub repository (`owner/name`).
        let destination: String
        /// `destination` in words for the user, without credentials.
        let shown: String
    }

    static let defaultBranchRefusal =
        "This is the default branch, which the app never publishes to: work on a branch (or start the session in a worktree)."
    static let noCommitRefusal = "This checkout has no commit to publish."
    static let pushURLRefusal = "origin has no push address the app will use (https, ssh or a local path)."
    static let noUpstreamNote = "Its upstream could not be set: origin is not set up to fetch this branch."
    static let severalURLsRefusal = "origin has more than one push address: the app pushes to exactly one."
    static let repositoryRefusal = "gh could not name the repository the pull request would go to."
    static let movedRefusal = "New commits were made since the preview: preview it again."
    static let destinationRefusal = "The destination changed since the preview: preview it again."

    func preview(_ action: GitAction, target: GitTarget, place: Place) async -> Result<GitActionPreview, GitServiceError> {
        let pending: PendingGitAction
        switch await plan(action, target: target, place: place) {
        case .success(let planned): pending = planned
        case .failure(let error): return .failure(error)
        }
        let token = confirmations.issue(pending)
        return .success(GitActionPreview(
            token: token, action: action, target: target, directory: pending.directory,
            command: pending.command, expiresAt: pending.expiresAt, destination: pending.shownDestination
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
        do {
            let branch = try await publishableBranch(in: place.directory)
            let publication = try await publication(action, in: place.directory)
            return .success(PendingGitAction(
                action: action, target: target, directory: place.directory, branch: branch,
                command: Self.command(action, branch: branch, publication), expiresAt: expires,
                head: publication.head, destination: publication.destination, shownDestination: publication.shown
            ))
        } catch {
            return .failure(error)
        }
    }

    /// What runs, with the tool's name first.
    static func command(_ action: GitAction, branch: String, _ publication: Publication) -> [String] {
        action == .push
            ? ["git"] + GitCommands.shownPush(destination: publication.shown, branch: branch, commit: publication.head)
            : ["gh"] + GitCommands.ghCreateDraft(repository: publication.destination, branch: branch)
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

    /// `currentBranch`, refused when it is the repository's default branch.
    private func publishableBranch(in directory: String) async throws(GitServiceError) -> String {
        let branch = try await currentBranch(in: directory).get()
        guard !(await isDefaultBranch(branch, in: directory)) else { throw .refused(Self.defaultBranchRefusal) }
        return branch
    }

    /// `main` and `master` always, and whatever `origin` names as its default.
    func isDefaultBranch(_ branch: String, in directory: String) async -> Bool {
        if BranchName.protected.contains(branch) { return true }
        return await read(GitCommands.defaultBranch, in: directory) == "origin/" + branch
    }

    /// HEAD and the place `action` would publish to, read now.
    func publication(_ action: GitAction, in directory: String) async throws(GitServiceError) -> Publication {
        guard let head = await read(GitCommands.head, in: directory), CommitHash.isValid(head) else {
            throw .refused(Self.noCommitRefusal)
        }
        if action == .push {
            let listed = await read(GitCommands.pushURL, in: directory) ?? ""
            // Several addresses: git would send to all of them, and the preview shows one.
            guard !listed.contains(where: \.isNewline) else { throw .refused(Self.severalURLsRefusal) }
            guard let url = PushDestination.single(listed) else { throw .refused(Self.pushURLRefusal) }
            return Publication(head: head, destination: url, shown: PushDestination.display(url))
        }
        guard let result = try? await reader.gh(GitCommands.ghRepository, in: directory), result.status == 0,
              let repository = GitHubParser.repository(result.stdout)
        else { throw .refused(Self.repositoryRefusal) }
        return Publication(head: head, destination: repository.name, shown: repository.shown)
    }

    /// The trimmed output of a git read, or nil when it failed.
    private func read(_ args: [String], in directory: String) async -> String? {
        guard let result = try? await reader.git(args, in: directory), result.status == 0 else { return nil }
        return result.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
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

    /// Removes the kept worktree, only when it is still the one the preview showed: same
    /// project, and the same command (so the same worktree path).
    private func removeKept(_ pending: PendingGitAction, place: Place) async -> Result<GitActionResult, GitServiceError> {
        guard let record = place.worktree, !place.isLive, record.repoPath == pending.directory,
              ["git"] + GitCommands.worktreeRemove(path: record.path) == pending.command else {
            return .failure(.refused("The worktree is in use again or already gone."))
        }
        switch await removeIfClean(record) {
        case .success(let message): return .success(result(pending, succeeded: true, message: message, url: nil))
        case .failure(.refused(let message)): return .success(result(pending, succeeded: false, message: message, url: nil))
        }
    }

    /// The previewed branch, commit and destination, checked again; the first that moved
    /// refuses the action.
    private func stillAsPreviewed(_ pending: PendingGitAction) async throws(GitServiceError) -> (branch: String, Publication) {
        guard let branch = try? await publishableBranch(in: pending.directory), branch == pending.branch else {
            throw .refused("The branch changed since the preview: preview it again.")
        }
        let now = try await publication(pending.action, in: pending.directory)
        guard now.head == pending.head else { throw .refused(Self.movedRefusal) }
        guard now.destination == pending.destination else { throw .refused(Self.destinationRefusal) }
        return (branch, now)
    }

    private func run(_ pending: PendingGitAction) async -> Result<GitActionResult, GitServiceError> {
        let branch: String
        let publication: Publication
        do {
            (branch, publication) = try await stillAsPreviewed(pending)
        } catch {
            return .failure(error)
        }
        let ran: ProcessResult
        do {
            ran = pending.action == .push
                ? try await writer.push(
                    commit: publication.head, branch: branch, to: publication.destination, from: pending.directory,
                    scratch: pushScratch)
                : try await writer.gh(
                    GitCommands.ghCreateDraft(repository: publication.destination, branch: branch), in: pending.directory)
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
            // The push went to origin's address, not through its name: note what origin now
            // has, and let the branch follow it.
            _ = try? await writer.git(GitCommands.trackPushed(branch: branch, commit: publication.head), in: pending.directory)
            // git refuses an upstream that origin's fetch settings do not cover (a
            // single-branch clone): the push stands, and the user is told.
            let follows = (try? await writer.git(GitCommands.setUpstream(branch: branch), in: pending.directory))?.status == 0
            let message = "Pushed \(branch) to origin." + (follows ? "" : " " + Self.noUpstreamNote)
            return .success(result(pending, succeeded: true, message: message, url: nil))
        }
        return .success(result(
            pending, succeeded: true, message: "Draft pull request created.", url: GitHubParser.createdURL(ran.stdoutText)))
    }

    private func result(_ pending: PendingGitAction, succeeded: Bool, message: String, url: String?) -> GitActionResult {
        GitActionResult(action: pending.action, target: pending.target, succeeded: succeeded, message: message, url: url)
    }
}
