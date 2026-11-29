import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The facts a brief is checked against: a project with one plan, and Claude's catalog.
enum BriefFixtures {
    static let path = "/p/demo"
    static let goalId = UUID(uuidString: "00000000-0000-0000-0000-00000000A001")!
    static let otherGoalId = UUID(uuidString: "00000000-0000-0000-0000-00000000A002")!
    static let foreignGoalId = UUID(uuidString: "00000000-0000-0000-0000-00000000A003")!
    /// Steps of the demo plan: 1 and 2 are independent (2 names a removed step), 3 depends on 1, 4 on 3.
    static let step1 = UUID(uuidString: "00000000-0000-0000-0000-00000000B001")!
    static let step2 = UUID(uuidString: "00000000-0000-0000-0000-00000000B002")!
    static let step3 = UUID(uuidString: "00000000-0000-0000-0000-00000000B003")!
    static let step4 = UUID(uuidString: "00000000-0000-0000-0000-00000000B004")!
    /// A step of a second plan of the same project.
    static let otherStep = UUID(uuidString: "00000000-0000-0000-0000-00000000B005")!
    /// A step of another project's plan.
    static let foreignStep = UUID(uuidString: "00000000-0000-0000-0000-00000000B006")!
    /// A step that was removed: step 2 still names it.
    static let removedStep = UUID(uuidString: "00000000-0000-0000-0000-00000000B00F")!

    static func step(_ id: UUID, goal: UUID = goalId, order: Int, dependsOn: [UUID] = []) -> GoalStep {
        GoalStep(
            id: id, goalId: goal, order: order, title: "Step \(order)", note: nil, workflow: .implement, dependsOn: dependsOn,
            manual: .todo, sessionId: nil, derived: nil)
    }

    static func goal(_ id: UUID, project: String?) -> Goal {
        Goal(id: id, title: "Faster login", projectPath: project, status: .active, follows: false, createdAt: Date(timeIntervalSince1970: 0))
    }

    static let board: [GoalWithSteps] = [
        GoalWithSteps(goal: goal(goalId, project: path), steps: [
            step(step1, order: 0), step(step2, order: 1, dependsOn: [removedStep]), step(step3, order: 2, dependsOn: [step1]),
            step(step4, order: 3, dependsOn: [step3]),
        ]),
        GoalWithSteps(goal: goal(otherGoalId, project: path), steps: [step(otherStep, goal: otherGoalId, order: 0)]),
        GoalWithSteps(goal: goal(foreignGoalId, project: "/p/other"), steps: [step(foreignStep, goal: foreignGoalId, order: 0)]),
    ]

    static let project = SessionBriefCheck.ProjectFacts(path: path, board: board)

    static let opus = AgentModelOption(id: "opus", label: "Opus", efforts: ["low", "medium", "high"], defaultEffort: "medium")
    static let sonnet = AgentModelOption(id: "sonnet", label: "Sonnet", efforts: ["max"], defaultEffort: nil)
    static let claude = SessionBriefCheck.AgentCatalogFacts(
        commands: ["superpowers:writing-plans", "superpowers:test-driven-development"], models: [opus, sonnet])
    static let catalogs: [AgentKind: SessionBriefCheck.AgentCatalogFacts] = [.claude: claude]
}

/// `SessionBriefCheck.check`: what a model asks for is checked against what the host knows.
@Suite struct SessionBriefCheckTests {
    let foreign = BriefFixtures.foreignStep

    func brief(
        workflow: DelegationWorkflow = .plan, title: String = "Plan the cache", prompt: String? = nil, promptBytes: Int? = nil,
        workflowRaw: String? = nil, agent: String? = nil, model: String? = nil, effort: String? = nil, mode: String = "plan",
        isolation: String? = nil, stepId: UUID? = nil, stepRaw: String? = nil
    ) -> SessionBriefCheck.Input {
        SessionBriefCheck.Input(
            title: title, prompt: promptBytes.map { String(repeating: "a", count: $0) } ?? prompt ?? "Make login faster.",
            workflow: workflowRaw ?? workflow.rawValue, agent: agent, model: model, effort: effort, mode: mode,
            isolation: isolation, stepId: stepRaw ?? stepId?.uuidString)
    }

    func check(
        _ input: SessionBriefCheck.Input, catalogs: [AgentKind: SessionBriefCheck.AgentCatalogFacts] = BriefFixtures.catalogs
    ) -> Result<SessionBriefCheck.ResolvedBrief, ToolRefusal> {
        SessionBriefCheck.check(input, project: BriefFixtures.project, catalogs: catalogs)
    }

