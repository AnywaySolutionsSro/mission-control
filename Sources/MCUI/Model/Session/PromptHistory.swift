import Foundation
import MCProtocol

/// One session's sent prompts for ↑ / ↓ in the composer (spec §8a.3), as an immutable value.
///
/// - `recording` adds a sent prompt (a repeat of the newest one is not added again, nor a
///   blank one) and ends any recall. At most `limit` are kept; the oldest go first.
/// - `seeded(from:)` puts the conversation's own user messages in front, once per session,
///   as the conversation draws them (`TimelineText.user`).
/// - `previous(draft:)` steps to an older prompt. The first step keeps `draft`, the text
///   not sent yet; `next()` steps back toward it and hands it back at the bottom.
public struct PromptHistory: Equatable, Sendable {
    public static let limit = 200

    /// Oldest first.
    public private(set) var entries: [String] = []
    /// The entry shown while recalling; nil while the composer holds the user's own draft.
    private var cursor: Int?
    /// The unsent draft, kept while recalling.
    private var parked: String?
    private var isSeeded = false

    public init() {}

    /// Stepping through the history: the composer shows an entry, not the draft.
    public var isRecalling: Bool { cursor != nil }

    public func recording(_ text: String) -> PromptHistory {
        var next = self
        next.cursor = nil
        next.parked = nil
        guard text.contains(where: { !$0.isWhitespace }), entries.last != text else { return next }
        next.entries = Self.bounded(entries + [text])
        return next
    }

    public func seeded(from items: [TimelineItem]) -> PromptHistory {
        guard !isSeeded else { return self }
        var next = self
        next.isSeeded = true
        // Only the newest `limit` messages can stay: older ones are never read.
        var older: [String] = []
        for item in items.reversed() {
            guard older.count < Self.limit else { break }
            guard case .userMessage(let text) = item.kind else { continue }
            let shown = TimelineText.user(text)
            if shown.contains(where: { !$0.isWhitespace }) {
                older.append(shown)
            }
        }
        next.entries = Self.bounded(Self.collapsed(older.reversed() + entries))
        next.cursor = cursor.map { $0 + next.entries.count - entries.count }
        return next
    }

    public func previous(draft: String) -> (PromptHistory, text: String)? {
        let index = (cursor ?? entries.count) - 1
        guard entries.indices.contains(index) else { return nil }
        var next = self
        if cursor == nil {
            next.parked = draft
        }
        next.cursor = index
        return (next, entries[index])
    }

    public func next() -> (PromptHistory, text: String)? {
        guard let cursor else { return nil }
        var next = self
        guard cursor + 1 < entries.count else {
            next.cursor = nil
            next.parked = nil
            return (next, parked ?? "")
        }
        next.cursor = cursor + 1
        return (next, entries[cursor + 1])
    }

    private static func bounded(_ entries: [String]) -> [String] {
        entries.count > limit ? Array(entries.suffix(limit)) : entries
    }

    private static func collapsed(_ entries: [String]) -> [String] {
        var result: [String] = []
        result.reserveCapacity(entries.count)
        for entry in entries where result.last != entry {
            result.append(entry)
        }
        return result
    }
}
