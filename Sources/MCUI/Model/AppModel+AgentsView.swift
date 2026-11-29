import Foundation
import MCProtocol

/// The Agents view (⌘⇧A, the palette's "Agents", the strip above the composer): every
/// subagent and background task of the open session, keyboard first. ↑/↓ and `j`/`k` move,
/// Return opens, `x` stops one, ⌃X ⌃K stops all after one question, Escape closes and the
/// keyboard goes back where it was (`FocusCoordinator`).
///
/// A stop is a protocol request through the driver: `SessionCommand.stopTask` for a
/// background task; a subagent the agent cannot stop alone interrupts the turn, and its row
/// says so. A stop the host or agent refuses stays on its row with the reason.
extension AppModel {
    static let stopAllQuestion = "Stop every subagent and background task?"

    /// The rows of `sessionId`'s Agents view, built from what this client holds.
    public func agentRows(for sessionId: String) -> [AgentRow] {
        guard let session = liveSession(sessionId) else { return [] }
        let sources = AgentRows.Sources(
            calls: timelines[sessionId]?.agentCalls ?? [], tasks: agentsView.tasks[sessionId] ?? [],
            stops: agentsView.stops[sessionId] ?? [], now: clock())
        return AgentRows.rows(session: session, from: sources)
    }

    /// Subagents and background tasks of `sessionId` that run now: the strip's count.
    public func runningAgents(in sessionId: String) -> Int {
        let tasks = agentsView.tasks[sessionId]?.filter(\.isLive).count ?? 0
        return (timelines[sessionId]?.runningAgentCalls ?? 0) + tasks
    }

    /// The highlighted row of the open view.
    public var selectedAgentRow: AgentRow? {
        guard let open = agentsView.open else { return nil }
        let rows = agentRows(for: open.sessionId)
        return agentsView.selectedIndex(in: rows).map { rows[$0] }
    }

    // MARK: Open and close

    /// ⌘⇧A: opens the view over the shown live session, or closes it. The palette closes;
    /// the composer gives the keyboard up while the view is open. False with no live
    /// session shown.
    @discardableResult
    public func toggleAgents() -> Bool {
        guard agentsView.open == nil else {
            closeAgents()
            return true
        }
        guard isShowingSession, let session = selectedSession, liveSession(session.id) != nil else { return false }
        closePalette()
        let rows = agentRows(for: session.id)
        agentsView.open = AgentsViewState.Open(sessionId: session.id, selectedId: (rows.first { $0.isRunning && $0.kind != .main } ?? rows.first)?.id)
        raiseBackdrop(for: session.id)
        reconcileFocus()
        if isComposerFocused {
            isComposerFocused = false
            blurToken += 1
        }
        return true
    }

    /// Escape, a click outside, or a row opened: the view goes and focus returns where it
    /// was. Escape while "Stop all?" asks only takes the question back.
    public func closeAgents() {
        guard let open = agentsView.open else { return }
        if open.confirmingStopAll {
            agentsView.open?.confirmingStopAll = false
            return
        }
        agentsView.open = nil
        agentsView.chordStartedAt = nil
        lowerBackdrop()
        reconcileFocus()
    }

    // MARK: Keys

    /// ↑/↓ or `j`/`k` with the view focused; taken, without a move, while "Stop all?" asks.
    /// False when the view is not focused.
    func moveAgentSelection(by offset: Int) -> Bool {
        guard let open = agentsView.open, focus.current == .transient(.agents) else { return false }
        if !open.confirmingStopAll {
            agentsView = agentsView.moving(by: offset, in: agentRows(for: open.sessionId))
        }
        return true
    }

    /// Return with the view focused: confirms "Stop all?", or opens the highlighted row.
    func confirmAgentsByKey() -> Bool {
        guard let open = agentsView.open, focus.current == .transient(.agents) else { return false }
        if open.confirmingStopAll {
            confirmStopAll()
        } else if let row = selectedAgentRow {
            openAgent(row)
        }
        return true
    }

    /// `x`: stops the highlighted row, when it can be stopped.
    func stopSelectedAgent() -> Bool {
        guard focus.current == .transient(.agents), agentsView.open?.confirmingStopAll == false,
              let row = selectedAgentRow else { return false }
        stopAgent(row)
        return true
    }

