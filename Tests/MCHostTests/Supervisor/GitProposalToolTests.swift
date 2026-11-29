import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// `propose_git_action`: the supervisor names a git action and its target; nothing runs.
@Suite struct GitProposalToolTests {
    static let live = "00000000-0000-4000-8000-000000000001"
    static let other = "00000000-0000-4000-8000-000000000002"
    static let kept = "00000000-0000-4000-8000-000000000003"

    static func info(problem: String? = nil, kept: [String] = [GitProposalToolTests.kept]) -> GitInfo {
        GitInfo(
            target: .project(path: "/p"), branch: "main", headSha: "abc1234", upstream: nil, ahead: 0, behind: 0,
            changedFiles: 0, commits: [], pullRequest: nil, checks: [], github: .available, githubProblem: nil,
            worktreePath: nil,
            keptWorktrees: kept.map {
                KeptWorktree(sessionId: $0, branch: "mc/x", path: "/w/" + $0, changedFiles: 0, unmergedCommits: 1)
            },
            problem: problem, refreshedAt: Date(timeIntervalSince1970: 0))
    }

    static func session(_ id: String, project: String) -> SessionInfo {
        SessionInfo(id: id, name: "s", projectPath: project, status: .working, lastActivity: Date(timeIntervalSince1970: 0), task: nil)
    }

    static func context(git: GitInfo? = info(), allowsProposals: Bool = true, files: Bool = true) -> ToolContext {
        var context = ToolContext(kind: .chat, allowsProposals: allowsProposals)
        context.files = files ? ProjectFiles(root: URL(fileURLWithPath: NSTemporaryDirectory())) : nil
        context.projectPath = "/p"
        context.isProjectThread = true
        context.sessions = [session(live, project: "/p"), session(other, project: "/q")]
        context.app = SupervisorAppAccess(git: { _ in
            Issue.record("the proposal must not read GitHub")
            return nil
        })
        context.app.gitState = { $0 == "/p" ? git : nil }
        return context
    }

    func propose(_ fields: [String: JSONValue], _ context: ToolContext = GitProposalToolTests.context()) async
        -> Result<ThreadAction, ToolRefusal> {
        await GitProposalTools.propose(.object(fields), context)
    }

