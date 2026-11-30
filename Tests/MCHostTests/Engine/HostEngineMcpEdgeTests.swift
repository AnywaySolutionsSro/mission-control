import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// MCP1: what is checked again when a change runs, and the edges of listing and signing in.
@Suite(.timeLimit(.minutes(1))) struct HostEngineMcpEdgeTests {
    static let codexPath = "/opt/codex/bin/codex"

    func preview(_ replies: [ServerMessage]) throws -> McpChangePreview {
        guard case .mcpChangePreview(let preview)? = replies.first else { throw CancellationError() }
        return preview
    }

    // MARK: Service

    @Test func theServiceListsOnlyTheAgentsItKnowsAndFillsOnlyAnEdit() async throws {
        let cli = FakeMcpCli { _ in McpFixtures.output("[]") }
        let service = McpConfigService(runner: cli, clock: { Date() }, log: { _ in })
        let unknown = McpCli(agent: .unknown, executable: URL(fileURLWithPath: "/x"), directory: URL(fileURLWithPath: "/"), environment: [:])
        guard case .failure(.unreadable) = await service.list(unknown) else { Issue.record("listed"); return }
        #expect(cli.seen.count == 1)
        let add = McpChange.add(McpServerSpec(name: "a", scope: .user, transport: .stdio, command: "x"))
        #expect(McpConfigService.filled(add, from: nil) == .success(add))
        // An edit that keeps one value and sets another: only the kept one is read.
        var current = McpServerDetails(name: "s")
        current.env = [(name: "KEPT", value: "old")]
        let edit = McpChange.replace(name: "s", scope: .user, with: McpServerSpec(
            name: "s", scope: .user, transport: .stdio, command: "x",
            env: [McpSetting(name: "KEPT", value: nil), McpSetting(name: "NEW", value: "new")]))
        guard case .success(.replace(_, _, let filled)) = McpConfigService.filled(edit, from: current) else { Issue.record("not filled"); return }
        #expect(filled.env == [McpSetting(name: "KEPT", value: "old"), McpSetting(name: "NEW", value: "new")])
    }

    // MARK: Listing

    @Test func codexsListIsReadAsJSONWithEveryServerItsOwn() async throws {
        let cli = FakeMcpCli { _ in McpFixtures.output(McpFixtures.codexList) }
        let h = try EngineHarness(codexPath: Self.codexPath, hookProcesses: cli)
        defer { h.cleanup() }
        guard case .mcpServers(let list)? = await h.engine.handle(.listMcpServers(agent: .codex, projectPath: nil)).first else { return }
        #expect(list.servers.map(\.name) == ["files", "web", "off", "odd"])
        #expect(cli.seen.first?.executable.path == Self.codexPath)
    }

    @Test func aDetailWithoutAKindKeepsTheListsAndTheUsersFolderMustBeMade() async throws {
        let cli = FakeMcpCli { call in
            call.args == ["mcp", "list"] ? McpFixtures.output("odd: https://x.example/ws (HTTP) - ✓ Connected")
                : McpFixtures.output("odd:\n  Scope: User config (available in all your projects)\n  Type: ws\n  URL: https://x.example/ws")
        }
        let h = try EngineHarness(hookProcesses: cli)
        defer { h.cleanup() }
        guard case .mcpServers(let list)? = await h.engine.handle(.listMcpServers(agent: .claude, projectPath: nil)).first else { return }
        #expect(list.servers.first?.transport == .http && list.servers.first?.scope == .user)
        // A file where the folder should be: the host does not run the CLI anywhere else.
        try FileManager.default.removeItem(at: h.paths.mcpDir)
        try Data().write(to: h.paths.mcpDir)
        let before = cli.seen.count
        #expect(await h.engine.handle(.listMcpServers(agent: .claude, projectPath: nil)) == [.error(HostEngine.mcpFolderUnavailable)])
        #expect(cli.seen.count == before)
    }

    @Test func liveSessionsAreTakenInOrderAndAStoreFailureOnlyDropsTheirState() async throws {
        let h = try EngineHarness(hookProcesses: FakeMcpCli.claude())
        defer { h.cleanup() }
        for id in ["s-b", "s-a"] {
            let session = SessionInfo(id: id, name: id, projectPath: h.projectPath, status: .idle, lastActivity: h.clock.now, task: nil, agent: .claude)
            try h.store.upsert(session)
            await h.engine.mcpArrived([McpServerInfo(name: "web", state: id == "s-a" ? .connected : .needsAuth, toolCount: nil)], of: session)
        }
        guard case .mcpServers(let list)? = await h.engine.handle(.listMcpServers(agent: .claude, projectPath: h.projectPath)).first else { return }
        #expect(list.servers.first { $0.name == "web" }?.signInSession == "s-a")
        try h.store.rawDatabase.execute("DROP TABLE sessions")
        guard case .mcpServers(let after)? = await h.engine.handle(.listMcpServers(agent: .claude, projectPath: h.projectPath)).first else { return }
        #expect(after.servers.allSatisfy { $0.signInSession == nil } && after.servers.count == list.servers.count)
    }

    // MARK: At the point of action

    @Test func aChangeIsCheckedAgainWhenItRuns() async throws {
        let cli = FakeMcpCli.claude()
        let h = try EngineHarness(hookProcesses: cli)
        defer { h.cleanup() }
        let service = await h.engine.mcpConfig
        let here = McpCli(agent: .claude, executable: URL(fileURLWithPath: "/opt/claude/bin/claude"), directory: h.paths.mcpDir, environment: [:])
        // A change no preview would have shown: refused before anything runs.
        let bad = service.preview(.remove(name: "-x", scope: .user), cli: here, projectPath: nil)
        #expect(await h.engine.handle(.confirmMcpChange(token: bad.token)) == [.error(McpValidation.nameProblem(.claude))])
        // A project that is no longer listed.
        let gone = service.preview(.remove(name: "web", scope: .user), cli: here, projectPath: "/etc")
        #expect(await h.engine.handle(.confirmMcpChange(token: gone.token)) == [.error(HostErrorText.unknownProject)])
        #expect(cli.seen.isEmpty)
    }

    @Test func aCodexEditKeepsItsVariableFromCodexsOwnRecord() async throws {
        let cli = FakeMcpCli { call in
            call.args.starts(with: ["mcp", "get"])
                ? McpFixtures.output(#"{"name":"files","transport":{"type":"stdio","command":"npx","env":{"API_TOKEN":"kept-value"}}}"#)
                : McpFixtures.output("[]")
        }
        let h = try EngineHarness(codexPath: Self.codexPath, hookProcesses: cli)
        defer { h.cleanup() }
        let spec = McpServerSpec(name: "files", scope: .user, transport: .stdio, command: "uvx", env: [McpSetting(name: "API_TOKEN", value: nil)])
        let shown = try preview(await h.engine.handle(.previewMcpChange(agent: .codex, projectPath: nil, change: .replace(name: "files", scope: .user, with: spec))))
        _ = await h.engine.handle(.confirmMcpChange(token: shown.token))
        #expect(cli.argLists.prefix(2) == [["mcp", "get", "files", "--json"], ["mcp", "add", "files", "--env", "API_TOKEN=kept-value", "--", "uvx"]])
    }

    // MARK: Signing in

    @Test func aWatchEndsWhenItsLooksRunOut() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        await h.engine.useMcpSignInWatch(McpSignInWatch(interval: .milliseconds(1), looks: 3))
        let agent = try #require(drivers.last)
        agent.outputs[.mcpList] = .mcp([McpServerInfo(name: "web", state: .needsAuth, toolCount: nil)])
        await h.engine.watchMcpSignIn("web", in: id)
        while agent.calls.performed.count < 3 { try await Task.sleep(for: .milliseconds(2)) }
        try await Task.sleep(for: .milliseconds(30))
        #expect(agent.calls.performed == Array(repeating: .mcpList, count: 3))
    }
}
