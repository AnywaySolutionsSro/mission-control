import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// MCP1: the MCP servers sheet's entry points, signing a server in through its session with
/// the page opened in this Mac's browser, and the sheet's keys. No test opens a real browser:
/// the model's opener records.
@MainActor
struct AppModelMcpTests {
    static let claude = "s-e5d2"
    static let codex = "s-21c9"
    static let project = "/Users/me/code/search-svc"
    let sent = SentMessages()
    let clock = TestClock()
    let opener = RecordingOpener()

    func makeModel(features: Set<HostFeature> = [.structuredSessions, .mcpServers]) -> AppModel {
        let (sent, clock, opener) = (sent, clock, opener)
        let model = AppModel(now: clock.date, clock: { clock.date }, ports: PortsModel(opener: opener))
        model.onSend = { sent.record($0) }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.apply(hostFeatures: features)
        return model
    }

    static func catalog(_ sessionId: String, mcp: [McpServerInfo]) -> SessionCatalog {
        SessionCatalog(sessionId: sessionId, commands: [], agents: [], models: [], modes: [], mcp: mcp)
    }

    static let web = McpServerEntry(
        name: "web", scope: .user, transport: .http, url: "https://mcp.example.com/mcp", state: .needsAuth, signInSession: claude)

    var commands: [SessionCommand] {
        sent.all.compactMap { if case .runCommand(_, let command, _, _) = $0 { command } else { nil } }
    }

