import AppKit
import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// MCP1: what each control of the MCP servers sheet does when pressed or typed into.
@MainActor
struct McpViewActionTests {
    static let project = "/Users/me/code/search-svc"
    let sent = SentMessages()

    static let web = McpServerEntry(
        name: "web", scope: .user, transport: .http, url: "https://mcp.example.com/mcp", state: .needsAuth, signInSession: "s-e5d2")

    func model() -> AppModel {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now }, ports: PortsModel(opener: RecordingOpener()))
        let sent = sent
        model.onSend = { sent.record($0) }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.apply(hostFeatures: [.structuredSessions, .mcpServers])
        return model
    }

    func render(_ view: some View, _ size: CGSize = McpServersSheet.size) -> Bool {
        renderPNG(NSHostingController(rootView: view.frame(width: size.width, height: size.height)), size: size) != nil
    }

    @Test func theSheetsHeaderAndRowsDoWhatTheySay() {
        let model = model()
        let shown = McpSheets(model: model).isShown
        #expect(!shown.wrappedValue)
        model.openMcpServers(projectPath: Self.project)
        #expect(shown.wrappedValue)
        // Before the list comes, the sheet says it is reading.
        #expect(render(McpServersSheet(model: model)))
        model.mcp.apply(.mcpServers(McpServerList(agent: .claude, projectPath: Self.project, servers: [Self.web])))
        model.apply(.sessionCatalog(SessionCatalog(
            sessionId: "s-e5d2", commands: [], agents: [], models: [], modes: [], mcp: [McpServerInfo(name: "web", state: .needsAuth, toolCount: nil)])))
        let row = McpServerEntryRow(model: model, server: Self.web, isSelected: false)
        row.select()
        #expect(model.mcp.selected == Self.web.id)
        row.signIn()
        #expect(sent.all.last == .runCommand(sessionId: "s-e5d2", command: .mcpLogin(server: "web")))
        row.remove()
        #expect(sent.all.last == .previewMcpChange(agent: .claude, projectPath: Self.project, change: .remove(name: "web", scope: .user)))
        row.edit()
        guard case .form = model.mcp.phase else { Issue.record("no form"); return }
        model.mcp.cancel()
        McpAgentChip(mcp: model.mcp, agent: .codex).choose()
        #expect(model.mcp.sheet?.agent == .codex)
        // A server no session can sign in: the button says why.
        let alone = McpServerEntry(name: "x", scope: .user, transport: .http, url: "https://x.example", state: .needsAuth)
        #expect(McpServerEntryRow.signInHelp(alone, agent: .codex) == "Start a Codex session in this project to sign in.")
        #expect(McpServerEntryRow.signInHelp(Self.web, agent: nil) == "Open the server’s sign-in page")
        #expect(McpServerEntryRow.noSession(nil) == "Start a Claude session in this project to sign in.")
        #expect(render(McpServerEntryRow(model: model, server: alone, isSelected: true), CGSize(width: 560, height: 90)))
        #expect(McpServerEntryRow.target(McpServerEntry(name: "p", scope: .user, transport: .stdio, state: .unknown)) == "''")
        #expect(McpServerEntryRow.target(McpServerEntry(name: "a", scope: .user, transport: .sse, state: .unknown)) == " (SSE)")
        shown.wrappedValue = true
        #expect(model.mcp.sheet != nil)
        shown.wrappedValue = false
        #expect(model.mcp.sheet == nil)
    }

    @Test func theFormsControlsEditTheDraft() throws {
        let model = model()
        model.openMcpServers(projectPath: Self.project)
        model.mcp.beginAdd()
        func form() throws -> McpServerFormView {
            guard case .form(let draft) = model.mcp.phase else { throw CancellationError() }
            return McpServerFormView(mcp: model.mcp, draft: draft)
        }
        try form().bind(\.name).wrappedValue = "files"
        #expect(try form().draft.name == "files" && form().bind(\.name).wrappedValue == "files")
        try form().pickScope(.user)
        try form().pickTransport(.http)
        #expect(try form().draft.scope == .user && form().draft.transport == .http)
        McpChoiceChip(title: "Program", isSelected: false, value: McpTransport.stdio, pick: try form().pickTransport).choose()
        #expect(try form().draft.transport == .stdio)
        McpAddSettingButton(form: try form(), path: \.env).add()
        let blank = try #require(try form().draft.env.first)
        let row = McpSettingRow(form: try form(), path: \.env, setting: blank, namePlaceholder: "API_TOKEN")
        row.field(\.name).wrappedValue = "API_TOKEN"
        #expect(try form().draft.env.first?.name == "API_TOKEN" && row.field(\.name).wrappedValue == "")
        McpSettingRow(form: try form(), path: \.env, setting: try #require(try form().draft.env.first), namePlaceholder: "").remove()
        #expect(try form().draft.env.isEmpty)
        // The form draws with a row of each kind.
        try form().bind(\.command).wrappedValue = "npx"
        McpAddSettingButton(form: try form(), path: \.env).add()
        #expect(render(McpServersSheet(model: model)))
    }

    @Test func aRemovalIsConfirmedInRed() {
        let model = model()
        model.openMcpServers(projectPath: nil)
        let removal = McpChangePreview(
            token: UUID(), agent: .claude, projectPath: nil, change: .remove(name: "web", scope: .user), directory: "/",
            commands: [["claude", "mcp", "remove", "-s", "user", "web"]], input: nil, expiresAt: Fixtures.now)
        model.mcp.apply(.mcpChangePreview(removal))
        #expect(McpChangeConfirmView.isRemoval(removal.change) && McpChangeConfirmView.title(removal.change) == "Remove web")
        #expect(render(McpServersSheet(model: model)))
    }

    @Test func theEntryPointsDrawForAStudioThatServesThem() throws {
        let model = model()
        #expect(model.mcpServersUnavailable == nil)
        let page = ProjectPageStore(projectPath: Self.project, name: "search-svc", budget: nil)
        #expect(render(ProjectHeader(model: model, page: page), CGSize(width: 900, height: 80)))
        let agents = AgentFixtures.model(sent: sent)
        agents.apply(hostFeatures: [.structuredSessions, .mcpServers])
        let row = try #require(agents.agentSettingsRows().first)
        #expect(render(AgentSettingsCard(model: agents, row: row), CGSize(width: 560, height: 260)))
    }

    @Test func theSheetDrawsItsNoticesFailuresAndSignInsAndTakesKeys() async {
        let model = model()
        model.openMcpServers(projectPath: Self.project)
        #expect(render(McpSheets(model: model).sheet()))
        // An empty list the host sent, then one it could not read, then a refusal.
        model.mcp.apply(.mcpServers(McpServerList(agent: .claude, projectPath: Self.project, servers: [])))
        #expect(!model.mcp.isLoading && render(McpServersSheet(model: model)))
        model.mcp.apply(.mcpServers(McpServerList(agent: .claude, projectPath: Self.project, servers: [], failure: "unreadable")))
        model.mcp.failed(RequestName.previewMcpChange, "refused")
        #expect(render(McpServersSheet(model: model)))
        // The list's keys are the model's.
        let list = McpServerListView(model: model)
        #expect(list.handle(FakeKeyPress(key: KeyEquivalent("r"), modifiers: [])) == .handled)
        #expect(list.handle(FakeKeyPress(key: KeyEquivalent("q"), modifiers: [])) == .ignored)
        // A row whose sign-in page came, with Open again.
        model.apply(.sessionCatalog(SessionCatalog(
            sessionId: "s-e5d2", commands: [], agents: [], models: [], modes: [], mcp: [McpServerInfo(name: "web", state: .needsAuth, toolCount: nil)])))
        model.signInMcpServer(Self.web)
        model.apply(.commandOutput(sessionId: "s-e5d2", command: .mcpLogin, output: .openURL("https://auth.example.com/x")))
        let row = McpServerEntryRow(model: model, server: Self.web, isSelected: false)
        #expect(render(row, CGSize(width: 560, height: 160)))
        row.reopen()
        #expect(model.mcpSignIn(for: Self.web)?.opening == .opening)
    }

    @Test func runningAChangeFromTheModelSendsItsToken() {
        let model = model()
        model.openMcpServers(projectPath: nil)
        let preview = McpChangePreview(
            token: UUID(), agent: .claude, projectPath: nil, change: .remove(name: "web", scope: .user), directory: "/",
            commands: [["claude", "mcp", "remove", "-s", "user", "web"]], input: nil, expiresAt: Fixtures.now)
        model.mcp.apply(.mcpChangePreview(preview))
        model.mcp.confirm()
        // No presence key on this Mac: sent at once, without a proof.
        #expect(sent.all.last == .confirmMcpChange(token: preview.token, proof: nil))
        model.mcp.apply(.mcpChangeResult(McpChangeResult(agent: .claude, projectPath: nil, serverName: "web", succeeded: true, message: "Removed web.")))
        #expect(model.mcp.notice == McpNotice(succeeded: true, text: "Removed web.") && render(McpServersSheet(model: model)))
    }

    @Test func aSettingRowChangesOnlyItself() throws {
        let model = model()
        model.openMcpServers(projectPath: Self.project)
        model.mcp.beginAdd()
        guard case .form(var draft) = model.mcp.phase else { return }
        draft.env = [McpDraftSetting(name: "A"), McpDraftSetting(name: "B")]
        model.mcp.update(draft)
        let form = McpServerFormView(mcp: model.mcp, draft: draft)
        McpSettingRow(form: form, path: \.env, setting: draft.env[1], namePlaceholder: "").field(\.value).wrappedValue = "b"
        guard case .form(let after) = model.mcp.phase else { return }
        #expect(after.env.map(\.value) == ["", "b"] && after.env.map(\.name) == ["A", "B"])
    }

    @Test func nothingIsAskedWithoutASheetOrASignIn() {
        let model = model()
        model.mcp.refresh()
        model.mcp.submit()
        model.openMcpPage("https://auth.example.com/x", sessionId: "s-e5d2")
        #expect(sent.all.isEmpty && model.panels.signIn(sessionId: "s-e5d2") == nil)
    }
}
