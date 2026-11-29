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
        let edge = focusClock.caretEdge
        let atEnd = session.map { isComposerCaretAtEnd(in: $0.id) } ?? true
        let card = decidableCard.flatMap { $0.question == nil ? $0.id : nil }
        return KeyContext(
            turnRunning: session?.canInterrupt == true, draftIsEmpty: draft.allSatisfy(\.isWhitespace),
            caretOnFirstLine: edge == .previous, caretOnLastLine: edge == .next, caretAtEnd: atEnd,
            completionOpen: mentionPicker != nil, pendingApproval: card,
            offersSessionScope: card.map(offersSessionScope) ?? false, canCancel: cancellable != nil)
    }

    /// A key of the session composer, after its own lists had it: Escape, Tab, ⇧⇥, → and
    /// Return go through the router. Escape, Tab and ⇧⇥ never leave the composer, whatever
    /// they did. ↑ and ↓ in the composer are left to the editor: it checks the caret's line as
    /// laid out and then asks `recallByKey`. While something is open over the composer (Esc
    /// Esc's rewind) the arrows are routed at once.
    func composerKey(_ command: EditorCommand) -> Bool {
        if command == .up || command == .down, !focus.current.isTransient {
            return false
        }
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
        case .historyPrevious: recallShownPrompt(.previous)
        case .historyNext: recallShownPrompt(.next)
        case .acceptCompletion: mentionKey(.next)
        case .approvalAllow: approveByKey(.allow)
        case .approvalDeny: approveByKey(.deny)
        case .approvalAllowForSession: approveByKey(.allowForSession)
        case .showShortcuts: toggleShortcuts()
        default: nil
        }
    }

    /// ↑ on the first line or ↓ on the last, as the editor laid the text out: the key goes
    /// through the router with that edge, so nothing is recalled while a completion or
    /// anything else is open over the composer. False: the arrow moves the caret.
    public func recallByKey(_ step: PromptRecall, in sessionId: String) -> Bool {
        reconcileFocus()
        guard focus.current == .composer(sessionId: sessionId) else { return false }
        focusClock.caretEdge = step
        defer { focusClock.caretEdge = nil }
        return handle(step == .previous ? .up : .down)
    }

    /// The router's `.historyPrevious` / `.historyNext`: the shown session's prompt history.
    private func recallShownPrompt(_ step: PromptRecall) -> Bool {
        guard isShowingSession, let id = selectedSession?.id else { return false }
        return recallPrompt(step, in: id)
    }

    /// The caret of `sessionId`'s composer is at the end of its draft, with nothing selected.
    /// A caret never reported is at the end; a report about another text is not.
    public func isComposerCaretAtEnd(in sessionId: String) -> Bool {
        guard let known = focusClock.caret, known.sessionId == sessionId else { return true }
        let draft = composerDraft(for: sessionId)
        return known.text == draft && known.offset == draft.utf16.count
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
        case .right: self = .right
        case .newline: return nil
        }
    }
}
