import Foundation

/// The git reads behind the supervisor's git tools: history, one commit, a branch against
/// its base, branches and worktrees of one project.
///
/// Every read is a `SupervisorGitRequest` given to the facade (`SupervisorGitReading`); this
/// type starts no process of its own. So what the facade guarantees holds here: only commits,
/// trees and refs are read, never uncommitted work, and no program of the repository runs.
///
/// On top of that:
/// - a revision named by the caller must pass `GitRef.parse`, and a path `checked(path:)`,
///   before anything is asked of git;
/// - a whole commit or a whole diff gives file names and line counts only. File content is
///   shown for one path at a time, and only when the patch git printed is of exactly that
///   file (`patch`), so a folder or a pattern never shows the files under it;
/// - every output is cleaned (`SupervisorText`) and cut to a fixed size.
struct SupervisorGit: Sendable {
    static let maxCommits = 50
    static let defaultCommits = 20
    static let maxSkip = 1_000
    static let maxStatFiles = 200
    static let maxListBytes = 8 << 10
    static let maxPatchBytes = 24 << 10
    static let maxMessageBytes = 4 << 10
    static let maxBranches = 60
    static let maxWorktrees = 40
    /// Commits of `base..HEAD` read to find where HEAD left its base.
    static let maxBaseCommits = 500

    static let unreadable = "refused: git printed something that could not be read"
    static let notOneFile = "refused: that path is not one file changed there"

    enum Failure: Error, Equatable {
        case badRef
        case badPath
        case sensitivePath
        /// A diff without a base would be the working tree, which is never read.
        case uncommitted
        /// A fixed reason of this type or of the facade; never text git printed.
        case unavailable(String)

        var message: String {
            switch self {
            case .badRef: "refused: not a branch, tag or commit name"
            case .badPath: "refused: not a path of one file in the project"
            case .sensitivePath: "refused: the path may hold secrets"
            case .uncommitted: "refused: uncommitted work is not readable; name a base branch, tag or commit"
            case .unavailable(let reason): reason
            }
        }
    }

    let git: any SupervisorGitReading
    /// The project's folder.
    let root: URL

    // MARK: - Reads

    /// Commits of `ref` (default `HEAD`), newest first, one per line: short id, date, author
    /// and subject. With `since`, only those `since` lacks; with `path`, only those touching it.
    func log(ref: String?, since: String?, path: String?, limit: Int?, skip: Int?) async -> Result<String, Failure> {
        await attempt { () async throws(Failure) -> String in
            let ref = try Self.checked(ref: ref ?? "HEAD")
            let since = try since.map { text throws(Failure) in try Self.checked(ref: text) }
            let path = try Self.checked(path: path)
            let skip = min(max(skip ?? 0, 0), Self.maxSkip)
            let wanted = limit ?? 0
            let limit = wanted < 1 ? Self.defaultCommits : min(wanted, Self.maxCommits)
            let raw = try await read(Self.logRequest(ref: ref, since: since, path: path, limit: limit, skip: skip))
            return Self.logText(raw, skip: skip)
        }
    }

    /// One commit: its id, author, date, message and the files it touched with their line
    /// counts. With `path`, the commit's patch of that one file instead.
    func show(commit: String, path: String?) async -> Result<String, Failure> {
        await attempt { () async throws(Failure) -> String in
            let commit = try Self.checked(ref: commit)
            let path = try Self.checked(path: path)
            let raw = try await read(Self.showRequest(commit: commit, path: path))
            guard let path else { return try Self.commitText(raw) }
            return try Self.patch(raw, of: path)
        }
    }

    /// What `HEAD` changed since it left `base`: file names and line counts, or with `path`
    /// the patch of that one file. The comparison starts at the one commit where HEAD's own
    /// commits leave `base`'s history; when there is no single such commit, `base` itself is
    /// compared and the output says so. Uncommitted work is never read: no base, no diff.
    func diff(base: String?, path: String?) async -> Result<String, Failure> {
        await attempt { () async throws(Failure) -> String in
            guard let given = base else { throw .uncommitted }
            let base = try Self.checked(ref: given)
            let path = try Self.checked(path: path)
            let ahead = Self.commits(try await read(Self.aheadRequest(base: base)))
            guard !ahead.isEmpty else { return "(no changes: HEAD has no commit that \(base) lacks)" }
            let fork = Self.forkPoint(ahead)
            let raw = try await read(Self.diffRequest(from: fork ?? base, path: path))
            let note = fork.map { "changes on HEAD since it left \(base) (at \($0.prefix(12)))" } ?? Self.directNote(base)
            guard let path else { return note + "\n" + Self.cut(Self.statLines(raw).joined(separator: "\n"), maxBytes: Self.maxListBytes) }
            return note + "\n" + (try Self.patch(raw, of: path))
        }
    }

