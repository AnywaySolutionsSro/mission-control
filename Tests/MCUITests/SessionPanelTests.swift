import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// The session's panels (spec §8): each opens at once on its last known content, asks the
/// agent again, and shows the answer sanitized and bounded, or why none came. Also the MCP
/// sign-in.
@MainActor
struct SessionPanelTests {
    static let claude = "s-e5d2"
    static let codex = "s-21c9"
    let sent = SentMessages()
    let clock = TestClock()
    let opener = RecordingOpener()

    func makeModel(open id: String = SessionPanelTests.claude) -> AppModel {
        let (sent, clock, opener) = (sent, clock, opener)
        // A page that comes opens in this Mac's browser: never the real one in a test.
        let model = AppModel(now: clock.date, clock: { clock.date }, ports: PortsModel(opener: opener))
        model.onSend = { sent.record($0) }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.show(.sessions)
        model.select(session: id)
        return model
    }

    var commands: [SessionCommand] {
        sent.all.compactMap { if case .runCommand(_, let command, _, _) = $0 { command } else { nil } }
    }

    static func catalog(_ sessionId: String, mcp: [McpServerInfo]) -> SessionCatalog {
        SessionCatalog(sessionId: sessionId, commands: [], agents: [], models: [], modes: [], mcp: mcp)
    }

    // MARK: Panels

