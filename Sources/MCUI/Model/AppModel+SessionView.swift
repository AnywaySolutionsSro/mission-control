import Foundation
import MCProtocol

/// The session view's keyboard and layout state: the rail or the full list, the composer's
/// focus, the conversation's turn cursor and follow-tail, and the pane commands.
extension AppModel {
    // MARK: Layout

    /// The open session's conversation is on screen (beside the list or not),
    /// so `j`/`k` move through its turns instead of through the sessions.
    var drivesConversation: Bool {
        isShowingSession && shownSession != nil && !showsLiveTerminal
    }

    /// The Sessions area is on screen: selected, and not covered by a project page. Only
    /// then is a session's conversation or terminal shown, watched and driven by the keys.
    public var isShowingSession: Bool {
        selection.area == .sessions && !isShowingProject
    }

    /// "Show the sessions list": it comes back beside the open session.
    public func showSessionList() {
        isSessionListShown = true
    }

    /// The header's list button: shows the full list, or folds it away again.
    public func toggleSessionList() {
        isSessionListShown.toggle()
    }

    /// A different area, session or project page drops the composer's focus, a card's request
    /// for the keyboard, the turn cursor, an open composer menu, any pending "End this
    /// session?" and "Interrupt and open in a terminal?". Leaving the area (another area or a
    /// project page) brings a hidden sessions list back to its default.
    func selectionChanged(from old: InboxSelection) {
        if old.area != selection.area || old.projectPath != selection.projectPath {
            isSessionListShown = true
        }
        guard old.area != selection.area || old.sessionId != selection.sessionId
            || old.projectPath != selection.projectPath else { return }
        isComposerFocused = false
        cardFocusRequest = nil
        turnCursorId = nil
        composerMenu = nil
        closeCommandTransients()
        closeMentionPicker()
        endingSessionId = nil
        terminalAsk = nil
        if renamingSessionId != nil, renamingSessionId != selection.sessionId {
            cancelRename()
        }
    }

    // MARK: End session (⌘E)

    /// The confirmation for the shown session is open and still fresh.
    var isEndArmed: Bool {
        guard let id = endingSessionId, id == selection.sessionId, let at = endRequestedAt else { return false }
        return clock().timeIntervalSince(at) < Self.endConfirmWindow
    }

    /// `⌘E`: the first press asks "End this session?", a second one while that is showing
    /// ends it. One press never ends a session, and a stale first press only asks again.
    func endSessionKey() -> Bool {
        guard isShowingSession, selectedSession != nil else { return false }
        if isEndArmed {
            confirmEnd()
        } else {
            requestEndSelected()
        }
        return true
    }

    /// Closes the confirmation once its window has passed without an answer.
    public func expireEndConfirmation(after delay: Duration = .seconds(AppModel.endConfirmWindow)) async {
        let pending = endingSessionId
        guard pending != nil, (try? await Task.sleep(for: delay)) != nil else { return }
        if endingSessionId == pending {
            cancelEnd()
        }
    }

    // MARK: Composer

    /// Gives the shown, live session's composer the keyboard (`r` with nothing to decide,
    /// `⌘L`). Refused while disconnected, with no live session, or while the conversation is
    /// in a terminal: there is no composer then (⌘T returns).
    @discardableResult
    public func focusComposer() -> Bool {
        guard isShowingSession, let session = selectedSession, canWriteToSession, !isInTerminal(session.id)
        else { return false }
        isComposerFocused = true
        return true
    }

    // MARK: Turn cursor

    /// The cursor's stops in the shown conversation, oldest first: user and assistant rows,
    /// and tool strips (open or folded). A question's exchange is no stop: it never folds.
    var turnIds: [String] {
        (selectedTimeline?.visibleRows ?? []).compactMap { row in
            switch row {
            case .user(let id, _, _), .assistant(let id, _, _): id
            case .tools(let id, let calls): calls.contains { $0.question != nil } ? nil : id
            case .notice: nil
            }
        }
    }

    /// The cursor, while its row is still drawn.
    public var activeTurnCursor: String? {
        turnCursorId.flatMap { turnIds.contains($0) ? $0 : nil }
    }

    /// `j`/`k`: through the conversation's turns while it drives the keys, else through the
    /// sessions (or the inbox's cards).
    func moveCursor(by offset: Int) {
        if drivesConversation {
            moveTurnCursor(by: offset)
        } else {
            moveSelection(by: offset)
        }
    }

