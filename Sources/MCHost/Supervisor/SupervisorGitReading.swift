import Foundation

/// The only git the supervisor's tools can reach: a closed set of read-only subcommands over
/// commits, trees and refs, run through the hardened git environment (`GitHardening`,
/// `/usr/bin/git`, no shell). There is no way to name another subcommand (no push, commit,
/// checkout, fetch, status or porcelain `diff`), to pass a flag the subcommand does not take,
/// or to give an argument list of one's own: the model's values go only after
/// `--end-of-options` (revisions) or as relative paths after the revisions.
///
/// No content of the working tree or the index reaches the output (git still opens the
/// index to set the repository up), only a repository of the project's own is read, and no
/// program the repository (or one of
/// its submodules) configures runs (`HardenedSupervisorGit`).
protocol SupervisorGitReading: Sendable {
    /// What the request printed in `repo`, or why it was refused or failed.
    func read(_ request: SupervisorGitRequest, in repo: URL) async -> Result<String, ToolRefusal>
}

/// One read-only git command, built from fixed parts.
struct SupervisorGitRequest: Equatable, Sendable {
    /// Subcommands that only read commits, trees and refs, whatever values follow them.
    enum Subcommand: String, CaseIterable, Sendable {
        case log
        /// One commit, or one blob or tree named `<revision>:<path>`.
        case show
        /// Between two commits, run as `diff-tree`: nothing of the working tree or the index is compared.
        case diff
        /// Always with `--verify`: exactly one revision, never a file test.
        case revParse = "rev-parse"
        /// Exactly one tree.
        case lsTree = "ls-tree"
        case forEachRef = "for-each-ref"
        /// The best common ancestor of exactly two commits: one object id.
        case mergeBase = "merge-base"

        /// The git words the subcommand runs as.
        var command: [String] {
            switch self {
            case .diff: ["diff-tree", "-r"]
            case .revParse: ["rev-parse", "--verify"]
            // No `.mailmap` of the work tree renames an author.
            case .log, .show: [rawValue, "--no-mailmap"]
            case .lsTree, .forEachRef, .mergeBase: [rawValue]
            }
        }

        /// What a revision is resolved to before the command runs (a full object id), so no
        /// revision can expand to nothing (`^@`, `^!`) and leave a command on the work tree;
        /// nil when revisions are passed as given.
        func target(of revision: String) -> String? {
            switch self {
            case .diff, .mergeBase: revision + "^{commit}"
            case .lsTree: revision + "^{tree}"
            case .show: revision.contains(":") ? revision : revision + "^{commit}"
            case .log, .revParse, .forEachRef: nil
            }
        }

        /// Whether it may read file contents, so the repository's diff and filter programs matter.
        var readsBlobs: Bool { [.log, .show, .diff].contains(self) }

        /// The options it takes. None writes a file, runs a program or reaches a remote.
        var options: Set<Option.Kind> {
            switch self {
            case .log: [.noColor, .oneline, .stat, .numstat, .nameOnly, .nameStatus, .noPatch, .noRenames, .maxCount, .format]
            case .show: [.noColor, .oneline, .stat, .numstat, .nameOnly, .nameStatus, .noPatch, .noRenames, .unified, .format]
            case .diff: [.noColor, .stat, .numstat, .nameOnly, .nameStatus, .noRenames, .unified]
            case .revParse: [.abbrevRef]
            case .lsTree: [.recursive, .nameOnly]
            case .forEachRef: [.format]
            case .mergeBase: []
            }
        }

        /// How many revisions it takes.
        var revisionCount: ClosedRange<Int> {
            switch self {
            case .diff, .mergeBase: 2...2
            case .lsTree, .revParse: 1...1
            case .log, .show, .forEachRef: 0...SupervisorGitRequest.maxValues
            }
        }
    }

    /// Flags that only shape output.
    enum Option: Equatable, Sendable {
        enum Kind: Sendable {
            case noColor, oneline, stat, numstat, nameOnly, nameStatus, noPatch, noRenames, abbrevRef, recursive
            case maxCount, unified, format
        }

        case noColor, oneline, stat, numstat, nameOnly, nameStatus, noPatch, noRenames, abbrevRef, recursive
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

    /// The flags every blob reader gets: no external diff or textconv, and a submodule change
    /// shown as its two object ids, so no child git starts in a submodule with its own config.
    static let blobGuards = ["--no-ext-diff", "--no-textconv", "--submodule=short"]

    /// The argument list from the subcommand on, or nil when the request is not allowed. A
    /// blob reader always gets `blobGuards`, and `--` always ends its revisions, so no value
    /// is ever taken for a file. `diff` prints a patch unless a summary was asked for.
    var arguments: [String]? {
        guard isAllowed else { return nil }
        let summary: Set<Option.Kind> = [.stat, .numstat, .nameOnly, .nameStatus]
        let patch = subcommand == .diff && !options.contains { summary.contains($0.kind) } ? ["-p"] : []
        let guards = subcommand.readsBlobs ? Self.blobGuards : []
        var arguments = subcommand.command + patch + guards + options.map(\.argument)
        if !revisions.isEmpty { arguments += ["--end-of-options"] + revisions }
        if subcommand.readsBlobs { arguments.append("--") }
        return arguments + paths
    }

    /// The same request with its revisions replaced (by the object ids they resolved to).
    func with(revisions: [String]) -> SupervisorGitRequest {
        SupervisorGitRequest(subcommand: subcommand, options: options, revisions: revisions, paths: paths)
    }

    /// Format placeholders that apply a `.mailmap` (which could come from the work tree).
    static let mailmapPlaceholders = ["%aN", "%aE", "%aL", "%cN", "%cE", "%cL", "mailmap"]

    private var isAllowed: Bool {
        let formats = options.compactMap { if case .format(let text) = $0 { text } else { nil } }
        let values = revisions + paths + formats
        return values.count <= Self.maxValues && values.allSatisfy(Self.isPlain)
            && !formats.contains { format in Self.mailmapPlaceholders.contains { format.contains($0) } }
            && options.allSatisfy { subcommand.options.contains($0.kind) }
            && subcommand.revisionCount.contains(revisions.count)
            && (revisions + paths).allSatisfy(Self.staysInside)
            && (![.revParse, .forEachRef, .mergeBase].contains(subcommand) || paths.isEmpty)
            // diff and merge-base take commits and ls-tree a tree: never a `rev:path`.
            && (![.diff, .lsTree, .mergeBase].contains(subcommand) || !revisions.contains { $0.contains(":") })
    }

    /// Non-empty, bounded, one line, no control characters.
    static func isPlain(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= maxValueBytes
            && !value.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }

    /// Not an option, not absolute, not from home, not the index (`:path`, `:0:path`, `:/text`),
    /// and no `..` component (also after a `rev:` prefix): a value never names a file outside
    /// the repository, nor the index.
    static func staysInside(_ value: String) -> Bool {
        !value.hasPrefix("-") && !value.hasPrefix("/") && !value.hasPrefix("~") && !value.hasPrefix(":")
            && !value.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "/" || $0 == ":" }).contains("..")
    }
}
