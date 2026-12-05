import Foundation
import MCProtocol

/// What one live agent of a session was asked about the servers turned off in Octopod: in
/// which launch (`SessionRegistry` generation), whether its servers were asked for, and the
/// servers already turned off in it. A new launch starts afresh.
struct McpOffAsked: Equatable {
    let generation: Int
    var listed = false
    /// How many times asking for the servers failed in this launch: one failure allows one
    /// more ask, on the next catalog.
    var listFailures = 0
    var sent: Set<String> = []
}

/// "Use in Octopod" (`HostFeature.mcpUseInOctopod`): MCP servers the owner turned off for
/// Octopod's sessions, including ones Octopod cannot remove (claude.ai connectors, plug-ins,
/// managed servers).
///
/// - The set is kept per agent in Octopod's own config (`HostConfig.mcpOff`), never in the
///   agent's files. Only Claude has a per-session switch (`McpServersOff.supports`).
/// - Each Claude session turns them off itself: once its agent lists its servers (the
///   `system/init` or an `mcp_status` answer), the engine sends `mcp_toggle` with
///   `enabled: false` for each turned-off server it lists that is not off yet, once per
///   launch. Right after a launch's first catalog the engine asks for the list
///   (`mcp_status`), so this happens before the first turn where the agent allows it.
/// - A change applies to running sessions at once: each lists of the named servers is
///   toggled off, or back on.
/// - Nothing is sent while a session's events are a replay, or to a session in a terminal.
extension HostEngine {
    static let mcpOffAgentUnsupported = "Only Claude's servers can be turned off in Octopod. Turn a Codex server off in Codex."
    static let mcpOffBadNames = "Those server names can't be kept."
    static let mcpOffFull = "Octopod keeps at most \(McpServersOff.maxNames) servers turned off per agent."

    /// The servers of `agent` turned off in Octopod, as clients get them.
    func mcpServersOff(_ agent: AgentKind) -> McpServersOff {
        McpServersOff(agent: agent, names: Array(config.mcpServersOff(agent)))
    }

    /// What a client gets after its snapshot: the set, when there is one. A client forgets
    /// its sets at each snapshot.
    func mcpOffGreeting() -> [ServerMessage] {
        let off = mcpServersOff(.claude)
        return off.names.isEmpty ? [] : [.mcpServersOff(off)]
    }

    /// `setMcpServersOff`; the presence check already ran. The new set is written to the
    /// config file, announced to every client, and applied to every running session.
    func setMcpServersOff(_ agent: AgentKind, _ names: [String], off: Bool) -> [ServerMessage] {
        guard McpServersOff.supports(agent) else { return [.error(Self.mcpOffAgentUnsupported)] }
        guard (1...McpServersOff.maxNames).contains(names.count), names.allSatisfy(McpServersOff.isName) else {
            return [.error(Self.mcpOffBadNames)]
        }
        let named = Set(names)
        let before = config.mcpServersOff(agent)
        let after = off ? before.union(named) : before.subtracting(named)
        guard after.count <= McpServersOff.maxNames else { return [.error(Self.mcpOffFull)] }
        if after != before {
            if let problem = writeMcpOff(after, for: agent) { return [.error(problem)] }
            useMcpOff(after, for: agent)
            log("host: \(named.count) MCP server(s) of \(agent.rawValue) turned \(off ? "off" : "on") in Octopod")
        }
        // Back on: only what was in the set; a name that was not off sends nothing.
        toggleRunning(agent, off ? named : before.intersection(named), enabled: !off)
        let message = ServerMessage.mcpServersOff(mcpServersOff(agent))
        broadcast(message)
        return [message]
    }

    /// Writes the set into the config file as it is now; why it could not (logged), or nil.
    private func writeMcpOff(_ names: Set<String>, for agent: AgentKind) -> String? {
        do {
            let current = try HostConfig.load(from: paths.config).settingMcpOff(names, for: agent)
            try current.validate()
            try current.save(to: paths.config)
            return nil
        } catch {
            log("host: saving the MCP servers turned off in Octopod failed: \(error)")
            return Self.saveProblem(error)
        }
    }

    // MARK: Sessions

