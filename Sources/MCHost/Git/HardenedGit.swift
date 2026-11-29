import Foundation

/// The one way the host starts git: every call goes through `run`, `tool` or `push`.
///
/// `run` is for everything that stays on this Mac. Before the command it asks git where the
/// repository is and what its config names, then runs the command with the whole
/// `GitHardening`:
/// - in a sandbox that lets git start only git's own programs, so whatever a repository's
///   config or attributes name, at any moment, is refused by the kernel;
/// - with the git directory git found and the work tree the host found it in, so the
///   repository's `core.worktree` cannot point a read elsewhere;
/// - with every filter the config names made empty and optional, so git does not fail on a
///   filter the sandbox would refuse (a filter written after the listing is not emptied:
///   git then reports that it could not run it).
///
/// `push` reaches another machine and cannot be sandboxed that way (ssh and credential
/// helpers are programs), so it does not run in the repository at all.
struct HardenedGit: Sendable {
    /// More filters than this in one config: nothing runs.
    static let maxFilters = 512
    static let maxHelpers = 32
    static let maxPathBytes = 4_096
    static let discovery = ["rev-parse", "--absolute-git-dir"]
    static let listing = ["config", "--list", "--show-scope", "--null", "--includes"]
    static let objects = ["rev-parse", "--path-format=absolute", "--git-path", "objects"]
    /// What git itself exits with when it is not in a repository.
    static let notACheckout = ProcessResult(
        status: 128, stdout: Data(), stderr: Data("fatal: not a git checkout the app can read\n".utf8))
    /// Scopes whose credential helpers are the repository's (or a caller's), not the user's.
    static let untrustedScopes: Set<String> = ["local", "worktree", "command"]
    /// What a push to a repository on this Mac may start besides git: the shell git runs
    /// the receiving side through, and the stand-in for `core.alternateRefsCommand`.
    static let localPushPrograms = ["/bin/sh", "/bin/bash", "/bin/dash", "/usr/bin/true"]

    let runner: any ProcessRunning
    let git: URL?
    var installs: GitInstalls = .shared

    /// What the repository's config says that the command line has to answer.
    struct Facts: Equatable, Sendable {
        /// Every `filter.<name>` of any config file, sorted.
        var filters: [String] = []
        /// The credential helpers that are not the repository's own, in order.
        var helpers: [GitHardening.Setting] = []
        /// Whether the repository's objects are named by SHA-256.
        var sha256 = false

        func merging(_ other: Facts) -> Facts {
            Facts(filters: Array(Set(filters + other.filters)).sorted(), helpers: helpers, sha256: sha256)
        }

        var emptyTree: String { sha256 ? GitHardening.emptyTreeSHA256 : GitHardening.emptyTreeSHA1 }
    }

    /// A step before the command: its answer, or git's own failure (then nothing else runs).
    enum Step<Value: Sendable>: Sendable {
        case ready(Value)
        case stopped(ProcessResult)
    }

    /// Runs `command` (a subcommand and its arguments) from `directory`, sandboxed.
    /// `touching` names other checkouts of the repository the command works in (the
    /// worktree a `worktree remove` checks), whose own config counts too. `history` makes
    /// it a read of history alone (`GitHardening.History`), with the empty tree as its
    /// attribute source.
    ///
    /// Throws when nothing could be run: no git or one too old, a directory that is not
    /// absolute, a command the host does not run, or a config it cannot answer. A directory
    /// that is not a checkout comes back as git's failure.
    func run(
        _ command: [String], in directory: String, touching: [String] = [], history: GitHardening.History? = nil
    ) async throws -> ProcessResult {
        guard let git else { throw GitToolError.gitMissing }
        guard ([directory] + touching).allSatisfy({ $0.hasPrefix("/") }) else { throw GitToolError.invalidDirectory }
        let shaped = try GitHardening.shaped(command)
        let install = try await installs.install(of: git)
        switch try await found(install, in: directory, touching: touching, history: history) {
        case .stopped(let result):
            return result
        case .ready(let found):
            return try await sandboxed(install, GitHardening.arguments(
                git: git, directory: directory, checkout: found.checkout,
                settings: GitHardening.emptied(filters: found.facts.filters), command: shaped,
                history: history, attributes: history.map { _ in found.facts.emptyTree }))
        }
    }

