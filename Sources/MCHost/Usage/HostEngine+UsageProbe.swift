import Foundation
import MCProtocol

/// Reading an agent's usage windows while none of its sessions runs (USG1), with a short-lived,
/// read-only probe of the agent (`CodexUsageProbe`, `ClaudeUsageProbe`):
///
/// - **Codex, by itself:** on the `maintain()` tick, only while a client is connected, every
///   `codexProbeInterval`. Its app-server starts no thread and runs with `--disable hooks`, so
///   none of the user's Codex hooks and none of their MCP servers start.
/// - **Either agent, on the user's click** (`ClientMessage.refreshUsage`), at most once every
///   `usageRefreshEvery`. Claude is checked only this way: starting it runs the user's
///   SessionStart hooks, plugins and MCP servers, which nothing may do unasked.
///
/// A probe runs only for an agent the inventory found installed, usable and not signed out,
/// through the configured executable, in its agent's folder under Octopod's
/// `HostPaths.usageProbeDir` (`claude`, `codex`; mode 0700), made empty before the probe and
/// removed when it ends: no project's settings or MCP servers are found there, nothing of one
/// probe is seen by the next, and the folder's name is the same every time. Its
/// process gets the sessions' environment with API keys scrubbed and nothing that would open
/// a browser or an editor. One probe per agent at a time.
extension HostEngine {
    /// Between two readings of Codex while none of its sessions runs.
    static let codexProbeInterval: TimeInterval = 5 * 60
    /// How often the user may ask for an agent's usage.
    static let usageRefreshEvery: TimeInterval = 60
    /// Codex's probe line: the sessions' launch line with the user's hooks off.
    static let codexProbeArguments = ["app-server"] + CodexLaunch.hooksOffArguments + Array(CodexLaunch.arguments.dropFirst())
    /// Set in every probe's environment so nothing it runs can open an app.
    static let noLaunchEnvironment = ["BROWSER", "GH_BROWSER", "GIT_EDITOR", "EDITOR", "VISUAL", "PAGER"]
    static let usageRefreshTooSoon = "Usage was checked less than a minute ago."

    /// Starts Codex's probe when it is due (see the type's comment).
    func usageProbeTick() {
        guard let lifecycle, !subscribers.isEmpty, codexProbeDue() else { return }
        startProbe(.codex)
        Task { _ = await self.probeUsage(.codex, lifecycle) }
    }

    /// No probe of Codex runs, none started and no reading arrived for `codexProbeInterval`,
    /// and none of its sessions runs.
    func codexProbeDue() -> Bool {
        let now = clock()
        guard !usageState.probing.contains(.codex) else { return false }
        if let last = usageState.lastProbe[.codex], now.timeIntervalSince(last) < Self.codexProbeInterval { return false }
        if let heard = limits[.codex]?.observedAt, now.timeIntervalSince(heard) < Self.codexProbeInterval { return false }
        return !agentRuns(.codex)
    }

    /// A session of `agent` has a live driver: it reports the windows itself.
    func agentRuns(_ agent: AgentKind) -> Bool {
        !registry.liveIds.isDisjoint(with: storedSessions(of: agent).map(\.id))
    }

    /// `ClientMessage.refreshUsage`: reads `agent`'s windows now and answers with every
    /// agent's (`agentUsage`), or says why it could not.
    func refreshUsage(_ agent: AgentKind) async -> [ServerMessage] {
        guard let lifecycle else { return [.error("agent management not available")] }
        guard agent == .claude || agent == .codex else { return [.error("unknown agent")] }
        if let last = usageState.lastRefresh[agent], clock().timeIntervalSince(last) < Self.usageRefreshEvery {
            return [.error(Self.usageRefreshTooSoon)]
        }
        // A check already runs (Codex's own): what is known now, and the check's result follows.
        guard !usageState.probing.contains(agent) else { return [.agentUsage(agentUsageReport())] }
        usageState.lastRefresh[agent] = clock()
        startProbe(agent)
        guard let failure = await probeUsage(agent, lifecycle) else { return [.agentUsage(agentUsageReport())] }
        let name = agent == .claude ? "Claude" : "Codex"
        return [.error(failure == .unavailable
            ? "\(name) is not installed or not signed in." : "\(name)'s usage could not be read. The Studio's log says why.")]
    }

