import Foundation
import MCProtocol

/// Pushing what a watcher is owed: whole items in `timeline` messages, and for a client that
/// reads appends (`TimelineClient.appends`), the new text of a growing item as
/// `timelineAppend` (spec §8a.7, R25). A long answer then costs its length on the wire, not
/// its length times the number of updates.
extension TimelineService {
    /// The text of one append, in UTF-8 bytes: its line stays within `LineParts.splitAbove`
    /// unless JSON escapes most of it.
    static let appendBytes = 16 * 1_024 - 512

    /// One push of what `watcher` is owed: up to `maxBytesPerTick`, and no more messages than
    /// the client has room for. Items go in order; an item the client holds and that only
    /// grew goes as appends, the others whole. Nil when the client could not take a message
    /// (it lost every watch); else whether anything was sent.
    func sendPending(to watcher: inout Watcher, in timeline: SessionTimeline, at now: ContinuousClock.Instant) -> Bool? {
        var ready = ArraySlice(watcher.pending.compactMap { timeline.store.entry($0) })
        var done: Set<String> = []
        var budget = settings.maxBytesPerTick
        var room = watcher.client.room()
        let roomBefore = room
        while let next = ready.first, budget > 0, room > 0 {
            // A held text is a text's (`Watcher.heldText`); anything else goes whole.
            if let held = watcher.heldText(of: next), let text = next.item.kind.appendableText {
                guard let caughtUp = sendAppends(
                    text, of: next, from: held.scalars, to: &watcher, room: &room, budget: &budget, session: timeline.id, at: now)
                else { return nil }
                guard caughtUp else { break }
                done.insert(next.item.id)
                ready = ready.dropFirst()
            } else {
                // Whole items up to the next one that goes as an append.
                let whole = ready.prefix { watcher.heldText(of: $0) == nil }
                let batch = firstChunk(of: whole)
                guard send(Array(batch), reset: false, to: watcher.client, session: timeline.id) else { return nil }
                for entry in batch {
                    watcher.noteWhole(entry)
                    done.insert(entry.item.id)
                }
                budget -= batch.reduce(0) { $0 + $1.bytes }
                room -= 1
                ready = ready[batch.endIndex...]
            }
        }
        watcher.removePending { done.contains($0) || timeline.store.entry($0) == nil }
        return room < roomBefore
    }

    /// Appends of `entry`'s `text` from scalar `offset` on, in pieces of at most `appendBytes`,
    /// while `room` and `budget` last. Nil when the client could not take one; else whether
    /// the client now holds the whole text. Nothing is sent when it already does.
    private func sendAppends(
        _ text: String, of entry: TimelineStore.Entry, from offset: Int, to watcher: inout Watcher,
        room: inout Int, budget: inout Int, session: String, at now: ContinuousClock.Instant
    ) -> Bool? {
        var rest = Substring(text).unicodeScalars.dropFirst(offset)
        var at = offset
        while !rest.isEmpty, room > 0, budget > 0 {
            let piece = Self.prefix(of: rest, bytes: Self.appendBytes)
            let message = ServerMessage.timelineAppend(sessionId: session, itemId: entry.item.id, offset: at, text: String(piece))
            guard send(message, to: watcher.client) else { return nil }
            at += piece.count
            rest = rest.dropFirst(piece.count)
            room -= 1
            budget -= String(piece).utf8.count
            watcher.noteAppended(entry, scalars: at, at: now)
        }
        return rest.isEmpty
    }

    /// The longest prefix of `scalars` within `bytes` of UTF-8 (at least one scalar).
    static func prefix(of scalars: Substring.UnicodeScalarView, bytes: Int) -> Substring.UnicodeScalarView {
        var used = 0
        var end = scalars.startIndex
        while end < scalars.endIndex {
            let size = UTF8.width(scalars[end])
            guard used + size <= bytes || end == scalars.startIndex else { break }
            used += size
            end = scalars.index(after: end)
        }
        return scalars[..<end]
    }
}
