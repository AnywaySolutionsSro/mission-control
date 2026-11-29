import Foundation

/// The contracts of the Supervisor as a development assistant: goals and plans, session
/// briefs, proposal records, grants and the brain setting. All text in them was written by a
/// model or typed by the user: clients sanitize it before display. Whatever would widen what
/// a session or a grant may do does not decode at all, so the message that carried it reads
/// as having no action.

/// The bounds of the board and of what a brief carries.
public enum BoardLimits {
    /// Open goals.
    public static let goals = 30
    /// Steps of one plan.
    public static let steps = 40
    /// UTF-8 bytes of a goal's or a step's title.
    public static let titleBytes = 120
    /// UTF-8 bytes of a step's note.
    public static let noteBytes = 500
    /// UTF-8 bytes of a brief's prompt.
    public static let promptBytes = 8 << 10
    /// Briefs one batch proposal carries.
    public static let batch = 4
    /// UTF-8 bytes of a brief's title.
    public static let briefTitleBytes = 80
}

/// The kind of work a step or a brief is. A workflow this version does not know fails to decode.
public enum DelegationWorkflow: String, Codable, Sendable, CaseIterable {
    case brainstorm, plan, implement, review, debug, research, free

    /// Where a session of this workflow works unless the brief says otherwise: a worktree of
    /// its own for the two that change code.
    public var defaultIsolation: SessionIsolation {
        switch self {
        case .implement, .debug: .worktree
        case .brainstorm, .plan, .review, .research, .free: .sameCheckout
        }
    }
}

/// What the host derived for a step from its session and git. Never set by a model.
public enum DerivedStatus: String, Codable, Sendable, CaseIterable {
    case proposed, running, needsYou, finished, failed
}

/// What kind of thing a note remembers.
public enum MemoryKind: String, Codable, Sendable, CaseIterable {
    case fact, preference, decision
}

/// Which model process answers for the Supervisor. A choice this version does not know reads
/// as `.apiOnly`, the default.
public enum BrainChoice: String, LenientEnum {
    case apiOnly, hybrid, subscriptionOnly

    public static let fallback = BrainChoice.apiOnly
}

/// One line of what the user wants done, with an optional project.
public struct Goal: Codable, Sendable, Hashable, Identifiable {
    public enum Status: String, Codable, Sendable, CaseIterable {
        case active, paused, done, dropped
    }

    public let id: UUID
    /// At most `BoardLimits.titleBytes` bytes once cleaned by the host.
    public let title: String
    public let projectPath: String?
    public let status: Status
    /// Whether the user marked the goal "Follow".
    public let follows: Bool
    public let createdAt: Date

    public init(id: UUID, title: String, projectPath: String?, status: Status, follows: Bool, createdAt: Date) {
        self.id = id
        self.title = title
        self.projectPath = projectPath
        self.status = status
        self.follows = follows
        self.createdAt = createdAt
    }
}

/// One step of a goal's plan on the board. (`PlanStep` is a step of an agent's own plan, in `Timeline.swift`.)
public struct GoalStep: Codable, Sendable, Hashable, Identifiable {
    /// The only states set by hand.
    public enum ManualStatus: String, Codable, Sendable, CaseIterable {
        case todo, done, skipped
    }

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
    /// What the host derived from that session and git; nil when there is nothing to derive from.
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

    private enum CodingKeys: String, CodingKey {
        case stepId, title, note, workflow, dependsOn
    }

    /// `dependsOn` may be absent (none). More entries than a plan has steps do not decode.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        stepId = try container.decodeIfPresent(UUID.self, forKey: .stepId)
        title = try container.decode(String.self, forKey: .title)
        note = try container.decodeIfPresent(String.self, forKey: .note)
        workflow = try container.decode(DelegationWorkflow.self, forKey: .workflow)
        dependsOn = try container.decodeIfPresent([Int].self, forKey: .dependsOn) ?? []
        guard dependsOn.count <= BoardLimits.steps else {
            throw DecodingError.dataCorruptedError(forKey: .dependsOn, in: container, debugDescription: "too many dependencies")
        }
    }
}