    /// ⌃X: the next ⌃K within `AgentsViewState.chordWindow` asks to stop all.
    func armStopAll() -> Bool {
        guard focus.current == .transient(.agents) else { return false }
        agentsView.chordStartedAt = clock()
        return true
    }

    /// ⌃K after ⌃X: asks "Stop all?" when anything can be stopped. False without the ⌃X.
    func requestStopAll() -> Bool {
        guard let open = agentsView.open, focus.current == .transient(.agents), let armed = agentsView.chordStartedAt
        else { return false }
        agentsView.chordStartedAt = nil
        let gap = clock().timeIntervalSince(armed)
        guard gap >= 0, gap <= AgentsViewState.chordWindow else { return false }
        if agentRows(for: open.sessionId).contains(where: { $0.stop != nil }) {
            agentsView.open?.confirmingStopAll = true
        }
        return true
    }

    // MARK: Actions

    /// Opens what `row` names: the subagent's call in the conversation (its strip open, the
    /// turn cursor on it, the conversation focused), the task's output (Claude), or the
    /// conversation's newest row. The view closes first.
    public func openAgent(_ row: AgentRow) {
        guard let open = agentsView.open else { return }
        let sessionId = open.sessionId
        switch row.opening {
        case .none:
            return
        case .latest:
            closeAgents()
            conversationJumpedToLatest(in: sessionId)
        case .output(let taskId):
            closeAgents()
            guard connection == .connected, liveSession(sessionId) != nil else { return }
            sendCommand(.taskOutput(id: taskId), sessionId: sessionId)
        case .capsule(let stripId, _):
            closeAgents()
            reveal(stripId: stripId, in: sessionId)
        }
    }

    /// Shows the strip `stripId` of the shown conversation: wider window until it is drawn,
    /// open, the turn cursor on it, the conversation focused.
    private func reveal(stripId: String, in sessionId: String) {
        guard sessionId == selection.sessionId, let store = timelines[sessionId] else { return }
        while !store.visibleRows.contains(where: { $0.id == stripId }), store.rowCount > store.visibleRows.count {
            store.showEarlier()
        }
        guard store.visibleRows.contains(where: { $0.id == stripId }) else { return }
        if !stripExpansion(for: store).isExpanded(stripId) {
            store.toggleStrip(stripId, expandsByDefault: toolSteps.expandsByDefault)
        }
        turnCursorId = stripId
        store.follower.scrolled(isNearBottom: false, userInteracting: true)
        _ = focusConversationByKey()
    }

    /// Stops `row`: a background task through the driver (its row says "Stopping…" until
    /// the answer), anything else by interrupting the turn.
    public func stopAgent(_ row: AgentRow) {
        guard let sessionId = agentsView.open?.sessionId else { return }
        switch row.stop {
        case .task(let taskId): stopBackgroundTask(taskId, sessionId: sessionId)
        case .interrupt: interrupt(sessionId: sessionId)
        case nil: return
        }
    }

    /// "Stop all?" answered yes: every running background task is stopped, and the turn is
    /// interrupted once when a subagent or the main agent can only stop that way.
    public func confirmStopAll() {
        guard let open = agentsView.open, open.confirmingStopAll else { return }
        agentsView.open?.confirmingStopAll = false
        let rows = agentRows(for: open.sessionId)
        for row in rows {
            if case .task(let taskId) = row.stop {
                stopBackgroundTask(taskId, sessionId: open.sessionId)
            }
        }
        if rows.contains(where: { $0.stop == .interrupt }) {
            interrupt(sessionId: open.sessionId)
        }
    }

    // MARK: Host answers

    /// Sessions changed: the background tasks each one lists are noted.
    func noteAgentTasks() {
        let next = agentsView.noting(sessions, now: clock())
        if next != agentsView {
            agentsView = next
        }
    }

    /// The host answered a stop of `sessionId`: done (`refusal` nil) or refused.
    func agentStopAnswered(in sessionId: String, refusal: String?) {
        agentsView = agentsView.stopAnswered(in: sessionId, refusal: refusal)
    }
}
