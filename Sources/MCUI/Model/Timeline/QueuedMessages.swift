import Foundation
import MCProtocol

/// A message sent to a session that its conversation does not show yet. The agent queues
/// input while it works and writes it to its transcript only when it reads it, so until
/// then the session view shows the message as queued (never as delivered).
public struct QueuedMessage: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let text: String
    public let queuedAt: Date

    public init(id: UUID = UUID(), text: String, queuedAt: Date) {
        self.id = id
        self.text = text
        self.queuedAt = queuedAt
    }

    /// Unmatched for `QueuedMessages.staleAfter`: it may never have reached the agent.
    public func isStale(now: Date) -> Bool {
        now.timeIntervalSince(queuedAt) >= QueuedMessages.staleAfter
    }
}

/// The queued messages of every session, oldest first per session, as an immutable value.
///
/// A queued message is matched by the first user message of its session's timeline that
/// has the same text (whitespace normalized), arrived after it was queued, and matched no
/// other queued message. The oldest queued message is matched first.
public struct QueuedMessages: Equatable, Sendable {
    /// After this long unmatched, a queued message "may not have been received".
    public static let staleAfter: TimeInterval = 5 * 60
    /// How much earlier than the queue time a user message may be stamped and still match:
    /// the host's clock and this one need not agree to the second.
    public static let clockTolerance: TimeInterval = 30
    /// Queued messages kept per session; past that the oldest go.
    public static let perSession = 20
    /// Ids of user messages that matched, remembered per session so a timeline sent again
    /// (a reset) never matches them twice.
    static let matchedIdsKept = 50

    public private(set) var bySession: [String: [QueuedMessage]] = [:]
    private var matchedIds: [String: [String]] = [:]

    public init() {}

    public func messages(for sessionId: String) -> [QueuedMessage] {
        bySession[sessionId] ?? []
    }

    /// With `message` queued last for `sessionId`.
    public func adding(_ message: QueuedMessage, to sessionId: String) -> QueuedMessages {
        var next = self
        next.bySession[sessionId] = Array((messages(for: sessionId) + [message]).suffix(Self.perSession))
        return next
    }

    /// Without the queued messages that `items` (newly received for `sessionId`) delivered.
    public func matching(_ items: [TimelineItem], in sessionId: String) -> QueuedMessages {
        guard var queued = bySession[sessionId], !queued.isEmpty else { return self }
        var matched = matchedIds[sessionId] ?? []
        for item in items {
            guard case .userMessage(let text) = item.kind, !matched.contains(item.id) else { continue }
            let normalized = Self.normalize(text)
            guard let index = queued.firstIndex(where: {
                Self.normalize($0.text) == normalized && item.at >= $0.queuedAt - Self.clockTolerance
            }) else { continue }
            queued.remove(at: index)
            matched.append(item.id)
        }
        guard queued.count != bySession[sessionId]?.count else { return self }
        var next = self
        next.bySession[sessionId] = queued.isEmpty ? nil : queued
        next.matchedIds[sessionId] = Array(matched.suffix(Self.matchedIdsKept))
        return next
    }

    /// Only the sessions for which `keep` holds.
    public func keeping(_ keep: (String) -> Bool) -> QueuedMessages {
        var next = QueuedMessages()
        next.bySession = bySession.filter { keep($0.key) }
        next.matchedIds = matchedIds.filter { keep($0.key) }
        return next
    }

    /// Trimmed, every run of whitespace (line breaks included) one space.
    public static func normalize(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
    }
}
