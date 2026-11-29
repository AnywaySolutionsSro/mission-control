import Foundation

/// The only git the supervisor's tools can reach: a closed set of read-only subcommands over
/// commits and refs, run through the hardened git environment (`GitHardening`,
/// `/usr/bin/git`, no shell). There is no way to name another subcommand (no push, commit,
/// checkout, fetch or status), to pass a flag the subcommand does not take, or to give an
/// argument list of one's own: the model's values go only after `--end-of-options`
/// (revisions) or as relative paths after the revisions.
///
/// Nothing reads the working tree or the index, and no program the repository configures
/// runs (`HardenedSupervisorGit`).
protocol SupervisorGitReading: Sendable {
    /// What the request printed in `repo`, or why it was refused or failed.
    func read(_ request: SupervisorGitRequest, in repo: URL) async -> Result<String, ToolRefusal>
}

/// One read-only git command, built from fixed parts.
struct SupervisorGitRequest: Equatable, Sendable {
    /// Subcommands that only read commits, trees and refs, whatever values follow them.
    enum Subcommand: String, CaseIterable, Sendable {
        case log, show
        /// Between two commits only: never the working tree or the index.
        case diff
        case revParse = "rev-parse"
        /// Exactly one tree.
        case lsTree = "ls-tree"
        case forEachRef = "for-each-ref"

        /// Whether it may read file contents, so the repository's diff and filter programs matter.
        var readsBlobs: Bool { [.log, .show, .diff].contains(self) }

        /// The options it takes. None writes a file, runs a program or reaches a remote.
        var options: Set<Option.Kind> {
            switch self {
            case .log: [.noColor, .oneline, .stat, .numstat, .nameOnly, .nameStatus, .noPatch, .noRenames, .maxCount, .format]
            case .show: [.noColor, .oneline, .stat, .numstat, .nameOnly, .nameStatus, .noPatch, .noRenames, .unified, .format]
            case .diff: [.noColor, .stat, .numstat, .nameOnly, .nameStatus, .noRenames, .unified]
            case .revParse: [.verify, .abbrevRef]
            case .lsTree: [.recursive, .nameOnly]
            case .forEachRef: [.format]
            }
        }

        /// How many revisions it takes.
        var revisionCount: ClosedRange<Int> {
            switch self {
            case .diff: 2...2
            case .lsTree: 1...1
            case .log, .show, .revParse, .forEachRef: 0...SupervisorGitRequest.maxValues
            }
        }
    }

    /// Flags that only shape output.
    enum Option: Equatable, Sendable {
        enum Kind: Sendable {
            case noColor, oneline, stat, numstat, nameOnly, nameStatus, noPatch, noRenames, abbrevRef, verify, recursive
            case maxCount, unified, format
        }

        case noColor, oneline, stat, numstat, nameOnly, nameStatus, noPatch, noRenames, abbrevRef, verify, recursive
        case maxCount(Int)
        case unified(Int)
        /// A `--format=` placeholder string.
        case format(String)

        var kind: Kind {
            switch self {
            case .noColor: .noColor
            case .oneline: .oneline
            case .stat: .stat
            case .numstat: .numstat
            case .nameOnly: .nameOnly
            case .nameStatus: .nameStatus
            case .noPatch: .noPatch
            case .noRenames: .noRenames
            case .abbrevRef: .abbrevRef
            case .verify: .verify
            case .recursive: .recursive
            case .maxCount: .maxCount
            case .unified: .unified
            case .format: .format
            }
        }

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
    /// Paths relative to the repository; placed after the revisions (after `--` for a blob reader).
    var paths: [String] = []

    /// The argument list from the subcommand on, or nil when the request is not allowed.
    /// A blob reader always gets `--no-ext-diff --no-textconv`, and `--` always ends its
    /// revisions, so no value is ever taken for a file (`diff` would otherwise compare two
    /// files outside any repository).
    var arguments: [String]? {
        guard isAllowed else { return nil }
        let guards = subcommand.readsBlobs ? ["--no-ext-diff", "--no-textconv"] : []
        var arguments = [subcommand.rawValue] + guards + options.map(\.argument)
        if !revisions.isEmpty { arguments += ["--end-of-options"] + revisions }
        if subcommand.readsBlobs { arguments.append("--") }
        return arguments + paths
    }

    private var isAllowed: Bool {
        let formats = options.compactMap { if case .format(let text) = $0 { text } else { nil } }
        let values = revisions + paths + formats
        return values.count <= Self.maxValues && values.allSatisfy(Self.isPlain)
            && options.allSatisfy { subcommand.options.contains($0.kind) }
            && subcommand.revisionCount.contains(revisions.count)
            && (revisions + paths).allSatisfy(Self.staysInside)
            && (subcommand != .revParse && subcommand != .forEachRef || paths.isEmpty)
    }

    /// Non-empty, bounded, one line, no control characters.
    static func isPlain(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= maxValueBytes
            && !value.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }

    /// Not an option, not absolute, not from home, and no `..` component (also after a
    /// `rev:` prefix): a value never names a file outside the repository.
    static func staysInside(_ value: String) -> Bool {
        !value.hasPrefix("-") && !value.hasPrefix("/") && !value.hasPrefix("~")
            && !value.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "/" || $0 == ":" }).contains("..")
    }
}
