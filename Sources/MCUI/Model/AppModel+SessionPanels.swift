import Foundation
import MCProtocol

/// The session's panels (spec §8): each opens on what it last showed and asks the agent
/// again; the answers (`commandOutput`) land here, sanitized and bounded. Also the MCP
/// sign-in and the feedback for the one-shot commands.
extension AppModel {
    static let noAnswerMessage = "No answer from the agent."
    static let offlineMessage = "The connection dropped before the agent answered."
    static let forkedMessage = "Forked: the new conversation is in the Resume list."
    static let stoppedMessage = "Stopped the background task."
    static let filesRewoundMessage = "Files rewound to that message."
    static let conversationRewoundMessage = "Conversation rewound to that message."

    /// What a panel, sign-in page or dry run says when the host's error ended it; the
    /// host's own text is in the toast.
    static let hostErrorMessage = "The host reported an error."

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
            known = known.receiving(.servers(PanelServer.rows(servers)), for: .mcp, sessionId: sessionId, at: nil)
        }
        panels = known.opening(panel, sessionId: sessionId, requestedAt: asks ? clock() : nil)
        if asks {
            sendCommand(panel.runCommand, sessionId: sessionId)
        }
    }

    public func closePanel() {
        panels = panels.closing()
    }

    // MARK: MCP sign-in

    /// The MCP panel's "Sign in": the agent opens the server's page through its protocol, and
    /// this Mac opens it in the browser. A Studio too old to sign Claude in (without
    /// `HostFeature.mcpServers`) leaves Claude its own terminal.
    public func signInMcp(server: String, sessionId: String) {
        guard let session = liveSession(sessionId), needsSignIn(server, sessionId: sessionId) else { return }
        switch session.agent {
        case .claude where !hostFeatures.contains(.mcpServers):
            closePanel()
            openInTerminal(sessionId: sessionId)
        case .codex, .claude:
            guard connection == .connected else { return }
            startMcpSignIn(server, sessionId: sessionId)
        case .unknown:
            return
        }
    }

    /// The inspector's "Sign in": the MCP panel opens (from the catalog's list, if it never
    /// showed) so the sign-in page is visible, and the sign-in starts there. Nothing for a
    /// server turned off in Octopod.
    public func signInMcpFromInspector(server: String, sessionId: String) {
        guard let session = liveSession(sessionId), !mcpOffNames(session.agent).contains(server) else { return }
        open(.mcp, sessionId: sessionId)
        signInMcp(server: server, sessionId: sessionId)
    }

    /// What the panel's Sign in says for `agent` with this Studio.
    public func mcpSignInTitle(for agent: AgentKind) -> String {
        agent == .claude && !hostFeatures.contains(.mcpServers) ? "Sign in in terminal" : "Sign in"
    }

    /// The sign-in this client asked for in `sessionId`, while its server still needs one.
    public func mcpSignIn(sessionId: String) -> McpSignIn? {
        guard let signIn = panels.signIn(sessionId: sessionId), needsSignIn(signIn.server, sessionId: sessionId)
        else { return nil }
        return signIn
    }

    /// Only a server the MCP panel lists in `needsAuth`, by its exact name.
    private func needsSignIn(_ server: String, sessionId: String) -> Bool {
        guard case .servers(let servers) = panels.state(.mcp, sessionId: sessionId).content else { return false }
        return servers.contains { $0.name == server && $0.state == .needsAuth }
    }

    // MARK: Host answers

    /// A `commandOutput` for a live session: into its panel, its rewind, its sign-in, or a
    /// toast; anything else (an export's link, a review's text) as a card above the composer
    /// (`showCommandCard`). A rewind preview is only ever the rewind's.
    func applyCommandOutput(sessionId: String, command: SessionCommand.Name, output: CommandOutput, requestId: UUID? = nil) {
        guard liveSession(sessionId) != nil else { return }
        guard !applyOwnedOutput(sessionId: sessionId, command: command, output: output, requestId: requestId) else { return }
        showCommandCard(sessionId: sessionId, command: command, output: output)
    }

    /// True when a panel, the rewind, the MCP sign-in or a toast took the output.
    private func applyOwnedOutput(
        sessionId: String, command: SessionCommand.Name, output: CommandOutput, requestId: UUID?
    ) -> Bool {
        switch output {
        case .rewindPreview(let files, let added, let removed):
            if command == .rewindFiles {
                applyRewindPreview(
                    sessionId: sessionId, RewindRequest.preview(files: files, added: added, removed: removed), requestId: requestId)
            }
            return true
        case .openURL(let url):
            return takeSignInPage(McpSignIn.codexPage(url), sessionId: sessionId, command: command)
        case .signInPage(let url, let callbackPort):
            return takeSignInPage(McpSignIn.claudePage(url, callbackPort: callbackPort), sessionId: sessionId, command: command)
        case .forked:
            guard command == .fork else { return false }
            showToast(.info, Self.forkedMessage)
            return true
        case .done:
            if command == .stopTask {
                agentStopAnswered(in: sessionId, requestId: requestId, refusal: nil)
            }
            if let message = Self.doneMessage(command) {
                showToast(.info, message)
                return true
            }
            return applyPanelOutput(sessionId: sessionId, command: command, output: output)
        case .text, .table, .mcp, .unknown:
            return applyPanelOutput(sessionId: sessionId, command: command, output: output)
        }
    }

    /// The page of the sign-in this client asked for, kept once. It is shown, never opened
    /// by itself: the user opens it (`openMcpPage`).
    private func takeSignInPage(_ found: (page: McpSignIn.Page, forward: Int?), sessionId: String, command: SessionCommand.Name) -> Bool {
        guard command == .mcpLogin, let pending = panels.signIn(sessionId: sessionId), pending.page == .waiting else { return false }
        panels = panels.with(signIn: pending.with(page: found.page, forward: found.forward), sessionId: sessionId)
        return true
    }

    private func applyPanelOutput(sessionId: String, command: SessionCommand.Name, output: CommandOutput) -> Bool {
        guard let panel = SessionPanel(command: command), let content = PanelContent.of(output) else { return false }
        var next = panels.receiving(content, for: panel, sessionId: sessionId, at: clock())
        // A fresh server list ends the sign-in it was asked for: the panel shows the state now.
        if panel == .mcp {
            next = next.with(signIn: nil, sessionId: sessionId)
        }
        panels = next
        return true
    }

    /// What a one-shot command's `done` says.
    static func doneMessage(_ command: SessionCommand.Name) -> String? {
        switch command {
        case .stopTask: stoppedMessage
        case .rewindFiles: filesRewoundMessage
        case .rewindConversation: conversationRewoundMessage
        default: nil
        }
    }

    /// An older host's error, which names no command: whatever waits for an answer stops
    /// waiting and says so. An open or return on its way may be pressed again. A dry run
    /// still owed stays owed: the error may be another request's.
    func commandsFailed() {
        if !terminalFlights.isEmpty {
            terminalFlights = [:]
        }
        failCommands(askedBefore: nil, Self.hostErrorMessage)
    }

    /// The host's structured error for a session command (`runCommand`, `openInTerminal`,
    /// `returnFromTerminal`): only what waits on that session's request stops waiting. A
    /// `runCommand` error ends the refresh, sign-in or dry run of the command it names.
    func commandsFailed(_ subject: HostErrorSubject) {
        guard let sessionId = subject.sessionId else { return }
        if subject.answers(RequestName.openInTerminal, RequestName.returnFromTerminal),
           terminalFlights[sessionId] != nil {
            terminalFlights[sessionId] = nil
        }
        guard subject.answers(RequestName.runCommand) else { return }
        let command = subject.itemId.flatMap(SessionCommand.Name.init(rawValue:))
        let next = panels.failing(sessionId: sessionId, command: command, Self.hostErrorMessage)
        if next != panels {
            panels = next
        }
        if command == nil || command == .rewindFiles || command == .rewindConversation {
            failRewind(of: sessionId, Self.hostErrorMessage)
        }
    }

    /// Every panel refresh, sign-in page, dry run and background-task stop asked before
    /// `cutoff` (all, when nil) ends with `message`.
    func failCommands(askedBefore cutoff: Date?, _ message: String) {
        let next = panels.failingRefreshes(before: cutoff, message).failingSignIns(before: cutoff, message)
        if next != panels {
            panels = next
        }
        failRewind(askedBefore: cutoff, message)
        // A stop never answered is refused, so its row can be stopped again.
        let stops = agentsView.stopsFailed(message, sentBefore: cutoff)
        if stops != agentsView {
            agentsView = stops
        }
    }
}