    /// After a session's catalog: a launch whose servers were not asked for yet is asked once
    /// (`mcp_status`), when any server of its agent is turned off. The answer comes back as an
    /// `mcp` event (`turnOffListed`).
    func askForMcpOff(_ session: SessionInfo) {
        guard !config.mcpServersOff(session.agent).isEmpty, let (driver, generation) = mcpOffDriver(session) else { return }
        var asked = askedMcpOff(session.id, generation)
        guard !asked.listed else { return }
        asked.listed = true
        compose.mcpOff[session.id] = asked
        let sessionId = session.id
        Task { [weak self] in
            do {
                _ = try await driver.perform(.mcpList)
            } catch {
                await self?.mcpListFailed(sessionId, generation)
            }
        }
    }

    /// Asking a launch for its servers failed: logged, and the next catalog of the same launch
    /// asks once more. A second failure is final for that launch (its `system/init` list still
    /// turns the servers off).
    private func mcpListFailed(_ sessionId: String, _ generation: Int) {
        log("host: asking a session for its MCP servers failed")
        // The same launch only: a session gone or launched again starts afresh.
        if var asked = compose.mcpOff[sessionId], asked.generation == generation {
            asked.listFailures += 1
            asked.listed = asked.listFailures > 1
            compose.mcpOff[sessionId] = asked
        }
    }

    /// The session's agent listed `servers`: each turned-off one that is not off yet, and
    /// that this launch was not asked to turn off before, is turned off now.
    func turnOffListed(_ servers: [McpServerInfo], of session: SessionInfo) {
        guard let (driver, generation) = mcpOffDriver(session) else { return }
        let off = config.mcpServersOff(session.agent)
        var asked = askedMcpOff(session.id, generation)
        let due = servers.filter { off.contains($0.name) && $0.state != .disabled && !asked.sent.contains($0.name) }.map(\.name)
        guard !due.isEmpty else { return }
        asked.sent.formUnion(due)
        compose.mcpOff[session.id] = asked
        Task { await Self.toggle(due, enabled: false, on: driver, log: log) }
    }

    /// Turns `names` off in every running session of `agent` that lists them on, or back on
    /// where this launch was turned off by Octopod (`McpOffAsked.sent`): a server the user or
    /// Claude turned off is never turned on here.
    private func toggleRunning(_ agent: AgentKind, _ names: Set<String>, enabled: Bool) {
        for session in storedSessions(of: agent).sorted(by: { $0.id < $1.id }) {
            guard let (driver, generation) = mcpOffDriver(session) else { continue }
            var asked = askedMcpOff(session.id, generation)
            let servers = (compose.mcp[session.id] ?? []).filter { names.contains($0.name) }
            // On: only what Octopod turned off in this launch. Off: never one already off.
            let listed = enabled
                ? servers.map(\.name).filter(asked.sent.contains)
                : servers.filter { $0.state != .disabled && !asked.sent.contains($0.name) }.map(\.name)
            guard !listed.isEmpty else { continue }
            if enabled { asked.sent.subtract(listed) } else { asked.sent.formUnion(listed) }
            compose.mcpOff[session.id] = asked
            Task { await Self.toggle(listed, enabled: enabled, on: driver, log: log) }
        }
    }

    /// The live agent of `session` and its launch, when the engine may switch its servers:
    /// a Claude session driven here, not replaying, with a server of its agent turned off or
    /// being turned back on.
    private func mcpOffDriver(_ session: SessionInfo) -> (any AgentSession, Int)? {
        guard McpServersOff.supports(session.agent), Self.driveRefusal(for: session) == nil,
              !drive.gate.suppressesSideEffects(session.id),
              let driver = liveDriver(session.id), let generation = registry.generation(of: session.id)
        else { return nil }
        return (driver, generation)
    }

    private func askedMcpOff(_ sessionId: String, _ generation: Int) -> McpOffAsked {
        guard let asked = compose.mcpOff[sessionId], asked.generation == generation else { return McpOffAsked(generation: generation) }
        return asked
    }

    /// One `mcp_toggle` per server, in order, then the servers again, so the session's catalog
    /// shows them off. A toggle the agent refuses is logged by its count only; it is not tried
    /// again in this launch.
    private static func toggle(_ names: [String], enabled: Bool, on driver: any AgentSession, log: @Sendable (String) -> Void) async {
        var failed = 0
        for name in names {
            do {
                _ = try await driver.perform(.mcpToggle(server: name, enabled: enabled))
            } catch {
                failed += 1
            }
        }
        if failed > 0 { log("host: the agent refused to turn \(failed) MCP server(s) \(enabled ? "on" : "off")") }
        _ = try? await driver.perform(.mcpList)
    }
}
