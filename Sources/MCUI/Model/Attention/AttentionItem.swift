import Foundation
import MCProtocol

/// One thing in the "Needs you" queue. Every string is sanitized when the item is made,
/// so views only format.
public struct AttentionItem: Identifiable, Equatable, Sendable {
    /// `<kind>:<session>:<since>` (approvals: `approval:<decision>`): a new occurrence of
    /// the same kind gets a new id, so seen and dismissed marks never hide it.
    public let id: String
    public let kind: AttentionKind
    public let sessionId: String
    public let sessionName: String
    public let projectName: String
    /// How long it has waited: the decision's creation, or the session's last change.
    public let since: Date
    /// When it became something to tell the user about (`stuck`: when the quiet time ran out).
    public let raisedAt: Date
    /// One sanitized line: why it needs you.
    public let reason: String
    /// The pending decision behind an approval.
    public let decisionId: UUID?
    /// Looked at already: still listed, no longer counted on the badge.
    public let isSeen: Bool
    let searchKey: String

    /// What the card is headed with: the kind.
    public var title: String { kind.title }

    public var action: AttentionAction { AttentionAction(kind) }

    /// Approvals leave the queue only by being decided; everything else can be dismissed.
    public var isDismissible: Bool { kind != .approval }

    func seen(_ flag: Bool) -> AttentionItem {
        AttentionItem(
            id: id, kind: kind, sessionId: sessionId, sessionName: sessionName, projectName: projectName,
            since: since, raisedAt: raisedAt, reason: reason, decisionId: decisionId, isSeen: flag,
            searchKey: searchKey
        )
    }
}

/// The primary action on an item.
public enum AttentionAction: Equatable, Sendable {
    /// Approve or Deny, on the decision card as always.
    case decide
    case openSession
    case openTerminal
    case logIn

    init(_ kind: AttentionKind) {
        switch kind {
        case .approval: self = .decide
        case .needsTerminal: self = .openTerminal
        case .loginRequired: self = .logIn
        case .question, .errored, .limitReached, .finished, .stuck: self = .openSession
        }
    }

    public var title: String {
        switch self {
        case .decide: "Review"
        case .openSession: "Open Session"
        case .openTerminal: "Open Terminal"
        case .logIn: "Log In…"
        }
    }

    public var symbol: String {
        switch self {
        case .decide: "checkmark.shield"
        case .openSession: "arrow.up.right.square"
        case .openTerminal: "terminal"
        case .logIn: "person.badge.key"
        }
    }
}

/// The inbox's filter.
public enum AttentionFilter: String, CaseIterable, Identifiable, Sendable {
    case all, approvals, other

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .all: "All"
        case .approvals: "Approvals"
        case .other: "Other"
        }
    }

    func includes(_ kind: AttentionKind) -> Bool {
        switch self {
        case .all: true
        case .approvals: kind == .approval
        case .other: kind != .approval
        }
    }
}
