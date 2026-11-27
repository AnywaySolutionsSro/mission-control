import Foundation
import MCProtocol

/// A pending decision, sanitized once when it arrives so views only format.
public struct DecisionCardModel: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let sessionId: String
    public let headline: String
    /// "Bash · why it needs you".
    public let summary: String
    public let toolLabel: String
    /// The command or path, every hidden scalar shown as a visible token.
    public let detail: RevealedText
    /// True for shell commands, which get a `$` prompt in the well.
    public let showsPrompt: Bool
    public let projectName: String
    public let sessionName: String
    public let createdAt: Date
    let searchKey: String
}

/// The sanitized, session-independent part of a card, cached per record.
struct SanitizedDecision: Equatable {
    let record: DecisionRecord
    let headline: String
    let summary: String
    let toolLabel: String
    let detail: RevealedText

    init(_ record: DecisionRecord) {
        self.record = record
        let tool = CardText.plain(record.toolName, maxLength: AppModel.Limits.tool)
        headline = CardText.plain(record.headline, maxLength: AppModel.Limits.headline)
        let reason = record.reason.map { CardText.plain($0, maxLength: AppModel.Limits.summary) } ?? ""
        summary = reason.isEmpty ? tool : tool + " · " + reason
        toolLabel = tool.uppercased()
        detail = CardText.reveal(record.detail, maxLength: AppModel.Limits.detail)
    }
}

public struct SessionRowModel: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let projectName: String
    public let projectPath: String
    public let task: String
    public let status: SessionStatus
    public let lastActivity: Date

    init(_ session: SessionInfo) {
        id = session.id
        name = CardText.plain(session.name, maxLength: AppModel.Limits.name)
        projectName = CardText.projectName(session.projectPath)
        projectPath = session.projectPath
        task = session.task.map { CardText.plain($0, maxLength: AppModel.Limits.task) } ?? ""
        status = session.status
        lastActivity = session.lastActivity
    }
}

/// Sessions of one project, for the board.
public struct SessionGroup: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let sessions: [SessionRowModel]
}

/// One entry of the "Decided for you" feed.
public struct DecidedRowModel: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let headline: String
    public let summary: String
    public let status: DecisionStatus
    public let decidedBy: String
    public let decidedAt: Date

    init(_ record: DecisionRecord) {
        let sanitized = SanitizedDecision(record)
        id = record.id
        headline = sanitized.headline
        summary = sanitized.summary
        status = record.status
        decidedBy = Self.label(record.decidedBy)
        decidedAt = record.decidedAt ?? record.createdAt
    }

    private static func label(_ decidedBy: DecidedBy?) -> String {
        switch decidedBy {
        case .rule(let name): "rule · " + CardText.plain(name, maxLength: AppModel.Limits.name)
        case .user: "you"
        case nil: "host"
        }
    }
}

public struct SidebarProject: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let isWaiting: Bool
}

public struct Toast: Identifiable, Equatable, Sendable {
    public enum Kind: Sendable {
        case conflict, error
    }

    public let id: UUID
    public let kind: Kind
    public let message: String
}