/// A whole plan the Supervisor proposes for a goal: a new goal (`goalId` nil) or a new version
/// of an existing one, drafted against `baseRevision` of its plan. Saved only by the user.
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

    private enum CodingKeys: String, CodingKey {
        case goalId, goalTitle, projectPath, steps, baseRevision
    }

    /// A draft of more than `BoardLimits.steps` steps does not decode.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        goalId = try container.decodeIfPresent(UUID.self, forKey: .goalId)
        goalTitle = try container.decode(String.self, forKey: .goalTitle)
        projectPath = try container.decodeIfPresent(String.self, forKey: .projectPath)
        steps = try container.decode([DraftStep].self, forKey: .steps)
        baseRevision = try container.decodeIfPresent(Int.self, forKey: .baseRevision)
        guard steps.count <= BoardLimits.steps else {
            throw DecodingError.dataCorruptedError(forKey: .steps, in: container, debugDescription: "too many steps")
        }
    }
}

/// A session the Supervisor proposes, in full: what it is told, how it works and where. Its
/// mode is `plan` or `rules` and nothing else: no brief exists, built or decoded, with
/// `acceptEdits` or `bypass`.
public struct SessionBrief: Codable, Sendable, Hashable {
    /// The only permission modes a proposed session may have.
    public static let allowedModes: Set<PermissionMode> = [.plan, .rules]

    public let title: String
    public let prompt: String
    public let workflow: DelegationWorkflow
    /// Nil: the project's default agent.
    public let agent: AgentKind?
    public let model: String?
    public let effort: String?
    public let mode: PermissionMode
    public let isolation: SessionIsolation
    /// The plan step it carries out.
    public let stepId: UUID?

    /// Nil for a mode outside `allowedModes`.
    public init?(
        title: String, prompt: String, workflow: DelegationWorkflow, agent: AgentKind?, model: String?, effort: String?,
        mode: PermissionMode, isolation: SessionIsolation, stepId: UUID?
    ) {
        guard Self.allowedModes.contains(mode) else { return nil }
        self.title = title
        self.prompt = prompt
        self.workflow = workflow
        self.agent = agent
        self.model = model
        self.effort = effort
        self.mode = mode
        self.isolation = isolation
        self.stepId = stepId
    }

    private enum CodingKeys: String, CodingKey {
        case title, prompt, workflow, agent, model, effort, mode, isolation, stepId
    }

    /// The mode and the isolation are read by their exact names: one this version does not
    /// know, or a mode outside `allowedModes`, does not decode (the lenient readings of
    /// `PermissionMode` and `SessionIsolation` are not used here).
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        title = try container.decode(String.self, forKey: .title)
        prompt = try container.decode(String.self, forKey: .prompt)
        workflow = try container.decode(DelegationWorkflow.self, forKey: .workflow)
        agent = try container.decodeIfPresent(AgentKind.self, forKey: .agent)
        model = try container.decodeIfPresent(String.self, forKey: .model)
        effort = try container.decodeIfPresent(String.self, forKey: .effort)
        guard let mode = PermissionMode(rawValue: try container.decode(String.self, forKey: .mode)),
              Self.allowedModes.contains(mode) else {
            throw DecodingError.dataCorruptedError(forKey: .mode, in: container, debugDescription: "not a mode a brief may have")
        }
        guard let isolation = SessionIsolation(rawValue: try container.decode(String.self, forKey: .isolation)) else {
            throw DecodingError.dataCorruptedError(forKey: .isolation, in: container, debugDescription: "unknown isolation")
        }
        self.mode = mode
        self.isolation = isolation
        stepId = try container.decodeIfPresent(UUID.self, forKey: .stepId)
    }
}

