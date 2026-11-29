import Foundation
import MCClient
import MCProtocol

/// Drafts kept across a restart of the app, in the offline cache (`CachedState.drafts`).
///
/// - Saved: the non-empty drafts of the sessions listed, at most `CachedDraft.maxCount`
///   (the selected session's first), each at most `CachedDraft.maxTextBytes` of text; a
///   longer draft is not kept. Mentions go with them.
/// - Restored: when the cache is read at launch, into sessions the app lists and whose
///   draft is still empty, so nothing typed since is replaced. The file is untrusted: an id
///   outside 1–128 bytes, a text over the cap, a mention the picker would refuse, or more
///   drafts than the cap are dropped; the selection is clamped into the text. A line with
///   a control, bidi or other hidden scalar comes back revealed (each such scalar a visible
///   token, `TextSanitizer.reveal`), never with the raw scalar; the caret then goes to the end.
extension AppModel {
    /// The drafts to keep, as the cache holds them.
    public func cachedDrafts() -> [CachedDraft] {
        let listed = Set(sessions.map(\.id))
        let ids = draftStore.sessionIds.filter(listed.contains).sorted { first, second in
            (first == selection.sessionId ? 0 : 1, first) < (second == selection.sessionId ? 0 : 1, second)
        }
        return ids.lazy.compactMap { id -> CachedDraft? in
            let draft = self.draftStore.draft(for: id)
            guard draft.text.utf8.count <= CachedDraft.maxTextBytes else { return nil }
            return CachedDraft(
                sessionId: id, text: draft.text, selectionStart: draft.selection.lowerBound,
                selectionEnd: draft.selection.upperBound, mentions: draft.mentions)
        }.prefix(CachedDraft.maxCount).map { $0 }
    }

    /// Puts the cached drafts back into the sessions of `listed` that have none.
    func restoreDrafts(_ cached: [CachedDraft], listed: [SessionInfo]) {
        let live = Set(listed.map(\.id))
        for entry in cached.prefix(CachedDraft.maxCount) {
            guard (1...128).contains(entry.sessionId.utf8.count), live.contains(entry.sessionId),
                  entry.text.utf8.count <= CachedDraft.maxTextBytes,
                  draftStore.draft(for: entry.sessionId).isEmpty else { continue }
            let mentions = entry.mentions.prefix(DraftMentions.limit).filter { MentionPicker.isAcceptable($0) }
            let text = Self.revealedDraft(entry.text)
            let lower = min(entry.selectionStart, entry.selectionEnd)
            let selection = text == entry.text ? lower..<max(entry.selectionStart, entry.selectionEnd) : Int.max..<Int.max
            updateDraft(of: entry.sessionId) { _ in
                Draft(text: text, selection: selection, mentions: Array(mentions))
            }
        }
    }

    /// `text` with every line that holds a hidden scalar revealed; line breaks stay.
    static func revealedDraft(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            let revealed = TextSanitizer.reveal(String(line), maxLength: CachedDraft.maxTextBytes * 4)
            return revealed.hadHiddenCharacters ? revealed.text : String(line)
        }.joined(separator: "\n")
    }
}