    private func startProbe(_ agent: AgentKind) {
        usageState.probing.insert(agent)
        usageState.lastProbe[agent] = clock()
    }

    /// Runs one probe of `agent`, keeps what it read, and ends the probe's mark. Nil when it
    /// read the windows.
    func probeUsage(_ agent: AgentKind, _ lifecycle: AgentLifecycle) async -> UsageProbeFailure? {
        defer { usageState.probing.remove(agent) }
        guard let found = await lifecycle.inventory.probe(agent), found.usable, found.loggedIn != false,
              let path = found.path
        else { return .unavailable }
        let folder: URL
        do {
            folder = try Self.newProbeFolder(for: agent, in: paths.usageProbeDir)
        } catch {
            log("host: the usage probe's folder cannot be used: \(error)")
            return .spawn
        }
        // Nothing of one probe is ever seen by the next.
        defer { try? FileManager.default.removeItem(at: folder) }
        let generation = usageGeneration(agent)
        let codex = agent == .codex
        let spec = TransportSpec(
            executable: URL(fileURLWithPath: path), arguments: codex ? Self.codexProbeArguments : ClaudeUsageProbe.arguments,
            environment: codex ? await codexProbeEnvironment() : await claudeProbeEnvironment(),
            workingDirectory: folder)
        let transport = runtime.makeTransport(spec)
        let result = codex
            ? await CodexUsageProbe.read(transport: transport, clock: clock)
            : await ClaudeUsageProbe.read(transport: transport, clock: clock)
        switch result {
        case .success(let read):
            limitsProbed(read, agent: agent, generation: generation)
            return nil
        case .failure(let failure):
            log("host: reading \(agent.rawValue)'s usage failed: \(failure)")
            return failure
        }
    }

    /// The sign-in's environment (keys and `CODEX_HOME` scrubbed), with nothing to launch.
    func codexProbeEnvironment() async -> [String: String] {
        Self.withoutLaunchers(await codexLoginEnvironment())
    }

    /// The sessions' environment, scrubbed, without what `ClaudeLaunch` keeps out of Claude.
    private func claudeProbeEnvironment() async -> [String: String] {
        let scrubbed = AgentEnvironment.scrubbed(agentEnvironment(), path: await cleanedSessionPath())
        return Self.withoutLaunchers(scrubbed.filter { name, _ in
            ClaudeLaunch.keptVariables.contains(name) || !ClaudeLaunch.strippedPrefixes.contains { name.hasPrefix($0) }
        })
    }

    /// The probe folders of earlier builds, one per run: swept away.
    static let oldProbeFolderPrefix = "probe-"

    /// `agent`'s probe folder under `parent` (Octopod's: 0700, the user's, not a link), empty.
    /// The name stays the same from run to run (`claude`, `codex`), so an agent that records
    /// the folders it runs in records one. Whatever is there first (a folder, a file, a link,
    /// which is removed, not followed) goes, and so do the earlier builds' `probe-*` folders.
    static func newProbeFolder(for agent: AgentKind, in parent: URL) throws -> URL {
        try newProbeFolder(named: agent.rawValue, in: parent)
    }

    /// The probe folder `name` under `parent`, made empty the same way.
    static func newProbeFolder(named name: String, in parent: URL) throws -> URL {
        try HostPaths.secureDirectory(parent.path)
        let files = FileManager.default
        for name in try files.contentsOfDirectory(atPath: parent.path) where name.hasPrefix(oldProbeFolderPrefix) {
            try? files.removeItem(at: parent.appendingPathComponent(name))
        }
        let folder = parent.appendingPathComponent(name, isDirectory: true)
        var info = stat()
        if lstat(folder.path, &info) == 0 { try files.removeItem(at: folder) }
        try files.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return folder
    }

    static func withoutLaunchers(_ environment: [String: String]) -> [String: String] {
        environment.merging(noLaunchEnvironment.map { ($0, "/usr/bin/true") }) { _, fixed in fixed }
    }
}
