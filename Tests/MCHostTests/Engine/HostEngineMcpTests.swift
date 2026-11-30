import Foundation
import MCProtocol
import Testing
@testable import MCHost

extension HostEngine {
    func useMcpSignInWatch(_ watch: McpSignInWatch) {
        mcpSignInWatch = watch
    }
}

/// MCP1: MCP servers are listed, added, edited and removed only through the agents' own
/// CLIs, after a preview the user confirmed, and signed in through the session.
@Suite(.timeLimit(.minutes(1))) struct HostEngineMcpTests {
    static let secret = McpFixtures.secret
    static let stdio = McpServerSpec(
        name: "files", scope: .local, transport: .stdio, command: "npx", args: ["-y", "example-server"],
        env: [McpSetting(name: "API_TOKEN", value: secret)])

    func harness(_ cli: FakeMcpCli, codex: String? = nil) throws -> EngineHarness {
        try EngineHarness(codexPath: codex, hookProcesses: cli)
    }

    func laptop(_ key: LaptopKey?) -> ClientOutbox {
        let outbox = ClientOutbox()
        outbox.setPresence(.remote(key: key?.raw))
        return outbox
    }

    func preview(_ replies: [ServerMessage]) throws -> McpChangePreview {
        guard case .mcpChangePreview(let preview)? = replies.first else { throw McpTestError.noPreview(replies) }
        return preview
    }

    enum McpTestError: Error {
        case noPreview([ServerMessage])
    }

    // MARK: Listing

    @Test func aProjectsServersComeWithTheirScopesAndNoValue() async throws {
        let cli = FakeMcpCli.claude()
        let h = try harness(cli)
        defer { h.cleanup() }
        let replies = await h.engine.handle(.listMcpServers(agent: .claude, projectPath: h.projectPath))
        guard case .mcpServers(let list)? = replies.first, replies.count == 1 else { Issue.record("\(replies)"); return }
        #expect(list.agent == .claude && list.projectPath == h.projectPath && list.failure == nil)
        #expect(list.servers.map(\.name) == ["files", "web", "shared", "broken", "off", "claude.ai Example"])
        #expect(list.servers.map(\.scope) == [.local, .user, .project, .project, .unknown, .unknown])
        #expect(list.servers[0].envNames == ["API_TOKEN"] && list.servers[1].headerNames == ["Authorization"])
        #expect(!String(decoding: try LineCodec.encode(replies[0]), as: UTF8.self).contains(Self.secret))
        // `list`, then `get` for each server it can name that is not awaiting approval.
        #expect(cli.argLists.first == ["mcp", "list"])
        #expect(Set(cli.argLists.dropFirst()) == [["mcp", "get", "files"], ["mcp", "get", "web"], ["mcp", "get", "broken"], ["mcp", "get", "off"]])
        for call in cli.seen {
            #expect(call.executable.path == "/opt/claude/bin/claude" && call.cwd.path == h.projectPath && call.stdin.isEmpty)
            // The agents' scrubbed environment: no API key, and nothing telling it it runs in another agent.
            #expect(call.environment["ANTHROPIC_API_KEY"] == nil && call.environment["HOME"] != nil)
        }
    }

    @Test func theUsersOwnServersAreReadInTheHostsEmptyFolder() async throws {
        let cli = FakeMcpCli.claude()
        let h = try harness(cli)
        defer { h.cleanup() }
        let replies = await h.engine.handle(.listMcpServers(agent: .claude, projectPath: nil))
        guard case .mcpServers(let list)? = replies.first else { Issue.record("\(replies)"); return }
        #expect(list.servers.map(\.name) == ["web"] && list.projectPath == nil)
        #expect(cli.seen.allSatisfy { $0.cwd == h.paths.mcpDir })
        let mode = try FileManager.default.attributesOfItem(atPath: h.paths.mcpDir.path)[.posixPermissions] as? Int
        #expect(mode == 0o700)
    }

    @Test func aListThatCannotBeHadSaysSo() async throws {
        let failing = FakeMcpCli { _ in McpFixtures.output("", status: 1) }
        let h = try harness(failing, codex: "/opt/codex/bin/codex")
        defer { h.cleanup() }
        let expected = McpServerList(agent: .claude, projectPath: h.projectPath, servers: [], failure: McpConfigService.unreadableList)
        #expect(await h.engine.handle(.listMcpServers(agent: .claude, projectPath: h.projectPath)) == [.mcpServers(expected)])
        let garbled = FakeMcpCli { _ in McpFixtures.output("not json") }
        let g = try harness(garbled, codex: "/opt/codex/bin/codex")
        defer { g.cleanup() }
        let codex = McpServerList(agent: .codex, projectPath: nil, servers: [], failure: McpConfigService.unreadableList)
        #expect(await g.engine.handle(.listMcpServers(agent: .codex, projectPath: nil)) == [.mcpServers(codex)])
        #expect(garbled.argLists == [["mcp", "list", "--json"]])
        // A CLI that did not end in time is no list either.
        let stuck = FakeMcpCli { _ in HookProcessOutput(status: nil, timedOut: true, stdout: Data(), stderr: Data()) }
        let s = try harness(stuck)
        defer { s.cleanup() }
        #expect(await s.engine.handle(.listMcpServers(agent: .claude, projectPath: s.projectPath))
            == [.mcpServers(McpServerList(agent: .claude, projectPath: s.projectPath, servers: [], failure: McpConfigService.unreadableList))])
    }

    @Test func onlyAListedProjectAKnownAgentAndAnInstalledCLI() async throws {
        let cli = FakeMcpCli.claude()
        let h = try harness(cli)
        defer { h.cleanup() }
        #expect(await h.engine.handle(.listMcpServers(agent: .claude, projectPath: "/etc")) == [.error(HostErrorText.unknownProject)])
        #expect(await h.engine.handle(.listMcpServers(agent: .unknown, projectPath: nil)) == [.error(HostEngine.mcpAgentUnsupported)])
        // No Codex in the config and no inventory to find one.
        #expect(await h.engine.handle(.listMcpServers(agent: .codex, projectPath: nil)) == [.error(HostEngine.mcpAgentMissing)])
        #expect(await h.engine.handle(.previewMcpChange(agent: .claude, projectPath: "/etc", change: .add(Self.stdio)))
            == [.error(HostErrorText.unknownProject)])
        #expect(cli.seen.isEmpty)
    }

    // MARK: Changes

    @Test func aChangeRunsOnlyOnceAfterItsPreview() async throws {
        let cli = FakeMcpCli.claude()
        let h = try harness(cli)
        defer { h.cleanup() }
        let shown = try preview(await h.engine.handle(.previewMcpChange(agent: .claude, projectPath: h.projectPath, change: .add(Self.stdio))))
        #expect(cli.seen.isEmpty)
        #expect(shown.commands == [["claude", "mcp", "add-json", "-s", "local", "files", "-"]] && shown.directory == h.projectPath)
        let wire = String(decoding: try LineCodec.encode(ServerMessage.mcpChangePreview(shown)), as: UTF8.self)
        #expect(shown.input?.contains("•••") == true && !wire.contains(Self.secret))
        let replies = await h.engine.handle(.confirmMcpChange(token: shown.token))
        #expect(replies.first == .mcpChangeResult(McpChangeResult(
            agent: .claude, projectPath: h.projectPath, serverName: "files", succeeded: true, message: McpConfigService.doneText(.add(Self.stdio)))))
        guard case .mcpServers? = replies.last, replies.count == 2 else { Issue.record("\(replies)"); return }
        let add = try #require(cli.seen.first { $0.args.starts(with: ["mcp", "add-json"]) })
        #expect(String(decoding: add.stdin, as: UTF8.self).contains(Self.secret))
        // Used up.
        #expect(await h.engine.handle(.confirmMcpChange(token: shown.token)) == [.error(McpConfigService.expired)])
        #expect(await h.engine.handle(.confirmMcpChange(token: UUID())) == [.error(McpConfigService.expired)])
    }

    @Test func aPreviewExpiresAndTheOldestGivesWay() async throws {
        let cli = FakeMcpCli.claude()
        let h = try harness(cli)
        defer { h.cleanup() }
        let ask = ClientMessage.previewMcpChange(agent: .claude, projectPath: h.projectPath, change: .remove(name: "files", scope: .local))
        let first = try preview(await h.engine.handle(ask))
        h.clock.advance(by: McpConfigService.previewLifetime + 1)
        #expect(await h.engine.handle(.confirmMcpChange(token: first.token)) == [.error(McpConfigService.expired)])
        var tokens: [UUID] = []
        for _ in 0...McpConfigService.maxPending {
            tokens.append(try preview(await h.engine.handle(ask)).token)
            h.clock.advance(by: 1)
        }
        let service = await h.engine.mcpConfig
        let last = try #require(tokens.last)
        #expect(service.held(tokens[0]) == nil && service.held(last) != nil)
        #expect(cli.seen.isEmpty)
    }

    @Test func aChangeTheCLIWouldNotTakeIsRefusedBeforeAPreview() async throws {
        let cli = FakeMcpCli.claude()
        let h = try harness(cli, codex: "/opt/codex/bin/codex")
        defer { h.cleanup() }
        let bad = McpServerSpec(name: "-x", scope: .local, transport: .stdio, command: "npx")
        #expect(await h.engine.handle(.previewMcpChange(agent: .claude, projectPath: nil, change: .add(bad)))
            == [.error(McpValidation.nameProblem(.claude))])
        #expect(await h.engine.handle(.previewMcpChange(agent: .codex, projectPath: nil, change: .remove(name: "x", scope: .local)))
            == [.error("Octopod can't change a server kept there.")])
        #expect(await h.engine.handle(.previewMcpChange(agent: .claude, projectPath: nil, change: .remove(name: "a b", scope: .user)))
            == [.error(McpValidation.nameProblem(.claude))])
        let keep = McpServerSpec(name: "files", scope: .local, transport: .stdio, command: "npx", env: [McpSetting(name: "API_TOKEN", value: nil)])
        #expect(await h.engine.handle(.previewMcpChange(agent: .claude, projectPath: h.projectPath, change: .add(keep)))
            == [.error("Enter a value for API_TOKEN.")])
        // Without a project, only the user's own scope (M1).
        #expect(await h.engine.handle(.previewMcpChange(agent: .claude, projectPath: nil, change: .add(keep)))
            == [.error("Choose where the server is kept.")])
        #expect(await h.engine.handle(.previewMcpChange(agent: .claude, projectPath: nil, change: .remove(name: "files", scope: .local)))
            == [.error("Octopod can't change a server kept there.")])
        #expect(await h.engine.handle(.previewMcpChange(agent: .unknown, projectPath: nil, change: .add(Self.stdio)))
            == [.error(HostEngine.mcpAgentUnsupported)])
        #expect(cli.seen.isEmpty)
    }

    @Test func whatTheCLISaidComesBackWithEverySecretMasked() async throws {
        let cli = FakeMcpCli.claude(change: McpFixtures.output("", status: 1, stderr: "Invalid configuration near \"\(Self.secret)\""))
        let h = try harness(cli)
        defer { h.cleanup() }
        let shown = try preview(await h.engine.handle(.previewMcpChange(agent: .claude, projectPath: h.projectPath, change: .add(Self.stdio))))
        let replies = await h.engine.handle(.confirmMcpChange(token: shown.token))
        guard case .mcpChangeResult(let result)? = replies.first else { Issue.record("\(replies)"); return }
        #expect(!result.succeeded && result.message == "Invalid configuration near \"•••\"")
        // Nothing said at all, and a CLI that never ran.
        let quiet = FakeMcpCli.claude(change: McpFixtures.output("", status: 2))
        let q = try harness(quiet)
        defer { q.cleanup() }
        let second = try preview(await q.engine.handle(.previewMcpChange(agent: .claude, projectPath: nil, change: .remove(name: "web", scope: .user))))
        guard case .mcpChangeResult(let refused)? = await q.engine.handle(.confirmMcpChange(token: second.token)).first else { return }
        #expect(refused.message == "The agent's CLI refused the change.")
        let dead = FakeMcpCli { _ in HookProcessOutput(status: nil, timedOut: false, stdout: Data(), stderr: Data()) }
        let d = try harness(dead)
        defer { d.cleanup() }
        let third = try preview(await d.engine.handle(.previewMcpChange(agent: .claude, projectPath: nil, change: .remove(name: "web", scope: .user))))
        guard case .mcpChangeResult(let unstarted)? = await d.engine.handle(.confirmMcpChange(token: third.token)).first else { return }
        #expect(unstarted.message == McpConfigService.didNotRun)
    }

    @Test func anEditKeepsTheValuesTheUserDidNotRetype() async throws {
        let cli = FakeMcpCli.claude()
        let h = try harness(cli)
        defer { h.cleanup() }
        let edited = McpServerSpec(
            name: "web", scope: .user, transport: .http, url: "https://mcp.example.com/v2", headers: [McpSetting(name: "Authorization", value: nil)])
        let shown = try preview(await h.engine.handle(
            .previewMcpChange(agent: .claude, projectPath: nil, change: .replace(name: "web", scope: .user, with: edited))))
        #expect(shown.commands == [["claude", "mcp", "remove", "-s", "user", "web"], ["claude", "mcp", "add-json", "-s", "user", "web", "-"]])
        _ = await h.engine.handle(.confirmMcpChange(token: shown.token))
        // get (the kept value), remove, add, then the fresh list.
        #expect(cli.argLists.prefix(3) == [["mcp", "get", "web"], ["mcp", "remove", "-s", "user", "web"], ["mcp", "add-json", "-s", "user", "web", "-"]])
        let add = try #require(cli.seen.first { $0.args.starts(with: ["mcp", "add-json"]) })
        #expect(String(decoding: add.stdin, as: UTF8.self).contains("Bearer " + Self.secret))
        // A server not in the scope the edit names cannot be read: nothing runs.
        let wrong = McpServerSpec(
            name: "web", scope: .local, transport: .http, url: "https://mcp.example.com/v2", headers: [McpSetting(name: "Authorization", value: nil)])
        let other = try preview(await h.engine.handle(
            .previewMcpChange(agent: .claude, projectPath: h.projectPath, change: .replace(name: "web", scope: .local, with: wrong))))
        var before = cli.seen.count
        #expect(await h.engine.handle(.confirmMcpChange(token: other.token)) == [.mcpChangeResult(McpChangeResult(
            agent: .claude, projectPath: h.projectPath, serverName: "web", succeeded: false, message: HostEngine.mcpUnreadableServer))])
        #expect(cli.seen.count == before + 1)
        // A kept value the server does not have is not invented.
        let missing = McpServerSpec(
            name: "web", scope: .user, transport: .http, url: "https://mcp.example.com/v2", headers: [McpSetting(name: "X-Missing", value: nil)])
        let third = try preview(await h.engine.handle(
            .previewMcpChange(agent: .claude, projectPath: nil, change: .replace(name: "web", scope: .user, with: missing))))
        before = cli.seen.count
        #expect(await h.engine.handle(.confirmMcpChange(token: third.token)) == [.mcpChangeResult(McpChangeResult(
            agent: .claude, projectPath: nil, serverName: "web", succeeded: false, message: McpKeptValueMissing(name: "X-Missing").message))])
        #expect(cli.seen.count == before + 1)
    }

    // MARK: Presence

    @Test func aLaptopProvesItsPresenceForExactlyThePreview() async throws {
        let cli = FakeMcpCli.claude()
        let h = try harness(cli)
        defer { h.cleanup() }
        let key = LaptopKey()
        let client = laptop(key)
        let ask = ClientMessage.previewMcpChange(agent: .claude, projectPath: nil, change: .remove(name: "web", scope: .user))
        let shown = try preview(await h.engine.handle(ask, client: client))
        #expect(await h.engine.handle(.confirmMcpChange(token: shown.token), client: client) == [.error(PresenceGate.Refusal.missing.message)])
        let other = try preview(await h.engine.handle(ask, client: client))
        let wrong = try key.proof(.mcpChange(other), at: h.clock.now)
        let refused = await h.engine.handle(.confirmMcpChange(token: shown.token, proof: wrong), client: client)
        #expect(refused.count == 1 && { if case .error = refused[0] { true } else { false } }())
        #expect(cli.seen.isEmpty)
        let right = try key.proof(.mcpChange(shown), at: h.clock.now)
        let replies = await h.engine.handle(.confirmMcpChange(token: shown.token, proof: right), client: client)
        guard case .mcpChangeResult(let result)? = replies.first else { Issue.record("\(replies)"); return }
        #expect(result.succeeded && cli.argLists.contains(["mcp", "remove", "-s", "user", "web"]))
        // A token the host does not hold signs as nothing.
        let unknown = UUID()
        let proof = try key.proof(.mcpChange(token: unknown, commandHash: ""), at: h.clock.now)
        #expect(await h.engine.handle(.confirmMcpChange(token: unknown, proof: proof), client: client) == [.error(McpConfigService.expired)])
    }

    // MARK: Live sessions

    @Test func aLiveSessionsStateAndItsSignInPlaceAreShown() async throws {
        let cli = FakeMcpCli.claude()
        let h = try harness(cli)
        defer { h.cleanup() }
        let live = SessionInfo(id: "s-live", name: "live", projectPath: h.projectPath, status: .idle, lastActivity: h.clock.now, task: nil, agent: .claude)
        let other = SessionInfo(id: "s-other", name: "other", projectPath: h.projectPath, status: .idle, lastActivity: h.clock.now, task: nil, agent: .codex)
        try h.store.upsert(live)
        try h.store.upsert(other)
        await h.engine.mcpArrived([McpServerInfo(name: "web", state: .needsAuth, toolCount: 7)], of: live)
        await h.engine.mcpArrived([McpServerInfo(name: "files", state: .failed, toolCount: nil)], of: other)
        guard case .mcpServers(let list)? = await h.engine.handle(.listMcpServers(agent: .claude, projectPath: h.projectPath)).first else { return }
        let web = try #require(list.servers.first { $0.name == "web" })
        #expect(web.state == .needsAuth && web.toolCount == 7 && web.signInSession == "s-live")
        // Another agent's session says nothing of Claude's servers.
        #expect(list.servers.first { $0.name == "files" }?.signInSession == nil)
        // A session in a terminal is not asked.
        try h.store.setDrive(.terminal, sessionId: "s-live")
        guard case .mcpServers(let after)? = await h.engine.handle(.listMcpServers(agent: .claude, projectPath: h.projectPath)).first else { return }
        #expect(after.servers.first { $0.name == "web" }?.signInSession == nil)
    }

    @Test func aSignInPageIsFollowedUntilTheServerIsIn() async throws {
        let (h, drivers) = try await composeHarness()
        defer { h.cleanup() }
        let id = try await h.start()
        await h.engine.useMcpSignInWatch(McpSignInWatch(interval: .milliseconds(5), looks: 50))
        let agent = try #require(drivers.last)
        agent.outputs[.mcpLogin] = .openURL("https://auth.example.com/x")
        agent.outputs[.mcpList] = .mcp([McpServerInfo(name: "web", state: .needsAuth, toolCount: nil)])
        #expect(await h.engine.handle(.runCommand(sessionId: id, command: .mcpLogin(server: "web")))
            == [.commandOutput(sessionId: id, command: .mcpLogin, output: .openURL("https://auth.example.com/x"))])
        while agent.calls.performed.filter({ $0 == .mcpList }).count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        agent.outputs[.mcpList] = .mcp([McpServerInfo(name: "web", state: .connected, toolCount: 3)])
        let asked = agent.calls.performed.count
        try await Task.sleep(for: .milliseconds(100))
        // It stopped once the server was in: at most the look already under way followed.
        #expect(agent.calls.performed.count <= asked + 1)
    }

    @Test func aWatchEndsWithoutALiveSession() async throws {
        let h = try harness(FakeMcpCli.claude())
        defer { h.cleanup() }
        await h.engine.useMcpSignInWatch(McpSignInWatch(interval: .milliseconds(1), looks: 3))
        await h.engine.watchMcpSignIn("web", in: "nobody")
        try await Task.sleep(for: .milliseconds(20))
        #expect(await h.engine.liveDriver("nobody") == nil)
    }
}

extension McpServerSpec {
    func with(scope: McpScope) -> McpServerSpec {
        McpServerSpec(name: name, scope: scope, transport: transport, command: command, args: args, env: env, url: url, headers: headers)
    }
}
