import Foundation

/// A string-backed enum that decodes a value it does not know as `fallback`, so a newer
/// peer's additions never break the stream.
public protocol LenientEnum: RawRepresentable<String>, Codable, Sendable, Hashable, CaseIterable {
    static var fallback: Self { get }
}

extension LenientEnum {
    public init(from decoder: any Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .fallback
    }
}

/// Where a new session works. A value this version does not know reads as `.sameCheckout`.
public enum SessionIsolation: String, LenientEnum {
    /// In the project's own checkout, shared with every other session there.
    case sameCheckout
    /// In a git worktree of its own, on a new branch made from the project's HEAD.
    case worktree

    public static let fallback = SessionIsolation.sameCheckout
}

/// What a Git panel looks at: one session's checkout (its worktree when it has one, which
/// also outlives the session while it is kept) or a project's own checkout.
public enum GitTarget: Codable, Sendable, Hashable {
    case session(id: String)
    case project(path: String)
}

public struct GitCommit: Codable, Sendable, Hashable {
    /// Abbreviated hash.
    public let sha: String
    public let subject: String
    public let author: String
    public let date: Date

    public init(sha: String, subject: String, author: String, date: Date) {
        self.sha = sha
        self.subject = subject
        self.author = author
        self.date = date
    }
}

public enum PullRequestState: String, LenientEnum {
    case open, draft, merged, closed, unknown
    public static let fallback = PullRequestState.unknown
}

public enum ReviewDecision: String, LenientEnum {
    case approved, changesRequested, reviewRequired, none
    public static let fallback = ReviewDecision.none
}

public enum Mergeability: String, LenientEnum {
    case mergeable, conflicting, unknown
    public static let fallback = Mergeability.unknown
}

public struct PullRequestInfo: Codable, Sendable, Hashable {
    public let number: Int
    public let title: String
    public let state: PullRequestState
    /// Always an `https://github.com/…` address (`GitHubURL.isAllowed`), or nil.
    public let url: String?
    public let reviewDecision: ReviewDecision
    public let mergeable: Mergeability

    public init(
        number: Int, title: String, state: PullRequestState, url: String?,
        reviewDecision: ReviewDecision, mergeable: Mergeability
    ) {
        self.number = number
        self.title = title
        self.state = state
        self.url = url
        self.reviewDecision = reviewDecision
        self.mergeable = mergeable
    }
}

public enum CheckState: String, LenientEnum {
    case passed, failed, pending, skipped, unknown
    public static let fallback = CheckState.unknown
}

public struct CICheck: Codable, Sendable, Hashable {
    public let name: String
    public let state: CheckState
    /// Always an `https://github.com/…` address, or nil.
    public let url: String?

    public init(name: String, state: CheckState, url: String?) {
        self.name = name
        self.state = state
        self.url = url
    }
}

/// Whether the host can ask GitHub (through its own `gh` login; the token never leaves it).
public enum GitHubAccess: String, LenientEnum {
    case available, notInstalled, signedOut, failed, unknown
    public static let fallback = GitHubAccess.unknown
}

/// A worktree whose session ended while it still held work: kept until the user removes it.
public struct KeptWorktree: Codable, Sendable, Hashable, Identifiable {
    public let sessionId: String
    public let branch: String
    public let path: String
    /// Files with uncommitted changes (untracked included).
    public let changedFiles: Int
    /// Commits on the branch that the project's HEAD does not have.
    public let unmergedCommits: Int

    public var id: String { sessionId }

    public init(sessionId: String, branch: String, path: String, changedFiles: Int, unmergedCommits: Int) {
        self.sessionId = sessionId
        self.branch = branch
        self.path = path
        self.changedFiles = changedFiles
        self.unmergedCommits = unmergedCommits
    }
}

/// A checkout's branch, sync state, changes, recent commits and its pull request. Every
/// string was read from git or GitHub on the host: clients show it as plain text only.
public struct GitInfo: Codable, Sendable, Hashable {
    public let target: GitTarget
    /// nil when HEAD is detached (then `headSha` says where it is).
    public let branch: String?
    public let headSha: String?
    public let upstream: String?
    public let ahead: Int
    public let behind: Int
    public let changedFiles: Int
    /// Newest first.
    public let commits: [GitCommit]
    public let pullRequest: PullRequestInfo?
    public let checks: [CICheck]
    public let github: GitHubAccess
    /// Why GitHub could not be asked, when `github` is `.failed`.
    public let githubProblem: String?
    /// The session's worktree, when it has one.
    public let worktreePath: String?
    /// For a project: worktrees of ended sessions that were kept.
    public let keptWorktrees: [KeptWorktree]
    /// Why git itself could not be read (not a repository, git missing): the rest is empty.
    public let problem: String?
    public let refreshedAt: Date