    /// Moves the turn cursor. From the tail, `k` picks the newest turn and `j` stays put;
    /// moving past the newest turn clears the cursor and follows the tail again. Reading
    /// history stops follow-tail, so new rows don't pull the list away from the cursor.
    func moveTurnCursor(by offset: Int) {
        guard let store = selectedTimeline else { return }
        let ids = turnIds
        guard !ids.isEmpty else { return }
        let next: String?
        if let current = turnCursorId, let index = ids.firstIndex(of: current) {
            let target = index + offset
            next = target < ids.count ? ids[max(0, target)] : nil
        } else {
            next = offset < 0 ? ids.last : nil
        }
        guard let next else {
            conversationJumpedToLatest()
            return
        }
        turnCursorId = next
        store.follower.scrolled(isNearBottom: false, userInteracting: true)
    }

    // MARK: Tool strips

    /// Which of `store`'s tool strips are open, under the current setting.
    public func stripExpansion(for store: TimelineStore) -> StripExpansion {
        store.expansion(expandsByDefault: toolSteps.expandsByDefault)
    }

    /// Opens or folds one of `sessionId`'s tool strips (a click on its line).
    public func toggleToolStrip(_ stripId: String, in sessionId: String) {
        timelines[sessionId]?.toggleStrip(stripId, expandsByDefault: toolSteps.expandsByDefault)
    }

    /// `o`/Return with the turn cursor on a tool strip: opens or folds it. False when the
    /// cursor is on no strip of the conversation shown.
    func toggleStripAtCursor() -> Bool {
        guard drivesConversation, let id = activeTurnCursor, let store = selectedTimeline,
              store.visibleRows.contains(where: { if case .tools(id, _) = $0 { true } else { false } })
        else { return false }
        store.toggleStrip(id, expandsByDefault: toolSteps.expandsByDefault)
        return true
    }

    // MARK: Follow-tail

    /// The user scrolled the conversation; at rest near the bottom it follows again.
    public func conversationScrolled(nearBottom: Bool) {
        selectedTimeline?.follower.scrolled(isNearBottom: nearBottom, userInteracting: true)
    }

    /// The user scrolled `sessionId`'s conversation: its list reports for itself, so a
    /// report arriving after the selection moved on never changes another session's tail.
    public func conversationScrolled(nearBottom: Bool, in sessionId: String) {
        timelines[sessionId]?.follower.scrolled(isNearBottom: nearBottom, userInteracting: true)
    }

    /// `sessionId`'s list crossed the follow line (`TailFollower.followDistance`); `byUser`
    /// when the user scrolled it. Its list reports for itself, so a late report never
    /// changes another session's tail. The store's follower is written only when it changes
    /// (following stops or starts, the pill comes or goes): scrolling writes no observed
    /// state otherwise (FEEL3).
    public func conversationScrolled(distanceFromBottom: CGFloat, byUser: Bool, in sessionId: String) {
        guard let store = timelines[sessionId] else { return }
        let next = store.follower.scrolled(distanceFromBottom: distanceFromBottom, byUser: byUser)
        guard next != store.follower else { return }
        probe?.noteWrite(.conversationScrolled)
        store.follower = next
    }

    /// Back to the newest row ("↓ N new", Escape on the cursor, a message sent).
    public func conversationJumpedToLatest() {
        turnCursorId = nil
        _ = selectedTimeline?.follower.jumpToBottom()
    }

    /// `sessionId`'s conversation back to its newest row; the turn cursor (the shown
    /// conversation's) is cleared only when that is the one shown.
    public func conversationJumpedToLatest(in sessionId: String) {
        if sessionId == selection.sessionId {
            turnCursorId = nil
        }
        _ = timelines[sessionId]?.follower.jumpToBottom()
    }

    // MARK: Commands

    /// `⌘T`, `⌘.`, `⌘E`, `⌘K` and `⌘⇧A`, which work whatever has the keyboard (they are menu
    /// commands too); nil for every other intent. `⌘L` is `focusComposerByKey`'s. Under an
    /// open sheet (`hasOpenSheet`) those that act on the session behind it do nothing.
    func performSessionCommand(_ intent: KeyIntent) -> Bool? {
        switch intent {
        case .toggleTerminal: toggleTerminal()
        case .interrupt: !hasOpenSheet && interruptShown()
        case .endSession: !hasOpenSheet && endSessionKey()
        case .renameSession: !hasOpenSheet && renameShown()
        case .openPalette: (palette != nil || !hasOpenSheet) && togglePalette()
        case .openAgents: toggleAgents()
        case .jumpToLatest: jumpToLatestByKey()
        default: nil
        }
    }

    /// End or ⌘↓ on the conversation (the router gives it nowhere else): back to its newest
    /// row. False with focus anywhere else.
    func jumpToLatestByKey() -> Bool {
        guard case .conversation(let id) = focus.current, id == selection.sessionId else { return false }
        conversationJumpedToLatest(in: id)
        return true
    }

    /// Interrupts the open session when it has something to interrupt.
    func interruptShown() -> Bool {
        guard isShowingSession, let session = selectedSession, session.canInterrupt else { return false }
        interrupt(sessionId: session.id)
        return true
    }
}
