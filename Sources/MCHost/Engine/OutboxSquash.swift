import Foundation
import MCProtocol

/// Squashing in a client's outbox (spec §8a.7): what waits to be written is made smaller
/// before it goes, never different in effect. A client applying the squashed queue ends with
/// the same conversation, the same rows in the same order, as one applying every message.
///
/// - Appends to one item merge: `He` at 0 then `llo` at 2 is `Hello` at 0. So do the
///   Supervisor's deltas to one reply (`threadDelta`), when no other message about that
///   reply waits between them.
/// - A newer whole item replaces an older one still waiting alone in its message, in that
///   message's place, and the appends to it that wait after the older one go.
/// - A reset drops what waits for that session's timeline: it carries all of it.
/// - Decisions, other events and input states are never squashed, and go before every
///   timeline update that waits.
///
/// A queue entry without a message (`Slot.message == nil`) is opaque: a line in pieces, or a
/// line that was queued as bytes. It is never changed or dropped, and no append or item is
/// merged or replaced across it; only a priority message goes ahead of it.
enum OutboxSquash {
    /// The text an append may merge into, in UTF-8 bytes: the merged line stays small.
    static let maxMergedBytes = 8 * 1_024

    /// One queued message, and where it came from.
    struct Slot: Equatable {
        enum Origin: Equatable {
            /// Unchanged, at this index of the queue before the squash.
            case queued(Int)
            /// The message just enqueued, unchanged.
            case incoming
            /// New or changed: its line is encoded again.
            case changed
        }

        var message: ServerMessage?
        var origin: Origin
    }

    /// `message` into `queue`, squashed.
    static func enqueue(_ message: ServerMessage, into queue: inout [ServerMessage]) {
        var slots = queue.enumerated().map { Slot(message: $1, origin: .queued($0)) }
        enqueue(message, into: &slots)
        queue = slots.compactMap(\.message)
    }

    /// `message` into `slots`, squashed; every slot it changes or adds is marked.
    static func enqueue(_ message: ServerMessage, into slots: inout [Slot]) {
        switch message {
        case _ where message.isPriority:
            // After the priority messages already waiting, before everything else.
            let index = slots.firstIndex { $0.message?.isPriority != true } ?? slots.endIndex
            slots.insert(Slot(message: message, origin: .incoming), at: index)
        case .timeline(let session, _, true):
            slots.removeAll { $0.message?.timelineSession == session }
            slots.append(Slot(message: message, origin: .incoming))
        case .timelineAppend(let session, let item, let offset, let text):
            if !mergeAppend(session: session, item: item, offset: offset, text: text, into: &slots) {
                slots.append(Slot(message: message, origin: .incoming))
            }
        case .threadDelta(let thread, let id, let offset, let text):
            if !mergeDelta(thread: thread, id: id, offset: offset, text: text, into: &slots) {
                slots.append(Slot(message: message, origin: .incoming))
            }
        case .timeline(let session, let items, false):
            let left = items.filter { !replace($0, session: session, in: &slots) }
            guard !left.isEmpty else { return }
            let origin: Slot.Origin = left.count == items.count ? .incoming : .changed
            slots.append(Slot(message: .timeline(sessionId: session, items: left, reset: false), origin: origin))
        default:
            slots.append(Slot(message: message, origin: .incoming))
        }
    }

    /// Merges the append into the last message that waits for that item, when that one is an
    /// append ending where this one starts. False when it cannot.
    private static func mergeAppend(
        session: String, item: String, offset: Int, text: String, into slots: inout [Slot]
    ) -> Bool {
        guard let index = latest(item, session: session, in: slots),
              case .timelineAppend(_, _, let start, let before)? = slots[index].message,
              start + before.unicodeScalars.count == offset,
              before.utf8.count + text.utf8.count <= maxMergedBytes
        else { return false }
        slots[index] = Slot(
            message: .timelineAppend(sessionId: session, itemId: item, offset: start, text: before + text), origin: .changed)
        return true
    }

    /// Merges a reply's delta into the last delta to that reply that waits, when it ends where
    /// this one starts and no other message about the reply (its activity or the whole reply)
    /// or opaque slot waits after it. False when it cannot.
    private static func mergeDelta(thread: String, id: UUID, offset: Int, text: String, into slots: inout [Slot]) -> Bool {
        for index in slots.indices.reversed() {
            switch slots[index].message {
            case nil:
                return false
            case .threadDelta(thread, id, let start, let before)?:
                guard start + before.unicodeScalars.count == offset, before.utf8.count + text.utf8.count <= maxMergedBytes
                else { return false }
                slots[index] = Slot(
                    message: .threadDelta(thread: thread, messageId: id, offset: start, text: before + text), origin: .changed)
                return true
            case .threadActivity(_, id, _)?:
                return false
            case .threadMessage(let message)? where message.id == id:
                return false
            default:
                continue
            }
        }
        return false
    }

    /// A whole `item`: the appends to it that wait after its last whole message go, since it
    /// carries their text; then, when that message has it alone, it is replaced there. True
    /// when it was, so the item need not go again.
    private static func replace(_ item: TimelineItem, session: String, in slots: inout [Slot]) -> Bool {
        while let index = latest(item.id, session: session, in: slots), slots[index].message?.isAppend == true {
            slots.remove(at: index)
        }
        guard let index = latest(item.id, session: session, in: slots),
              case .timeline(_, let items, false)? = slots[index].message, items.count == 1
        else { return false }
        slots[index] = Slot(message: .timeline(sessionId: session, items: [item], reset: false), origin: .changed)
        return true
    }

    /// The last slot that touches `item` of `session`; nil when none does since the last
    /// reset of that session (a reset carries every item: what waits before it is replaced
    /// by it) or since the last opaque slot. An opaque slot may be a version of the item in
    /// pieces: merging into or replacing a message before it would put text or a row out of
    /// order with it.
    private static func latest(_ item: String, session: String, in slots: [Slot]) -> Int? {
        for index in slots.indices.reversed() {
            switch slots[index].message {
            case nil, .timeline(session, _, true)?:
                return nil
            case .timeline(session, let items, false)? where items.contains(where: { $0.id == item }):
                return index
            case .timelineAppend(session, item, _, _)?:
                return index
            default:
                continue
            }
        }
        return nil
    }
}

extension ServerMessage {
    /// Never squashed, and ahead of the timeline in an outbox: events (decisions among them)
    /// and the state of a sent message.
    var isPriority: Bool {
        switch self {
        case .event, .inputState: true
        default: false
        }
    }

    /// Squashing may change the lane for it: a timeline message, an append, or one that goes
    /// ahead of them. Anything else is queued as it is.
    var isSquashable: Bool {
        switch self {
        case .timeline, .timelineAppend, .threadDelta: true
        default: isPriority
        }
    }

    /// The session of a timeline message or an append.
    fileprivate var timelineSession: String? {
        switch self {
        case .timeline(let session, _, _), .timelineAppend(let session, _, _, _): session
        default: nil
        }
    }

    fileprivate var isAppend: Bool {
        if case .timelineAppend = self { true } else { false }
    }
}
