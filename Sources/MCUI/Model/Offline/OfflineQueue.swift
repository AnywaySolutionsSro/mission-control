import Foundation
import MCProtocol

/// A verdict given while the host was unreachable, sent once the link is back. Messages wait
/// apart, in `HeldSends`.
public struct QueuedAction: Identifiable, Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// The verdict on a decision, with the card's record to restore it if cancelled.
        case decide(DecisionRecord, verdict: Verdict, message: String?)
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
        }
    }

    /// The decision's record as the card showed it.
    var record: DecisionRecord {
        switch kind {
        case .decide(let record, _, _): record
        }
    }

    var verdict: Verdict {
        switch kind {
        case .decide(_, let verdict, _): verdict
        }
    }

    /// The note the verdict carries, if any.
    var note: String? {
        switch kind {
        case .decide(_, _, let message): message
        }
    }

    var decisionId: UUID { record.id }

    var sessionId: String { record.sessionId }
}

/// The verdicts waiting for the link, oldest first. Bounded; a verdict goes with its decision
/// or its session, or once it has waited `verdictLifetime` (`pruned`).
public struct OfflineQueue: Equatable, Sendable {
    public static let capacity = 20
    /// How long a verdict waits for the link (Z0 M-10): an approval given ten minutes ago is
    /// not sent on its own; the card comes back to decide again.
    public static let verdictLifetime: TimeInterval = 600

    public private(set) var items: [QueuedAction] = []

    public init(items: [QueuedAction] = []) {
        self.items = items
    }

    public var isFull: Bool { items.count >= Self.capacity }

    public var decisionIds: Set<UUID> { Set(items.map(\.decisionId)) }

    /// The queue with `action` at the end, or nil when it is full.
    public func adding(_ action: QueuedAction) -> OfflineQueue? {
        isFull ? nil : OfflineQueue(items: items + [action])
    }

    public func removing(_ id: UUID) -> OfflineQueue {
        OfflineQueue(items: items.filter { $0.id != id })
    }

    /// What may still be sent, and what may not: a verdict whose decision is no longer
    /// pending, or whose session is gone (`dropped`), and one that waited `verdictLifetime`
    /// by `now` (`expired`).
    public func pruned(
        now: Date, isPending: (UUID) -> Bool, hasSession: (String) -> Bool
    ) -> (kept: OfflineQueue, dropped: [QueuedAction], expired: [QueuedAction]) {
        let gone = items.filter { !hasSession($0.sessionId) || !isPending($0.decisionId) }
        let goneIds = Set(gone.map(\.id))
        let expired = items.filter { !goneIds.contains($0.id) && now.timeIntervalSince($0.queuedAt) >= Self.verdictLifetime }
        let out = goneIds.union(expired.map(\.id))
        return (OfflineQueue(items: items.filter { !out.contains($0.id) }), gone, expired)
    }
}
