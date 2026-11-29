import Foundation
import MCProtocol

/// ↑ or ↓ at the composer's first or last line (spec §8a.3).
public enum PromptRecall: Equatable, Sendable {
    case previous, next
}

/// The composer's local state, which never waits for the host (spec §8a.7): each session's
/// draft (text, caret and selection, mentions) and its prompt history.
///
/// Typing invalidates only the composer that shows the draft (spec §8a.1): `draftStore` is
/// not observed as a whole. Reading one session's draft (`draft(for:)`, `composerDraft(for:)`)
/// observes that session's draft alone; a change of its text or mentions notifies those
/// readers, and readers of `composerDrafts` or `composerMentions` as a whole. A change of the
/// caret or selection alone notifies nobody: the editor already shows it, and it is read back
/// only when a composer appears (`storedSelection(for:)`).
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
        updateDrafts([sessionId]) { $0.setting(draft, for: sessionId) }
    }

    /// `sessionId`'s composer text. The session view binds its editor to its own session
    /// through these, never through the selection: an editor reporting its text after the
    /// selection moved on (an input method committing as the view goes away) must not
    /// write into the next session's draft (W4-FIX bug 2).
    public func composerDraft(for sessionId: String) -> String {
        draft(for: sessionId).text
    }

    /// Keeps `text` as `sessionId`'s draft text (empty clears it); a session that is gone
    /// takes none. The caret stays as far as the text reaches; the mentions stay.
    public func setComposerDraft(_ text: String, for sessionId: String) {
        guard text.isEmpty || isLiveSession(sessionId) else { return }
        updateDrafts([sessionId]) { $0.settingText(text, for: sessionId) }
        mentionDraftChanged(text, sessionId: sessionId)
    }

    /// The caret or selection the editor reports (UTF-16), kept without notifying anyone.
    public func setDraftSelection(_ selection: Range<Int>, for sessionId: String) {
        draftStore = draftStore.settingSelection(selection, for: sessionId)
    }

    /// The draft's caret or selection, read without observing: a composer takes it once,
    /// as it appears.
    public func storedSelection(for sessionId: String) -> Range<Int> {
        draftStore.draft(for: sessionId).selection
    }

    /// The text, its mentions and its caret go (the draft was sent).
    func clearDraft(for sessionId: String) {
        updateDrafts([sessionId]) { $0.setting(.empty, for: sessionId) }
    }

    // MARK: Every session

    /// The sessions' non-empty draft texts.
    public var composerDrafts: [String: String] {
        get {
            access(keyPath: \.composerDrafts)
            return draftStore.texts
        }
        set {
            let ids = Set(draftStore.texts.keys).union(newValue.keys)
            updateDrafts(ids) { store in
                ids.reduce(store) { $0.settingText(newValue[$1] ?? "", for: $1) }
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
            let ids = Set(draftStore.mentionLists.keys).union(newValue.keys)
            updateDrafts(ids) { store in
                ids.reduce(store) { $0.settingMentions(newValue[$1] ?? [], for: $1) }
            }
        }
    }

    /// After the sessions change: drafts and histories of removed sessions go.
    func reconcileDrafts(live: Set<String>) {
        let removed = Set(draftStore.texts.keys).union(draftStore.mentionLists.keys).subtracting(live)
        if !removed.isEmpty {
            updateDrafts(removed) { $0.keeping(live.contains) }
        }
        promptHistories = promptHistories.filter { live.contains($0.key) }
    }

    /// Applies `change` to the drafts of `ids` (no other may change), and notifies the
    /// readers of each draft whose text or mentions changed.
    private func updateDrafts(_ ids: some Collection<String>, _ change: (DraftStore) -> DraftStore) {
        let old = draftStore
        draftStore = change(old)
        var textChanged = false
        var mentionsChanged = false
        for id in ids {
            let (before, after) = (old.draft(for: id), draftStore.draft(for: id))
            let text = before.text != after.text
            let mentions = before.mentions != after.mentions
            guard text || mentions else { continue }
            textChanged = textChanged || text
            mentionsChanged = mentionsChanged || mentions
            withMutation(keyPath: \.[observedDraft: id]) {}
        }
        if textChanged {
            withMutation(keyPath: \.composerDrafts) {}
        }
        if mentionsChanged {
            withMutation(keyPath: \.composerMentions) {}
        }
    }

    private func isLiveSession(_ sessionId: String) -> Bool {
        sessions.contains { $0.id == sessionId }
    }

    // MARK: Prompt history

    public func promptHistory(for sessionId: String) -> PromptHistory {
        promptHistories[sessionId] ?? PromptHistory()
    }

    /// ↑ or ↓ at the composer's edge: the previous or next prompt of this session replaces
    /// the draft, caret at its end; past the newest, the unsent draft comes back. False (the
    /// key does what it would otherwise) when there is nothing further that way.
    @discardableResult
    public func recallPrompt(_ step: PromptRecall, in sessionId: String) -> Bool {
        guard isLiveSession(sessionId) else { return false }
        let history = promptHistory(for: sessionId)
        let recalled = step == .previous ? history.previous(draft: composerDraft(for: sessionId)) : history.next()
        guard let (next, text) = recalled else { return false }
        promptHistories[sessionId] = next
        setComposerDraft(text, for: sessionId)
        composerCaret = nil
        composerCaretRequest &+= 1
        return true
    }

    /// A prompt sent from the composer joins the session's history.
    func recordPrompt(_ text: String, in sessionId: String) {
        promptHistories[sessionId] = promptHistory(for: sessionId).recording(text)
    }

    /// The conversation's user messages go in front of the session's history, once.
    func seedPromptHistory(from items: [TimelineItem], in sessionId: String) {
        guard isLiveSession(sessionId) else { return }
        promptHistories[sessionId] = promptHistory(for: sessionId).seeded(from: items)
    }
}
