import Foundation

/// The supervisor's view of one project: a summary, ideas and a discussion thread. All text
/// here was written by a model reading untrusted repository content and transcripts:
/// clients sanitize it before display and never interpret it as markup or commands.
public struct ProjectSummary: Codable, Sendable, Hashable {
    public let projectPath: String
    public let generatedAt: Date
    /// The git HEAD the summary was made from, when known.
    public let headSha: String?
    /// Markdown source, bounded by the host (≤ 16 KiB).
    public let body: String

    public init(projectPath: String, generatedAt: Date, headSha: String?, body: String) {
        self.projectPath = projectPath
        self.generatedAt = generatedAt
        self.headSha = headSha
        self.body = body
    }
}

public struct SupervisorIdea: Codable, Sendable, Hashable, Identifiable {
    public enum Kind: String, Codable, Sendable, Hashable {
        case idea, recommendation, opinion, question
    }

    public enum Status: String, Codable, Sendable, Hashable {
        case new, accepted, dismissed, snoozed, discussing
    }

    public let id: UUID
    public let projectPath: String
    public let kind: Kind
    /// One line, ≤ 120 characters.
    public let title: String
    /// Markdown, ≤ 4 KiB.
    public let rationale: String
    /// The prompt a new session would start with if the idea is accepted (≤ 4 KiB).
    public let proposedPrompt: String?
    /// The supervisor thinks a decision about business logic is involved: shown badged.
    public let businessLogic: Bool
    public let status: Status
    public let createdAt: Date
    /// The session the user started from this idea, as the host recorded it (W4-FIX).
    /// Absent from older hosts, and a malformed one reads as none.
    public let started: ProposalStart?

    public init(
        id: UUID, projectPath: String, kind: Kind, title: String, rationale: String,
        proposedPrompt: String?, businessLogic: Bool, status: Status, createdAt: Date, started: ProposalStart? = nil
    ) {
        self.id = id
        self.projectPath = projectPath
        self.kind = kind
        self.title = title
        self.rationale = rationale
        self.proposedPrompt = proposedPrompt
        self.businessLogic = businessLogic
        self.status = status
        self.createdAt = createdAt
        self.started = started
    }

    private enum CodingKeys: String, CodingKey {
        case id, projectPath, kind, title, rationale, proposedPrompt, businessLogic, status, createdAt, started
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        projectPath = try container.decode(String.self, forKey: .projectPath)
        kind = try container.decode(Kind.self, forKey: .kind)
        title = try container.decode(String.self, forKey: .title)
        rationale = try container.decode(String.self, forKey: .rationale)
        proposedPrompt = try container.decodeIfPresent(String.self, forKey: .proposedPrompt)
        businessLogic = try container.decode(Bool.self, forKey: .businessLogic)
        status = try container.decode(Status.self, forKey: .status)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        started = (try? container.decodeIfPresent(ProposalStart.self, forKey: .started)) ?? nil
    }
}

public struct ThreadMessage: Codable, Sendable, Hashable, Identifiable {
    public enum Role: String, Codable, Sendable, Hashable {
        case user, supervisor
    }

    public let id: UUID
    public let projectPath: String
    public let role: Role
    /// Markdown for the supervisor, literal text for the user; ≤ 16 KiB.
    public let body: String
    public let at: Date
    /// The idea this message discusses, if any.
    public let ideaId: UUID?
    /// Something the supervisor proposes the user do from this message (a session to
    /// start). Only a proposal: nothing happens until the user acts on it. `nil` from a
    /// host that predates it, and for an action this version does not know.
    public let action: ThreadAction?
    /// What the user was looking at when they wrote it (the global thread only; one line,
    /// `SupervisorContext.label`). Absent from older peers.
    public let contextLabel: String?
    /// The session the user started from this message's proposal (or from the idea it
    /// carries out), as the host recorded it (W4-FIX). Absent from older hosts, and a
    /// malformed one reads as none.
    public let started: ProposalStart?

    public init(
        id: UUID, projectPath: String, role: Role, body: String, at: Date, ideaId: UUID?, action: ThreadAction? = nil,
        contextLabel: String? = nil, started: ProposalStart? = nil
    ) {
        self.started = started
        self.id = id
        self.projectPath = projectPath
        self.role = role
        self.body = body
        self.at = at
        self.ideaId = ideaId
        self.action = action
        self.contextLabel = contextLabel
    }

    private enum CodingKeys: String, CodingKey {
        case id, projectPath, role, body, at, ideaId, action, contextLabel, started
    }

    /// Tolerant of the action: a malformed or unknown one reads as none, so the message
    /// itself still arrives.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        projectPath = try container.decode(String.self, forKey: .projectPath)
        role = try container.decode(Role.self, forKey: .role)
        body = try container.decode(String.self, forKey: .body)
        at = try container.decode(Date.self, forKey: .at)
        ideaId = try container.decodeIfPresent(UUID.self, forKey: .ideaId)
        let decoded = (try? container.decodeIfPresent(ThreadAction.self, forKey: .action)) ?? nil
        action = decoded == .unknown ? nil : decoded
        contextLabel = try container.decodeIfPresent(String.self, forKey: .contextLabel)
        started = (try? container.decodeIfPresent(ProposalStart.self, forKey: .started)) ?? nil
    }
}

