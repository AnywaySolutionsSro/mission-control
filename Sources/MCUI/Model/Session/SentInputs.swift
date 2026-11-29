import Foundation
import MCProtocol

/// A message the user sent to a session that its conversation does not show yet: the
/// composer's pending chip. `id` is the message's `clientId` on the wire.
public struct SentInput: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let text: String
    public let sentAt: Date
    /// What the host last said became of it (`ServerMessage.inputState`); nil until it says.
    public let state: InputState?

    public init(id: UUID, text: String, sentAt: Date, state: InputState? = nil) {
        self.id = id
        self.text = text
        self.sentAt = sentAt
        self.state = state
    }

    /// The id the drivers give the user's item for this message (`clientId`, lowercased).
    public var itemId: String { id.uuidString.lowercased() }

    public func with(state: InputState) -> SentInput {
        SentInput(id: id, text: text, sentAt: sentAt, state: state)
    }
}

/// The pending messages of every session, oldest first per session, as an immutable value.
///
/// Composer messages are never held back here: each one has already gone to the host
/// (`AppModel+Compose`). This only remembers them until the conversation shows them, so the
/// user sees what became of a message sent while the agent worked:
/// - `queued`: waiting for the current step; it can be taken back.
/// - `delivered`: taken into the running turn. The chip goes once the timeline shows the
///   message (`shown(by:)`), or the turn ends (`settled(in:)`).
/// - `dropped`: an interrupt ended the turn first; the chip stays, with "Send again".
public struct SentInputs: Equatable, Sendable {
    /// Pending messages kept per session; past that the oldest go.
    public static let perSession = 20
    /// How much earlier than the send a user item may be stamped and still match by text:
    /// the host's clock and this one need not agree to the second.
    public static let clockTolerance: TimeInterval = 30

    private var bySession: [String: [SentInput]] = [:]

    public init() {}

    public func pending(for sessionId: String) -> [SentInput] {
        bySession[sessionId] ?? []
    }

    public func input(_ id: UUID, in sessionId: String) -> SentInput? {
        pending(for: sessionId).first { $0.id == id }
    }

    /// With `input` last for `sessionId`.
    public func adding(_ input: SentInput, to sessionId: String) -> SentInputs {
        replacing(sessionId, with: Array((pending(for: sessionId) + [input]).suffix(Self.perSession)))
    }

    /// With the host's `state` for one message. `.delivered` keeps the chip, marked, until
    /// the timeline shows the message (`shown(by:)`); an unknown message changes nothing.
    public func applying(_ state: InputState, clientId: UUID, in sessionId: String) -> SentInputs {
        let inputs = pending(for: sessionId)
        guard let index = inputs.firstIndex(where: { $0.id == clientId }) else { return self }
        var next = inputs
        next[index] = inputs[index].with(state: state)
        return replacing(sessionId, with: next)
    }

    public func removing(_ id: UUID, from sessionId: String) -> SentInputs {
        let inputs = pending(for: sessionId)
        guard inputs.contains(where: { $0.id == id }) else { return self }
        return replacing(sessionId, with: inputs.filter { $0.id != id })
    }

    /// Without the messages that `items` (received for `sessionId`) show. A user item whose
    /// id is a message's `itemId` shows it. With `matchingText` (new items only, never a
    /// reset), a user item with the same text, stamped no earlier than the send, shows the
    /// oldest such message that was not dropped: for a host that names items its own way.
    public func shown(by items: [TimelineItem], in sessionId: String, matchingText: Bool) -> SentInputs {
        var inputs = pending(for: sessionId)
        guard !inputs.isEmpty else { return self }
        for item in items {
            guard case .userMessage(let text) = item.kind else { continue }
            if let index = inputs.firstIndex(where: { $0.itemId == item.id }) {
                inputs.remove(at: index)
            } else if matchingText, let index = Self.textMatch(text, at: item.at, in: inputs) {
                inputs.remove(at: index)
            }
        }
        guard inputs.count != pending(for: sessionId).count else { return self }
        return replacing(sessionId, with: inputs)
    }

    /// The turn ended: the delivered messages are in the conversation by now.
    public func settled(in sessionId: String) -> SentInputs {
        let inputs = pending(for: sessionId)
        let kept = inputs.filter { $0.state != .delivered }
        guard kept.count != inputs.count else { return self }
        return replacing(sessionId, with: kept)
    }

    /// Only the sessions for which `keep` holds.
    public func keeping(_ keep: (String) -> Bool) -> SentInputs {
        var next = SentInputs()
        next.bySession = bySession.filter { keep($0.key) }
        return next
    }

    /// Trimmed, every run of whitespace (line breaks included) one space.
    public static func normalize(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
    }

    private static func textMatch(_ text: String, at date: Date, in inputs: [SentInput]) -> Int? {
        let normalized = normalize(text)
        return inputs.firstIndex {
            $0.state != .dropped && date >= $0.sentAt - clockTolerance && normalize($0.text) == normalized
        }
    }

    private func replacing(_ sessionId: String, with inputs: [SentInput]) -> SentInputs {
        var next = self
        next.bySession[sessionId] = inputs.isEmpty ? nil : inputs
        return next
    }
}
