import Foundation
import MCProtocol
import SwiftUI

/// The focus state views draw: where the keyboard is, the shortcut overlay, and what the
/// coordinator was last told about the shown session's approvals.
public struct KeyboardFocus: Equatable, Sendable {
    public internal(set) var coordinator = FocusCoordinator(current: .sidebar)
    /// The shortcut overlay is open (`?`, ⌘/).
    public internal(set) var showsShortcuts = false
    /// The shown session's pending approvals at the last reconcile, oldest first.
    var knownApprovals: [UUID] = []
    /// The rewind question on screen was opened by Esc Esc: ↑/↓ pick, Return confirms.
    var rewindByKeys = false

    public init() {}
}

/// Focus bookkeeping no view draws: times, the composer's caret and the announcer. Changing
/// it invalidates nothing, so typing touches only the composer.
struct FocusClock {
    /// The last Escape that did nothing, for Esc Esc.
    var lastEscapeAt: Date?
    /// When a session's composer last changed.
    var lastTyped: (sessionId: String, at: Date)?
    /// The composer's text and caret (UTF-16; nil while text is selected), as last reported.
    var caret: (sessionId: String, text: String, offset: Int?)?
    var isReconciling = false
    /// Posts a VoiceOver announcement; `polite` waits for speech in progress to end.
    var announce: @MainActor (String, Bool) -> Void = FocusClock.post

    @MainActor
    static func post(_ text: String, polite: Bool) {
        var message = AttributedString(text)
        message.accessibilitySpeechAnnouncementPriority = polite ? .low : .default
        AccessibilityNotification.Announcement(message).post()
    }
}

/// Focus (spec §8a.4): the model keeps one `FocusCoordinator` in step with what is on
/// screen, and moves the keyboard where the coordinator says after a transient closes, a
/// session is switched to, or an approval arrives or resolves.
extension AppModel {
    /// Where the keyboard is.
    public var focus: FocusCoordinator { focusState.coordinator }

    public var isShowingShortcuts: Bool { focusState.showsShortcuts }

    /// The session whose view is on screen (live or ended).
    var focusSessionId: String? {
        isShowingSession ? shownSession?.id : nil
    }

    // MARK: Reconciling

    /// Brings the coordinator in step with the state: the session shown, the transients
    /// open, the approvals pending. Where one of those changes decides the focus (a switch,
    /// a close, an approval), the keyboard is moved there; otherwise the coordinator takes
    /// what the user did (a click into the composer or out of it).
    public func reconcileFocus() {
        guard !focusClock.isReconciling else { return }
        focusClock.isReconciling = true
        defer { focusClock.isReconciling = false }
        var state = focusState
        let switched = settleSession(&state)
        let closed = settleTransients(&state)
        let approvals = settleApprovals(&state)
        let decided = switched || closed || approvals
        if !decided {
            adoptObserved(&state)
        }
        if state != focusState {
            focusState = state
        }
        if decided {
            applyFocus()
        }
    }

    /// Puts focus on `target` (⌘L, ⌘↩, a card's Escape) and moves the keyboard there.
    func moveFocus(to target: FocusTarget) {
        focusClock.isReconciling = true
        defer { focusClock.isReconciling = false }
        focusState.coordinator = focus.moving(to: target)
        applyFocus()
    }

    /// The session shown changed, or its conversation went to a terminal or came back.
    private func settleSession(_ state: inout KeyboardFocus) -> Bool {
        let shown = focusSessionId
        let drive: SessionDrive = showsLiveTerminal ? .terminal : .structured
        guard shown == state.coordinator.sessionId else {
            state.knownApprovals = []
            state.rewindByKeys = false
            state.coordinator = shown.map { state.coordinator.switching(to: $0, drive: drive) }
                ?? state.coordinator.leavingSession()
            return true
        }
        guard let shown else { return false }
        let wasInTerminal = state.coordinator.underlying == .terminal(sessionId: shown)
        guard wasInTerminal != (drive == .terminal) else { return false }
        state.coordinator = state.coordinator.switching(to: shown, drive: drive)
        return true
    }

    /// Closes what is no longer open (focus returns where each took it from) and opens what
    /// is. True when something closed.
    private func settleTransients(_ state: inout KeyboardFocus) -> Bool {
        if state.rewindByKeys, !isRewindQuestionShown {
            state.rewindByKeys = false
        }
        let observed = observedTransients(state)
        var closed = false
        for transient in state.coordinator.openTransients.reversed() where !observed.contains(transient) {
            state.coordinator = state.coordinator.closing(transient) { focusExists($0, observed: observed) }
            closed = true
        }
        for transient in observed {
            state.coordinator = state.coordinator.opening(transient)
        }
        return closed
    }

