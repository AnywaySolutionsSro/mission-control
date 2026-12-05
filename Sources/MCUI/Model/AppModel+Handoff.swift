import Foundation
import MCProtocol

/// The terminal hand-off (spec §6.9) and the session's banners.
///
/// Every message here names the session by id and carries no agent text, so nothing the
/// agent wrote reaches a command line. The terminal itself is `TerminalPane`, which attaches
/// by the session's validated tmux name with an argument array.
extension AppModel {
    static let openInTerminalReason = "open this session in a terminal"
    static let returnFromTerminalReason = "close this session's terminal and return to Octopod"
    /// The shortest time between "Interrupt and open?" appearing and its yes: a second press
    /// that was meant as one long press never interrupts.
    static let terminalConfirmDelay: TimeInterval = 0.3
    /// How long an open or a return, a panel's refresh or a dry run waits for its answer.
    static let commandAnswerWindow: TimeInterval = 15

    // MARK: Reading

    /// The live session `sessionId` as the host last described it.
    func liveSession(_ sessionId: String) -> SessionInfo? {
        sessions.first { $0.id == sessionId }
    }

    /// The session's conversation is in a terminal right now (`SessionInfo.drive`).
    public func isInTerminal(_ sessionId: String) -> Bool {
        liveSession(sessionId)?.drive == .terminal
    }

    /// A turn runs: opening in a terminal would interrupt it.
    static func isWorking(_ session: SessionInfo) -> Bool {
        session.status == .working || session.status == .waitingOnMe
    }

    /// The session whose "Interrupt and open in a terminal?" is showing.
    public var pendingTerminalOpen: String? {
        terminalAsk?.sessionId
    }

    /// An open or a return of `sessionId` is on its way: the buttons wait for it.
    public func isHandingOff(_ sessionId: String) -> Bool {
        terminalFlights[sessionId] != nil
    }

    /// A sheet covers the window (a panel, the review, New session, a sign-in, the MCP servers
    /// sheet, a Git panel or confirmation, the full table view): the session's menu chords do
    /// nothing.
    var hasOpenSheet: Bool {
        panels.open != nil || review != nil || isComposingSession || agents.login != nil || mcp.sheet != nil
            || git.sheet != nil || git.preview != nil || isTableViewOpen
    }

    /// The full table view opened or closed (`TableViewerHost`).
    func tableViewChanged(_ isOpen: Bool) {
        isTableViewOpen = isOpen
    }

    /// The session can be handed to a terminal now: live link, live session driven here by
    /// a known agent, nothing on its way.
    private func canOpenInTerminal(_ session: SessionInfo) -> Bool {
        connection == .connected && session.drive != .terminal && session.agent != .unknown
            && terminalFlights[session.id] == nil
    }

    // MARK: Open and return

    /// "Open in terminal" (⌘T, the More menu, a banner): an idle session goes at once; a
    /// working one first asks "Interrupt and open?" (`confirmOpenInTerminal`). A hand-off
    /// is never queued.
    public func openInTerminal(sessionId: String) {
        guard let session = liveSession(sessionId), canOpenInTerminal(session) else { return }
        guard !Self.isWorking(session) else {
            terminalAsk = TerminalAsk(sessionId: sessionId, askedAt: clock())
            return
        }
        terminalAsk = nil
        sendOpenInTerminal(sessionId, interrupt: false)
    }

    /// The user's yes to "Interrupt and open?". Ignored within `terminalConfirmDelay` of the
    /// question; after `endConfirmWindow` the question is gone. Checked again now: the
    /// session must still be live, driven here by a known agent, and the link up. It
    /// interrupts only if a turn still runs.
    public func confirmOpenInTerminal() {
        guard let ask = terminalAsk else { return }
        let age = clock().timeIntervalSince(ask.askedAt)
        guard age >= Self.terminalConfirmDelay else { return }
        terminalAsk = nil
        guard age < Self.endConfirmWindow, let session = liveSession(ask.sessionId), canOpenInTerminal(session)
        else { return }
        sendOpenInTerminal(ask.sessionId, interrupt: Self.isWorking(session))
    }

    public func cancelOpenInTerminal() {
        terminalAsk = nil
    }

    /// From a laptop the request is signed (one Touch ID), binding the interrupt. The open
    /// is on its way from the press, so a second press cannot start a second signature; a
    /// declined prompt sends nothing and ends it.
    private func sendOpenInTerminal(_ sessionId: String, interrupt: Bool) {
        noteFlight(sessionId, to: .terminal)
        let statement = PresenceStatement.openInTerminal(sessionId: sessionId, interrupt: interrupt)
        sendProven(statement, reason: Self.openInTerminalReason, declined: { [self] in
            terminalFlights[sessionId] = nil
        }) { [self] proof in
            noteFlight(sessionId, to: .terminal)
            return .openInTerminal(sessionId: sessionId, interrupt: interrupt, proof: proof)
        }
    }

    private func noteFlight(_ sessionId: String, to target: SessionDrive) {
        terminalFlights[sessionId] = HandoffFlight(target: target, sentAt: clock())
    }

