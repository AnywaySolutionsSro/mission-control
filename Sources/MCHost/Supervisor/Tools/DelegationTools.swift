import Foundation
import MCProtocol

/// The delegation tools: a session described in full (`SessionBrief`), or two to four of them
/// for independent steps of one plan. Neither starts anything. Each brief passes
/// `SessionBriefCheck` against the project's board and the agents' catalogs, and the result is
/// a card; only the user's click starts a session, through the ordinary `startSession`.
///
/// The chat registry offers them (`isOffered`): the client draws the brief and batch cards.
/// This `propose_session` replaces v1's tool of that name (`ProposalTools.tools(delegation:)`)
/// and still takes an open idea's id. A wake is offered `propose_session` alone, and only for
/// the next step of a goal the user follows (`wakeRefusal`); a briefing is offered neither.
///
/// `propose_grant` only drafts a standing grant (`ThreadAction.giveGrant`): its card opens the
/// user's grant sheet filled in. Nothing is granted until the user gives it there; the
/// Supervisor has no other path to a grant.
enum DelegationTools {
    /// Whether the chat registry offers these tools. Turning it off brings v1's
    /// `propose_session` back.
    static let isOffered = true

    static let proposeSession = SessionProposal.tool
    static let proposeSessions = "propose_sessions"
    static let tooMany = "at most \(BoardLimits.batch) sessions at once"
    static let batchSize = "a batch is two to four sessions"
    static let needsStep = "each session of a batch carries a step of the plan"
    static let dependent = "these steps depend on each other"
    static let mixed = "give either an ideaId or a brief, not both"
    static let sharedCheckout = "at most one session of a batch may change the project's checkout"
    static let proposeGrant = "propose_grant"
    static let grantRefusal = "refused: scope is startSessions, messageOwnSessions or controlOwnSessions; count 1–6 sessions "
        + "or 1–12 messages an hour; hours 1–8; goalId an active goal of this project"
    static let wakeNextStep = "refused: a wake proposes only the next step of a goal the user follows, as a brief with its stepId"

    /// The workflows that only read: their default mode is `plan`.
    static let readingWorkflows: Set<DelegationWorkflow> = [.brainstorm, .plan, .review, .research]

    /// The brief's fields besides the prompt: with an `ideaId`, none of them may be given.
    static let briefOnly = ["title", "workflow", "agent", "model", "effort", "mode", "isolation", "stepId"]

    /// The group as the registry lists it: its tools and guidance when `enabled`, otherwise none.
    static func group(enabled: Bool) -> SupervisorToolGroup {
        SupervisorToolGroup(name: "delegation", tools: enabled ? all : [], guidance: enabled ? guidance : "")
    }

    static let guidance =
        "A session you propose is a brief: a title, the prompt, a workflow (brainstorm, plan, implement, review, "
            + "debug, research or free), mode plan or rules, and the stepId when it carries out a plan step. Name the agent "
            + "to choose a model or effort from its catalog; the host adds the workflow's opening. For two to four steps of "
            + "one plan that do not depend on each other, call \(proposeSessions) once instead."

    static let all: [SupervisorTool] = [
        SupervisorTool(
            name: proposeSession,
            description: "Propose one session for the user to start: a brief, or ideaId to carry out an open idea.",
            inputSchema: SupervisorTool.schema(briefProperties.merging(["ideaId": SupervisorTool.string("An open idea's id")]) { $1 }),
            kinds: [.chat], needsProject: true, handler: .propose(proposeOne(_:_:))),
        SupervisorTool(
            name: proposeSessions,
            description: "Propose two to four sessions, one per independent step of one plan, when the user asks to start "
                + "them. Each brief needs its stepId. The user ticks which to start.",
            inputSchema: SupervisorTool.schema(["briefs": .object([
                "type": .string("array"), "minItems": .number(2), "maxItems": .number(Double(BoardLimits.batch)),
                "items": SupervisorTool.schema(briefProperties, required: ["prompt", "stepId"]),
            ])], required: ["briefs"]),
            kinds: [.chat], needsProject: true, handler: .propose(proposeBatch(_:_:))),
        SupervisorTool(
            name: proposeGrant,
            description: "Draft a standing grant for the user to give, or not.",
            inputSchema: SupervisorTool.schema([
                "scope": enumeration(SupervisorGrant.Scope.Kind.allCases.map(\.rawValue)), "count": .object(["type": .string("integer")]),
                "hours": .object(["type": .string("integer")]), "goalId": SupervisorTool.string,
            ], required: ["scope"]),
            kinds: [.chat], needsProject: true, handler: .propose(draftGrant(_:_:))),
    ]

