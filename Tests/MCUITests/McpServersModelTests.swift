import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// MCP1: the sheet's state. Nothing changes a server without the host's preview and the
/// user's Run, and a declined Touch ID sends nothing.
@MainActor
struct McpServersModelTests {
    static let project = "/projects/example"
    let sent = SentMessages()

    func model() -> McpServersModel {
        let model = McpServersModel()
        let sent = sent
        model.send = { sent.record($0) }
        return model
    }

    static let files = McpServerEntry(name: "files", scope: .local, transport: .stdio, command: "npx", state: .connected)
    static let managed = McpServerEntry(name: "corp", scope: .unknown, transport: .http, url: "https://x.example", state: .connected)
    static let web = McpServerEntry(
        name: "web", scope: .user, transport: .http, url: "https://mcp.example.com/mcp", headerNames: ["Authorization"], state: .needsAuth)

    static func list(_ servers: [McpServerEntry] = [files, managed, web], agent: AgentKind = .claude, path: String? = project) -> ServerMessage {
        .mcpServers(McpServerList(agent: agent, projectPath: path, servers: servers))
    }

    static func preview(_ change: McpChange, agent: AgentKind = .claude, path: String? = project) -> McpChangePreview {
        McpChangePreview(
            token: UUID(), agent: agent, projectPath: path, change: change, directory: path ?? "/", commands: [["claude", "mcp", "x"]],
            input: nil, expiresAt: Fixtures.now)
    }

    @Test func openingAsksForTheListAndTheKeyboardWalksIt() {
        let mcp = model()
        #expect(mcp.list == nil && !mcp.isLoading && mcp.selectedServer == nil)
        mcp.move(by: 1)
        mcp.open(McpSheet(agent: .claude, projectPath: Self.project))
        #expect(sent.all == [.listMcpServers(agent: .claude, projectPath: Self.project)] && mcp.isLoading)
        mcp.apply(Self.list())
        #expect(!mcp.isLoading && mcp.list?.servers.count == 3 && mcp.selectedServer == Self.files)
        mcp.move(by: 1)
        #expect(mcp.selectedServer == Self.managed)
        mcp.move(by: 5)
        #expect(mcp.selectedServer == Self.web)
        mcp.move(by: -9)
        #expect(mcp.selectedServer == Self.files)
        // Another sheet's list is kept for it, not shown here.
        mcp.apply(Self.list([], agent: .codex))
        #expect(mcp.list?.servers.count == 3)
        // A longer list than the sheet draws is cut.
        mcp.apply(Self.list(Array(repeating: Self.files, count: 300)))
        #expect(mcp.list?.servers.count == McpServersModel.maxServers)
    }

    @Test func theOtherAgentIsOneSwitchAway() {
        let mcp = model()
        mcp.show(agent: .codex)
        #expect(sent.all.isEmpty)
        mcp.open(McpSheet(agent: .claude, projectPath: nil))
        mcp.show(agent: .claude)
        mcp.show(agent: .codex)
        #expect(sent.all == [.listMcpServers(agent: .claude, projectPath: nil), .listMcpServers(agent: .codex, projectPath: nil)])
        #expect(mcp.sheet == McpSheet(agent: .codex, projectPath: nil) && mcp.sheet?.id == "codex|")
        mcp.beginAdd()
        mcp.show(agent: .claude)
        #expect(mcp.sheet?.agent == .codex)
    }

    @Test func aFormSendsOnlyAValidChangeAndOnlyForAPreview() throws {
        let mcp = model()
        mcp.beginAdd()
        mcp.beginEdit(Self.files)
        #expect(mcp.phase == .list)
        mcp.open(McpSheet(agent: .claude, projectPath: Self.project))
        sent.clear()
        mcp.beginEdit(Self.managed)
        #expect(mcp.phase == .list)
        mcp.beginAdd()
        guard case .form(var draft) = mcp.phase else { Issue.record("no form"); return }
        #expect(draft.scope == .local && draft.transport == .stdio && !draft.isEdit)
        mcp.submit()
        #expect(sent.all.isEmpty)
        draft.name = "files"
        draft.command = "npx"
        mcp.update(draft)
        mcp.submit()
        #expect(sent.all == [.previewMcpChange(agent: .claude, projectPath: Self.project, change: .add(draft.spec))])
        mcp.cancel()
        #expect(mcp.phase == .list)
        mcp.update(draft)
        #expect(mcp.phase == .list)
        mcp.beginEdit(Self.web)
        guard case .form(let edit) = mcp.phase else { Issue.record("no edit"); return }
        #expect(edit.isEdit && edit.headers.map(\.name) == ["Authorization"] && edit.headers.allSatisfy(\.keeps))
    }

