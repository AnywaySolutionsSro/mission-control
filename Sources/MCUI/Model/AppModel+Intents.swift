import Foundation
import MCProtocol

/// What the user can do. Each intent validates its input before anything is sent.
extension AppModel {
    // MARK: Deciding

    /// The card the decision keys act on, or nil while offline or settling: the selected
    /// card in the inbox, the shown session's front card in the Sessions area. None while
    /// a project page covers the area (no card is on screen).
    var decidableCard: DecisionCardModel? {
        guard !isShowingProject, canDecide, !isSettling else { return nil }
        switch selection.area {
        case .inbox: return attention.showsApprovals ? selectedCard : nil
        // Home's "Needs you" shows every card, whatever the inbox's filter.
        case .home: return selectedCard
        case .sessions: return sessionDecisionCard.flatMap { isPickedElsewhere($0.id) ? nil : $0 }
        case .decided, .supervisor, .dashboard: return nil
        }
    }

    /// The last pick was another request, on a supervisor's review card: the keys act on
    /// that one only, never on the session's front card instead.
    private func isPickedElsewhere(_ id: UUID) -> Bool {
        guard let picked = selection.onceOnlyDecisionId, selection.decisionId == picked else { return false }
        return picked != id
    }

    /// Approves the card the decision keys act on. A plan or a form is never approved this
    /// way: its card takes the keyboard, where the user picks how to go on (or fills it in).
    public func approveSelected() {
        guard let card = decidableCard else { return }
        guard !requiresTheCard(card.id) else { return focusCard(id: card.id) }
        decide(id: card.id, verdict: .allow)
    }

    public func denySelected(message: String?) {
        // A question is skipped (Escape or Skip), never denied.
        guard let card = decidableCard, card.question == nil else { return }
        decide(id: card.id, verdict: .deny, message: message)
    }

    /// Sends the verdict and removes the card at once (it is resolving: `isResolving(_:)`).
    /// `decisionResolved` reconciles, and a `decisionState` that still says pending (a refused
    /// verdict) brings the card back.
    /// While the link is coming back a plain verdict is queued instead (`AppModel+Offline`);
    /// refused after a failed connection, and at most one verdict is ever sent per decision.
    /// Approve is refused for a request the user cannot see in full (see `canApprove(id:)`).
    ///
    /// `scope`, `form` and `switchMode` go only where the record asked for them (see
    /// `admitted(_:for:verdict:)`); anything else refuses the verdict. A deny carries none.
    public func decide(
        id: UUID, verdict: Verdict, message: String? = nil, scope: DecisionScope? = nil,
        form: [String: JSONValue]? = nil, switchMode: PermissionMode? = nil
    ) {
        let extras = DecisionExtras(scope: scope, form: form, switchMode: switchMode)
        decide(id: id, verdict: verdict, message: message, extras: extras, authorized: false)
    }

    static let authenticationRequiredMessage = "Not approved: authentication is required."
    /// A signed approval is never queued: its proof would be stale when the link is back.
    static let reconnectToApproveMessage = "Not approved: wait for the Studio to reconnect, then approve."
    /// Touch ID finished after the link dropped: the proof is not kept for later.
    static let reconfirmMessage = "Not approved: the connection dropped while you confirmed. Approve again once the Studio is back."