    /// The brief's fields. The guidance says what the plain ones hold (a title, a model or effort
    /// from the agent's catalog), so their definitions repeat no description.
    static let briefProperties: [String: JSONValue] = [
        "title": SupervisorTool.string,
        "prompt": .object(["type": .string("string"), "maxLength": .number(Double(BoardLimits.promptBytes))]),
        "workflow": enumeration(DelegationWorkflow.allCases.map(\.rawValue)),
        "agent": enumeration([AgentKind.claude.rawValue, AgentKind.codex.rawValue]),
        "model": SupervisorTool.string,
        "effort": SupervisorTool.string,
        "mode": enumeration(SessionBrief.allowedModes.map(\.rawValue).sorted()),
        "isolation": enumeration(SessionIsolation.allCases.map(\.rawValue)),
        "stepId": SupervisorTool.string("A step id from read_board"),
    ]

    private static func enumeration(_ values: [String]) -> JSONValue {
        .object(["type": .string("string"), "enum": .array(values.map(JSONValue.string))])
    }

    // MARK: Handlers

    /// One brief, or the v1 forms: a bare prompt (a `free` brief) or an open idea (`startSession`).
    @Sendable static func proposeOne(_ input: JSONValue, _ context: ToolContext) async -> Result<ThreadAction, ToolRefusal> {
        let ideaId = input["ideaId"]?.stringValue?.trimmingCharacters(in: .whitespaces) ?? ""
        if context.isWake, !ideaId.isEmpty { return .failure(ToolRefusal(wakeNextStep)) }
        if !ideaId.isEmpty {
            guard briefOnly.allSatisfy({ input[$0] == nil }) else { return .failure(ToolRefusal(mixed)) }
            return Result { () throws(SessionProposal.Refused) in
                try SessionProposal.validate(input, projectPath: context.projectPath, ideas: context.ideas)
            }.mapError { ToolRefusal($0.reason) }
        }
        guard input["prompt"]?.stringValue != nil, let brief = brief(input) else {
            return .failure(ToolRefusal("refused: give an ideaId or a prompt"))
        }
        let catalogs = await catalogs(context)
        let project = await project(context)
        return SessionBriefCheck.check(brief, project: project, catalogs: catalogs).flatMap { resolved in
            if context.isWake, let refusal = wakeRefusal(resolved.brief, in: project) { return .failure(refusal) }
            return .success(.startBrief(resolved.brief))
        }
    }

    /// Why a wake may not propose `brief`, or nil: it must carry the next step (`StepStatus.next`)
    /// of an active goal the user follows. A wake thinks about followed goals' news; anything
    /// else it proposed would be a card the user did not ask for.
    static func wakeRefusal(_ brief: SessionBrief, in project: SessionBriefCheck.ProjectFacts) -> ToolRefusal? {
        guard let step = brief.stepId, let plan = project.plan(of: step), plan.goal.follows, plan.goal.status == .active,
              StepStatus.next(in: plan.steps)?.id == step
        else { return ToolRefusal(wakeNextStep) }
        return nil
    }

    /// Two to four briefs, each for a distinct step of one plan, none depending on another.
    @Sendable static func proposeBatch(_ input: JSONValue, _ context: ToolContext) async -> Result<ThreadAction, ToolRefusal> {
        guard case .array(let items)? = input["briefs"] else { return .failure(ToolRefusal(batchSize)) }
        guard items.count <= BoardLimits.batch else { return .failure(ToolRefusal(tooMany)) }
        guard items.count >= 2 else { return .failure(ToolRefusal(batchSize)) }
        let project = await project(context)
        let catalogs = await catalogs(context)
        return Result { () throws(ToolRefusal) in
            let resolved = try items.enumerated().map { index, item throws(ToolRefusal) in
                guard let brief = brief(item) else { throw ToolRefusal("session \(index + 1): not a brief") }
                guard brief.stepId != nil else { throw ToolRefusal(needsStep) }
                return try SessionBriefCheck.check(brief, project: project, catalogs: catalogs)
                    .mapError { ToolRefusal("session \(index + 1): \($0.reason)") }.get()
            }
            try checkIndependent(resolved.compactMap(\.step), in: project)
            guard resolved.filter({ isWriting($0.brief) && $0.brief.isolation == .sameCheckout }).count <= 1 else {
                throw ToolRefusal(sharedCheckout)
            }
            return .startBriefs(resolved.map(\.brief))
        }
    }

