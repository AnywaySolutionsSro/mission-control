import AppKit
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

/// The session's panels, dark and light: MCP servers for Claude and Codex, a text answer, a
/// table, and the states before and without an answer.
@MainActor
@Suite(.snapshots(record: .missing))
struct PanelSnapshotTests {
    static let servers = PanelServer.rows([
        McpServerInfo(name: "github", state: .connected, toolCount: 12),
        McpServerInfo(name: "cloudflare", state: .needsAuth, toolCount: nil),
        McpServerInfo(name: "linear", state: .pending, toolCount: 1),
        McpServerInfo(name: "sentry", state: .failed, toolCount: 0),
        McpServerInfo(name: "figma", state: .disabled, toolCount: nil),
        McpServerInfo(name: "next", state: .unknown, toolCount: nil),
    ])

    func sheet(_ panel: SessionPanel, _ content: PanelContent?, refreshing: Bool = false, url: String? = nil, agent: AgentKind = .codex) -> SessionPanelSheet {
        SessionPanelSheet(
            panel: panel, state: PanelState(content: content, isRefreshing: refreshing, signInURL: url), agent: agent,
            onSignIn: { _ in }, onClose: {})
    }

    @Test func mcpServersForCodexWithASignInPage() {
        assertAppearances(
            of: sheet(.mcp, .servers(Self.servers), refreshing: true, url: "https://auth.example.com/oauth?client=octopod"),
            size: SessionPanelSheet.size, named: "panel-mcp-codex")
    }

    @Test func mcpServersForClaudeSignInInATerminal() {
        assertAppearances(of: sheet(.mcp, .servers(Self.servers), agent: .claude), size: SessionPanelSheet.size, named: "panel-mcp-claude")
    }

    @Test func aTextAnswerAndATable() {
        assertAppearances(
            of: sheet(.context, .text("Context: 42% of 200k tokens\nSystem prompt 8k · Tools 12k · Messages 64k")),
            size: SessionPanelSheet.size, named: "panel-text")
        assertAppearances(
            of: sheet(.rules, .table(title: "Allow", rows: [["Bash(npm test)", "project"], ["Read(**)", "user"]])),
            size: SessionPanelSheet.size, named: "panel-table")
    }

    @Test func beforeAndWithoutAnAnswerThePanelSaysSo() {
        assertAppearances(of: sheet(.hooks, nil, refreshing: true), size: SessionPanelSheet.size, named: "panel-asking")
        for state in [sheet(.hooks, nil), sheet(.memory, .done), sheet(.info, .unsupported), sheet(.usage, .text("")),
                      sheet(.rules, .table(title: "", rows: [])), sheet(.mcp, .servers([]))] {
            #expect(renderPNG(NSHostingController(rootView: state), size: SessionPanelSheet.size) != nil)
        }
    }

    @Test func aServerRowSignsInByItsExactName() {
        var names: [String] = []
        let server = PanelServer.rows([McpServerInfo(name: "cloud\u{1B}[0mflare", state: .needsAuth, toolCount: 1)])[0]
        McpServerRow(server: server, agent: .codex, onSignIn: { names.append($0) }).signIn()
        #expect(names == ["cloud\u{1B}[0mflare"])
        #expect(server.name == "cloudflare")
        #expect(McpPanel.stateText(.needsAuth) == "Needs sign-in")
        #expect(Set([McpServerInfo.State.connected, .pending, .failed, .needsAuth, .disabled, .unknown].map(McpPanel.stateText)).count == 6)
    }
}
