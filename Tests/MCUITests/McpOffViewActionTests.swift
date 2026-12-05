import AppKit
import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// MCP2: what the new controls do when pressed: the sheet's switch, the session view's
/// **Don't ask for these**, and where the banner offers it.
@MainActor
struct McpOffViewActionTests {
    let sent = SentMessages()

    func model(features: Set<HostFeature> = [.structuredSessions, .mcpServers, .mcpUseInOctopod]) -> AppModel {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now }, ports: PortsModel(opener: RecordingOpener()))
        let sent = sent
        model.onSend = { sent.record($0) }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.apply(hostFeatures: features)
        return model
    }

    @Test func theSwitchSendsTheChangeForItsServer() {
        let model = model()
        model.openMcpServers(projectPath: nil)
        let gmail = McpServerEntry(name: "claude.ai Gmail", scope: .unknown, transport: .http, state: .needsAuth)
        let row = McpServerEntryRow(model: model, server: gmail, isSelected: false)
        #expect(!row.isOff && row.agent == .claude)
        row.setUse(false)
        #expect(sent.all.last == .setMcpServersOff(agent: .claude, names: ["claude.ai Gmail"], off: true))
        #expect(row.isOff)
        row.setUse(true)
        #expect(sent.all.last == .setMcpServersOff(agent: .claude, names: ["claude.ai Gmail"], off: false))
        // Closing: the row reads Claude's set.
        model.mcp.close()
        #expect(row.agent == .claude)
    }

    @Test func theSessionViewsBannerOffersDontAskOnlyWhereItCanRun() throws {
        let model = model()
        model.undoLifetime = .seconds(60)
        model.apply(.sessionCatalog(SessionCatalog(
            sessionId: "s-e5d2", commands: [], agents: [], models: [], modes: [],
            mcp: [McpServerInfo(name: "claude.ai Gmail", state: .needsAuth, toolCount: nil)])))
        let claude = SessionView(model: model, session: try #require(model.sessionRows.first { $0.id == "s-e5d2" }), host: nil)
        #expect(claude.bannerActions.dontAskMcp != nil)
        claude.dontAskMcp()
        #expect(model.toast?.canUndo == true && model.banners(for: "s-e5d2").isEmpty)
        let codex = SessionView(model: model, session: try #require(model.sessionRows.first { $0.id == "s-21c9" }), host: nil)
        #expect(codex.bannerActions.dontAskMcp == nil)
        let old = self.model(features: [.structuredSessions, .mcpServers])
        let onOld = SessionView(model: old, session: try #require(old.sessionRows.first { $0.id == "s-e5d2" }), host: nil)
        #expect(onOld.bannerActions.dontAskMcp == nil)
    }

    @Test func theConnectorHintAndTheSwitchSayWhatTheyDo() {
        #expect(McpConnectorHint.text == "Remove it for good in claude.ai › Settings › Connectors")
        #expect(McpUseSwitch.title == "Use in Octopod")
        #expect(McpPanel.offInOctopod == "Off in Octopod")
        // A panel told of none dims none.
        #expect(McpPanel(servers: [], signIn: nil, onSignIn: { _ in }).offInOctopod.isEmpty)
    }
}
