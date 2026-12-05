import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// G9: the exact argument vectors, branch names and the tools they run.
@Suite(.realProcesses) struct GitCommandTests {
    @Test func everyCommandIsExactlyThis() {
        #expect(GitCommands.status == ["status", "--porcelain=v2", "--branch", "-z", "--untracked-files=normal"])
        #expect(GitCommands.log == ["log", "-n", "10", "--no-color", "--format=%h%x1f%s%x1f%an%x1f%ct%x1e"])
        #expect(GitCommands.head == ["rev-parse", "--verify", "--quiet", "HEAD^{commit}"])
        #expect(GitCommands.worktreeAdd(branch: "mc/a-b", path: "/w/x", base: "abc")
            == ["worktree", "add", "-b", "mc/a-b", "/w/x", "abc"])
        #expect(GitCommands.worktreeRemove(path: "/w/x") == ["worktree", "remove", "/w/x"])
        #expect(GitCommands.deleteMergedBranch("mc/a") == ["branch", "-d", "mc/a"])
        #expect(GitCommands.unmergedCount(branch: "mc/a") == ["rev-list", "--count", "HEAD..refs/heads/mc/a"])
        let commit = "0123456789abcdef0123456789abcdef01234567"
        #expect(GitCommands.shownPush(destination: "https://example.com/o/r.git", branch: "mc/a", commit: commit)
            == ["push", "https://example.com/o/r.git", commit + ":refs/heads/mc/a"])
        #expect(GitCommands.trackPushed(branch: "mc/a", commit: commit) == ["update-ref", "--no-deref", "refs/remotes/origin/mc/a", commit])
        #expect(GitCommands.setUpstream(branch: "mc/a") == ["branch", "--set-upstream-to=origin/mc/a", "mc/a"])
        #expect(GitCommands.pushURL == ["remote", "get-url", "--push", "--all", "origin"])
        #expect(GitCommands.defaultBranch == ["symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"])
        #expect(GitCommands.ghRepository == ["repo", "view", "--json", "nameWithOwner,visibility"])
        #expect(GitCommands.ghAuthStatus == ["auth", "status", "--hostname", "github.com"])
        #expect(GitCommands.ghPullRequest(branch: "mc/a") == [
            "pr", "view", "mc/a", "--json", "number,title,state,url,isDraft,reviewDecision,mergeable,statusCheckRollup",
        ])
        #expect(GitCommands.ghCreateDraft(repository: "o/r", branch: "mc/a")
            == ["pr", "create", "--fill", "--draft", "--repo", "o/r", "--head", "mc/a"])
        let all = [
            GitCommands.worktreeRemove(path: "/w"), GitCommands.shownPush(destination: "/o.git", branch: "b", commit: commit),
            GitCommands.ghCreateDraft(repository: "o/r", branch: "b"),
        ]
        #expect(!all.joined().contains { $0.contains("force") || $0 == "-D" || $0 == "-f" || $0.contains("merge") })
    }

    @Test func branchNamesComeFromTheSessionAndTitle() {
        #expect(BranchName.make(sessionId: "3F2A9C1B-0000-4000", title: "Fix the login bug!") == "mc/3f2a9c1b-fix-the-login-bug")
        #expect(BranchName.make(sessionId: "abc", title: "🙂 ") == "mc/abc-session")
        #expect(BranchName.make(sessionId: "--", title: "x") == "mc/x")
        let long = BranchName.make(sessionId: "12345678", title: String(repeating: "word ", count: 20))
        #expect(long == "mc/12345678-word-word-word-word-word-word-wo")
        #expect(BranchName.isSafe(long))
    }

    @Test(arguments: ["main", "mc/abc-fix", "feature/x.y_z", "v1.2", "a"])
    func safeBranches(_ name: String) {
        #expect(BranchName.isSafe(name))
    }

    @Test(arguments: [
        "", "-f", "+main", ".hidden", "/abs", "end/", "end.", "a..b", "a//b", "a/.b", "x.lock", "x.lock/y", "HEAD",
        "a b", "a:b", "a@{1}", "a~1", "a^", "a\u{0}b", "é", String(repeating: "a", count: 201),
    ])
    func unsafeBranches(_ name: String) {
        #expect(!BranchName.isSafe(name))
    }

    @Test func commitHashes() {
        #expect(CommitHash.isValid(String(repeating: "a", count: 40)))
        #expect(CommitHash.isValid(String(repeating: "0", count: 64)))
        #expect(!CommitHash.isValid(String(repeating: "A", count: 40)))
        #expect(!CommitHash.isValid("abc"))
    }

    // MARK: Tools

    @Test func theFirstExecutableCandidateIsUsed() {
        let tools = GitTools.locate(lookup: NoProcessRunner(), isExecutable: { $0 == "/opt/homebrew/bin/git" || $0 == "/usr/local/bin/gh" })
        #expect(tools == GitTools(git: URL(fileURLWithPath: "/opt/homebrew/bin/git"), gh: URL(fileURLWithPath: "/usr/local/bin/gh"), installs: GitFixture.installs))
        #expect(GitTools.locate(lookup: NoProcessRunner(), isExecutable: { _ in false }) == .none)
    }

    @Test func locatingRunsNothingAndItsInstallIsLearnedThroughTheLookup() async throws {
        let lookup = RecordingRunner { args in
            if args.last == "--version" { return .ok("git version 2.50.1\n") }
            if args.last == "--exec-path" { return .ok("/opt/homebrew/libexec/git-core\n") }
            return .fail("unexpected")
        }
        let tools = GitTools.locate(lookup: lookup, isExecutable: { $0 == "/opt/homebrew/bin/git" })
        #expect(lookup.calls.isEmpty)
        let install = try await tools.installs.install(of: try #require(tools.git))
        #expect(install.version == GitInstall.Version(major: 2, minor: 50, patch: 1))
        #expect(lookup.calls.count == 2)
    }

    @Test func aCandidateIsTakenOnlyWhenItIsAFileThatMayRun() throws {
        let folder = URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("mc-exec-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let tool = folder.appendingPathComponent("tool").path
        #expect(!GitTools.isExecutableFile(tool))
        try Data("#!/bin/sh\n".utf8).write(to: URL(fileURLWithPath: tool))
        #expect(!GitTools.isExecutableFile(tool))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool)
        #expect(GitTools.isExecutableFile(tool))
    }

    @Test func noToolsAndKnownInstallsRunNothing() async throws {
        await #expect(throws: GitToolError.gitMissing) {
            try await HardenedGit(runner: NoProcessRunner(), tools: .none).run(["status"], in: "/p")
        }
        let known = GitInstalls(known: [GitInstall.fake()])
        #expect(try await known.install(of: GitTools.systemGit) == GitInstall.fake())
        await #expect(throws: GitToolError.gitMissing) { try await known.install(of: URL(fileURLWithPath: "/opt/homebrew/bin/git")) }
        // Two installs named for one git: the first is the one known.
        let other = GitInstall(
            git: GitTools.systemGit, binary: URL(fileURLWithPath: "/other/bin/git"), version: GitInstall.Version(major: 2, minor: 51, patch: 0),
            programs: [], folders: [])
        #expect(try await GitInstalls(known: [GitInstall.fake(), other]).install(of: GitTools.systemGit) == GitInstall.fake())
    }

    @Test func toolsRunThroughEnvInTheDirectoryWithAFixedEnvironment() async throws {
        let runner = RecordingRunner { GitPreflight.answer($0) ?? .ok() }
        let git = GitRunner(
            runner: runner,
            tools: GitTools(git: GitTools.systemGit, gh: URL(fileURLWithPath: "/opt/homebrew/bin/gh"), installs: GitFixture.installs))
        _ = try await git.git(["status"], in: "/repo dir")
        _ = try await git.gh(["auth", "status"], in: "/repo dir")
        // git and gh both run in the sandbox.
        #expect(runner.executables == Array(repeating: "/usr/bin/sandbox-exec", count: 6))
        // Each asks git where the checkout is and what its config names, then runs.
        #expect(runner.calls.prefix(5).map { GitPreflight.command($0) } == [
            HardenedGit.discovery, HardenedGit.listing, ["status", "--ignore-submodules=dirty"],
            HardenedGit.discovery, HardenedGit.listing,
        ])
        let status = runner.calls[2]
        #expect(status[0] == "-p" && status[1].hasPrefix("(version 1)(allow default)(deny lsopen)(deny process-exec*)"))
        #expect(Array(status[2...4]) == ["/usr/bin/env", "-C", "/repo dir"])
        #expect(Array(status.suffix(4)) == ["--git-dir=/repo dir/.git", "--work-tree=/repo dir", "status", "--ignore-submodules=dirty"])
        let gh = runner.calls[5]
        #expect(gh[0] == "-p" && gh[1].contains("(literal \"/opt/homebrew/bin/gh\")") && gh[1].contains("(literal \"/usr/bin/security\")"))
        #expect(Array(gh[2...4]) == ["/usr/bin/env", "-C", "/repo dir"])
        #expect(Array(gh.suffix(8)) == GitRunner.ghEnvironment + ["/opt/homebrew/bin/gh", "auth", "status"])
        #expect(gh.contains("GIT_DIR=/repo dir/.git") && gh.contains("GIT_WORK_TREE=/repo dir"))
        // gh's own gits are the git the host runs, first on its PATH; never the shim.
        #expect(gh.contains { $0.hasPrefix("PATH=/") && $0.hasSuffix(":/usr/bin:/bin:/usr/sbin:/sbin") } && !gh.contains("/usr/bin/git"))
        #expect(GitTools(git: nil, gh: nil, installs: GitInstalls(known: [])).ghPrograms == ["/usr/bin/security"])
    }

    @Test func missingToolsAndRelativeDirectoriesRunNothing() async {
        let runner = RecordingRunner()
        let none = GitRunner(runner: runner, tools: GitTools(git: nil, gh: nil, installs: GitInstalls(known: [])))
        await #expect(throws: GitToolError.gitMissing) { try await none.git(["status"], in: "/r") }
        await #expect(throws: GitToolError.ghMissing) { try await none.gh(["pr"], in: "/r") }
        let ghOnly = GitRunner(runner: runner, tools: GitTools(git: nil, gh: URL(fileURLWithPath: "/h"), installs: GitInstalls(known: [])))
        await #expect(throws: GitToolError.gitMissing) { try await ghOnly.gh(["pr"], in: "/r") }
        let some = GitRunner(runner: runner, tools: GitTools(git: URL(fileURLWithPath: "/g"), gh: URL(fileURLWithPath: "/h"), installs: GitFixture.installs))
        await #expect(throws: GitToolError.invalidDirectory) { try await some.git(["status"], in: "relative") }
        await #expect(throws: GitToolError.invalidDirectory) { try await some.git(["status"], in: "/r", touching: ["w"]) }
        await #expect(throws: GitToolError.invalidDirectory) { try await some.gh(["pr"], in: "~/r") }
        #expect(runner.calls.isEmpty)
    }

    // MARK: Confirmations

    @Test func aTokenWorksOnceAndOnlyBeforeItExpires() throws {
        let now = Date(timeIntervalSince1970: 1_000)
        let action = PendingGitAction(
            action: .push, target: .project(path: "/p"), directory: "/p", branch: "main",
            command: ["git", "push", "-u", "origin", "main"], expiresAt: now.addingTimeInterval(120))
        var tokens = GitConfirmations()
        let token = tokens.issue(action)
        #expect(tokens.redeem(UUID(), now: now) == nil)
        #expect(tokens.redeem(token, now: now) == action)
        #expect(tokens.redeem(token, now: now) == nil)
        let late = tokens.issue(action)
        #expect(tokens.redeem(late, now: now.addingTimeInterval(120)) == nil)
        // An expired attempt still spends it.
        #expect(tokens.redeem(late, now: now) == nil)
        #expect(tokens.count == 0)
    }

    @Test func onlyTheNewestTokensAreKept() {
        let action = PendingGitAction(
            action: .createDraftPR, target: .session(id: "s"), directory: "/p", branch: "b", command: [], expiresAt: .distantFuture)
        var tokens = GitConfirmations()
        let first = tokens.issue(action)
        let rest = (0..<GitConfirmations.maxPending).map { _ in tokens.issue(action) }
        #expect(tokens.count == GitConfirmations.maxPending)
        #expect(tokens.redeem(first, now: .distantPast) == nil)
        #expect(tokens.redeem(rest[0], now: .distantPast) == action)
    }
}

/// Records each call's executable and arguments; answers from a closure (or throws).
final class RecordingRunner: ProcessRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [(String, [String])] = []
    private let respond: @Sendable ([String]) throws -> ProcessResult

    init(respond: @escaping @Sendable ([String]) throws -> ProcessResult = { _ in ProcessResult(status: 0, stdout: Data(), stderr: Data()) }) {
        self.respond = respond
    }

    var calls: [[String]] { lock.withLock { recorded.map(\.1) } }
    var executables: [String] { lock.withLock { recorded.map(\.0) } }

    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        lock.withLock { recorded.append((executable.path, args)) }
        return try respond(args)
    }
}

extension ProcessResult {
    static func ok(_ stdout: String = "") -> ProcessResult {
        ProcessResult(status: 0, stdout: Data(stdout.utf8), stderr: Data())
    }

    static func fail(_ stderr: String = "", status: Int32 = 1) -> ProcessResult {
        ProcessResult(status: status, stdout: Data(), stderr: Data(stderr.utf8))
    }
}
