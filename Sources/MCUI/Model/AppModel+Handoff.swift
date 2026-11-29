import Foundation
import MCProtocol

/// "Rewind files to here": asked first as a dry run; its preview waits for a yes.
public struct RewindRequest: Equatable, Sendable {
    public let sessionId: String
    /// The user message the files go back to, exactly as the host named it.
    public let itemId: String
    /// What the dry run said would change, sanitized; nil until it answers.
    public var preview: Preview?

    public struct Preview: Equatable, Sendable {
        public let files: [String]
        public let added: Int
        public let removed: Int
        /// Files beyond those listed.
        public let moreFiles: Int
    }

    static let maxFiles = 50

    static func preview(files: [String], added: Int, removed: Int) -> Preview {
        Preview(
            files: files.prefix(maxFiles).map { CardText.plain($0, maxLength: AppModel.Limits.detail) },
            added: max(0, added), removed: max(0, removed), moreFiles: max(0, files.count - maxFiles))
    }
}

/// The terminal hand-off (spec §6.9), the session's panels and its rewind and fork commands.
///
/// Every message here names the session by id and carries no agent text, so nothing the
/// agent wrote reaches a command line. The terminal itself is `TerminalPane`, which attaches
/// by the session's validated tmux name with an argument array.
extension AppModel {
    static let openInTerminalReason = "open this session in a terminal"
    static let forkedMessage = "Forked: the new conversation is in the Resume list."

    // MARK: Hand-off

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

    /// "Open in terminal" (⌘T, the More menu, a banner): an idle session goes at once; a
    /// working one first asks "Interrupt and open?" (`confirmOpenInTerminal`). Needs a live
    /// link: a hand-off is never queued.
    public func openInTerminal(sessionId: String) {
        guard connection == .connected, let session = liveSession(sessionId), session.drive != .terminal,
              session.agent != .unknown else { return }
        guard !Self.isWorking(session) else {
            pendingTerminalOpen = sessionId
            return
        }
        pendingTerminalOpen = nil
        sendOpenInTerminal(sessionId, interrupt: false)
    }

    /// The user's yes to "Interrupt and open?". Checked again now: the session must still be
    /// live, driven here, and the link up. It interrupts only if a turn still runs.
    public func confirmOpenInTerminal() {
        guard let id = pendingTerminalOpen else { return }
        pendingTerminalOpen = nil
        guard connection == .connected, let session = liveSession(id), session.drive != .terminal else { return }
        sendOpenInTerminal(id, interrupt: Self.isWorking(session))
    }

    public func cancelOpenInTerminal() {
        pendingTerminalOpen = nil
    }

    /// From a laptop the request is signed (one Touch ID); a declined prompt sends nothing.
    private func sendOpenInTerminal(_ sessionId: String, interrupt: Bool) {
        sendProven(.openInTerminal(sessionId: sessionId), reason: Self.openInTerminalReason) { proof in
            .openInTerminal(sessionId: sessionId, interrupt: interrupt, proof: proof)
        }
    }

    /// "Return to Octopod": the host closes the terminal and drives the conversation again.
    public func returnFromTerminal(sessionId: String) {
        guard connection == .connected, isInTerminal(sessionId) else { return }
        onSend(.returnFromTerminal(sessionId: sessionId))
    }

    /// ⌘T: opens the shown session in a terminal, or returns from it. While "Interrupt and
    /// open?" asks about this session, ⌘T again is the yes.
    func toggleTerminal() -> Bool {
        guard isShowingSession, let id = selectedSession?.id else { return false }
        if pendingTerminalOpen == id {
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
            agent: agents.inventory.first { $0.agent == session.agent }, now: clock())
    }

    // MARK: Panels

    /// Opens `panel` with what it last showed (never an empty panel waiting on the host) and
    /// asks the agent again. Offline, it shows the last content and asks nothing.
    public func open(_ panel: SessionPanel, sessionId: String) {
        guard liveSession(sessionId) != nil else { return }
        let asks = connection == .connected
        var known = panels
        // The MCP panel's first content is the catalog's list, which the host already sent.
        if panel == .mcp, known.state(.mcp, sessionId: sessionId).content == nil,
           let servers = catalog(for: sessionId)?.mcp {
            known = known.receiving(.servers(PanelServer.rows(servers)), for: .mcp, sessionId: sessionId)
        }
        panels = known.opening(panel, sessionId: sessionId, refreshing: asks)
        if asks {
            onSend(.runCommand(sessionId: sessionId, command: panel.runCommand))
        }
    }

    public func closePanel() {
        panels = panels.closing()
    }

