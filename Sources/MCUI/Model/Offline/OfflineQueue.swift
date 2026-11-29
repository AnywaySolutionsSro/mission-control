import Foundation
import MCProtocol

/// An action taken while the host was unreachable, sent once the link is back.
public struct QueuedAction: Identifiable, Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// The verdict on a decision, with the card's record to restore it if cancelled.
        case decide(DecisionRecord, verdict: Verdict, message: String?)
        /// `clientId` is minted when the message is queued, so a resend names the same message.
        case sendText(sessionId: String, text: String, clientId: UUID, mentions: [Mention] = [])
    }

    public let id: UUID
    public let kind: Kind
    public let queuedAt: Date
    /// One sanitized line for the chip, e.g. `Approve “git push”`.
    public let label: String

    public init(id: UUID = UUID(), kind: Kind, queuedAt: Date, label: String) {
        self.id = id
        self.kind = kind
        self.queuedAt = queuedAt
        self.label = label
    }

    /// The message this action sends.
    var message: ClientMessage {
        switch kind {
        case .decide(let record, let verdict, let text): .decide(id: record.id, verdict: verdict, message: text)
        case .sendText(let sessionId, let text, let clientId, let mentions):
            .sendText(sessionId: sessionId, text: text, clientId: clientId, mentions: mentions.isEmpty ? nil : mentions)
        }
    }

    var decisionId: UUID? {
        guard case .decide(let record, _, _) = kind else { return nil }
        return record.id
    }

    var sessionId: String {
        switch kind {
        case .decide(let record, _, _): record.sessionId
        case .sendText(let sessionId, _, _, _): sessionId
        }
    }
}

/// The actions waiting for the link, oldest first. Bounded; messages expire after
/// `messageLifetime`, verdicts only with their decision (`pruned`).
public struct OfflineQueue: Equatable, Sendable {
    public static let capacity = 20
    public static let messageLifetime: TimeInterval = 600

    public private(set) var items: [QueuedAction] = []

    public init(items: [QueuedAction] = []) {
        self.items = items
    }

    public var isFull: Bool { items.count >= Self.capacity }

    public var decisionIds: Set<UUID> { Set(items.compactMap(\.decisionId)) }

    /// The queue with `action` at the end, or nil when it is full.
    public func adding(_ action: QueuedAction) -> OfflineQueue? {
        isFull ? nil : OfflineQueue(items: items + [action])
    }

    public func removing(_ id: UUID) -> OfflineQueue {
        OfflineQueue(items: items.filter { $0.id != id })
    }

    /// What may still be sent at `now`, and what may not: a verdict whose decision is no
    /// longer pending, an action on a session that is gone, a message older than
    /// `messageLifetime`.
    public func pruned(
        now: Date,
        isPending: (UUID) -> Bool,
        hasSession: (String) -> Bool
    ) -> (kept: OfflineQueue, dropped: [QueuedAction]) {
        let split = Dictionary(grouping: items) { item in
            Self.isSendable(item, now: now, isPending: isPending, hasSession: hasSession)
        }
        return (OfflineQueue(items: split[true] ?? []), split[false] ?? [])
    }

    private static func isSendable(
        _ item: QueuedAction,
        now: Date,
        isPending: (UUID) -> Bool,
        hasSession: (String) -> Bool
    ) -> Bool {
        guard hasSession(item.sessionId) else { return false }
        switch item.kind {
        case .decide(let record, _, _): return isPending(record.id)
        case .sendText: return now.timeIntervalSince(item.queuedAt) < messageLifetime
        }
    }
}
