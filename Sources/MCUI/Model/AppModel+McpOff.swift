import Foundation
import MCProtocol

/// "Use in Octopod": the sheet's switch per server, the banner's **Don't ask for these** with
/// Undo, and the claude.ai link for a connector. A change goes to the host only with a
/// Studio that announces `HostFeature.mcpUseInOctopod`, signed from a laptop
/// (`PresenceStatement.mcpUse`).
extension AppModel {
    static let mcpOffReason = "change which MCP servers Octopod's sessions use"

    /// Whether servers of `agent` can be turned off in Octopod now: connected, to a Studio
    /// that keeps them, for an agent with a per-session switch (Claude).
    public func canTurnOffMcp(_ agent: AgentKind) -> Bool {
        connection == .connected && hostFeatures.contains(.mcpUseInOctopod) && McpServersOff.supports(agent)
    }

    /// The servers of `agent` that count as off in Octopod here; none with a Studio without them.
    public func mcpOffNames(_ agent: AgentKind) -> Set<String> {
        hostFeatures.contains(.mcpUseInOctopod) ? mcpOff.offNames(agent) : []
    }

    /// The sheet's switch: `name` of `agent` used in Octopod (`use`) or turned off. Shown at
    /// once, sent after Touch ID from a laptop; a declined prompt changes nothing.
    public func setMcpServer(_ name: String, use: Bool, agent: AgentKind) {
        guard canTurnOffMcp(agent), McpServersOff.isName(name) else { return }
        prove(.mcpUse(agent: agent, names: [name], off: !use), reason: Self.mcpOffReason) { [weak self] proof in
            guard let self, canTurnOffMcp(agent) else { return }
            mcpOff.ask(name, agent: agent, off: !use)
            onSend(.setMcpServersOff(agent: agent, names: [name], off: !use, proof: proof))
        }
    }

    /// The sheet's key: the selected server's switch flipped.
    func toggleSelectedMcpUse() {
        guard let sheet = mcp.sheet, let server = mcp.selectedServer else { return }
        setMcpServer(server.name, use: mcpOff.isOff(server.name, agent: sheet.agent), agent: sheet.agent)
    }

    /// The banner's **Don't ask for these**: every server of the session that needs a sign-in
    /// is turned off in Octopod in one step. After Touch ID they leave the banner at once and
    /// are sent when the Undo toast goes; Undo brings them back and sends nothing.
    public func dontAskForMcp(sessionId: String) {
        guard let session = liveSession(sessionId), canTurnOffMcp(session.agent), !mcpOff.asking else { return }
        let names = Self.signInServers(catalog(for: sessionId), off: mcpOffNames(session.agent))
        guard !names.isEmpty else { return }
        let agent = session.agent
        // One prompt at a time: a second click while Touch ID asks is ignored.
        mcpOff.asking = true
        prove(.mcpUse(agent: agent, names: names, off: true), reason: Self.mcpOffReason, declined: { [weak self] in
            self?.mcpOff.asking = false
        }) { [weak self] proof in
            self?.mcpOff.asking = false
            self?.holdMcpOff(names, agent: agent, proof: proof)
        }
    }

    /// After Touch ID: off here, held behind the Undo toast.
    func holdMcpOff(_ names: [String], agent: AgentKind, proof: PresenceProof?) {
        let held = Set(names)
        mcpOff.hold(held, agent: agent)
        showUndoToast(
            Self.turnedOffMessage(names),
            commit: { [weak self] in self?.sendMcpOff(names, agent: agent, proof: proof) },
            undo: { [weak self] in self?.mcpOff.release(held, agent: agent) })
    }

    /// The toast went: sent now, or back in the banner when the Studio is out of reach.
    func sendMcpOff(_ names: [String], agent: AgentKind, proof: PresenceProof?) {
        defer { mcpOff.release(Set(names), agent: agent) }
        guard canTurnOffMcp(agent) else {
            showToast(.error, Self.mcpOffline)
            return
        }
        names.forEach { mcpOff.ask($0, agent: agent, off: true) }
        onSend(.setMcpServersOff(agent: agent, names: names, off: true, proof: proof))
    }

    /// The open sheet says why a change was refused, on the tab of the agent it was for
    /// (`HostErrorSubject.itemId` is the agent).
    func mcpOffFailed(_ subject: HostErrorSubject, _ message: String) {
        if let agent = subject.itemId.flatMap(AgentKind.init(rawValue:)), agent != .unknown { mcp.show(agent: agent) }
        mcp.failed(RequestName.setMcpServersOff, message)
    }

    /// The servers of `catalog` that need a sign-in and are not off in Octopod, each once.
    static func signInServers(_ catalog: SessionCatalog?, off: Set<String>) -> [String] {
        var seen: Set<String> = []
        return (catalog?.mcp ?? []).filter { $0.state == .needsAuth && !off.contains($0.name) && McpServersOff.isName($0.name) }
            .map(\.name).filter { seen.insert($0).inserted }.prefix(McpServersOff.maxNames).map { $0 }
    }

    static func turnedOffMessage(_ names: [String]) -> String {
        guard names.count == 1, let name = names.first else { return "Turned off \(names.count) MCP servers in Octopod" }
        return "Turned off " + CardText.plain(name, maxLength: Limits.name) + " in Octopod"
    }

    /// The claude.ai link of a connector's hint: opens the owner's browser, on click only.
    public func openConnectorSettings() {
        ports.opener.open(McpServersOff.connectorSettings)
    }
}
