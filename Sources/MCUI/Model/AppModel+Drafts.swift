import Foundation
import MCProtocol

/// The composer's drafts, which never wait for the host (spec §8a.4 rule 3, §8a.7): each
/// session's text, caret and selection, and mentions.
///
/// Typing invalidates only the composer that shows the draft (spec §8a.1): `draftStore` is
/// not observed as a whole. Reading one session's draft (`draft(for:)`, `composerDraft(for:)`)
/// observes that session's draft alone; a change of its text or mentions notifies those
/// readers, and readers of `composerDrafts` or `composerMentions` as a whole. A change of the
/// caret or selection alone notifies nobody: the editor already shows it, and it is read back
/// only when a composer appears (`storedSelection(for:)`). One session's change costs that
/// draft only: the store is changed in place.
extension AppModel {
    /// The observation key of one session's draft.
    subscript(observedDraft sessionId: String) -> Draft {
        draftStore.draft(for: sessionId)
    }

    // MARK: One session

    public func draft(for sessionId: String) -> Draft {
        access(keyPath: \.[observedDraft: sessionId])
        return draftStore.draft(for: sessionId)
    }

    /// Keeps `draft` as `sessionId`'s; a session that is gone takes only an empty one.
    public func setDraft(_ draft: Draft, for sessionId: String) {
        guard draft.isEmpty || isLiveSession(sessionId) else { return }
        updateDraft(of: sessionId) { _ in draft }
    }

    /// `sessionId`'s composer text. The session view binds its editor to its own session
    /// through these, never through the selection: an editor reporting its text after the
    /// selection moved on (an input method committing as the view goes away) must not
    /// write into the next session's draft (W4-FIX bug 2).
    public func composerDraft(for sessionId: String) -> String {
        draft(for: sessionId).text
    }

    /// Keeps `text` as `sessionId`'s draft text (empty clears it); a session that is gone
    /// takes none. The caret stays as far as the text reaches; the mentions stay. Text that
    /// is not the recalled prompt ends a recall (`PromptHistory.editing`).
    public func setComposerDraft(_ text: String, for sessionId: String) {
        guard text.isEmpty || isLiveSession(sessionId) else { return }
        updateDraft(of: sessionId) { Draft(text: text, selection: $0.selection, mentions: $0.mentions) }
        if let history = promptHistories[sessionId], history.isRecalling {
            promptHistories[sessionId] = history.editing(text)
        }
        mentionDraftChanged(text, sessionId: sessionId)
    }

    /// The caret or selection the editor reports (UTF-16), kept without notifying anyone.
    public func setDraftSelection(_ selection: Range<Int>, for sessionId: String) {
        let draft = draftStore.draft(for: sessionId)
        draftStore.replace(Draft(text: draft.text, selection: selection, mentions: draft.mentions), for: sessionId)
    }

    /// The draft's caret or selection, read without observing: a composer takes it once,
    /// as it appears.
    public func storedSelection(for sessionId: String) -> Range<Int> {
        draftStore.draft(for: sessionId).selection
    }

    /// The text, its mentions and its caret go (the draft was sent).
    func clearDraft(for sessionId: String) {
        updateDraft(of: sessionId) { _ in .empty }
    }

    // MARK: Every session

    /// The sessions' non-empty draft texts.
    public var composerDrafts: [String: String] {
        get {
            access(keyPath: \.composerDrafts)
            return draftStore.texts
        }
        set {
            for id in Set(draftStore.texts.keys).union(newValue.keys) {
                updateDraft(of: id) { Draft(text: newValue[id] ?? "", selection: $0.selection, mentions: $0.mentions) }
            }
        }
    }

    /// The mentions accepted into each session's draft (`DraftMentions`), non-empty lists only.
    public internal(set) var composerMentions: [String: [Mention]] {
        get {
            access(keyPath: \.composerMentions)
            return draftStore.mentionLists
        }
        set {
            for id in Set(draftStore.mentionLists.keys).union(newValue.keys) {
                updateDraft(of: id) { Draft(text: $0.text, selection: $0.selection, mentions: newValue[id] ?? []) }
            }
        }
    }

    /// After the sessions change: drafts and histories of removed sessions go.
    func reconcileDrafts(live: Set<String>) {
        for id in draftStore.sessionIds where !live.contains(id) {
            updateDraft(of: id) { _ in .empty }
        }
        promptHistories = promptHistories.filter { live.contains($0.key) }
    }

    /// Changes one session's draft in place, and notifies the readers of that draft when its
    /// text or mentions changed.
    func updateDraft(of sessionId: String, _ change: (Draft) -> Draft) {
        let before = draftStore.draft(for: sessionId)
        let after = change(before)
        guard after != before else { return }
        draftStore.replace(after, for: sessionId)
        let text = before.text != after.text
        let mentions = before.mentions != after.mentions
        guard text || mentions else { return }
        withMutation(keyPath: \.[observedDraft: sessionId]) {}
        if text {
            withMutation(keyPath: \.composerDrafts) {}
        }
        if mentions {
            withMutation(keyPath: \.composerMentions) {}
        }
    }

    func isLiveSession(_ sessionId: String) -> Bool {
        sessions.contains { $0.id == sessionId }
    }
}
