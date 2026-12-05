import Foundation

/// The contracts of the Supervisor as a development assistant: goals and plans, session
/// briefs, proposal records and the brain setting (grants are in `SupervisorGrants.swift`).
/// All text in them was written by a model or typed by the user: clients sanitize it before
/// display. Each type states its bounds in `isWithinLimits`, and a value outside them does not
/// decode, so the message that carried it reads as having no action.

/// The bounds of the board and of what a brief carries, in UTF-8 bytes unless a count.
public enum BoardLimits {
    /// Open goals.
    public static let goals = 30
    /// Steps of one plan.
    public static let steps = 40
    /// A goal's or a step's title.
    public static let titleBytes = 120
    /// A step's note.
    public static let noteBytes = 500
    /// A brief's prompt.
    public static let promptBytes = 8 << 10
    /// Briefs one batch proposal carries.
    public static let batch = 4
    /// A brief's title.
    public static let briefTitleBytes = 80
    /// A session id, a model or an effort name.
    public static let idBytes = 128
    /// A project path.
    public static let pathBytes = 4_096
    /// Goals one `orderGoals` may name.
    public static let orderedGoals = 64
    /// Revisions the user may make of one brief.
    public static let revisions = 16
}

/// The checks the assistant's types share.
enum AssistantLimits {
    /// Non-empty and at most `maxBytes` UTF-8 bytes.
    static func isText(_ text: String, maxBytes: Int) -> Bool {
        !text.isEmpty && text.utf8.count <= maxBytes
    }

    /// Absent, or non-empty and at most `maxBytes` UTF-8 bytes.
    static func isOptionalText(_ text: String?, maxBytes: Int) -> Bool {
        text.map { isText($0, maxBytes: maxBytes) } ?? true
    }

    static func isPath(_ path: String) -> Bool {
        isText(path, maxBytes: BoardLimits.pathBytes)
    }

    /// Throws unless `holds`: a decoded value outside its limits is not a value.
    static func require(_ holds: Bool, _ decoder: any Decoder, _ what: String) throws {
        guard holds else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "\(what) outside its limits"))
        }
    }
}

/// The kind of work a step or a brief is. It shapes the session that is started, so a
/// workflow this version does not know fails to decode.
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

/// What the host derived for a step from its session and git. Never set by a model. A step
/// reads a status this version does not know as none (`GoalStep.derived`).
public enum DerivedStatus: String, Codable, Sendable, CaseIterable {
    case proposed, running, needsYou, finished, failed
}

/// The only step states set by hand. One this version does not know reads as `.todo`.
public enum ManualStatus: String, LenientEnum {
    case todo, done, skipped

    public static let fallback = ManualStatus.todo
}

/// What kind of thing a note remembers. One this version does not know reads as `.fact`.
public enum MemoryKind: String, LenientEnum {
    case fact, preference, decision

    public static let fallback = MemoryKind.fact
}

/// Whose runs are shown a note: one project's, or every thread's. One this version does not
/// know reads as `.project`, the narrower.
public enum MemoryScope: String, LenientEnum {
    case project, global

    public static let fallback = MemoryScope.project
}

/// Which model process answers for the Supervisor. A choice this version does not know reads
/// as `.apiOnly`, the default.
public enum BrainChoice: String, LenientEnum {
    case apiOnly, hybrid, subscriptionOnly

    public static let fallback = BrainChoice.apiOnly
}