    /// Waits for the page's opening (a task of the model's) to settle.
    func settled(_ model: AppModel, _ sessionId: String) async {
        for _ in 0..<200 where model.panels.signIn(sessionId: sessionId)?.opening == .opening || model.panels.signIn(sessionId: sessionId)?.opening == nil {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    @Test func theSheetNeedsALinkAndAStudioThatServesIt() {
        let old = makeModel(features: [.structuredSessions])
        #expect(old.mcpServersUnavailable == AppModel.mcpOldHost)
        old.openMcpServers(projectPath: Self.project)
        #expect(old.mcp.sheet == nil && old.toast?.message == AppModel.mcpOldHost && sent.all.isEmpty)
        let model = makeModel()
        #expect(model.mcpServersUnavailable == nil)
        model.openMcpServers(projectPath: Self.project, agent: .unknown)
        #expect(model.mcp.sheet == McpSheet(agent: .claude, projectPath: Self.project))
        #expect(sent.all.last == .listMcpServers(agent: .claude, projectPath: Self.project))
        model.openMcpServers(forSession: Self.codex)
        #expect(model.mcp.sheet == McpSheet(agent: .codex, projectPath: "/Users/me/code/billing-api"))
        model.openMcpServers(forSession: "nope")
        #expect(model.mcp.sheet?.agent == .codex)
        model.apply(.reconnecting(attempt: 1))
        #expect(model.mcpServersUnavailable == AppModel.mcpOffline)
    }

    @Test func aServerSignsInThroughItsSessionAndItsPageOpensHere() async {
        let model = makeModel()
        model.apply(.sessionCatalog(Self.catalog(Self.claude, mcp: [McpServerInfo(name: "web", state: .needsAuth, toolCount: nil)])))
        #expect(model.mcpState(of: Self.web) == .needsAuth)
        // No session, or one that is gone: nothing is asked.
        model.signInMcpServer(McpServerEntry(name: "web", scope: .user, transport: .http, state: .needsAuth))
        model.signInMcpServer(McpServerEntry(name: "web", scope: .user, transport: .http, state: .needsAuth, signInSession: "gone"))
        #expect(commands.isEmpty)
        model.signInMcpServer(Self.web)
        #expect(commands == [.mcpLogin(server: "web")])
        #expect(model.mcpSignIn(for: Self.web)?.page == .waiting)
        #expect(model.mcpSignIn(for: McpServerEntry(name: "other", scope: .user, transport: .http, state: .needsAuth, signInSession: Self.claude)) == nil)
        let page = "https://auth.example.com/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A43117%2Fcallback"
        model.apply(.commandOutput(sessionId: Self.claude, command: .mcpLogin, output: .signInPage(url: page, callbackPort: 43117)))
        // Shown, never opened by itself (I4).
        #expect(opener.opened.isEmpty && model.mcpSignIn(for: Self.web)?.opening == nil)
        #expect(model.mcpSignIn(for: Self.web)?.forwardPort == 43117)
        model.openMcpPage(sessionId: Self.claude)
        await settled(model, Self.claude)
        // On the Studio (no forwarder) it just opens.
        #expect(opener.opened == [URL(string: page)!])
        #expect(model.mcpSignIn(for: Self.web)?.opening == .opened(forwardedPort: nil))
        model.openMcpPage(sessionId: Self.claude)
        await settled(model, Self.claude)
        #expect(opener.opened.count == 2)
        model.openMcpPage(sessionId: Self.codex)
        // Once the catalog says it is in, its state follows.
        model.apply(.sessionCatalog(Self.catalog(Self.claude, mcp: [McpServerInfo(name: "web", state: .connected, toolCount: 3)])))
        #expect(model.mcpState(of: Self.web) == .connected)
        #expect(model.mcpState(of: McpServerEntry(name: "web", scope: .user, transport: .http, state: .failed)) == .failed)
        // Connected now: a second ask sends nothing.
        model.signInMcpServer(Self.web)
        #expect(commands.count == 1)
    }

    @Test func claudeSignsInWithoutATerminalWhenTheStudioServesIt() {
        let model = makeModel()
        model.apply(.sessionCatalog(Self.catalog(Self.claude, mcp: [McpServerInfo(name: "web", state: .needsAuth, toolCount: nil)])))
        model.open(.mcp, sessionId: Self.claude)
        model.signInMcp(server: "web", sessionId: Self.claude)
        #expect(commands == [.mcpList, .mcpLogin(server: "web")])
        #expect(!sent.all.contains { if case .openInTerminal = $0 { true } else { false } })
        #expect(model.mcpSignInTitle(for: .claude) == "Sign in")
        // The open panel follows the catalog's servers.
        model.apply(.sessionCatalog(Self.catalog(Self.claude, mcp: [McpServerInfo(name: "web", state: .connected, toolCount: 2)])))
        #expect(model.panels.state(.mcp, sessionId: Self.claude).content == .servers([PanelServer(name: "web", state: .connected, toolCount: 2)]))
        model.apply(.sessionCatalog(Self.catalog(Self.claude, mcp: [McpServerInfo(name: "web", state: .connected, toolCount: 2)])))
        // A panel that shows something else is left alone.
        model.apply(.sessionCatalog(Self.catalog(Self.codex, mcp: [McpServerInfo(name: "x", state: .connected, toolCount: 2)])))
        #expect(model.panels.state(.mcp, sessionId: Self.codex).content == nil)
        // Opening the sheet closes the panel.
        model.openMcpServers(forSession: Self.claude)
        #expect(model.panels.open == nil)
    }

    /// The inspector's Sign in works without the panel ever opened: it opens the panel, from
    /// the catalog's list, so the sign-in page shows, and starts the sign-in there.
    @Test func theInspectorsSignInOpensThePanelAndSignsIn() {
        let model = makeModel()
        model.apply(.sessionCatalog(Self.catalog(Self.claude, mcp: [McpServerInfo(name: "web", state: .needsAuth, toolCount: nil)])))
        #expect(model.panels.state(.mcp, sessionId: Self.claude).content == nil)
        model.signInMcpFromInspector(server: "web", sessionId: Self.claude)
        #expect(model.panels.open?.panel == .mcp && model.panels.open?.sessionId == Self.claude)
        #expect(commands == [.mcpList, .mcpLogin(server: "web")])
        model.signInMcpFromInspector(server: "web", sessionId: "s-nope")
        #expect(commands.count == 2)
    }

    /// A dropped link or a confirmation that could not be written: the sheet leaves Run.
    @Test func aLostLinkOrAFailedSendLeavesARunningChange() {
        let model = makeModel()
        model.openMcpServers(projectPath: Self.project)
        let preview = McpServersModelTests.preview(.remove(name: "files", scope: .local), path: Self.project)
        model.mcp.sendProven = { _, _, _, _ in }
        model.apply(.mcpChangePreview(preview))
        model.mcp.confirm()
        #expect(model.mcp.phase == .running(preview))
        model.apply(.reconnecting(attempt: 1))
        #expect(model.mcp.phase == .list && model.mcp.notice?.text == McpServersModel.unansweredNotice && !model.mcp.isLoading)
        model.apply(.connected)
        model.apply(.mcpChangePreview(preview))
        model.mcp.confirm()
        model.sendFailed(.confirmMcpChange(token: preview.token, proof: nil))
        #expect(model.mcp.phase == .list && model.mcp.notice?.text == McpServersModel.unansweredNotice)
    }

    @Test func thePageOfABadAddressIsNotOpened() async {
        let model = makeModel()
        model.apply(.sessionCatalog(Self.catalog(Self.codex, mcp: [McpServerInfo(name: "cf", state: .needsAuth, toolCount: nil)])))
        model.open(.mcp, sessionId: Self.codex)
        model.signInMcp(server: "cf", sessionId: Self.codex)
        model.apply(.commandOutput(sessionId: Self.codex, command: .mcpLogin, output: .openURL("http://auth.example.com")))
        try? await Task.sleep(for: .milliseconds(20))
        #expect(opener.opened.isEmpty && model.mcpSignIn(sessionId: Self.codex)?.page == .unreadable)
        model.openMcpPage(sessionId: Self.codex)
        #expect(opener.opened.isEmpty)
    }

    @Test func theSheetsKeysAreTheCatalogs() {
        let model = makeModel()
        #expect(!model.mcpKey(.character("n")))
        model.openMcpServers(projectPath: Self.project)
        model.mcp.apply(.mcpServers(McpServerList(agent: .claude, projectPath: Self.project, servers: [
            McpServerEntry(name: "files", scope: .local, transport: .stdio, command: "npx", state: .connected), Self.web,
        ])))
        sent.clear()
        #expect(model.mcpKey(.character("j")) && model.mcp.selectedServer?.name == "web")
        #expect(model.mcpKey(.character("k")) && model.mcp.selectedServer?.name == "files")
        #expect(model.mcpKey(.character("r")) && sent.all == [.listMcpServers(agent: .claude, projectPath: Self.project)])
        #expect(model.mcpKey(.delete))
        #expect(sent.all.last == .previewMcpChange(agent: .claude, projectPath: Self.project, change: .remove(name: "files", scope: .local)))
        #expect(model.mcpKey(.character("s")))
        #expect(model.mcpKey(.character("e")))
        guard case .form = model.mcp.phase else { Issue.record("no form"); return }
        #expect(!model.mcpKey(.character("n")))
        model.mcp.cancel()
        #expect(model.mcpKey(.character("n")))
        model.mcp.cancel()
        #expect(!model.mcpKey(.character("q")) && !model.mcpKey(KeyInput(key: "\r", modifiers: .command)))
        #expect(model.mcpKey(.character("a")) && model.mcp.sheet?.agent == .codex)
        #expect(model.mcpKey(.character("a")) && model.mcp.sheet?.agent == .claude)
        #expect(model.mcpKey(.escape) && model.mcp.sheet == nil)
        #expect(McpServerListView.hints.contains("E edit") && McpServerListView.hints.contains("⌫ remove"))
    }

    @Test func theHostsRefusalOfAnMcpRequestIsTheSheetsNotAToast() {
        let model = makeModel()
        model.openMcpServers(projectPath: Self.project)
        model.apply(.failure(HostError(.refused, message: "unknown project", subject: HostErrorSubject(request: RequestName.listMcpServers))))
        #expect(model.toast == nil && model.mcp.notice?.text == "unknown project" && !model.mcp.isLoading)
        model.apply(.failure(HostError(.refused, message: "other", subject: HostErrorSubject(request: RequestName.decide))))
        #expect(model.toast?.message == "other")
    }
}
