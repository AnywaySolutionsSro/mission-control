import Foundation

/// The only git the supervisor's tools can reach: a closed set of read-only subcommands and
/// flags, run through the hardened git environment (`GitHardening`, `/usr/bin/git`, no
/// shell). There is no way to name another subcommand (no push, commit, checkout or fetch),
/// to pass a flag outside `Option`, or to give an argument list of one's own: the model's
/// values go only after `--end-of-options` (revisions) or after `--` (paths).
protocol SupervisorGitReading: Sendable {
    /// What `git <subcommand> <options> --end-of-options <revisions> -- <paths>` printed in
    /// `repo`, or why it was refused or failed.
    func read(_ request: SupervisorGitRequest, in repo: URL) async -> Result<String, ToolRefusal>
}

/// One read-only git command, built from fixed parts.
struct SupervisorGitRequest: Equatable, Sendable {
    /// Subcommands that only read the repository, whatever values follow them.
    enum Subcommand: String, CaseIterable, Sendable {
        case log, show, diff, status
        case revParse = "rev-parse"
        case lsTree = "ls-tree"
        case forEachRef = "for-each-ref"
    }

    /// Flags that only shape output. None writes a file, runs a program or reaches a remote.
    enum Option: Equatable, Sendable {
        case noColor, oneline, stat, numstat, nameOnly, nameStatus, noPatch, noRenames, porcelain, branch, abbrevRef
        case verify, recursive
        case maxCount(Int)
        case unified(Int)
        /// A `--format=` placeholder string (for log, show and for-each-ref).
        case format(String)

        var argument: String {
            switch self {
            case .noColor: "--no-color"
            case .oneline: "--oneline"
            case .stat: "--stat"
            case .numstat: "--numstat"
            case .nameOnly: "--name-only"
            case .nameStatus: "--name-status"
            case .noPatch: "--no-patch"
            case .noRenames: "--no-renames"
            case .porcelain: "--porcelain=v1"
            case .branch: "--branch"
            case .abbrevRef: "--abbrev-ref"
            case .verify: "--verify"
            case .recursive: "-r"
            case .maxCount(let count): "--max-count=\(max(count, 1))"
            case .unified(let lines): "--unified=\(max(lines, 0))"
            case .format(let format): "--format=" + format
            }
        }
    }

    static let maxValueBytes = 1024
    static let maxValues = 16
    static let invalid = ToolRefusal("refused: not a value git may read")
    static let failed = ToolRefusal("refused: git could not read that")

    let subcommand: Subcommand
    var options: [Option] = []
    /// Revisions, refs or patterns; placed after `--end-of-options`.
    var revisions: [String] = []
    /// Paths; placed after `--`.
    var paths: [String] = []

    /// The argument list after `git`, or nil when a value is not plain enough to pass.
    var arguments: [String]? {
        let values = revisions + paths + options.compactMap { if case .format(let text) = $0 { text } else { nil } }
        guard values.count <= Self.maxValues, values.allSatisfy(Self.isPlain),
              !revisions.contains(where: { $0.hasPrefix("-") })
        else { return nil }
        var arguments = [subcommand.rawValue] + options.map(\.argument)
        if !revisions.isEmpty { arguments += ["--end-of-options"] + revisions }
        if !paths.isEmpty { arguments += ["--"] + paths }
        return arguments
    }

    /// Non-empty, bounded, one line, no control characters.
    static func isPlain(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= maxValueBytes
            && !value.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }
}

/// `SupervisorGitReading` over a process runner, with the whole `GitHardening` (the
/// repository's own config cannot start a hook, fsmonitor, pager or lazy fetch).
struct HardenedSupervisorGit: SupervisorGitReading {
    let runner: any ProcessRunning

    func read(_ request: SupervisorGitRequest, in repo: URL) async -> Result<String, ToolRefusal> {
        guard let arguments = request.arguments else { return .failure(SupervisorGitRequest.invalid) }
        let argv = ProjectContextGatherer.gitArguments(repo: repo, arguments)
        guard let result = try? await runner.run(GitHardening.env, argv, stdin: nil), result.status == 0 else {
            return .failure(SupervisorGitRequest.failed)
        }
        return .success(String(decoding: result.stdout, as: UTF8.self))
    }
}
