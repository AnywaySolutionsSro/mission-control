import Foundation
import MCProtocol

/// What every git the host runs itself is started with, so a repository an agent has been
/// writing in cannot make the host run a program of its choosing or read outside itself.
///
/// A repository's own config and attributes name programs git starts on ordinary commands:
/// hooks, the fsmonitor, the pager, the ssh command, credential helpers, the signature
/// checker, external diff and textconv drivers, and clean/smudge/process filters. A session
/// that edits freely (or a sandboxed agent that can only write its workspace) would
/// otherwise turn the next panel refresh into running that program as the host's user.
///
/// `HardenedGit` is the only caller. Two things keep such a program from running:
/// - the boundary: every git that stays on this Mac runs in a sandbox that lets it start
///   only git's own programs (`GitInstall.profile`);
/// - the courtesy, so that git does not fail on what the sandbox refuses: every such
///   setting is overridden, and every filter the config names is emptied. Options on the
///   command line and in the environment win over every config file.
enum GitHardening {
    /// What starts git with the environment set (an argument array, never a shell).
    static let env = URL(fileURLWithPath: "/usr/bin/env")
    /// What starts `env` inside the sandbox.
    static let sandbox = URL(fileURLWithPath: "/usr/bin/sandbox-exec")

    /// The subcommands the host runs in a repository. Anything else is refused, so no alias
    /// ever runs. (A push does not run in the repository at all: `pushArguments`.)
    static let subcommands: Set<String> = [
        "branch", "check-ignore", "diff", "for-each-ref", "log", "ls-files", "ls-tree", "merge-base", "remote",
        "diff-tree", "rev-list", "rev-parse", "show", "status", "symbolic-ref", "update-ref", "worktree",
    ]
    /// The ones that format changes: they never run an external diff or a textconv.
    static let diffing: Set<String> = ["diff", "diff-tree", "log", "show"]
    /// The ones that compare exactly the objects they are given.
    static let comparing: Set<String> = ["diff", "diff-tree"]
    /// What keeps a diffing command from running a program: no external diff, no textconv,
    /// and no git started inside a submodule (which would obey the submodule's own config).
    /// A submodule moved to another commit still shows, as one line; what changed inside
    /// it does not.
    static let diffingOptions = ["--no-ext-diff", "--no-textconv", "--submodule=short", "--ignore-submodules=dirty"]
    /// `status` would start a git inside each submodule to see whether it is dirty.
    static let statusOptions = ["--ignore-submodules=dirty"]
    /// The ones that take revisions, then paths: a `--` is always there, so a revision is
    /// never read as a path (and two paths never make git compare files outside a repository).
    static let revisionTaking: Set<String> = ["diff", "log", "show", "rev-list"]
    /// The ones git cannot run with literal pathspecs (they take plain names, not pathspecs).
    static let plainNamed: Set<String> = ["check-ignore"]

    /// Options no caller may pass, in any abbreviation git would accept: they write a file,
    /// leave the repository, look into submodules or name a program.
    static let refusedOptions = [
        "--no-index", "--output", "--ext-diff", "--textconv", "--exec", "--upload-pack", "--receive-pack",
        "--ignore-submodules", "--submodule", "--recurse-submodules",
    ]
    /// The one such option a caller may repeat: it is what the host passes anyway.
    static let repeatable: Set<String> = ["--submodule=short"]

