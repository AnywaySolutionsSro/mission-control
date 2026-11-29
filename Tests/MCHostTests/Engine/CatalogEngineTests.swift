import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// Each session's catalog as the host lets it reach clients.
@Suite(.timeLimit(.minutes(1))) struct CatalogEngineTests {
    private func row(
        _ name: String, _ source: AgentCommandInfo.Source, _ route: AgentCommandInfo.Route = .passthrough, aliases: [String] = []
    ) -> AgentCommandInfo {
        AgentCommandInfo(name: name, summary: name, argumentHint: nil, aliases: aliases, source: source, route: route, changesUserConfig: false)
    }

    private func catalog(_ commands: [AgentCommandInfo], sessionId: String = "someone-else", apps: [String] = []) -> SessionCatalog {
        SessionCatalog(
            sessionId: sessionId, commands: commands, agents: ["reviewer", "reviewer", ""], models: [], modes: [.rules, .plan],
            mcp: [McpServerInfo(name: "github", state: .connected, toolCount: 3)], apps: apps)
    }

    @Test func noFileOfTheAgentsCanStandInForABuiltIn() {
        let checked = HostEngine.checked(catalog([
            row("compact", .custom), row("context", .octopod, .native(.context)), row("compact", .builtin, .passthrough, aliases: ["c"]),
            row("deploy", .custom, .native(.export)), row("lint", .skill, .ui(.model)), row("mine", .custom, aliases: ["c", "m"]),
            row("odd", .unknown, .terminal(reason: "x")), row(String(repeating: "n", count: 129), .custom), row("mine", .custom),
        ], apps: ["Linear", "Linear", "Drive"]), sessionId: "s-1", mcp: nil)
        #expect(checked.sessionId == "s-1")
        #expect(checked.commands.map(\.name) == ["context", "compact", "mine"])
        #expect(checked.commands.last?.aliases == ["m"])
        #expect(checked.agents == ["reviewer"])
        #expect(checked.apps == ["Linear", "Drive"])
        #expect(checked.modes == [.rules, .plan])
        // The servers the agent reported later win over the catalog's own.
        let servers = [McpServerInfo(name: "linear", state: .needsAuth, toolCount: nil)]
        #expect(HostEngine.checked(catalog([]), sessionId: "s-1", mcp: servers).mcp == servers)
    }

    @Test func appsAndModelsAreCleaned() {
        let models = [
            AgentModelOption(id: "opus", label: "Opus\u{202E}\u{1B}[31m", efforts: ["high", "a b"], defaultEffort: "a b"),
            AgentModelOption(id: "-bad", label: "x", efforts: [], defaultEffort: nil),
        ]
        let catalog = SessionCatalog(
            sessionId: "s", commands: [], agents: ["plan\u{0}ner"], models: models, modes: [], mcp: [],
            apps: ["Linear", "Dri\u{202E}ve", "Gi\u{7}t"])
        let checked = HostEngine.checked(catalog, sessionId: "s", mcp: nil)
        #expect(checked.apps == ["Linear"])
        #expect(checked.agents.isEmpty)
        #expect(checked.models.map(\.id) == ["opus"])
        #expect(checked.models.first?.efforts == ["high"])
        #expect(checked.models.first?.defaultEffort == nil)
        #expect(checked.models.first.map { !$0.label.contains("\u{202E}") && !$0.label.contains("\u{1B}") } == true)
    }

    @Test func everyListIsCapped() {
        let rows = (0..<(HostEngine.maxCatalogRows + 10)).map { row("c\($0)", .custom) }
        let big = SessionCatalog(
            sessionId: "s", commands: rows, agents: (0..<600).map { "a\($0)" },
            models: (0..<80).map { AgentModelOption(id: "m\($0)", label: "m", efforts: [], defaultEffort: nil) }, modes: [],
            mcp: (0..<200).map { McpServerInfo(name: "s\($0)", state: .connected, toolCount: nil) })
        let checked = HostEngine.checked(big, sessionId: "s", mcp: nil)
        #expect(checked.commands.count == HostEngine.maxCatalogRows)
        #expect(checked.agents.count == HostEngine.maxCatalogNames)
        #expect(checked.models.count == HostEngine.maxCatalogModels)
        #expect(checked.mcp.count == HostEngine.maxMcpServers)
    }

    @Test func aCatalogReachesClientsAfterItsSessionAndAgainWhenItChanges() async throws {
        let agent = ComposeAgent()
        agent.greeting = [.catalog(catalog([row("compact", .builtin)]))]
        let (h, _) = try await composeHarness([agent])
        defer { h.cleanup() }
        let events = await h.subscribe()
        let id = try await h.start()
        #expect(await events.waitFor { _ in events.catalogs.count == 1 })
        // Its session was announced first.
        let firstUpdate = events.messages.firstIndex { if case .event(_, .sessionUpdated(let s)) = $0 { s.id == id } else { false } }
        let firstCatalog = events.messages.firstIndex { if case .sessionCatalog = $0 { true } else { false } }
        #expect(try #require(firstUpdate) < #require(firstCatalog))
        #expect(events.catalogs.first?.sessionId == id)
        // The same catalog again is not sent; new MCP servers are.
        agent.emit(.catalog(catalog([row("compact", .builtin)])))
        let servers = [McpServerInfo(name: "linear", state: .needsAuth, toolCount: nil)]
        agent.emit(.mcp(servers))
        #expect(await events.waitFor { _ in events.catalogs.count == 2 })
        #expect(events.catalogs.last?.mcp == servers)
        // A client that connects later gets it after its snapshot.
        let late = await h.subscribe()
        #expect(await late.waitFor { _ in late.catalogs == [events.catalogs.last!] })
        // Servers reported before any catalog are kept for it.
        await h.engine.stopAgent(of: id)
        events.cancel()
        late.cancel()
    }

    @Test func aNewClientGetsEveryLiveCatalogInOrder() async throws {
        let (first, second) = (ComposeAgent(), ComposeAgent())
        first.greeting = [.catalog(catalog([row("compact", .builtin)]))]
        second.greeting = [.catalog(catalog([row("clear", .builtin)]))]
        let (h, _) = try await composeHarness([first, second])
        defer { h.cleanup() }
        let ids = [try await h.start(), try await h.start()]
        let late = await h.subscribe()
        #expect(await late.waitFor { _ in late.catalogs.map(\.sessionId) == ids.sorted() })
        late.cancel()
    }

    @Test func serversBeforeTheCatalogAreKeptForIt() async throws {
        let agent = ComposeAgent()
        let servers = [McpServerInfo(name: "linear", state: .failed, toolCount: nil)]
        agent.greeting = [.mcp(servers), .catalog(catalog([]))]
        let (h, _) = try await composeHarness([agent])
        defer { h.cleanup() }
        let events = await h.subscribe()
        _ = try await h.start()
        #expect(await events.waitFor { _ in events.catalogs.first?.mcp == servers })
        events.cancel()
    }
}

extension StreamRecorder {
    var catalogs: [SessionCatalog] {
        messages.compactMap { if case .sessionCatalog(let catalog) = $0 { catalog } else { nil } }
    }
}
