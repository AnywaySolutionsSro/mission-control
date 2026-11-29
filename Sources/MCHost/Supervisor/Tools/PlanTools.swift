import Foundation
import MCProtocol

/// Goals and plans: `read_board` reads the board as host-made lines, and `propose_plan`
/// drafts a whole plan as a card. Chat runs only, in a project's thread and in the panel.
///
/// Nothing here writes: a plan is saved only when the user clicks the card's "Save plan"
/// (`BoardStore.save`). A step's status is the host's (`StepStatus`): the step schema has no
/// field for it, and a field the schema does not name is refused, so the model cannot mark a
/// step done, link a session or pick the revision a draft is made against.
enum PlanTools {
    static let readBoard = "read_board"
    static let proposePlan = "propose_plan"

    /// UTF-8 bytes of the whole `read_board` answer.
    static let maxBoardBytes = 8 << 10
    /// UTF-8 bytes of a project name, an id or a field name the model may give, and of a
    /// project name or a note shown in a line.
    static let maxInputBytes = 128

    static let emptyBoard = "(no goals yet)"
    static let cutNotice = "(the board is longer than this; name a project to read less)"

    static let malformed = ToolRefusal("refused: the plan is not in the expected shape")
    static let noSteps = ToolRefusal("refused: a plan needs at least one step")
    static let tooManySteps = ToolRefusal("refused: a plan has at most \(BoardLimits.steps) steps")
    static let badWorkflow = ToolRefusal(
        "refused: a step's workflow must be one of " + DelegationWorkflow.allCases.map(\.rawValue).joined(separator: ", "))
    static let cycle = ToolRefusal("refused: a step depends on itself, on a step outside the plan, or around a loop")
    static let emptyTitle = ToolRefusal("refused: a title is empty")
    static let unknownGoal = ToolRefusal("refused: no goal on the board has that id")
    static let unknownStep = ToolRefusal("refused: a stepId is not a step of that goal, or is named twice")
    static let otherProject = ToolRefusal("refused: this thread plans for its own project only")

    static let goalFields: Set<String> = ["goalId", "goalTitle", "project", "steps"]
    static let stepFields: Set<String> = ["stepId", "title", "note", "workflow", "dependsOn"]

    /// Whether the chat registry offers `propose_plan`. Off until a thread draws the plan card
    /// (A6): a proposal the user can neither see nor act on is no proposal. `read_board` is
    /// offered either way.
    static let proposesPlans = false

    /// The group as the registry lists it.
    static let group = group(proposing: proposesPlans)

    /// The group with `propose_plan` and its guidance when `proposing`, else `read_board` alone.
    static func group(proposing: Bool) -> SupervisorToolGroup {
        SupervisorToolGroup(
            name: "plan", tools: proposing ? all : all.filter(\.isReadOnly),
            guidance: proposing ? guidance : readGuidance)
    }

    static let guidance =
        "Goals and plans live on the user's board. When the user asks for a plan, call \(proposePlan) with the "
            + "whole plan; it is saved only when they click Save. To change a plan, call \(readBoard) first and pass the goal's "
            + "goalId and each kept step's stepId. A step's status is the host's: you cannot set it."

    static let readGuidance =
        "Goals and plans live on the user's board; \(readBoard) reads them. A step's status is the host's: you cannot set it."

    static let all: [SupervisorTool] = [
        SupervisorTool(
            name: readBoard,
            description: "The user's goals and plans: per goal its id, project, status, revision and next step; per step "
                + "its id, workflow, status, session and dependencies. Without project: this thread's, or all in the panel.",
            inputSchema: SupervisorTool.schema(["project": SupervisorTool.string("From list_projects")]),
            kinds: [.chat], needsProject: false, handler: .read(read(_:_:))),
        SupervisorTool(
            name: proposePlan,
            description: "Propose a whole plan for a goal: a new goal, or with goalId a new version of its plan. At most "
                + "\(BoardLimits.steps) steps; dependsOn holds positions in steps. The user saves it from the card.",
            inputSchema: proposeSchema, kinds: [.chat], needsProject: false, worksInPanel: true, handler: .propose(propose(_:_:))),
    ]

    private static let proposeSchema: JSONValue = SupervisorTool.schema([
        "goalId": SupervisorTool.string("From read_board, to redraft its plan"),
        "goalTitle": SupervisorTool.string,
        "project": SupervisorTool.string("From list_projects; default: this thread's"),
        "steps": .object([
            "type": .string("array"), "maxItems": .number(Double(BoardLimits.steps)),
            "items": SupervisorTool.schema([
                "stepId": SupervisorTool.string("The id of the step it keeps, from read_board"),
                "title": SupervisorTool.string, "note": SupervisorTool.string,
                "workflow": .object(["type": .string("string"), "enum": .array(DelegationWorkflow.allCases.map { .string($0.rawValue) })]),
                "dependsOn": .object(["type": .string("array"), "items": .object(["type": .string("integer")])]),
            ], required: ["title", "workflow"]),
        ]),
    ], required: ["goalTitle", "steps"])

