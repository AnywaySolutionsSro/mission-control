import Foundation
import MCProtocol
import SwiftUI

/// Where the composer's caret goes on the next `composerCaretRequest`: `offset` (UTF-16)
/// when the editor then shows exactly `text`, otherwise the end. With `edit`, the editor
/// makes `text` by replacing `edit.range` of `edit.before` (when it shows exactly that), as
/// one undoable change.
public struct ComposerCaret: Equatable, Sendable {
    /// One replacement in the editor's text, in UTF-16 units.
    public struct Edit: Equatable, Sendable {
        public let before: String
        public let location: Int
        public let length: Int
        public let replacement: String
    }

    public let text: String
    public let offset: Int
    public var edit: Edit?

    public init(text: String, offset: Int, edit: Edit? = nil) {
        self.text = text
        self.offset = offset
        self.edit = edit
    }
}

/// The `@` mention picker (spec §8, §8a): the composer reports its text and caret; an `@word`
/// at the caret opens the picker over the shown session. The session's agents or skills are
/// listed in the same update as the keystroke. Files come from the agent's own search, only
/// from a host that announces `structuredSessions`: asked once per query after
/// `mentionDebounce` of quiet; only the latest answer counts, and an error or
/// `mentionSearchTimeout` ends the wait. Accepting puts the row's text into the draft in place
/// of the `@word`, caret after it, and keeps the mention with the draft (`composerMentions`).
extension AppModel {
    /// Keys typed closer together than this ask the host once (spec §8a.1).
    public static let mentionDebounce: Duration = .milliseconds(60)
    /// How long a file search may go unanswered before the picker stops saying it searches.
    public static let mentionSearchTimeout: Duration = .seconds(2)
    static let hiddenCharactersMessage = "This name has hidden characters, so it can't be mentioned."

    /// The host searches files for the picker: it announces structured sessions and the link is up.
    public var canSearchFiles: Bool {
        connection == .connected && hostFeatures.contains(.structuredSessions)
    }

    /// Whether the open picker waits for a file answer the host can still bring.
    public var isSearchingMentions: Bool {
        mentionPicker.map { $0.isSearching && canSearchFiles } ?? false
    }

    /// What the host announced in its latest snapshot; empty while no link is live. A picker
    /// that was opened before the host could search (offline, or an older host) asks now
    /// for the query it shows, so it never says "Searching files…" with nothing asked.
    public func apply(hostFeatures features: Set<HostFeature>) {
        if hostFeatures != features {
            hostFeatures = features
        }
        // A board a view opened before the host said it serves one.
        syncBoardSubscription()
        syncGrantsSubscription()
        syncMemorySubscription()
        // Whether the Studio takes a repeated message once: learnt from every announcement.
        noteStudioConfirms()
        guard canSearchFiles, mentionSearch == nil, let picker = mentionPicker, picker.isSearching,
              let query = picker.query, let requestId = picker.requestId else { return }
        scheduleMentionSearch(.searchFiles(sessionId: picker.sessionId, query: query, requestId: requestId))
    }

    // MARK: Typing

    /// The composer of `sessionId` shows `text` with the caret at `caret` (UTF-16; nil while
    /// text is selected or an input method composes). Opens, ranks or closes the picker.
    public func composerCaretMoved(sessionId: String, text: String, caret: Int?) {
        if let dismissed = mentionDismissedText[sessionId], dismissed != text {
            mentionDismissedText[sessionId] = nil
        }
        guard sessionId == selection.sessionId, mentionDismissedText[sessionId] == nil, let caret,
              let active = MentionQuery.active(in: text, caret: caret) else {
            closeMentionPicker()
            return
        }
        mentionCaret = caret
        let current = mentionPicker?.sessionId == sessionId ? mentionPicker : nil
        let picker = current ?? MentionPicker(sessionId: sessionId, agent: agent(of: sessionId), index: mentionIndex(for: sessionId))
        let (next, search) = picker.typing(active.query, newId: UUID())
        if next != mentionPicker {
            mentionPicker = next
        }
        if let search {
            scheduleMentionSearch(search)
        }
    }

    /// The session's agents or skills, from its catalog.
    func mentionIndex(for sessionId: String) -> MentionIndex {
        MentionIndex(catalog: catalog(for: sessionId), agent: agent(of: sessionId))
    }

    func agent(of sessionId: String) -> AgentKind {
        sessions.first { $0.id == sessionId }?.agent ?? .unknown
    }

    /// A new catalog: an open picker over the session lists its agents and skills.
    func refreshMentionIndex(for sessionId: String) {
        guard let picker = mentionPicker, picker.sessionId == sessionId else { return }
        mentionPicker = picker.withIndex(mentionIndex(for: sessionId))
    }

    /// `sessionId`'s draft is now `text`: a caret request for other text is dropped, and the
    /// picker closes when its `@word` is no longer at the caret.
    func mentionDraftChanged(_ text: String, sessionId: String) {
        if let caret = composerCaret, caret.text != text {
            composerCaret = nil
        }
        guard let picker = mentionPicker, picker.sessionId == sessionId else { return }
        if mentionCaret.flatMap({ MentionQuery.active(in: text, caret: $0) }) == nil {
            closeMentionPicker()
        }
    }

    // MARK: File search