    @Test func runningIsTheConfirmationsAndADeclineKeepsIt() {
        let mcp = model()
        var asked: [(PresenceStatement, String)] = []
        var finish: (@MainActor (PresenceProof?) -> ClientMessage)?
        var decline: (@MainActor () -> Void)?
        mcp.sendProven = { statement, reason, declined, make in
            asked.append((statement, reason))
            decline = declined
            finish = make
        }
        mcp.confirm()
        mcp.open(McpSheet(agent: .claude, projectPath: Self.project))
        mcp.remove(Self.managed)
        mcp.remove(Self.files)
        #expect(sent.all.last == .previewMcpChange(agent: .claude, projectPath: Self.project, change: .remove(name: "files", scope: .local)))
        // Another sheet's preview is not this one's.
        mcp.apply(.mcpChangePreview(Self.preview(.remove(name: "files", scope: .local), path: nil)))
        #expect(mcp.phase == .list)
        let shown = Self.preview(.remove(name: "files", scope: .local))
        mcp.apply(.mcpChangePreview(shown))
        #expect(mcp.phase == .confirm(shown))
        mcp.apply(.mcpChangePreview(Self.preview(.remove(name: "web", scope: .user))))
        #expect(mcp.phase == .confirm(shown))
        mcp.confirm()
        #expect(mcp.phase == .running(shown) && asked.first?.0 == .mcpChange(shown) && asked.first?.1 == McpServersModel.proofReason)
        #expect(finish?(nil) == .confirmMcpChange(token: shown.token, proof: nil))
        // Cancel works while running: the token is discarded and the sheet says the change
        // may have been made; a decline after that changes nothing.
        mcp.cancel()
        #expect(mcp.phase == .list && sent.all.last == .discardMcpChange(token: shown.token))
        #expect(mcp.notice == McpNotice(succeeded: false, text: McpServersModel.unansweredNotice))
        decline?()
        #expect(mcp.phase == .list)
        mcp.apply(.mcpChangePreview(shown))
        mcp.confirm()
        decline?()
        #expect(mcp.phase == .confirm(shown))
        // A decline that comes after the run moved on changes nothing.
        mcp.confirm()
        mcp.apply(.mcpChangeResult(McpChangeResult(agent: .claude, projectPath: Self.project, serverName: "files", succeeded: true, message: "Removed files.")))
        decline?()
        #expect(mcp.phase == .list && mcp.notice == McpNotice(succeeded: true, text: "Removed files."))
        // A result nothing waits for is dropped.
        mcp.apply(.mcpChangeResult(McpChangeResult(agent: .claude, projectPath: Self.project, serverName: "x", succeeded: false, message: "late")))
        #expect(mcp.notice?.text == "Removed files.")
        mcp.apply(.pong(nonce: 1))
        mcp.cancel()
        #expect(mcp.sheet == nil)
    }

    @Test func aRefusalStopsWhatWaitsAndIsSaidInTheSheet() {
        let mcp = model()
        mcp.failed(RequestName.listMcpServers, "ignored")
        #expect(mcp.notice == nil)
        mcp.open(McpSheet(agent: .claude, projectPath: Self.project))
        mcp.failed(RequestName.listMcpServers, "unknown project")
        #expect(!mcp.isLoading && mcp.notice == McpNotice(succeeded: false, text: "unknown project"))
        let shown = Self.preview(.add(McpServerSpec(name: "a", scope: .local, transport: .stdio, command: "x")))
        mcp.apply(.mcpChangePreview(shown))
        mcp.sendProven = { _, _, _, _ in }
        mcp.confirm()
        mcp.failed(RequestName.confirmMcpChange, "That preview has expired.")
        #expect(mcp.phase == .list)
        mcp.failed(RequestName.previewMcpChange, "Use a name\u{1B}[2J of letters")
        // The host's words are cleaned for display: no escape reaches the sheet.
        #expect(mcp.notice?.text.contains("\u{1B}") == false && mcp.notice?.text.hasPrefix("Use a name") == true)
        mcp.failed(RequestName.confirmMcpChange, "nothing running")
        #expect(mcp.phase == .list)
    }