    /// `authorized` is true only on the way back from the approval gate. Until the user
    /// has authenticated nothing is sent and the card stays; a refusal sends nothing.
    private func decide(
        id: UUID, verdict: Verdict, message: String?, extras: DecisionExtras, authorized: Bool,
        proof: PresenceProof? = nil
    ) {
        guard canDecide, inFlight[id] == nil, let record = pending.first(where: { $0.id == id }) else { return }
        guard verdict == .deny || canApprove(id: id), let extras = Self.admitted(extras, for: record, verdict: verdict)
        else { return }
        // A dangerous approval is signed with the approval key (W4-SEC2): the Enclave's
        // Touch ID prompt is the authentication, and the host checks the proof.
        if verdict == .allow, !authorized, let signer = presenceSigner, signsApproval(of: record, scope: extras.scope) {
            guard !isQueueing else {
                showToast(.error, Self.reconnectToApproveMessage)
                return
            }
            guard authorizing.insert(id).inserted else { return }
            confirming { [self] in
                // Signed as it is sent: the proof binds the scope, the mode and the form's values.
                let statement = PresenceStatement.approve(
                    record, scope: extras.scope, form: extras.form, switchMode: extras.switchMode)
                let proof = await signer.sign(statement, reason: AppLock.approveReason)
                authorizing.remove(id)
                guard let proof else { return showToast(.error, Self.authenticationRequiredMessage) }
                decide(id: id, verdict: verdict, message: message, extras: extras, authorized: true, proof: proof)
            }
            return
        }
        if verdict == .allow, !authorized, let gate = approvalGate, gate.needsAuthentication(for: record) {
            guard authorizing.insert(id).inserted else { return }
            confirming { [self] in
                let passed = await gate.authorize(record)
                authorizing.remove(id)
                if passed {
                    decide(id: id, verdict: verdict, message: message, extras: extras, authorized: true)
                } else {
                    showToast(.error, Self.authenticationRequiredMessage)
                }
            }
            return
        }
        send(record, verdict: verdict, message: message, extras: extras, proof: proof)
    }

    /// The last step of `decide`: the card resolves in the same update that sends it. A
    /// verdict refused here (one that cannot wait for the link) changes nothing: the reply
    /// draft and the selection stay as they were.
    private func send(
        _ record: DecisionRecord, verdict: Verdict, message: String?, extras: DecisionExtras, proof: PresenceProof?
    ) {
        let onItsCard = record.plan != nil || record.form != nil
        // A signed approval whose link dropped during Touch ID is neither queued nor sent
        // without its proof: the user confirms it again.
        if isQueueing, proof != nil {
            return showToast(.error, Self.reconfirmMessage)
        }
        // The queue keeps plain verdicts only: a scope, a form, a mode switch or a plan's
        // approval waits for the link rather than being sent later, or without them.
        if isQueueing, !extras.isEmpty || (verdict == .allow && onItsCard) {
            return showToast(.error, Self.reconnectToApproveMessage)
        }
        let trimmed = message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // A reply in progress belongs to the selected card: deciding another card (from a
        // notification or the menu bar) leaves it, its draft and the selection alone.
        if !isReplying || selection.decisionId == record.id {
            selection.decisionId = record.id
            endReply()
            replyDraft = ""
        }
        let text = trimmed.isEmpty ? nil : trimmed
        guard !isQueueing else { return enqueueVerdict(record, verdict: verdict, message: text) }
        let resendable = extras.isEmpty && proof == nil && !onItsCard
        removeOptimistically(record, verdict: verdict, message: text, resendable: resendable)
        onSend(.decide(
            id: record.id, verdict: verdict, message: text, proof: proof, scope: extras.scope, form: extras.form,
            switchMode: extras.switchMode))
    }

    // MARK: Full detail

    /// Whether Approve may be sent for a pending decision: never when the host cut its
    /// detail, and only after the full detail was opened when the card's well hides anything.
    /// A plan must have been on screen in full (`notePlanShown(id:)`, or its source opened);
    /// a form must be drawn in full, with no required field this version cannot show.
    public func canApprove(id: UUID) -> Bool {
        guard let decision = sanitized[id], !decision.unapprovable else { return false }
        if let plan = decision.record.plan {
            return openedDetails.contains(id) && PlanCardModel.sourceFits(plan)
        }
        if let form = decision.record.form {
            return FormCardModel.fits(form) && form.canBeAccepted
        }
        return !decision.needsFullView || openedDetails.contains(id)
    }

    public func canApprove(_ card: DecisionCardModel) -> Bool {
        canApprove(id: card.id)
    }

    /// Opens a pending card's well on its full detail ("Open full command").
    public func openFullDetail(id: UUID) {
        guard sanitized[id] != nil else { return }
        openedDetails.insert(id)
    }

    public func isShowingFullDetail(_ id: UUID) -> Bool {
        openedDetails.contains(id)
    }

    // MARK: Reply

    public func beginReply() {
        guard let card = decidableCard, card.question == nil else { return }
        selection.decisionId = card.id
        selection.reviewReplyId = nil
        isReplying = true
    }