    /// Git variables that would point git elsewhere or name a program, removed whatever the
    /// host's own environment holds.
    static let unset = [
        "GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY", "GIT_NAMESPACE",
        "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_EXTERNAL_DIFF", "GIT_CONFIG_PARAMETERS", "GIT_ATTR_SOURCE",
        "GIT_SSH", "GIT_SSH_COMMAND", "GIT_EXEC_PATH", "GIT_GLOB_PATHSPECS", "GIT_ICASE_PATHSPECS",
        "GIT_NOGLOB_PATHSPECS", "GIT_PAGER", "GIT_EDITOR", "GIT_SEQUENCE_EDITOR", "GIT_PROXY_COMMAND",
        "GIT_ALLOW_PROTOCOL", "GIT_TRACE", "GIT_TRACE2", "GIT_REPLACE_REF_BASE", "GIT_SHALLOW_FILE", "GIT_GRAFT_FILE",
        "GIT_CONFIG", "GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM", "GIT_CONFIG_COUNT", "GIT_CEILING_DIRECTORIES",
    ]
    /// The host's ask-pass program is the user's own and stays.
    static let kept: Set<String> = ["GIT_ASKPASS"]

    /// `unset`, and every other `GIT_` variable among `inherited` (the names in the host's
    /// own environment), as arguments of `env`: none of them reaches a git the host starts.
    static func unsetting(inherited: some Sequence<String>) -> [String] {
        let others = Set(inherited).filter { $0.hasPrefix("GIT_") && !kept.contains($0) }.subtracting(unset).sorted()
        return (unset + others).flatMap { ["-u", $0] }
    }

    /// `unsetting` for this process, read once.
    static let unsetArguments = unsetting(inherited: ProcessInfo.processInfo.environment.keys)

    /// No prompt (the host has no terminal), no lock taken by a read, no object fetched
    /// behind a read's back in a partial clone (which would run the remote's transport),
    /// and no replace ref standing in for the object a caller named.
    static let environment = [
        "GIT_TERMINAL_PROMPT=0", "GIT_OPTIONAL_LOCKS=0", "GIT_NO_LAZY_FETCH=1", "GIT_NO_REPLACE_OBJECTS=1", "LC_ALL=C",
    ]

    /// Every setting that names a program, hides work or shapes what the parsers read,
    /// overridden.
    static let overrides = [
        "core.fsmonitor=false",
        // No hook runs: not `post-checkout` on a new worktree.
        "core.hooksPath=/dev/null",
        "core.pager=cat",
        "core.askPass=",
        "core.editor=/usr/bin/false",
        "sequence.editor=/usr/bin/false",
        "core.gitProxy=",
        "diff.external=",
        // Nothing is verified or signed, so no signature program is ever started.
        "log.showSignature=false",
        "push.gpgSign=false",
        "commit.gpgSign=false",
        "tag.gpgSign=false",
        "merge.verifySignatures=false",
        "gpg.program=/usr/bin/false",
        "gpg.ssh.program=/usr/bin/false",
        "gpg.x509.program=/usr/bin/false",
        "gpg.ssh.defaultKeyCommand=",
        // `ext::<command>` remotes run a command; never.
        "protocol.ext.allow=never",
        // No git is started inside a submodule (its config is the agent's too).
        "submodule.recurse=false",
        "push.recurseSubmodules=no",
        "fetch.recurseSubmodules=false",
        "status.submoduleSummary=false",
        "diff.submodule=short",
        "diff.ignoreSubmodules=dirty",
        // An untracked file always counts, for the host's "is it clean?" and for the check
        // `git worktree remove` makes itself; a cache of them is not believed.
        "status.showUntrackedFiles=all",
        "core.untrackedCache=false",
        // An edit is found by every stat field git knows: with `core.trustctime=false` (or
        // `core.checkStat=minimal`) one of the same size with its mtime put back is not seen.
        "core.trustctime=true",
        "core.checkStat=default",
        // What a commit says is read as UTF-8, whatever encoding the repository asks for.
        "i18n.logOutputEncoding=UTF-8",
        // No file or blob of the repository renames an author.
        "mailmap.file=/dev/null",
        "mailmap.blob=",
        // Output the parsers can rely on.
        "core.quotePath=true",
        "core.attributesFile=/dev/null",
        "color.ui=false",
        "color.diff=false",
        "color.status=false",
        "column.ui=never",
        "diff.noprefix=false",
        "diff.mnemonicPrefix=false",
        "diff.srcPrefix=a/",
        "diff.dstPrefix=b/",
        "diff.context=3",
        "diff.interHunkContext=0",
        "diff.renames=true",
        "diff.relative=false",
        "diff.algorithm=myers",
    ]