    // MARK: - Where a call looks

    /// The goals a call may see: its project's in a project's thread, every goal in the panel.
    static func goals(_ context: ToolContext) async -> [GoalWithSteps] {
        guard context.isProjectThread else { return await context.reads.board(nil) }
        return await context.reads.board(context.projectPath).filter { $0.goal.projectPath == context.projectPath }
    }

    /// The project a `project` input names (absent or null: none). A project's thread may
    /// name its own project only.
    static func project(_ input: JSONValue?, _ context: ToolContext) -> Result<String?, ToolRefusal> {
        switch input {
        case nil, .null?: return .success(nil)
        case .string(let name)? where (1...maxInputBytes).contains(name.utf8.count):
            switch context.project(name) {
            case .unknown: return .failure(ToolRefusal(ProjectLookup.unknownReason))
            case .ambiguous: return .failure(ToolRefusal(ProjectLookup.ambiguousReason))
            case .found(let project, _):
                guard !context.isProjectThread || project.path == context.projectPath else { return .failure(otherProject) }
                return .success(project.path)
            }
        default: return .failure(ToolRefusal(ProjectLookup.unknownReason))
        }
    }

    /// The UUID `raw` is exactly (any case, nothing around it); nil otherwise.
    static func exactId(_ raw: String) -> UUID? {
        guard (1...maxInputBytes).contains(raw.utf8.count), let id = UUID(uuidString: raw),
              id.uuidString.caseInsensitiveCompare(raw) == .orderedSame else { return nil }
        return id
    }

    // MARK: - read_board

    @Sendable static func read(_ input: JSONValue, _ context: ToolContext) async -> Result<String, ToolRefusal> {
        switch project(input["project"], context) {
        case .failure(let refusal): return .failure(refusal)
        case .success(let path?):
            return .success(describe(await context.reads.board(path).filter { $0.goal.projectPath == path }, context.projects))
        case .success(nil):
            return .success(describe(await goals(context), context.projects))
        }
    }

    /// The board in lines the host makes, at most `maxBoardBytes` bytes: what did not fit is
    /// left out and `cutNotice` ends the text. Every title, note and id was cleaned on its way
    /// into the store and is one line, last on its line or after a host label.
    static func describe(_ board: [GoalWithSteps], _ projects: [ProjectInfo]) -> String {
        guard !board.isEmpty else { return emptyBoard }
        var text = ""
        let room = maxBoardBytes - cutNotice.utf8.count - 1
        for line in board.flatMap({ lines($0, projects) }) {
            let next = text.isEmpty ? line : text + "\n" + line
            guard next.utf8.count <= room else { return text + "\n" + cutNotice }
            text = next
        }
        return text
    }

    static func lines(_ plan: GoalWithSteps, _ projects: [ProjectInfo]) -> [String] {
        let goal = plan.goal
        let project = goal.projectPath.map { path in
            projects.first { $0.path == path }.map { SupervisorText.line($0.name, maxBytes: maxInputBytes) } ?? "(not listed)"
        } ?? "(none)"
        let done = plan.steps.filter(StepStatus.isDone).count
        let next = StepStatus.next(in: plan.steps).map { String($0.order + 1) } ?? "none"
        var header = ["goal \(goal.id.uuidString)", "project \(project)", goal.status.rawValue]
        if goal.follows { header.append("following") }
        header += ["revision \(goal.revision)", "\(done)/\(plan.steps.count) done", "next: \(next)"]
        let positions = Dictionary(plan.steps.map { ($0.id, $0.order + 1) }) { first, _ in first }
        return [header.joined(separator: " · "), "  title: " + SupervisorText.line(goal.title, maxBytes: BoardLimits.titleBytes)] + plan.steps.flatMap { step in
            var parts = ["  \(step.order + 1). \(step.id.uuidString)", step.workflow.rawValue, step.manual.rawValue]
            if let derived = step.derived { parts.append(derived.rawValue) }
            if let session = step.sessionId { parts.append("session " + SupervisorText.line(session, maxBytes: maxInputBytes)) }
            let after = step.dependsOn.compactMap { positions[$0] }
            if !after.isEmpty { parts.append("after " + after.map(String.init).joined(separator: ", ")) }
            let line = (parts + ["title: " + SupervisorText.line(step.title, maxBytes: BoardLimits.titleBytes)]).joined(separator: " · ")
            return [line] + (step.note.map { ["     note: " + SupervisorText.line($0, maxBytes: maxInputBytes)] } ?? [])
        }
    }
}

// MARK: - propose_plan

