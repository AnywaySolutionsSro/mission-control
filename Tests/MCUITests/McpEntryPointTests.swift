import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// MCP1: the ways into the MCP servers sheet: a project page's header, Settings › Agents (the
/// user's own servers), and a session's MCP panel ("Manage servers…", "Open again").
@MainActor
struct McpEntryPointTests {
    let sent = SentMessages()

    func model() -> AppModel {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now }, ports: PortsModel(opener: RecordingOpener()))
        let sent = sent
        model.onSend = { sent.record($0) }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.apply(hostFeatures: [.structuredSessions, .mcpServers])
        return model
    }

    @Test func eachEntryPointOpensItsSheet() throws {
        let model = model()
        let page = ProjectPageStore(projectPath: "/Users/me/code/atelier", name: "atelier", budget: nil)
        ProjectHeader(model: model, page: page).mcpServers()
        #expect(model.mcp.sheet == McpSheet(agent: .claude, projectPath: "/Users/me/code/atelier"))
        let session = try #require(model.sessionRows.first { $0.id == "s-21c9" })
        let view = SessionView(model: model, session: session, host: nil)
        #expect(view.manageMcpAction != nil)
        view.manageMcp()
        #expect(model.mcp.sheet == McpSheet(agent: .codex, projectPath: "/Users/me/code/billing-api"))
        view.reopenMcpPage()
        #expect(sent.all.allSatisfy { if case .listMcpServers = $0 { true } else { false } })
        model.apply(.reconnecting(attempt: 1))
        #expect(view.manageMcpAction == nil)
    }

    @Test func settingsOpensTheUsersOwnServers() throws {
        let model = AgentFixtures.model(sent: sent)
        model.apply(hostFeatures: [.structuredSessions, .mcpServers])
        let row = try #require(model.agentSettingsRows().first)
        AgentSettingsCard(model: model, row: row).mcpServers()
        #expect(model.mcp.sheet == McpSheet(agent: row.agent, projectPath: nil))
        #expect(sent.all.last == .listMcpServers(agent: row.agent, projectPath: nil))
    }
}
