import Foundation
import MCProtocol
import SwiftUI

/// Where the composer's caret goes on the next `composerCaretRequest`: `offset` (UTF-16)
/// when the editor then shows exactly `text`, otherwise the end.
public struct ComposerCaret: Equatable, Sendable {
    public let text: String
    public let offset: Int
}

/// The `@` mention picker (spec §8, §8a): the composer reports its text and caret; an `@word`
/// at the caret opens the picker over the shown session. The session's agents or skills are
/// listed in the same update as the keystroke; files come from the agent's own search, asked
/// once per query after `mentionDebounce` of quiet, and only the latest answer counts.
/// Accepting puts the row's text into the draft in place of the `@word`, caret after it, and
/// keeps the mention with the draft (`composerMentions`) until it is sent.
extension AppModel {
    /// Keys typed closer together than this ask the host once (spec §8a.1).
    public static let mentionDebounce: Duration = .milliseconds(60)
    static let hiddenCharactersMessage = "This name has hidden characters, so it can't be mentioned."

    /// Whether the open picker waits for a file answer the link can still bring.
    public var isSearchingMentions: Bool {
        mentionPicker.map { $0.isSearching && connection == .connected } ?? false
    }

    // MARK: Typing

    /// The composer of `sessionId` shows `text` with the caret at `caret` (UTF-16; nil while
    /// text is selected or an input method composes). Opens, ranks or closes the picker.
    public func composerCaretMoved(sessionId: String, text: String, caret: Int?) {
        if let dismissed = mentionDismissedText, dismissed != text {
            mentionDismissedText = nil
        }
        guard sessionId == selection.sessionId, mentionDismissedText == nil, let caret,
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

    // MARK: File search

    /// Sends `search` after `mentionDebounce`, unless another keystroke comes first.
    func scheduleMentionSearch(_ search: ClientMessage) {
        mentionSearch?.cancel()
        let sleep = mentionSleep
        mentionSearch = Task { [weak self] in
            guard (try? await sleep(Self.mentionDebounce)) != nil, !Task.isCancelled else { return }
            self?.sendMentionSearch(search)
        }
    }

    /// Sends `search` while it is still the open picker's latest request and the link is up.
    func sendMentionSearch(_ search: ClientMessage) {
        guard case .searchFiles(let sessionId, _, let requestId) = search, let picker = mentionPicker,
              picker.sessionId == sessionId, picker.requestId == requestId, connection == .connected else { return }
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
        case .previous, .newline:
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
    /// caret, with a space after it, and keeps the mention with the draft. The word is found
    /// again in the draft as it is now; false (nothing changes) when it is gone, or the row
    /// cannot be accepted.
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
        let head = String(draft[..<active.range.lowerBound]) + MentionPicker.insertion(for: mention) + " "
        let tail = draft[active.range.upperBound...]
        let text = head + (tail.first?.isWhitespace == true ? tail.dropFirst() : tail)
        setComposerDraft(text, for: sessionId)
        composerMentions[sessionId] = DraftMentions.adding(mention, to: composerMentions[sessionId] ?? [])
        composerCaret = ComposerCaret(text: text, offset: head.utf16.count)
        composerCaretRequest &+= 1
        closeMentionPicker()
        isComposerFocused = true
        return true
    }

    // MARK: Closing

    /// Escape: the picker closes and stays closed until the draft changes. False when none is open.
    func dismissMentionPicker() -> Bool {
        guard let picker = mentionPicker else { return false }
        mentionDismissedText = composerDraft(for: picker.sessionId)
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
