import Foundation

/// The board's contracts: goals, their steps and the plans the Supervisor drafts for them.
/// The shared bounds are in `SupervisorAssistant.swift` (`BoardLimits`).

/// One line of what the user wants done, with an optional project.
public struct Goal: Codable, Sendable, Hashable, Identifiable {
    /// A status this version does not know reads as `.paused`: shown, and nothing follows it.
    public enum Status: String, LenientEnum {
        case active, paused, done, dropped

        public static let fallback = Status.paused
    }

    public let id: UUID
    public let title: String
    public let projectPath: String?
    public let status: Status
    /// Whether the user marked the goal "Follow".
    public let follows: Bool
    public let createdAt: Date
    /// How often the goal's plan was saved. A `PlanDraft` names the revision it was drafted
    /// against (`baseRevision`). 0 from a peer that does not send it.
    public let revision: Int

    public init(
        id: UUID, title: String, projectPath: String?, status: Status, follows: Bool, createdAt: Date, revision: Int = 0
    ) {
        self.id = id
        self.title = title
        self.projectPath = projectPath
        self.status = status
        self.follows = follows
        self.createdAt = createdAt
        self.revision = revision
    }

    /// A title of 1 to `BoardLimits.titleBytes` bytes, a path (if any) of 1 to
    /// `BoardLimits.pathBytes`, and a revision that is not negative.
    public var isWithinLimits: Bool {
        AssistantLimits.isText(title, maxBytes: BoardLimits.titleBytes)
            && AssistantLimits.isOptionalText(projectPath, maxBytes: BoardLimits.pathBytes) && revision >= 0
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, projectPath, status, follows, createdAt, revision
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        projectPath = try container.decodeIfPresent(String.self, forKey: .projectPath)
        status = try container.decode(Status.self, forKey: .status)
        follows = try container.decode(Bool.self, forKey: .follows)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        revision = try container.decodeIfPresent(Int.self, forKey: .revision) ?? 0
        try AssistantLimits.require(isWithinLimits, decoder, "a goal")
    }
}

/// One step of a goal's plan on the board. (`PlanStep` is a step of an agent's own plan, in `Timeline.swift`.)
public struct GoalStep: Codable, Sendable, Hashable, Identifiable {
    public typealias ManualStatus = MCProtocol.ManualStatus

    public let id: UUID
    public let goalId: UUID
    public let order: Int
    public let title: String
    public let note: String?
    public let workflow: DelegationWorkflow
    /// The steps that must be done first.
    public let dependsOn: [UUID]
    public let manual: ManualStatus
    /// The session that carries the step out, once one was started for it.
    public let sessionId: String?
    /// What the host derived from that session and git; nil when there is nothing to derive
    /// from, or for a status this version does not know.
    public let derived: DerivedStatus?

    public init(
        id: UUID, goalId: UUID, order: Int, title: String, note: String?, workflow: DelegationWorkflow,
        dependsOn: [UUID], manual: ManualStatus, sessionId: String?, derived: DerivedStatus?
    ) {
        self.id = id
        self.goalId = goalId
        self.order = order
        self.title = title
        self.note = note
        self.workflow = workflow
        self.dependsOn = dependsOn
        self.manual = manual
        self.sessionId = sessionId
        self.derived = derived
    }

    /// A title of 1 to `BoardLimits.titleBytes` bytes, a note of at most `noteBytes`, a
    /// session id of at most `idBytes`, an order that is not negative, and at most
    /// `BoardLimits.steps` dependencies, none of them the step itself.
    public var isWithinLimits: Bool {
        AssistantLimits.isText(title, maxBytes: BoardLimits.titleBytes)
            && AssistantLimits.isOptionalText(note, maxBytes: BoardLimits.noteBytes)
            && AssistantLimits.isOptionalText(sessionId, maxBytes: BoardLimits.idBytes)
            && order >= 0 && dependsOn.count <= BoardLimits.steps && !dependsOn.contains(id)
    }

    private enum CodingKeys: String, CodingKey {
        case id, goalId, order, title, note, workflow, dependsOn, manual, sessionId, derived
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        goalId = try container.decode(UUID.self, forKey: .goalId)
        order = try container.decode(Int.self, forKey: .order)
        title = try container.decode(String.self, forKey: .title)
        note = try container.decodeIfPresent(String.self, forKey: .note)
        workflow = try container.decode(DelegationWorkflow.self, forKey: .workflow)
        dependsOn = try container.decode([UUID].self, forKey: .dependsOn)
        manual = try container.decode(ManualStatus.self, forKey: .manual)
        sessionId = try container.decodeIfPresent(String.self, forKey: .sessionId)
        derived = try container.decodeIfPresent(String.self, forKey: .derived).flatMap(DerivedStatus.init(rawValue:))
        try AssistantLimits.require(isWithinLimits, decoder, "a step")
    }
}

