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
            offersSessionScope: card.map(offersSessionScope) ?? false, canCancel: cancellable != nil,
            confirmsCard: card != nil && focusState.armedPlan == card)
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
        if command == .next, focusBypassBar() {
            return true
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
        case .confirm: confirmByKey()
        case .focusConversation: focusConversationByKey()
        case .pagePrevious: scrollShortcuts(by: -Self.shortcutsPage)
        case .pageNext: scrollShortcuts(by: Self.shortcutsPage)
        case .cycleMode: cycleShownMode()
        case .historyPrevious: recallShownPrompt(.previous)
        case .historyNext: recallShownPrompt(.next)
        case .acceptCompletion: mentionKey(.next)
        case .approvalAllow: approveByKey(.allow)
        case .approvalDeny: approveByKey(.deny)
        case .approvalAllowForSession: approveByKey(.allowForSession)
        case .showShortcuts: toggleShortcuts()
        case .stopAgent: stopSelectedAgent()
        case .armStopAll: armStopAll()
        case .stopAllAgents: requestStopAll()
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
    /// allowed by one key: `y` and `a` move the keyboard to its card, and nothing is sent. On a
    /// plan that may be approved, shown in its session, `y` puts the keyboard on its Approve
    /// button (`armedPlan`, taking the card's focus request); Return then approves.
    private func approveByKey(_ intent: ApprovalIntent) -> Bool {
        guard !isTextInputFocused, let card = decidableCard, card.question == nil else { return false }
        if intent != .deny, requiresTheCard(card.id) {
            focusCard(id: card.id)
            if intent == .allow, isShowingSession, planCard(for: card.id) != nil, canApprove(id: card.id),
               takeCardFocus(id: card.id) {
                focusState.armedPlan = card.id
            }
            return true
        }
        return performApproval(intent)
    }

    /// `y` put the keyboard on this plan's Approve button.
    public func isPlanArmed(_ id: UUID) -> Bool {
        focusState.armedPlan == id
    }

    /// Return on what asks: the Agents view (its row, or "Stop all?"), the armed plan is approved (in the mode the session has),
    /// "Allow everything?" is confirmed (with an empty composer), Esc Esc's rewind is sent. Each is checked again by
    /// the action it calls. False when nothing asks.
    private func confirmByKey() -> Bool {
        if confirmAgentsByKey() { return true }
        if let plan = focusState.armedPlan, decidableCard?.id == plan, focus.current == .approval(plan) {
            focusState.armedPlan = nil
            approvePlan(id: plan, acceptingEdits: false)
            return true
        }
        if focusState.bypassFocused, let sessionId = pendingBypassConfirmation {
            // Only with the bar really focused and nothing in the composer: a Return that
            // follows text is never a yes. It is taken either way, so it sends nothing.
            if isBypassBarFocused, composerDraft(for: sessionId).allSatisfy(\.isWhitespace) {
                confirmBypass()
            }
            return true
        }
        return confirmRewindByKeys()
    }

    // MARK: Allow everything?

    /// Tab in the composer while "Allow everything?" asks: the keyboard goes to the bar
    /// (Return confirms, Escape keeps the mode, Tab or ⌘L goes back). False when no bar is
    /// shown for the session on screen, or it has the keyboard already.
    private func focusBypassBar() -> Bool {
        guard let shown = focusSessionId, pendingBypassConfirmation == shown, !focusState.bypassFocused,
              focus.current == .composer(sessionId: shown) else { return false }
        focusState.bypassFocused = true
        reconcileFocus()
        return true
    }

    public var isBypassBarFocused: Bool {
        focusState.bypassFocused && focus.current == .transient(.sheet(FocusSheet.bypass))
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
        focusState.shortcutsScroll = 0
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

    /// How many rows Page Up and Page Down scroll the overlay.
    static let shortcutsPage = 8

    /// ↑ / ↓ and the Page keys scroll the overlay, row by row, within what it lists. False
    /// while it is closed.
    func scrollShortcuts(by rows: Int) -> Bool {
        guard focusState.showsShortcuts else { return false }
        let longest = ShortcutOverlay.columns(ShortcutGroup.groups(of: activeShortcuts))
            .map { $0.reduce(0) { $0 + $1.rows.count + 1 } }.reduce(0, max)
        focusState.shortcutsScroll = min(max(focusState.shortcutsScroll + rows, 0), max(longest - 1, 0))
        return true
    }

    /// What the overlay lists: every shortcut that works where focus was when it opened, and
    /// the suggestions feed's keys while a feed's list has the keyboard.
    public var activeShortcuts: [Shortcut] {
        ShortcutCatalog.active(
            for: focus.underlying, session: isShowingSession ? selectedSession.flatMap { liveSession($0.id) } : nil,
            grants: grantsAvailable, appLock: canLockApp)
            + ShortcutCatalog.assistant(
                thread: hostServesAssistant && (projectPage != nil || supervisorPanel.isOpen || isShowingSupervisorPage),
                board: hostServesAssistant && (projectPage != nil || (isShowingSupervisorPage && supervisorPage.tab == .goals && isGoalsColumnShown)),
                memory: isShowingSupervisorPage && supervisorPage.tab == .memory && isGoalsColumnShown, palette: true)
            + (suggestions.hasKeyboard || projectFeed?.hasKeyboard == true ? ShortcutCatalog.suggestions : [])
    }

    /// The Supervisor page's goals or memory column is on screen (a column or over the thread).
    var isGoalsColumnShown: Bool {
        supervisorPage.columns.goals.isShown
    }

    // MARK: Rewind by keys

    /// The user's messages among `rows`, oldest first.
    private static func userMessageIds(_ rows: [TimelineRow]) -> [String] {
        rows.compactMap { row in
            if case .user(let id, _, _) = row { id } else { nil }
        }
    }

    /// Esc Esc: asks to rewind the conversation to the last user message. False when the
    /// session has none, or the question could not be asked (a turn runs, no link).
    private func openRewindByKeys() -> Bool {
        guard isShowingSession, let session = selectedSession, let rows = timelines[session.id]?.rows,
              let last = Self.userMessageIds(rows).last
        else { return false }
        rewindConversation(to: last, sessionId: session.id)
        guard isRewindQuestionShown, rewind?.itemId == last else { return false }
        focusState.rewindByKeys = true
        return true
    }

    /// ↑ / ↓ while Esc Esc's question shows: it moves to the user message before or after,
    /// stopping at both ends. False when no such question is open.
    func moveRewind(by offset: Int) -> Bool {
        guard focusState.rewindByKeys, isRewindQuestionShown, let request = rewind,
              let rows = timelines[request.sessionId]?.rows
        else { return false }
        let ids = Self.userMessageIds(rows)
        guard let index = ids.firstIndex(of: request.itemId) else { return true }
        let target = min(max(index + offset, 0), ids.count - 1)
        if target != index {
            rewindConversation(to: ids[target], sessionId: request.sessionId)
        }
        return true
    }

    /// Return on Esc Esc's question: the rewind is sent (`confirmRewind` checks it again).
    /// Only with an empty composer: a Return typed after text is that text's.
    private func confirmRewindByKeys() -> Bool {
        guard focusState.rewindByKeys, isRewindQuestionShown, let request = rewind,
              composerDraft(for: request.sessionId).allSatisfy(\.isWhitespace) else { return false }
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
