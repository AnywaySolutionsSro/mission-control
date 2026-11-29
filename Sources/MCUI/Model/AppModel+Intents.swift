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
        case .sessions: return sessionDecisionCard
        case .decided, .dashboard: return nil
        }
    }

    /// `a` today. A plan or a form is never approved by a key: the key focuses its card,
    /// where the user picks how to go on (or fills the form in).
    public func approveSelected() {
        guard let card = decidableCard else { return }
        guard !requiresTheCard(card.id) else { return focusCard(id: card.id) }
        decide(id: card.id, verdict: .allow)
    }

    public func denySelected(message: String?) {
        // A question is skipped (Escape or Skip), never denied by a stray `d`.
        guard let card = decidableCard, card.question == nil else { return }
        decide(id: card.id, verdict: .deny, message: message)
    }

    /// Sends the verdict and removes the card at once (it is resolving: `isResolving(_:)`).
    /// `decisionResolved` reconciles, and one that still says pending brings the card back.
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
            Task {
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
            Task {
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
        isReplying = true
    }

    public func cancelReply() {
        endReply()
    }

    private func endReply() {
        isReplying = false
        editingFields.remove(.reply)
    }

    // MARK: Text fields

    /// Called by each text field as it gains or loses focus.
    public func setEditing(_ input: TextInput, _ isEditing: Bool) {
        if isEditing {
            // Typing anywhere withdraws a card's request for the keyboard.
            cardFocusRequest = nil
            editingFields.insert(input)
        } else {
            editingFields.remove(input)
        }
    }

    /// Replying denies the request and tells Claude what to do instead.
    public func submitReply() {
        guard !replyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        denySelected(message: replyDraft)
    }

    // MARK: Navigation

    public func show(_ area: AppArea) {
        selection.area = area
        selection.projectPath = nil
    }

    public func select(decision id: UUID) {
        selection.decisionId = id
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
        case .decided, .dashboard:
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


    /// Sends `text` to the session, or queues it while the link comes back. False when
    /// nothing went (a failed link, blank text, a gone session, a full offline queue): the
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

    /// Performs the intent for a key. Returns false when the key is not ours to handle.
    public func handle(_ input: KeyInput) -> Bool {
        // The Review pane handles its own keys; none may reach the decisions under it.
        guard review == nil else { return false }
        if isComposingSession {
            return handleNewSessionKey(input)
        }
        if agents.login?.origin == .session {
            return handleLoginKey(input)
        }
        // Plain keys belong to whatever is taking text: the live terminal, the composer or a
        // field (the window's shortcut handler still sees them, and swallowed `o`, `j`, `a`…
        // while typing). Escape still reaches the window from a text input: it is how you
        // leave it.
        let leavesTextInput = isTextInputFocused && KeyMap.intent(for: input) == .cancel
        guard !((showsLiveTerminal || isTextInputFocused) && input.modifiers.isEmpty) || leavesTextInput else {
            return false
        }
        if handleQuestionKey(input) { return true }
        guard let intent = KeyMap.intent(for: input) else { return false }
        return perform(intent, isCommandChord: input.modifiers.contains(.command))
    }

    /// `isCommandChord`: the intent came from a ⌘ shortcut (a menu item or ⌘-key). Window
    /// shortcuts (New session, search, the areas) then run even while a text field has the
    /// keyboard; the same intents from a plain key (`/`, `n`…) still wait while text is being
    /// typed. Nothing else is widened: a decision never runs while a field or a reply is open,
    /// whatever the caller says.
    public func perform(_ intent: KeyIntent, isCommandChord: Bool = false) -> Bool {
        if intent == .cancel {
            return cancel()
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
        if let handled = performSessionCommand(intent) ?? performSessionSwitch(intent) {
            return handled
        }
        guard (isCommandChord && intent.isWindowShortcut) || (!isReplying && !isEditingText) else { return false }
        switch intent {
        case .moveNext: moveCursor(by: 1)
        case .movePrevious: moveCursor(by: -1)
        case .newSession: beginNewSession()
        case .focusSearch: requestSearchFocus()
        case .showArea(let area): show(area)
        case .openProject: return openSelectedProject()
        default: return isShowingProject ? performOnProjectPage(intent) : performOnSelection(intent)
        }
        return true
    }

    private func performOnSelection(_ intent: KeyIntent) -> Bool {
        if selection.area == .sessions {
            switch intent {
            case .openLiveView: return toggleStripAtCursor() || selection.sessionId != nil
            case .reply where decidableCard == nil: return focusComposer()
            default: return performOnSession(intent)
            }
        }
        guard selection.area == .inbox || selection.area == .home, let card = selectedCard else { return false }
        if intent != .openLiveView, decidableCard == nil {
            return false
        }
        switch intent {
        case .approve: approveSelected()
        case .deny: denySelected(message: nil)
        case .reply: beginReply()
        default:
            selection.decisionId = card.id
            openLiveView(sessionId: card.sessionId)
        }
        return true
    }

    /// On the project page `o`/Return open the highlighted session and `r` writes to the
    /// supervisor; deciding keys do nothing (no card is on screen).
    private func performOnProjectPage(_ intent: KeyIntent) -> Bool {
        switch intent {
        case .openLiveView:
            guard let id = selection.sessionId, projectPageSessions.contains(where: { $0.id == id }) else { return false }
            openLiveView(sessionId: id)
        case .reply:
            projectPage?.focusComposer()
        default:
            return false
        }
        return true
    }

    /// Escape: close the command palette or its sheet, else the `@` picker, else the composer, else a command's
    /// answer card (with no field taking text), else the reply, else "End this session?", else the turn
    /// cursor, else clear the search, else leave the project page. If a text field had
    /// focus, focus also returns to the window so the keys work again (and the page stays).
    private func cancel() -> Bool {
        // The command palette and its sheet are in front of everything else, and give the
        // keyboard back themselves.
        if palette != nil {
            closePalette()
            return true
        }
        if commandArgument != nil {
            cancelArgument()
            return true
        }
        // The `@` picker closes; the composer keeps the keyboard.
        if dismissMentionPicker() {
            return true
        }
        let wasEditing = isEditingText
        if isComposingSession {
            cancelNewSession()
        } else if renamingSessionId != nil {
            cancelRename()
        } else if composerMenu != nil {
            composerMenu = nil
        } else if !wasEditing, dismissShownOutput() {
            // A command's answer card closes.
        } else if isReplying {
            cancelReply()
        } else if endingSessionId != nil {
            cancelEnd()
        } else if turnCursorId != nil {
            conversationJumpedToLatest()
        } else if !query.isEmpty {
            query = ""
        } else if !wasEditing, skipFocusedQuestion() {
            // Escape on a question card skips it: Claude carries on without an answer.
        } else if !wasEditing {
            guard isShowingProject else { return false }
            closeProjectPage()
        }
        if wasEditing {
            // The field is being left: the window may take the keyboard back at once (the
            // field's own report of losing it follows).
            editingFields = []
            blurToken += 1
        }
        return true
    }
}