/// A goal with its plan, in order.
public struct GoalWithSteps: Codable, Sendable, Hashable, Identifiable {
    public let goal: Goal
    public let steps: [GoalStep]

    public var id: UUID { goal.id }

    public init(goal: Goal, steps: [GoalStep]) {
        self.goal = goal
        self.steps = steps
    }

    /// At most `BoardLimits.steps` steps, each of this goal.
    public var isWithinLimits: Bool {
        steps.count <= BoardLimits.steps && steps.allSatisfy { $0.goalId == goal.id }
    }

    private enum CodingKeys: String, CodingKey {
        case goal, steps
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        goal = try container.decode(Goal.self, forKey: .goal)
        steps = try container.decode([GoalStep].self, forKey: .steps)
        try AssistantLimits.require(isWithinLimits, decoder, "a plan")
    }
}

/// One step of a plan the Supervisor drafted. It has no id of its own yet: `stepId` names the
/// existing step it keeps or changes, and `dependsOn` holds positions in the draft's `steps`.
public struct DraftStep: Codable, Sendable, Hashable {
    public let stepId: UUID?
    public let title: String
    public let note: String?
    public let workflow: DelegationWorkflow
    public let dependsOn: [Int]

    public init(stepId: UUID? = nil, title: String, note: String? = nil, workflow: DelegationWorkflow, dependsOn: [Int] = []) {
        self.stepId = stepId
        self.title = title
        self.note = note
        self.workflow = workflow
        self.dependsOn = dependsOn
    }

    /// A title of 1 to `BoardLimits.titleBytes` bytes, a note of at most `noteBytes`, and at
    /// most `BoardLimits.steps` dependencies. (`PlanDraft` checks where they point.)
    public var isWithinLimits: Bool {
        AssistantLimits.isText(title, maxBytes: BoardLimits.titleBytes)
            && AssistantLimits.isOptionalText(note, maxBytes: BoardLimits.noteBytes) && dependsOn.count <= BoardLimits.steps
    }

    private enum CodingKeys: String, CodingKey {
        case stepId, title, note, workflow, dependsOn
    }

    /// `dependsOn` may be absent (none).
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        stepId = try container.decodeIfPresent(UUID.self, forKey: .stepId)
        title = try container.decode(String.self, forKey: .title)
        note = try container.decodeIfPresent(String.self, forKey: .note)
        workflow = try container.decode(DelegationWorkflow.self, forKey: .workflow)
        dependsOn = try container.decodeIfPresent([Int].self, forKey: .dependsOn) ?? []
        try AssistantLimits.require(isWithinLimits, decoder, "a draft step")
    }
}

/// A whole plan the Supervisor proposes for a goal: a new goal (`goalId` nil) or a new version
/// of an existing one, drafted against `baseRevision` of its plan (`Goal.revision`). Saved
/// only by the user.
public struct PlanDraft: Codable, Sendable, Hashable {
    public let goalId: UUID?
    public let goalTitle: String
    public let projectPath: String?
    public let steps: [DraftStep]
    public let baseRevision: Int?

    public init(goalId: UUID?, goalTitle: String, projectPath: String?, steps: [DraftStep], baseRevision: Int?) {
        self.goalId = goalId
        self.goalTitle = goalTitle
        self.projectPath = projectPath
        self.steps = steps
        self.baseRevision = baseRevision
    }

    /// A goal title of 1 to `BoardLimits.titleBytes` bytes, a path (if any) of 1 to `pathBytes`,
    /// a base revision that is not negative, and at most `BoardLimits.steps` steps, each
    /// within its own limits and depending only on other steps of this draft, each once.
    public var isWithinLimits: Bool {
        AssistantLimits.isText(goalTitle, maxBytes: BoardLimits.titleBytes)
            && AssistantLimits.isOptionalText(projectPath, maxBytes: BoardLimits.pathBytes)
            && (baseRevision ?? 0) >= 0 && steps.count <= BoardLimits.steps
            && steps.enumerated().allSatisfy { index, step in
                step.isWithinLimits && Set(step.dependsOn).count == step.dependsOn.count
                    && step.dependsOn.allSatisfy { steps.indices.contains($0) && $0 != index }
            }
    }

    private enum CodingKeys: String, CodingKey {
        case goalId, goalTitle, projectPath, steps, baseRevision
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        goalId = try container.decodeIfPresent(UUID.self, forKey: .goalId)
        goalTitle = try container.decode(String.self, forKey: .goalTitle)
        projectPath = try container.decodeIfPresent(String.self, forKey: .projectPath)
        steps = try container.decode([DraftStep].self, forKey: .steps)
        baseRevision = try container.decodeIfPresent(Int.self, forKey: .baseRevision)
        try AssistantLimits.require(isWithinLimits, decoder, "a plan draft")
    }
}