    /// The MCP panel's "Sign in": Codex signs in through its protocol and shows the page;
    /// Claude can only sign in in a terminal, so that opens one.
    public func signInMcp(server: String, sessionId: String) {
        guard let session = liveSession(sessionId),
              panels.state(.mcp, sessionId: sessionId).content.map({ Self.lists(server, in: $0) }) == true
        else { return }
        switch session.agent {
        case .codex:
            guard connection == .connected else { return }
            onSend(.runCommand(sessionId: sessionId, command: .mcpLogin(server: server)))
        case .claude:
            closePanel()
            openInTerminal(sessionId: sessionId)
        case .unknown:
            return
        }
    }

    /// Only a server the panel lists, exactly as reported, is signed in to.
    private static func lists(_ server: String, in content: PanelContent) -> Bool {
        guard case .servers(let servers) = content else { return false }
        return servers.contains { $0.rawName == server && $0.state == .needsAuth }
    }

    // MARK: Background work, rewind and fork

    /// Background work's Stop on one task the session reports.
    public func stopBackgroundTask(_ taskId: String, sessionId: String) {
        guard connection == .connected,
              liveSession(sessionId)?.backgroundTasks?.contains(where: { $0.id == taskId }) == true else { return }
        onSend(.runCommand(sessionId: sessionId, command: .stopTask(id: taskId)))
    }

    /// "Rewind files to here": a dry run first; its preview asks for the real one.
    public func rewindFiles(to itemId: String, sessionId: String) {
        guard connection == .connected, liveSession(sessionId) != nil else { return }
        rewind = RewindRequest(sessionId: sessionId, itemId: itemId, preview: nil)
        onSend(.runCommand(sessionId: sessionId, command: .rewindFiles(itemId: itemId, dryRun: true)))
    }

    /// The yes to the preview: only once a preview arrived, for a session still live.
    public func confirmRewindFiles() {
        guard let request = rewind, request.preview != nil else { return }
        rewind = nil
        guard connection == .connected, liveSession(request.sessionId) != nil else { return }
        onSend(.runCommand(sessionId: request.sessionId, command: .rewindFiles(itemId: request.itemId, dryRun: false)))
    }

    public func cancelRewind() {
        rewind = nil
    }

    /// "Rewind conversation to here": the agent forgets everything after that message.
    public func rewindConversation(to itemId: String, sessionId: String) {
        guard connection == .connected, liveSession(sessionId) != nil else { return }
        onSend(.runCommand(sessionId: sessionId, command: .rewindConversation(itemId: itemId)))
    }

    /// "Fork from here": a new conversation that starts as this one did up to that message.
    public func fork(from itemId: String, sessionId: String) {
        guard connection == .connected, liveSession(sessionId) != nil else { return }
        onSend(.runCommand(sessionId: sessionId, command: .fork(itemId: itemId)))
    }

    // MARK: Host answers

    /// A `commandOutput` for a live session: into its panel, its rewind preview, or a toast.
    func applyCommandOutput(sessionId: String, command: SessionCommand.Name, output: CommandOutput) {
        guard liveSession(sessionId) != nil else { return }
        switch output {
        case .rewindPreview(let files, let added, let removed):
            guard command == .rewindFiles, rewind?.sessionId == sessionId, rewind?.preview == nil else { return }
            rewind?.preview = RewindRequest.preview(files: files, added: added, removed: removed)
        case .openURL(let url):
            guard command == .mcpLogin else { return }
            panels = panels.withSignInURL(CardText.plain(url, maxLength: AppModel.Limits.detail), sessionId: sessionId)
        case .forked:
            showToast(.info, Self.forkedMessage)
        case .done, .text, .table, .mcp, .unknown:
            guard let panel = SessionPanel(command: command), let content = PanelContent.of(output) else { return }
            panels = panels.receiving(content, for: panel, sessionId: sessionId)
        }
    }

    /// After the sessions change: what belonged to a session that went goes with it, a
    /// question about a session no longer driven here closes, and the composer gives up
    /// the keyboard when the shown session is in a terminal (the terminal has it).
    func reconcileHandoff() {
        let live = Set(sessions.map(\.id))
        let kept = panels.keeping(live.contains)
        if kept != panels {
            panels = kept
        }
        if let id = pendingTerminalOpen, !live.contains(id) || isInTerminal(id) {
            pendingTerminalOpen = nil
        }
        if let request = rewind, !live.contains(request.sessionId) {
            rewind = nil
        }
        if let id = selection.sessionId, isInTerminal(id), isComposerFocused {
            isComposerFocused = false
        }
    }

    /// The link dropped: no panel's answer is coming.
    func handoffLinkLost() {
        let next = panels.notRefreshing()
        if next != panels {
            panels = next
        }
    }
}
