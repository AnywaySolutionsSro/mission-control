import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The git tools as the registry offers and runs them.
@Suite(.realProcesses) struct GitReadToolTests {
    static let names = ["git_log", "git_show", "git_diff", "git_branches", "git_worktrees"]
    static let registry = SupervisorTools.registry

    static func offered(_ kind: SupervisorRunKind) -> [String] {
        registry.offered(in: fullContext(kind)).map(\.name)
    }

    static func context(_ facade: (any SupervisorGitReading)?, sessions: [SessionInfo] = []) -> ToolContext {
        var context = fullContext(.chat)
        context.git = facade
        context.sessions = sessions
        context.home = "/Users/someone"
        return context
    }

    static func call(_ name: String, _ input: JSONValue = .object([:]), _ context: ToolContext) async -> ToolOutcome {
        var allowance = RunAllowance(bytes: 1 << 20, subprocesses: 4, external: 0)
        return await registry.call(name, input: input, context: context, allowance: &allowance)
    }

    @Test func toolsAreOfferedByKindAndSpendASubprocess() async {
        #expect(GitReadTools.group.tools.map(\.name) == Self.names)
        #expect(Self.offered(.summary).filter { $0.hasPrefix("git_") } == ["git_log"])
        #expect(Self.offered(.ideas).filter { $0.hasPrefix("git_") } == ["git_log", "git_show", "git_diff", "git_branches"])
        #expect(Self.offered(.chat).filter { $0.hasPrefix("git_") && $0 != "git_status" } == Self.names)
        #expect(GitReadTools.group.tools.allSatisfy { $0.isReadOnly && $0.needsProject })
        let facade = RecordingSupervisorGit()
        for name in Self.names {
            var allowance = RunAllowance(bytes: 1 << 20, subprocesses: 1, external: 0)
            let input: JSONValue = .object(["commit": .string("HEAD"), "base": .string("main")])
            _ = await Self.registry.call(name, input: name == "git_log" ? .object([:]) : input, context: Self.context(facade), allowance: &allowance)
            #expect(allowance.subprocesses == 0, "\(name)")
            #expect(await Self.registry.call(name, input: input, context: Self.context(facade), allowance: &allowance)
                == .refused(RunAllowance.noSubprocesses))
        }
    }

    @Test func theGuidanceNamesEveryToolAndSaysWhatIsNotShown() {
        let guidance = GitReadTools.group.guidance
        #expect(Self.names.allSatisfy(guidance.contains))
        #expect(guidance.contains("Uncommitted work is not shown") && guidance.contains("one path at a time"))
        #expect(SupervisorTools.registry.promptParts(in: fullContext(.summary)).guidance.contains(guidance))
    }

    @Test func withoutAGitOrAProjectTheToolsRefuseAndAskNothing() async {
        let facade = RecordingSupervisorGit()
        for name in Self.names {
            #expect(await Self.call(name, .object(["commit": .string("HEAD"), "base": .string("main")]), Self.context(nil))
                == .refused(GitReadTools.noGit.reason))
            var projectless = Self.context(facade)
            projectless.files = nil
            #expect(await Self.call(name, .object([:]), projectless) == .refused("unknown tool or missing arguments"))
            guard let tool = Self.registry.tool(named: name), case .read(let read) = tool.handler else {
                Issue.record("\(name) is not a read tool")
                continue
            }
            #expect(await read(.object([:]), projectless) == .failure(GitReadTools.noGit))
        }
        #expect(facade.requests.isEmpty)
    }

    @Test func argumentsReachGitAsGivenAndInTheProjectRoot() async {
        let facade = RecordingSupervisorGit()
        let context = Self.context(facade)
        _ = await Self.call("git_log", .object([
            "ref": .string("main"), "since": .string("v1"), "path": .string("Sources/A.swift"), "limit": .number(7), "skip": .number(2),
        ]), context)
        _ = await Self.call("git_log", .object(["ref": .null, "limit": .null]), context)
        _ = await Self.call("git_show", .object(["commit": .string("HEAD~2"), "path": .string("a.txt")]), context)
        _ = await Self.call("git_show", .object(["commit": .string("v1.0")]), context)
        _ = await Self.call("git_branches", .object([:]), context)
        _ = await Self.call("git_worktrees", .object([:]), context)
        let tip = RecordingSupervisorGit.tip
        #expect(facade.requests.filter(RecordingSupervisorGit.isShape).map(\.revisions) == [["main"], ["HEAD"], ["HEAD~2"], ["v1.0"]])
        #expect(facade.reads == [
            SupervisorGit.logRequest(ref: tip, since: "v1", path: "Sources/A.swift", limit: 7, skip: 2),
            SupervisorGit.logRequest(ref: tip, since: nil, path: nil, limit: 20, skip: 0),
            SupervisorGit.showRequest(commit: tip, path: "a.txt"), SupervisorGit.showRequest(commit: tip, path: nil),
            SupervisorGit.branchesRequest, SupervisorGit.worktreesRequest,
        ])
    }

    @Test func aDiffAsksForTheMergeBaseThenTheDiff() async {
        let facade = RecordingSupervisorGit { $0.subcommand == .mergeBase ? .success(SupervisorGitTests.shaA + "\n") : .success("1\t0\ta.txt\n") }
        #expect(await Self.call("git_diff", .object(["base": .string("main")]), Self.context(facade))
            == .text("changes on HEAD since it left main (at aaaaaaaaaaaa)\na.txt | +1 -0\n1 file changed"))
        #expect(facade.requests.first == SupervisorGit.shapeRequest("HEAD"))
        #expect(facade.reads == [SupervisorGit.mergeBaseRequest(base: "main"), SupervisorGit.diffRequest(from: SupervisorGitTests.shaA, path: nil)])
    }

    @Test func refusalsReachTheModelInWordsAndNothingIsAsked() async {
        let facade = RecordingSupervisorGit()
        let context = Self.context(facade)
        let cases: [(String, JSONValue, String)] = [
            ("git_log", .object(["ref": .string("--output=/tmp/x")]), "refused: not a branch, tag or commit name"),
            ("git_log", .object(["since": .string("a..b")]), "refused: not a branch, tag or commit name"),
            ("git_log", .object(["path": .string(".env")]), "refused: the path may hold secrets"),
            ("git_show", .object([:]), "refused: not a branch, tag or commit name"),
            ("git_show", .object(["commit": .string("HEAD^@")]), "refused: not a branch, tag or commit name"),
            ("git_show", .object(["commit": .string("HEAD"), "path": .string("../x")]), "refused: not a path of one file in the project"),
            ("git_show", .object(["commit": .string("HEAD"), "path": .string("config/id_rsa")]), "refused: the path may hold secrets"),
            ("git_diff", .object([:]), "refused: uncommitted work is not readable; name a base branch, tag or commit"),
            ("git_diff", .object(["base": .string(":0:a.txt")]), "refused: not a branch, tag or commit name"),
            ("git_show", .object(["commit": .string("stash")]), "refused: a stash holds uncommitted work, which is not readable"),
            ("git_log", .object(["ref": .string("refs/stash~1")]), "refused: a stash holds uncommitted work, which is not readable"),
            ("git_show", .object(["commit": .string("HEAD"), "path": .string("src/")]), "refused: not a path of one file in the project"),
            ("git_log", .object(["ref": .number(3)]), "unknown tool or missing arguments"),
            ("git_log", .object(["limit": .string("9")]), "unknown tool or missing arguments"),
            ("git_show", .object(["commit": .array([.string("HEAD")])]), "unknown tool or missing arguments"),
            ("git_diff", .object(["base": .string("main"), "path": .bool(true)]), "unknown tool or missing arguments"),
            ("git_log", .string("HEAD"), "refused: not a branch, tag or commit name"),
        ]
        for (name, input, reason) in cases.dropLast() {
            #expect(await Self.call(name, input, context) == .refused(reason), "\(name) \(input)")
        }
        #expect(facade.requests.isEmpty)
        // Input that is no object has no arguments: the defaults apply.
        #expect(await Self.call("git_log", .string("HEAD"), context) == .text("(no commits)"))
    }

    @Test func aRunnerFailureIsUnavailableWithNoGitText() async {
        let throwing = Self.context(HardenedSupervisorGit(runner: ThrowingRunner(), tools: .fake))
        let failing = Self.context(HardenedSupervisorGit(runner: SupervisorFakeGit { _ in
            ProcessResult(status: 128, stdout: Data("partial output".utf8), stderr: Data("fatal: secret detail".utf8))
        }, tools: .fake))
        for context in [throwing, failing] {
            for name in Self.names {
                let outcome = await Self.call(name, .object(["commit": .string("HEAD"), "base": .string("main")]), context)
                guard case .refused(let reason) = outcome else {
                    Issue.record("\(name) answered: \(outcome)")
                    continue
                }
                #expect(reason.hasPrefix("refused: ") && !reason.contains("fatal") && !reason.contains("partial"))
            }
        }
    }

    @Test func everyCommandRunsHardenedInTheRoot() async {
        let runner = SupervisorFakeGit { _ in ProcessResult(status: 0, stdout: Data(), stderr: Data()) }
        let context = Self.context(HardenedSupervisorGit(runner: runner, tools: .fake))
        _ = await Self.call("git_branches", .object([:]), context)
        _ = await Self.call("git_log", .object([:]), context)
        let root = URL(fileURLWithPath: context.files?.root ?? "")
        #expect(!runner.recorded.isEmpty)
        // GH1: each goes through `HardenedGit`: in the sandbox, from the root, pinned to it.
        for call in runner.recorded {
            #expect(call[0] == GitHardening.sandbox.path && call[1] == "-p" && call[3] == GitHardening.env.path)
            #expect(Array(call[4...5]) == ["-C", root.path] && call.contains("--no-pager"))
            #expect(call.contains("--work-tree=" + root.path) && call.contains { $0.hasPrefix("GIT_CEILING_DIRECTORIES=") })
            #expect(GitHardening.overrides.allSatisfy(call.contains))
            #expect(!call.contains("/usr/bin/git"))
        }
    }

    @Test func aWorktreeIsMatchedToTheSessionThatWorksThere() async {
        let raw = "feat\u{1f}abc1234\u{1f}/Users/someone/wt/S-1\u{0}\nmain\u{1f}def5678\u{1f}/Users/someone/demo\u{0}\n"
            + "fake\u{1f}0000000\u{1f}/tmp/elsewhere/S-1\u{0}\n"
        let facade = RecordingSupervisorGit(respond: { _ in .success(raw) })
        func session(_ id: String, _ name: String) -> SessionInfo {
            SessionInfo(id: id, name: name, projectPath: "/p", status: .working, lastActivity: Date(), task: nil)
        }
        let sessions = [session("S-1", "fix-login"), session("S-2", "second-in-the-same-place"), session("S-3", "no-worktree")]
        var context = Self.context(facade, sessions: sessions)
        context.app.sessionDirectory = { id in id == "S-3" ? nil : "/Users/someone/wt/S-1" }
        let outcome = await Self.call("git_worktrees", .object([:]), context)
        // A folder that only carries the session's id in its name is not that session's.
        #expect(outcome == .text(
            "~/wt/S-1 · feat · abc1234 · session \(sessions[0].displayName)\n~/demo · main · def5678\n/tmp/elsewhere/S-1 · fake · 0000000"))
        // Without the engine's word, no session is named.
        #expect(await Self.call("git_worktrees", .object([:]), Self.context(facade, sessions: sessions))
            == .text("~/wt/S-1 · feat · abc1234\n~/demo · main · def5678\n/tmp/elsewhere/S-1 · fake · 0000000"))
    }

    @Test func thePathArgumentSaysQuotedNamesCannotBePassed() {
        for name in ["git_log", "git_show", "git_diff"] {
            let description = Self.registry.tool(named: name)?.inputSchema["properties"]?["path"]?["description"]?.stringValue
            #expect(description?.contains("in quotes cannot be passed") == true)
        }
    }
}
