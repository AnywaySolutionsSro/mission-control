import Foundation

/// The `git` and `gh` executables the host runs, found once at start.
public struct GitTools: Sendable, Equatable {
    static let gitCandidates = ["/usr/bin/git", "/opt/homebrew/bin/git", "/usr/local/bin/git"]
    static let ghCandidates = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"]
    /// Runs each tool in a chosen directory with a fixed environment added: `env -C`.
    static let env = URL(fileURLWithPath: "/usr/bin/env")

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
}

/// Runs `git` and `gh` as argument arrays, never through a shell, in a given directory:
/// `/usr/bin/env -C <dir> <fixed environment> <tool> <args>`. Prompts are off (the host has
/// no terminal) and the repository's fsmonitor hook never runs on a read.
struct GitRunner: Sendable {
    static let gitEnvironment = ["GIT_TERMINAL_PROMPT=0", "GIT_OPTIONAL_LOCKS=0", "LC_ALL=C"]
    static let ghEnvironment = [
        "GH_PROMPT_DISABLED=1", "GH_NO_UPDATE_NOTIFIER=1", "GH_SPINNER_DISABLED=1", "NO_COLOR=1", "LC_ALL=C",
    ]
    static let gitOptions = ["-c", "core.fsmonitor=false", "--no-pager"]

    let runner: any ProcessRunning
    let tools: GitTools

    /// The whole argument vector for `/usr/bin/env`.
    func gitArguments(_ args: [String], in directory: String) throws -> [String] {
        guard let git = tools.git else { throw GitToolError.gitMissing }
        return try Self.prefix(directory) + Self.gitEnvironment + [git.path] + Self.gitOptions + args
    }

    func ghArguments(_ args: [String], in directory: String) throws -> [String] {
        guard let gh = tools.gh else { throw GitToolError.ghMissing }
        return try Self.prefix(directory) + Self.ghEnvironment + [gh.path] + args
    }

    func git(_ args: [String], in directory: String) async throws -> ProcessResult {
        try await runner.run(GitTools.env, try gitArguments(args, in: directory), stdin: nil)
    }

    func gh(_ args: [String], in directory: String) async throws -> ProcessResult {
        try await runner.run(GitTools.env, try ghArguments(args, in: directory), stdin: nil)
    }

    private static func prefix(_ directory: String) throws -> [String] {
        guard directory.hasPrefix("/") else { throw GitToolError.invalidDirectory }
        return ["-C", directory]
    }
}

extension ProcessResult {
    var stdoutText: String { String(decoding: stdout, as: UTF8.self) }
    var stderrText: String { String(decoding: stderr, as: UTF8.self) }
}
