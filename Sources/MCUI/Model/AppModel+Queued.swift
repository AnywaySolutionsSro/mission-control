import Foundation
import MCProtocol

/// One queued message as the conversation draws it.
public struct QueuedBubbleModel: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let text: String
    public let queuedAt: Date
    /// Unmatched for `QueuedMessages.staleAfter`.
    public let isStale: Bool
}

/// Messages the agent has not read yet: shown as queued from the moment they go to the
/// host until the session's timeline has the matching user message, which replaces them.
/// Ruling: every message that goes to the host is queued, whatever the session's status;
/// at an idle prompt the agent reads it within a second, so the bubble only flashes.
/// A message waiting for the connection is the offline queue's chip until it is sent.
extension AppModel {
    /// The queued bubbles of `sessionId`, oldest first.
    public func queuedBubbles(for sessionId: String) -> [QueuedBubbleModel] {
        queuedMessages.messages(for: sessionId).map {
            QueuedBubbleModel(id: $0.id, text: $0.text, queuedAt: $0.queuedAt, isStale: $0.isStale(now: now))
        }
    }

    /// `text` went to the host for `sessionId`.
    func noteQueued(_ text: String, for sessionId: String) {
        queuedMessages = queuedMessages.adding(QueuedMessage(text: text, queuedAt: clock()), to: sessionId)
    }

    /// Items newly received for `sessionId` deliver the queued messages they match.
    func matchQueued(_ items: [TimelineItem], in sessionId: String) {
        let next = queuedMessages.matching(items, in: sessionId)
        if next != queuedMessages {
            queuedMessages = next
        }
    }

    /// Queued messages of sessions that ended (gone, or done) are dropped.
    func pruneQueuedMessages() {
        let live = Set(sessions.filter { $0.status != .done }.map(\.id))
        let next = queuedMessages.keeping(live.contains)
        if next != queuedMessages {
            queuedMessages = next
        }
    }
}
