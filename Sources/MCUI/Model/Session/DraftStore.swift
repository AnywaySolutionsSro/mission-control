import Foundation
import MCProtocol

/// A session's unsent composer content: the text, the caret or selection (UTF-16 offsets,
/// kept inside the text), and the mentions accepted into it (at most `DraftMentions.limit`).
public struct Draft: Equatable, Sendable {
    public let text: String
    public let selection: Range<Int>
    public let mentions: [Mention]

    public init(text: String, selection: Range<Int>, mentions: [Mention]) {
        self.text = text
        self.selection = Self.clamped(selection, length: (text as NSString).length)
        self.mentions = Array(mentions.prefix(DraftMentions.limit))
    }

    public static let empty = Draft(text: "", selection: 0..<0, mentions: [])

    /// Nothing to keep: no text and no mentions.
    public var isEmpty: Bool { text.isEmpty && mentions.isEmpty }

    /// `range` inside `0...length`; a range wholly outside lands on the nearer end.
    static func clamped(_ range: Range<Int>, length: Int) -> Range<Int> {
        let lower = min(max(range.lowerBound, 0), length)
        let upper = min(max(range.upperBound, lower), length)
        return lower..<upper
    }
}

/// Every session's draft, as an immutable value (spec §8a.4 rule 3: switching back restores
/// the draft, caret and selection). An empty draft is not kept, so the store holds only the
/// sessions the user has left something in.
public struct DraftStore: Equatable, Sendable {
    private var drafts: [String: Draft] = [:]

    public init() {}

    public func setting(_ draft: Draft, for sessionId: String) -> DraftStore {
        guard drafts[sessionId] ?? .empty != draft else { return self }
        var next = self
        next.drafts[sessionId] = draft.isEmpty ? nil : draft
        return next
    }

    /// `setting`, in place: one keystroke costs one entry, not a copy of every draft.
    mutating func replace(_ draft: Draft, for sessionId: String) {
        drafts[sessionId] = draft.isEmpty ? nil : draft
    }

    /// The sessions holding a draft.
    var sessionIds: Dictionary<String, Draft>.Keys {
        drafts.keys
    }

    /// The session's draft; an empty one when it has none.
    public func draft(for sessionId: String) -> Draft {
        drafts[sessionId] ?? .empty
    }

    /// Only the drafts of sessions for which `live` holds.
    public func keeping(_ live: (String) -> Bool) -> DraftStore {
        var next = DraftStore()
        next.drafts = drafts.filter { live($0.key) }
        return next
    }

    /// With new text; the selection is kept as far as the text still reaches, the mentions stay.
    func settingText(_ text: String, for sessionId: String) -> DraftStore {
        let draft = draft(for: sessionId)
        return setting(Draft(text: text, selection: draft.selection, mentions: draft.mentions), for: sessionId)
    }

    func settingMentions(_ mentions: [Mention], for sessionId: String) -> DraftStore {
        let draft = draft(for: sessionId)
        return setting(Draft(text: draft.text, selection: draft.selection, mentions: mentions), for: sessionId)
    }

    func settingSelection(_ selection: Range<Int>, for sessionId: String) -> DraftStore {
        let draft = draft(for: sessionId)
        return setting(Draft(text: draft.text, selection: selection, mentions: draft.mentions), for: sessionId)
    }

    /// The sessions' non-empty texts.
    var texts: [String: String] {
        drafts.compactMapValues { $0.text.isEmpty ? nil : $0.text }
    }

    /// The sessions' non-empty mention lists.
    var mentionLists: [String: [Mention]] {
        drafts.compactMapValues { $0.mentions.isEmpty ? nil : $0.mentions }
    }
}