    /// git's own options, before `subcommand`. The ssh is the system's for a push, whatever
    /// anyone asks for, and `false` otherwise. Pathspecs are literal wherever the subcommand
    /// takes any.
    static func options(for subcommand: String?, network: Bool = false) -> [String] {
        let literal = subcommand.map(plainNamed.contains) == true ? [] : ["--literal-pathspecs"]
        return (overrides + ["core.sshCommand=" + (network ? "ssh" : "false")]).flatMap { ["-c", $0] } + ["--no-pager"] + literal
    }

    // MARK: - The command

    /// `command` as it is run: checked, then given the options its subcommand needs.
    ///
    /// - A `diff` compares only full object ids: a name is resolved first (`rev-parse
    ///   --verify`), because one that expands to nothing (`<root>^@`) would turn a diff of
    ///   two commits into one of the work tree.
    /// - A `rev-parse` of a name always verifies it: without `--verify` git also says
    ///   whether a file of that name exists.
    static func shaped(_ command: [String]) throws(GitToolError) -> [String] {
        guard let subcommand = command.first, subcommands.contains(subcommand) else {
            throw .refused("not a git command the host runs")
        }
        let separator = command.firstIndex(of: "--")
        let leading = Array(command[1..<(separator ?? command.count)])
        let paths = separator.map { Array(command[($0 + 1)...]) } ?? []
        guard !leading.contains(where: isRefused) else { throw .refused("an option the host never passes to git") }
        guard paths.allSatisfy(isInside) else { throw .refused("a path outside the checkout") }
        let words = leading.filter { !$0.hasPrefix("-") }
        if comparing.contains(subcommand), !words.allSatisfy(CommitHash.isValid) {
            throw .refused("a diff takes full object ids, resolved first")
        }
        if subcommand == "rev-parse", !words.isEmpty, !leading.contains("--verify") {
            throw .refused("a revision that is not verified")
        }
        let added = diffing.contains(subcommand) ? diffingOptions : subcommand == "status" ? statusOptions : []
        let closing = separator == nil && revisionTaking.contains(subcommand) ? ["--"] : []
        return [subcommand] + added + command.dropFirst() + closing
    }

    /// Whether `argument` is one of `refusedOptions`, whole or abbreviated, with or without
    /// a value.
    static func isRefused(_ argument: String) -> Bool {
        let name = String(argument.prefix { $0 != "=" })
        guard name.hasPrefix("--"), name.count > 2, !repeatable.contains(argument) else { return false }
        return refusedOptions.contains { $0.hasPrefix(name) }
    }

    /// A pathspec that stays in the checkout: relative, with no `..` step.
    static func isInside(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && !path.split(separator: "/", omittingEmptySubsequences: false).contains("..")
    }

    // MARK: - The whole argument vector

    /// One setting given through the environment, where any key is safe to pass.
    struct Setting: Equatable, Sendable {
        let key: String
        let value: String
    }

    /// A checkout the host found itself: git's directory as git named it, and the folder
    /// that holds the files (never the one the repository's `core.worktree` claims).
    struct Checkout: Equatable, Sendable {
        let gitDirectory: String
        let workTree: String
    }

    /// Every filter the config names, made empty and optional.
    static func emptied(filters: [String]) -> [Setting] {
        filters.flatMap { name in
            [
                Setting(key: "filter.\(name).clean", value: ""),
                Setting(key: "filter.\(name).smudge", value: ""),
                Setting(key: "filter.\(name).process", value: ""),
                Setting(key: "filter.\(name).required", value: "false"),
            ]
        }
    }