    func refusal(_ input: SessionBriefCheck.Input) -> String? {
        if case .failure(let refusal) = check(input) { return refusal.reason }
        return nil
    }

    // MARK: Modes

    @Test func bypassAndAcceptEditsAreRefused() {
        for mode in ["bypass", "acceptEdits"] {
            #expect(check(brief(mode: mode)) == .failure(.init("a proposed session runs in plan or rules mode")))
        }
    }

    @Test func aModeThisVersionDoesNotKnowIsRefusedNotReadAsRules() {
        for mode in ["", "yolo", "Plan", "rules\u{0}", String(repeating: "r", count: 200)] {
            #expect(refusal(brief(mode: mode)) == "a proposed session runs in plan or rules mode")
        }
    }

    @Test func planAndRulesAreKept() throws {
        #expect(try check(brief(mode: "plan")).get().brief.mode == .plan)
        #expect(try check(brief(mode: "rules")).get().brief.mode == .rules)
    }

    // MARK: Agent, model and effort

    @Test func anAgentThisVersionDoesNotKnowIsRefused() {
        for agent in ["unknown", "gpt", "", "Claude"] {
            #expect(refusal(brief(agent: agent)) == "unknown agent")
        }
    }

    @Test func aModelOutsideTheCatalogIsRefused() {
        #expect(check(brief(agent: "claude", model: "made-up")) == .failure(.init("unknown model for this agent")))
        // Without a named agent there is no catalog to confirm it, nor without a catalog.
        #expect(refusal(brief(model: "opus")) == "unknown model for this agent")
        #expect(refusal(brief(agent: "codex", model: "opus")) == "unknown model for this agent")
    }

    @Test func aModelInTheCatalogIsKept() throws {
        let resolved = try check(brief(agent: "claude", model: "opus", effort: "high")).get()
        #expect(resolved.brief.agent == .claude && resolved.brief.model == "opus" && resolved.brief.effort == "high")
    }

    @Test func anEffortMustBeOneTheModelOffers() throws {
        #expect(refusal(brief(agent: "claude", model: "opus", effort: "max")) == "unknown effort for this model")
        #expect(refusal(brief(agent: "claude", model: "opus", effort: "")) == "unknown effort for this model")
        #expect(try check(brief(agent: "claude", model: "sonnet", effort: "max")).get().brief.effort == "max")
        // Without a model there is no effort to choose from.
        #expect(refusal(brief(agent: "claude", effort: "max")) == "an effort needs a model")
        #expect(refusal(brief(effort: "high")) == "an effort needs a model")
        #expect(refusal(brief(agent: "codex", effort: "high")) == "an effort needs a model")
    }

    @Test func aCatalogThatListsAnEmptyModelStillMakesNoBrief() {
        let hostile = SessionBriefCheck.AgentCatalogFacts(
            commands: [], models: [AgentModelOption(id: "", label: "", efforts: [], defaultEffort: nil)])
        #expect(check(brief(agent: "claude", model: ""), catalogs: [.claude: hostile]) == .failure(.init("not a brief a session may have")))
    }

    @Test func theCatalogFactsAreTheSessionCatalogsCommandsAndModels() {
        let catalog = SessionCatalog(
            sessionId: "s-1",
            commands: [AgentCommandInfo(
                name: "superpowers:writing-plans", summary: "", argumentHint: nil, aliases: [], source: .skill, route: .passthrough,
                changesUserConfig: false)],
            agents: [], models: [BriefFixtures.opus], modes: [.rules], mcp: [])
        let facts = SessionBriefCheck.AgentCatalogFacts(catalog)
        #expect(facts == SessionBriefCheck.AgentCatalogFacts(commands: ["superpowers:writing-plans"], models: [BriefFixtures.opus]))
    }

    // MARK: Prompt and title

    @Test func aPromptOverEightKiBIsRefused() {
        #expect(check(brief(workflow: .free, promptBytes: 8193)) == .failure(.init("the prompt is too long")))
    }

    @Test func aPromptAtTheLimitPassesUnlessTheOpeningMakesItLonger() throws {
        #expect(try check(brief(workflow: .free, promptBytes: 8192)).get().brief.prompt.utf8.count == 8192)
        #expect(refusal(brief(workflow: .plan, promptBytes: 8192)) == "the prompt is too long")
    }

    @Test func anEmptyPromptIsRefused() {
        for prompt in ["", "  \n\t", "\u{1B}\u{202E}"] {
            #expect(refusal(brief(prompt: prompt)) == "give the session's prompt")
        }
    }