    /// Local branches, newest commit first: name, upstream with ahead and behind, date, subject.
    func branches() async -> Result<String, Failure> {
        await attempt { () async throws(Failure) -> String in
            Self.branchesText(try await read(Self.branchesRequest))
        }
    }

    /// The worktrees that have a branch checked out: path (`home` shown as `~`), branch,
    /// head, and the session whose id names the folder (`owners`: session id to its name).
    /// A worktree on a detached HEAD is not listed.
    func worktrees(home: String, owners: [String: String] = [:]) async -> Result<String, Failure> {
        await attempt { () async throws(Failure) -> String in
            Self.worktreesText(try await read(Self.worktreesRequest), home: home, owners: owners)
        }
    }

    // MARK: - Requests

    static let logFormat = "%h%x1f%as%x1f%an%x1f%s"
    static let commitFormat = "%H%x1f%aI%x1f%an%x1f%B%x1e"
    static let branchFormat =
        "%(refname:short)%1f%(upstream:short)%1f%(upstream:track)%1f%(committerdate:short)%1f%(committerdate:unix)%1f%(subject)"
    static let worktreeFormat = "%(refname:short)%1f%(objectname:short)%1f%(worktreepath)"

    /// `limit` commits after the first `skip`: the facade has no `--skip`, so `skip` more are
    /// asked for and dropped from the output.
    static func logRequest(ref: String, since: String?, path: String?, limit: Int, skip: Int) -> SupervisorGitRequest {
        SupervisorGitRequest(
            subcommand: .log, options: [.noColor, .maxCount(limit + skip), .format(logFormat)],
            revisions: [since.map { "\($0)..\(ref)" } ?? ref], paths: path.map { [$0] } ?? [])
    }

    static func showRequest(commit: String, path: String?) -> SupervisorGitRequest {
        guard let path else {
            return SupervisorGitRequest(subcommand: .show, options: [.noColor, .numstat, .format(commitFormat)], revisions: [commit])
        }
        return SupervisorGitRequest(subcommand: .show, options: [.noColor, .format("%h")], revisions: [commit], paths: [path])
    }

    /// The commits HEAD has and `base` lacks, each with its parents.
    static func aheadRequest(base: String) -> SupervisorGitRequest {
        SupervisorGitRequest(
            subcommand: .log, options: [.noColor, .maxCount(maxBaseCommits), .format("%H%x1f%P")], revisions: ["\(base)..HEAD"])
    }

    static func diffRequest(from: String, path: String?) -> SupervisorGitRequest {
        guard let path else {
            return SupervisorGitRequest(subcommand: .diff, options: [.noColor, .numstat], revisions: [from, "HEAD"])
        }
        return SupervisorGitRequest(subcommand: .diff, options: [.noColor], revisions: [from, "HEAD"], paths: [path])
    }

    static let branchesRequest = SupervisorGitRequest(subcommand: .forEachRef, options: [.format(branchFormat)], revisions: ["refs/heads"])
    static let worktreesRequest = SupervisorGitRequest(
        subcommand: .forEachRef, options: [.format(worktreeFormat)], revisions: ["refs/heads"])

    // MARK: - Checks

    static func checked(ref: String) throws(Failure) -> String {
        guard let ref = GitRef.parse(ref) else { throw .badRef }
        return ref
    }

    /// A relative path of one file: valid for the review reader, one line of at most 1 KiB,
    /// not an option, not pathspec magic (a leading `:`) and no pattern (`*`, `?`, `[`, `\`),
    /// so git takes it literally. A name that may hold secrets is refused at any revision.
    static func checked(path: String?) throws(Failure) -> String? {
        guard let path else { return nil }
        let pattern: Set<Character> = ["*", "?", "[", "\\"]
        guard ReviewFileReader.isValid(path), SupervisorGitRequest.isPlain(path), SupervisorGitRequest.staysInside(path),
              !path.contains(where: pattern.contains)
        else { throw .badPath }
        guard !ReviewFileReader.isSensitive(path) else { throw .sensitivePath }
        return path
    }

    // MARK: - Running

    private func read(_ request: SupervisorGitRequest) async throws(Failure) -> String {
        switch await git.read(request, in: root) {
        case .success(let text): return text
        case .failure(let refusal): throw .unavailable(refusal.reason)
        }
    }

    private func attempt(_ body: () async throws(Failure) -> String) async -> Result<String, Failure> {
        do {
            return .success(try await body())
        } catch {
            return .failure(error)
        }
    }
}