    /// Reply on a supervisor's review card: on that card's own request, never on the card
    /// the keys act on. It selects the request once only; `submitReply` denies that one.
    public func beginReply(onReviewOf id: UUID) {
        guard canDecide, inFlight[id] == nil, let record = pending.first(where: { $0.id == id }), record.question == nil
        else { return }
        select(decision: id, onceOnly: true)
        selection.reviewReplyId = id
        isReplying = true
    }

    /// On every selection change: a reply begun on a review card ends (its draft dropped,
    /// nothing sent) once another request is selected, by a click, a key or anything else,
    /// so only one reply field exists, on the card it denies. A pinned request that left
    /// `pending` is left to `endOrphanedReviewReply`, which says so.
    func reviewReplyFollowsSelection() {
        guard isReplying, let pinned = selection.reviewReplyId, selection.decisionId != pinned,
              pending.contains(where: { $0.id == pinned }) else { return }
        endReply()
        replyDraft = ""
    }

    static let answeredElsewhereMessage = "That request was answered elsewhere"

    /// After a rebuild: a review-card reply whose request left `pending` without this
    /// window answering it ends, with a notice, rather than dropping its draft unseen.
    func endOrphanedReviewReply() {
        guard isReplying, let id = selection.reviewReplyId, !pending.contains(where: { $0.id == id }),
              inFlight[id] == nil, !queue.decisionIds.contains(id) else { return }
        endReply()
        replyDraft = ""
        showToast(.conflict, Self.answeredElsewhereMessage)
    }

    /// The reply on a review card's request is in progress (`beginReply(onReviewOf:)`).
    public func isReplyingOnReview(of id: UUID) -> Bool {
        isReplying && selection.reviewReplyId == id
    }

    public func cancelReply() {
        endReply()
    }

    private func endReply() {
        isReplying = false
        selection.reviewReplyId = nil
        editingFields.remove(.reply)
    }

    // MARK: Text fields

    /// Called by each text field as it gains or loses focus.
    public func setEditing(_ input: TextInput, _ isEditing: Bool) {
        if isEditing {
            // Typing anywhere withdraws a card's request for the keyboard.
            cardFocusRequest = nil
            editingFields.insert(input)
            // The field has the keyboard, so the composer does not (its own report follows).
            if isComposerFocused {
                isComposerFocused = false
            }
        } else {
            editingFields.remove(input)
        }
        // A field is a transient: focus returns where it was when the field is left.
        reconcileFocus()
    }

    /// Return in the note field: the request is denied, with the note when one was typed
    /// (it tells the agent what to do instead). `n`, Return denies with none.
    public func submitReply() {
        guard isReplying else { return }
        let note = replyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let message = note.isEmpty ? nil : note
        // A reply begun on a review card denies the request it began on, whatever the
        // selection or the keys' card is now. It ends once that request is no longer pending.
        if let id = selection.reviewReplyId {
            decide(id: id, verdict: .deny, message: message)
            if !pending.contains(where: { $0.id == id }) {
                endReply()
                replyDraft = ""
            }
            return
        }
        denySelected(message: message)
    }

    // MARK: Navigation

    public func show(_ area: AppArea) {
        selection.area = area
        selection.projectPath = nil
        if area == .supervisor { supervisorPageShown() }
    }

    /// `onceOnly`: picked on a supervisor's review card, so "for this session" is not
    /// offered for it while it stays selected (`offersSessionScope(_:)`).
    public func select(decision id: UUID, onceOnly: Bool = false) {
        selection.decisionId = id
        selection.onceOnlyDecisionId = onceOnly ? id : nil
        settleUntil = nil
    }

    /// Opens a session. The sessions list stays as it is: only its button hides it.
    public func select(session id: String) {
        selection.sessionId = id
    }

    /// Moves through cards (inbox) or sessions (sessions area), wrapping at both ends.
    public func moveSelection(by offset: Int) {
        settleUntil = nil
        if isShowingProject {
            selection.sessionId = Self.step(projectPageSessions.map(\.id), from: selection.sessionId, by: offset)
            return
        }
        switch selection.area {
        case .inbox, .home:
            selection.decisionId = Self.step(cards.map(\.id), from: selectedCard?.id, by: offset)
        case .sessions:
            selection.sessionId = Self.step(sessionRows.map(\.id), from: selection.sessionId, by: offset)
        case .decided, .supervisor, .dashboard:
            break
        }
    }

