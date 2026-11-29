import Foundation
import MCProtocol

/// A message the user sent while the Studio was unreachable (spec R26): it waits here, shown
/// as "Waiting for the Studio", until the link is back, then goes under the `clientId` it was
/// given when it was held. The Studio takes a repeated `clientId` once, so nothing a resend
/// adds can type it twice.
public struct HeldSend: Equatable, Identifiable, Sendable {
    /// The message's `clientId` on the wire, minted when it was held.
    public let id: UUID
    public let sessionId: String
    public let text: String
    public let mentions: [Mention]
    public let heldAt: Date

    public init(id: UUID, sessionId: String, text: String, mentions: [Mention] = [], heldAt: Date) {
        self.id = id
        self.sessionId = sessionId
        self.text = text
        self.mentions = mentions
        self.heldAt = heldAt
    }

    /// The message as it goes once the link is back (no mentions: `nil` on the wire).
    var message: ClientMessage {
        .sendText(sessionId: sessionId, text: text, clientId: id, mentions: mentions.isEmpty ? nil : mentions)
    }
}

/// Every held message, oldest first, as an immutable value. Bounded: past `capacity` a new
/// message is refused (the draft stays in the composer). A held message never expires: it is
/// in plain view and the user can cancel it. Only a session that ended takes its own with it.
public struct HeldSends: Equatable, Sendable {
    public static let capacity = 50
    public static let fullMessage = "Too many messages are waiting for the Studio"

    public private(set) var items: [HeldSend] = []

    public init(items: [HeldSend] = []) {
        self.items = items
    }

    public var isEmpty: Bool { items.isEmpty }

    /// The held messages of `sessionId`, oldest first.
    public func held(for sessionId: String) -> [HeldSend] {
        items.filter { $0.sessionId == sessionId }
    }

    /// With `send` last, or nil when `capacity` are held already.
    public func adding(_ send: HeldSend) -> HeldSends? {
        items.count >= Self.capacity ? nil : HeldSends(items: items + [send])
    }

    public func removing(_ id: UUID) -> HeldSends {
        HeldSends(items: items.filter { $0.id != id })
    }

    /// What may still be sent, and what may not: the messages of sessions for which `isLive`
    /// no longer holds.
    public func pruned(isLive: (String) -> Bool) -> (kept: HeldSends, dropped: [HeldSend]) {
        let split = Dictionary(grouping: items) { isLive($0.sessionId) }
        return (HeldSends(items: split[true] ?? []), split[false] ?? [])
    }
}
