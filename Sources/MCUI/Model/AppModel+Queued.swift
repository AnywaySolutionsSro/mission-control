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

/// "Send now" (Control-Return): Claude Code's `chat:sendNow`, which sends its queued
/// messages, and the draft with them, without waiting for the current step. Only for a
/// working Claude session on a connected host; anything else is an ordinary send.
extension AppModel {
    /// Whether "send now" acts on `sessionId` rather than sending as usual.
    public func canSendNow(_ sessionId: String) -> Bool {
        guard connection == .connected, let session = sessions.first(where: { $0.id == sessionId }) else { return false }
        return session.agent == .claude && session.status == .working
    }

    /// Control-Return in the composer. With a draft: sent now while Claude works, sent as
    /// usual otherwise. Without one: what Claude has queued goes now (`sendQueuedNow`).
    public func sendComposerNow() {
        guard let id = selection.sessionId else { return }
        // Attachments upload first: Control-Return then sends the ordinary way, with them.
        guard !attachments.hasAttachments(id) else { return sendComposer() }
        let text = (composerDrafts[id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            sendQueuedNow(sessionId: id)
            return
        }
        guard canSendNow(id) else {
            sendComposer()
            return
        }
        onSend(.sendNow(sessionId: id, text: text))
        noteQueued(text, for: id)
        composerDrafts[id] = nil
        conversationJumpedToLatest()
    }

    /// A queued bubble's "Send now": Claude sends everything it has queued, at once (it
    /// cannot pick one message).
    public func sendQueuedNow(sessionId: String) {
        guard canSendNow(sessionId) else { return }
        onSend(.sendNow(sessionId: sessionId, text: ""))
    }
}
