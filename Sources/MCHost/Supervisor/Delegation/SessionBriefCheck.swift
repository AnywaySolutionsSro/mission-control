import Foundation
import MCProtocol

/// The check of a brief the model wrote (`Input`, in `SessionBriefInput.swift`) against what
/// the host knows: the project's board and each agent's last known catalog. What passes is a
/// `SessionBrief`, with the workflow's opening already in its prompt.
extension SessionBriefCheck {
    /// The project a brief is for: its path and the board's plans (only those of this
    /// project count).
    struct ProjectFacts: Equatable, Sendable {
        let path: String
        let board: [GoalWithSteps]

        /// The plan of this project that holds the step.
        func plan(of step: UUID) -> GoalWithSteps? {
            board.first { $0.goal.projectPath == path && $0.steps.contains { $0.id == step } }
        }
    }

    /// What an agent's last known catalog confirms: its command names (without the slash)
    /// and its models with their efforts.
    struct AgentCatalogFacts: Equatable, Sendable {
        let commands: [String]
        let models: [AgentModelOption]

        init(commands: [String], models: [AgentModelOption]) {
            self.commands = commands
            self.models = models
        }

        init(_ catalog: SessionCatalog) {
            self.init(commands: catalog.commands.map(\.name), models: catalog.models)
        }
    }

    /// A brief that passed: the brief as the card shows and the start sends it, the opening
    /// its prompt starts with, and the plan step it carries out.
    struct ResolvedBrief: Equatable, Sendable {
        let brief: SessionBrief
        let opening: DelegationTemplates.Opening
        let step: GoalStep?
    }

    static let badMode = "a proposed session runs in plan or rules mode"
    static let unknownModel = "unknown model for this agent"
    static let unknownEffort = "unknown effort for this model"
    static let tooLong = "the prompt is too long"
    static let noPrompt = "give the session's prompt"
    static let leadingCommand = "the prompt cannot start with a command; choose a workflow"
    static let leadingMark = "the prompt cannot start with a combining mark"
    static let effortNeedsModel = "an effort needs a model"

    /// The brief, or why it is refused. Sizes are checked first. The mode is `plan` or
    /// `rules`; a workflow, agent or isolation is one this version knows by its exact name; a
    /// model or effort is one the named agent's catalog lists; a step is a step of one of this
    /// project's plans. The prompt is cleaned and may not start with a command. An empty
    /// title is the prompt's first line; isolation defaults to the workflow's. An effort
    /// needs a model.
    static func check(
        _ input: Input, project: ProjectFacts, catalogs: [AgentKind: AgentCatalogFacts]
    ) -> Result<ResolvedBrief, ToolRefusal> {
        Result { () throws(ToolRefusal) in try resolve(input, project: project, catalogs: catalogs) }
    }

    private static func resolve(
        _ input: Input, project: ProjectFacts, catalogs: [AgentKind: AgentCatalogFacts]
    ) throws(ToolRefusal) -> ResolvedBrief {
        guard input.prompt.utf8.count <= BoardLimits.promptBytes else { throw ToolRefusal(tooLong) }
        guard input.title.utf8.count <= BoardLimits.briefTitleBytes else { throw ToolRefusal("the title is too long") }
        guard let workflow = DelegationWorkflow(rawValue: input.workflow) else { throw ToolRefusal("unknown workflow") }
        guard let mode = PermissionMode(rawValue: input.mode), SessionBrief.allowedModes.contains(mode) else {
            throw ToolRefusal(badMode)
        }
        let agent = try agent(input.agent)
        let isolation = try isolation(input.isolation, default: workflow.defaultIsolation)
        let catalog = agent.flatMap { catalogs[$0] }
        let model = try model(input.model, in: catalog)
        try checkEffort(input.effort, model: model)
        let step = try step(input.stepId, in: project)
        let prompt = try prompt(input.prompt)
        let opening = DelegationTemplates.opening(workflow, agent: agent ?? .unknown, catalog: catalog?.commands ?? [])
        let title = title(input.title, prompt: prompt)
        let make = { (prompt: String) in
            SessionBrief(
                title: title, prompt: prompt, workflow: workflow, agent: agent, model: input.model, effort: input.effort,
                mode: mode, isolation: isolation, stepId: step?.id)
        }
        guard let plain = make(prompt) else { throw ToolRefusal("not a brief a session may have") }
        // Only the prompt differs from `plain`, so only its length can fail here.
        guard let brief = make(DelegationTemplates.prompt(for: plain, opening: opening)) else { throw ToolRefusal(tooLong) }
        return ResolvedBrief(brief: brief, opening: opening, step: step)
    }

