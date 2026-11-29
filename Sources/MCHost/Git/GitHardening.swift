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
/// `HardenedGit` is the only caller: it adds what depends on the repository (where it is,
/// and the filters its config names). Options on the command line and in the environment
/// win over the repository's, the user's and the system's config.
enum GitHardening {
    /// What starts git with the environment set (an argument array, never a shell).
    static let env = URL(fileURLWithPath: "/usr/bin/env")

    /// The subcommands the host runs. Anything else is refused, so no alias ever runs.
    static let subcommands: Set<String> = [
        "branch", "check-ignore", "diff", "for-each-ref", "log", "ls-files", "ls-tree", "merge-base", "push", "remote",
        "rev-list", "rev-parse", "show", "status", "symbolic-ref", "worktree",
    ]
    /// The ones that reach another machine: only they get an ssh and the user's own
    /// credential helpers.
    static let network: Set<String> = ["push"]
    /// The ones that format changes: they never run an external diff or a textconv.
    static let diffing: Set<String> = ["diff", "log", "show"]
    /// What keeps a diffing command from running a program: no external diff, no textconv,
    /// and no git started inside a submodule (which would obey the submodule's own config).
    static let diffingOptions = ["--no-ext-diff", "--no-textconv", "--submodule=short", "--ignore-submodules=all"]
    /// `status` would start a git inside each submodule to see whether it is dirty.
    static let statusOptions = ["--ignore-submodules=all"]
    /// The ones that take revisions, then paths: a `--` is always there, so a revision is
    /// never read as a path (and two paths never make git compare files outside a repository).
    static let revisionTaking: Set<String> = ["diff", "log", "show", "rev-list"]

    /// Options no caller may pass, in any abbreviation git would accept: they write a file,
    /// leave the repository, look into submodules or name a program.
    static let refusedOptions = [
        "--no-index", "--output", "--ext-diff", "--textconv", "--exec", "--upload-pack", "--ignore-submodules",
        "--submodule", "--recurse-submodules",
    ]
    static let receivePackOption = "--receive-pack"
    /// The shortest abbreviation of `receivePackOption` git accepts (`--rec` could also be
    /// `--recurse-submodules`).
    static let receivePackShortest = "--rece"

    /// Git variables of the host's own environment that would point git elsewhere.
    static let unset = [
        "GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY", "GIT_NAMESPACE",
        "GIT_EXTERNAL_DIFF", "GIT_CONFIG_PARAMETERS", "GIT_ATTR_SOURCE",
    ]

    /// No prompt (the host has no terminal), no lock taken by a read, and no object fetched
    /// behind a read's back in a partial clone (which would run the remote's transport).
    static let environment = ["GIT_TERMINAL_PROMPT=0", "GIT_OPTIONAL_LOCKS=0", "GIT_NO_LAZY_FETCH=1", "LC_ALL=C"]

    /// Every setting that names a program, overridden.
    static let overrides = [
        "core.fsmonitor=false",
        // No hook runs: not `pre-push` on a push, not `post-checkout` on a new worktree.
        "core.hooksPath=/dev/null",
        "core.pager=cat",
        "core.askPass=",
        "core.editor=/usr/bin/false",
        "sequence.editor=/usr/bin/false",
        "core.gitProxy=",
        "core.alternateRefsCommand=",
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
        // An untracked file always counts, for the host's "is it clean?" and for the check
        // `git worktree remove` makes itself.
        "status.showUntrackedFiles=all",
        // An edit is found by every stat field git knows: with `core.trustctime=false` (or
        // `core.checkStat=minimal`) one of the same size with its mtime put back is not seen.
        "core.trustctime=true",
        "core.checkStat=default",
        // Output the parsers can rely on.
        "core.quotePath=true",
        "diff.noprefix=false",
        "color.ui=false",
    ]

    /// The ones git cannot run with literal pathspecs (they take plain names, not pathspecs).
    static let plainNamed: Set<String> = ["check-ignore"]

    /// git's own options, before `subcommand`. The ssh is the system's for a command that
    /// reaches another machine, whatever the repository asks for, and `false` otherwise.
    /// Pathspecs are literal wherever the subcommand takes any.
    static func options(for subcommand: String?) -> [String] {
        let network = subcommand.map(Self.network.contains) == true
        let literal = subcommand.map(plainNamed.contains) == true ? [] : ["--literal-pathspecs"]
        return (overrides + ["core.sshCommand=" + (network ? "ssh" : "false")]).flatMap { ["-c", $0] } + ["--no-pager"] + literal
    }

