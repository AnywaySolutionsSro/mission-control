import AppKit
import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// MCP1 fix round 1 on the client: a sign-in page names the one port it may forward and
/// opens only on a click; arguments read back from text are checked by the user; a cut
/// server is not edited; a cancelled confirmation is discarded; the confirmation shows all
/// of what runs, or does not run it.
@MainActor
struct McpClientFixTests {
    static let page = "https://auth.example.com/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A43117%2Fcallback"
    let sent = SentMessages()
    let opener = RecordingOpener()

    func model() -> AppModel {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now }, ports: PortsModel(opener: opener))
        let sent = sent
        model.onSend = { sent.record($0) }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.apply(hostFeatures: [.structuredSessions, .mcpServers])
        return model
    }

    // MARK: I4

    @Test func claudesPageMustReturnToThePortClaudeWaitsOn() {
        #expect(McpSignIn.claudePage(Self.page, callbackPort: 43117).forward == 43117)
        let otherSession = "https://auth.example.com/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A5173%2Fcallback"
        #expect(McpSignIn.claudePage(otherSession, callbackPort: 43117) == (.unreadable, nil))
        #expect(McpSignIn.claudePage(Self.page, callbackPort: nil) == (.unreadable, nil))
        #expect(McpSignIn.claudePage("https://claude.ai/connect/x", callbackPort: nil) == (.page(host: "claude.ai", url: "https://claude.ai/connect/x"), nil))
        #expect(McpSignIn.claudePage("http://auth.example.com/x", callbackPort: nil) == (.unreadable, nil))
        #expect(McpSignIn.codexPage(Self.page).forward == 43117 && McpSignIn.codexPage("http://x.example") == (.unreadable, nil))
    }

    @Test func aPageThatSendsTheBrowserElsewhereIsNeitherShownNorOpened() {
        let model = model()
        model.apply(.sessionCatalog(SessionCatalog(
            sessionId: "s-e5d2", commands: [], agents: [], models: [], modes: [], mcp: [McpServerInfo(name: "web", state: .needsAuth, toolCount: nil)])))
        let web = McpServerEntry(name: "web", scope: .user, transport: .http, state: .needsAuth, signInSession: "s-e5d2")
        model.signInMcpServer(web)
        let elsewhere = "https://auth.example.com/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A5173%2Fcallback"
        model.apply(.commandOutput(sessionId: "s-e5d2", command: .mcpLogin, output: .signInPage(url: elsewhere, callbackPort: 43117)))
        #expect(model.mcpSignIn(for: web)?.page == .unreadable && model.mcpSignIn(for: web)?.forwardPort == nil)
        model.openMcpPage(sessionId: "s-e5d2")
        #expect(opener.opened.isEmpty)
        // A page for a command that did not ask, and an answer nobody waits for, are not taken.
        model.apply(.commandOutput(sessionId: "s-e5d2", command: .context, output: .signInPage(url: Self.page, callbackPort: 43117)))
        #expect(ShownCommandOutput.content(of: .signInPage(url: Self.page, callbackPort: 43117)) == .done("The command ran."))
        #expect(PanelContent.of(.signInPage(url: Self.page, callbackPort: nil)) == nil)
    }

    // MARK: I2

    static let readBack = McpServerEntry(
        name: "files", scope: .local, transport: .stdio, command: "npx", args: ["-y", "my", "tool"], envNames: ["K"], state: .connected,
        argsFromText: true)

    @Test func argumentsReadBackFromTextMustBeCheckedBeforeTheyAreSaved() throws {
        var draft = McpServerDraft(agent: .claude, editing: Self.readBack)
        #expect(draft.argsNeedCheck && draft.problem == McpServerDraft.argsCheckProblem && draft.change == nil)
        draft.confirmArgs()
        #expect(!draft.argsNeedCheck && draft.problem == nil)
        var changed = McpServerDraft(agent: .claude, editing: Self.readBack)
        changed.args = "-y\nmy tool"
        #expect(!changed.argsNeedCheck && changed.spec.args == ["-y", "my tool"])
        // Codex's arguments come as a list: nothing to check. Nor for an address server.
        #expect(!McpServerDraft(agent: .codex, editing: McpServerEntry(name: "c", scope: .user, transport: .stdio, command: "x", args: ["a"], state: .unknown)).argsNeedCheck)
        let model = model()
        model.openMcpServers(projectPath: "/Users/me/code/search-svc")
        model.mcp.beginEdit(Self.readBack)
        #expect(model.mcp.editing == Self.readBack)
        McpArgsCheck(mcp: model.mcp).confirm()
        guard case .form(let confirmed) = model.mcp.phase else { Issue.record("no form"); return }
        #expect(!confirmed.argsNeedCheck)
        model.mcp.cancel()
        model.mcp.confirmArgs()
        // A server that was cut when read is not edited at all.
        model.mcp.beginEdit(McpServerEntry(name: "cut", scope: .user, transport: .stdio, command: "x", state: .unknown, isCut: true))
        #expect(model.mcp.phase == .list)
    }

    @Test func codexAddressesTakeABearerVariableByName() {
        var draft = McpServerDraft(agent: .codex, projectScoped: false)
        draft.name = "web"
        draft.transport = .http
        draft.url = "https://mcp.example.com/mcp"
        #expect(draft.offersBearerToken && draft.spec.bearerTokenEnvVar == nil)
        draft.bearerTokenEnvVar = " WEB_TOKEN "
        #expect(draft.spec.bearerTokenEnvVar == "WEB_TOKEN" && draft.problem == nil)
        let edit = McpServerDraft(agent: .codex, editing: McpServerEntry(
            name: "web", scope: .user, transport: .http, url: "https://x.example", state: .unknown, bearerTokenEnvVar: "T"))
        #expect(edit.bearerTokenEnvVar == "T")
        #expect(!McpServerDraft(agent: .claude, projectScoped: true).offersBearerToken)
    }

    // MARK: M3, M6, I5

    static func preview(
        _ change: McpChange, agent: AgentKind = .claude, commands: [[String]] = [["claude", "mcp", "x"]], input: String? = nil, path: String? = nil
    ) -> McpChangePreview {
        McpChangePreview(token: UUID(), agent: agent, projectPath: path, change: change, directory: "/", commands: commands, input: input, expiresAt: Fixtures.now)
    }

    @Test func aConfirmationLeftIsDiscardedOnTheHost() {
        let model = model()
        model.openMcpServers(projectPath: nil)
        let shown = Self.preview(.remove(name: "web", scope: .user))
        model.mcp.apply(.mcpChangePreview(shown))
        sent.clear()
        model.mcp.cancel()
        #expect(sent.all == [.discardMcpChange(token: shown.token)] && model.mcp.phase == .list)
        // R3: closing the sheet on a confirmation discards it too; closing a list sends nothing.
        let again = Self.preview(.remove(name: "web", scope: .user))
        model.mcp.apply(.mcpChangePreview(again))
        sent.clear()
        model.mcp.close()
        #expect(sent.all == [.discardMcpChange(token: again.token)] && model.mcp.sheet == nil)
        model.openMcpServers(projectPath: nil)
        sent.clear()
        model.mcp.close()
        #expect(sent.all.isEmpty)
    }

    @Test func theConfirmationRunsOnlyWhatItShowsInFull() {
        let plain = Self.preview(.remove(name: "web", scope: .user), commands: [["claude", "mcp", "remove", "-s", "user", "web"]], input: #"{"a":"b"}"#)
        #expect(McpChangeConfirmView.shown(plain) == (["claude mcp remove -s user web"], #"{"a":"b"}"#, true))
        let hidden = Self.preview(.remove(name: "web", scope: .user), commands: [["claude", "mcp", "remove", "we\u{202E}b"]])
        #expect(!McpChangeConfirmView.shown(hidden).complete)
        let long = Self.preview(.remove(name: "web", scope: .user), input: String(repeating: "a", count: McpChangeConfirmView.maxShown + 1))
        #expect(!McpChangeConfirmView.shown(long).complete)
        let model = model()
        model.openMcpServers(projectPath: nil)
        model.mcp.apply(.mcpChangePreview(hidden))
        #expect(renderPNG(NSHostingController(rootView: McpServersSheet(model: model)), size: McpServersSheet.size) != nil)
    }

    @Test func codexsCommandLineValuesAreDisclosedAndAnEditShowsBeforeAndAfter() {
        let env = McpServerSpec(name: "f", scope: .user, transport: .stdio, command: "npx", env: [McpSetting(name: "K", value: nil)])
        #expect(McpChangeConfirmView.passesValuesOnCommandLine(Self.preview(.add(env), agent: .codex)))
        #expect(McpChangeConfirmView.passesValuesOnCommandLine(Self.preview(.replace(name: "f", scope: .user, with: env), agent: .codex)))
        #expect(!McpChangeConfirmView.passesValuesOnCommandLine(Self.preview(.add(env), agent: .claude)))
        #expect(!McpChangeConfirmView.passesValuesOnCommandLine(Self.preview(.remove(name: "f", scope: .user), agent: .codex)))
        let web = McpServerSpec(name: "w", scope: .user, transport: .http, url: "https://x.example")
        #expect(!McpChangeConfirmView.passesValuesOnCommandLine(Self.preview(.add(web), agent: .codex)))
        #expect(McpChangeConfirmView.runKind(.remove(name: "f", scope: .user)) == .deny && McpChangeConfirmView.runKind(.add(env)) == .primary)
        #expect(McpChangeConfirmView.target(McpServerSpec(name: "f", scope: .user, transport: .stdio, command: "npx", args: ["-y", "a b"])) == "npx -y 'a b'")
        let model = model()
        model.openMcpServers(projectPath: "/Users/me/code/search-svc", agent: .codex)
        let before = McpServerEntry(name: "f", scope: .user, transport: .stdio, command: "npx", envNames: ["K"], state: .connected)
        model.mcp.beginEdit(before)
        model.mcp.apply(.mcpChangePreview(Self.preview(.replace(name: "f", scope: .user, with: env), agent: .codex, path: "/Users/me/code/search-svc")))
        guard case .confirm = model.mcp.phase else { Issue.record("no confirmation"); return }
        #expect(model.mcp.editing == before)
        #expect(renderPNG(NSHostingController(rootView: McpServersSheet(model: model)), size: McpServersSheet.size) != nil)
        // The form says it too, with the read-back flag and the token variable.
        model.mcp.cancel()
        model.mcp.beginEdit(McpServerEntry(name: "f", scope: .user, transport: .stdio, command: "x", args: ["a"], envNames: ["K"], state: .connected, argsFromText: true))
        #expect(renderPNG(NSHostingController(rootView: McpServersSheet(model: model)), size: McpServersSheet.size) != nil)
        model.mcp.cancel()
        model.mcp.beginAdd()
        guard case .form(var draft) = model.mcp.phase else { return }
        draft.transport = .http
        model.mcp.update(draft)
        #expect(renderPNG(NSHostingController(rootView: McpServersSheet(model: model)), size: McpServersSheet.size) != nil)
        #expect(McpServerEntryRow.cutHelp.contains("can't write it back"))
        let cut = McpServerEntry(name: "cut", scope: .user, transport: .stdio, command: "x", state: .connected, isCut: true)
        #expect(renderPNG(NSHostingController(rootView: McpServerEntryRow(model: model, server: cut, isSelected: false)), size: CGSize(width: 560, height: 90)) != nil)
    }

    @Test func aPageOpeningThatEndsAfterTheSignInLeavesNothing() async {
        let model = model()
        model.apply(.sessionCatalog(SessionCatalog(
            sessionId: "s-e5d2", commands: [], agents: [], models: [], modes: [], mcp: [McpServerInfo(name: "web", state: .needsAuth, toolCount: nil)])))
        let web = McpServerEntry(name: "web", scope: .user, transport: .http, state: .needsAuth, signInSession: "s-e5d2")
        model.signInMcpServer(web)
        model.apply(.commandOutput(sessionId: "s-e5d2", command: .mcpLogin, output: .signInPage(url: "https://claude.ai/connect/x", callbackPort: nil)))
        model.openMcpPage(sessionId: "s-e5d2")
        model.panels = model.panels.with(signIn: nil, sessionId: "s-e5d2")
        for _ in 0..<50 where opener.opened.isEmpty { try? await Task.sleep(for: .milliseconds(2)) }
        try? await Task.sleep(for: .milliseconds(20))
        #expect(opener.opened.count == 1 && model.panels.signIn(sessionId: "s-e5d2") == nil)
    }
}