    static func step<ID: Equatable>(_ ids: [ID], from current: ID?, by offset: Int) -> ID? {
        guard !ids.isEmpty else { return nil }
        guard let current, let index = ids.firstIndex(of: current) else {
            return offset >= 0 ? ids.first : ids.last
        }
        let count = ids.count
        return ids[((index + offset) % count + count) % count]
    }

    public func openLiveView(sessionId: String) {
        selection.sessionId = sessionId
        selection.area = .sessions
        selection.projectPath = nil
    }

    public func requestSearchFocus() {
        searchFocusToken += 1
    }

    // MARK: Sessions


    /// Sends `text` to the session, or holds it while the link comes back. False when
    /// nothing went (a failed link, blank text, a gone session, too many held messages): the
    /// caller keeps the text.
    @discardableResult
    public func sendText(sessionId: String, text: String, mentions: [Mention] = []) -> Bool {
        submit(text, to: sessionId, clientId: UUID(), mentions: mentions)
    }

    /// Sends Escape to the session and confirms it with a toast: the agent may take a
    /// moment to stop, so the button gives feedback of its own.
    public func interrupt(sessionId: String) {
        guard let session = sessions.first(where: { $0.id == sessionId }) else { return }
        onSend(.interrupt(sessionId: sessionId))
        showToast(.info, "Interrupt sent to " + SessionRowModel(session).name)
    }

    /// Ends a session for good: the host kills its tmux session, so the agent stops, and
    /// forgets it. Asked twice in the UI (`requestEndSelected`, then `confirmEnd`).
    public func retire(sessionId: String) {
        guard sessions.contains(where: { $0.id == sessionId }) else { return }
        onSend(.retire(sessionId: sessionId))
        // Its conversation stays open; its panels ask the host nothing more about it.
        noteGone([sessionId])
    }

    public func requestEndSelected() {
        guard let id = selection.sessionId, sessions.contains(where: { $0.id == id }) else { return }
        endingSessionId = id
    }

    /// Ends the session that asked for confirmation, only if it is still the one shown.
    public func confirmEnd() {
        defer { endingSessionId = nil }
        guard let id = endingSessionId, id == selection.sessionId else { return }
        retire(sessionId: id)
    }

    public func cancelEnd() {
        endingSessionId = nil
    }

    public func interruptSelected() {
        guard let id = selection.sessionId else { return }
        interrupt(sessionId: id)
    }

    // MARK: Keyboard

    /// Performs the intent `KeyRouter` gives a key where focus is now. Returns false when
    /// the key is not ours to handle.
    public func handle(_ input: KeyInput) -> Bool {
        // One chord ends every standing grant, whatever has the keyboard (assistant spec §8.4).
        if ShortcutCatalog.grants.contains(where: { $0.keys == input.canonical }), revokeAllGrants() { return true }
        // Locking the app by hand works whatever has the keyboard, too.
        if ShortcutCatalog.appLock.contains(where: { $0.keys == input.canonical }), lockApp() { return true }
        // The Review pane handles its own keys; none may reach the decisions under it.
        guard review == nil else { return false }
        if isComposingSession {
            return handleNewSessionKey(input)
        }
        if agents.login?.origin == .session {
            return handleLoginKey(input)
        }
        reconcileFocus()
        let intent = routed(input)
        // Plain keys belong to whatever is taking text: the live terminal or a field (the
        // window's shortcut handler still sees them, and swallowed `o`, `j`, `y`… while
        // typing). Escape still reaches the window from a field: it is how you leave it. The
        // composer's keys are the router's to judge.
        let isPlain = input.modifiers.subtracting(.shift).isEmpty
        let takesText = showsLiveTerminal || isEditingText || supervisorPanel.isFocused
        guard !(takesText && isPlain) || (isEditingText && intent == .cancel) else { return false }
        if handleQuestionKey(input) { return true }
        guard let intent else {
            focusState.armedPlan = nil
            return typeIntoComposer(input)
        }
        let armed = focusState.armedPlan
        focusClock.isPerformingKey = true
        let handled = perform(intent, isCommandChord: input.modifiers.contains(.command))
        focusClock.isPerformingKey = false
        // Any key but the one that put the keyboard on a plan's Approve button takes it off.
        if armed != nil, focusState.armedPlan == armed {
            focusState.armedPlan = nil
        }
        reconcileFocus()
        return handled
    }

