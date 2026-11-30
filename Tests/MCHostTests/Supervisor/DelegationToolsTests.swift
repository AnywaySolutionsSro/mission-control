import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// `propose_session` and `propose_sessions`: briefs the host checks, proposed as cards. The
/// chat registry offers them (`DelegationTools.isOffered`, on since A6 draws their cards);
/// they are tested through a registry of the group alone.
@Suite struct DelegationToolsTests {
    /// The registry with the delegation tools switched on.
    static let registry = SupervisorToolRegistry(tools: DelegationTools.group(enabled: true).tools)

    static let idea = SupervisorIdea(
        id: UUID(uuidString: "00000000-0000-0000-0000-00000000C001")!, projectPath: BriefFixtures.path, kind: .idea,
        title: "Cache it", rationale: "Reads are slow.", proposedPrompt: "Add a cache", businessLogic: false, status: .new,
        createdAt: Date(timeIntervalSince1970: 0))

    /// A chat of the demo project that reads the fixtures' board and Claude's catalog.
    static func context(kind: SupervisorRunKind = .chat, proposals: Bool = true) -> ToolContext {
        var reads = SupervisorSelfReads()
        reads.board = { path in BriefFixtures.board.filter { $0.goal.projectPath == path } }
        reads.catalog = { agent in
            guard agent == .claude else { return nil }
            return SessionCatalog(
                sessionId: "s-1",
                commands: BriefFixtures.claude.commands.map {
                    AgentCommandInfo(
                        name: $0, summary: "", argumentHint: nil, aliases: [], source: .skill, route: .passthrough,
                        changesUserConfig: false)
                },
                agents: [], models: BriefFixtures.claude.models, modes: [.rules, .plan], mcp: [])
        }
        return ToolContext(
            kind: kind, files: ProjectFiles(root: URL(fileURLWithPath: NSTemporaryDirectory())), projectPath: BriefFixtures.path,
            ideas: [idea], allowsProposals: proposals, reads: reads)
    }

    func call(
        _ name: String, _ input: [String: JSONValue], context: ToolContext = context(), registry: SupervisorToolRegistry = registry
    ) async -> ToolOutcome {
        var allowance = RunAllowance(kind: .chat)
        return await registry.call(name, input: .object(input), context: context, allowance: &allowance)
    }

    func call(_ name: String, briefs count: Int) async -> ToolOutcome {
        let steps = [BriefFixtures.step1, BriefFixtures.step2, BriefFixtures.step3, BriefFixtures.step4, BriefFixtures.otherStep]
        return await call(name, ["briefs": .array(steps.prefix(count).map { stepBrief($0) })])
    }

    func stepBrief(_ step: UUID, workflow: String = "implement", extra: [String: JSONValue] = [:]) -> JSONValue {
        .object([
            "title": .string("Do \(step.uuidString.suffix(4))"), "prompt": .string("Carry out the step."),
            "workflow": .string(workflow), "mode": .string("rules"), "stepId": .string(step.uuidString),
        ].merging(extra) { $1 })
    }

    /// `stepBrief`'s fields, as a tool's input.
    func stepFields(_ step: UUID) -> [String: JSONValue] {
        guard case .object(let fields) = stepBrief(step) else { return [:] }
        return fields
    }

    var dependent: [String: JSONValue] {
        ["briefs": .array([stepBrief(BriefFixtures.step1), stepBrief(BriefFixtures.step3)])]
    }

    static func brief(
        _ title: String, _ prompt: String, workflow: DelegationWorkflow, agent: AgentKind? = nil, mode: PermissionMode,
        isolation: SessionIsolation, stepId: UUID? = nil
    ) -> SessionBrief {
        SessionBrief(
            title: title, prompt: prompt, workflow: workflow, agent: agent, model: nil, effort: nil, mode: mode, isolation: isolation,
            stepId: stepId)!
    }

    var freeBrief: SessionBrief {
        Self.brief("Fix login", "Fix login", workflow: .free, mode: .rules, isolation: .sameCheckout)
    }

    // MARK: propose_session

    @Test(.timeLimit(.minutes(1))) func theV1PromptOnlyInputStillWorks() async {
        // v1's input, a bare prompt, is a free brief: the chat's registry and the group's agree.
        #expect(await call("propose_session", ["prompt": .string("Fix login")]) == .proposal(.startBrief(freeBrief)))
    }

