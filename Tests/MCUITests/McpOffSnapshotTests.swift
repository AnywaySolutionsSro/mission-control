import AppKit
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

/// MCP2, dark and light: the sheet's **Use in Octopod** switches with a claude.ai connector
/// turned off (dimmed, "Off in Octopod", and its claude.ai hint), the sign-in banner with
/// **Don't ask for these**, and the session's MCP panel with a server off in Octopod.
@MainActor
@Suite(.snapshots(record: .missing))
struct McpOffSnapshotTests {
    static let servers = [
        McpServerEntry(name: "files", scope: .local, transport: .stdio, command: "npx", args: ["-y", "example-server"], state: .connected, toolCount: 12, signInSession: "s-e5d2"),
        McpServerEntry(name: "claude.ai Gmail", scope: .unknown, transport: .http, url: "https://gmail.mcp.example.com/mcp", state: .needsAuth),
        McpServerEntry(name: "claude.ai Google Drive", scope: .unknown, transport: .http, url: "https://drive.mcp.example.com/mcp", state: .needsAuth),
        McpServerEntry(name: "corp", scope: .unknown, transport: .http, url: "https://corp.example.com/mcp", state: .unknown),
    ]

    func model() -> AppModel {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now }, ports: PortsModel(opener: RecordingOpener()))
        model.onSend = { _ in }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.apply(hostFeatures: [.structuredSessions, .mcpServers, .mcpUseInOctopod])
        model.apply(.mcpServersOff(McpServersOff(agent: .claude, names: ["claude.ai Gmail"])))
        return model
    }

    @Test func theSheetShowsEachServersSwitchAndAConnectorTurnedOff() {
        let model = model()
        model.mcp.open(McpSheet(agent: .claude, projectPath: "/projects/example"))
        model.mcp.apply(.mcpServers(McpServerList(agent: .claude, projectPath: "/projects/example", servers: Self.servers)))
        assertAppearances(of: McpServersSheet(model: model), size: McpServersSheet.size, named: "mcp-sheet-use")
    }

    @Test func codexsSheetHasNoSwitch() {
        let model = model()
        model.mcp.open(McpSheet(agent: .codex, projectPath: nil))
        model.mcp.apply(.mcpServers(McpServerList(agent: .codex, projectPath: nil, servers: [Self.servers[0]])))
        assertAppearances(of: McpServersSheet(model: model), size: McpServersSheet.size, named: "mcp-sheet-use-codex")
    }

    @Test func theBannerOffersDontAskForThese() {
        let actions = SessionBannerActions(openInTerminal: {}, signIn: {}, openMcp: {}, resume: {}, dontAskMcp: {})
        let view = SessionBanners(
            banners: [.mcpNeedsAuth(["claude.ai Google Drive", "claude.ai Google Calendar"])], agent: .claude, now: Fixtures.now,
            actions: actions, trailingGap: 0, onDismiss: { _ in })
            .frame(width: 720)
            .padding(Metrics.md)
            .background(Palette.canvas)
        assertAppearances(of: view, size: CGSize(width: 760, height: 100), named: "mcp-banner-dont-ask")
    }

    @Test func thePanelDimsAServerOffInOctopod() {
        let servers = [
            PanelServer(name: "files", state: .connected, toolCount: 12), PanelServer(name: "claude.ai Gmail", state: .disabled, toolCount: nil),
            PanelServer(name: "claude.ai Google Drive", state: .needsAuth, toolCount: nil),
        ]
        let panel = McpPanel(servers: servers, signIn: nil, onSignIn: { _ in }, offInOctopod: ["claude.ai Gmail"])
            .padding(Metrics.lg)
            .frame(width: SessionPanelSheet.size.width, height: 220, alignment: .topLeading)
            .background(Palette.canvas)
        assertAppearances(of: panel, size: CGSize(width: SessionPanelSheet.size.width, height: 220), named: "mcp-panel-off")
    }
}
