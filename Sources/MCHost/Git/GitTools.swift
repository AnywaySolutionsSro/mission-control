import Foundation

/// The `git` and `gh` executables the host runs, found once at start.
public struct GitTools: Sendable, Equatable {
    /// The git every Mac with the developer tools has.
    public static let systemGit = URL(fileURLWithPath: "/usr/bin/git")
    static let gitCandidates = [systemGit.path, "/opt/homebrew/bin/git", "/usr/local/bin/git"]
    static let ghCandidates = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"]

    public let git: URL?
    /// nil when GitHub's CLI is not installed: PRs and checks are then not shown.
    public let gh: URL?

    /// The tools of this Mac, found once: every part of the host runs the same git.
    public static let located = locate()

    public init(git: URL?, gh: URL?) {
        self.git = git
        self.gh = gh
    }

    /// The first executable candidate of each.
    public static func locate(
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> GitTools {
        func first(_ candidates: [String]) -> URL? {
            candidates.first(where: isExecutable).map { URL(fileURLWithPath: $0) }
        }
        return GitTools(git: first(gitCandidates), gh: first(ghCandidates))
    }
}

public enum GitToolError: Error, Equatable, Sendable {
    case gitMissing
    case ghMissing
    /// The directory is not an absolute path: nothing ran.
    case invalidDirectory
    /// Not a command the host runs, or one with an option or path it never passes: nothing ran.
    case refused(String)
    /// The repository's config could not be answered in full (see `HardenedGit.facts`):
    /// nothing ran.
    case unsafeConfiguration
    /// git is older than the releases the hardening relies on (`GitInstall.Version`):
    /// nothing ran.
    case gitTooOld
}

/// Runs `git` and `gh` as argument arrays, never through a shell, in a given directory.
/// Both go through `HardenedGit`, the host's one way to start git: gh starts git itself, so
/// it gets the hardening in its environment. Prompts are off (the host has no terminal).
struct GitRunner: Sendable {
    static let ghEnvironment = [
        "GH_PROMPT_DISABLED=1", "GH_NO_UPDATE_NOTIFIER=1", "GH_SPINNER_DISABLED=1", "NO_COLOR=1", "LC_ALL=C",
    ]

    let runner: any ProcessRunning
    let tools: GitTools
    /// Runs the one listing that grows with the repository (`hidesNothing`); nil: `runner`.
    var listing: (any ProcessRunning)?

    private var hardened: HardenedGit { HardenedGit(runner: runner, git: tools.git) }

    /// See `HardenedGit.run`.
    func git(_ args: [String], in directory: String, touching: [String] = []) async throws -> ProcessResult {
        try await hardened.run(args, in: directory, touching: touching)
    }

    /// Whether the index of the checkout at `directory` hides no change: no entry is marked
    /// assume-unchanged or skip-worktree. git does not look at such a file, so `git status`
    /// and `git worktree remove` take a checkout with edits in one for clean. False when
    /// the index cannot be listed.
    func hidesNothing(in directory: String) async -> Bool {
        let lister = HardenedGit(runner: listing ?? runner, git: tools.git)
        guard let listed = try? await lister.run(GitCommands.indexFlags, in: directory), listed.status == 0 else { return false }
        return !listed.stdout.split(separator: 0).contains { entry in
            entry.first.map { $0 == UInt8(ascii: "S") || (UInt8(ascii: "a")...UInt8(ascii: "z")).contains($0) } == true
        }
    }

    /// See `HardenedGit.push`.
    func push(commit: String, branch: String, to url: String, from directory: String, scratch: URL) async throws -> ProcessResult {
        try await hardened.push(commit: commit, branch: branch, to: url, from: directory, scratch: scratch)
    }

    /// See `HardenedGit.tool`.
    func gh(_ args: [String], in directory: String) async throws -> ProcessResult {
        guard let gh = tools.gh else { throw GitToolError.ghMissing }
        return try await hardened.tool(gh, args, environment: Self.ghEnvironment, in: directory)
    }
}

extension ProcessResult {
    var stdoutText: String { String(decoding: stdout, as: UTF8.self) }
    var stderrText: String { String(decoding: stderr, as: UTF8.self) }
}