    /// How a push starts the receiving side. For a destination on this Mac that side is a
    /// git this host runs, in a repository the agent may have written: no hook of it runs.
    static func receivePack(local: Bool) -> String {
        receivePackOption + "=" + (local ? localReceivePack : "git-receive-pack")
    }

    static let localReceivePack = "git -c core.hooksPath=/dev/null -c core.fsmonitor=false -c core.alternateRefsCommand="
        + " -c receive.autogc=false -c gc.auto=0 -c maintenance.auto=false receive-pack"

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
        let receivers = leading.filter(namesReceiver)
        guard receivers.count == (subcommand == "push" ? 1 : 0), receivers.allSatisfy(isKnownReceiver) else {
            throw .refused("a push names its receiving side, and nothing else does")
        }
        let words = leading.filter { !$0.hasPrefix("-") }
        if subcommand == "diff", !words.allSatisfy(CommitHash.isValid) {
            throw .refused("a diff takes full object ids, resolved first")
        }
        if subcommand == "rev-parse", !words.isEmpty, !leading.contains("--verify") {
            throw .refused("a revision that is not verified")
        }
        let added = diffing.contains(subcommand) ? diffingOptions : subcommand == "status" ? statusOptions : []
        let closing = separator == nil && revisionTaking.contains(subcommand) ? ["--"] : []
        return [subcommand] + added + command.dropFirst() + closing
    }

    /// The option's name: `argument` up to its value.
    private static func name(of argument: String) -> String {
        String(argument.prefix { $0 != "=" })
    }

    /// Whether `argument` is one of `refusedOptions`, whole or abbreviated, with or without
    /// a value.
    static func isRefused(_ argument: String) -> Bool {
        let name = name(of: argument)
        guard name.hasPrefix("--"), name.count > 2 else { return false }
        return refusedOptions.contains { $0.hasPrefix(name) }
    }

    /// Whether `argument` is `--receive-pack`, whole or abbreviated.
    static func namesReceiver(_ argument: String) -> Bool {
        let name = name(of: argument)
        return name.hasPrefix(receivePackShortest) && receivePackOption.hasPrefix(name)
    }

    static func isKnownReceiver(_ argument: String) -> Bool {
        argument == receivePack(local: true) || argument == receivePack(local: false)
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

    /// Whether a shaped command reaches another machine.
    static func reachesNetwork(_ shaped: [String]) -> Bool {
        shaped.first.map(network.contains) == true
    }

    /// The settings that depend on the repository, in the order git reads them: no
    /// credential helper but the user's own (`helpers`, and those only for a command that
    /// reaches another machine), and every filter the config names made empty and optional.
    static func settings(filters: [String], helpers: [Setting], shaped: [String]) -> [Setting] {
        [Setting(key: "credential.helper", value: "")] + (reachesNetwork(shaped) ? helpers : []) + filters.flatMap { name in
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
        ["-C", directory] + unset.flatMap { ["-u", $0] } + environment
    }

    /// The arguments of `env` that run git on `command` from `directory`:
    /// `-C <directory> -u <unset>… <environment> <settings> <git> <options> <pins> <command>`.
    /// The pins are `checkout`'s git directory and work tree (none while it is being found).
    static func arguments(
        git: URL, directory: String, checkout: Checkout?, settings: [Setting], command: [String]
    ) -> [String] {
        let pins = checkout.map { ["--git-dir=" + $0.gitDirectory, "--work-tree=" + $0.workTree] } ?? []
        return prefix(directory: directory) + configuration(settings) + [git.path]
            + options(for: command.first) + pins + command
    }

    /// The arguments of `env` before a tool that starts git itself (GitHub's `gh`): every git
    /// it starts in `checkout` inherits the overrides, the pins and `settings` from the
    /// environment. (Such a git still chooses its own arguments: see `HardenedGit.tool`.)
    static func toolPrefix(directory: String, checkout: Checkout, settings: [Setting]) -> [String] {
        let fixed = (overrides + ["core.sshCommand=ssh"]).map { override in
            let parts = override.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            return Setting(key: String(parts[0]), value: String(parts[1]))
        }
        return prefix(directory: directory)
            + ["GIT_DIR=" + checkout.gitDirectory, "GIT_WORK_TREE=" + checkout.workTree, "GIT_PAGER=cat"]
            + configuration(fixed + settings)
    }
}

/// Where a push goes, as `git remote get-url --push origin` resolved it (with every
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
