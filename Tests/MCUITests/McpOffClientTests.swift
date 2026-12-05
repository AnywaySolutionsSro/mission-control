import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// MCP2 on the client: the sheet's **Use in Octopod** switch, servers turned off in Octopod
/// left out of the sign-in banner, the banner's **Don't ask for these** with Undo, and the
/// claude.ai link of a connector. No test opens a browser: the opener records.
@MainActor
struct McpOffClientTests {
    static let claude = AppModelMcpTests.claude
    static let codex = AppModelMcpTests.codex
    static let gmail = "claude.ai Gmail"
    static let drive = "claude.ai Google Drive"
    let sent = SentMessages()
    let opener = RecordingOpener()

    func makeModel(features: Set<HostFeature> = [.structuredSessions, .mcpServers, .mcpUseInOctopod], signer: FakePresenceSigner? = nil) -> AppModel {
        let (sent, opener) = (sent, opener)
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now }, ports: PortsModel(opener: opener))
        model.onSend = { sent.record($0) }
        model.presenceSigner = signer
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.apply(hostFeatures: features)
        return model
    }

    static func needAuth(_ names: [String], in sessionId: String = claude) -> ServerMessage {
        .sessionCatalog(AppModelMcpTests.catalog(sessionId, mcp: names.map { McpServerInfo(name: $0, state: .needsAuth, toolCount: nil) }))
    }

    static func hostOff(_ names: [String]) -> ServerMessage {
        .mcpServersOff(McpServersOff(agent: .claude, names: names))
    }

    var offRequests: [ClientMessage] {
        sent.all.filter { if case .setMcpServersOff = $0 { true } else { false } }
    }

    func mcpBanner(_ model: AppModel, _ sessionId: String = claude) -> SessionBanner? {
        model.banners(for: sessionId).first { $0.id == "mcp-needs-auth" }
    }

    // MARK: The store

    @Test func theModelKeepsTheHostsSetWhatWasAskedAndWhatIsHeld() {
        let off = McpOffModel()
        off.apply(McpServersOff(agent: .claude, names: ["a", "b"]))
        #expect(off.isOff("a", agent: .claude) && !off.isOff("a", agent: .codex) && !off.isOff("c", agent: .claude))
        off.ask("a", agent: .claude, off: false)
        off.ask("c", agent: .claude, off: true)
        #expect(!off.isOff("a", agent: .claude) && off.isOff("c", agent: .claude))
        #expect(off.offNames(.claude) == ["b", "c"])
        off.hold(["a", "d"], agent: .claude)
        #expect(off.isOff("a", agent: .claude) && off.offNames(.claude) == ["a", "b", "c", "d"])
        off.release(["a", "d"], agent: .claude)
        #expect(off.offNames(.claude) == ["b", "c"])
        off.refused()
        #expect(off.offNames(.claude) == ["a", "b"])
        off.ask("z", agent: .claude, off: true)
        // The host's next set for the agent replaces what was asked.
        off.apply(McpServersOff(agent: .claude, names: ["z"]))
        #expect(off.offNames(.claude) == ["z"] && off.asked[.claude] == nil)
        #expect(off.offNames(.codex).isEmpty)
        // A new snapshot forgets the host's sets; what the banner holds stays.
        off.ask("y", agent: .claude, off: true)
        off.hold(["h"], agent: .claude)
        off.snapshotArrived()
        #expect(off.offNames(.claude) == ["h"])
    }

    // MARK: The feature gate

    @Test func nothingIsOfferedOrSentWithoutAStudioThatKeepsTheSet() {
        let old = makeModel(features: [.structuredSessions, .mcpServers])
        old.apply(Self.hostOff([Self.gmail]))
        #expect(!old.canTurnOffMcp(.claude) && old.mcpOffNames(.claude).isEmpty)
        old.setMcpServer(Self.gmail, use: false, agent: .claude)
        old.apply(Self.needAuth([Self.gmail]))
        old.dontAskForMcp(sessionId: Self.claude)
        #expect(offRequests.isEmpty && old.toast == nil)
        // An older Studio's banner still counts every server.
        #expect(mcpBanner(old) == .mcpNeedsAuth([Self.gmail]))
        let model = makeModel()
        #expect(model.canTurnOffMcp(.claude) && !model.canTurnOffMcp(.codex) && !model.canTurnOffMcp(.unknown))
        model.setMcpServer("files", use: false, agent: .codex)
        model.setMcpServer("bad\u{1B}name", use: false, agent: .claude)
        #expect(offRequests.isEmpty)
        model.apply(.reconnecting(attempt: 1))
        #expect(!model.canTurnOffMcp(.claude))
    }

    // MARK: The switch

    @Test func theSwitchShowsAtOnceAndTheHostsSetSettlesIt() {
        let model = makeModel()
        model.setMcpServer(Self.gmail, use: false, agent: .claude)
        #expect(offRequests == [.setMcpServersOff(agent: .claude, names: [Self.gmail], off: true)])
        #expect(model.mcpOffNames(.claude) == [Self.gmail])
        model.apply(Self.hostOff([Self.gmail]))
        #expect(model.mcpOff.asked.isEmpty && model.mcpOffNames(.claude) == [Self.gmail])
        model.setMcpServer(Self.gmail, use: true, agent: .claude)
        #expect(offRequests.last == .setMcpServersOff(agent: .claude, names: [Self.gmail], off: false))
        #expect(model.mcpOffNames(.claude).isEmpty)
        // Refused: the switch goes back to the host's set, and the toast says why.
        model.apply(.failure(HostError(.refused, message: "no", subject: HostErrorSubject(request: RequestName.setMcpServersOff))))
        #expect(model.mcpOffNames(.claude) == [Self.gmail] && model.toast?.message == "no")
    }

    @Test func aRefusalShowsInTheOpenSheet() {
        let model = makeModel()
        model.openMcpServers(projectPath: nil)
        model.setMcpServer(Self.gmail, use: false, agent: .claude)
        model.apply(.failure(HostError(.failed, message: "The Studio couldn’t save its settings.", subject: HostErrorSubject(request: RequestName.setMcpServersOff))))
        #expect(model.mcpOffNames(.claude).isEmpty && model.toast == nil)
        #expect(model.mcp.notice == McpNotice(succeeded: false, text: "The Studio couldn’t save its settings."))
    }

    @Test func aSwitchThatCouldNotBeSentGoesBack() {
        let model = makeModel()
        model.setMcpServer(Self.gmail, use: false, agent: .claude)
        model.sendFailed(.setMcpServersOff(agent: .claude, names: [Self.gmail], off: true))
        #expect(model.mcpOffNames(.claude).isEmpty)
    }

    @Test func aLaptopSignsForExactlyThisServerAndDirection() async {
        let signer = FakePresenceSigner()
        let model = makeModel(signer: signer)
        model.setMcpServer(Self.gmail, use: false, agent: .claude)
        await confirmed(model)
        #expect(signer.signed == [.mcpUse(agent: .claude, names: [Self.gmail], off: true)])
        guard case .setMcpServersOff(_, _, _, let proof?)? = offRequests.last else { Issue.record("\(sent.all)"); return }
        #expect(proof.signature.isEmpty == false)
        // Declined: nothing sent, nothing shown off.
        signer.declines = true
        model.setMcpServer(Self.drive, use: false, agent: .claude)
        await confirmed(model)
        #expect(offRequests.count == 1 && !model.mcpOffNames(.claude).contains(Self.drive))
    }

    @Test func aServerOffInOctopodIsNotSignedIn() {
        let model = makeModel()
        let web = AppModelMcpTests.web
        model.apply(.sessionCatalog(AppModelMcpTests.catalog(Self.claude, mcp: [McpServerInfo(name: "web", state: .needsAuth, toolCount: nil)])))
        model.apply(Self.hostOff(["web"]))
        model.signInMcpServer(web)
        #expect(!sent.all.contains { if case .runCommand = $0 { true } else { false } })
        model.apply(Self.hostOff([]))
        model.signInMcpServer(web)
        #expect(sent.all.last == .runCommand(sessionId: Self.claude, command: .mcpLogin(server: "web")))
    }

    /// The inspector offers no Sign in for a server off in Octopod and doesn't count it.
    @Test func theInspectorLeavesAServerOffInOctopodAlone() {
        let model = makeModel()
        model.apply(Self.needAuth(["web", "drive"]))
        model.apply(Self.hostOff(["web"]))
        model.signInMcpFromInspector(server: "web", sessionId: Self.claude)
        #expect(model.panels.open == nil && !sent.all.contains { if case .runCommand = $0 { true } else { false } })
        let servers = PanelServer.rows(model.catalog(for: Self.claude)?.mcp ?? [])
        #expect(InspectorMcpSection.needSignIn(servers, off: model.mcpOffNames(.claude)) == 1)
        #expect(InspectorMcpSection.needSignIn(servers, off: []) == 2)
    }

    @Test func aSwitchWhoseStudioWentDuringTouchIDIsNotSent() async {
        let model = makeModel(signer: FakePresenceSigner())
        model.setMcpServer(Self.gmail, use: false, agent: .claude)
        model.apply(.reconnecting(attempt: 1))
        await confirmed(model)
        #expect(offRequests.isEmpty && model.mcpOff.asked.isEmpty)
    }

    @Test func nothingToFlipOrAskForDoesNothing() {
        let model = makeModel()
        model.openMcpServers(projectPath: nil)
        #expect(model.mcpKey(.character("u")))
        // A session with no catalog yet has nothing to turn off.
        model.dontAskForMcp(sessionId: Self.claude)
        #expect(offRequests.isEmpty && model.toast == nil)
    }

    @Test func theSheetsKeyFlipsTheSelectedServer() {
        let model = makeModel()
        model.openMcpServers(projectPath: nil)
        let entry = McpServerEntry(name: Self.gmail, scope: .unknown, transport: .http, state: .needsAuth)
        model.apply(.mcpServers(McpServerList(agent: .claude, projectPath: nil, servers: [entry])))
        #expect(model.mcpKey(.character("u")))
        #expect(offRequests == [.setMcpServersOff(agent: .claude, names: [Self.gmail], off: true)])
        #expect(model.mcpKey(.character("u")))
        #expect(offRequests.last == .setMcpServersOff(agent: .claude, names: [Self.gmail], off: false))
        #expect(McpServerListView.hints.contains("U use in Octopod"))
    }

    // MARK: The banner

    @Test func aSnapshotForgetsTheSetUntilTheHostSendsItAgain() {
        let model = makeModel()
        model.apply(Self.hostOff([Self.gmail]))
        model.apply(.event(seq: 2, .snapshot(sessions: Fixtures.sessions, pending: [])))
        #expect(model.mcpOffNames(.claude).isEmpty)
    }

    @Test func aServerTurnedOffNeverCountsTowardTheSignInBanner() {
        let model = makeModel()
        model.apply(Self.needAuth([Self.gmail, Self.drive]))
        #expect(mcpBanner(model) == .mcpNeedsAuth([Self.gmail, Self.drive]))
        model.apply(Self.hostOff([Self.gmail]))
        #expect(mcpBanner(model) == .mcpNeedsAuth([Self.drive]))
        model.apply(Self.hostOff([Self.gmail, Self.drive]))
        #expect(mcpBanner(model) == nil)
        // Claude's set never hides a Codex session's servers.
        model.apply(Self.needAuth([Self.gmail], in: Self.codex))
        #expect(mcpBanner(model, Self.codex) == .mcpNeedsAuth([Self.gmail]))
    }

    @Test func dontAskForTheseTurnsThemOffInOneStepWithUndo() {
        let model = makeModel()
        model.undoLifetime = .seconds(60)
        model.apply(Self.needAuth([Self.gmail, Self.drive, Self.gmail]))
        model.apply(Self.hostOff([]))
        model.dontAskForMcp(sessionId: Self.claude)
        // Gone from the banner at once, held behind the toast: nothing sent yet.
        #expect(mcpBanner(model) == nil && offRequests.isEmpty)
        #expect(model.toast?.canUndo == true && model.toast?.message == "Turned off 2 MCP servers in Octopod")
        model.undoToast()
        #expect(mcpBanner(model) == .mcpNeedsAuth([Self.gmail, Self.drive]) && offRequests.isEmpty)
        // Again, and the toast goes: sent once, for both, and still off until the host answers.
        model.dontAskForMcp(sessionId: Self.claude)
        model.dismissToast()
        #expect(offRequests == [.setMcpServersOff(agent: .claude, names: [Self.gmail, Self.drive], off: true)])
        #expect(mcpBanner(model) == nil && model.mcpOff.held[.claude]?.isEmpty == true)
        model.apply(Self.hostOff([Self.gmail, Self.drive]))
        #expect(mcpBanner(model) == nil)
    }

    @Test func dontAskNamesOneServerAndSkipsWhatIsAlreadyOff() {
        let model = makeModel()
        model.undoLifetime = .seconds(60)
        model.apply(Self.hostOff([Self.drive]))
        model.apply(Self.needAuth([Self.gmail, Self.drive]))
        model.dontAskForMcp(sessionId: Self.claude)
        #expect(model.toast?.message == "Turned off claude.ai Gmail in Octopod")
        model.dismissToast()
        #expect(offRequests == [.setMcpServersOff(agent: .claude, names: [Self.gmail], off: true)])
        // Nothing left to turn off, a Codex session or one that is gone: nothing happens.
        model.dontAskForMcp(sessionId: Self.claude)
        model.apply(Self.needAuth(["x"], in: Self.codex))
        model.dontAskForMcp(sessionId: Self.codex)
        model.dontAskForMcp(sessionId: "gone")
        #expect(offRequests.count == 1 && model.toast == nil)
    }

    @Test func aHeldChangeIsNotSentWhenTheStudioIsGoneWhenTheToastCloses() {
        let model = makeModel()
        model.undoLifetime = .seconds(60)
        model.apply(Self.needAuth([Self.gmail]))
        model.dontAskForMcp(sessionId: Self.claude)
        model.apply(.reconnecting(attempt: 1))
        model.dismissToast()
        #expect(offRequests.isEmpty && model.toast?.message == AppModel.mcpOffline)
        #expect(model.mcpOff.held[.claude]?.isEmpty == true)
    }

    @Test func aLaptopSignsDontAskForTheseBeforeTheToast() async {
        let signer = FakePresenceSigner()
        let model = makeModel(signer: signer)
        model.undoLifetime = .seconds(60)
        model.apply(Self.needAuth([Self.gmail, Self.drive]))
        model.dontAskForMcp(sessionId: Self.claude)
        await confirmed(model)
        #expect(signer.signed == [.mcpUse(agent: .claude, names: [Self.gmail, Self.drive], off: true)])
        model.dismissToast()
        guard case .setMcpServersOff(_, let names, true, let proof?)? = offRequests.last else { Issue.record("\(sent.all)"); return }
        #expect(names == [Self.gmail, Self.drive] && !proof.signature.isEmpty)
    }

    /// MCP3: a second click while Touch ID asks starts no second prompt.
    @Test func aDoubleClickStartsOnePrompt() async {
        let model = makeModel()
        let signer = HeldSigner()
        model.presenceSigner = signer
        model.undoLifetime = .seconds(60)
        model.apply(Self.needAuth([Self.gmail]))
        model.dontAskForMcp(sessionId: Self.claude)
        model.dontAskForMcp(sessionId: Self.claude)
        for _ in 0..<200 where signer.prompts == 0 { await Task.yield() }
        #expect(signer.prompts == 1 && model.mcpOff.asking)
        signer.release()
        await confirmed(model)
        #expect(!model.mcpOff.asking && model.toast?.canUndo == true)
        model.dismissToast()
        #expect(offRequests == [.setMcpServersOff(agent: .claude, names: [Self.gmail], off: true, proof: offRequests.first?.mcpOffProof)])
        #expect(offRequests.count == 1)
    }

    @Test func aDeclinedPromptLetsTheNextClickAskAgain() async {
        let signer = FakePresenceSigner()
        signer.declines = true
        let model = makeModel(signer: signer)
        model.apply(Self.needAuth([Self.gmail]))
        model.dontAskForMcp(sessionId: Self.claude)
        await confirmed(model)
        #expect(!model.mcpOff.asking && offRequests.isEmpty)
        model.dontAskForMcp(sessionId: Self.claude)
        await confirmed(model)
        #expect(signer.signed.count == 2)
    }

    /// MCP3: the refusal shows in the sheet on the tab of the agent it was for.
    @Test func aRefusalLandsOnItsAgentsTab() {
        let model = makeModel()
        model.openMcpServers(projectPath: nil, agent: .codex)
        model.setMcpServer(Self.gmail, use: false, agent: .claude)
        let subject = HostErrorSubject(request: RequestName.setMcpServersOff, itemId: AgentKind.claude.rawValue)
        model.apply(.failure(HostError(.failed, message: "The Studio couldn’t save its settings.", subject: subject)))
        #expect(model.mcp.sheet?.agent == .claude && model.toast == nil)
        #expect(model.mcp.notice == McpNotice(succeeded: false, text: "The Studio couldn’t save its settings."))
        // A subject that names no agent stays on the tab that is open.
        model.mcp.show(agent: .codex)
        model.apply(.failure(HostError(.failed, message: "no", subject: HostErrorSubject(request: RequestName.setMcpServersOff, itemId: "unknown"))))
        #expect(model.mcp.sheet?.agent == .codex && model.mcp.notice?.text == "no")
    }

    @Test func theBannerOffersDontAskOnlyWhereItCanRun() {
        var ran = 0
        var actions = SessionBannerActions(openInTerminal: {}, signIn: {}, openMcp: {}, resume: {})
        #expect(actions.secondary(for: .mcpNeedsAuth(["a"])) == nil)
        actions.dontAskMcp = { ran += 1 }
        #expect(actions.secondary(for: .interrupted) == nil && actions.secondary(for: .loginRequired(.claude)) == nil)
        let secondary = actions.secondary(for: .mcpNeedsAuth(["a"]))
        #expect(secondary?.title == "Don't ask for these")
        secondary?.perform()
        #expect(ran == 1)
    }

    // MARK: claude.ai connectors

    @Test func theConnectorLinkOpensClaudeAiOnlyWhenClicked() {
        let model = makeModel()
        #expect(opener.opened.isEmpty)
        model.openConnectorSettings()
        #expect(opener.opened == [URL(string: "https://claude.ai/settings/connectors")!])
    }
}

extension ClientMessage {
    /// The proof a `setMcpServersOff` carries.
    var mcpOffProof: PresenceProof? {
        if case .setMcpServersOff(_, _, _, let proof) = self { proof } else { nil }
    }
}
