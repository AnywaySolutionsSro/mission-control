import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The supervisor's tool layer: one registry of MCP-style tools, whose mutating tools can
/// only propose.
@Suite struct SupervisorToolRegistryTests {
    static let registry = SupervisorTools.registry
    /// v1's proposing tools left in the `proposals` group: its `propose_session` gave way to the
    /// delegation tool of that name.
    static let proposing = ["propose_project_logo", "propose_session_reply"]
    static let projectTools = ["read_file", "list_dir", "search", "git_status", "find_project_logos"]

    static func session(_ id: String, project: String = "/p/demo", task: String? = "Fix the parser") -> SessionInfo {
        SessionInfo(
            id: id, name: "demo-" + id, projectPath: project, status: .working, lastActivity: Date(timeIntervalSince1970: 0),
            task: task, contextUsedPercent: id == "s-1" ? 42 : nil, costUSD: id == "s-1" ? 1.5 : nil)
    }

    static func decision(_ headline: String, detail: String, session: String = "s-1") -> DecisionRecord {
        DecisionRecord(
            id: UUID(), sessionId: session, requestId: "r", toolName: "Bash", headline: headline, detail: detail,
            status: .pending, decidedBy: nil, reason: nil, createdAt: Date(timeIntervalSince1970: 0), decidedAt: nil)
    }

    func call(_ name: String, _ input: JSONValue = .object([:]), _ context: ToolContext) async -> ToolOutcome {
        var allowance = RunAllowance(kind: .chat)
        return await Self.registry.call(name, input: input, context: context, allowance: &allowance)
    }

    func text(_ outcome: ToolOutcome) -> String {
        if case .text(let text) = outcome { return text }
        return "not text: \(outcome)"
    }

    // MARK: The registry

    @Test func everyToolIsListedTheWayAnMCPServerListsTools() throws {
        guard case .array(let tools)? = Self.registry.mcpToolList["tools"] else {
            Issue.record("no tool list")
            return
        }
        #expect(tools.count == Self.registry.tools.count)
        #expect(Set(tools.compactMap { $0["name"]?.stringValue }).count == tools.count)
        for tool in tools {
            #expect(tool["description"]?.stringValue?.isEmpty == false)
            #expect(tool["inputSchema"]?["type"] == .string("object"))
            #expect(tool["inputSchema"]?["additionalProperties"] == .bool(false))
            #expect(tool["annotations"]?["destructiveHint"] == .bool(false))
        }
        // Exactly the proposing tools are not read-only, and none of them can do anything.
        let mutating = tools.filter { $0["annotations"]?["readOnlyHint"] == .bool(false) }.compactMap { $0["name"]?.stringValue }
        #expect(mutating == Self.proposing + ["propose_cleanup", "propose_git_action", "propose_session_control", "propose_decision_review", "propose_hook_test", "propose_config_change", "propose_plan"] + JSONValue.delegationTools + JSONValue.memoryProposals)
        #expect(Self.registry.tools.filter { !$0.isReadOnly }.map(\.name) == Self.proposing + ["propose_cleanup", "propose_git_action", "propose_session_control", "propose_decision_review", "propose_hook_test", "propose_config_change", "propose_plan"] + JSONValue.delegationTools + JSONValue.memoryProposals)
        // Nothing serves the registry to sessions.
        #expect(!SupervisorToolRegistry.isExposedToSessions)
        let read = try #require(Self.registry.tool(named: "read_file"))
        #expect(read.apiDefinition["input_schema"] == read.inputSchema && read.mcpDefinition["inputSchema"] == read.inputSchema)
        #expect(Self.registry.tool(named: "bash") == nil)
    }

