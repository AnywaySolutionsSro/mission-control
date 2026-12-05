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

    static let now = Fixtures.now

    func sheet(
        _ panel: SessionPanel, _ content: PanelContent?, refreshing: Bool = false, signIn: McpSignIn? = nil,
        agent: AgentKind = .codex, failure: String? = nil, offline: Bool = false
    ) -> SessionPanelSheet {
        let state = PanelState(
            content: content, receivedAt: Self.now.addingTimeInterval(-120), requestedAt: refreshing ? Self.now : nil,
            failure: failure)
        return SessionPanelSheet(
            panel: panel, state: state, agent: agent, signIn: signIn, signInTitle: agent == .claude ? "Sign in in terminal" : "Sign in",
            isOffline: offline, now: Self.now, onSignIn: { _ in }, onClose: {}, onOpenMcp: {})
    }

    @Test func mcpServersForCodexWithASignInPage() {
        assertAppearances(
            of: sheet(.mcp, .servers(Self.servers), refreshing: true, signIn: McpSignIn(
                server: "cloudflare", page: .page(host: "auth.example.com", url: "https://auth.example.com/oauth?client=octopod"), sentAt: Self.now)),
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
        assertAppearances(
            of: sheet(.context, .text("Context: 42%"), failure: AppModel.noAnswerMessage), size: SessionPanelSheet.size,
            named: "panel-no-answer")
        assertAppearances(of: sheet(.context, .text("Context: 42%"), offline: true), size: SessionPanelSheet.size, named: "panel-offline")
        let waiting = McpSignIn(server: "cf", page: .waiting, sentAt: Self.now)
        let unreadable = McpSignIn(server: "cf", page: .unreadable, sentAt: Self.now)
        for state in [sheet(.hooks, nil), sheet(.memory, .done), sheet(.info, .unsupported), sheet(.usage, .text("")),
                      sheet(.rules, .table(title: "", rows: [])), sheet(.mcp, .servers([])),
                      sheet(.mcp, .servers(Self.servers), signIn: waiting), sheet(.mcp, .servers(Self.servers), signIn: unreadable),
                      sheet(.hooks, nil, failure: AppModel.hostErrorMessage),
                      sheet(.mcp, .servers(Self.servers), signIn: McpSignIn(server: "cf", page: .failed(AppModel.noAnswerMessage), sentAt: Self.now))] {
            #expect(renderPNG(NSHostingController(rootView: state), size: SessionPanelSheet.size) != nil)
        }
    }

    @Test func aServerRowSignsInByItsExactName() {
        var names: [String] = []
        let server = PanelServer.rows([McpServerInfo(name: "cloudflare", state: .needsAuth, toolCount: 1)])[0]
        McpServerRow(server: server, onSignIn: { names.append($0) }).signIn()
        #expect(names == ["cloudflare"])
        #expect(McpPanel.stateText(.needsAuth) == "Needs sign-in")
        #expect(Set([McpServerInfo.State.connected, .pending, .failed, .needsAuth, .disabled, .unknown].map(McpPanel.stateText)).count == 6)
    }
}
