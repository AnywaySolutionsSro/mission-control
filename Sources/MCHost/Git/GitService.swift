import Foundation
import MCProtocol

public enum GitServiceError: Error, Equatable, Sendable {
    /// Said to the client as is.
    case refused(String)
}

/// Git for the host: session worktrees, the Git panel's facts and the guarded writing
/// actions. Every call is an argument array (`GitRunner`); reads and writes have their own
/// deadline and output cap.
public actor GitService {
    public static let readTimeout: Duration = .seconds(15)
    public static let writeTimeout: Duration = .seconds(120)
    public static let outputLimit = 1 << 20
    /// For the listing of a whole index (`GitRunner.hidesNothing`): a million long paths.
    public static let listingLimit = 256 << 20
    /// Kept worktrees listed on a project's panel.
    static let maxKept = 20

    let reader: GitRunner
    let writer: GitRunner
    nonisolated let registry: WorktreeRegistry
    /// Where the empty git directory of each push is made, and removed again.
    let pushScratch: URL
    let clock: @Sendable () -> Date
    let log: @Sendable (String) -> Void
    var confirmations = GitConfirmations()
    /// Sessions whose worktree this run made and that have not ended: a sweep never touches
    /// them, even when it read the live sessions before they were stored.
    var active: Set<String> = []

    public init(
        hostRoot: URL,
        tools: GitTools,
        reader: (any ProcessRunning)? = nil,
        writer: (any ProcessRunning)? = nil,
        clock: @escaping @Sendable () -> Date = { Date() },
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        let read = reader ?? SystemProcessRunner(timeout: Self.readTimeout, outputLimit: Self.outputLimit)
        let write = writer ?? SystemProcessRunner(timeout: Self.writeTimeout, outputLimit: Self.outputLimit)
        let listing = reader ?? SystemProcessRunner(timeout: Self.readTimeout, outputLimit: Self.listingLimit)
        self.reader = GitRunner(runner: read, tools: tools, listing: listing)
        self.writer = GitRunner(runner: write, tools: tools, listing: listing)
        registry = WorktreeRegistry(hostRoot: hostRoot)
        pushScratch = hostRoot.appendingPathComponent("git-push")
        self.clock = clock
        self.log = log
    }

    /// The directory a session works in when it has a worktree.
    public nonisolated func worktreePath(of sessionId: String) -> String? {
        registry.record(for: sessionId)?.path
    }

    // MARK: Reading

    /// `git status` of `directory`, or why it could not be read.
    func status(in directory: String) async -> Result<GitStatusSummary, GitServiceError> {
        do {
            let result = try await reader.git(GitCommands.status, in: directory)
            guard result.status == 0 else {
                return .failure(.refused(Self.problem(result.stderrText, fallback: "Not a git checkout.")))
            }
            return .success(GitOutputParser.status(result.stdoutText))
        } catch {
            log("git: status failed in \(directory): \(error)")
            return .failure(.refused("Git could not be run."))
        }
    }

    /// The panel's facts for `target`, read in `directory`. `keptFor` lists the kept
    /// worktrees of that project.
    func info(target: GitTarget, directory: String, worktreePath: String?, keptFor repo: String?) async -> GitInfo {
        let summary: GitStatusSummary
        switch await status(in: directory) {
        case .success(let read): summary = read
        case .failure(.refused(let problem)):
            return GitInfo(
                target: target, branch: nil, headSha: nil, upstream: nil, ahead: 0, behind: 0, changedFiles: 0,
                commits: [], pullRequest: nil, checks: [], github: .unknown, githubProblem: nil,
                worktreePath: worktreePath, keptWorktrees: [], problem: problem, refreshedAt: clock()
            )
        }
        let commits = await commits(in: directory)
        let github = await gitHub(branch: summary.rawBranch, in: directory)
        return GitInfo(
            target: target, branch: summary.branch, headSha: summary.headSha, upstream: summary.upstream,
            ahead: summary.ahead, behind: summary.behind, changedFiles: summary.changedFiles, commits: commits,
            pullRequest: github.pullRequest?.info, checks: github.pullRequest?.checks ?? [],
            github: github.access, githubProblem: github.problem, worktreePath: worktreePath,
            keptWorktrees: await kept(for: repo), problem: nil, refreshedAt: clock()
        )
    }

    private func commits(in directory: String) async -> [GitCommit] {
        // A repository without commits has no log: that is not a problem worth showing.
        guard let result = try? await reader.git(GitCommands.log, in: directory), result.status == 0 else { return [] }
        return GitOutputParser.commits(result.stdoutText)
    }

    struct GitHubFacts: Equatable {
        var access: GitHubAccess
        var problem: String?
        var pullRequest: GitHubParser.PullRequest?
    }

    /// The branch's pull request through the host's own `gh` login, when there is one.
    func gitHub(branch: String?, in directory: String) async -> GitHubFacts {
        guard reader.tools.gh != nil else { return GitHubFacts(access: .notInstalled) }
        do {
            guard try await reader.gh(GitCommands.ghAuthStatus, in: directory).status == 0 else {
                return GitHubFacts(access: .signedOut)
            }
            guard let branch, BranchName.isSafe(branch) else { return GitHubFacts(access: .available) }
            let result = try await reader.gh(GitCommands.ghPullRequest(branch: branch), in: directory)
            if result.status == 0 {
                guard let pullRequest = GitHubParser.pullRequest(result.stdout) else {
                    return GitHubFacts(access: .failed, problem: "GitHub sent a pull request this app cannot read.")
                }
                return GitHubFacts(access: .available, pullRequest: pullRequest)
            }
            if result.stderrText.contains("no pull requests found") {
                return GitHubFacts(access: .available)
            }
            return GitHubFacts(access: .failed, problem: Self.problem(result.stderrText, fallback: "gh failed."))
        } catch {
            log("git: gh failed in \(directory): \(error)")
            return GitHubFacts(access: .failed, problem: "gh could not be run.")
        }
    }

    /// The project's kept worktrees with what each still holds.
    private func kept(for repo: String?) async -> [KeptWorktree] {
        guard let repo else { return [] }
        var list: [KeptWorktree] = []
        for record in registry.all.filter({ $0.repoPath == repo && $0.ended }).prefix(Self.maxKept) {
            let work = await pendingWork(record)
            list.append(KeptWorktree(
                sessionId: record.sessionId, branch: record.branch, path: record.path,
                changedFiles: work?.changed ?? 0, unmergedCommits: work?.unmerged ?? 0
            ))
        }
        return list
    }

    /// One line of a tool's error output for the user, or `fallback`.
    /// git's own `error:`/`fatal:` line wins over its hints.
    static func problem(_ stderr: String, fallback: String) -> String {
        let lines = stderr.split(whereSeparator: \.isNewline).map(String.init)
        let errors = lines.filter { $0.hasPrefix("error:") || $0.hasPrefix("fatal:") }
        let line = GitOutputParser.lastLine((errors.isEmpty ? lines.filter { !$0.hasPrefix("hint:") } : errors).joined(separator: "\n"))
        return line.isEmpty ? fallback : line
    }
}