    @Test func whatIsOfferedDependsOnTheRun() throws {
        let project = try TempProject()
        defer { project.cleanup() }
        let files = ProjectFiles(root: project.root)
        func names(_ context: ToolContext) -> [String] {
            Self.registry.definitions(in: context).compactMap { $0["name"]?.stringValue }
        }
        // A project thread: everything.
        #expect(names(ToolContext(kind: .chat, files: files, allowsProposals: true))
            == Self.projectTools + JSONValue.appToolNames + Self.proposing + JSONValue.housekeepingReads + ["propose_cleanup"]
            + GitReadTools.all.map(\.name) + ProjectNavTools.all.map(\.name)
            + JSONValue.sessionWorkReads + ["pull_request"] + JSONValue.selfReadsWithProject.dropLast() + ["propose_git_action"] + JSONValue.liveSessionReads
            + ["propose_session_control", "propose_decision_review"] + JSONValue.studioReads + ["list_suggestions"]
            + JSONValue.planTools + JSONValue.delegationTools + JSONValue.memoryProposals + JSONValue.followTools)
        // The panel with a project attached: reads only.
        #expect(names(ToolContext(kind: .chat, files: files))
            == Self.projectTools + JSONValue.appToolNames + JSONValue.housekeepingReads + GitReadTools.all.map(\.name) + ProjectNavTools.all.map(\.name)
                + JSONValue.sessionWorkReads + ["pull_request"] + JSONValue.selfAndSessionReadsWithProject + ["read_board"]
                + JSONValue.followTools)
        // The panel may also propose a clean-up, a decision review, a plan and a note (or its
        // retirement), and nothing else.
        #expect(names(ToolContext(kind: .chat, allowsPanelProposals: true)) == JSONValue.panelToolNames)
        // The panel without one: the app, the files of listed projects and the supervisor's own records.
        #expect(names(ToolContext(kind: .chat))
            == JSONValue.appToolNames + JSONValue.housekeepingReads + JSONValue.crossProjectReads + JSONValue.sessionWorkReads + JSONValue.selfAndSessionReads
            + ["read_board"] + JSONValue.followTools)
        // A summary and an ideas run read the project's files and its committed history, nothing else.
        #expect(names(ToolContext(kind: .summary, files: files, allowsProposals: true))
            == ["read_file", "list_dir", "search", "git_log", "project_tree", "find_files"])
        #expect(names(ToolContext(kind: .ideas, files: files))
            == ["read_file", "list_dir", "search", "git_log", "git_show", "git_diff", "git_branches", "project_tree", "find_files", "submit_ideas"])
        #expect(names(ToolContext(kind: .summary)).isEmpty)
        #expect(SupervisorAgent.body(
            SupervisorTask(kind: .summary, system: "s", user: "u", files: nil, fence: UntrustedFence()), messages: [], last: false
        ).range(of: Data("tools".utf8)) == nil)
    }

    @Test func aToolThatIsNotOfferedCannotBeCalled() async {
        // A proposing tool from the panel, a file tool without a project, an app tool from a summary.
        #expect(await call("propose_session_reply", .object([:]), ToolContext(kind: .chat)) == .refused("unknown tool or missing arguments"))
        #expect(await call("search", .object(["pattern": .string("x")]), ToolContext(kind: .chat))
            == .refused("unknown tool or missing arguments"))
        #expect(await call("list_sessions", .object([:]), ToolContext(kind: .summary)) == .refused("unknown tool or missing arguments"))
        var allowance = RunAllowance(bytes: 0)
        #expect(await Self.registry.call("list_projects", input: .null, context: ToolContext(), allowance: &allowance)
            == .refused("refused: this run has read all it may"))
    }

    // MARK: The app's read tools

    @Test func theAppIsListedForTheModel() async {
        let secret = Self.decision("Read the key", detail: "cat ~/.ssh/id_ed25519")
        var context = ToolContext(
            projects: [ProjectInfo(name: "demo", path: "/p/demo", logoHash: "ab"), ProjectInfo(name: "other", path: "/p/other")],
            sessions: [Self.session("s-1"), Self.session("s-2", project: "/p/other", task: nil)],
            decisions: [Self.decision("Run the tests", detail: "npm test"), secret, Self.decision("Gone", detail: "ls", session: "s-9")])
        #expect(text(await call("list_projects", .null, context)) == "demo · 1 sessions · has a logo\nother · 1 sessions")
        #expect(text(await call("list_sessions", .null, context)) == """
            s-1 · demo-s-1 · demo · working · claude · Fix the parser
            s-2 · demo-s-2 · other · working · claude · no task
            """)
        #expect(text(await call("list_sessions", .object(["project": .string("OTHER")]), context)).hasPrefix("s-2 · "))
        #expect(text(await call("list_sessions", .object(["project": .string("nope")]), context)) == "(none)")
        let decisions = text(await call("list_decisions", .null, context))
        #expect(decisions.contains("pending · Bash · Run the tests · demo-s-1 · npm test"))
        #expect(decisions.contains("pending · Bash · demo · Bash · demo-s-1 · (command withheld: it touches secrets)"))
        #expect(!decisions.contains("Read the key"))
        #expect(!decisions.contains("id_ed25519"))
        #expect(decisions.contains("Gone · s-9 · ls"))

        #expect(text(await call("get_usage", .null, context)) == """
            subscription limits: not reported yet
            demo-s-1 · context 42% · cost $1.50
            demo-s-2 · context unknown · cost unknown
            """)
        context.app = SupervisorAppAccess(
            usage: {
                SubscriptionUsage(
                    fiveHourPercent: 12, fiveHourResetsAt: nil, sevenDayPercent: nil, sevenDayResetsAt: nil,
                    observedAt: Date(timeIntervalSince1970: 0))
            },
            artifacts: { id in
                id == "s-1" ? [ArtifactInfo(
                    projectPath: "/p/demo", relativePath: "out/report.html", kind: .html, sizeBytes: 2_048,
                    modifiedAt: Date(timeIntervalSince1970: 0), isDirectory: false, origin: .buildOutput)] : (id == "s-2" ? [] : nil)
            },
            sessionTimeline: { id in id == "s-1" ? ["User: hi", "Agent: hello\u{1B}[31m"] : [] })
        #expect(text(await call("get_usage", .null, context)).hasPrefix("5-hour limit: 12%\n7-day limit: unknown\n"))
        #expect(text(await call("list_artifacts", .object(["sessionId": .string("s-1")]), context)) == "out/report.html · html · 2048 bytes")
        #expect(text(await call("list_artifacts", .object(["sessionId": .string("s-2")]), context)) == "(none)")
        #expect(await call("list_artifacts", .object(["sessionId": .string("ghost")]), context)
            == .refused("refused: no session of this app has that id"))
        #expect(await call("list_artifacts", .null, context) == .refused("refused: no session of this app has that id"))
        let timeline = text(await call("read_session_timeline", .object(["sessionId": .string("s-1")]), context))
        #expect(timeline.hasPrefix("User: hi\n---\nAgent: hello") && !timeline.contains("\u{1B}"))
        #expect(text(await call("read_session_timeline", .object(["sessionId": .string("s-2")]), context)) == "(no conversation yet)")
        #expect(await call("read_session_timeline", .object(["sessionId": .string("ghost")]), context)
            == .refused("refused: no session of this app has that id"))
        // A session whose artifacts the engine cannot list reads as unknown.
        context.app = SupervisorAppAccess()
        #expect(await call("list_artifacts", .object(["sessionId": .string("s-1")]), context)
            == .refused("refused: no session of this app has that id"))
        #expect(text(await call("list_projects", .null, ToolContext())) == "(none)")
    }

    // MARK: The project's read tools

    @Test func gitStateAndLogoCandidatesAreRead() async throws {
        let repo = try LogoRepo()
        defer { repo.cleanup() }
        var context = ToolContext(kind: .chat, files: repo.files, projectPath: repo.project.root.path)
        #expect(await call("git_status", .null, context) == .refused("git state is not available"))
        #expect(text(await call("find_project_logos", .null, context)) == "(no usable logo images found)")
        try repo.write("logo.png", LogoFixtures.png())
        try repo.write("favicon.svg", LogoFixtures.svg())
        #expect(text(await call("find_project_logos", .null, context)) == "logo.png\nfavicon.svg")

        @Sendable func info(branch: String?, problem: String? = nil, pull: PullRequestInfo? = nil) -> GitInfo {
            GitInfo(
                target: .project(path: "/p"), branch: branch, headSha: branch.map { _ in "abc1234" }, upstream: branch.map { "origin/" + $0 },
                ahead: 2, behind: 1, changedFiles: 3,
                commits: [GitCommit(sha: "abc1234", subject: "Add a parser", author: "me", date: Date(timeIntervalSince1970: 0))],
                pullRequest: pull, checks: [], github: .unknown, githubProblem: nil, worktreePath: nil, keptWorktrees: [],
                problem: problem, refreshedAt: Date(timeIntervalSince1970: 0))
        }
        context.app = SupervisorAppAccess(git: { _ in info(branch: "main") })
        #expect(text(await call("git_status", .null, context)) == """
            branch: main
            head: abc1234
            upstream: origin/main (ahead 2, behind 1)
            changed files: 3
            recent commits:
            abc1234 Add a parser
            """)
        #expect(ProjectReadTools.describe(info(branch: nil)).hasPrefix("branch: (detached)\nhead: unknown\nupstream: none"))
        let pull = PullRequestInfo(number: 7, title: "Add a parser", state: .open, url: nil, reviewDecision: .none, mergeable: .unknown)
        #expect(ProjectReadTools.describe(info(branch: "main", pull: pull)).hasSuffix("pull request: #7 Add a parser"))
        #expect(ProjectReadTools.describe(info(branch: "main", problem: "not a repository")) == "git cannot be read: not a repository")
        #expect(ProjectReadTools.int(.number(.infinity)) == nil && ProjectReadTools.int(.number(7)) == 7)
        #expect(await call("list_dir", .object(["path": .string("nope")]), context) == .refused("not found"))
        #expect(await call("search", .object(["pattern": .string("x"), "path": .string("../..")]), context)
            == .refused("refused: the path is outside the project"))
        #expect(text(await call("list_dir", .object(["path": .string(".")]), context)).contains("README.md"))
        #expect(text(await call("search", .object(["pattern": .string("demo")]), context)).contains("README.md:1"))
        for name in ["read_file", "list_dir", "search"] {
            #expect(await call(name, .null, context) == .refused("unknown tool or missing arguments"))
        }
    }

    // MARK: Proposals

    @Test func aLogoProposalCarriesOnlyUsableImagesOfTheProject() async throws {
        let repo = try LogoRepo()
        defer { repo.cleanup() }
        try repo.write("logo.png", LogoFixtures.png(seed: 1))
        try repo.write("copy.png", LogoFixtures.png(seed: 1))
        try repo.write("favicon.svg", LogoFixtures.svg())
        try repo.write("notes.png", Data("text".utf8))
        let path = repo.project.root.path
        let context = ToolContext(kind: .chat, files: repo.files, projectPath: path, allowsProposals: true)
        func paths(_ values: [String]) -> JSONValue { .object(["paths": .array(values.map(JSONValue.string))]) }

        let outcome = await call(
            "propose_project_logo", paths(["logo.png", "copy.png", "notes.png", "../x.png", "favicon.svg"]), context)
        guard case .proposal(.chooseProjectLogo(path, let candidates)) = outcome else {
            Issue.record("no proposal: \(outcome)")
            return
        }
        #expect(candidates.map(\.relativePath) == ["logo.png", "favicon.svg"])
        #expect(candidates.allSatisfy { $0.thumbnail.count <= ProjectLogoLimits.maxThumbnailBytes })
        #expect(await call("propose_project_logo", paths(["notes.png", "missing.png"]), context)
            == .refused("refused: none of those paths is a usable image inside the project"))
        #expect(await call("propose_project_logo", .object([:]), context) == .refused("refused: give the paths of the images to propose"))
        // At most six are looked at.
        let many = (0..<8).map { "logo-\($0).png" }
        for (n, name) in many.enumerated() { try repo.write(name, LogoFixtures.png(seed: 20 + n * 13)) }
        guard case .proposal(.chooseProjectLogo(_, let six)) = await call("propose_project_logo", paths(many), context) else {
            Issue.record("no proposal")
            return
        }
        #expect(six.count == ProjectLogoLimits.maxProposed)
        // Reached without a project, it refuses.
        #expect(await ProposalTools.proposeLogo(paths(["logo.png"]), ToolContext())
            == .failure(ToolRefusal("refused: give the paths of the images to propose")))
    }

    @Test func aReplyProposalIsForASessionOfThisProjectAndPlainText() async throws {
        let project = try TempProject()
        defer { project.cleanup() }
        let context = ToolContext(
            kind: .chat, files: ProjectFiles(root: project.root), projectPath: "/p/demo", allowsProposals: true,
            sessions: [Self.session("s-1"), Self.session("s-2", project: "/p/other")])
        func reply(_ session: String, _ text: JSONValue?) -> JSONValue {
            .object(["sessionId": .string(session)].merging(text.map { ["text": $0] } ?? [:]) { first, _ in first })
        }
        #expect(await call("propose_session_reply", reply("s-1", .string("  Please run the\u{202E} tests.\u{1B} \n")), context)
            == .proposal(.replyToSession(sessionId: "s-1", text: "Please run the tests.")))
        let foreign = ToolOutcome.refused("refused: no session of this project has that id")
        #expect(await call("propose_session_reply", reply("s-2", .string("hi there")), context) == foreign)
        #expect(await call("propose_session_reply", reply("ghost", .string("hi there")), context) == foreign)
        #expect(await call("propose_session_reply", reply("s-1", .string("  \n")), context) == .refused("refused: give the text to send"))
        #expect(await call("propose_session_reply", reply("s-1", nil), context) == .refused("refused: give the text to send"))
        // Never a command, even after spaces or with a mark joined to it, and no leading mark.
        for text in ["/mcp disable github", "  /clear", "/\u{301}compact"] {
            #expect(await call("propose_session_reply", reply("s-1", .string(text)), context) == .refused(ProposalTools.replyCommand))
        }
        #expect(await call("propose_session_reply", reply("s-1", .string("\u{301}hello")), context) == .refused(ProposalTools.replyMark))
        #expect(await call("propose_session_reply", reply("s-1", .string("run /tests please")), context)
            == .proposal(.replyToSession(sessionId: "s-1", text: "run /tests please")))
        let long = await call("propose_session_reply", reply("s-1", .string(String(repeating: "word ", count: 2_000))), context)
        guard case .proposal(.replyToSession(_, let text)) = long else {
            Issue.record("no proposal")
            return
        }
        #expect(text.utf8.count <= ProposalTools.maxReplyBytes)
    }

    @Test func aProposalIsNeverCountedAsReading() async throws {
        let project = try TempProject()
        defer { project.cleanup() }
        let context = ToolContext(
            kind: .chat, files: ProjectFiles(root: project.root), projectPath: "/p/demo", allowsProposals: true,
            sessions: [Self.session("s-1")])
        var allowance = RunAllowance(bytes: 0)
        let input: JSONValue = .object(["sessionId": .string("s-1"), "text": .string("Carry on.")])
        #expect(await Self.registry.call("propose_session_reply", input: input, context: context, allowance: &allowance)
            == .proposal(.replyToSession(sessionId: "s-1", text: "Carry on.")))
        #expect(allowance.bytes == 0)
        #expect(await Self.registry.call("propose_session", input: .object([:]), context: context, allowance: &allowance)
            == .refused("refused: give an ideaId or a prompt"))
    }
}

/// The agent's loop and the service with the new proposals.
@Suite struct SupervisorProposalFlowTests {
    static func use(_ name: String, _ input: JSONValue, id: String = "toolu_1") -> JSONValue {
        .object(["type": .string("tool_use"), "id": .string(id), "name": .string(name), "input": input])
    }

    @Test func aLogoOrReplyProposalEndsTheRunWithItsOwnWords() async throws {
        let repo = try LogoRepo()
        defer { repo.cleanup() }
        try repo.write("logo.png", LogoFixtures.png())
        let path = repo.project.root.path
        let session = SupervisorToolRegistryTests.session("s-1", project: path)
        func run(_ uses: [JSONValue]) async -> (Result<SupervisorAnswer, SupervisorAgentError>, FakeHTTP) {
            let http = FakeHTTP([.reply(Responses.message(uses, stop: "tool_use")), .reply(Responses.text("Done."))])
            let agent = SupervisorAgent(client: AnthropicClient(http: http), keys: FakeKeys())
            let task = SupervisorTask(
                kind: .chat, system: "s", user: "u", files: repo.files, fence: UntrustedFence(nonce: "fixednonce"),
                projectPath: path, sessions: [session])
            return (await agent.run(task, gate: RecordingGate().gate), http)
        }
        let logo = Self.use("propose_project_logo", .object(["paths": .array([.string("logo.png")])]))
        let reply = Self.use("propose_session_reply", .object(["sessionId": .string("s-1"), "text": .string("Go on.")]), id: "toolu_2")

        let (first, firstHTTP) = await run([logo])
        guard case .success(.text(SupervisorAgent.logoProposalText, .chooseProjectLogo(path, let candidates)?)) = first else {
            Issue.record("no logo proposal: \(first)")
            return
        }
        #expect(candidates.map(\.relativePath) == ["logo.png"])
        #expect(firstHTTP.requests.count == 1)

        let (second, _) = await run([reply])
        #expect(second == .success(.text(SupervisorAgent.replyProposalText, action: .replyToSession(sessionId: "s-1", text: "Go on."))))

        // Two proposals in one reply: the first is kept, the second refused, and reads still run.
        let read = Self.use("list_sessions", .object([:]), id: "toolu_3")
        let (third, thirdHTTP) = await run([reply, logo, read])
        #expect(third == .success(.text("Done.", action: .replyToSession(sessionId: "s-1", text: "Go on."))))
        let results = try #require(thirdHTTP.requests.last).text
        #expect(results.contains(SupervisorAgent.proposedNote))
        #expect(results.contains("refused: one proposal per reply"))
        #expect(results.contains("s-1 · demo-s-1"))
        #expect(SupervisorAgent.defaultText(for: .unknown) == SupervisorAgent.proposalText)
    }

    @Test func aProjectThreadStoresALogoProposalAndThePanelCannotPropose() async throws {
        try await withService { h in
            let logo = URL(fileURLWithPath: h.path).appendingPathComponent("logo.png")
            try LogoFixtures.png().write(to: logo)
            h.http.enqueue(.reply(Responses.message(
                [Self.use("propose_project_logo", .object(["paths": .array([.string("logo.png")])]))], stop: "tool_use")))
            let recorder = OutboxRecorder()
            defer { recorder.stop() }
            _ = await h.service.handle(.openProject(projectPath: h.path), client: recorder.outbox)
            #expect(await h.service.handle(
                .sendThreadMessage(projectPath: h.path, text: "Find a logo", ideaId: nil), client: recorder.outbox) == [])
            await h.service.waitForRuns()
            let state = try await h.service.state(of: h.path)
            guard case .chooseProjectLogo(h.path, let candidates)? = state.thread.last?.action else {
                Issue.record("no stored proposal")
                return
            }
            #expect(candidates.map(\.relativePath) == ["logo.png"])
            #expect(SupervisorService.actionBytes(state.thread.last?.action) > candidates[0].thumbnail.count)
            #expect(SupervisorService.actionBytes(.replyToSession(sessionId: "s", text: "four")) == 4)
            // The project run was offered the proposing tools and told about them.
            let request = try #require(h.http.requests.first)
            #expect(SupervisorToolRegistryTests.proposing.allSatisfy(request.json.toolNames.contains))
            #expect(request.json["system"]?.stringValue?.contains("Mac Studio") == true)
            #expect(request.json["system"]?.stringValue?.contains("propose_project_logo") == true)
            #expect(request.json["system"]?.stringValue?.contains("list_sessions") == true)

            // The panel: the same question, with only the panel's proposals (clean-up, decision review,
            // plan, note and its retirement).
            h.http.enqueue(
                .reply(Responses.message([Self.use("list_decisions", .object([:]))], stop: "tool_use")),
                .reply(Responses.text("Nothing waits.")))
            let context = SupervisorContext(area: .project, projectPath: h.path, item: "demo", excerpt: "x")
            #expect(await h.service.handle(.sendSupervisorMessage(text: "Find a logo", context: context), client: nil) == [])
            await h.service.waitForRuns()
            let panel = h.http.requests[1].json
            #expect(
                panel.toolNames == SupervisorToolRegistryTests.projectTools + JSONValue.appToolNames + JSONValue.housekeepingReads
                    + ["propose_cleanup"] + GitReadTools.all.map(\.name) + ProjectNavTools.all.map(\.name)
                    + JSONValue.sessionWorkReads + ["pull_request"] + JSONValue.selfReadsWithProject.dropLast() + JSONValue.liveSessionReads
                    + ["propose_session_control", "propose_decision_review"] + JSONValue.studioReads + ["list_suggestions"] + JSONValue.planTools
                    + JSONValue.memoryProposals + JSONValue.followTools)
            #expect(panel["system"]?.stringValue?.contains("never say something was cleaned") == true)
            #expect(panel["system"]?.stringValue?.contains("list_decisions") == true)
            #expect(try #require(h.http.requests.last).text.contains("(none)"))
            #expect(try await h.service.globalState().last?.action == nil)
        }
    }

    @Test func decisionsThatCannotBeReadAreListedAsNone() async throws {
        try await withService { h in
            #expect(await h.service.recentDecisions().isEmpty)
            try h.store.rawDatabase.execute("DROP TABLE decisions")
            #expect(await h.service.recentDecisions().isEmpty)
        }
    }
}