extension PlanTools {
    /// The plan as a card (`ThreadAction.savePlan`), cleaned and checked as `BoardStore.save`
    /// will check it again. A draft for an existing goal takes the goal's project and its
    /// current revision from the board the call may see; each `stepId` must be one of that
    /// goal's steps, named once.
    @Sendable static func propose(_ input: JSONValue, _ context: ToolContext) async -> Result<ThreadAction, ToolRefusal> {
        guard case .object(let fields) = input else { return .failure(malformed) }
        if let refusal = unknownField(fields, goalFields) { return .failure(refusal) }
        guard case .string(let title)? = fields["goalTitle"], case .array(let rawSteps)? = fields["steps"] else {
            return .failure(malformed)
        }
        guard !rawSteps.isEmpty else { return .failure(noSteps) }
        guard rawSteps.count <= BoardLimits.steps else { return .failure(tooManySteps) }
        let target: Result<(goal: GoalWithSteps?, path: String?), ToolRefusal> = await target(fields, context)
        switch target {
        case .failure(let refusal): return .failure(refusal)
        case .success(let (goal, path)):
            var steps = [DraftStep]()
            for raw in rawSteps {
                switch step(raw) {
                case .failure(let refusal): return .failure(refusal)
                case .success(let step): steps.append(step)
                }
            }
            if let refusal = foreignStep(steps, goal) { return .failure(refusal) }
            let draft = PlanDraft(goalId: goal?.id, goalTitle: title, projectPath: path, steps: steps, baseRevision: goal?.goal.revision)
            return checked(draft).map(ThreadAction.savePlan)
        }
    }

    /// The goal a draft redrafts (none for a new goal) and its project.
    private static func target(
        _ fields: [String: JSONValue], _ context: ToolContext
    ) async -> Result<(goal: GoalWithSteps?, path: String?), ToolRefusal> {
        switch fields["goalId"] {
        case nil, .null?:
            return project(fields["project"], context).map { path in (nil, path ?? (context.isProjectThread ? context.projectPath : nil)) }
        case .string(let raw)?:
            guard let id = exactId(raw), let goal = await goals(context).first(where: { $0.id == id }) else {
                return .failure(unknownGoal)
            }
            switch fields["project"] {
            case nil, .null?: return .success((goal, goal.goal.projectPath))
            case let named?:
                guard case .success(let path?) = project(named, context), path == goal.goal.projectPath else {
                    return .failure(unknownGoal)
                }
                return .success((goal, path))
            }
        default:
            return .failure(malformed)
        }
    }

    /// One step as the model wrote it: only `stepFields`, a known workflow, a title and an
    /// optional note that are strings, and dependencies that are whole numbers.
    static func step(_ raw: JSONValue) -> Result<DraftStep, ToolRefusal> {
        guard case .object(let fields) = raw else { return .failure(malformed) }
        if let refusal = unknownField(fields, stepFields) { return .failure(refusal) }
        guard case .string(let raw)? = fields["workflow"], let workflow = DelegationWorkflow(rawValue: raw) else {
            return .failure(badWorkflow)
        }
        guard case .string(let title)? = fields["title"], let note = optionalString(fields["note"]),
              let stepId = optionalString(fields["stepId"]), let dependsOn = positions(fields["dependsOn"]) else {
            return .failure(malformed)
        }
        if let stepId, exactId(stepId) == nil { return .failure(unknownStep) }
        return .success(DraftStep(stepId: stepId.flatMap(exactId), title: title, note: note, workflow: workflow, dependsOn: dependsOn))
    }

    /// Absent or null: `.some(nil)`; a string: itself; anything else: nil.
    private static func optionalString(_ value: JSONValue?) -> String?? {
        switch value {
        case nil, .null?: .some(nil)
        case .string(let text)?: .some(text)
        default: nil
        }
    }

    /// Absent or null: none; else an array of at most `BoardLimits.steps` whole numbers.
    private static func positions(_ value: JSONValue?) -> [Int]? {
        switch value {
        case nil, .null?: return []
        case .array(let items)? where items.count <= BoardLimits.steps:
            let numbers = items.compactMap { item -> Int? in
                guard case .number(let number) = item else { return nil }
                return Int(exactly: number)
            }
            return numbers.count == items.count ? numbers : nil
        default: return nil
        }
    }

    /// The refusal for a field outside `known`, naming the first such field (in sorted
    /// order) as one cleaned line.
    private static func unknownField(_ fields: [String: JSONValue], _ known: Set<String>) -> ToolRefusal? {
        guard let field = fields.keys.filter({ !known.contains($0) }).min() else { return nil }
        return ToolRefusal("unknown field: " + SupervisorText.line(field, maxBytes: maxInputBytes))
    }

    /// A refusal when a step names a step the goal does not hold, or one named before.
    private static func foreignStep(_ steps: [DraftStep], _ goal: GoalWithSteps?) -> ToolRefusal? {
        let held = Set(goal?.steps.map(\.id) ?? [])
        var named = Set<UUID>()
        let fine = steps.allSatisfy { step in step.stepId.map { held.contains($0) && named.insert($0).inserted } ?? true }
        return fine ? nil : unknownStep
    }

    private static func checked(_ draft: PlanDraft) -> Result<PlanDraft, ToolRefusal> {
        do {
            return .success(try BoardStore.checked(draft))
        } catch BoardStore.Failure.empty {
            return .failure(emptyTitle)
        } catch BoardStore.Failure.cycle {
            return .failure(cycle)
        } catch {
            return .failure(malformed)
        }
    }
}