/// A proposal with a life of its own: what a supervisor message proposed, and what became of it.
public struct SupervisorProposal: Codable, Sendable, Hashable, Identifiable {
    public enum State: String, Codable, Sendable, CaseIterable {
        case open, done, dismissed, stale
    }

    /// Who carried a proposal out: the user's click, or the host under a grant the user gave.
    public enum Actor: Codable, Sendable, Hashable {
        case user
        case grant(UUID)
    }

    public let id: UUID
    public let messageId: UUID
    public let action: ThreadAction
    public let state: State
    public let doneBy: Actor?

    public init(id: UUID, messageId: UUID, action: ThreadAction, state: State, doneBy: Actor?) {
        self.id = id
        self.messageId = messageId
        self.action = action
        self.state = state
        self.doneBy = doneBy
    }

    /// The same proposal in another state.
    public func with(state: State, doneBy: Actor?) -> SupervisorProposal {
        SupervisorProposal(id: id, messageId: messageId, action: action, state: state, doneBy: doneBy)
    }
}

/// A standing grant: what the user let the Supervisor do without a click per action, in one
/// project, until it expires. Outside `Limits` none exists, built or decoded.
public struct SupervisorGrant: Codable, Sendable, Hashable, Identifiable {
    public enum Limits {
        public static let sessions = 1...6
        public static let messagesPerHour = 1...12
        /// The longest a grant may last: 8 hours.
        public static let maxDurationSeconds = 8 * 3_600
        public static let defaultDurationSeconds = 2 * 3_600
    }

    public enum Scope: Codable, Sendable, Hashable {
        /// Start sessions from its own briefs.
        case startSessions(max: Int, modes: Set<PermissionMode>, worktreeOnly: Bool)
        /// Send text to sessions it started.
        case messageOwnSessions(maxPerHour: Int)
        /// Interrupt or compact those same sessions.
        case controlOwnSessions

        /// Whether the counts are inside `Limits` and the modes are some of `SessionBrief.allowedModes`.
        public var isWithinLimits: Bool {
            switch self {
            case .startSessions(let max, let modes, _):
                Limits.sessions.contains(max) && !modes.isEmpty && modes.isSubset(of: SessionBrief.allowedModes)
            case .messageOwnSessions(let maxPerHour): Limits.messagesPerHour.contains(maxPerHour)
            case .controlOwnSessions: true
            }
        }

        private enum Case: String, CodingKey {
            case startSessions, messageOwnSessions, controlOwnSessions
        }

        private enum Fields: String, CodingKey {
            case max, modes, worktreeOnly, maxPerHour
        }

