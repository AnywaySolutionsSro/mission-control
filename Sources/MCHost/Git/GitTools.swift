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

    private var hardened: HardenedGit { HardenedGit(runner: runner, git: tools.git) }

    /// See `HardenedGit.run`.
    func git(_ args: [String], in directory: String, touching: [String] = []) async throws -> ProcessResult {
        try await hardened.run(args, in: directory, touching: touching)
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
