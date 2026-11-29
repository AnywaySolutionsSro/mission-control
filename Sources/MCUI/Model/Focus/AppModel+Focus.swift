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
    /// The edge the editor says the caret is on, while its ↑ or ↓ is routed (`recallByKey`).
    var caretEdge: PromptRecall?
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
    var isRewindQuestionShown: Bool {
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