    /// "Return to Octopod": the host closes the terminal and drives the conversation again.
    public func returnFromTerminal(sessionId: String) {
        guard connection == .connected, isInTerminal(sessionId), terminalFlights[sessionId] == nil else { return }
        noteFlight(sessionId, to: .structured)
        // Without a proof first: the host asks for one only while the terminal's agent runs.
        onSend(.returnFromTerminal(sessionId: sessionId))
    }

    /// The host answered a return with `presenceRequired`: the agent in the terminal still
    /// runs, and the return ends it. This Mac signs the return (one Touch ID) and sends it
    /// again; a declined prompt sends nothing and ends the return. False when no return of
    /// the session is on its way or this Mac has no key: then the refusal is only shown.
    func proveReturn(of sessionId: String) -> Bool {
        guard terminalFlights[sessionId]?.target == .structured, let signer = presenceSigner, signer.hasKey else { return false }
        sendProven(.returnFromTerminal(sessionId: sessionId), reason: Self.returnFromTerminalReason, declined: { [self] in
            terminalFlights[sessionId] = nil
        }) { [self] proof in
            noteFlight(sessionId, to: .structured)
            return .returnFromTerminal(sessionId: sessionId, proof: proof)
        }
        return true
    }

    /// ⌘T: opens the shown session in a terminal, or returns from it; nothing under a sheet.
    /// While "Interrupt and open?" asks about this session, ⌘T again is the yes; a stale
    /// question only asks again.
    func toggleTerminal() -> Bool {
        guard isShowingSession, let id = selectedSession?.id, !hasOpenSheet else { return false }
        if let ask = terminalAsk, ask.sessionId == id, clock().timeIntervalSince(ask.askedAt) < Self.endConfirmWindow {
            confirmOpenInTerminal()
        } else if isInTerminal(id) {
            returnFromTerminal(sessionId: id)
        } else {
            openInTerminal(sessionId: id)
        }
        return true
    }

    // MARK: Banners

    /// What the live session `sessionId` should show above its conversation.
    func banners(for sessionId: String) -> [SessionBanner] {
        guard let session = liveSession(sessionId) else { return [] }
        return SessionBanner.banners(
            for: session, lifecycle: agents.lifecycles[sessionId], catalog: catalog(for: sessionId), usage: usage,
            agent: agents.inventory.first { $0.agent == session.agent }, now: clock(), mcpOff: mcpOffNames(session.agent))
    }

    // MARK: Host events

    /// After the sessions change: what belonged to a session that went goes with it, an
    /// open or return the drive now shows lands, and a question about a session no longer
    /// driven here closes. The composer gives up the keyboard while the shown session is in
    /// a terminal, and takes it when the shown session comes back from one.
    func reconcileHandoff() {
        let live = Set(sessions.map(\.id))
        let kept = panels.keeping(live.contains)
        if kept != panels {
            panels = kept
        }
        let waiting = terminalFlights.filter { id, flight in
            liveSession(id).map { ($0.drive ?? .structured) != flight.target } ?? false
        }
        if waiting != terminalFlights {
            terminalFlights = waiting
        }
        if let id = pendingTerminalOpen, !live.contains(id) || isInTerminal(id) {
            terminalAsk = nil
        }
        if let request = rewind, !live.contains(request.sessionId) {
            rewind = nil
        }
        if owedDryRuns.keys.contains(where: { !live.contains($0) }) {
            owedDryRuns = owedDryRuns.filter { live.contains($0.key) }
        }
        dropStaleRewind()
        focusAfterHandoff(inTerminal: Set(sessions.filter { $0.drive == .terminal }.map(\.id)))
    }

    private func focusAfterHandoff(inTerminal: Set<String>) {
        defer { terminalSessions = inTerminal }
        guard let id = selection.sessionId else { return }
        if inTerminal.contains(id) {
            if isComposerFocused {
                isComposerFocused = false
            }
        } else if terminalSessions.contains(id), liveSession(id) != nil, isShowingSession, canWriteToSession {
            isComposerFocused = true
        }
    }

    /// The link dropped: no answer is coming to anything on its way.
    func handoffLinkLost() {
        if !terminalFlights.isEmpty {
            terminalFlights = [:]
        }
        owedDryRuns = [:]
        failCommands(askedBefore: nil, Self.offlineMessage)
    }

    /// The clock moved: a question or a request past its window ends.
    func expireCommands() {
        let now = clock()
        if let ask = terminalAsk, now.timeIntervalSince(ask.askedAt) >= Self.endConfirmWindow {
            terminalAsk = nil
        }
        let cutoff = now.addingTimeInterval(-Self.commandAnswerWindow)
        let waiting = terminalFlights.filter { $0.value.sentAt > cutoff }
        if waiting != terminalFlights {
            terminalFlights = waiting
        }
        failCommands(askedBefore: cutoff, Self.noAnswerMessage)
        let owedCutoff = now.addingTimeInterval(-Self.owedDryRunWindow)
        if owedDryRuns.values.contains(where: { $0 <= owedCutoff }) {
            owedDryRuns = owedDryRuns.filter { $0.value > owedCutoff }
        }
    }
}