    /// Sends `search` after `mentionDebounce`, unless another keystroke comes first; then
    /// stops waiting for it after `mentionSearchTimeout`. Nothing goes to a host that does not
    /// search files.
    func scheduleMentionSearch(_ search: ClientMessage) {
        mentionSearch?.cancel()
        mentionSearch = nil
        guard canSearchFiles, case .searchFiles(_, _, let requestId) = search else { return }
        let sleep = mentionSleep
        mentionSearch = Task { [weak self] in
            guard (try? await sleep(Self.mentionDebounce)) != nil, !Task.isCancelled else { return }
            self?.sendMentionSearch(search)
            guard (try? await sleep(Self.mentionSearchTimeout)) != nil, !Task.isCancelled else { return }
            self?.endMentionSearch(requestId)
        }
    }

    /// Sends `search` while it is still the open picker's latest request and the host searches.
    func sendMentionSearch(_ search: ClientMessage) {
        guard case .searchFiles(let sessionId, _, let requestId) = search, let picker = mentionPicker,
              picker.sessionId == sessionId, picker.requestId == requestId, canSearchFiles else { return }
        onSend(search)
    }

    /// The host's answer to a file search: taken only for the open picker's latest request.
    func applyFileMatches(sessionId: String, requestId: UUID, items: [FileMatch]) {
        guard let picker = mentionPicker, picker.sessionId == sessionId else { return }
        let next = picker.receiving(requestId: requestId, items: items, catalog: nil)
        if next != picker {
            mentionPicker = next
        }
    }

    /// The search for `requestId` failed or timed out (nil: whatever is out): the picker stops
    /// saying it searches and keeps what it lists.
    func endMentionSearch(_ requestId: UUID? = nil) {
        guard let picker = mentionPicker, let id = requestId ?? picker.requestId else { return }
        let next = picker.ending(requestId: id)
        if next != picker {
            mentionPicker = next
        }
    }

    // MARK: Keys

    /// The composer's keys while the picker is open, decided on the picker as it is now:
    /// ↑/↓ move, Tab or Return accept the highlighted row, Escape goes through `handle`
    /// (the picker is the first thing it closes). Tab is kept while the files are still
    /// coming, so it never moves focus out of the composer; Return with no rows sends.
    func mentionKey(_ command: EditorCommand) -> Bool {
        guard let picker = mentionPicker, picker.sessionId == selection.sessionId else { return false }
        switch command {
        case .up, .down:
            guard !picker.rows.isEmpty else { return false }
            mentionPicker = picker.moving(by: command == .up ? -1 : 1)
            return true
        case .next:
            acceptOrExplain(picker)
            return true
        case .submit:
            guard !picker.rows.isEmpty else { return false }
            acceptOrExplain(picker)
            return true
        case .cancel:
            return handle(KeyInput(key: KeyEquivalent.escape.character, modifiers: []))
        case .previous, .newline, .right:
            return false
        }
    }

    /// Accepts the highlighted row, or says why it cannot be accepted.
    private func acceptOrExplain(_ picker: MentionPicker) {
        guard !picker.rows.isEmpty else { return }
        guard picker.accepting() != nil else { return showToast(.info, Self.hiddenCharactersMessage) }
        acceptMention()
    }

    // MARK: Accepting

    /// Puts row `row` (nil: the highlighted one) into the draft in place of the `@word` at the
    /// caret, and keeps the mention with the draft. A space follows it unless whitespace
    /// already does; the caret goes after the mention and that space. The word is found again
    /// in the draft as it is now; false (nothing changes) when it is gone, or the row cannot be
    /// accepted. The editor makes the change as one undoable step (`composerCaret.edit`).
    @discardableResult
    public func acceptMention(at row: Int? = nil) -> Bool {
        guard let picker = mentionPicker, let mention = row.map(picker.accepting(at:)) ?? picker.accepting()
        else { return false }
        let sessionId = picker.sessionId
        let draft = composerDraft(for: sessionId)
        guard let caret = mentionCaret, let active = MentionQuery.active(in: draft, caret: caret) else {
            closeMentionPicker()
            return false
        }
        let after = draft[active.range.upperBound...].first
        let followed = after?.isWhitespace == true
        let replacement = MentionPicker.insertion(for: mention) + (followed ? "" : " ")
        let head = String(draft[..<active.range.lowerBound])
        let text = head + replacement + draft[active.range.upperBound...]
        // After the mention, and after the space or tab that follows it (never past a line break).
        let skip = after == " " || after == "\t" ? 1 : 0
        let edit = ComposerCaret.Edit(
            before: draft, location: head.utf16.count, length: draft[active.range].utf16.count, replacement: replacement)
        setComposerDraft(text, for: sessionId)
        let kept = DraftMentions.present(composerMentions[sessionId] ?? [], in: text)
        composerMentions[sessionId] = DraftMentions.adding(mention, to: kept)
        composerCaret = ComposerCaret(text: text, offset: head.utf16.count + replacement.utf16.count + skip, edit: edit)
        composerCaretRequest &+= 1
        closeMentionPicker()
        isComposerFocused = true
        return true
    }

    // MARK: Closing

    /// Escape: the picker closes and stays closed until the draft changes. False when none is open.
    func dismissMentionPicker() -> Bool {
        guard let picker = mentionPicker else { return false }
        mentionDismissedText[picker.sessionId] = composerDraft(for: picker.sessionId)
        closeMentionPicker()
        return true
    }

    /// The picker goes, and its pending search with it.
    func closeMentionPicker() {
        mentionSearch?.cancel()
        mentionSearch = nil
        if mentionPicker != nil {
            mentionPicker = nil
        }
    }

    /// The mentions `sessionId`'s draft still holds, in order (what Send sends).
    public func draftMentions(for sessionId: String) -> [Mention] {
        DraftMentions.present(composerMentions[sessionId] ?? [], in: composerDraft(for: sessionId))
    }
}