/// A session the Supervisor proposes, in full: what it is told, how it works and where. Its
/// mode is `plan` or `rules` and nothing else: no brief exists, built or decoded, with
/// `acceptEdits` or `bypass`, with an agent this version does not know, or over its bounds.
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

    /// Nil for a mode outside `allowedModes`, the agent `.unknown`, a title that is empty or
    /// over `BoardLimits.briefTitleBytes`, a prompt that is empty or over `promptBytes`, or a
    /// model or effort that is empty or over `idBytes`.
    public init?(
        title: String, prompt: String, workflow: DelegationWorkflow, agent: AgentKind?, model: String?, effort: String?,
        mode: PermissionMode, isolation: SessionIsolation, stepId: UUID?
    ) {
        guard Self.allowedModes.contains(mode), agent != .unknown,
              AssistantLimits.isText(title, maxBytes: BoardLimits.briefTitleBytes),
              AssistantLimits.isText(prompt, maxBytes: BoardLimits.promptBytes),
              AssistantLimits.isOptionalText(model, maxBytes: BoardLimits.idBytes),
              AssistantLimits.isOptionalText(effort, maxBytes: BoardLimits.idBytes) else { return nil }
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
    /// know does not decode (the lenient readings of `PermissionMode` and `SessionIsolation`
    /// are not used here). Nor does a brief the initializer refuses.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let mode = PermissionMode(rawValue: try container.decode(String.self, forKey: .mode)),
              let isolation = SessionIsolation(rawValue: try container.decode(String.self, forKey: .isolation)),
              let brief = SessionBrief(
                title: try container.decode(String.self, forKey: .title), prompt: try container.decode(String.self, forKey: .prompt),
                workflow: try container.decode(DelegationWorkflow.self, forKey: .workflow),
                agent: try container.decodeIfPresent(AgentKind.self, forKey: .agent),
                model: try container.decodeIfPresent(String.self, forKey: .model),
                effort: try container.decodeIfPresent(String.self, forKey: .effort), mode: mode, isolation: isolation,
                stepId: try container.decodeIfPresent(UUID.self, forKey: .stepId))
        else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "not a brief a session may have"))
        }
        self = brief
    }
}

/// A proposal with a life of its own: what a supervisor message proposed, and what became of
/// it. One whose action this version cannot read (`.unknown`) is always `.stale`: it is shown
/// as past and can never be carried out.
public struct SupervisorProposal: Codable, Sendable, Hashable, Identifiable {
    /// A state this version does not know reads as `.stale`.
    public enum State: String, LenientEnum {
        case open, done, dismissed, stale

        public static let fallback = State.stale
    }

    /// Who carried a proposal out: the user's click, or the host under a grant the user gave.
    /// On the wire `{"user":{}}` or `{"grant":{"id":"<uuid>"}}`.
    public enum Actor: Codable, Sendable, Hashable {
        case user
        case grant(UUID)

        private enum Case: String, CodingKey {
            case user, grant
        }

        private enum Fields: String, CodingKey {
            case id
        }

        /// Exactly one known case; anything else does not decode.
        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: Case.self)
            guard container.allKeys.count == 1, let kind = container.allKeys.first else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "not one known actor"))
            }
            switch kind {
            case .user:
                self = .user
            case .grant:
                self = .grant(try container.nestedContainer(keyedBy: Fields.self, forKey: .grant).decode(UUID.self, forKey: .id))
            }
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: Case.self)
            switch self {
            case .user:
                _ = container.nestedContainer(keyedBy: Fields.self, forKey: .user)
            case .grant(let id):
                var fields = container.nestedContainer(keyedBy: Fields.self, forKey: .grant)
                try fields.encode(id, forKey: .id)
            }
        }
    }

    public let id: UUID
    public let messageId: UUID
    public let action: ThreadAction
    public let state: State
    public let doneBy: Actor?

    /// `state` is `.stale` whatever is passed when `action` is `.unknown`.
    public init(id: UUID, messageId: UUID, action: ThreadAction, state: State, doneBy: Actor? = nil) {
        self.id = id
        self.messageId = messageId
        self.action = action
        self.state = action == .unknown ? .stale : state
        self.doneBy = doneBy
    }

    /// The same proposal in another state.
    public func with(state: State, doneBy: Actor? = nil) -> SupervisorProposal {
        SupervisorProposal(id: id, messageId: messageId, action: action, state: state, doneBy: doneBy)
    }

    private enum CodingKeys: String, CodingKey {
        case id, messageId, action, state, doneBy
    }

    /// An action that is unknown or does not decode reads as `.unknown`, so the record
    /// arrives, stale. (Such a record cannot be encoded again: an unknown action is never sent.)
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try container.decode(UUID.self, forKey: .id), messageId: try container.decode(UUID.self, forKey: .messageId),
            action: (try? container.decode(ThreadAction.self, forKey: .action)) ?? .unknown,
            state: try container.decode(State.self, forKey: .state),
            doneBy: try container.decodeIfPresent(Actor.self, forKey: .doneBy))
    }
}
