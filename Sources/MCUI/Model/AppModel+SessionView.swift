import Foundation
import MCProtocol

/// The session view's keyboard and layout state: the rail or the full list, the composer's
/// focus, the conversation's turn cursor and follow-tail, and the pane commands.
extension AppModel {
    // MARK: Layout

    /// The open session's conversation is on screen (beside the list or not),
    /// so `j`/`k` move through its turns instead of through the sessions.
    var drivesConversation: Bool {
        isShowingSession && shownSession != nil && sessionPane == .conversation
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

    /// A different area, session or project page drops the composer's focus, the turn
    /// cursor, an open composer menu and any pending "End this session?". Leaving the area
    /// (another area or a project page) brings a hidden sessions list back to its default.
    func selectionChanged(from old: InboxSelection) {
        if old.area != selection.area || old.projectPath != selection.projectPath {
            isSessionListShown = true
        }
        guard old.area != selection.area || old.sessionId != selection.sessionId
            || old.projectPath != selection.projectPath else { return }
        isComposerFocused = false
        turnCursorId = nil
        composerMenu = nil
        endingSessionId = nil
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
    /// `⌘L`), switching back from the terminal if needed. Refused while disconnected or with
    /// no live session, where the composer takes no text.
    @discardableResult
    public func focusComposer() -> Bool {
        guard isShowingSession, selectedSession != nil, canWriteToSession else { return false }
        sessionPane = .conversation
        isComposerFocused = true
        return true
    }

    // MARK: Turn cursor

    /// The ids of the shown conversation's turns (user and assistant rows), oldest first.
    var turnIds: [String] {
        (selectedTimeline?.visibleRows ?? []).compactMap { row in
            switch row {
            case .user(let id, _, _), .assistant(let id, _, _): id
            case .tools: nil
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

    /// `⌘L`, `⌘T`, `⌘.` and `⌘E`, which work whatever has the keyboard (they are menu commands
    /// too); nil for every other intent.
    func performSessionCommand(_ intent: KeyIntent) -> Bool? {
        switch intent {
        case .focusComposer: focusComposer()
        case .toggleTerminal: toggleTerminal()
        case .interrupt: interruptShown()
        case .endSession: endSessionKey()
        case .renameSession: renameShown()
        default: nil
        }
    }

    /// Switches the open, live session between its conversation and its terminal.
    func toggleTerminal() -> Bool {
        guard isShowingSession, selectedSession != nil else { return false }
        toggleSessionPane()
        return true
    }

    /// Interrupts the open session when it has something to interrupt.
    func interruptShown() -> Bool {
        guard isShowingSession, let session = selectedSession, session.canInterrupt else { return false }
        interrupt(sessionId: session.id)
        return true
    }

    /// The unavailable state's "Open terminal".
    public func openTerminalPane() {
        sessionPane = .terminal
    }

    public func selectSessionPane(_ pane: SessionPane) {
        sessionPane = pane
    }
}