/// What a supervisor message proposes. Encoded as `{"<case>":{...}}`; a case from a newer
/// host decodes as `.unknown` (and is never sent). Every case is only a proposal: the user's
/// click on its card is what acts, through the same request any other click would send.
public enum ThreadAction: Codable, Sendable, Hashable {
    /// Start a session in the message's project with `prompt` (≤ 4 KiB), carrying out
    /// `ideaId` when set. The user picks the permission mode; that pick is the consent.
    case startSession(ideaId: UUID?, prompt: String)
    /// Images of `projectPath`'s repository that could be its logo. The user picks one (or
    /// none); the pick sends `setProjectLogo` with the candidate's path.
    case chooseProjectLogo(projectPath: String, candidates: [ProjectLogoCandidate])
    /// Send `text` to a session, as if typed in its composer, once the user confirms.
    case replyToSession(sessionId: String, text: String)
    /// Remove these leftovers from the Studio's disk once the user confirms. The host
    /// checks each again then; what is listed here is only what it found safe earlier.
    case cleanUp(items: [HousekeepingItem])
    case unknown

    private enum Case: String, CodingKey {
        case startSession, chooseProjectLogo, replyToSession, cleanUp
    }

    private enum Fields: String, CodingKey {
        case ideaId, prompt, projectPath, candidates, sessionId, text, items
    }

    public init(from decoder: any Decoder) throws {
        let keys = try decoder.singleValueContainer().decode([String: JSONValue].self).keys
        guard keys.count == 1, let kind = keys.first.flatMap(Case.init(rawValue:)) else {
            self = .unknown
            return
        }
        let fields = try decoder.container(keyedBy: Case.self).nestedContainer(keyedBy: Fields.self, forKey: kind)
        switch kind {
        case .startSession:
            self = .startSession(
                ideaId: try fields.decodeIfPresent(UUID.self, forKey: .ideaId),
                prompt: try fields.decode(String.self, forKey: .prompt))
        case .chooseProjectLogo:
            self = .chooseProjectLogo(
                projectPath: try fields.decode(String.self, forKey: .projectPath),
                candidates: try fields.decode([ProjectLogoCandidate].self, forKey: .candidates))
        case .replyToSession:
            self = .replyToSession(
                sessionId: try fields.decode(String.self, forKey: .sessionId),
                text: try fields.decode(String.self, forKey: .text))
        case .cleanUp:
            self = .cleanUp(items: try fields.decode([HousekeepingItem].self, forKey: .items))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Case.self)
        switch self {
        case .startSession(let ideaId, let prompt):
            var fields = container.nestedContainer(keyedBy: Fields.self, forKey: .startSession)
            try fields.encodeIfPresent(ideaId, forKey: .ideaId)
            try fields.encode(prompt, forKey: .prompt)
        case .chooseProjectLogo(let projectPath, let candidates):
            var fields = container.nestedContainer(keyedBy: Fields.self, forKey: .chooseProjectLogo)
            try fields.encode(projectPath, forKey: .projectPath)
            try fields.encode(candidates, forKey: .candidates)
        case .replyToSession(let sessionId, let text):
            var fields = container.nestedContainer(keyedBy: Fields.self, forKey: .replyToSession)
            try fields.encode(sessionId, forKey: .sessionId)
            try fields.encode(text, forKey: .text)
        case .cleanUp(let items):
            var fields = container.nestedContainer(keyedBy: Fields.self, forKey: .cleanUp)
            try fields.encode(items, forKey: .items)
        case .unknown:
            throw EncodingError.invalidValue(
                self, .init(codingPath: encoder.codingPath, debugDescription: "an unknown action is never sent"))
        }
    }
}

/// The supervisor's spending against its monthly API credit.
public struct SupervisorBudget: Codable, Sendable, Hashable {
    public enum State: String, Codable, Sendable, Hashable {
        /// No API key stored yet: the supervisor does nothing.
        case notConfigured
        case active
        /// Past the warning threshold: only on-demand work runs.
        case limited
        /// Past the hard stop: nothing runs until the period resets.
        case stopped
    }

    public let state: State
    public let monthlyCapUSD: Double
    public let spentUSD: Double
    public let periodStart: Date
    public let periodEnd: Date
    /// Why the state is what it is, one line.
    public let reason: String?

    public init(state: State, monthlyCapUSD: Double, spentUSD: Double, periodStart: Date, periodEnd: Date, reason: String?) {
        self.state = state
        self.monthlyCapUSD = monthlyCapUSD
        self.spentUSD = spentUSD
        self.periodStart = periodStart
        self.periodEnd = periodEnd
        self.reason = reason
    }
}

/// Everything the project page shows from the supervisor, sent when a client opens it.
public struct ProjectSupervisorState: Codable, Sendable, Hashable {
    public let projectPath: String
    public let summary: ProjectSummary?
    /// Newest first; dismissed ideas are left out.
    public let ideas: [SupervisorIdea]
    /// Oldest first, the latest 200 messages.
    public let thread: [ThreadMessage]
    /// True while the supervisor is working on something for this project.
    public let busy: Bool

    public init(projectPath: String, summary: ProjectSummary?, ideas: [SupervisorIdea], thread: [ThreadMessage], busy: Bool) {
        self.projectPath = projectPath
        self.summary = summary
        self.ideas = ideas
        self.thread = thread
        self.busy = busy
    }
}