    /// A grant's draft for the user's sheet: a session grant starts `plan` sessions in worktrees
    /// only (the user may widen it to `rules` there), up to `count` (default 1); a message grant
    /// allows `count` an hour (default 4); `hours` defaults to 2. A goal must be an active goal
    /// of this project.
    @Sendable static func draftGrant(_ input: JSONValue, _ context: ToolContext) async -> Result<ThreadAction, ToolRefusal> {
        let kind = input["scope"]?.stringValue.flatMap(SupervisorGrant.Scope.Kind.init(rawValue:))
        guard let kind, let count = whole(input["count"], or: kind == .messageOwnSessions ? 4 : 1),
              let hours = whole(input["hours"], or: SupervisorGrant.Limits.defaultDurationSeconds / 3_600), (1...8).contains(hours)
        else { return .failure(ToolRefusal(grantRefusal)) }
        let scope: SupervisorGrant.Scope = switch kind {
        case .startSessions: .startSessions(max: count, modes: [.plan], worktreeOnly: true)
        case .messageOwnSessions: .messageOwnSessions(maxPerHour: count)
        case .controlOwnSessions: .controlOwnSessions
        }
        var goal: UUID?
        if let raw = input["goalId"]?.stringValue {
            let board = await project(context).board
            let found = UUID(uuidString: raw).flatMap { id in board.first { $0.goal.id == id } }
            guard let found, found.goal.projectPath == context.projectPath, found.goal.status == .active else {
                return .failure(ToolRefusal(grantRefusal))
            }
            goal = found.goal.id
        }
        guard let draft = GrantDraft(
            scope: scope, projectPath: context.projectPath, goalId: goal, durationSeconds: hours * 3_600)
        else { return .failure(ToolRefusal(grantRefusal)) }
        return .success(.giveGrant(draft))
    }

    /// A whole number below a million, or `fallback` when absent; nil for anything else.
    static func whole(_ value: JSONValue?, or fallback: Int) -> Int? {
        guard let value else { return fallback }
        guard case .number(let number) = value, number.isFinite, abs(number) < 1e6 else { return nil }
        return Int(exactly: number)
    }

    // MARK: Parts

    /// The brief an object carries; nil for anything else. A field that is not text is left
    /// out. Without a workflow it is `free`; without a mode, `plan` for the workflows that
    /// only read and `rules` for the rest.
    static func brief(_ value: JSONValue) -> SessionBriefCheck.Input? {
        guard case .object = value else { return nil }
        let text = { (key: String) in value[key]?.stringValue }
        let workflow = text("workflow") ?? DelegationWorkflow.free.rawValue
        return SessionBriefCheck.Input(
            title: text("title") ?? "", prompt: text("prompt") ?? "", workflow: workflow, agent: text("agent"),
            model: text("model"), effort: text("effort"), mode: text("mode") ?? defaultMode(workflow).rawValue,
            isolation: text("isolation"), stepId: text("stepId"))
    }

    static func defaultMode(_ workflow: String) -> PermissionMode {
        DelegationWorkflow(rawValue: workflow).map(readingWorkflows.contains) == true ? .plan : .rules
    }

    /// Whether the session may change files: anything but a reading workflow in `plan` mode.
    static func isWriting(_ brief: SessionBrief) -> Bool {
        brief.mode != .plan || !readingWorkflows.contains(brief.workflow)
    }

    /// The steps are of one plan, each once, and none reaches another through `dependsOn`.
    static func checkIndependent(_ steps: [GoalStep], in project: SessionBriefCheck.ProjectFacts) throws(ToolRefusal) {
        guard Set(steps.map(\.goalId)).count == 1 else { throw ToolRefusal("the steps are of more than one plan") }
        let chosen = Set(steps.map(\.id))
        guard chosen.count == steps.count else { throw ToolRefusal("a step appears twice") }
        let plan = project.board.filter { $0.goal.projectPath == project.path }.flatMap(\.steps)
        let byId = Dictionary(plan.map { ($0.id, $0) }) { first, _ in first }
        for step in steps where reaches(step, any: chosen, byId) { throw ToolRefusal(dependent) }
    }

    /// Whether `step` depends, directly or further down, on a step of `targets`. Each step is
    /// visited once, so a cycle in stored data ends.
    private static func reaches(_ step: GoalStep, any targets: Set<UUID>, _ byId: [UUID: GoalStep]) -> Bool {
        var pending = step.dependsOn
        var seen: Set<UUID> = []
        while let next = pending.popLast() {
            if targets.contains(next) { return true }
            guard seen.insert(next).inserted, let found = byId[next] else { continue }
            pending += found.dependsOn
        }
        return false
    }

    static func project(_ context: ToolContext) async -> SessionBriefCheck.ProjectFacts {
        SessionBriefCheck.ProjectFacts(path: context.projectPath, board: await context.reads.board(context.projectPath))
    }

    /// The last known catalog of each agent the host knows of.
    static func catalogs(_ context: ToolContext) async -> [AgentKind: SessionBriefCheck.AgentCatalogFacts] {
        var catalogs: [AgentKind: SessionBriefCheck.AgentCatalogFacts] = [:]
        for agent in [AgentKind.claude, .codex] {
            if let catalog = await context.reads.catalog(agent) { catalogs[agent] = SessionBriefCheck.AgentCatalogFacts(catalog) }
        }
        return catalogs
    }
}
