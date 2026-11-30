import AppKit
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

/// MCP1: the MCP servers sheet, dark and light: the list with its states and actions, the add
/// form with a problem, and the confirmation of the exact commands.
@MainActor
@Suite(.snapshots(record: .missing))
struct McpSheetSnapshotTests {
    static let project = "/projects/example"

    static let servers = [
        McpServerEntry(name: "files", scope: .local, transport: .stdio, command: "npx", args: ["-y", "example-server"], envNames: ["API_TOKEN"], state: .connected, toolCount: 12, signInSession: "s-e5d2"),
        McpServerEntry(name: "web", scope: .user, transport: .http, url: "https://mcp.example.com/mcp", headerNames: ["Authorization"], state: .needsAuth, signInSession: "s-e5d2"),
        McpServerEntry(name: "shared", scope: .project, transport: .sse, url: "https://shared.example.com/sse", state: .pending),
        McpServerEntry(name: "broken", scope: .project, transport: .stdio, command: "/usr/bin/false", state: .failed, issue: "CONNECTION_CLOSED: Connection closed"),
        McpServerEntry(name: "corp", scope: .unknown, transport: .http, url: "https://corp.example.com/mcp", state: .unknown),
    ]

    func model(_ phase: (McpServersModel) -> Void = { _ in }) -> AppModel {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now }, ports: PortsModel(opener: RecordingOpener()))
        model.onSend = { _ in }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.apply(hostFeatures: [.structuredSessions, .mcpServers])
        model.mcp.open(McpSheet(agent: .claude, projectPath: Self.project))
        model.mcp.apply(.mcpServers(McpServerList(agent: .claude, projectPath: Self.project, servers: Self.servers)))
        phase(model.mcp)
        return model
    }

    @Test func theListShowsEachServersScopeStateAndActions() {
        assertAppearances(of: McpServersSheet(model: model()), size: McpServersSheet.size, named: "mcp-sheet-list")
    }

    @Test func theFormSaysWhatIsWrong() {
        let filled = model { mcp in
            mcp.beginAdd()
            guard case .form(var draft) = mcp.phase else { return }
            draft.name = "-files"
            draft.command = "npx"
            draft.args = "-y\nexample-server"
            draft.env = [McpDraftSetting(name: "API_TOKEN", value: "x")]
            mcp.update(draft)
        }
        assertAppearances(of: McpServersSheet(model: filled), size: McpServersSheet.size, named: "mcp-sheet-form")
    }

    @Test func theConfirmationShowsTheExactCommandsMasked() {
        let preview = McpChangePreview(
            token: UUID(uuidString: "00000000-0000-0000-0000-0000000000C1")!, agent: .claude, projectPath: Self.project,
            change: .replace(name: "web", scope: .user, with: McpServerSpec(name: "web", scope: .user, transport: .http, url: "https://mcp.example.com/mcp")),
            directory: Self.project, commands: [["claude", "mcp", "remove", "-s", "user", "web"], ["claude", "mcp", "add-json", "-s", "user", "web", "-"]],
            input: #"{"headers":{"Authorization":"•••"},"type":"http","url":"https://mcp.example.com/mcp"}"#, expiresAt: Fixtures.now)
        let confirming = model { $0.apply(.mcpChangePreview(preview)) }
        assertAppearances(of: McpServersSheet(model: confirming), size: McpServersSheet.size, named: "mcp-sheet-confirm")
        // While it runs, and the user's own servers in Settings.
        let running = model { mcp in
            mcp.apply(.mcpChangePreview(preview))
            mcp.sendProven = { _, _, _, _ in }
            mcp.confirm()
        }
        #expect(renderPNG(NSHostingController(rootView: McpServersSheet(model: running)), size: McpServersSheet.size) != nil)
        #expect(McpSheetHeader.subtitle(nil) == McpServersSheet.userSubtitle)
        #expect(McpChangeConfirmView.title(.add(McpServerSpec(name: "a", scope: .user, transport: .stdio))) == "Add a")
        #expect(McpChangeConfirmView.explanation(McpChangePreview(
            token: UUID(), agent: .codex, projectPath: nil, change: .remove(name: "a", scope: .user), directory: "/", commands: [], input: nil,
            expiresAt: Fixtures.now)).hasPrefix("Octopod runs Codex’s own CLI to remove"))
    }

    @Test func eachRowSaysWhatItRunsOrReaches() {
        #expect(McpServerEntryRow.target(Self.servers[0]) == "npx -y example-server")
        #expect(McpServerEntryRow.target(Self.servers[1]) == "https://mcp.example.com/mcp (HTTP)")
        #expect(McpServerEntryRow.target(McpServerEntry(name: "x", scope: .unknown, transport: .unknown, state: .unknown)) == "")
        #expect(McpServerEntryRow.stateText(.unknown, live: false) == "Not checked" && McpServerEntryRow.stateText(.unknown, live: true) == "Unknown")
        #expect(Set(McpScope.allCases.map(McpServerEntryRow.scopeText) + [McpServerEntryRow.scopeText(.unknown)]).count == 4)
        #expect(Set(McpTransport.allCases.map(McpServerFormView.kindText) + [McpServerFormView.kindText(.unknown)]).count == 4)
        #expect(McpServerEntryRow.noSession(.codex) == "Start a Codex session in this project to sign in.")
        // A Codex form, an SSE address, and an edit draw too.
        let codex = model { mcp in
            mcp.show(agent: .codex)
            mcp.beginAdd()
            guard case .form(var draft) = mcp.phase else { return }
            draft.transport = .http
            mcp.update(draft)
        }
        let edit = model { $0.beginEdit(Self.servers[1]) }
        for sheet in [codex, edit] {
            #expect(renderPNG(NSHostingController(rootView: McpServersSheet(model: sheet)), size: McpServersSheet.size) != nil)
        }
    }
}
