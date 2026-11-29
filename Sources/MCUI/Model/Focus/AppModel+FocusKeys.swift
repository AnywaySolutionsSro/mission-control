import Foundation
import MCProtocol

/// The keys the focus model gives an action (spec §8a.3): what the router needs to know,
/// the composer's routed keys, the approval keys, the shortcut overlay and Esc Esc's rewind.
extension AppModel {
    // MARK: Keys

    /// What the router needs to know about the session on screen.
    var keyContext: KeyContext {
        let session = isShowingSession ? selectedSession : nil
        let draft = session.map { composerDraft(for: $0.id) } ?? ""
        let caret = caretEdges(in: draft, sessionId: session?.id)
        let card = decidableCard.flatMap { $0.question == nil ? $0.id : nil }
        return KeyContext(
            turnRunning: session?.canInterrupt == true, draftIsEmpty: draft.allSatisfy(\.isWhitespace),
            caretOnFirstLine: caret.first, caretOnLastLine: caret.last, caretAtEnd: caret.end,
            completionOpen: mentionPicker != nil, pendingApproval: card,
            offersSessionScope: card.map(offersSessionScope) ?? false, canCancel: cancellable != nil)
    }

    /// Whether the caret is on the draft's first line, on its last, and at its end. A caret
    /// never reported is at the end; a selection, or a report about another text, is on no
    /// edge.
    private func caretEdges(in draft: String, sessionId: String?) -> (first: Bool, last: Bool, end: Bool) {
        guard let known = focusClock.caret, known.sessionId == sessionId else {
            return (!draft.contains { $0.isNewline }, true, true)
        }
        let text = draft.utf16
        guard known.text == draft, let offset = known.offset, (0...text.count).contains(offset) else {
            return (false, false, false)
        }
        let split = text.index(text.startIndex, offsetBy: offset)
        let newline: (UInt16) -> Bool = { $0 == 0x0A || $0 == 0x0D }
        return (!text[..<split].contains(where: newline), !text[split...].contains(where: newline), offset == text.count)
    }

    /// A key of the session composer, after its own lists had it: Escape, Tab, ⇧⇥ and the
    /// arrows go through the router. Escape, Tab and ⇧⇥ never leave the composer, whatever
    /// they did; an arrow the router has no use for moves the caret.
    func composerKey(_ command: EditorCommand) -> Bool {
        guard let input = KeyInput(command) else { return false }
        // The editor has the keyboard, whatever its report (it follows a moment later).
        if !isComposerFocused, !focus.current.isTransient {
            isComposerFocused = true
        }
        let handled = handle(input)
        return handled || command == .cancel || command == .next || command == .previous
    }

    /// The intents this file gives an action; nil for every other intent.
    func performFocusIntent(_ intent: KeyIntent) -> Bool? {
        switch intent {
        case .openRewind: openRewindByKeys()
        case .confirm: confirmRewindByKeys()
        case .cycleMode: cycleShownMode()
        case .historyPrevious, .historyNext: recallPrompt(intent)
        case .acceptCompletion: mentionKey(.next)
        case .approvalAllow: approveByKey(.allow)
        case .approvalDeny: approveByKey(.deny)
        case .approvalAllowForSession: approveByKey(.allowForSession)
        case .showShortcuts: toggleShortcuts()
        default: nil
        }
    }

    /// ↑ / ↓ at the composer's edge. The prompt history is the composer's own (`PromptHistory`);
    /// until it takes the key here, the arrow moves the caret.
    private func recallPrompt(_ intent: KeyIntent) -> Bool {
        false
    }

    /// ⇧⇥: the next permission mode, when the session has modes to cycle. Always taken: the
    /// key never moves focus out of the composer.
    private func cycleShownMode() -> Bool {
        guard isShowingSession, let id = selectedSession?.id else { return false }
        if canCycleMode(sessionId: id) {
            cycleMode(sessionId: id)
        }
        return true
    }

    /// `y`, `n` or `a`, never while a text input has the keyboard. A plan or a form is never
    /// allowed by a key: `y` and `a` move the keyboard to its card, and nothing is sent.
    private func approveByKey(_ intent: ApprovalIntent) -> Bool {
        guard !isTextInputFocused, let card = decidableCard, card.question == nil else { return false }
        if intent != .deny, requiresTheCard(card.id) {
            focusCard(id: card.id)
            return true
        }
        return performApproval(intent)
    }

    // MARK: Shortcut overlay

    /// `?` or ⌘/: opens the overlay, or closes it. The composer gives the keyboard up while
    /// it is open, and gets it back when it closes.
    @discardableResult
    public func toggleShortcuts() -> Bool {
        guard !focusState.showsShortcuts else {
            closeShortcuts()
            return true
        }
        focusState.showsShortcuts = true
        reconcileFocus()
        if isComposerFocused {
            isComposerFocused = false
            blurToken += 1
        }
        return true
    }

    public func closeShortcuts() {
        guard focusState.showsShortcuts else { return }
        focusState.showsShortcuts = false
        reconcileFocus()
    }

    /// What the overlay lists: every shortcut that works where focus was when it opened.
    public var activeShortcuts: [Shortcut] {
        ShortcutCatalog.active(
            for: focus.underlying, session: isShowingSession ? selectedSession.flatMap { liveSession($0.id) } : nil)
    }

    // MARK: Rewind by keys

    /// The user's messages of `sessionId` that are held, oldest first.
    private func userMessageIds(_ sessionId: String) -> [String] {
        (timelines[sessionId]?.rows ?? []).compactMap { row in
            if case .user(let id, _, _) = row { id } else { nil }
        }
    }

    /// Esc Esc: asks to rewind the conversation to the last user message. False when the
    /// session has none, or the question could not be asked (a turn runs, no link).
    private func openRewindByKeys() -> Bool {
        guard isShowingSession, let session = selectedSession, let last = userMessageIds(session.id).last
        else { return false }
        rewindConversation(to: last, sessionId: session.id)
        guard isRewindQuestionShown, rewind?.itemId == last else { return false }
        focusState.rewindByKeys = true
        return true
    }

    /// ↑ / ↓ while Esc Esc's question shows: it moves to the user message before or after,
    /// stopping at both ends. False when no such question is open.
    func moveRewind(by offset: Int) -> Bool {
        guard focusState.rewindByKeys, isRewindQuestionShown, let request = rewind else { return false }
        let ids = userMessageIds(request.sessionId)
        guard let index = ids.firstIndex(of: request.itemId) else { return true }
        let target = min(max(index + offset, 0), ids.count - 1)
        if target != index {
            rewindConversation(to: ids[target], sessionId: request.sessionId)
        }
        return true
    }

    /// Return on Esc Esc's question: the rewind is sent (`confirmRewind` checks it again).
    private func confirmRewindByKeys() -> Bool {
        guard focusState.rewindByKeys, isRewindQuestionShown else { return false }
        confirmRewind()
        return true
    }
}

extension KeyInput {
    /// The key an editor command stands for, for the router. Return and a line break are the
    /// editor's own, except that Return is offered (it confirms an open question).
    init?(_ command: EditorCommand) {
        switch command {
        case .cancel: self = .escape
        case .next: self = .tab
        case .previous: self = .backtab
        case .up: self = .up
        case .down: self = .down
        case .submit: self = .return
        case .newline: return nil
        }
    }
}