    /// Runs a tool that starts git itself (GitHub's `gh`) from `directory`, with the
    /// hardening in its environment: the overrides, the pins and the emptied filters reach
    /// every git it starts, which is the git the host located. `environment` is the tool's
    /// own.
    ///
    /// Weaker than `run` in two ways. The tool is not sandboxed (it reaches the network and
    /// its own sign-in), so a filter written after the listing would run in a git it
    /// starts. And it chooses its gits' arguments, so nothing adds `--no-ext-diff` or
    /// `--no-textconv` for it (`diff.external` is still overridden).
    func tool(_ tool: URL, _ arguments: [String], environment: [String], in directory: String) async throws -> ProcessResult {
        guard let git else { throw GitToolError.gitMissing }
        guard directory.hasPrefix("/") else { throw GitToolError.invalidDirectory }
        let install = try await installs.install(of: git)
        switch try await found(install, in: directory) {
        case .stopped(let result):
            return result
        case .ready(let found):
            // No credential helper but the ones that are not the repository's.
            let settings = [GitHardening.Setting(key: "credential.helper", value: "")] + found.facts.helpers
                + GitHardening.emptied(filters: found.facts.filters)
            let prefix = GitHardening.toolPrefix(git: git, directory: directory, checkout: found.checkout, settings: settings)
            return try await runner.run(GitHardening.env, prefix + environment + [tool.path] + arguments, stdin: nil)
        }
    }

    /// Pushes `commit` (a full hash the repository at `directory` holds) to `branch` at
    /// exactly `url`, and nowhere else.
    ///
    /// The push runs from an empty git directory the host makes under `scratch` and removes
    /// again, which borrows the repository's objects. So the repository's config takes no
    /// part in it (`GitHardening.pushArguments`). A push to a repository on this Mac is
    /// sandboxed like every other local git; one to another machine is not.
    func push(commit: String, branch: String, to url: String, from directory: String, scratch: URL) async throws -> ProcessResult {
        guard let git else { throw GitToolError.gitMissing }
        guard directory.hasPrefix("/") else { throw GitToolError.invalidDirectory }
        guard CommitHash.isValid(commit), BranchName.isSafe(branch), PushDestination.isAcceptable(url) else {
            throw GitToolError.refused("not a push the host makes")
        }
        let install = try await installs.install(of: git)
        let found: Found
        switch try await self.found(install, in: directory) {
        case .stopped(let result): return result
        case .ready(let ready): found = ready
        }
        let asked = try await sandboxed(install, GitHardening.arguments(
            git: git, directory: directory, checkout: found.checkout,
            settings: GitHardening.emptied(filters: found.facts.filters), command: Self.objects))
        guard asked.status == 0 else { return asked }
        guard let objects = Self.path(asked.stdout) else { return Self.notACheckout }

        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let host = scratch.appendingPathComponent("push-" + UUID().uuidString + ".git").path
        defer { try? FileManager.default.removeItem(atPath: host) }
        let made = try await sandboxed(install, GitHardening.arguments(
            git: git, directory: scratch.path, checkout: nil, settings: [],
            command: ["init", "--quiet", "--bare", "--template=", host]))
        guard made.status == 0 else { return made }
        let arguments = GitHardening.pushArguments(
            git: git, hostDirectory: host, objects: objects, url: url, commit: commit, branch: branch)
        guard PushDestination.isLocal(url) else { return try await runner.run(GitHardening.env, arguments, stdin: nil) }
        return try await sandboxed(install, arguments, also: Self.localPushPrograms)
    }

    /// Runs `env` with `arguments` in the sandbox of `install` (plus `also`, more programs
    /// it may start).
    private func sandboxed(_ install: GitInstall, _ arguments: [String], also: [String] = []) async throws -> ProcessResult {
        try await runner.run(
            GitHardening.sandbox, GitHardening.sandboxed(arguments, profile: install.profile(also: also)), stdin: nil)
    }

    /// The checkout of `directory`, and what its config and that of each of `touching` name.
    private func found(
        _ install: GitInstall, in directory: String, touching: [String] = [], history: GitHardening.History? = nil
    ) async throws -> Step<Found> {
        var found: Found
        switch try await facts(install, directory: directory, history: history) {
        case .stopped(let result): return .stopped(result)
        case .ready(let first): found = first
        }
        for place in touching {
            switch try await facts(install, directory: place) {
            case .stopped(let result): return .stopped(result)
            case .ready(let other): found.facts = found.facts.merging(other.facts)
            }
        }
        return .ready(found)
    }

    struct Found: Sendable {
        let checkout: GitHardening.Checkout
        var facts: Facts
    }