    /// Tells the coordinator which of the shown session's approvals went and which arrived,
    /// and announces an arrival: politely when the card did not take focus. When the focused
    /// card went and another already waits behind it, that one takes focus: a queue is
    /// answered key by key (the keys still pause while `isSettling`). True when focus moved.
    private func settleApprovals(_ state: inout KeyboardFocus) -> Bool {
        guard let shown = state.coordinator.sessionId, liveSession(shown) != nil else {
            state.knownApprovals = []
            return false
        }
        let cards = sessionDecisions(for: shown)
        let ids = cards.map(\.id)
        guard ids != state.knownApprovals else { return false }
        let before = state.coordinator
        let (pending, known) = (Set(ids), Set(state.knownApprovals))
        for id in state.knownApprovals where !pending.contains(id) {
            let wasFocused = state.coordinator.current == .approval(id)
            state.coordinator = state.coordinator.approvalResolved(id) { focusExists($0, observed: []) }
            if wasFocused, let next = ids.first, known.contains(next) {
                state.coordinator = state.coordinator.moving(to: .approval(next))
            }
        }
        state.knownApprovals = ids
        guard let front = ids.first, ids.contains(where: { !known.contains($0) }) else {
            return state.coordinator != before
        }
        var polite = true
        if !known.contains(front) {
            let arrival = state.coordinator.approvalArrived(
                front, sessionId: shown, lastTyped: lastTyped(in: shown),
                draftIsEmpty: composerDraft(for: shown).allSatisfy(\.isWhitespace), now: clock())
            state.coordinator = arrival.0
            polite = arrival.hint
        }
        focusClock.announce(InlineApprovals.announcement(for: agent(of: shown)), polite)
        return state.coordinator != before
    }

    /// Nothing decided the focus: the coordinator follows the keyboard. In a session that is
    /// the composer when it reports focus, and the conversation when the composer lost it;
    /// outside one, the card the decision keys act on, or the lists.
    private func adoptObserved(_ state: inout KeyboardFocus) {
        let current = state.coordinator.current
        guard !current.isTransient else { return }
        guard let shown = state.coordinator.sessionId else {
            state.coordinator = state.coordinator.moving(to: listCard.map(FocusTarget.approval) ?? .sidebar)
            return
        }
        if isComposerFocused, current != .terminal(sessionId: shown) {
            state.coordinator = state.coordinator.moving(to: .composer(sessionId: shown))
        } else if !isComposerFocused, current == .composer(sessionId: shown) {
            state.coordinator = state.coordinator.moving(to: .conversation(sessionId: shown))
        }
    }

    /// Moves the keyboard to the coordinator's target. A composer that cannot take it (an
    /// ended session, no link) leaves focus on the conversation.
    private func applyFocus() {
        switch focus.current {
        case .composer(let sessionId):
            if !focusComposer() {
                focusState.coordinator = focus.moving(to: .conversation(sessionId: sessionId))
            }
        case .conversation, .approval, .sidebar:
            if isComposerFocused {
                isComposerFocused = false
            }
            // The window takes the keyboard back for its shortcut keys.
            blurToken += 1
        case .terminal:
            // The composer is gone with the conversation; the terminal pane takes the keys.
            if isComposerFocused {
                isComposerFocused = false
            }
        case .transient:
            break
        }
    }

    // MARK: What is on screen

    /// The card the decision keys act on in the inbox or on Home.
    private var listCard: UUID? {
        guard !isShowingProject, selection.area == .inbox || selection.area == .home else { return nil }
        return decidableCard?.id
    }

    /// A conversation rewind of the shown session is asking for its yes.
    private var isRewindQuestionShown: Bool {
        guard let request = rewind, request.kind == .conversation, request.canConfirm else { return false }
        return request.sessionId == focusSessionId
    }

    /// The transients open now, bottom first.
    func observedTransients(_ state: KeyboardFocus) -> [FocusTarget.Transient] {
        var open: [FocusTarget.Transient] = []
        if let panel = panels.open, panel.sessionId == focusSessionId { open.append(.panel(panel.panel)) }
        if review != nil { open.append(.sheet(FocusSheet.review)) }
        if isComposingSession { open.append(.sheet(FocusSheet.newSession)) }
        if agents.login?.origin == .session { open.append(.sheet(FocusSheet.signIn)) }
        if state.rewindByKeys { open.append(.rewind) }
        if palette != nil { open.append(.palette) }
        if commandArgument != nil { open.append(.sheet(FocusSheet.commandArgument)) }
        if mentionPicker != nil { open.append(.completion) }
        if state.showsShortcuts { open.append(.shortcuts) }
        return open
    }