    @Test func everyPanelRunsItsOwnCommandAndTakesItsOwnOutput() {
        #expect(SessionPanel.allCases.map(\.runCommand) == [
            .mcpList, .context, .usage, .permissionRules, .hooks, .memoryFiles, .status,
        ])
        for panel in SessionPanel.allCases {
            #expect(SessionPanel(command: panel.runCommand.name) == panel)
            #expect(!panel.title.isEmpty && !panel.detail.isEmpty && !panel.symbol.isEmpty)
        }
        #expect(SessionPanel(command: .compact) == nil)
        #expect(SessionPanel(command: .unknown) == nil)
    }

    /// Spec §8a: a panel opens with its last known content at once and refreshes when the
    /// output arrives; it never waits empty on the host once it has shown something.
    @Test func aPanelOpensAtOnceOnItsLastContentAndRefreshes() {
        let model = makeModel()
        model.open(.context, sessionId: Self.claude)
        #expect(commands == [.context])
        #expect(model.panels.open == .init(sessionId: Self.claude, panel: .context))
        #expect(model.panels.state(.context, sessionId: Self.claude) == PanelState(
            content: nil, receivedAt: nil, requestedAt: clock.date, failure: nil))
        clock.advance(2)
        model.apply(.commandOutput(sessionId: Self.claude, command: .context, output: .text("42% used")))
        #expect(model.panels.state(.context, sessionId: Self.claude) == PanelState(
            content: .text("42% used"), receivedAt: clock.date, requestedAt: nil, failure: nil))
        model.closePanel()
        #expect(model.panels.open == nil)

        model.open(.context, sessionId: Self.claude)
        let reopened = model.panels.state(.context, sessionId: Self.claude)
        #expect(reopened.content == .text("42% used") && reopened.isRefreshing)
        model.apply(.commandOutput(sessionId: Self.claude, command: .context, output: .text("43% used")))
        #expect(model.panels.state(.context, sessionId: Self.claude).content == .text("43% used"))
    }

    /// Offline a panel shows what it had, how old it is, and asks nothing.
    @Test func offlineAPanelShowsWhatItHadAndAsksNothing() {
        let model = makeModel()
        model.open(.usage, sessionId: Self.claude)
        model.apply(.commandOutput(sessionId: Self.claude, command: .usage, output: .text("12%")))
        model.open(.usage, sessionId: Self.claude)
        model.apply(.reconnecting(attempt: 1))
        // No answer is coming on a dropped link: the refresh ends and says so.
        let state = model.panels.state(.usage, sessionId: Self.claude)
        #expect(!state.isRefreshing)
        #expect(state.failure == AppModel.offlineMessage)
        model.open(.usage, sessionId: Self.claude)
        #expect(commands == [.usage, .usage])
        let offline = model.panels.state(.usage, sessionId: Self.claude)
        #expect(offline.failure == nil && !offline.isRefreshing)
        clock.advance(180)
        #expect(SessionPanelSheet.status(offline, isOffline: true, now: clock.date) == "Last updated 3m ago · offline")
        #expect(SessionPanelSheet.status(offline, isOffline: false, now: clock.date) == nil)
        #expect(SessionPanelSheet.placeholder(.empty, isOffline: true) == SessionPanelSheet.offlineEmpty)
        #expect(model.panels.open?.panel == .usage)
        // Nothing opens for a session the host does not list.
        model.closePanel()
        model.open(.usage, sessionId: "s-nope")
        #expect(model.panels.open == nil)
    }

    @Test func theMcpPanelStartsFromTheCatalog() {
        let model = makeModel(open: Self.codex)
        model.apply(.sessionCatalog(Self.catalog(Self.codex, mcp: [McpServerInfo(name: "cloudflare", state: .needsAuth, toolCount: 3)])))
        model.open(.mcp, sessionId: Self.codex)
        let state = model.panels.state(.mcp, sessionId: Self.codex)
        #expect(state.isRefreshing)
        guard case .servers(let servers) = state.content else {
            Issue.record("the catalog's servers show at once")
            return
        }
        #expect(servers.map(\.name) == ["cloudflare"])
        // The catalog's list is not the agent's answer: it has no time of its own.
        #expect(state.receivedAt == nil)
        model.apply(.commandOutput(sessionId: Self.codex, command: .mcpList, output: .mcp([])))
        #expect(model.panels.state(.mcp, sessionId: Self.codex).content == .servers([]))
    }

    /// Outputs for a session the host no longer lists, of a command no panel shows, or of
    /// the wrong kind change nothing.
    @Test func strayOutputsAreIgnored() {
        let model = makeModel()
        let before = model.panels
        model.apply(.commandOutput(sessionId: "s-nope", command: .context, output: .text("x")))
        model.apply(.commandOutput(sessionId: Self.claude, command: .compact, output: .text("x")))
        model.apply(.commandOutput(sessionId: Self.claude, command: .context, output: .openURL("https://example.com")))
        model.apply(.commandOutput(sessionId: Self.claude, command: .rewindFiles, output: .rewindPreview(files: [], added: 0, removed: 0)))
        #expect(model.panels == before)
        #expect(model.rewind == nil)
    }

    @Test func aPanelClosesAndIsForgottenWithItsSession() {
        let model = makeModel()
        model.open(.hooks, sessionId: Self.claude)
        model.apply(.commandOutput(sessionId: Self.claude, command: .hooks, output: .done))
        model.apply(.event(seq: 2, .sessionRemoved(id: Self.claude)))
        #expect(model.panels.open == nil)
        #expect(model.panels.state(.hooks, sessionId: Self.claude).content == nil)
    }

    // MARK: Untrusted output

    @Test func outputIsSanitizedAndBounded() throws {
        #expect(PanelContent.of(.text("ok\u{1B}[31m red\u{202E}")) == .text("ok red"))
        let huge = String(repeating: "x", count: PanelContent.Limits.textBytes * 4)
        guard case .text(let cut) = try #require(PanelContent.of(.text(huge))) else { return }
        #expect(cut.utf8.count <= PanelContent.Limits.textBytes + 4)

        let rows = Array(repeating: Array(repeating: String(repeating: "c", count: 2_000), count: 40), count: 2_000)
        guard case .table(let title, let kept) = try #require(PanelContent.of(.table(title: "T\u{7}itle", rows: rows))) else { return }
        #expect(title == "Title")
        #expect(kept.count == PanelContent.Limits.rows)
        #expect(kept.allSatisfy { $0.count == PanelContent.Limits.columns })
        #expect(kept[0][0].count <= PanelContent.Limits.cell + 1)

        #expect(PanelContent.of(.done) == .done)
        #expect(PanelContent.of(.unknown) == .unsupported)
        #expect(PanelContent.of(.forked(conversationId: "c")) == nil)
    }

    @Test func serversAreBoundedOnceEachAndKeepTheirExactName() {
        let long = String(repeating: "s", count: PanelServer.maxNameBytes + 1)
        let servers = [
            McpServerInfo(name: "git\u{1B}[2Jhub", state: .connected, toolCount: -3),
            McpServerInfo(name: "git\u{1B}[2Jhub", state: .failed, toolCount: 1),
            McpServerInfo(name: "", state: .needsAuth, toolCount: nil),
            McpServerInfo(name: long, state: .needsAuth, toolCount: nil),
            McpServerInfo(name: "e\u{301}moji 🐙", state: .unknown, toolCount: nil),
        ] + (0..<300).map { McpServerInfo(name: "s\($0)", state: .connected, toolCount: 1) }
        let rows = PanelServer.rows(servers)
        #expect(rows.count == SessionCatalogStore.Limits.mcp)
        // A name sanitizing would change is not shown as another name: it is left out.
        #expect(rows[0] == PanelServer(name: "e\u{301}moji 🐙", state: .unknown, toolCount: nil))
        #expect(rows[1] == PanelServer(name: "s0", state: .connected, toolCount: 1))
        #expect(PanelServer.rows([McpServerInfo(name: "n", state: .connected, toolCount: -3)])[0].toolCount == 0)
    }

    // MARK: MCP sign-in

    @Test func codexSignsInThroughItsProtocolAndShowsThePage() {
        let model = makeModel(open: Self.codex)
        model.apply(.sessionCatalog(Self.catalog(Self.codex, mcp: [
            McpServerInfo(name: "cloudflare", state: .needsAuth, toolCount: nil),
            McpServerInfo(name: "github", state: .connected, toolCount: 4),
        ])))
        // Not listed yet: the panel is not open.
        model.signInMcp(server: "cloudflare", sessionId: Self.codex)
        model.open(.mcp, sessionId: Self.codex)
        // Only a listed server that needs it.
        model.signInMcp(server: "github", sessionId: Self.codex)
        model.signInMcp(server: "cloud", sessionId: Self.codex)
        model.signInMcp(server: "cloudflare", sessionId: Self.codex)
        #expect(commands == [.mcpList, .mcpLogin(server: "cloudflare")])
        #expect(model.mcpSignIn(sessionId: Self.codex) == McpSignIn(server: "cloudflare", page: .waiting, sentAt: clock.date))
        // An answer to another command is not the page.
        model.apply(.commandOutput(sessionId: Self.codex, command: .context, output: .openURL("https://evil.example.com")))
        #expect(model.mcpSignIn(sessionId: Self.codex)?.page == .waiting)
        model.apply(.commandOutput(
            sessionId: Self.codex, command: .mcpLogin, output: .openURL("https://auth.example.com/x?y=1")))
        #expect(model.mcpSignIn(sessionId: Self.codex)?.page == .page(host: "auth.example.com", url: "https://auth.example.com/x?y=1"))
        // A second page does not replace the first.
        model.apply(.commandOutput(sessionId: Self.codex, command: .mcpLogin, output: .openURL("https://other.example.com")))
        #expect(model.mcpSignIn(sessionId: Self.codex)?.page == .page(host: "auth.example.com", url: "https://auth.example.com/x?y=1"))
        // The next server list ends it.
        model.apply(.commandOutput(sessionId: Self.codex, command: .mcpList, output: .mcp([
            McpServerInfo(name: "cloudflare", state: .needsAuth, toolCount: nil)])))
        #expect(model.mcpSignIn(sessionId: Self.codex) == nil)
        // Offline, nothing is sent.
        model.apply(.reconnecting(attempt: 1))
        model.signInMcp(server: "cloudflare", sessionId: Self.codex)
        #expect(commands.count == 2)
    }

    /// A sign-in in progress ends with its session.
    @Test func aSignInGoesWithItsSession() {
        let model = makeModel(open: Self.codex)
        model.apply(.sessionCatalog(Self.catalog(Self.codex, mcp: [McpServerInfo(name: "cf", state: .needsAuth, toolCount: nil)])))
        model.open(.mcp, sessionId: Self.codex)
        model.signInMcp(server: "cf", sessionId: Self.codex)
        #expect(model.mcpSignIn(sessionId: Self.codex)?.page == .waiting)
        model.apply(.event(seq: 5, .sessionRemoved(id: Self.claude)))
        #expect(model.mcpSignIn(sessionId: Self.codex)?.page == .waiting)
        model.apply(.event(seq: 6, .sessionRemoved(id: Self.codex)))
        #expect(model.mcpSignIn(sessionId: Self.codex) == nil)
    }

    @Test func claudeSignsInInATerminal() {
        let model = makeModel()
        model.apply(.sessionCatalog(Self.catalog(Self.claude, mcp: [McpServerInfo(name: "cloudflare", state: .needsAuth, toolCount: nil)])))
        model.open(.mcp, sessionId: Self.claude)
        model.signInMcp(server: "cloudflare", sessionId: Self.claude)
        #expect(model.panels.open == nil)
        #expect(sent.all.last == .openInTerminal(sessionId: Self.claude, interrupt: false, proof: nil))
        // A Studio without `mcpServers` cannot sign Claude in through the protocol.
        #expect(model.mcpSignInTitle(for: .claude) == "Sign in in terminal")
        #expect(model.mcpSignInTitle(for: .codex) == "Sign in")
    }

    @Test func anUnknownAgentSignsInNowhere() {
        let model = makeModel()
        let odd = SessionInfo(id: "s-u", name: "odd-u", projectPath: "/p", status: .idle, lastActivity: Fixtures.now, task: nil, agent: .unknown)
        model.apply(.sessionUpdated(odd))
        model.apply(.sessionCatalog(Self.catalog("s-u", mcp: [McpServerInfo(name: "m", state: .needsAuth, toolCount: nil)])))
        model.open(.mcp, sessionId: "s-u")
        model.signInMcp(server: "m", sessionId: "s-u")
        #expect(commands == [.mcpList])
    }

    /// A page is accepted only after this client asked for one, and shown only when it is a
    /// plain https page; it goes when its server no longer needs a sign-in.
    @Test func aSignInPageNeedsAnAskAndAPlainHttpsAddress() {
        let model = makeModel(open: Self.codex)
        model.apply(.sessionCatalog(Self.catalog(Self.codex, mcp: [McpServerInfo(name: "cf", state: .needsAuth, toolCount: nil)])))
        model.open(.mcp, sessionId: Self.codex)
        model.apply(.commandOutput(sessionId: Self.codex, command: .mcpLogin, output: .openURL("https://auth.example.com")))
        #expect(model.mcpSignIn(sessionId: Self.codex) == nil)
        model.signInMcp(server: "cf", sessionId: Self.codex)
        model.apply(.commandOutput(sessionId: Self.codex, command: .mcpLogin, output: .openURL("http://auth.example.com")))
        #expect(model.mcpSignIn(sessionId: Self.codex)?.page == .unreadable)
        // The server signed in: the sign-in is over.
        model.apply(.commandOutput(sessionId: Self.codex, command: .mcpList, output: .mcp([
            McpServerInfo(name: "cf", state: .connected, toolCount: 2)])))
        #expect(model.mcpSignIn(sessionId: Self.codex) == nil)
    }

    @Test func onlyPlainHttpsPagesAreShown() {
        let good = "https://auth.example.com/oauth?client=octopod&state=x"
        #expect(McpSignIn.page(from: good) == .page(host: "auth.example.com", url: good))
        let bad = [
            "http://auth.example.com", "https://user:pw@auth.example.com", "https://user@auth.example.com",
            "https:///path", "javascript:alert(1)", "file:///etc/passwd", "https://auth.example.com/\u{1B}[2J",
            "https://auth.example.com/\u{202E}x", "https://auth.example.com/a b", "https://é.example.com", "",
            "https://auth.example.com/" + String(repeating: "a", count: McpSignIn.maxURLBytes),
            "https://auth.example.com\\@evil.example.com/", "https://auth.example.com/a\\b", "https://auth_x.example.com/",
            "https://[::1]/", "https://auth.example.com%2F/",
        ]
        for raw in bad {
            #expect(McpSignIn.page(from: raw) == .unreadable, "\(raw)")
        }
    }

    // MARK: No answer

    /// A refresh the host refuses or never answers ends, and says why; the last content stays.
    @Test func aRefreshWithoutAnAnswerEndsAndSaysWhy() {
        let model = makeModel()
        model.open(.hooks, sessionId: Self.claude)
        model.apply(.error("not available"))
        let refused = model.panels.state(.hooks, sessionId: Self.claude)
        #expect(!refused.isRefreshing)
        #expect(refused.failure == AppModel.hostErrorMessage)
        #expect(SessionPanelSheet.placeholder(refused, isOffline: false) == AppModel.hostErrorMessage)

        model.apply(.commandOutput(sessionId: Self.claude, command: .hooks, output: .table(title: "", rows: [["a"]])))
        model.open(.hooks, sessionId: Self.claude)
        #expect(SessionPanelSheet.status(model.panels.state(.hooks, sessionId: Self.claude), isOffline: false, now: clock.date)
            == SessionPanelSheet.updating)
        clock.advance(AppModel.commandAnswerWindow - 1)
        model.tick()
        #expect(model.panels.state(.hooks, sessionId: Self.claude).isRefreshing)
        clock.advance(1)
        model.tick()
        let late = model.panels.state(.hooks, sessionId: Self.claude)
        #expect(!late.isRefreshing && late.failure == AppModel.noAnswerMessage)
        #expect(late.content == .table(title: "", rows: [["a"]]))
        #expect(SessionPanelSheet.status(late, isOffline: false, now: clock.date) == AppModel.noAnswerMessage)
        // A failed update is said as a warning; any other status quietly.
        #expect(SessionPanelSheet.statusColor(late) == Palette.warning)
        #expect(SessionPanelSheet.statusColor(.empty) == Palette.textTertiary)
        #expect(SessionPanelSheet.placeholder(.empty, isOffline: false) == SessionPanelSheet.empty)
        #expect(SessionPanelSheet.placeholder(PanelState(content: nil, receivedAt: nil, requestedAt: clock.date, failure: nil),
                                              isOffline: false) == SessionPanelSheet.asking)
    }

    /// A sign-in page that never comes ends: on the host's error, or after the answer window.
    @Test func aSignInPageThatNeverComesEnds() {
        let model = makeModel(open: Self.codex)
        model.apply(.sessionCatalog(Self.catalog(Self.codex, mcp: [McpServerInfo(name: "cf", state: .needsAuth, toolCount: nil)])))
        model.open(.mcp, sessionId: Self.codex)
        model.signInMcp(server: "cf", sessionId: Self.codex)
        model.apply(.error("not available"))
        #expect(model.mcpSignIn(sessionId: Self.codex)?.page == .failed(AppModel.hostErrorMessage))
        // A page after that is not taken.
        model.apply(.commandOutput(sessionId: Self.codex, command: .mcpLogin, output: .openURL("https://auth.example.com")))
        #expect(model.mcpSignIn(sessionId: Self.codex)?.page == .failed(AppModel.hostErrorMessage))
        model.signInMcp(server: "cf", sessionId: Self.codex)
        clock.advance(AppModel.commandAnswerWindow - 1)
        model.tick()
        #expect(model.mcpSignIn(sessionId: Self.codex)?.page == .waiting)
        clock.advance(1)
        model.tick()
        #expect(model.mcpSignIn(sessionId: Self.codex)?.page == .failed(AppModel.noAnswerMessage))
    }
}
