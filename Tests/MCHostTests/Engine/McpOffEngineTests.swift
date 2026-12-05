import Foundation
import MCProtocol
import Testing
@testable import MCHost

extension HostEngine {
    /// What the session's live agent was asked about the servers turned off in Octopod.
    func mcpOffAsked(_ sessionId: String) -> McpOffAsked? {
        compose.mcpOff[sessionId]
    }
}

/// MCP2: "Use in Octopod". The servers the owner turned off are kept in Octopod's own config,
/// sent to every client, and turned off in each Claude session through its own `mcp_toggle`.
@Suite(.timeLimit(.minutes(1))) struct McpOffEngineTests {
    static let gmail = "claude.ai Gmail"
    static let drive = "claude.ai Google Drive"

    static func off(_ names: [String]) -> ServerMessage {
        .mcpServersOff(McpServersOff(agent: .claude, names: names))
    }

    static func servers(_ states: [(String, McpServerInfo.State)]) -> [McpServerInfo] {
        states.map { McpServerInfo(name: $0.0, state: $0.1, toolCount: nil) }
    }

    static func catalog(_ sessionId: String = "agent-side") -> SessionCatalog {
        SessionCatalog(sessionId: sessionId, commands: [], agents: [], models: [], modes: [.rules], mcp: [])
    }

    /// A started engine with compose agents, its config file written.
    static func harness(_ agents: [ComposeAgent] = []) async throws -> EngineHarness {
        let (h, _) = try await composeHarness(agents)
        try h.config.save(to: h.paths.config)
        return h
    }

    static func agent(listing servers: [McpServerInfo]) -> ComposeAgent {
        let agent = ComposeAgent()
        agent.greeting = [.catalog(catalog()), .mcp(servers)]
        agent.outputs = [.mcpToggle: .done, .mcpList: .mcp(servers)]
        return agent
    }

    static func toggles(_ agent: ComposeAgent) -> [SessionCommand] {
        agent.calls.performed.filter { $0.name == .mcpToggle }
    }

    static func lists(_ agent: ComposeAgent) -> Int {
        agent.calls.performed.filter { $0 == .mcpList }.count
    }

    // MARK: The store

    @Test func aTurnedOffServerIsKeptInOctopodsOwnConfigAndSentToEveryClient() async throws {
        let h = try await Self.harness()
        defer { h.cleanup() }
        let events = await h.subscribe()
        let replies = await h.engine.handle(.setMcpServersOff(agent: .claude, names: [Self.gmail, Self.drive, Self.gmail], off: true))
        #expect(replies == [Self.off([Self.drive, Self.gmail])])
        #expect(await eventually { events.messages.contains(Self.off([Self.drive, Self.gmail])) })
        #expect(try HostConfig.load(from: h.paths.config).mcpOff == ["claude": [Self.gmail, Self.drive]])
        // Back on: the rest stays off; the last one back on leaves no list at all.
        #expect(await h.engine.handle(.setMcpServersOff(agent: .claude, names: [Self.drive], off: false)) == [Self.off([Self.gmail])])
        #expect(await h.engine.handle(.setMcpServersOff(agent: .claude, names: [Self.gmail], off: false)) == [Self.off([])])
        #expect(try HostConfig.load(from: h.paths.config).mcpOff == nil)
        // The rest of the file is as it was.
        #expect(try HostConfig.load(from: h.paths.config).projectSources == h.config.projectSources)
    }

    @Test func aNewClientGetsTheSetAfterItsSnapshot() async throws {
        let h = try await Self.harness()
        defer { h.cleanup() }
        // None turned off: nothing is sent.
        #expect(!(await h.engine.lifecycleGreeting()).contains { if case .mcpServersOff = $0 { true } else { false } })
        _ = await h.engine.handle(.setMcpServersOff(agent: .claude, names: [Self.gmail], off: true))
        #expect(await h.engine.lifecycleGreeting().last == Self.off([Self.gmail]))
        let events = await h.subscribe()
        #expect(await eventually { events.messages.contains(Self.off([Self.gmail])) })
    }

    @Test func whatTheHostCannotKeepIsRefusedAndChangesNothing() async throws {
        let h = try await Self.harness()
        defer { h.cleanup() }
        let refused: [(ClientMessage, String)] = [
            (.setMcpServersOff(agent: .codex, names: ["files"], off: true), HostEngine.mcpOffAgentUnsupported),
            (.setMcpServersOff(agent: .unknown, names: ["files"], off: true), HostEngine.mcpOffAgentUnsupported),
            (.setMcpServersOff(agent: .claude, names: [], off: true), HostEngine.mcpOffBadNames),
            (.setMcpServersOff(agent: .claude, names: ["ok", "bad\u{1B}[31m"], off: true), HostEngine.mcpOffBadNames),
            (.setMcpServersOff(agent: .claude, names: [String(repeating: "n", count: 129)], off: true), HostEngine.mcpOffBadNames),
            (.setMcpServersOff(agent: .claude, names: (0...McpServersOff.maxNames).map { "s\($0)" }, off: true), HostEngine.mcpOffBadNames),
        ]
        for (message, reason) in refused {
            #expect(await h.engine.handle(message) == [.error(reason)])
        }
        // Full: 128 kept, one more is refused.
        let many = (0..<McpServersOff.maxNames).map { "s\($0)" }
        #expect(await h.engine.handle(.setMcpServersOff(agent: .claude, names: many, off: true)) == [Self.off(many)])
        #expect(await h.engine.handle(.setMcpServersOff(agent: .claude, names: ["one-more"], off: true)) == [.error(HostEngine.mcpOffFull)])
        #expect(try HostConfig.load(from: h.paths.config).mcpServersOff(.claude) == Set(many))
    }

    @Test func aFileThatCannotBeWrittenLeavesTheSetAsItWas() async throws {
        let h = try await Self.harness()
        defer { h.cleanup() }
        try FileManager.default.removeItem(at: h.paths.config)
        let replies = await h.engine.handle(.setMcpServersOff(agent: .claude, names: [Self.gmail], off: true))
        #expect(replies == [.error(HostEngine.sourcesNotSaved)])
        #expect(await h.engine.mcpServersOff(.claude).names.isEmpty)
    }

    @Test func turningOnWhatIsNotOffWritesNothing() async throws {
        let h = try await Self.harness()
        defer { h.cleanup() }
        try FileManager.default.removeItem(at: h.paths.config)
        // Nothing changes, so the missing file is never read.
        #expect(await h.engine.handle(.setMcpServersOff(agent: .claude, names: [Self.gmail], off: false)) == [Self.off([])])
    }

    // MARK: Presence

    @Test func aLaptopProvesItsPresenceForExactlyTheseNames() async throws {
        let h = try await Self.harness()
        defer { h.cleanup() }
        let key = LaptopKey()
        let client = ClientOutbox()
        client.setPresence(.remote(key: key.raw))
        let message = ClientMessage.setMcpServersOff(agent: .claude, names: [Self.gmail], off: true)
        #expect(await h.engine.handle(message, client: client) == [.error(PresenceGate.Refusal.missing.message)])
        let wrongNames = try key.proof(.mcpUse(agent: .claude, names: [Self.drive], off: true), at: h.clock.now)
        let wrongWay = try key.proof(.mcpUse(agent: .claude, names: [Self.gmail], off: false), at: h.clock.now)
        for proof in [wrongNames, wrongWay] {
            let refused = await h.engine.handle(.setMcpServersOff(agent: .claude, names: [Self.gmail], off: true, proof: proof), client: client)
            #expect(refused.count == 1 && { if case .error = refused[0] { true } else { false } }())
        }
        #expect(await h.engine.mcpServersOff(.claude).names.isEmpty)
        let right = try key.proof(.mcpUse(agent: .claude, names: [Self.gmail], off: true), at: h.clock.now)
        let replies = await h.engine.handle(.setMcpServersOff(agent: .claude, names: [Self.gmail], off: true, proof: right), client: client)
        #expect(replies == [Self.off([Self.gmail])])
    }

    // MARK: New sessions

    @Test func aNewSessionTurnsOffExactlyTheTurnedOffServersItLists() async throws {
        let agent = Self.agent(listing: Self.servers([
            (Self.gmail, .needsAuth), (Self.drive, .disabled), ("claude.ai Google Calendar", .needsAuth), ("files", .connected),
        ]))
        let h = try await Self.harness([agent])
        defer { h.cleanup() }
        _ = await h.engine.handle(.setMcpServersOff(agent: .claude, names: [Self.gmail, Self.drive, "not-listed"], off: true))
        let id = try await h.start()
        // The catalog asks for the list; the list turns off the one listed, off-in-Octopod
        // server that is not off already; then the list is read again.
        #expect(await eventually { Self.toggles(agent).count == 1 && Self.lists(agent) >= 2 })
        #expect(Self.toggles(agent) == [.mcpToggle(server: Self.gmail, enabled: false)])
        let asked = try #require(await h.engine.mcpOffAsked(id))
        #expect(asked.listed && asked.sent == [Self.gmail])
        // Listed again (as the toggles' own re-read does), nothing is sent twice.
        agent.emit(.mcp(Self.servers([(Self.gmail, .needsAuth), ("files", .connected), ("later", .needsAuth)])))
        _ = await h.engine.handle(.setMcpServersOff(agent: .claude, names: ["later"], off: true))
        #expect(await eventually { Self.toggles(agent).contains(.mcpToggle(server: "later", enabled: false)) })
        #expect(Self.toggles(agent).filter { $0 == .mcpToggle(server: Self.gmail, enabled: false) }.count == 1)
    }

    @Test func aSessionThatEndsForgetsWhatItWasAsked() async throws {
        let agent = Self.agent(listing: Self.servers([(Self.gmail, .needsAuth)]))
        let h = try await Self.harness([agent])
        defer { h.cleanup() }
        _ = await h.engine.handle(.setMcpServersOff(agent: .claude, names: [Self.gmail], off: true))
        let id = try await h.start()
        #expect(await eventually { await h.engine.mcpOffAsked(id)?.sent == [Self.gmail] })
        _ = await h.engine.handle(.retire(sessionId: id))
        #expect(await eventually { await h.engine.mcpOffAsked(id) == nil })
    }

    @Test func withNothingTurnedOffASessionIsNotAsked() async throws {
        let agent = Self.agent(listing: Self.servers([(Self.gmail, .needsAuth)]))
        let h = try await Self.harness([agent])
        defer { h.cleanup() }
        let events = await h.subscribe()
        let id = try await h.start()
        #expect(await eventually { events.messages.contains { if case .sessionCatalog(let c) = $0 { !c.mcp.isEmpty } else { false } } })
        #expect(await h.engine.mcpOffAsked(id) == nil)
        #expect(agent.calls.performed.isEmpty)
    }

    @Test func aCodexSessionIsNeverToggled() async throws {
        let agent = Self.agent(listing: Self.servers([(Self.gmail, .needsAuth)]))
        let h = try await Self.harness([agent])
        defer { h.cleanup() }
        _ = await h.engine.handle(.setMcpServersOff(agent: .claude, names: [Self.gmail], off: true))
        let events = await h.subscribe()
        let id = try await h.start(agent: .codex)
        #expect(await eventually { events.messages.contains { if case .sessionCatalog(let c) = $0 { !c.mcp.isEmpty } else { false } } })
        // A change while it runs does not reach it either.
        _ = await h.engine.handle(.setMcpServersOff(agent: .claude, names: [Self.gmail], off: false))
        #expect(await h.engine.mcpOffAsked(id) == nil)
        #expect(agent.calls.performed.isEmpty)
    }

    @Test func aRefusedToggleIsNotTriedAgainInTheSameLaunch() async throws {
        let log = DriveLog()
        let agent = Self.agent(listing: Self.servers([(Self.gmail, .needsAuth)]))
        agent.outputs[.mcpToggle] = nil
        let drivers = ComposeDrivers([agent])
        let h = try await EngineHarness(scripts: [:], drivers: drivers.drivers, log: log.sink)
        defer { h.cleanup() }
        try h.config.save(to: h.paths.config)
        _ = await h.engine.handle(.setMcpServersOff(agent: .claude, names: [Self.gmail], off: true))
        try await h.start()
        #expect(await eventually { Self.toggles(agent).count == 1 && Self.lists(agent) >= 2 })
        #expect(await eventually { log.contains("refused to turn 1 MCP server(s) off") })
        agent.emit(.mcp(Self.servers([(Self.gmail, .needsAuth), ("other", .connected)])))
        _ = await h.engine.handle(.setMcpServersOff(agent: .claude, names: ["other"], off: true))
        #expect(await eventually { Self.toggles(agent).count == 2 })
        #expect(Self.toggles(agent).last == .mcpToggle(server: "other", enabled: false))
    }

    // MARK: Running sessions

    @Test func onlyLiveSessionsThatListTheServerAreToggledAndACatalogAsksOnce() async throws {
        let quiet = ComposeAgent()
        quiet.greeting = [.catalog(Self.catalog()), .catalog(Self.catalog())]
        quiet.outputs = [.mcpList: .mcp([])]
        let log = DriveLog()
        let listing = Self.agent(listing: Self.servers([(Self.gmail, .needsAuth)]))
        listing.outputs[.mcpToggle] = nil
        let drivers = ComposeDrivers([quiet, listing])
        let h = try await EngineHarness(scripts: [:], drivers: drivers.drivers, log: log.sink)
        defer { h.cleanup() }
        try h.config.save(to: h.paths.config)
        _ = await h.engine.handle(.setMcpServersOff(agent: .claude, names: ["x"], off: true))
        // A session stored but not running, one that lists nothing, and one that lists the server.
        try h.addSession(id: "stored-only")
        let quietId = try await h.start()
        #expect(await eventually { Self.lists(quiet) == 1 })
        let listingId = try await h.start()
        #expect(await eventually { await h.engine.mcpOffAsked(quietId)?.listed == true })
        #expect(await eventually { await h.engine.mcpOffAsked(listingId)?.listed == true && Self.lists(listing) >= 1 })
        // Two catalogs in one launch: asked once.
        #expect(Self.lists(quiet) == 1)
        _ = await h.engine.handle(.setMcpServersOff(agent: .claude, names: [Self.gmail], off: true))
        #expect(await eventually { log.contains("refused to turn 1 MCP server(s) off") })
        _ = await h.engine.handle(.setMcpServersOff(agent: .claude, names: [Self.gmail], off: false))
        // Back on, refused by the agent too: logged, nothing else.
        #expect(await eventually { log.contains("refused to turn 1 MCP server(s) on") })
        #expect(Self.toggles(quiet).isEmpty)
        #expect(Self.toggles(listing) == [.mcpToggle(server: Self.gmail, enabled: false), .mcpToggle(server: Self.gmail, enabled: true)])
    }

    /// MCP3: back on re-enables only what Octopod turned off in that launch; off never touches a
    /// server that is already off; a name that was not off turns nothing on.
    @Test func onlyWhatOctopodTurnedOffIsTurnedBackOn() async throws {
        let listing = Self.agent(listing: Self.servers([(Self.gmail, .needsAuth), (Self.drive, .disabled), ("files", .connected)]))
        let h = try await Self.harness([listing])
        defer { h.cleanup() }
        let events = await h.subscribe()
        let id = try await h.start()
        #expect(await eventually { events.messages.contains { if case .sessionCatalog(let c) = $0 { !c.mcp.isEmpty } else { false } } })
        _ = await h.engine.handle(.setMcpServersOff(agent: .claude, names: [Self.gmail, Self.drive], off: true))
        #expect(await eventually { Self.toggles(listing) == [.mcpToggle(server: Self.gmail, enabled: false)] })
        #expect(await h.engine.mcpOffAsked(id)?.sent == [Self.gmail])
        _ = await h.engine.handle(.setMcpServersOff(agent: .claude, names: [Self.gmail, Self.drive], off: false))
        #expect(await eventually { Self.toggles(listing).count == 2 })
        #expect(Self.toggles(listing).last == .mcpToggle(server: Self.gmail, enabled: true))
        // "files" was never off: turning it on sends nothing. The next change shows nothing came between.
        _ = await h.engine.handle(.setMcpServersOff(agent: .claude, names: ["files"], off: false))
        _ = await h.engine.handle(.setMcpServersOff(agent: .claude, names: [Self.gmail], off: true))
        #expect(await eventually { Self.toggles(listing).count == 3 })
        #expect(Self.toggles(listing) == [
            .mcpToggle(server: Self.gmail, enabled: false), .mcpToggle(server: Self.gmail, enabled: true),
            .mcpToggle(server: Self.gmail, enabled: false),
        ])
    }

    /// MCP3: a failed first `mcp_status` is logged and asked once more on the next catalog.
    @Test func aFailedAskIsTriedOnceMoreOnTheNextCatalog() async throws {
        let log = DriveLog()
        let agent = ComposeAgent()
        agent.greeting = [.catalog(Self.catalog())]
        let drivers = ComposeDrivers([agent])
        let h = try await EngineHarness(scripts: [:], drivers: drivers.drivers, log: log.sink)
        defer { h.cleanup() }
        try h.config.save(to: h.paths.config)
        _ = await h.engine.handle(.setMcpServersOff(agent: .claude, names: [Self.gmail], off: true))
        let id = try await h.start()
        #expect(await eventually { await h.engine.mcpOffAsked(id)?.listFailures == 1 })
        #expect(log.contains("asking a session for its MCP servers failed") && Self.lists(agent) == 1)
        #expect(await h.engine.mcpOffAsked(id)?.listed == false)
        agent.emit(.catalog(Self.catalog()))
        #expect(await eventually { await h.engine.mcpOffAsked(id)?.listFailures == 2 })
        let listed = await h.engine.mcpOffAsked(id)?.listed
        #expect(Self.lists(agent) == 2 && listed == true)
        // A third catalog asks no more.
        agent.emit(.catalog(Self.catalog()))
        agent.emit(.mcp(Self.servers([("files", .connected)])))
        #expect(await eventually { await h.engine.mcpOffAsked(id) != nil && Self.lists(agent) == 2 })
        for _ in 0..<20 { await Task.yield() }
        #expect(Self.lists(agent) == 2)
    }

    @Test func aChangeReachesRunningSessionsThatListTheServer() async throws {
        let listing = Self.agent(listing: Self.servers([(Self.gmail, .needsAuth), ("files", .connected)]))
        let other = Self.agent(listing: Self.servers([("files", .connected)]))
        let h = try await Self.harness([listing, other])
        defer { h.cleanup() }
        let events = await h.subscribe()
        try await h.start()
        try await h.start()
        #expect(await eventually { events.messages.filter { if case .sessionCatalog(let c) = $0 { !c.mcp.isEmpty } else { false } }.count >= 2 })
        _ = await h.engine.handle(.setMcpServersOff(agent: .claude, names: [Self.gmail], off: true))
        #expect(await eventually { Self.toggles(listing) == [.mcpToggle(server: Self.gmail, enabled: false)] && Self.lists(listing) == 1 })
        // Back on, live.
        _ = await h.engine.handle(.setMcpServersOff(agent: .claude, names: [Self.gmail], off: false))
        #expect(await eventually { Self.toggles(listing).last == .mcpToggle(server: Self.gmail, enabled: true) })
        #expect(Self.toggles(other).isEmpty)
        // Off again: sent again, though this launch turned it off before.
        _ = await h.engine.handle(.setMcpServersOff(agent: .claude, names: [Self.gmail], off: true))
        #expect(await eventually { Self.toggles(listing).count == 3 })
    }
}