    private static func agent(_ raw: String?) throws(ToolRefusal) -> AgentKind? {
        guard let raw else { return nil }
        guard let agent = AgentKind(rawValue: raw), agent != .unknown else { throw ToolRefusal("unknown agent") }
        return agent
    }

    private static func isolation(_ raw: String?, default fallback: SessionIsolation) throws(ToolRefusal) -> SessionIsolation {
        guard let raw else { return fallback }
        guard let isolation = SessionIsolation(rawValue: raw) else { throw ToolRefusal("unknown isolation") }
        return isolation
    }

    private static func model(_ raw: String?, in catalog: AgentCatalogFacts?) throws(ToolRefusal) -> AgentModelOption? {
        guard let raw else { return nil }
        guard let found = catalog?.models.first(where: { $0.id == raw }) else { throw ToolRefusal(unknownModel) }
        return found
    }

    /// An effort the chosen model offers; without a model there is none to choose from.
    private static func checkEffort(_ raw: String?, model: AgentModelOption?) throws(ToolRefusal) {
        guard let raw else { return }
        guard let model else { throw ToolRefusal(effortNeedsModel) }
        guard model.efforts.contains(raw) else { throw ToolRefusal(unknownEffort) }
    }

    private static func step(_ raw: String?, in project: ProjectFacts) throws(ToolRefusal) -> GoalStep? {
        guard let raw else { return nil }
        guard raw.utf8.count <= BoardLimits.idBytes, let id = UUID(uuidString: raw) else { throw ToolRefusal(unknownStep) }
        return try freeStep(id, in: project)
    }

    static let unknownStep = "unknown step"
    static let closedGoal = "that step's goal is done or dropped"
    static let linkedStep = "that step already has a session"
    static let settledStep = "that step is marked done or skipped"

    /// The step, when a session may still be started for it: a step of one of this project's
    /// plans whose goal is open, that has no session yet and is still to do.
    static func freeStep(_ id: UUID, in project: ProjectFacts) throws(ToolRefusal) -> GoalStep {
        guard let plan = project.plan(of: id), let step = plan.steps.first(where: { $0.id == id }) else {
            throw ToolRefusal(unknownStep)
        }
        guard !BoardStore.closed.contains(plan.goal.status) else { throw ToolRefusal(closedGoal) }
        guard step.sessionId == nil else { throw ToolRefusal(linkedStep) }
        guard step.manual == .todo else { throw ToolRefusal(settledStep) }
        return step
    }

    /// Cleaned of hidden characters and trimmed; not empty. Its first scalar is not `/` (a
    /// command, even with a mark joined to it) and not a nonspacing mark.
    private static func prompt(_ raw: String) throws(ToolRefusal) -> String {
        let prompt = SupervisorText.clean(raw, maxBytes: BoardLimits.promptBytes).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = prompt.unicodeScalars.first else { throw ToolRefusal(noPrompt) }
        guard first != "/" else { throw ToolRefusal(leadingCommand) }
        guard first.properties.generalCategory != .nonspacingMark else { throw ToolRefusal(leadingMark) }
        return prompt
    }

    /// The title on one line, or when that is empty, the prompt's first line, cut to fit.
    private static func title(_ raw: String, prompt: String) -> String {
        let title = SupervisorText.line(raw, maxBytes: BoardLimits.briefTitleBytes)
        guard title.isEmpty else { return title }
        let firstLine = prompt.prefix { $0 != "\n" }
        return SupervisorText.line(String(firstLine), maxBytes: BoardLimits.briefTitleBytes)
    }
}