    /// `settings` as environment assignments git reads after every config file.
    static func configuration(_ settings: [Setting]) -> [String] {
        ["GIT_CONFIG_COUNT=\(settings.count)"] + settings.enumerated().flatMap { index, setting in
            ["GIT_CONFIG_KEY_\(index)=" + setting.key, "GIT_CONFIG_VALUE_\(index)=" + setting.value]
        }
    }

    /// What `env` is told before the program: where to run, what to forget, what to set.
    static func prefix(directory: String) -> [String] {
        ["-C", directory] + unsetArguments + environment
    }

    /// A read of history alone (commits, trees and refs): git looks for the repository no
    /// higher than `ceiling`, and no attribute of the work tree assigns a driver.
    struct History: Equatable, Sendable {
        /// The folder git may not look in or above.
        let ceiling: String
    }

    /// The empty tree, in either object format: what a history read takes its attributes from.
    static let emptyTreeSHA1 = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
    static let emptyTreeSHA256 = "6ef19b41225c5369f1c104d45d8d85efa9b057b53b14b4b9b939dd74decc5321"

    /// The arguments of `env` that run git on `command` from `directory`:
    /// `-C <directory> -u <unset>… <environment> <settings> <git> <options> <pins> <command>`.
    /// The pins are `checkout`'s git directory and work tree (none while it is being found).
    /// `history` adds its ceiling, and `attributes` (a tree) git's attribute source.
    static func arguments(
        git: URL, directory: String, checkout: Checkout?, settings: [Setting], command: [String],
        history: History? = nil, attributes: String? = nil
    ) -> [String] {
        let pins = checkout.map { ["--git-dir=" + $0.gitDirectory, "--work-tree=" + $0.workTree] } ?? []
        let ceiling = history.map { ["GIT_CEILING_DIRECTORIES=" + $0.ceiling] } ?? []
        let source = attributes.map { ["--attr-source=" + $0] } ?? []
        return prefix(directory: directory) + ceiling + configuration(settings) + [git.path]
            + options(for: command.first) + pins + source + command
    }

    /// The arguments of `sandbox-exec` that run `env` with `arguments` under `profile`.
    static func sandboxed(_ arguments: [String], profile: String) -> [String] {
        ["-p", profile, env.path] + arguments
    }

    /// The arguments of `env` before a tool that starts git itself (GitHub's `gh`): every git
    /// it starts in `checkout` inherits the overrides, the pins and `settings` from the
    /// environment, and is the git the host runs (first on `PATH`). Such a git still
    /// chooses its own arguments; the sandbox the tool runs in holds it too
    /// (`HardenedGit.tool`).
    static func toolPrefix(git: URL, directory: String, checkout: Checkout, settings: [Setting]) -> [String] {
        let fixed = (overrides + ["core.sshCommand=ssh"]).map { override in
            let parts = override.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            return Setting(key: String(parts[0]), value: String(parts[1]))
        }
        return prefix(directory: directory)
            + [
                "GIT_DIR=" + checkout.gitDirectory, "GIT_WORK_TREE=" + checkout.workTree, "GIT_PAGER=cat",
                "PATH=" + git.deletingLastPathComponent().path + ":/usr/bin:/bin:/usr/sbin:/sbin",
            ]
            + configuration(fixed + settings)
    }

    // MARK: - Push

    /// How a push starts the receiving side. For a destination on this Mac that side is a
    /// git this host runs, in a repository the agent may have written: none of its hooks
    /// runs, it starts no maintenance, and it never touches a checked-out branch (which
    /// would write that repository's work tree through its own filters).
    /// `git` is the binary the host runs, by its full path (one `GitInstalls.path` accepted,
    /// so it can stand between single quotes).
    static func receivePack(git: URL, local: Bool) -> String {
        "--receive-pack=" + (local ? "'" + git.path + "'" + localReceiveOptions : "git-receive-pack")
    }

