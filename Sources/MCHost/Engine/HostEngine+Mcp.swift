import Foundation
import MCProtocol

/// How a session is asked again for its servers after it handed out an MCP sign-in page.
struct McpSignInWatch: Sendable {
    let interval: Duration
    let looks: Int

    /// Every 3 s for 10 minutes: long enough to sign in, short enough to end on its own.
    static let standard = McpSignInWatch(interval: .seconds(3), looks: 200)
}

/// MCP servers (`HostFeature.mcpServers`): list, preview, confirm, and following a sign-in.
///
/// - Owner ruling: a server is added, edited or removed only through the agent's own CLI
///   (`McpCommandBuilder`), never by writing `~/.claude.json`, `.mcp.json` or
///   `~/.codex/config.toml`. Signing in is the session's own request (`mcpLogin`).
/// - A change runs only after `previewMcpChange` showed its exact commands, secrets masked,
///   and `confirmMcpChange` sent back the preview's token. From a laptop the confirmation
///   needs a proof for that preview (`PresenceStatement.mcpChange`, in `presenceStatement`).
/// - The project is resolved here: one the scan lists, matched exactly. The user's own
///   servers are read and written from the host's empty folder (`HostPaths.mcpDir`).
extension HostEngine {
    static let mcpAgentUnsupported = "This agent has no MCP servers Octopod can manage."
    static let mcpAgentMissing = "The agent's CLI was not found on the Studio."
    static let mcpFolderUnavailable = "The host's folder for MCP commands could not be made."

    func handleMcp(_ message: ClientMessage) async -> [ServerMessage] {
        switch message {
        case .listMcpServers(let agent, let projectPath): await listMcpServers(agent, projectPath)
        case .previewMcpChange(let agent, let projectPath, let change): await previewMcpChange(agent, projectPath, change)
        case .confirmMcpChange(let token, _): await confirmMcpChange(token)
        default: []
        }
    }

    // MARK: Requests

    func listMcpServers(_ agent: AgentKind, _ projectPath: String?) async -> [ServerMessage] {
        let cli: McpCli
        switch await mcpCli(agent, projectPath) {
        case .failure(let refusal): return [refusal.reply]
        case .success(let resolved): cli = resolved
        }
        switch await mcpConfig.list(cli) {
        case .failure:
            return [.mcpServers(McpServerList(agent: agent, projectPath: projectPath, servers: [], failure: McpConfigService.unreadableList))]
        case .success(let servers):
            let mine = projectPath == nil ? servers.filter { $0.scope == .user } : servers
            return [.mcpServers(McpServerList(agent: agent, projectPath: projectPath, servers: withLiveState(mine.map(\.entry), agent, projectPath)))]
        }
    }

    func previewMcpChange(_ agent: AgentKind, _ projectPath: String?, _ change: McpChange) async -> [ServerMessage] {
        if let problem = Self.mcpProblem(change, agent: agent) { return [.error(problem)] }
        switch await mcpCli(agent, projectPath) {
        case .failure(let refusal): return [refusal.reply]
        case .success(let cli): return [.mcpChangePreview(mcpConfig.preview(change, cli: cli, projectPath: projectPath))]
        }
    }

    /// The presence check already ran. Everything the preview was decided on is checked
    /// again here, at the point of action: the project, the agent's CLI and the change.
    func confirmMcpChange(_ token: UUID) async -> [ServerMessage] {
        guard let held = mcpConfig.redeem(token) else { return [.error(McpConfigService.expired)] }
        let (agent, projectPath) = (held.preview.agent, held.preview.projectPath)
        if let problem = Self.mcpProblem(held.change, agent: agent) { return [.error(problem)] }
        let cli: McpCli
        switch await mcpCli(agent, projectPath) {
        case .failure(let refusal): return [refusal.reply]
        case .success(let resolved): cli = resolved
        }
        let change: McpChange
        switch await keptValuesFilled(held.change, cli: cli) {
        case .failure(let missing):
            return [.mcpChangeResult(McpChangeResult(
                agent: agent, projectPath: projectPath, serverName: held.change.serverName, succeeded: false, message: missing.message))]
        case .success(let filled):
            change = filled
        }
        let outcome = await mcpConfig.apply(change, cli: cli)
        let result = McpChangeResult(
            agent: agent, projectPath: projectPath, serverName: change.serverName, succeeded: outcome.succeeded, message: outcome.message)
        return [.mcpChangeResult(result)] + (await listMcpServers(agent, projectPath))
    }