    @Test func thePromptIsCleanedOfHiddenCharacters() throws {
        let resolved = try check(brief(workflow: .free, prompt: "  Fix\u{202E} the café\u{1B} 🙂 login \n")).get()
        #expect(resolved.brief.prompt == "Fix the café 🙂 login")
    }

    @Test func aPromptCannotStartWithASlashCommand() {
        // A mark joined to the slash makes one Character that is not "/": the scalars still count.
        for prompt in ["/deploy now", "  \n/superpowers:writing-plans", "\u{200B}/login", "/\u{0301}x", "/\u{FE0F}x"] {
            #expect(refusal(brief(workflow: .free, prompt: prompt)) == "the prompt cannot start with a command; choose a workflow")
        }
    }

    @Test func aPromptCannotStartWithACombiningMark() {
        for prompt in ["\u{0301}x", "\u{0301}/deploy", " \u{FE0F}/deploy"] {
            #expect(refusal(brief(workflow: .free, prompt: prompt)) == "the prompt cannot start with a combining mark")
        }
        #expect(refusal(brief(workflow: .free, prompt: "e\u{0301}x")) == nil)
    }

    @Test func aTitleOverItsBoundIsRefusedAndAnEmptyOneComesFromThePrompt() throws {
        #expect(refusal(brief(title: String(repeating: "t", count: 81))) == "the title is too long")
        #expect(try check(brief(title: String(repeating: "é", count: 40))).get().brief.title.utf8.count == 80)
        #expect(try check(brief(title: " \u{1B} ", prompt: "Fix login\nThen more")).get().brief.title == "Fix login")
        #expect(try check(brief(title: "A\u{202E}\ntitle")).get().brief.title == "A title")
        let long = String(repeating: "word ", count: 40)
        #expect(try check(brief(title: "", prompt: long)).get().brief.title.utf8.count <= 80)
    }

    // MARK: Workflow and isolation

    @Test func theModelCannotSmuggleASlashCommandThroughTheWorkflow() {
        #expect(check(brief(workflowRaw: "/deploy")) == .failure(.init("unknown workflow")))
        for raw in ["", "Plan", "plan ", "superpowers:writing-plans", "free\u{0}"] {
            #expect(refusal(brief(workflowRaw: raw)) == "unknown workflow")
        }
    }

    @Test func implementAndDebugDefaultToAWorktree() throws {
        #expect(try check(brief(workflow: .implement, isolation: nil)).get().brief.isolation == .worktree)
        #expect(try check(brief(workflow: .debug, mode: "rules")).get().brief.isolation == .worktree)
        #expect(try check(brief(workflow: .plan)).get().brief.isolation == .sameCheckout)
        #expect(try check(brief(workflow: .implement, isolation: "sameCheckout")).get().brief.isolation == .sameCheckout)
        #expect(try check(brief(workflow: .review, isolation: "worktree")).get().brief.isolation == .worktree)
    }

    @Test func anIsolationThisVersionDoesNotKnowIsRefused() {
        for isolation in ["", "container", "Worktree"] {
            #expect(refusal(brief(isolation: isolation)) == "unknown isolation")
        }
    }

    // MARK: Steps

    @Test func aStepIdMustBeAStepOfThisProject() throws {
        #expect(check(brief(stepId: foreign)) == .failure(.init("unknown step")))
        for raw in ["", "not-a-uuid", UUID().uuidString, "../" + BriefFixtures.step1.uuidString] {
            #expect(refusal(brief(stepRaw: raw)) == "unknown step")
        }
        let resolved = try check(brief(stepId: BriefFixtures.step3)).get()
        #expect(resolved.brief.stepId == BriefFixtures.step3)
        #expect(resolved.step?.id == BriefFixtures.step3)
        #expect(try check(brief(stepRaw: BriefFixtures.step2.uuidString.lowercased())).get().step?.id == BriefFixtures.step2)
    }

    // MARK: The opening

    @Test func theOpeningIsInThePromptTheSessionGets() throws {
        let command = try check(brief(agent: "claude")).get()
        #expect(command.opening == .command("/superpowers:writing-plans"))
        #expect(command.brief.prompt == "/superpowers:writing-plans Make login faster.")
        let sentence = try check(brief()).get()
        #expect(sentence.opening == .sentence("Write a plan before any code."))
        #expect(sentence.brief.prompt == "Write a plan before any code.\n\nMake login faster.")
        let free = try check(brief(workflow: .free)).get()
        #expect(free.opening == DelegationTemplates.Opening.nothing && free.brief.prompt == "Make login faster.")
        #expect(free.step == nil && free.brief.workflow == .free)
    }
}
