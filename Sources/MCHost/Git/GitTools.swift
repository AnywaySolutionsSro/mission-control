import Foundation

/// The `git` and `gh` executables the host runs, and where what that git is made of is
/// learned (`GitInstalls`).
///
/// Nothing here is process-wide: the composition root (`Sources/Octopod/OctopodApp.swift`)
/// locates the tools of this Mac once and hands the same value to every part of the host,
/// so they all run the same git and learn its install once. Tests build their own.
public struct GitTools: Sendable, Equatable {
    /// The git every Mac with the developer tools has.
    public static let systemGit = URL(fileURLWithPath: "/usr/bin/git")
    static let gitCandidates = [systemGit.path, "/opt/homebrew/bin/git", "/usr/local/bin/git"]
    static let ghCandidates = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"]

    /// What gh may start besides itself and git: the keychain's tool, where its sign-in is.
    public static let ghPrograms = ["/usr/bin/security"]

    public let git: URL?
    /// nil when GitHub's CLI is not installed: PRs and checks are then not shown.
    public let gh: URL?
    /// The programs gh's sandbox lets it start, besides itself and git.
    public let ghPrograms: [String]

    /// Learns, once per executable, what `git` is made of before any git runs.
    let installs: GitInstalls

    init(git: URL?, gh: URL?, ghPrograms: [String] = GitTools.ghPrograms, installs: GitInstalls) {
        self.git = git
        self.gh = gh
        self.ghPrograms = ghPrograms
        self.installs = installs
    }

    /// No git and no gh: every git call fails with `gitMissing`, and nothing is started.
    public static var none: GitTools { GitTools(git: nil, gh: nil, installs: GitInstalls(known: [])) }

    /// The first executable candidate of each. `lookup` runs the few commands that learn
    /// what the git found is made of (`GitInstalls.install(of:)`); nothing runs here.
    /// No default for `isExecutable`: the app passes `isExecutableFile`, a test its own.
    public static func locate(
        lookup: any ProcessRunning, isExecutable: (String) -> Bool
    ) -> GitTools {
        func first(_ candidates: [String]) -> URL? {
            candidates.first(where: isExecutable).map { URL(fileURLWithPath: $0) }
        }
        return GitTools(git: first(gitCandidates), gh: first(ghCandidates), installs: GitInstalls(runner: lookup))
    }

    /// Whether `path` is a file this process may run.
    public static func isExecutableFile(_ path: String) -> Bool {
        FileManager.default.isExecutableFile(atPath: path)
    }

    /// The same executables. Where their installs are learned does not count.
    public static func == (lhs: GitTools, rhs: GitTools) -> Bool {
        lhs.git == rhs.git && lhs.gh == rhs.gh && lhs.ghPrograms == rhs.ghPrograms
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

    private var hardened: HardenedGit { HardenedGit(runner: runner, tools: tools) }

    /// See `HardenedGit.run`.
    func git(_ args: [String], in directory: String, touching: [String] = []) async throws -> ProcessResult {
        try await hardened.run(args, in: directory, touching: touching)
    }

    /// Whether the index of the checkout at `directory` hides no change: no entry is marked
    /// assume-unchanged or skip-worktree. git does not look at such a file, so `git status`
    /// and `git worktree remove` take a checkout with edits in one for clean.
    ///
    /// The listing can be as long as the repository is large, so it is not held: `scan`
    /// (`HiddenChangeScan`) starts the hardened, sandboxed `git ls-files -v -z` that
    /// `HardenedGit.invocation` prepared and reads it as a stream. False when the checkout
    /// cannot be prepared or the scan cannot vouch for it.
    func hidesNothing(
        in directory: String,
        scan: @Sendable (URL, [String]) async -> Bool = { await HiddenChangeScan().showsNone($0, $1) }
    ) async -> Bool {
        guard case .ready(let call)? = try? await hardened.invocation(GitCommands.indexFlags, in: directory) else { return false }
        return await scan(call.executable, call.arguments)
    }

    /// See `HardenedGit.push`.
    func push(commit: String, branch: String, to url: String, from directory: String, scratch: URL) async throws -> ProcessResult {
        try await hardened.push(commit: commit, branch: branch, to: url, from: directory, scratch: scratch)
    }

    /// See `HardenedGit.tool`.
    func gh(_ args: [String], in directory: String) async throws -> ProcessResult {
        guard let gh = tools.gh else { throw GitToolError.ghMissing }
        return try await hardened.tool(gh, args, environment: Self.ghEnvironment, programs: tools.ghPrograms, in: directory)
    }
}

extension ProcessResult {
    var stdoutText: String { String(decoding: stdout, as: UTF8.self) }
    var stderrText: String { String(decoding: stderr, as: UTF8.self) }
}
