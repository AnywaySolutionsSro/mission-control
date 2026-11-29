import Foundation
import MCProtocol

/// The messages whose `clientId` the engine remembers (`HostEngine+Compose`), so that a
/// message is given to its agent once however often a client sends it, and so that what
/// the agent later says about it reaches the client that last asked.
///
/// A client sends a message again under the same `clientId` when it never heard an answer:
/// the link dropped after the send (spec §7a row 3). The repeat is acknowledged and never
/// sent again. It also moves the message to the repeating connection (`rebind`): the old
/// connection is usually gone, and the agent's later word must reach the new one.
///
/// Bounded: at most `maxTracked` messages, the oldest forgotten half at a time, so tracking
/// stays linear however many messages are sent.
struct RecentInputs {
    static let maxTracked = 4_096

    /// One message a client sent.
    struct Entry {
        let sessionId: String
        /// The connection that sent it (or repeated it last): the agent's word goes there.
        var client: ClientOutbox?
        /// What became of it, as far as the engine knows; nil while unknown.
        var state: InputState?
        /// Its send to the agent is under way: the answer to that send is still to come.
        var isSending: Bool
    }

    /// What a repeated `clientId` is answered with (`repeatAnswer`).
    enum Repeat: Equatable {
        /// The engine knows what became of it.
        case known(InputState)
        /// Its first send has not returned: that send answers, also to the repeating client.
        case underWay
        /// Its send ended without a word (a timed-out write): it may or may not have landed.
        case uncertain
        /// The id was given to a message for another session.
        case otherSession
    }

    private(set) var entries: [UUID: Entry] = [:]
    /// The order messages were tracked in, oldest first, from `head` on.
    private var order: [UUID] = []
    private var head = 0

    subscript(clientId: UUID) -> Entry? {
        entries[clientId]
    }

    var count: Int { entries.count }

    /// Remembers a new message whose send is starting. An id already tracked is left as it is.
    mutating func track(_ clientId: UUID, sessionId: String, client: ClientOutbox?) {
        guard entries[clientId] == nil else { return }
        entries[clientId] = Entry(sessionId: sessionId, client: client, state: nil, isSending: true)
        order.append(clientId)
        guard order.count - head > Self.maxTracked else { return }
        let cut = head + Self.maxTracked / 2
        for id in order[head..<cut] { entries[id] = nil }
        head = cut
        if head > Self.maxTracked {
            order.removeFirst(head)
            head = 0
        }
    }

    /// What a repeat of `clientId` for `sessionId` gets, or nil when the id is new. A repeat
    /// from a live connection (`client` not nil) takes the message over: the agent's later
    /// word about it goes there from now on.
    mutating func repeatAnswer(_ clientId: UUID, sessionId: String, client: ClientOutbox?) -> Repeat? {
        guard var entry = entries[clientId] else { return nil }
        guard entry.sessionId == sessionId else { return .otherSession }
        if let client {
            entry.client = client
            entries[clientId] = entry
        }
        if let state = entry.state { return .known(state) }
        return entry.isSending ? .underWay : .uncertain
    }

    /// Records what became of a tracked message; its send is over. A message that was
    /// dropped or delivered stays so: a later word about it cannot take that back.
    mutating func note(_ clientId: UUID, _ state: InputState) {
        guard var entry = entries[clientId] else { return }
        entry.isSending = false
        if entry.state == .dropped || (entry.state == .delivered && state == .queued) {
            entries[clientId] = entry
            return
        }
        entry.state = state
        entries[clientId] = entry
    }

    /// The send of a tracked message ended without a word on it (it may have landed).
    mutating func noteUncertain(_ clientId: UUID) {
        entries[clientId]?.isSending = false
    }

    /// What became of message `clientId`, or `fallback` when the engine has no word on it.
    func state(of clientId: UUID, or fallback: InputState) -> InputState {
        entries[clientId]?.state ?? fallback
    }

    /// The answer to taking back message `clientId` that the agent did not take back:
    /// `dropped` when it was dropped meanwhile, else `delivered` (the agent has it).
    func settled(_ clientId: UUID) -> InputState {
        entries[clientId]?.state == .dropped ? .dropped : .delivered
    }
}