    static let localReceiveOptions = " -c core.hooksPath=/dev/null -c core.fsmonitor=false -c core.alternateRefsCommand=true"
        + " -c receive.denyCurrentBranch=refuse -c receive.denyDeleteCurrent=refuse"
        + " -c receive.autogc=false -c gc.auto=0 -c maintenance.auto=false receive-pack"

    /// The arguments of `env` that push `commit` to `branch` at `url`, from `hostDirectory`:
    /// an empty git directory the host made, which borrows the repository's `objects`.
    ///
    /// The repository's config never takes part: no `pushurl`, `insteadOf`, `receivepack`,
    /// `http.*`, push option or followed tag of its own. The user's and the system's config
    /// (and their credential helpers) apply as for any push the user makes. Only the
    /// transport of the previewed address may be used.
    static func pushArguments(
        git: URL, hostDirectory: String, objects: String, url: String, commit: String, branch: String
    ) -> [String] {
        let local = PushDestination.isLocal(url)
        return prefix(directory: hostDirectory)
            + ["GIT_ALTERNATE_OBJECT_DIRECTORIES=" + objects, "GIT_ALLOW_PROTOCOL=" + (local ? "file" : "https:ssh")]
            + configuration([]) + [git.path] + options(for: "push", network: true) + ["--git-dir=" + hostDirectory]
            + ["push", receivePack(git: git, local: local), url, commit + ":refs/heads/" + branch]
    }
}

/// Where a push goes, as `git remote get-url --push --all origin` resolved it (with every
/// `insteadOf` and `pushurl` rule of the repository applied).
enum PushDestination {
    static let maxLength = 300

    /// Only what reaches another machine over an encrypted, authenticated transport, or a
    /// repository on this Mac: `https://`, `ssh://`, `user@host:path`, an absolute path or
    /// `file://`. Never a transport helper (`ext::`, `fd::`), plain `http://` or `git://`.
    static func isAcceptable(_ url: String) -> Bool {
        guard !url.isEmpty, url.utf8.count <= 2_048, !url.contains("::"),
              !url.unicodeScalars.contains(where: { $0.properties.generalCategory == .control || $0 == " " })
        else { return false }
        if url.hasPrefix("/") { return true }
        if let scheme = url.range(of: "://") {
            return ["https", "ssh", "file"].contains(url[..<scheme.lowerBound].lowercased())
        }
        // scp form: `[user@]host:path`, the host free of slashes.
        guard let colon = url.firstIndex(of: ":"), colon != url.startIndex else { return false }
        return !url[..<colon].contains("/") && !url.hasPrefix("-")
    }

    /// Whether an acceptable destination is a repository on this Mac.
    static func isLocal(_ url: String) -> Bool {
        url.hasPrefix("/") || url.lowercased().hasPrefix("file://")
    }

    /// The folder of a destination on this Mac: the address without its `file://`.
    static func localPath(_ url: String) -> String {
        guard url.lowercased().hasPrefix("file://") else { return url }
        let rest = url.dropFirst("file://".count)
        return String(rest.drop { $0 != "/" })
    }

    /// The one destination among the lines git printed, or nil: a remote with several push
    /// addresses would send to all of them, and the preview shows one.
    static func single(_ output: String) -> String? {
        let lines = output.split(whereSeparator: \.isNewline).map(String.init)
        guard lines.count == 1, isAcceptable(lines[0]) else { return nil }
        return lines[0]
    }

    /// The destination as shown to the user: sanitized, bounded, and without the user name
    /// and password a URL may carry (`https://user:token@host/…`).
    static func display(_ url: String) -> String {
        var shown = url
        if let scheme = shown.range(of: "://") {
            let rest = shown[scheme.upperBound...]
            let authority = rest.prefix { $0 != "/" }
            if let at = authority.lastIndex(of: "@") {
                shown = String(shown[..<scheme.upperBound]) + String(rest[rest.index(after: at)...])
            }
        }
        return TextSanitizer.plain(shown, maxLength: maxLength)
    }
}