    /// The first problem with `change` for `agent`: an agent Octopod cannot manage, a name or
    /// scope the CLI would not take, or settings that fail `McpValidation`. An edit may keep
    /// values it does not carry.
    static func mcpProblem(_ change: McpChange, agent: AgentKind) -> String? {
        guard agent != .unknown else { return mcpAgentUnsupported }
        switch change {
        case .add(let spec):
            return McpValidation.problem(with: spec, agent: agent)
        case .remove(let name, let scope):
            return existingProblem(name, scope, agent)
        case .replace(let name, let scope, let spec):
            return existingProblem(name, scope, agent) ?? McpValidation.problem(with: spec, agent: agent, keeping: true)
        }
    }

    private static func existingProblem(_ name: String, _ scope: McpScope, _ agent: AgentKind) -> String? {
        guard McpValidation.isServerName(name, agent: agent) else { return McpValidation.nameProblem(agent) }
        return McpValidation.scopes(for: agent).contains(scope) ? nil : "Octopod can't change a server kept there."
    }

    /// An edit that keeps values: they are read from the server as its CLI shows it now, in
    /// the scope the edit names.
    private func keptValuesFilled(_ change: McpChange, cli: McpCli) async -> Result<McpChange, McpKeptValueMissing> {
        guard McpConfigService.keepsValues(change), case .replace(let name, let scope, _) = change else { return .success(change) }
        let current = await mcpConfig.details(name, cli)
        let sameScope = cli.agent == .codex || current?.scope == scope
        return McpConfigService.filled(change, from: sameScope ? current : nil)
    }

    // MARK: Where the CLI runs

    /// A refusal of an MCP request, as the reply that says it.
    struct McpRefusal: Error {
        let reply: ServerMessage
    }

    /// The agent's CLI for `projectPath` (one the scan lists), or for the user's own servers.
    func mcpCli(_ agent: AgentKind, _ projectPath: String?) async -> Result<McpCli, McpRefusal> {
        let executable: String?
        switch agent {
        case .claude: executable = config.claudePath
        case .codex:
            // Where the config names none, the one the agent inventory found, as a launch does.
            let found = await lifecycle?.inventory.probe(.codex)?.path
            executable = config.codexPath ?? found
        case .unknown: return .failure(McpRefusal(reply: .error(Self.mcpAgentUnsupported)))
        }
        guard let executable, executable.hasPrefix("/") else { return .failure(McpRefusal(reply: .error(Self.mcpAgentMissing))) }
        let directory: URL
        if let projectPath {
            guard scanProjects().contains(where: { $0.path == projectPath }) else {
                return .failure(McpRefusal(reply: .error(HostErrorText.unknownProject)))
            }
            directory = URL(fileURLWithPath: projectPath)
        } else {
            guard (try? HostPaths.secureDirectory(paths.mcpDir.path)) != nil else {
                return .failure(McpRefusal(reply: .error(Self.mcpFolderUnavailable)))
            }
            directory = paths.mcpDir
        }
        let environment = AgentEnvironment.scrubbed(agentEnvironment(), path: await cleanedSessionPath())
        return .success(McpCli(agent: agent, executable: URL(fileURLWithPath: executable), directory: directory, environment: environment))
    }

    // MARK: Live sessions

    /// The servers with what a live session of `agent` (in `projectPath`, or in any project
    /// for the user's own) last reported of each: its state and tools, and that session as the
    /// place to sign in. A session in a terminal is not asked.
    func withLiveState(_ servers: [McpServerEntry], _ agent: AgentKind, _ projectPath: String?) -> [McpServerEntry] {
        let live = ((try? store.sessions()) ?? [])
            .filter { $0.agent == agent && (projectPath == nil || $0.projectPath == projectPath) && Self.driveRefusal(for: $0) == nil }
            .sorted { $0.id < $1.id }
            .compactMap { session in compose.mcp[session.id].map { (session.id, $0) } }
        return servers.map { server in
            guard let (sessionId, reported) = live.first(where: { $0.1.contains { $0.name == server.name } }),
                  let info = reported.first(where: { $0.name == server.name })
            else { return server }
            return server.with(state: info.state, toolCount: info.toolCount, signInSession: sessionId)
        }
    }

    /// After a session handed out a sign-in page for one of its servers: its servers are
    /// asked for again every `mcpSignInWatch.interval`, until that server no longer needs a
    /// sign-in, the session is gone, or the looks run out. Each answer reaches every client in
    /// the session's catalog (`mcpArrived`).
    func watchMcpSignIn(_ server: String, in sessionId: String) {
        let watch = mcpSignInWatch
        Task { [weak self] in
            for _ in 0..<watch.looks {
                try? await Task.sleep(for: watch.interval)
                guard let self, let driver = await self.liveDriver(sessionId),
                      case .mcp(let servers)? = try? await driver.perform(.mcpList)
                else { return }
                if servers.first(where: { $0.name == server })?.state != .needsAuth { return }
            }
        }
    }
}