        /// One named case. Modes are read by their exact names; a scope this version does not
        /// know, an unknown mode or a scope outside `Limits` does not decode.
        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: Case.self)
            guard container.allKeys.count == 1, let kind = container.allKeys.first else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "not one known scope"))
            }
            let fields = try container.nestedContainer(keyedBy: Fields.self, forKey: kind)
            switch kind {
            case .startSessions:
                let modes = try fields.decode([String].self, forKey: .modes).map(PermissionMode.init(rawValue:))
                guard modes.count <= PermissionMode.allCases.count, !modes.contains(nil) else {
                    throw DecodingError.dataCorruptedError(forKey: .modes, in: fields, debugDescription: "unknown mode")
                }
                self = .startSessions(
                    max: try fields.decode(Int.self, forKey: .max), modes: Set(modes.compactMap { $0 }),
                    worktreeOnly: try fields.decode(Bool.self, forKey: .worktreeOnly))
            case .messageOwnSessions:
                self = .messageOwnSessions(maxPerHour: try fields.decode(Int.self, forKey: .maxPerHour))
            case .controlOwnSessions:
                self = .controlOwnSessions
            }
            guard isWithinLimits else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "a scope outside its limits"))
            }
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: Case.self)
            switch self {
            case .startSessions(let max, let modes, let worktreeOnly):
                var fields = container.nestedContainer(keyedBy: Fields.self, forKey: .startSessions)
                try fields.encode(max, forKey: .max)
                try fields.encode(modes.map(\.rawValue).sorted(), forKey: .modes)
                try fields.encode(worktreeOnly, forKey: .worktreeOnly)
            case .messageOwnSessions(let maxPerHour):
                var fields = container.nestedContainer(keyedBy: Fields.self, forKey: .messageOwnSessions)
                try fields.encode(maxPerHour, forKey: .maxPerHour)
            case .controlOwnSessions:
                _ = container.nestedContainer(keyedBy: Fields.self, forKey: .controlOwnSessions)
            }
        }
    }

    public let id: UUID
    public let scope: Scope
    /// Exactly one project.
    public let projectPath: String
    /// The goal it was given for, if any.
    public let goalId: UUID?
    public let createdAt: Date
    public let expiresAt: Date
    /// How often it was used, as the host counted.
    public let uses: Int
    public let revokedAt: Date?

    /// Nil for a scope outside `Limits`, no project, a negative count, or an expiry that is
    /// not after `createdAt` and at most `Limits.maxDurationSeconds` later.
    public init?(
        id: UUID, scope: Scope, projectPath: String, goalId: UUID?, createdAt: Date, expiresAt: Date, uses: Int,
        revokedAt: Date?
    ) {
        let life = expiresAt.timeIntervalSince(createdAt)
        guard scope.isWithinLimits, !projectPath.isEmpty, uses >= 0, life > 0,
              life <= Double(Limits.maxDurationSeconds) else { return nil }
        self.id = id
        self.scope = scope
        self.projectPath = projectPath
        self.goalId = goalId
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.uses = uses
        self.revokedAt = revokedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, scope, projectPath, goalId, createdAt, expiresAt, uses, revokedAt
    }

    /// A grant the initializer refuses does not decode.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let grant = SupervisorGrant(
            id: try container.decode(UUID.self, forKey: .id), scope: try container.decode(Scope.self, forKey: .scope),
            projectPath: try container.decode(String.self, forKey: .projectPath),
            goalId: try container.decodeIfPresent(UUID.self, forKey: .goalId),
            createdAt: try container.decode(Date.self, forKey: .createdAt),
            expiresAt: try container.decode(Date.self, forKey: .expiresAt), uses: try container.decode(Int.self, forKey: .uses),
            revokedAt: try container.decodeIfPresent(Date.self, forKey: .revokedAt))
        else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "a grant outside its limits"))
        }
        self = grant
    }
}

/// A grant as proposed or as the user fills it in, before the host gives it an id and times.
public struct GrantDraft: Codable, Sendable, Hashable {
    public let scope: SupervisorGrant.Scope
    public let projectPath: String
    public let goalId: UUID?
    /// How long it lasts once given: 1 to `SupervisorGrant.Limits.maxDurationSeconds`.
    public let durationSeconds: Int

    /// Nil for a scope outside its limits, no project, or a duration outside 1 second to 8 hours.
    public init?(scope: SupervisorGrant.Scope, projectPath: String, goalId: UUID? = nil, durationSeconds: Int) {
        guard scope.isWithinLimits, !projectPath.isEmpty,
              (1...SupervisorGrant.Limits.maxDurationSeconds).contains(durationSeconds) else { return nil }
        self.scope = scope
        self.projectPath = projectPath
        self.goalId = goalId
        self.durationSeconds = durationSeconds
    }

    private enum CodingKeys: String, CodingKey {
        case scope, projectPath, goalId, durationSeconds
    }

    /// A draft the initializer refuses does not decode.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let draft = GrantDraft(
            scope: try container.decode(SupervisorGrant.Scope.self, forKey: .scope),
            projectPath: try container.decode(String.self, forKey: .projectPath),
            goalId: try container.decodeIfPresent(UUID.self, forKey: .goalId),
            durationSeconds: try container.decode(Int.self, forKey: .durationSeconds))
        else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "a grant outside its limits"))
        }
        self = draft
    }
}
