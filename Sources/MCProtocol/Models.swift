import Foundation

public enum SessionStatus: String, Codable, Sendable {
    case working, waitingOnMe, idle, done, errored
}

public struct SessionInfo: Codable, Sendable, Identifiable, Hashable {
    public let id: String
    public let name: String
    public let projectPath: String
    public let status: SessionStatus
    public let lastActivity: Date
    public let task: String?

    public init(
        id: String,
        name: String,
        projectPath: String,
        status: SessionStatus,
        lastActivity: Date,
        task: String?
    ) {
        self.id = id
        self.name = name
        self.projectPath = projectPath
        self.status = status
        self.lastActivity = lastActivity
        self.task = task
    }
}

public enum Verdict: String, Codable, Sendable {
    case allow, deny
}

public enum DecisionStatus: String, Codable, Sendable {
    case pending, allowed, denied, expired
}

public enum DecidedBy: Codable, Sendable, Hashable {
    case rule(String)
    case user
}

public struct DecisionRecord: Codable, Sendable, Identifiable, Hashable {
    public let id: UUID
    public let sessionId: String
    public let requestId: String
    public let toolName: String
    public let headline: String
    public let detail: String
    public let status: DecisionStatus
    public let decidedBy: DecidedBy?
    public let reason: String?
    public let createdAt: Date
    public let decidedAt: Date?

    public init(
        id: UUID,
        sessionId: String,
        requestId: String,
        toolName: String,
        headline: String,
        detail: String,
        status: DecisionStatus,
        decidedBy: DecidedBy?,
        reason: String?,
        createdAt: Date,
        decidedAt: Date?
    ) {
        self.id = id
        self.sessionId = sessionId
        self.requestId = requestId
        self.toolName = toolName
        self.headline = headline
        self.detail = detail
        self.status = status
        self.decidedBy = decidedBy
        self.reason = reason
        self.createdAt = createdAt
        self.decidedAt = decidedAt
    }
}

public struct ProjectInfo: Codable, Sendable, Hashable {
    public let name: String
    public let path: String

    public init(name: String, path: String) {
        self.name = name
        self.path = path
    }
}

/// The client's view of its link to the host.
public enum ConnectionState: Equatable, Sendable {
    case connecting
    case connected
    case reconnecting(attempt: Int)
    case failed(String)
}