    @Test func aDroppedLinkLeavesARunningChangeAndStopsTheLoading() {
        let mcp = model()
        mcp.linkLost()
        #expect(mcp.phase == .list && mcp.notice == nil)
        mcp.open(McpSheet(agent: .claude, projectPath: Self.project))
        #expect(mcp.isLoading)
        mcp.linkLost()
        #expect(!mcp.isLoading && mcp.notice == nil)
        let shown = Self.preview(.remove(name: "files", scope: .local))
        mcp.apply(.mcpChangePreview(shown))
        mcp.sendProven = { _, _, _, _ in }
        mcp.confirm()
        #expect(mcp.phase == .running(shown))
        mcp.linkLost()
        #expect(mcp.phase == .list && mcp.notice == McpNotice(succeeded: false, text: McpServersModel.unansweredNotice))
        // Escape on the list closes the sheet.
        mcp.cancel()
        #expect(mcp.sheet == nil)
    }
}

/// MCP1: the add and edit form.
@MainActor
struct McpServerDraftTests {
    @Test func aProgramsFormBecomesItsSpec() {
        var draft = McpServerDraft(agent: .claude, projectScoped: false)
        // The user's own sheet offers only their own scope (M1); a project's offers all three.
        #expect(draft.scope == .user && draft.scopes == [.user] && draft.offersHeaders)
        #expect(McpServerDraft(agent: .claude, projectScoped: true).scopes == [.local, .project, .user])
        draft.name = " files "
        draft.command = " npx "
        draft.args = "-y\nexample server\n\n"
        draft.env = [McpDraftSetting(name: "API_TOKEN", value: "v"), McpDraftSetting()]
        draft.url = "https://ignored.example"
        draft.headers = [McpDraftSetting(name: "X", value: "y")]
        #expect(draft.spec == McpServerSpec(
            name: "files", scope: .user, transport: .stdio, command: "npx", args: ["-y", "example server"],
            env: [McpSetting(name: "API_TOKEN", value: "v")]))
        #expect(draft.problem == nil && draft.change == .add(draft.spec))
        draft.args = "a\n\nb"
        #expect(draft.spec.args == ["a", "", "b"])
    }

    @Test func anAddressFormKeepsOnlyItsOwnFields() {
        var draft = McpServerDraft(agent: .codex, projectScoped: true)
        #expect(draft.scope == .user && draft.transports == [.stdio, .http] && !draft.offersHeaders)
        draft.name = "web"
        draft.transport = .http
        draft.command = "ignored"
        draft.env = [McpDraftSetting(name: "IGNORED", value: "x")]
        draft.url = " https://mcp.example.com/mcp "
        #expect(draft.spec == McpServerSpec(name: "web", scope: .user, transport: .http, url: "https://mcp.example.com/mcp"))
        draft.url = "ftp://x"
        #expect(draft.problem != nil && draft.change == nil)
    }

    @Test func anEditKeepsWhatTheUserLeftAlone() {
        let entry = McpServerEntry(
            name: "web", scope: .user, transport: .http, url: "https://mcp.example.com/mcp", headerNames: ["Authorization"], state: .connected)
        var draft = McpServerDraft(agent: .claude, editing: entry)
        #expect(draft.isEdit && draft.original == McpServerDraft.Original(name: "web", scope: .user))
        #expect(draft.change == .replace(name: "web", scope: .user, with: McpServerSpec(
            name: "web", scope: .user, transport: .http, url: "https://mcp.example.com/mcp", headers: [McpSetting(name: "Authorization", value: nil)])))
        draft.headers[0].value = "Bearer new"
        #expect(draft.spec.headers == [McpSetting(name: "Authorization", value: "Bearer new")])
        let program = McpServerEntry(name: "p", scope: .local, transport: .stdio, command: "npx", args: ["-y", "x"], envNames: ["K"], state: .failed)
        let edit = McpServerDraft(agent: .claude, editing: program)
        #expect(edit.args == "-y\nx" && edit.env.map(\.name) == ["K"] && edit.problem == nil)
        #expect(McpDraftSetting(keeps: true).setting == McpSetting(name: "", value: nil) && !McpDraftSetting(keeps: true).isBlank)
    }
}
