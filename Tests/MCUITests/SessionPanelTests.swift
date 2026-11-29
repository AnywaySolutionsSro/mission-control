import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// The session's panels (spec §8): each opens at once on its last known content, asks the
/// agent again, and shows the answer sanitized and bounded. Also the MCP sign-in, Stop on
/// background work, rewind (a dry run first) and fork.
@MainActor
struct SessionPanelTests {
    static let claude = "s-e5d2"
    static let codex = "s-21c9"
    let sent = SentMessages()

    func makeModel(open id: String = SessionPanelTests.claude) -> AppModel {
        let sent = sent
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.onSend = { sent.record($0) }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.show(.sessions)
        model.select(session: id)
        return model
    }

    var commands: [SessionCommand] {
        sent.all.compactMap { if case .runCommand(_, let command, _) = $0 { command } else { nil } }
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
        #expect(model.panels.state(.context, sessionId: Self.claude) == PanelState(content: nil, isRefreshing: true, signInURL: nil))
        model.apply(.commandOutput(sessionId: Self.claude, command: .context, output: .text("42% used")))
        #expect(model.panels.state(.context, sessionId: Self.claude).content == .text("42% used"))
        #expect(!model.panels.state(.context, sessionId: Self.claude).isRefreshing)
        model.closePanel()
        #expect(model.panels.open == nil)

        model.open(.context, sessionId: Self.claude)
        let reopened = model.panels.state(.context, sessionId: Self.claude)
        #expect(reopened.content == .text("42% used") && reopened.isRefreshing)
        model.apply(.commandOutput(sessionId: Self.claude, command: .context, output: .text("43% used")))
        #expect(model.panels.state(.context, sessionId: Self.claude).content == .text("43% used"))
    }

    @Test func offlineAPanelShowsWhatItHadAndAsksNothing() {
        let model = makeModel()
        model.open(.usage, sessionId: Self.claude)
        model.apply(.reconnecting(attempt: 1))
        // No answer is coming on a dropped link.
        #expect(!model.panels.state(.usage, sessionId: Self.claude).isRefreshing)
        model.open(.usage, sessionId: Self.claude)
        #expect(commands == [.usage])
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
        #expect(servers.map(\.rawName) == ["cloudflare"])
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
        #expect(rows[0] == PanelServer(name: "github", rawName: "git\u{1B}[2Jhub", state: .connected, toolCount: 0))
        #expect(rows[1].rawName == "e\u{301}moji 🐙")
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
        model.apply(.commandOutput(
            sessionId: Self.codex, command: .mcpLogin, output: .openURL("https://auth.example.com/x\u{1B}[0m?y=1")))
        #expect(model.panels.state(.mcp, sessionId: Self.codex).signInURL == "https://auth.example.com/x?y=1")
        // Offline, nothing is sent.
        model.apply(.reconnecting(attempt: 1))
        model.signInMcp(server: "cloudflare", sessionId: Self.codex)
        #expect(commands.count == 2)
    }

    @Test func claudeSignsInInATerminal() {
        let model = makeModel()
        model.apply(.sessionCatalog(Self.catalog(Self.claude, mcp: [McpServerInfo(name: "cloudflare", state: .needsAuth, toolCount: nil)])))
        model.open(.mcp, sessionId: Self.claude)
        model.signInMcp(server: "cloudflare", sessionId: Self.claude)
        #expect(model.panels.open == nil)
        #expect(sent.all.last == .openInTerminal(sessionId: Self.claude, interrupt: false, proof: nil))
        #expect(McpPanel.signInTitle(for: .claude) == "Sign in in terminal")
        #expect(McpPanel.signInTitle(for: .codex) == "Sign in")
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

    // MARK: Stop, rewind, fork

    @Test func stopSendsStopTaskForATaskTheSessionReports() {
        let model = makeModel()
        let info = model.sessions.first { $0.id == Self.claude }!
        model.apply(.sessionUpdated(info.with(backgroundTasks: [BackgroundTaskInfo(id: "bixb61na7", kind: .shell, summary: "npm run dev")])))
        model.stopBackgroundTask("other", sessionId: Self.claude)
        model.stopBackgroundTask("bixb61na7", sessionId: Self.claude)
        #expect(commands == [.stopTask(id: "bixb61na7")])
        model.apply(.reconnecting(attempt: 1))
        model.stopBackgroundTask("bixb61na7", sessionId: Self.claude)
        #expect(commands.count == 1)
    }

    @Test func rewindingFilesAsksForADryRunFirst() {
        let model = makeModel()
        model.rewindFiles(to: "u-1", sessionId: Self.claude)
        #expect(commands == [.rewindFiles(itemId: "u-1", dryRun: true)])
        // No yes before the preview.
        model.confirmRewindFiles()
        #expect(commands.count == 1)
        let files = (0..<60).map { "Sources/F\($0).swift" } + ["evil\u{1B}[31m.swift"]
        model.apply(.commandOutput(sessionId: Self.claude, command: .rewindFiles, output: .rewindPreview(files: files, added: -4, removed: 9)))
        let preview = model.rewind?.preview
        #expect(preview?.files.count == RewindRequest.maxFiles)
        #expect(preview?.moreFiles == 11)
        #expect(preview?.added == 0 && preview?.removed == 9)
        // A second preview does not replace the one shown.
        model.apply(.commandOutput(sessionId: Self.claude, command: .rewindFiles, output: .rewindPreview(files: [], added: 0, removed: 0)))
        #expect(model.rewind?.preview == preview)
        model.confirmRewindFiles()
        #expect(commands.last == .rewindFiles(itemId: "u-1", dryRun: false))
        #expect(model.rewind == nil)
    }

    @Test func aRewindIsDroppedWhenCancelledOrItsSessionGoes() {
        let model = makeModel()
        model.rewindFiles(to: "u-1", sessionId: Self.claude)
        model.cancelRewind()
        #expect(model.rewind == nil)
        model.rewindFiles(to: "u-1", sessionId: Self.claude)
        model.apply(.commandOutput(sessionId: Self.claude, command: .rewindFiles, output: .rewindPreview(files: ["a"], added: 1, removed: 0)))
        model.apply(.reconnecting(attempt: 1))
        model.confirmRewindFiles()
        #expect(commands == [.rewindFiles(itemId: "u-1", dryRun: true), .rewindFiles(itemId: "u-1", dryRun: true)])
        model.apply(.connected)
        model.rewindFiles(to: "u-2", sessionId: Self.claude)
        model.apply(.event(seq: 3, .sessionRemoved(id: Self.claude)))
        #expect(model.rewind == nil)
        model.rewindFiles(to: "u-2", sessionId: Self.claude)
        #expect(model.rewind == nil)
    }

    @Test func forkAndRewindConversationSendOneCommandEach() {
        let model = makeModel()
        model.fork(from: "u-1", sessionId: Self.claude)
        model.rewindConversation(to: "u-1", sessionId: Self.claude)
        #expect(commands == [.fork(itemId: "u-1"), .rewindConversation(itemId: "u-1")])
        model.apply(.commandOutput(sessionId: Self.claude, command: .fork, output: .forked(conversationId: "c-1")))
        #expect(model.toast?.message == AppModel.forkedMessage)
        model.apply(.reconnecting(attempt: 1))
        model.fork(from: "u-1", sessionId: Self.claude)
        model.rewindConversation(to: "u-1", sessionId: Self.claude)
        model.rewindFiles(to: "u-1", sessionId: Self.claude)
        #expect(commands.count == 2)
    }
}