    /// The key's intent where focus is now. An Escape that does nothing is remembered: a
    /// second one within `KeyRouter.doubleEscape` is Esc Esc.
    private func routed(_ input: KeyInput) -> KeyIntent? {
        let now = clock()
        let intent = KeyRouter.intent(
            for: input, focus: focus.current, context: keyContext, lastEscapeAt: focusClock.lastEscapeAt, now: now)
        if input.canonical == .escape {
            focusClock.lastEscapeAt = intent == nil ? now : nil
        }
        return intent
    }

    /// `isCommandChord`: the intent came from a ⌘ shortcut (a menu item or ⌘-key). Window
    /// shortcuts (New session, search, the areas, the shortcut overlay) then run even while a
    /// text field has the keyboard; the same intents from a plain key (`/`, `?`…) still wait
    /// while text is being typed. Nothing else is widened: a decision never runs while a field
    /// or a reply is open, whatever the caller says.
    public func perform(_ intent: KeyIntent, isCommandChord: Bool = false) -> Bool {
        if intent == .cancel {
            // With nothing else to close, a column shown over the Supervisor page's thread goes.
            return cancel() || closeLastSupervisorOverlay()
        }
        // From anywhere, whatever has the keyboard: one chord ends every grant.
        if intent == .revokeAllGrants {
            return revokeAllGrants()
        }
        if intent == .lockApp {
            return lockApp()
        }
        guard !isComposingSession else { return false }
        if intent == .toggleSupervisor {
            toggleSupervisorPanel()
            return true
        }
        if intent == .toggleSupervisorDoctor {
            toggleSupervisorDoctor()
            return true
        }
        // The page's columns: layout only, so they work while the composer has the keyboard.
        if intent == .toggleGoalsColumn {
            return toggleGoalsColumn()
        }
        if intent == .toggleFeedColumn {
            return toggleFeedColumn()
        }
        // The session's inspector: layout only, so it works from the composer too.
        if intent == .toggleInspector {
            return toggleInspector()
        }
        if intent == .focusComposer {
            return focusComposerByKey()
        }
        if let handled = performSessionCommand(intent) ?? performSessionSwitch(intent) {
            return handled
        }
        guard (isCommandChord && intent.isWindowShortcut) || (!isReplying && !isEditingText) else { return false }
        if let handled = performFocusIntent(intent) {
            return handled
        }
        switch intent {
        case .moveNext: return scrollShortcuts(by: 1) || moveAgentSelection(by: 1) || moveRewind(by: 1) || moved(by: 1)
        case .movePrevious:
            return scrollShortcuts(by: -1) || moveAgentSelection(by: -1) || moveRewind(by: -1) || moved(by: -1)
        case .newSession: beginNewSession()
        case .focusSearch: requestSearchFocus()
        case .showArea(let area): show(area)
        case .openProject: return openSelectedProject()
        // What is left is `r` and `o`/Return: they act on what is selected.
        default:
            let opens = intent == .openLiveView
            return isShowingProject ? performOnProjectPage(opens: opens) : performOnSelection(opens: opens)
        }
        return true
    }

    private func moved(by offset: Int) -> Bool {
        moveCursor(by: offset)
        return true
    }

    /// `o`/Return (`opens`) or `r` on the selection. In the session view `r` opens the front
    /// card's note field, or the composer when no card is in front.
    private func performOnSelection(opens: Bool) -> Bool {
        if selection.area == .sessions {
            if opens { return toggleStripAtCursor() || selection.sessionId != nil }
            guard decidableCard != nil else { return focusComposer() }
            beginReply()
            return true
        }
        guard selection.area == .inbox || selection.area == .home, let card = selectedCard else { return false }
        if opens {
            selection.decisionId = card.id
            openLiveView(sessionId: card.sessionId)
            return true
        }
        guard decidableCard != nil else { return false }
        beginReply()
        return true
    }

