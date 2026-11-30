import Foundation
import MCProtocol

/// MCP servers: the sheet a project page, Settings and a session's MCP panel open, signing a
/// server in through a live session, and opening its page in this Mac's browser.
extension AppModel {
    static let mcpRequests: Set<String> = [RequestName.listMcpServers, RequestName.previewMcpChange, RequestName.confirmMcpChange]
    static let mcpOffline = "Connect to the Studio first."
    static let mcpOldHost = "The Studio’s Octopod is too old to manage MCP servers. Update it."

    func wireMcp() {
        mcp.send = { [weak self] in self?.onSend($0) }
        mcp.sendProven = { [weak self] statement, reason, declined, make in
            self?.sendProven(statement, reason: reason, declined: declined, make)
        }
    }

    // MARK: The sheet

    /// Why the MCP servers sheet can't be used now, or nil when it can.
    public var mcpServersUnavailable: String? {
        guard connection == .connected else { return Self.mcpOffline }
        return hostFeatures.contains(.mcpServers) ? nil : Self.mcpOldHost
    }

    /// Opens the MCP servers of `projectPath` (nil: the user's own) for `agent`, or says why
    /// it can't.
    public func openMcpServers(projectPath: String?, agent: AgentKind = .claude) {
        if let reason = mcpServersUnavailable {
            showToast(.error, reason)
            return
        }
        closePanel()
        mcp.open(McpSheet(agent: agent == .unknown ? .claude : agent, projectPath: projectPath))
    }

    /// The session panel's "Manage servers…": the session's project, for its agent.
    public func openMcpServers(forSession sessionId: String) {
        guard let session = liveSession(sessionId) else { return }
        openMcpServers(projectPath: session.projectPath, agent: session.agent)
    }

    /// A server's state as the sheet shows it: what its session last reported, when it has
    /// one, else what the host listed.
    public func mcpState(of server: McpServerEntry) -> McpServerInfo.State {
        guard let sessionId = server.signInSession,
              let live = catalog(for: sessionId)?.mcp.first(where: { $0.name == server.name })
        else { return server.state }
        return live.state
    }

    /// A key on the sheet's list (`ShortcutCatalog.mcp`). The form and the confirmation keep
    /// their keys on their buttons. True when it was the sheet's.
    public func mcpKey(_ input: KeyInput) -> Bool {
        guard let sheet = mcp.sheet, case .list = mcp.phase, let intent = AssistantKeys.intent(for: input, in: .mcpServers)
        else { return false }
        let server = mcp.selectedServer
        switch intent {
        case .moveNext: mcp.move(by: 1)
        case .movePrevious: mcp.move(by: -1)
        case .addMcpServer: mcp.beginAdd()
        case .editMcpServer: server.map(mcp.beginEdit)
        case .removeMcpServer: server.map(mcp.remove)
        case .signInMcpServer: server.map(signInMcpServer)
        case .refreshMcpServers: mcp.refresh()
        case .switchMcpAgent: mcp.show(agent: sheet.agent == .claude ? .codex : .claude)
        case .cancel: mcp.cancel()
        default: return false
        }
        return true
    }

    // MARK: Sign-in

    /// The sheet's Sign in: the server's session asks its agent for the page, which then
    /// opens in this Mac's browser. Only for a server that needs a sign-in now.
    public func signInMcpServer(_ server: McpServerEntry) {
        guard connection == .connected, let sessionId = server.signInSession, liveSession(sessionId) != nil,
              mcpState(of: server) == .needsAuth
        else { return }
        startMcpSignIn(server.name, sessionId: sessionId)
    }

    /// The sign-in of `server` its session holds, if this client asked for one.
    public func mcpSignIn(for server: McpServerEntry) -> McpSignIn? {
        guard let sessionId = server.signInSession, let signIn = panels.signIn(sessionId: sessionId), signIn.server == server.name
        else { return nil }
        return signIn
    }

    func startMcpSignIn(_ server: String, sessionId: String) {
        panels = panels.with(signIn: McpSignIn(server: server, page: .waiting, sentAt: clock()), sessionId: sessionId)
        sendCommand(.mcpLogin(server: server), sessionId: sessionId)
    }

    /// "Open again" for a page that came.
    public func reopenMcpPage(sessionId: String) {
        guard let signIn = panels.signIn(sessionId: sessionId), case .page(_, let url) = signIn.page else { return }
        openMcpPage(url, sessionId: sessionId)
    }

    /// Opens the page that came for `sessionId`'s sign-in in this Mac's browser, its callback
    /// forwarded first on a laptop, and notes how that went.
    func openMcpPage(_ url: String, sessionId: String) {
        guard let link = URL(string: url), let asked = panels.signIn(sessionId: sessionId) else { return }
        panels = panels.with(signIn: asked.with(opening: .opening), sessionId: sessionId)
        let opens = Task { await signIn.openMcpPage(link, sessionId: sessionId) }
        Task {
            let opened = await opens.value
            // The sign-in may have ended or started again meanwhile.
            guard let current = panels.signIn(sessionId: sessionId), current.server == asked.server, current.sentAt == asked.sentAt
            else { return }
            panels = panels.with(signIn: current.with(opening: opened), sessionId: sessionId)
        }
    }

    // MARK: Catalog

    /// A session's MCP panel follows the servers its newest catalog lists, so a sign-in that
    /// ends shows without a refresh.
    func followCatalogServers(_ catalog: SessionCatalog) {
        guard case .servers(let shown) = panels.state(.mcp, sessionId: catalog.sessionId).content else { return }
        let fresh = PanelServer.rows(catalog.mcp)
        guard fresh != shown else { return }
        panels = panels.receiving(.servers(fresh), for: .mcp, sessionId: catalog.sessionId, at: clock())
    }
}
