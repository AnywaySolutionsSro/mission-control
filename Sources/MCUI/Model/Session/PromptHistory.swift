import Foundation
import MCProtocol

/// One session's sent prompts for ↑ / ↓ in the composer (spec §8a.3), as an immutable value.
///
/// - `recording` adds a sent prompt (a repeat of the newest one is not added again, nor a
///   blank one) and ends any recall. At most `limit` are kept; the oldest go first. A
///   prompt longer than `entryLimit` scalars is kept cut, ending in "…".
/// - `seeded(from:)` puts the conversation's own user messages in front, once per session,
///   as the conversation draws them (`TimelineText.user`), cut the same way. A prompt
///   recorded before the seed that the conversation already shows is kept once, in the
///   conversation's place. Seeding ends a recall.
/// - `previous(draft:)` steps to an older prompt. The first step parks `draft`, the text not
///   sent yet; `next()` steps back toward it and hands it back at the bottom. Editing the
///   shown prompt (`editing`) ends the recall; the next ↑ parks the edit in place of the
///   older draft. The parked draft stays until it is handed back or the next prompt is sent
///   (the sender reads `parked` first).
public struct PromptHistory: Equatable, Sendable {
    public static let limit = 200
    /// Unicode scalars kept of one prompt: as many as a user row keeps.
    public static let entryLimit = TimelineStore.Limits.userText

    /// Oldest first.
    public private(set) var entries: [String] = []
    /// The entry shown while recalling; nil while the composer holds the user's own text.
    private var cursor: Int?
    /// The unsent draft, kept from the first ↑ until it is handed back or a prompt is sent.
    public private(set) var parked: String?
    private var isSeeded = false

    public init() {}

    /// Stepping through the history: the composer shows an entry, not the user's own text.
    public var isRecalling: Bool { cursor != nil }

    /// The entry the composer shows while recalling.
    public var recalledText: String? {
        cursor.map { entries[$0] }
    }

    public func recording(_ text: String) -> PromptHistory {
        var next = self
        next.cursor = nil
        next.parked = nil
        guard text.contains(where: { !$0.isWhitespace }) else { return next }
        let entry = Self.cut(text)
        guard entries.last != entry else { return next }
        next.entries = Self.bounded(entries + [entry])
        return next
    }

    /// The composer's text changed to `text`: unless it is still the recalled entry, the
    /// recall ends (↓ no longer replaces the edit). The parked draft stays.
    public func editing(_ text: String) -> PromptHistory {
        guard let recalledText, recalledText != text else { return self }
        var next = self
        next.cursor = nil
        return next
    }

    public func seeded(from items: [TimelineItem]) -> PromptHistory {
        guard !isSeeded else { return self }
        var next = self
        next.isSeeded = true
        next.cursor = nil
        // Only the newest `limit` messages can stay: older ones are never read.
        var older: [String] = []
        for item in items.reversed() {
            guard older.count < Self.limit else { break }
            guard case .userMessage(let text) = item.kind else { continue }
            let shown = TimelineText.user(Self.cut(text))
            if shown.contains(where: { !$0.isWhitespace }) {
                older.append(shown)
            }
        }
        let seed = Set(older)
        let recorded = entries.filter { !seed.contains($0) }
        next.entries = Self.bounded(Self.collapsed(older.reversed() + recorded))
        return next
    }

    public func previous(draft: String) -> (PromptHistory, text: String)? {
        let index = (cursor ?? entries.count) - 1
        guard entries.indices.contains(index) else { return nil }
        var next = self
        // The composer's own text is parked: the first draft, or an edit of a recalled prompt.
        if cursor == nil {
            next.parked = draft
        }
        next.cursor = index
        return (next, entries[index])
    }

    /// A recall always has its parked draft: the first ↑ parks it.
    public func next() -> (PromptHistory, text: String)? {
        guard let cursor, let parked else { return nil }
        var next = self
        guard cursor + 1 < entries.count else {
            next.cursor = nil
            next.parked = nil
            return (next, parked)
        }
        next.cursor = cursor + 1
        return (next, entries[cursor + 1])
    }

    /// `text`, or its first `entryLimit - 1` scalars and "…" when it has more than
    /// `entryLimit`. Reads at most `entryLimit` scalars of a longer text.
    static func cut(_ text: String) -> String {
        guard text.utf8.count > entryLimit else { return text }
        let scalars = text.unicodeScalars
        guard let end = scalars.index(scalars.startIndex, offsetBy: entryLimit, limitedBy: scalars.endIndex),
              end != scalars.endIndex else { return text }
        return TimelineText.bounded(text, entryLimit - 1) + "…"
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