    /// The checkout `directory` is in and what its config names.
    private func facts(
        _ install: GitInstall, directory: String, history: GitHardening.History? = nil
    ) async throws -> Step<Found> {
        let found = try await sandboxed(install, GitHardening.arguments(
            git: install.git, directory: directory, checkout: nil, settings: [], command: Self.discovery, history: history))
        guard found.status == 0 else { return .stopped(found) }
        guard let gitDirectory = Self.path(found.stdout),
              let checkout = Self.checkout(directory: directory, gitDirectory: gitDirectory)
        else { return .stopped(Self.notACheckout) }
        let listed = try await sandboxed(install, GitHardening.arguments(
            git: install.git, directory: directory, checkout: checkout, settings: [], command: Self.listing, history: history))
        guard listed.status == 0 else { return .stopped(listed) }
        return .ready(Found(checkout: checkout, facts: try Self.facts(listed.stdout)))
    }

    /// The one absolute path git printed, or nil.
    static func path(_ output: Data) -> String? {
        guard output.count <= maxPathBytes, let text = String(validating: output, as: UTF8.self) else { return nil }
        let path = text.hasSuffix("\n") ? String(text.dropLast()) : text
        guard path.hasPrefix("/"), !path.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        else { return nil }
        return path
    }

    /// The checkout of `directory`, given the git directory git found from it.
    ///
    /// - A git directory named `.git` belongs to the folder it is in, which must hold
    ///   `directory`.
    /// - Any other one (a linked worktree's, a submodule's) belongs to the nearest folder at
    ///   or above `directory` with a `.git` file.
    /// - A bare repository has no checkout: nil.
    static func checkout(directory: String, gitDirectory: String) -> GitHardening.Checkout? {
        let real = realpath(directory, nil).map { pointer in
            defer { free(pointer) }
            return String(cString: pointer)
        } ?? directory
        if (gitDirectory as NSString).lastPathComponent == ".git" {
            let top = (gitDirectory as NSString).deletingLastPathComponent
            guard real == top || real.hasPrefix(top + "/") else { return nil }
            return GitHardening.Checkout(gitDirectory: gitDirectory, workTree: top)
        }
        var folder = real
        var info = stat()
        while lstat(folder + "/.git", &info) != 0 {
            guard folder != "/" else { return nil }
            folder = (folder as NSString).deletingLastPathComponent
        }
        guard info.st_mode & S_IFMT == S_IFREG else { return nil }
        return GitHardening.Checkout(gitDirectory: gitDirectory, workTree: folder)
    }

    /// `git config --list --show-scope --null`: a scope, then `key\nvalue` (or a bare key),
    /// each ended by NUL. A listing that is not that, a filter whose name is not UTF-8 and
    /// more than `maxFilters` filters all throw: nothing is run on a config that cannot be
    /// answered in full.
    static func facts(_ listing: Data) throws(GitToolError) -> Facts {
        let tokens = listing.split(separator: 0)
        guard tokens.count.isMultiple(of: 2) else { throw .unsafeConfiguration }
        var filters: Set<String> = []
        var helpers: [GitHardening.Setting] = []
        var sha256 = false
        for index in stride(from: 0, to: tokens.count, by: 2) {
            let entry = tokens[index + 1]
            let line = entry.firstIndex(of: UInt8(ascii: "\n")) ?? entry.endIndex
            let rawKey = entry[..<line]
            guard let key = String(validating: rawKey, as: UTF8.self) else {
                // Only a subsection can hold such bytes; one of a filter cannot be answered.
                guard !rawKey.starts(with: Data("filter.".utf8)) else { throw .unsafeConfiguration }
                continue
            }
            if let name = subsection(of: key, in: "filter") {
                filters.insert(name)
            } else if key == "extensions.objectformat" {
                sha256 = entry[line...].dropFirst().elementsEqual(Data("sha256".utf8))
            } else if isHelper(key), !untrustedScopes.contains(String(decoding: tokens[index], as: UTF8.self)),
                      let value = String(validating: entry[line...].dropFirst(), as: UTF8.self) {
                helpers.append(GitHardening.Setting(key: key, value: value))
            }
        }
        guard filters.count <= maxFilters else { throw .unsafeConfiguration }
        return Facts(filters: filters.sorted(), helpers: Array(helpers.prefix(maxHelpers)), sha256: sha256)
    }

    /// `name` of a `<section>.<name>.<variable>` key.
    static func subsection(of key: String, in section: String) -> String? {
        guard key.hasPrefix(section + "."), let last = key.lastIndex(of: "."),
              last > key.index(key.startIndex, offsetBy: section.count)
        else { return nil }
        return String(key[key.index(key.startIndex, offsetBy: section.count + 1)..<last])
    }

    /// `credential.helper` or `credential.<url>.helper`.
    static func isHelper(_ key: String) -> Bool {
        key.hasPrefix("credential.") && key.hasSuffix(".helper")
    }
}
