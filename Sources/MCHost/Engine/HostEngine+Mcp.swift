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
    static let mcpUnreadableServer = "The server could not be read just now. Read the list again, then try again."
    static let mcpCutServer = "Octopod can't write this server back as it is: part of it was too long or unusual to read. Change it in a terminal."
    /// How long a list is answered from what was read last, unless a change forces a new one.
    static let mcpListFresh: TimeInterval = 30

    // MARK: Requests

    /// The servers, read at most once per `mcpListFresh` for one agent and project: a second
    /// ask while one read runs waits for it. `force` (after a change) always reads again.
    func listMcpServers(_ agent: AgentKind, _ projectPath: String?, force: Bool = false) async -> [ServerMessage] {
        let cli: McpCli
        switch await mcpCli(agent, projectPath) {
        case .failure(let refusal): return [refusal.reply]
        case .success(let resolved): cli = resolved
        }
        switch await cachedList(cli, key: agent.rawValue + "|" + (projectPath ?? ""), force: force) {
        case .failure:
            return [.mcpServers(McpServerList(agent: agent, projectPath: projectPath, servers: [], failure: McpConfigService.unreadableList))]
        case .success(let servers):
            let mine = projectPath == nil ? servers.filter { $0.scope == .user } : servers
            return [.mcpServers(McpServerList(agent: agent, projectPath: projectPath, servers: withLiveState(mine, agent, projectPath)))]
        }
    }

    /// What is kept are the entries a client gets (names only, issues masked), never the
    /// values a read saw: those are dropped as soon as the read ends.
    private func cachedList(_ cli: McpCli, key: String, force: Bool) async -> Result<[McpServerEntry], McpListFailure> {
        if !force, let kept = mcpLists.read[key], clock().timeIntervalSince(kept.at) < Self.mcpListFresh { return .success(kept.servers) }
        if !force, let running = mcpLists.running[key] { return await running.value }
        let service = mcpConfig
        let reading = Task { await service.list(cli).map { $0.map(\.entry) } }
        mcpLists.running[key] = reading
        let result = await reading.value
        if mcpLists.running[key] == reading { mcpLists.running[key] = nil }
        if case .success(let servers) = result { mcpLists.read[key] = (clock(), servers) }
        return result
    }

    func previewMcpChange(_ agent: AgentKind, _ projectPath: String?, _ change: McpChange) async -> [ServerMessage] {
        if let problem = Self.mcpProblem(change, agent: agent, userOnly: projectPath == nil) { return [.error(problem)] }
        switch await mcpCli(agent, projectPath) {
        case .failure(let refusal): return [refusal.reply]
        case .success(let cli): return [.mcpChangePreview(mcpConfig.preview(change, cli: cli, projectPath: projectPath))]
        }
    }

    /// The presence check already ran. The token is taken at once; the change then waits for
    /// every earlier change of its agent (`McpConfigService.serialized`), and everything it
    /// was decided on is checked again at the point of action: the project, the agent's CLI,
    /// the change, and for an edit the server as its CLI shows it now.
    func confirmMcpChange(_ token: UUID) async -> [ServerMessage] {
        guard let held = mcpConfig.redeem(token) else { return [.error(McpConfigService.expired)] }
        return await mcpConfig.serialized(held.preview.agent) { await self.runConfirmed(held) }
    }

    private func runConfirmed(_ held: PendingMcpChange) async -> [ServerMessage] {
        let (agent, projectPath) = (held.preview.agent, held.preview.projectPath)
        if let problem = Self.mcpProblem(held.change, agent: agent, userOnly: projectPath == nil) { return [.error(problem)] }
        let cli: McpCli
        switch await mcpCli(agent, projectPath) {
        case .failure(let refusal): return [refusal.reply]
        case .success(let resolved): cli = resolved
        }
        let original = await currentServer(held.change, cli: cli)
        let change: McpChange
        switch Self.editable(held.change, original: original) {
        case .failure(let refusal):
            return [.mcpChangeResult(McpChangeResult(
                agent: agent, projectPath: projectPath, serverName: held.change.serverName, succeeded: false, message: refusal.message))]
        case .success(let filled):
            change = filled
        }
        let outcome = await mcpConfig.apply(change, original: original, cli: cli)
        let result = McpChangeResult(
            agent: agent, projectPath: projectPath, serverName: change.serverName, succeeded: outcome.succeeded, message: outcome.message)
        return [.mcpChangeResult(result)] + (await listMcpServers(agent, projectPath, force: true))
    }

    /// Forgets a preview the user cancelled. Nothing is answered.
    func discardMcpChange(_ token: UUID) -> [ServerMessage] {
        mcpConfig.discard(token)
        return []
    }

    /// The first problem with `change` for `agent`: an agent Octopod cannot manage, a name or
    /// scope the CLI would not take, or settings that fail `McpValidation`. An edit may keep
    /// values it does not carry.
    /// `userOnly`: no project is named, so only the user's own scope may be written.
    static func mcpProblem(_ change: McpChange, agent: AgentKind, userOnly: Bool) -> String? {
        guard agent != .unknown else { return mcpAgentUnsupported }
        switch change {
        case .add(let spec):
            return McpValidation.problem(with: spec, agent: agent, userOnly: userOnly)
        case .remove(let name, let scope):
            return existingProblem(name, scope, agent, userOnly: userOnly)
        case .replace(let name, let scope, let spec):
            return existingProblem(name, scope, agent, userOnly: userOnly)
                ?? McpValidation.problem(with: spec, agent: agent, keeping: true, userOnly: userOnly)
        }
    }

    private static func existingProblem(_ name: String, _ scope: McpScope, _ agent: AgentKind, userOnly: Bool) -> String? {
        guard McpValidation.isServerName(name, agent: agent) else { return McpValidation.nameProblem(agent) }
        guard McpValidation.scopes(for: agent).contains(scope), !userOnly || scope == .user else {
            return "Octopod can't change a server kept there."
        }
        return nil
    }

    /// For an edit, the server as its CLI shows it now, in the scope the edit names; nil for
    /// anything else, or when it cannot be read there.
    private func currentServer(_ change: McpChange, cli: McpCli) async -> McpServerDetails? {
        guard case .replace(let name, let scope, _) = change, let current = await mcpConfig.details(name, cli) else { return nil }
        return cli.agent == .codex || current.scope == scope ? current : nil
    }

    /// The change ready to run, with an edit's kept values filled from `original`; or why it
    /// may not run: an edit of a server that cannot be read now, or that was cut when read.
    static func editable(_ change: McpChange, original: McpServerDetails?) -> Result<McpChange, McpChangeRefused> {
        guard case .replace = change else { return .success(change) }
        guard let original else { return .failure(McpChangeRefused(message: mcpUnreadableServer)) }
        guard !original.isCut else { return .failure(McpChangeRefused(message: mcpCutServer)) }
        return McpConfigService.filled(change, from: original).mapError { McpChangeRefused(message: $0.message) }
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
        // One watch per server and session: a second Sign in does not start another.
        let key = sessionId + "|" + server
        guard mcpWatches.insert(key).inserted else { return }
        let watch = mcpSignInWatch
        Task { [weak self] in
            await self?.followSignIn(server, in: sessionId, watch: watch)
            await self?.endMcpWatch(key)
        }
    }

    private func followSignIn(_ server: String, in sessionId: String, watch: McpSignInWatch) async {
        for _ in 0..<watch.looks {
            try? await Task.sleep(for: watch.interval)
            guard let driver = liveDriver(sessionId), case .mcp(let servers)? = try? await driver.perform(.mcpList) else { return }
            if servers.first(where: { $0.name == server })?.state != .needsAuth { return }
        }
    }

    private func endMcpWatch(_ key: String) {
        mcpWatches.remove(key)
    }
}

/// What the engine keeps of MCP lists (`HostEngine.listMcpServers`), by "agent|project".
/// Entries only: no value of a variable or header is ever kept here.
struct McpListCache {
    var read: [String: (at: Date, servers: [McpServerEntry])] = [:]
    var running: [String: Task<Result<[McpServerEntry], McpListFailure>, Never>] = [:]
}

/// Why a confirmed change did not run, in the user's words.
struct McpChangeRefused: Error, Equatable {
    let message: String
}
