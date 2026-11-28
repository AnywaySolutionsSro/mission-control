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

    public init(
        id: UUID, projectPath: String, kind: Kind, title: String, rationale: String,
        proposedPrompt: String?, businessLogic: Bool, status: Status, createdAt: Date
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
    /// What the user was looking at when they wrote it (the global thread only; one line,
    /// `SupervisorContext.label`). Absent from older peers.
    public let contextLabel: String?

    public init(
        id: UUID, projectPath: String, role: Role, body: String, at: Date, ideaId: UUID?, contextLabel: String? = nil
    ) {
        self.id = id
        self.projectPath = projectPath
        self.role = role
        self.body = body
        self.at = at
        self.ideaId = ideaId
        self.contextLabel = contextLabel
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
