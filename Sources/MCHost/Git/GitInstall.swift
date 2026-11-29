import Foundation

/// What is known about one git executable, found once: its version, and the files it is
/// made of, which are the only programs a sandboxed git may start.
struct GitInstall: Equatable, Sendable {
    /// `major.minor.patch` of `git --version`.
    struct Version: Equatable, Sendable, Comparable {
        let major: Int
        let minor: Int
        let patch: Int

        static func < (lhs: Version, rhs: Version) -> Bool {
            (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
        }

        /// The first release of each maintained line with the May 2024 security fixes. Those
        /// brought `GIT_NO_LAZY_FETCH`, which keeps a read in a partial clone from starting
        /// the remote's transport; an older git ignores the variable.
        static let firstSafe = [
            Version(major: 2, minor: 39, patch: 4), Version(major: 2, minor: 40, patch: 2),
            Version(major: 2, minor: 41, patch: 1), Version(major: 2, minor: 42, patch: 2),
            Version(major: 2, minor: 43, patch: 4), Version(major: 2, minor: 44, patch: 1),
            Version(major: 2, minor: 45, patch: 1),
        ]

        /// At least the fixed release of its own line, or newer than every such line.
        var isSafe: Bool {
            if let line = Self.firstSafe.first(where: { $0.major == major && $0.minor == minor }) { return self >= line }
            return self > Self.firstSafe[Self.firstSafe.count - 1]
        }

        /// From `git version 2.54.0 (Apple Git-157)`.
        static func parse(_ output: String) -> Version? {
            let words = output.split(whereSeparator: { $0 == " " || $0.isNewline })
            guard words.count >= 3, words[0] == "git", words[1] == "version" else { return nil }
            let numbers = words[2].split(separator: ".", omittingEmptySubsequences: false).prefix(3).map { Int($0) }
            guard numbers.count == 3, let major = numbers[0], let minor = numbers[1], let patch = numbers[2],
                  major >= 0, minor >= 0, patch >= 0
            else { return nil }
            return Version(major: major, minor: minor, patch: patch)
        }
    }

    /// The executable the host located.
    let git: URL
    /// The binary the host starts. For `/usr/bin/git`, which only finds and starts the
    /// developer tools' git (and cannot always do so inside the sandbox), it is that git.
    let binary: URL
    let version: Version
    /// Every file and folder git itself is: the binary (as named and as resolved) and its
    /// `git-core` folder.
    let programs: [String]
    let folders: [String]

    /// The sandbox profile of every git that stays on this Mac: everything is allowed but
    /// starting a program (itself, or through LaunchServices), and the only programs are
    /// `env` and git's own. A filter, hook,
    /// pager, external diff or any other program a repository's config or attributes name
    /// is refused by the kernel ("Operation not permitted"), whatever git was told. `also` names
    /// more programs, for the one git that needs them (`HardenedGit.localPushPrograms`).
    ///
    /// `writable`, when given, also keeps it from writing any file but those under the
    /// folders it names (and `/dev/null`).
    func profile(also: [String] = [], writable: [String]? = nil) -> String {
        let allowed = ([GitHardening.env.path] + programs + also).map { "(literal \"\($0)\")" } + folders.map { "(subpath \"\($0)\")" }
        let writes = writable.map { folders in
            "(deny file-write*)(allow file-write* (literal \"/dev/null\")" + folders.map { " (subpath \"\($0)\")" }.joined() + ")"
        } ?? ""
        // (`lsopen`: nor may it ask LaunchServices to open an app, a file or an address,
        // which starts a program without this process starting one.)
        return "(version 1)(allow default)(deny lsopen)(deny process-exec*)(allow process-exec* "
            + allowed.joined(separator: " ") + ")" + writes
    }
}

/// Finds a `GitInstall` once per executable. Nothing here runs in a repository.
///
/// One belongs to each `GitTools`: the composition root's runs `runner`, a real process
/// runner; a test's answers from a fake, or from installs it already knows.
actor GitInstalls {
    static let xcrun = URL(fileURLWithPath: "/usr/bin/xcrun")
    static let maxPathBytes = 1_024

    /// nil: nothing is ever asked, and only `found` is known.
    private let runner: (any ProcessRunning)?
    private var found: [URL: GitInstall] = [:]

    init(runner: any ProcessRunning) {
        self.runner = runner
    }

    /// Knows `installs` and runs nothing: any other git is missing.
    init(known installs: [GitInstall]) {
        runner = nil
        found = Dictionary(installs.map { ($0.git, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// The install of `git`. Throws `gitMissing` when git does not answer and `gitTooOld`
    /// when it is older than the releases the hardening relies on; neither is remembered.
    func install(of git: URL) async throws(GitToolError) -> GitInstall {
        if let known = found[git] { return known }
        // `/usr/bin/git` only finds and starts the developer tools' git: that one is asked and run.
        let named = git == GitTools.systemGit ? await answer(Self.xcrun, ["-f", "git"]).flatMap(Self.path) : Self.path(git.path)
        guard let named else { throw .gitMissing }
        let binary = URL(fileURLWithPath: named)
        guard let version = await answer(binary, ["--version"]).flatMap(GitInstall.Version.parse) else { throw .gitMissing }
        guard version.isSafe else { throw .gitTooOld }
        guard let core = await answer(binary, ["--exec-path"]).flatMap(Self.path) else { throw .gitMissing }
        let install = GitInstall(
            git: git, binary: binary, version: version, programs: Self.forms(of: [named]), folders: Self.forms(of: [core]))
        found[git] = install
        return install
    }

    /// stdout of a successful run from `/`, without the host's own git variables, or nil.
    private func answer(_ executable: URL, _ arguments: [String]) async -> String? {
        guard let runner else { return nil }
        let run = try? await runner.run(
            GitHardening.env, GitHardening.prefix(directory: "/") + [executable.path] + arguments, stdin: nil)
        guard let run, run.status == 0 else { return nil }
        return String(validating: run.stdout, as: UTF8.self)
    }

    /// One absolute path that can be written into a sandbox profile, and between single
    /// quotes in a command for the shell, as it is; or nil.
    static func path(_ output: String) -> String? {
        let path = output.hasSuffix("\n") ? String(output.dropLast()) : output
        guard path.hasPrefix("/"), path.utf8.count <= maxPathBytes,
              !path.unicodeScalars.contains(where: { $0.properties.generalCategory == .control || $0 == "\"" || $0 == "\\" || $0 == "'" })
        else { return nil }
        return path
    }

    /// Each path as given and as the file system resolves it (the sandbox sees the latter).
    static func forms(of paths: [String]) -> [String] {
        var all: [String] = []
        for path in paths {
            let resolved = realpath(path, nil).map { pointer in
                defer { free(pointer) }
                return String(cString: pointer)
            }
            for form in [path, resolved].compactMap({ $0 }) where !all.contains(form) && Self.path(form) != nil {
                all.append(form)
            }
        }
        return all
    }
}
