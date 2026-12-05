import Foundation
import MCProtocol

/// A session's own worktree: made from the project's HEAD on a new `mc/…` branch when the
/// session starts; when it ends, removed if it holds no work, else kept until the user
/// removes it (never with `--force`, and the branch is only deleted when merged).
extension GitService {
    struct PendingWork: Equatable {
        let changed: Int
        let unmerged: Int
    }

    /// Creates the worktree and remembers it; returns its path.
    func createWorktree(sessionId: String, repoPath: String, title: String) async throws(GitServiceError) -> String {
        active.insert(sessionId)
        do {
            return try await makeWorktree(sessionId: sessionId, repoPath: repoPath, title: title)
        } catch {
            active.remove(sessionId)
            throw error
        }
    }

    private func makeWorktree(sessionId: String, repoPath: String, title: String) async throws(GitServiceError) -> String {
        let path: String
        do {
            path = try registry.preparePath(repoPath: repoPath, sessionId: sessionId)
        } catch {
            log("git: no place for the worktree of \(sessionId): \(error)")
            throw .refused("could not prepare the worktree folder")
        }
        let base = try await head(of: repoPath)
        let branch = BranchName.make(sessionId: sessionId, title: title)
        let added: ProcessResult
        do {
            added = try await writer.git(GitCommands.worktreeAdd(branch: branch, path: path, base: base), in: repoPath)
        } catch {
            log("git: worktree add failed for \(sessionId): \(error)")
            throw .refused("could not create the worktree")
        }
        guard added.status == 0 else {
            throw .refused("could not create the worktree: " + Self.problem(added.stderrText, fallback: "git failed"))
        }
        let record = WorktreeRecord(
            sessionId: sessionId, repoPath: repoPath, path: path, branch: branch, base: base,
            createdAt: clock(), ended: false
        )
        do {
            try registry.insert(record)
        } catch {
            log("git: could not remember the worktree of \(sessionId): \(error)")
            _ = await removeIfClean(record)
            throw .refused("could not record the worktree")
        }
        return path
    }

    private func head(of repoPath: String) async throws(GitServiceError) -> String {
        let result: ProcessResult
        do {
            result = try await reader.git(GitCommands.head, in: repoPath)
        } catch {
            log("git: reading HEAD of \(repoPath) failed: \(error)")
            throw .refused("could not read the project's HEAD")
        }
        let base = result.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.status == 0, CommitHash.isValid(base) else {
            throw .refused("the project has no commit to branch from")
        }
        return base
    }

    /// A session whose start failed: its fresh worktree and branch go again.
    func discardWorktree(of sessionId: String) async {
        active.remove(sessionId)
        guard let record = registry.record(for: sessionId) else { return }
        _ = await removeIfClean(record)
    }

    /// A session ended: its worktree goes if it holds nothing, else it is kept.
    func sessionEnded(_ sessionId: String) async {
        active.remove(sessionId)
        guard let record = registry.record(for: sessionId) else { return }
        await settle(record)
    }

    /// Settles every remembered worktree whose session is neither in `live` nor started by
    /// this run and still running (`active`): ones that ended
    /// while the host was away, and kept ones whose work has since been merged or discarded.
    func sweep(live: Set<String>) async {
        for record in registry.all where !live.contains(record.sessionId) && !active.contains(record.sessionId) {
            await settle(record)
        }
    }

    private func settle(_ record: WorktreeRecord) async {
        if let work = await pendingWork(record), work == PendingWork(changed: 0, unmerged: 0),
           case .success = await removeIfClean(record) {
            return
        }
        guard !record.ended else { return }
        do {
            try registry.markEnded(record.sessionId)
            log("git: kept the worktree of \(record.sessionId) at \(record.path): it holds work")
        } catch {
            log("git: could not mark the worktree of \(record.sessionId) as kept: \(error)")
        }
    }

    /// Uncommitted files in the worktree and commits on its branch the project's HEAD lacks;
    /// nil when either cannot be read (then nothing is removed).
    func pendingWork(_ record: WorktreeRecord) async -> PendingWork? {
        guard case .success(let summary) = await status(in: record.path),
              let result = try? await reader.git(GitCommands.unmergedCount(branch: record.branch), in: record.repoPath),
              result.status == 0, let unmerged = GitOutputParser.number(result.stdoutText)
        else { return nil }
        return PendingWork(changed: summary.changedFiles, unmerged: unmerged)
    }

    static let hiddenRefusal =
        "The worktree has files git was told not to watch (assume-unchanged or skip-worktree): check them, then remove it in a terminal."

    static let exportsRefusal =
        "The worktree holds exports that could not be moved to the project's .octopod/exports: move them, then remove it."

    /// The worktree's exports moved to the project (`SessionExport.rescue`), then
    /// `git worktree remove` (git refuses if anything changed since), then the branch with
    /// `-d` (git refuses unless merged), then the record. Returns the outcome for the user.
    func removeIfClean(_ record: WorktreeRecord) async -> Result<String, GitServiceError> {
        guard FileManager.default.fileExists(atPath: record.path) else {
            forget(record)
            return .success("The worktree was already gone; branch \(record.branch) is kept.")
        }
        // git itself would not see an edit in a file marked assume-unchanged or skip-worktree.
        guard await reader.hidesNothing(in: record.path) else {
            log("git: kept the worktree of \(record.sessionId): its index hides files from git")
            return .failure(.refused(Self.hiddenRefusal))
        }
        // git would delete them with the worktree: they go to the project first.
        guard let moved = SessionExport.rescue(from: record.path, into: record.repoPath) else {
            log("git: kept the worktree of \(record.sessionId): its exports could not be moved to the project")
            return .failure(.refused(Self.exportsRefusal))
        }
        if moved > 0 { log("git: moved \(moved) exports of \(record.sessionId) to the project's .octopod/exports") }
        let removed: ProcessResult
        do {
            removed = try await writer.git(
                GitCommands.worktreeRemove(path: record.path), in: record.repoPath, touching: [record.path])
        } catch {
            log("git: worktree remove failed for \(record.sessionId): \(error)")
            return .failure(.refused("Git could not be run."))
        }
        guard removed.status == 0 else {
            log("git: kept the worktree of \(record.sessionId): \(GitOutputParser.lastLine(removed.stderrText))")
            let dirty = removed.stderrText.contains("contains modified or untracked files")
            return .failure(.refused(dirty
                ? "The worktree has uncommitted changes: commit or discard them in it first."
                : Self.problem(removed.stderrText, fallback: "git worktree remove failed.")))
        }
        let deleted = (try? await writer.git(GitCommands.deleteMergedBranch(record.branch), in: record.repoPath))?.status == 0
        forget(record)
        log("git: removed the worktree of \(record.sessionId)" + (deleted ? " and its merged branch" : ""))
        return .success(deleted
            ? "Removed the worktree and its merged branch \(record.branch)."
            : "Removed the worktree; branch \(record.branch) is kept.")
    }

    /// Test hook: as after a restart, `sessionId` is no longer one this run started.
    func forgetStarted(_ sessionId: String) {
        active.remove(sessionId)
    }

    private func forget(_ record: WorktreeRecord) {
        do {
            try registry.remove(record.sessionId)
        } catch {
            log("git: could not forget the worktree of \(record.sessionId): \(error)")
        }
    }
}