    public init(
        target: GitTarget, branch: String?, headSha: String?, upstream: String?, ahead: Int, behind: Int,
        changedFiles: Int, commits: [GitCommit], pullRequest: PullRequestInfo?, checks: [CICheck],
        github: GitHubAccess, githubProblem: String?, worktreePath: String?, keptWorktrees: [KeptWorktree],
        problem: String?, refreshedAt: Date
    ) {
        self.target = target
        self.branch = branch
        self.headSha = headSha
        self.upstream = upstream
        self.ahead = ahead
        self.behind = behind
        self.changedFiles = changedFiles
        self.commits = commits
        self.pullRequest = pullRequest
        self.checks = checks
        self.github = github
        self.githubProblem = githubProblem
        self.worktreePath = worktreePath
        self.keptWorktrees = keptWorktrees
        self.problem = problem
        self.refreshedAt = refreshedAt
    }
}

/// Something that writes (to the remote, to GitHub, or removes a worktree). Each needs a
/// preview first, then a confirmation with the host's single-use token.
public enum GitAction: String, Codable, Sendable, Hashable, CaseIterable {
    /// `git push -u origin <branch>`. Never forced.
    case push
    /// `gh pr create --fill --draft`. Never merged from the app.
    case createDraftPR
    /// `git worktree remove <path>` for an ended session's kept worktree. Never forced.
    case removeWorktree
}

/// Exactly what a confirmation will run, and the token that confirms it.
public struct GitActionPreview: Codable, Sendable, Hashable, Identifiable {
    public let token: UUID
    public let action: GitAction
    public let target: GitTarget
    /// The directory the command runs in.
    public let directory: String
    /// The command, one argument per element, as it will run (tool name first).
    public let command: [String]
    public let expiresAt: Date
    /// Where the action publishes, in the host's words: the push URL (without credentials)
    /// or the GitHub repository of the pull request. `nil` for an action that publishes
    /// nothing, and from a host that predates it.
    public let destination: String?

    public var id: UUID { token }

    public init(
        token: UUID, action: GitAction, target: GitTarget, directory: String, command: [String], expiresAt: Date,
        destination: String? = nil
    ) {
        self.token = token
        self.action = action
        self.target = target
        self.directory = directory
        self.command = command
        self.expiresAt = expiresAt
        self.destination = destination
    }

    private enum CodingKeys: String, CodingKey {
        case token, action, target, directory, command, expiresAt, destination
    }

    /// `destination` is optional, and a value that is not text reads as absent.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        token = try container.decode(UUID.self, forKey: .token)
        action = try container.decode(GitAction.self, forKey: .action)
        target = try container.decode(GitTarget.self, forKey: .target)
        directory = try container.decode(String.self, forKey: .directory)
        command = try container.decode([String].self, forKey: .command)
        expiresAt = try container.decode(Date.self, forKey: .expiresAt)
        destination = (try? container.decodeIfPresent(String.self, forKey: .destination)) ?? nil
    }
}

public struct GitActionResult: Codable, Sendable, Hashable {
    public let action: GitAction
    public let target: GitTarget
    public let succeeded: Bool
    /// One line from the host or the tool, sanitized and bounded.
    public let message: String
    /// The pull request a successful `createDraftPR` made (`https://github.com/…` only).
    public let url: String?

    public init(action: GitAction, target: GitTarget, succeeded: Bool, message: String, url: String?) {
        self.action = action
        self.target = target
        self.succeeded = succeeded
        self.message = message
        self.url = url
    }
}

/// The only web addresses Mission Control opens or forwards from git and GitHub output.
public enum GitHubURL {
    public static let maxLength = 512
    static let prefix = "https://github.com/"
    private static let allowedScalars = Set(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~:/?#[]@!$&'()*+,;=%".unicodeScalars)

    /// `https://github.com/<something>` in plain URL characters (no space, control, quote,
    /// angle bracket, backslash or non-ASCII), at most `maxLength` bytes. The host can be
    /// nothing but github.com: no user, password or port can follow the fixed prefix.
    public static func isAllowed(_ text: String) -> Bool {
        text.utf8.count <= maxLength
            && text.hasPrefix(prefix)
            && text.utf8.count > prefix.utf8.count
            && text.unicodeScalars.allSatisfy(allowedScalars.contains)
    }

    /// `text` when allowed, else nil.
    public static func checked(_ text: String?) -> String? {
        text.flatMap { isAllowed($0) ? $0 : nil }
    }
}
