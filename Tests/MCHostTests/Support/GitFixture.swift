import Foundation
import MCProtocol
@testable import MCHost

/// Temporary git repositories (with a bare `origin`), a fake `gh`, and a `GitService` on a
/// temporary host folder. Nothing here touches the user's repositories or GitHub.
struct GitFixture {
    let base: URL
    let hostRoot: URL
    let repo: String
    let origin: String
    let ghLog: URL
    let ghDir: URL
    static let git = URL(fileURLWithPath: "/usr/bin/git")
    /// The fake `gh` is a shell script: what its sandbox must let it start, besides git.
    static let ghPrograms = ["/bin/sh", "/bin/bash", "/bin/dash", "/bin/cat"]

    /// `gh` answers from files in `ghDir`: `auth-status` (exit code), `pr-view.json` and
    /// `pr-view.status`, `pr-create.out`, `repo-view.json` (default: private `o/r`); every
    /// call's arguments are appended to `gh.log`.
    init(withGh: Bool = true, commit: Bool = true) throws {
        base = URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("mc-git-" + UUID().uuidString.prefix(8))
        hostRoot = base.appendingPathComponent("host")
        ghDir = base.appendingPathComponent("gh")
        ghLog = ghDir.appendingPathComponent("gh.log")
        repo = base.appendingPathComponent("projects/demo").path
        origin = base.appendingPathComponent("origin.git").path
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: ghDir, withIntermediateDirectories: true)
        try HostPaths(root: hostRoot).prepare()
        try run(["init", "-q", "-b", "main", repo])
        for (key, value) in [("user.name", "Test"), ("user.email", "t@example.com"), ("commit.gpgsign", "false")] {
            try git(["config", key, value])
        }
        if commit {
            try write("README.md", "hello\n")
            try git(["add", "."])
            try git(["commit", "-q", "-m", "First"])
        }
        try run(["init", "-q", "--bare", origin])
        try git(["remote", "add", "origin", origin])
        if withGh { try installGh() }
    }

    var gh: URL { ghDir.appendingPathComponent("gh") }

    /// The branch the publishing tests work on: the app never publishes `main`.
    static let workBranch = "mc/work"

    /// Checks out `workBranch` (new) and returns HEAD's full hash.
    @discardableResult
    func startWork(in directory: String? = nil) throws -> String {
        try git(["checkout", "-q", "-b", Self.workBranch], in: directory)
        return try git(["rev-parse", "HEAD"], in: directory)
    }

    func installGh() throws {
        let script = """
        #!/bin/sh
        d="\(ghDir.path)"
        echo "$(pwd -P)|$*" >> "$d/gh.log"
        case "$1 $2" in
          "auth status") exit "$(cat "$d/auth-status" 2>/dev/null || echo 0)" ;;
          "pr view")
            if [ -f "$d/pr-view.json" ]; then cat "$d/pr-view.json"; exit 0; fi
            echo "no pull requests found for branch \\"$3\\"" >&2; exit 1 ;;
          "pr create") cat "$d/pr-create.out" 2>/dev/null; exit "$(cat "$d/pr-create.status" 2>/dev/null || echo 0)" ;;
          "repo view")
            if [ -f "$d/repo-view.json" ]; then cat "$d/repo-view.json"; else echo '{"nameWithOwner":"o/r","visibility":"PRIVATE"}'; fi
            exit "$(cat "$d/repo-view.status" 2>/dev/null || echo 0)" ;;
        esac
        exit 2
        """
        try script.write(to: gh, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gh.path)
    }

    func setGh(_ name: String, _ contents: String) throws {
        try contents.write(to: ghDir.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    var ghCalls: [String] {
        ((try? String(contentsOf: ghLog, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    func service(
        gh: Bool = true, reader: (any ProcessRunning)? = nil, writer: (any ProcessRunning)? = nil,
        clock: @escaping @Sendable () -> Date = { Date() }, log: @escaping @Sendable (String) -> Void = { _ in }
    ) -> GitService {
        GitService(
            hostRoot: hostRoot, tools: Self.tools(gh: gh ? self.gh : nil),
            reader: reader, writer: writer, clock: clock, log: log)
    }

    func write(_ name: String, _ text: String, in directory: String? = nil) throws {
        try text.write(toFile: (directory ?? repo) + "/" + name, atomically: true, encoding: .utf8)
    }

    @discardableResult
    func git(_ args: [String], in directory: String? = nil) throws -> String {
        try run(["-C", directory ?? repo] + args)
    }

    @discardableResult
    func run(_ args: [String]) throws -> String {
        let process = Process()
        process.executableURL = Self.git
        process.arguments = ["-c", "commit.gpgsign=false", "-c", "init.defaultBranch=main"] + args
        let out = Pipe()
        process.standardOutput = out
        process.standardError = Pipe()
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw FixtureError.gitFailed(args) }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func commit(_ message: String, in directory: String) throws {
        try write(message + ".txt", message, in: directory)
        try git(["add", "."], in: directory)
        try git(["-c", "user.name=T", "-c", "user.email=t@e", "commit", "-q", "-m", message], in: directory)
    }

    func branches() throws -> [String] {
        try git(["branch", "--format=%(refname:short)"]).split(separator: "\n").map(String.init)
    }

    func cleanup() {
        // Worktrees made under the host folder go with it.
        try? FileManager.default.removeItem(at: base)
    }

    enum FixtureError: Error { case gitFailed([String]) }
}

/// Throws on every call.
struct FailingRunner: ProcessRunning {
    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        throw ProcessRunnerError.timedOut
    }
}

/// Collects log lines.
final class GitLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    var lines: [String] { lock.withLock { stored } }
    func append(_ line: String) { lock.withLock { stored.append(line) } }
    func contains(_ text: String) -> Bool { lines.contains { $0.contains(text) } }
}

extension GitFixture {
    /// The real git's installs, learned by a real runner: only for suites that opt in to
    /// real processes (`.realProcesses`). Anywhere else the tripwire refuses the lookup.
    static let installs = GitInstalls(runner: SystemProcessRunner(timeout: .seconds(15), outputLimit: 1 << 16))

    /// The real git, learned through `installs`.
    static func tools(gh: URL? = nil, ghPrograms: [String] = GitFixture.ghPrograms) -> GitTools {
        GitTools(git: git, gh: gh, ghPrograms: ghPrograms, installs: installs)
    }
}

extension GitInstall {
    /// A made-up install of `git`, for a test whose runner is a fake. Like the developer
    /// tools' git, its binary is not the path the host located.
    static func fake(_ git: URL = GitTools.systemGit) -> GitInstall {
        let binary = "/dev/tools/usr/bin/git"
        return GitInstall(
            git: git, binary: URL(fileURLWithPath: binary), version: GitInstall.Version(major: 2, minor: 50, patch: 1),
            programs: [binary], folders: ["/dev/tools/usr/libexec/git-core"])
    }
}

extension GitTools {
    /// `/usr/bin/git` with a made-up install (`GitInstall.fake`): the git of a test whose
    /// runner is a fake. Nothing runs to learn it.
    static var fake: GitTools {
        GitTools(git: systemGit, gh: nil, installs: GitInstalls(known: [GitInstall.fake()]))
    }
}

/// A real runner that opens the tripwire (`RealProcesses.allowing`) only while one of its
/// own calls runs: the seam through which a test whose subject is a real repository runs
/// git. The opening is process-wide while the call runs, so a process another test starts
/// at that moment is not refused; between its calls, everything is.
struct RealGitRunner: ProcessRunning {
    let real = SystemProcessRunner(timeout: .seconds(30))

    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        try await RealProcesses.allowing { try await real.run(executable, args, stdin: stdin) }
    }

    /// The real git, with its install learned through this runner too.
    static let tools = GitTools(git: GitFixture.git, gh: nil, installs: GitInstalls(runner: RealGitRunner()))
}
