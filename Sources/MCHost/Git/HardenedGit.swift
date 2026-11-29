import Foundation

/// The one way the host starts git: every call, reading or writing, goes through `run`.
///
/// Before the command it asks git where the repository is and what its config names, then
/// runs the command with the whole `GitHardening`:
/// - the git directory is the one git found, and the work tree is the folder the host found
///   it in, so the repository's `core.worktree` cannot point a read elsewhere;
/// - every filter the config names (the repository's, and every file it includes) is made
///   empty and optional, so no clean, smudge or process program runs;
/// - no credential helper but the user's own is asked, and only by a push.
///
/// What it cannot close: the config is read just before the command, so a filter written
/// into it between the two is not yet known (see docs/technical/security.md).
struct HardenedGit: Sendable {
    /// More filters than this in one config: nothing runs.
    static let maxFilters = 512
    static let maxHelpers = 32
    static let maxPathBytes = 4_096
    static let discovery = ["rev-parse", "--absolute-git-dir"]
    static let listing = ["config", "--list", "--show-scope", "--null", "--includes"]
    /// What git itself exits with when it is not in a repository.
    static let notACheckout = ProcessResult(
        status: 128, stdout: Data(), stderr: Data("fatal: not a git checkout the app can read\n".utf8))

    let runner: any ProcessRunning
    let git: URL?

    /// What the repository's config says that the command line has to answer.
    struct Facts: Equatable, Sendable {
        /// Every `filter.<name>` of any config file, sorted.
        var filters: [String] = []
        /// The credential helpers of the user's own and the system's config, in order.
        var helpers: [GitHardening.Setting] = []

        func merging(_ other: Facts) -> Facts {
            Facts(filters: Array(Set(filters + other.filters)).sorted(), helpers: helpers)
        }
    }

    /// A step before the command: its answer, or git's own failure (then nothing else runs).
    enum Step<Value: Sendable>: Sendable {
        case ready(Value)
        case stopped(ProcessResult)
    }

    /// Runs `command` (a subcommand and its arguments) from `directory`. `touching` names
    /// other checkouts of the repository the command works in (the worktree a
    /// `worktree remove` checks), whose own config counts too.
    ///
    /// Throws when nothing could be run: no git, a directory that is not absolute, a command
    /// the host does not run, or a config it cannot answer. A directory that is not a
    /// checkout comes back as git's failure.
    func run(_ command: [String], in directory: String, touching: [String] = []) async throws -> ProcessResult {
        guard let git else { throw GitToolError.gitMissing }
        guard ([directory] + touching).allSatisfy({ $0.hasPrefix("/") }) else { throw GitToolError.invalidDirectory }
        let shaped = try GitHardening.shaped(command)
        switch try await found(git: git, in: directory, touching: touching) {
        case .stopped(let result):
            return result
        case .ready(let found):
            let arguments = GitHardening.arguments(
                git: git, directory: directory, checkout: found.checkout,
                settings: GitHardening.settings(filters: found.facts.filters, helpers: found.facts.helpers, shaped: shaped),
                command: shaped)
            return try await runner.run(GitHardening.env, arguments, stdin: nil)
        }
    }

    /// Runs a tool that starts git itself (GitHub's `gh`) from `directory`, with the
    /// hardening in its environment: the overrides, the pins and the emptied filters reach
    /// every git it starts. `environment` is the tool's own.
    ///
    /// Weaker than `run` in one way: the tool chooses its gits' arguments, so nothing adds
    /// `--no-ext-diff` or `--no-textconv` for it (`diff.external` is still overridden).
    func tool(_ tool: URL, _ arguments: [String], environment: [String], in directory: String) async throws -> ProcessResult {
        guard let git else { throw GitToolError.gitMissing }
        guard directory.hasPrefix("/") else { throw GitToolError.invalidDirectory }
        switch try await found(git: git, in: directory) {
        case .stopped(let result):
            return result
        case .ready(let found):
            let settings = GitHardening.settings(filters: found.facts.filters, helpers: found.facts.helpers, shaped: ["push"])
            let prefix = GitHardening.toolPrefix(directory: directory, checkout: found.checkout, settings: settings)
            return try await runner.run(GitHardening.env, prefix + environment + [tool.path] + arguments, stdin: nil)
        }
    }

    /// The checkout of `directory`, and what its config and that of each of `touching` name.
    private func found(git: URL, in directory: String, touching: [String] = []) async throws -> Step<Found> {
        var found: Found
        switch try await facts(git: git, directory: directory) {
        case .stopped(let result): return .stopped(result)
        case .ready(let first): found = first
        }
        for place in touching {
            switch try await facts(git: git, directory: place) {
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
    private func facts(git: URL, directory: String) async throws -> Step<Found> {
        let found = try await runner.run(
            GitHardening.env,
            GitHardening.arguments(git: git, directory: directory, checkout: nil, settings: [], command: Self.discovery),
            stdin: nil)
        guard found.status == 0 else { return .stopped(found) }
        guard let gitDirectory = Self.path(found.stdout),
              let checkout = Self.checkout(directory: directory, gitDirectory: gitDirectory)
        else { return .stopped(Self.notACheckout) }
        let listed = try await runner.run(
            GitHardening.env,
            GitHardening.arguments(git: git, directory: directory, checkout: checkout, settings: [], command: Self.listing),
            stdin: nil)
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
            } else if isHelper(key), ["system", "global"].contains(String(decoding: tokens[index], as: UTF8.self)),
                      let value = String(validating: entry[line...].dropFirst(), as: UTF8.self) {
                helpers.append(GitHardening.Setting(key: key, value: value))
            }
        }
        guard filters.count <= maxFilters else { throw .unsafeConfiguration }
        return Facts(filters: filters.sorted(), helpers: Array(helpers.prefix(maxHelpers)))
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