    @Test(.timeLimit(.minutes(1))) func anIdeaIsStillProposedTheV1Way() async {
        #expect(await call("propose_session", ["ideaId": .string(Self.idea.id.uuidString)])
            == .proposal(.startSession(ideaId: Self.idea.id, prompt: "Add a cache")))
        #expect(await call("propose_session", [:]) == .refused("refused: give an ideaId or a prompt"))
        #expect(await call("propose_session", ["ideaId": .string("  ")]) == .refused("refused: give an ideaId or a prompt"))
    }

    @Test(.timeLimit(.minutes(1))) func anIdeaAndABriefAreNotMixed() async {
        let mixed: [String: JSONValue] = ["ideaId": .string(Self.idea.id.uuidString), "workflow": .string("implement")]
        #expect(await call("propose_session", mixed) == .refused("give either an ideaId or a brief, not both"))
    }

    @Test(.timeLimit(.minutes(1))) func aFullBriefIsCheckedAgainstTheBoardAndTheCatalog() async {
        let input: [String: JSONValue] = [
            "title": .string("Build step 2"), "prompt": .string("Build the cache."), "workflow": .string("implement"),
            "agent": .string("claude"), "model": .string("opus"), "effort": .string("high"), "mode": .string("rules"),
            "stepId": .string(BriefFixtures.step2.uuidString),
        ]
        let expected = SessionBrief(
            title: "Build step 2", prompt: "/superpowers:test-driven-development Build the cache.", workflow: .implement,
            agent: .claude, model: "opus", effort: "high", mode: .rules, isolation: .worktree, stepId: BriefFixtures.step2)!
        #expect(await call("propose_session", input) == .proposal(.startBrief(expected)))
    }

    @Test(.timeLimit(.minutes(1))) func whatTheCheckRefusesTheToolRefuses() async {
        #expect(await call("propose_session", ["prompt": .string("Go"), "mode": .string("bypass")])
            == .refused("a proposed session runs in plan or rules mode"))
        #expect(await call("propose_session", ["prompt": .string("Go"), "workflow": .string("/deploy")]) == .refused("unknown workflow"))
        #expect(await call("propose_session", ["prompt": .string("Go"), "stepId": .string(BriefFixtures.foreignStep.uuidString)])
            == .refused("unknown step"))
        #expect(await call("propose_session", ["prompt": .string("Go"), "agent": .string("codex"), "model": .string("opus")])
            == .refused("unknown model for this agent"))
    }

    @Test(.timeLimit(.minutes(1))) func theModeDefaultsByWorkflowAndIsNeverWider() async {
        let plan = await call("propose_session", ["prompt": .string("Think"), "workflow": .string("brainstorm")])
        #expect(plan == .proposal(.startBrief(Self.brief(
            "Think", "Explore the idea and its options before deciding anything; change no files.\n\nThink", workflow: .brainstorm,
            mode: .plan, isolation: .sameCheckout))))
        for workflow in ["plan", "review", "research"] {
            guard case .proposal(.startBrief(let brief)) = await call("propose_session", ["prompt": .string("Go"), "workflow": .string(workflow)])
            else { Issue.record("\(workflow) proposed nothing"); continue }
            #expect(brief.mode == .plan)
        }
        for workflow in ["implement", "debug", "free"] {
            guard case .proposal(.startBrief(let brief)) = await call("propose_session", ["prompt": .string("Go"), "workflow": .string(workflow)])
            else { Issue.record("\(workflow) proposed nothing"); continue }
            #expect(brief.mode == .rules)
        }
    }

    @Test(.timeLimit(.minutes(1))) func aFieldThatIsNotTextIsLeftOutNotGuessed() async {
        // A number for the mode is no mode: the workflow's default, never a wider one.
        guard case .proposal(.startBrief(let brief)) = await call(
            "propose_session", ["prompt": .string("Fix login"), "mode": .number(3), "agent": .bool(true)])
        else { Issue.record("no proposal"); return }
        #expect(brief == freeBrief)
    }

    // MARK: propose_sessions

    @Test(.timeLimit(.minutes(1))) func aBatchNeedsTwoToFourIndependentSteps() async {
        #expect(await call("propose_sessions", briefs: 5) == .refused("at most 4 sessions at once"))
        #expect(await call("propose_sessions", dependent) == .refused("these steps depend on each other"))
    }

    @Test(.timeLimit(.minutes(1))) func aBatchOfIndependentStepsIsOneProposal() async {
        let outcome = await call("propose_sessions", ["briefs": .array([stepBrief(BriefFixtures.step2), stepBrief(BriefFixtures.step3)])])
        let briefs = [BriefFixtures.step2, BriefFixtures.step3].map { step in
            Self.brief("Do \(step.uuidString.suffix(4))", "Implement this test-first: a failing test, then the code that makes it pass.\n\nCarry out the step.",
                       workflow: .implement, mode: .rules, isolation: .worktree, stepId: step)
        }
        #expect(outcome == .proposal(.startBriefs(briefs)))
    }

    @Test(.timeLimit(.minutes(1))) func aDependencyFurtherDownTheChainStillCounts() async {
        #expect(await call("propose_sessions", ["briefs": .array([stepBrief(BriefFixtures.step4), stepBrief(BriefFixtures.step1)])])
            == .refused("these steps depend on each other"))
    }

    @Test(.timeLimit(.minutes(1))) func aBatchIsTwoToFourBriefs() async {
        #expect(await call("propose_sessions", briefs: 1) == .refused("a batch is two to four sessions"))
        #expect(await call("propose_sessions", briefs: 0) == .refused("a batch is two to four sessions"))
        #expect(await call("propose_sessions", ["briefs": .string("two")]) == .refused("a batch is two to four sessions"))
        #expect(await call("propose_sessions", [:]) == .refused("a batch is two to four sessions"))
        let many = JSONValue.array(Array(repeating: stepBrief(BriefFixtures.step1), count: 600))
        #expect(await call("propose_sessions", ["briefs": many]) == .refused("at most 4 sessions at once"))
    }

    @Test(.timeLimit(.minutes(1))) func eachBriefOfABatchCarriesADistinctStepOfOnePlan() async {
        let noStep = JSONValue.object(["prompt": .string("Go"), "mode": .string("rules")])
        #expect(await call("propose_sessions", ["briefs": .array([stepBrief(BriefFixtures.step1), noStep])])
            == .refused("each session of a batch carries a step of the plan"))
        #expect(await call("propose_sessions", ["briefs": .array([stepBrief(BriefFixtures.step1), .string("x")])])
            == .refused("session 2: not a brief"))
        #expect(await call("propose_sessions", ["briefs": .array([stepBrief(BriefFixtures.step1), stepBrief(BriefFixtures.otherStep)])])
            == .refused("the steps are of more than one plan"))
        #expect(await call("propose_sessions", ["briefs": .array([stepBrief(BriefFixtures.step1), stepBrief(BriefFixtures.step1)])])
            == .refused("a step appears twice"))
    }

    @Test(.timeLimit(.minutes(1))) func aRefusedBriefOfABatchIsNamed() async {
        let bad = stepBrief(BriefFixtures.step2, workflow: "/deploy")
        #expect(await call("propose_sessions", ["briefs": .array([stepBrief(BriefFixtures.step1), bad])])
            == .refused("session 2: unknown workflow"))
        let bypass = stepBrief(BriefFixtures.step2, extra: ["mode": .string("bypass")])
        #expect(await call("propose_sessions", ["briefs": .array([bypass, stepBrief(BriefFixtures.step1)])])
            == .refused("session 1: a proposed session runs in plan or rules mode"))
    }

    @Test(.timeLimit(.minutes(1))) func atMostOneSessionOfABatchChangesTheProjectsCheckout() async {
        let shared = ["isolation": JSONValue.string("sameCheckout")]
        #expect(await call("propose_sessions", ["briefs": .array([
            stepBrief(BriefFixtures.step1, extra: shared), stepBrief(BriefFixtures.step2, extra: shared),
        ])]) == .refused("at most one session of a batch may change the project's checkout"))
        // A reading session in plan mode does not count, nor one in a worktree.
        let reading = ["isolation": JSONValue.string("sameCheckout"), "mode": .string("plan")]
        for (first, second) in [
            (stepBrief(BriefFixtures.step1, workflow: "review", extra: reading), stepBrief(BriefFixtures.step2, extra: shared)),
            (stepBrief(BriefFixtures.step1, extra: shared), stepBrief(BriefFixtures.step2)),
        ] {
            guard case .proposal(.startBriefs(let briefs)) = await call("propose_sessions", ["briefs": .array([first, second])])
            else { Issue.record("no batch"); continue }
            #expect(briefs.count == 2)
        }
        // A plan-mode session of a writing workflow still counts.
        let planImplement = ["isolation": JSONValue.string("sameCheckout"), "mode": .string("plan")]
        #expect(await call("propose_sessions", ["briefs": .array([
            stepBrief(BriefFixtures.step1, extra: planImplement), stepBrief(BriefFixtures.step2, extra: shared),
        ])]) == .refused("at most one session of a batch may change the project's checkout"))
    }

    // MARK: Wakes

    /// A wake's context: the demo board with its first goal followed (or not) and active.
    static func wakeContext(follows: Bool = true, status: Goal.Status = .active) -> ToolContext {
        var context = context()
        context.isWake = true
        let board = BriefFixtures.board.map { plan in
            guard plan.goal.id == BriefFixtures.goalId else { return plan }
            let goal = Goal(
                id: plan.goal.id, title: plan.goal.title, projectPath: plan.goal.projectPath, status: status, follows: follows,
                createdAt: plan.goal.createdAt)
            return GoalWithSteps(goal: goal, steps: plan.steps)
        }
        context.reads.board = { path in board.filter { $0.goal.projectPath == path } }
        return context
    }

    @Test(.timeLimit(.minutes(1))) func aWakeProposesOnlyTheNextStepOfAFollowedGoal() async {
        let next = stepFields(BriefFixtures.step1)
        let refused = ToolOutcome.refused(DelegationTools.wakeNextStep)
        // The next step of a followed, active goal: a card.
        if case .proposal(.startBrief(let brief)) = await call("propose_session", next, context: Self.wakeContext()) {
            #expect(brief.stepId == BriefFixtures.step1)
        } else {
            Issue.record("the next step should be proposed")
        }
        // A step that is not next, no step, an idea, a goal not followed or not active: refused.
        #expect(await call("propose_session", stepFields(BriefFixtures.step3), context: Self.wakeContext()) == refused)
        #expect(await call("propose_session", ["prompt": .string("Fix login")], context: Self.wakeContext()) == refused)
        #expect(await call("propose_session", ["ideaId": .string(Self.idea.id.uuidString)], context: Self.wakeContext()) == refused)
        #expect(await call("propose_session", next, context: Self.wakeContext(follows: false)) == refused)
        #expect(await call("propose_session", next, context: Self.wakeContext(status: .paused)) == refused)
        // A wake is never offered the batch tool.
        #expect(!Self.registry.offered(in: Self.wakeContext()).contains { $0.name == DelegationTools.proposeSessions })
        // Outside a wake the same step that is not next is a card.
        if case .proposal = await call("propose_session", stepFields(BriefFixtures.step3)) {} else {
            Issue.record("a chat may propose any free step")
        }
    }

    // MARK: The group

    @Test func theSwitchIsOnAndTheBriefToolReplacesV1() {
        #expect(DelegationTools.isOffered)
        #expect(SupervisorToolGroup.delegation.name == "delegation")
        #expect(SupervisorToolGroup.delegation.tools.map(\.name)
            == [DelegationTools.proposeSession, DelegationTools.proposeSessions, DelegationTools.proposeGrant])
        #expect(DelegationTools.group(enabled: false).tools.isEmpty && DelegationTools.group(enabled: false).guidance.isEmpty)
        #expect(SupervisorTools.registry.tool(named: DelegationTools.proposeSessions) != nil)
        // One `propose_session`: the delegation tool's; v1's is left out of the proposals group.
        #expect(SupervisorTools.registry.tools.filter { $0.name == DelegationTools.proposeSession }.count == 1)
        #expect(!ProposalTools.group.tools.contains { $0.name == SessionProposal.tool })
        #expect(ProposalTools.tools(delegation: false).contains { $0.name == SessionProposal.tool })
    }

    @Test func theToolsAreChatOnlyAndNeedAProjectThread() {
        let names = [DelegationTools.proposeSession, DelegationTools.proposeSessions, DelegationTools.proposeGrant]
        let group = DelegationTools.group(enabled: true)
        #expect(group.name == "delegation" && group.tools.map(\.name) == names && !group.guidance.isEmpty)
        #expect(group.tools.allSatisfy { !$0.isReadOnly && $0.needsProject && $0.kinds == [.chat] })
        #expect(Self.registry.offered(in: Self.context()).map(\.name) == names)
        for context in [Self.context(kind: .summary), Self.context(kind: .doctor), Self.context(proposals: false), ToolContext(kind: .chat, allowsProposals: true)] {
            #expect(Self.registry.offered(in: context).isEmpty)
        }
    }

    @Test func theGroupFitsTheChatDefinitionBudget() {
        // The chat's registry, every group offered, with the brief tools in place of v1's.
        let tools = DelegationTools.group(enabled: true).tools
        let offered = SupervisorTools.registry.offered(in: fullContext(.chat))
        #expect(offered.filter { tools.map(\.name).contains($0.name) }.count == tools.count)
        let bytes = encodedBytes(offered.map(\.apiDefinition))
        #expect(bytes <= SupervisorTools.definitionBudget(.chat), "\(bytes) bytes")
        #expect(tools.allSatisfy { $0.description.utf8.count <= SupervisorTools.maxDescriptionBytes })
    }
}