    @Test func aPushOfTheProjectIsProposed() async {
        #expect(await propose(["action": "push"]) == .success(.gitAction(target: .project(path: "/p"), action: .push)))
        #expect(await propose(["action": "createDraftPR", "sessionId": .null])
            == .success(.gitAction(target: .project(path: "/p"), action: .createDraftPR)))
    }

    @Test func aSessionOfThisProjectIsATarget() async {
        #expect(await propose(["action": "push", "sessionId": .string(Self.live)])
            == .success(.gitAction(target: .session(id: Self.live), action: .push)))
        #expect(await propose(["action": "createDraftPR", "sessionId": .string(Self.live)])
            == .success(.gitAction(target: .session(id: Self.live), action: .createDraftPR)))
    }

    @Test func anUnknownActionIsRefused() async {
        let refused = Result<ThreadAction, ToolRefusal>.failure(
            ToolRefusal("refused: the action must be push, createDraftPR or removeWorktree"))
        #expect(await propose(["action": "forcePush"]) == refused)
        for hostile: JSONValue in ["", "PUSH", "push ", "--force", .number(1), .null, .array(["push"])] {
            #expect(await propose(["action": hostile]) == refused)
        }
        #expect(await propose([:]) == refused)
    }

    @Test func aSessionOfAnotherProjectIsRefused() async {
        let refused = Result<ThreadAction, ToolRefusal>.failure(ToolRefusal("refused: no session of this project has that id"))
        #expect(await propose(["action": "push", "sessionId": .string(Self.other)]) == refused)
        let hostile: [JSONValue] = [
            "", "nope", .string("../" + Self.live), .string("-" + Self.live), .string(Self.live + "\u{1B}"), .string(String(repeating: "a", count: 129)),
            "🐙", "e\u{301}", .number(1), .array([.string(Self.live)]),
        ]
        for id in hostile {
            #expect(await propose(["action": "createDraftPR", "sessionId": id]) == refused)
        }
    }

    @Test func onlyAKeptWorktreeCanBeProposedForRemoval() async {
        let refused = Result<ThreadAction, ToolRefusal>.failure(ToolRefusal("refused: that session has no kept worktree"))
        #expect(await propose(["action": "removeWorktree", "sessionId": .string(Self.live)]) == refused)
        #expect(await propose(["action": "removeWorktree", "sessionId": ""]) == refused)
        #expect(await propose(["action": "removeWorktree", "sessionId": .number(3)]) == refused)
        #expect(await propose(["action": "removeWorktree", "sessionId": .string(String(repeating: "a", count: 129))]) == refused)
        #expect(await propose(["action": "removeWorktree", "sessionId": .string(Self.kept)])
            == .success(.gitAction(target: .session(id: Self.kept), action: .removeWorktree)))
        #expect(await propose(["action": "removeWorktree"])
            == .failure(ToolRefusal("refused: give the session whose kept worktree to remove")))
    }

    /// A kept worktree past the first 512 the host lists is not looked for.
    @Test func theKeptListIsSearchedWithinItsBound() async {
        let many = (0..<513).map { "k-\($0)" }
        let context = Self.context(git: Self.info(kept: many))
        #expect(await propose(["action": "removeWorktree", "sessionId": "k-511"], context)
            == .success(.gitAction(target: .session(id: "k-511"), action: .removeWorktree)))
        #expect(await propose(["action": "removeWorktree", "sessionId": "k-512"], context)
            == .failure(ToolRefusal("refused: that session has no kept worktree")))
    }

    @Test func unreadableGitStateIsRefused() async {
        let refused = Result<ThreadAction, ToolRefusal>.failure(ToolRefusal("refused: the project's git state can't be read"))
        #expect(await propose(["action": "push"], Self.context(git: nil)) == refused)
        #expect(await propose(["action": "push"], Self.context(git: Self.info(problem: "not a git repository"))) == refused)
        #expect(await propose(["action": "removeWorktree", "sessionId": .string(Self.kept)],
                              Self.context(git: Self.info(problem: "git missing"))) == refused)
    }

    @Test func theToolIsNotOfferedToThePanel() throws {
        let tool = try #require(SupervisorTools.registry.tool(named: "propose_git_action"))
        #expect(tool.isOffered(in: Self.context()))
        // The panel as it runs: proposals off, panel proposals on, with or without a project's files.
        for files in [true, false] {
            var panel = Self.context(allowsProposals: false, files: files)
            panel.isProjectThread = false
            panel.allowsPanelProposals = true
            #expect(!tool.isOffered(in: panel))
            #expect(!SupervisorTools.registry.offered(in: panel).map(\.name).contains("propose_git_action"))
        }
        var summary = Self.context()
        summary.kind = .summary
        #expect(!tool.isOffered(in: summary))
        #expect(!tool.worksInPanel && !tool.isReadOnly)
        guard case .subprocess = tool.cost else { Issue.record("the git read is not paid for"); return }
    }

    /// Through the registry: the outcome is a proposal, never text. The git read is paid from
    /// the git allowance, never from the two GitHub reads, so it works after them.
    @Test func theRegistryYieldsAProposal() async {
        var allowance = RunAllowance(kind: .chat)
        allowance.external = 0
        let outcome = await SupervisorTools.registry.call(
            "propose_git_action", input: .object(["action": "push"]), context: Self.context(), allowance: &allowance)
        #expect(outcome == .proposal(.gitAction(target: .project(path: "/p"), action: .push)))
        #expect(allowance.subprocesses == RunAllowance.subprocessesPerRun - 1 && allowance.external == 0)
        // A spent git allowance refuses the call before it reads anything.
        allowance.subprocesses = 0
        #expect(await SupervisorTools.registry.call(
            "propose_git_action", input: .object(["action": "push"]), context: Self.context(), allowance: &allowance)
            == .refused(RunAllowance.noSubprocesses))
        let parts = SupervisorTools.registry.promptParts(in: Self.context())
        #expect(parts.guidance.contains(GitProposalTools.group.guidance))
        #expect(GitProposalTools.group.guidance.contains("The user reviews the exact command before anything runs."))
    }
}