    /// On the project page `o`/Return open the highlighted session and `r` writes to the
    /// supervisor; deciding keys do nothing (no card is on screen).
    private func performOnProjectPage(opens: Bool) -> Bool {
        guard opens else {
            projectPage?.focusComposer()
            return true
        }
        guard let id = selection.sessionId, projectPageSessions.contains(where: { $0.id == id }) else { return false }
        openLiveView(sessionId: id)
        return true
    }

    // MARK: Escape

    /// What Escape closes, topmost first.
    enum Cancellable: Equatable {
        case shortcuts, palette, commandArgument, agents, mentionPicker, newSession, rename, composerMenu, bypass, rewind
        case commandOutput, reply, endConfirmation, turnCursor, query, question, field, card, projectPage
    }

    /// The topmost thing Escape closes now: the shortcut overlay, the command palette or its
    /// sheet, the Agents view (its "Stop all?" first), the `@` picker, New session, a rename, a composer menu, "Allow everything?", a
    /// rewind question, a command's answer card (with no field taking text), the reply, "End
    /// this session?", the turn cursor, the search, a question card (skipped), a text field
    /// (left), a focused card of the session (left for the composer), the project page.
    var cancellable: Cancellable? {
        if focusState.showsShortcuts { return .shortcuts }
        if palette != nil { return .palette }
        if commandArgument != nil { return .commandArgument }
        if agentsView.open != nil { return .agents }
        if mentionPicker != nil { return .mentionPicker }
        if isComposingSession { return .newSession }
        if renamingSessionId != nil { return .rename }
        if composerMenu != nil { return .composerMenu }
        if pendingBypassConfirmation != nil { return .bypass }
        if isShowingSession, let rewind, rewind.sessionId == selection.sessionId { return .rewind }
        let isEditing = isEditingText
        if !isEditing, isShowingSession, let id = selection.sessionId, commandOutputs[id] != nil { return .commandOutput }
        if isReplying { return .reply }
        if endingSessionId != nil { return .endConfirmation }
        if turnCursorId != nil { return .turnCursor }
        if !query.isEmpty { return .query }
        if !isEditing, focusedQuestionCard != nil { return .question }
        if isEditing { return .field }
        if isShowingSession, case .approval = focus.current { return .card }
        return isShowingProject ? .projectPage : nil
    }

    /// Escape: closes `cancellable`; false with nothing to close. If a text field had focus,
    /// focus also returns to the window so the keys work again (and the page stays).
    private func cancel() -> Bool {
        guard let target = cancellable else { return false }
        let wasEditing = isEditingText
        switch target {
        // These are in front of everything else, and give the keyboard back themselves.
        case .shortcuts: closeShortcuts()
        case .palette: closePalette()
        case .commandArgument: cancelArgument()
        case .agents: closeAgents()
        // The `@` picker closes; the composer keeps the keyboard.
        case .mentionPicker: _ = dismissMentionPicker()
        case .newSession: cancelNewSession()
        case .rename: cancelRename()
        case .composerMenu: composerMenu = nil
        case .bypass: cancelBypass()
        case .rewind: cancelRewind()
        case .commandOutput: _ = dismissShownOutput()
        case .reply: cancelReply()
        case .endConfirmation: cancelEnd()
        case .turnCursor: conversationJumpedToLatest()
        case .query: query = ""
        // Escape on a question card skips it: the agent carries on without an answer.
        case .question: _ = skipFocusedQuestion()
        case .field: break
        case .card: leaveFocusedCard()
        case .projectPage: closeProjectPage()
        }
        let keepsField: Set<Cancellable> = [.shortcuts, .palette, .commandArgument, .mentionPicker]
        if wasEditing, !keepsField.contains(target) {
            // The field is being left: the window may take the keyboard back at once (the
            // field's own report of losing it follows).
            editingFields = []
            blurToken += 1
        }
        reconcileFocus()
        return true
    }
}