    /// Whether focus can still go to `target`.
    private func focusExists(_ target: FocusTarget, observed: [FocusTarget.Transient]) -> Bool {
        switch target {
        case .composer(let id), .conversation(let id):
            id == focusSessionId && !showsLiveTerminal
        case .terminal(let id):
            id == focusSessionId && showsLiveTerminal
        case .approval(let id):
            focusSessionId.map { sessionDecisions(for: $0).first?.id == id } ?? (listCard == id)
        case .sidebar:
            focusSessionId == nil
        case .transient(let transient):
            observed.contains(transient)
        }
    }

    // MARK: Typing

    /// The composer of `sessionId` changed: an approval arriving within
    /// `FocusCoordinator.typingGrace` does not take focus.
    public func noteTyped(in sessionId: String) {
        focusClock.lastTyped = (sessionId, clock())
    }

    /// The composer of `sessionId` shows `text` with the caret at `caret` (UTF-16; nil while
    /// text is selected).
    public func noteComposerCaret(sessionId: String, text: String, caret: Int?) {
        focusClock.caret = (sessionId, text, caret)
    }

    private func lastTyped(in sessionId: String) -> Date? {
        focusClock.lastTyped.flatMap { $0.sessionId == sessionId ? $0.at : nil }
    }

    /// A printable key typed on the conversation list goes to the composer, which takes
    /// focus and keeps the character (rule 5). False when the key is not text, or there is
    /// no composer to take it.
    func typeIntoComposer(_ input: KeyInput) -> Bool {
        guard case .conversation(let sessionId) = focus.current, input.isPrintable, !isTextInputFocused,
              liveSession(sessionId) != nil, canWriteToSession else { return false }
        setComposerDraft(composerDraft(for: sessionId) + input.typedText, for: sessionId)
        composerCaretRequest &+= 1
        noteTyped(in: sessionId)
        focusClock.caret = nil
        moveFocus(to: focus.typed(printable: true).current)
        return true
    }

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

    // MARK: Approval focus

    /// The front card of `sessionId` has the keyboard: its keys work and it draws its ring.
    public func isApprovalFocused(_ id: UUID) -> Bool {
        focus.current == .approval(id)
    }

    /// The front card shows "⌘↩ to review": it waits while focus is elsewhere.
    public func showsApprovalHint(for id: UUID) -> Bool {
        guard let shown = focusSessionId, sessionDecisions(for: shown).first?.id == id else { return false }
        return !isApprovalFocused(id) && !showsLiveTerminal
    }

    /// ⌘↩: the keyboard goes to the shown session's oldest pending approval; with none, the
    /// next session that waits is opened and its card focused. False when nothing waits.
    @discardableResult
    public func jumpToApproval() -> Bool {
        let hasCard = isShowingSession && sessionFrontCard != nil && !showsLiveTerminal
        guard hasCard || openNextNeedingYou() else { return false }
        guard let front = sessionFrontCard, !showsLiveTerminal else { return true }
        if isReplying, selection.decisionId != front.id {
            cancelReply()
        }
        moveFocus(to: .approval(front.id))
        if requiresTheCard(front.id) {
            focusCard(id: front.id)
        }
        return true
    }

    /// Escape on a focused card of the session: focus goes back to the composer.
    func leaveFocusedCard() {
        moveFocus(to: focus.fallback)
    }

    // MARK: Composer and conversation

    /// ⌘L: the composer takes the keyboard; pressed there, the conversation does (its
    /// `j`/`k`, `o` and `?` work). False when there is no composer to go to.
    func toggleComposerFocus() -> Bool {
        guard let shown = focusSessionId, focus.current == .composer(sessionId: shown), isComposerFocused else {
            return focusComposer()
        }
        moveFocus(to: .conversation(sessionId: shown))
        return true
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

extension AppModel {
    /// The composer of `sessionId` now holds `text`, typed by the user.
    public func typed(_ text: String, in sessionId: String) {
        noteTyped(in: sessionId)
        setComposerDraft(text, for: sessionId)
    }

    /// A click in the sidebar: what is open over the session closes.
    public func sidebarClicked() {
        closeShortcuts()
        closePalette()
    }
}
