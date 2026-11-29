import AppKit
import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// The open session's lifecycle: composer menus → setSessionModel, Restart, Resume, the
/// sign-in flow and agent updates.
@MainActor
struct SessionLifecycleTests {
    let sent = SentMessages()

    /// s-e5d2 (Claude, errored: settled) open, with its lifecycle reported.
    func openClaude(_ state: SessionLifecycleState = AgentFixtures.lifecycle("s-e5d2")) -> AppModel {
        let model = AgentFixtures.model(states: [state], sent: sent)
        model.show(.sessions)
        model.select(session: "s-e5d2")
        return model
    }

    func row(_ model: AppModel, _ id: String) throws -> SessionRowModel {
        try #require(model.sessionRows.first { $0.id == id })
    }

    // MARK: Composer menus

    @Test func theLifecycleReadsTheHostsState() throws {
        let model = openClaude()
        let lifecycle = model.lifecycle(for: try row(model, "s-e5d2"))
        #expect(lifecycle.modelLabel == "Opus 5.5")
        #expect(lifecycle.effort == "high")
        #expect(lifecycle.efforts == ["low", "medium", "high", "xhigh"])
        #expect(lifecycle.isSettled && lifecycle.isKnown && !lifecycle.isSwitching && !lifecycle.isBusy)
        // A host without lifecycle support: nothing known, the chips stay plain.
        let bare = AgentFixtures.model(inventory: [])
        #expect(!bare.lifecycle(for: try row(bare, "s-e5d2")).isKnown)
    }

    @Test func choosingAModelSendsItAndShowsSwitchingUntilConfirmed() throws {
        let model = openClaude()
        model.toggleComposerMenu(.model)
        #expect(model.composerMenu == .model)
        model.chooseSessionModel("sonnet")
        #expect(model.composerMenu == nil)
        #expect(sent.all.last == .setSessionModel(sessionId: "s-e5d2", model: "sonnet", effort: nil))
        var lifecycle = model.lifecycle(for: try row(model, "s-e5d2"))
        #expect(lifecycle.isSwitching)
        #expect(LifecycleChips.modelText(lifecycle) == "Switching…")
        // While switching, nothing else is sent.
        model.chooseSessionEffort("low")
        #expect(sent.all.count(where: { if case .setSessionModel = $0 { true } else { false } }) == 1)
        model.apply(.sessionLifecycle(AgentFixtures.lifecycle("s-e5d2", model: "sonnet", busy: true)))
        #expect(model.lifecycle(for: try row(model, "s-e5d2")).isSwitching)
        model.apply(.sessionLifecycle(AgentFixtures.lifecycle("s-e5d2", model: "sonnet")))
        lifecycle = model.lifecycle(for: try row(model, "s-e5d2"))
        #expect(!lifecycle.isSwitching)
        #expect(LifecycleChips.modelText(lifecycle) == "Sonnet 5.5")
        #expect(LifecycleChips.effortText(lifecycle) == "High effort")
    }

    @Test func choosingAnEffortSendsOnlyTheEffort() {
        let model = openClaude()
        model.chooseSessionEffort("high")
        #expect(sent.all.isEmpty == false)
        #expect(!sent.all.contains { if case .setSessionModel = $0 { true } else { false } })
        model.chooseSessionModel("opus")
        #expect(!sent.all.contains { if case .setSessionModel = $0 { true } else { false } })
        model.chooseSessionEffort("xhigh")
        #expect(sent.all.last == .setSessionModel(sessionId: "s-e5d2", model: nil, effort: "xhigh"))
    }

    /// A structured session whose catalog lists its models takes a change mid-turn: the
    /// host applies it at once (task I3). A restart still waits for the turn.
    @Test func aCatalogSessionAtWorkTakesAModelChange() {
        let model = AgentFixtures.model(states: [AgentFixtures.lifecycle("s-7f3a")], sent: sent)
        model.show(.sessions)
        model.select(session: "s-7f3a")
        let sonnet = AgentModelOption(id: "sonnet", label: "Sonnet", efforts: ["low", "high"], defaultEffort: nil)
        model.apply(.sessionCatalog(SessionCatalog(sessionId: "s-7f3a", commands: [], agents: [], models: [sonnet], modes: [.rules], mcp: [])))
        model.chooseSessionModel("sonnet")
        #expect(sent.all.contains(.setSessionModel(sessionId: "s-7f3a", model: "sonnet", effort: nil)))
        let row = model.sessionRows.first { $0.id == "s-7f3a" }!
        let lifecycle = model.menuChoices(for: row).lifecycle
        #expect(lifecycle.takesChangesMidTurn && !lifecycle.isSettled)
        #expect(ComposerMenuPanel.note(.model, lifecycle, modelsFromCatalog: true) != "Available when the session is idle.")
    }

    @Test func aBusySessionOrOneAtWorkIsNotChanged() {
        // s-7f3a waits on the user: not settled.
        let model = AgentFixtures.model(states: [AgentFixtures.lifecycle("s-7f3a")], sent: sent)
        model.show(.sessions)
        model.select(session: "s-7f3a")
        let before = sent.all.count
        model.chooseSessionModel("sonnet")
        model.restartSession("s-7f3a")
        #expect(sent.all.count == before)
        // A restart in progress also blocks a switch.
        let busy = openClaude(AgentFixtures.lifecycle("s-e5d2", busy: true))
        busy.chooseSessionModel("sonnet")
        #expect(!sent.all.contains(.setSessionModel(sessionId: "s-e5d2", model: "sonnet", effort: nil)))
        // Offline, or with nothing selected, nothing is sent either.
        let offline = openClaude()
        offline.apply(ConnectionState.reconnecting(attempt: 1))
        offline.chooseSessionModel("sonnet")
        offline.restartSession("s-e5d2")
        offline.selection.sessionId = nil
        offline.chooseSessionModel("sonnet")
        #expect(!sent.all.contains(.setSessionModel(sessionId: "s-e5d2", model: "sonnet", effort: nil)))
    }

    @Test func menusToggleAndEscapeClosesThem() {
        let model = openClaude()
        model.toggleComposerMenu(.effort)
        model.toggleComposerMenu(.effort)
        #expect(model.composerMenu == nil)
        model.toggleComposerMenu(.agent)
        #expect(model.perform(.cancel))
        #expect(model.composerMenu == nil)
        model.toggleComposerMenu(.model)
        model.closeComposerMenu()
        #expect(model.composerMenu == nil)
        model.toggleComposerMenu(.model)
        model.show(.inbox)
        #expect(model.composerMenu == nil)
    }

    @Test func menuNotesSayWhatAChangeDoes() {
        let claude = lifecycleModel(agent: .claude, settled: true)
        let codex = lifecycleModel(agent: .codex, settled: true)
        #expect(ComposerMenuPanel.note(.model, claude) == "Switching the model restarts Claude. The conversation is kept.")
        #expect(ComposerMenuPanel.note(.effort, claude).contains("keeps the conversation"))
        #expect(ComposerMenuPanel.note(.model, codex) == "Applies to this session only.")
        #expect(ComposerMenuPanel.note(.effort, codex) == "Applies to this session only.")
        #expect(ComposerMenuPanel.note(.agent, codex).contains("never loses"))
        #expect(ComposerMenuPanel.note(.model, lifecycleModel(agent: .claude, settled: false)) == "Available when the session is idle.")
        #expect([ComposerMenu.model, .effort, .agent].map(ComposerMenuPanel.title) == ["MODEL", "EFFORT", "AGENT"])
        #expect(LifecycleChips.modelText(lifecycleModel(agent: .claude, settled: true, model: nil)) == "Default model")
        #expect(LifecycleChips.effortText(lifecycleModel(agent: .claude, settled: true, model: nil)) == "Default effort")
    }

    func lifecycleModel(agent: AgentKind, settled: Bool, model: String? = "opus") -> SessionLifecycleModel {
        SessionLifecycleModel(
            agent: agent, modelLabel: model.map { _ in "Opus 5.5" }, model: model, effort: model.map { _ in "high" },
            models: AgentFixtures.claudeModels, efforts: ["low", "high"], pending: nil, isBusy: false,
            restartAvailable: true, needsLogin: false, isSettled: settled, isKnown: true)
    }

    @Test func menuRowsAndChipsCallTheirActions() {
        var log: [String] = []
        let actions = ComposerMenuActions(
            toggle: { log.append("toggle \($0)") }, chooseModel: { log.append("model " + $0) },
            chooseEffort: { log.append("effort " + $0) }, restart: { log.append("restart") },
            signIn: { log.append("sign in") })
        ChipButton(menu: .model, isOpen: false, actions: actions) { EmptyView() }.toggle()
        MenuChoiceRow(title: "Opus", value: "opus", isChecked: false, isEnabled: true, onChoose: actions.chooseModel).choose()
        MenuChoiceRow(title: "Low", value: "low", isChecked: false, isEnabled: true, onChoose: actions.chooseEffort).choose()
        actions.restart()
        actions.signIn()
        #expect(log == ["toggle model", "model opus", "effort low", "restart", "sign in"])
    }

    // MARK: Restart

    @Test func restartIsOfferedForANewerBuildAndSent() throws {
        let model = openClaude(AgentFixtures.lifecycle("s-e5d2", restart: true))
        #expect(model.canRestartShownSession)
        model.restartShownSession()
        #expect(sent.all.last == .restartSession(sessionId: "s-e5d2"))
        #expect(model.lifecycle(for: try row(model, "s-e5d2")).isBusy)
        #expect(!model.canRestartShownSession)
        model.restartShownSession()
        #expect(sent.all.count(where: { $0 == .restartSession(sessionId: "s-e5d2") }) == 1)
        model.apply(.sessionLifecycle(AgentFixtures.lifecycle("s-e5d2")))
        #expect(!model.lifecycle(for: try row(model, "s-e5d2")).isBusy)
        #expect(!model.canRestartShownSession)
        model.show(.inbox)
        #expect(!model.canRestartShownSession)
        model.restartSession("gone")
        #expect(sent.all.count(where: { $0 == .restartSession(sessionId: "s-e5d2") }) == 1)
        #expect(RestartAction.explanation.contains("conversation is kept"))
    }

    @Test func theHeaderAndMenuRestartTheSession() throws {
        let model = openClaude(AgentFixtures.lifecycle("s-e5d2", restart: true))
        let session = try row(model, "s-e5d2")
        SessionHeader(model: model, session: session, isEnded: false).restart()
        #expect(sent.all.last == .restartSession(sessionId: "s-e5d2"))
        let other = openClaude(AgentFixtures.lifecycle("s-e5d2", restart: true))
        other.toggleComposerMenu(.agent)
        SessionView(model: other, session: session, host: nil).restart()
        #expect(other.composerMenu == nil)
        #expect(sent.all.last == .restartSession(sessionId: "s-e5d2"))
    }

    // MARK: Resume

    @Test func anEndedClaudeSessionResumesItsConversation() throws {
        let model = openClaude()
        let session = try row(model, "s-e5d2")
        model.apply(.event(seq: 9, .sessionRemoved(id: "s-e5d2")))
        #expect(model.lifecycles.isEmpty)
        // It resumes in its own mode, not the one New session used last.
        model.newSessionPermissionMode = .bypass
        SessionView(model: model, session: session, host: nil).resume()
        #expect(sent.all.last == .resumeConversation(
            projectPath: "/Users/me/code/search-svc", agent: .claude, conversationId: "s-e5d2", permissionMode: .rules))
    }

    @Test func anEndedCodexSessionResumesWhenItsThreadIsListedElseOpensTheList() throws {
        let model = AgentFixtures.model(sent: sent)
        let session = try row(model, "s-9b10")
        model.resumeEnded(session)
        #expect(model.isComposingSession)
        #expect(model.newSessionMode == .resume)
        #expect(model.newSessionStep == .conversation)
        #expect(sent.all.last == .listConversations(projectPath: "/Users/me/code/docs-site"))
        model.cancelNewSession()
        let thread = ConversationSummary(id: "s-9b10", agent: .codex, firstPrompt: "x", modifiedAt: Fixtures.now)
        model.apply(.conversations(projectPath: "/Users/me/code/docs-site", items: [thread]))
        model.resumeEnded(session)
        #expect(sent.all.last == .resumeConversation(
            projectPath: "/Users/me/code/docs-site", agent: .codex, conversationId: "s-9b10", permissionMode: .rules))
    }

    // MARK: Sign-in

    @Test func claudeSignsInInATerminalTheStudioOpens() throws {
        let model = openClaude(AgentFixtures.lifecycle("s-e5d2", needsLogin: true))
        model.apply(hostFeatures: [.signInTerminal])
        let before = sent.all.count
        SessionView(model: model, session: try row(model, "s-e5d2"), host: nil).signIn()
        // Nothing is asked of the host until the user opens the terminal.
        #expect(sent.all.count == before)
        #expect(model.agents.login == LoginFlow(agent: .claude, origin: .session, phase: .terminal(.ready)))
        #expect(model.signInTerminalUnavailable == nil)
        model.openSignInTerminal()
        #expect(Array(sent.all.dropFirst(before)) == [.openSignInTerminal(agent: .claude, proof: nil)])
        #expect(model.agents.login?.phase == .terminal(.opening))
        // A second press does nothing more.
        model.openSignInTerminal()
        #expect(sent.all.count == before + 1)
        model.apply(.signInTerminal(agent: .claude, window: "login-claude"))
        #expect(model.agents.login?.phase == .terminal(.open(window: "login-claude")))
        model.apply(.loginCompleted(agent: .claude))
        #expect(model.toast?.message == "Signed in again")
        model.closeLogin()
        #expect(model.agents.login == nil)
        #expect(!sent.all.contains(.cancelLogin(agent: .claude)))
    }

    /// From a laptop the terminal is asked for with one Touch ID; declined, nothing is sent
    /// and the button is offered again.
    @Test func aLaptopProvesItsPresenceToOpenTheTerminal() async {
        let model = openClaude()
        model.apply(hostFeatures: [.signInTerminal])
        let signer = FakePresenceSigner()
        model.presenceSigner = signer
        let before = sent.all.count
        model.beginLogin(.claude)
        signer.declines = true
        model.openSignInTerminal()
        #expect(await eventually { model.agents.login?.phase == .terminal(.ready) })
        #expect(sent.all.count == before)
        signer.declines = false
        model.openSignInTerminal()
        #expect(await eventually { sent.all.count == before + 1 })
        guard case .openSignInTerminal(.claude, let proof?)? = sent.all.last else {
            Issue.record("expected a proven openSignInTerminal")
            return
        }
        #expect(proof.signedAt == Date(timeIntervalSince1970: 1_800_000_000))
        #expect(signer.signed == [.signIn(agent: .claude), .signIn(agent: .claude)])
        #expect(model.agents.login?.phase == .terminal(.opening))
        // A late refusal of the prompt changes nothing once it is under way.
        model.agents.markTerminalReady()
        model.agents.markTerminalReady()
    }

    /// Z0 I-4: Codex's sign-in and an update are signed from a laptop too. Declined, nothing
    /// is sent: the sheet closes, and the update button is offered again.
    @Test func aLaptopProvesItsPresenceToSignCodexInAndToUpdate() async {
        let model = openClaude()
        let signer = FakePresenceSigner()
        model.presenceSigner = signer
        let before = sent.all.count
        signer.declines = true
        model.beginLogin(.codex)
        #expect(await eventually { model.agents.login == nil })
        model.updateAgent(.codex)
        #expect(await eventually { model.updateStatus(of: .codex) == nil })
        // A sheet opened for another agent meanwhile is not closed by the late refusal.
        model.beginLogin(.codex)
        model.beginLogin(.claude)
        #expect(await eventually { signer.signed.count == 3 })
        #expect(model.agents.login?.agent == .claude)
        #expect(sent.all.count == before)
        model.closeLogin()
        signer.declines = false
        model.beginLogin(.codex)
        #expect(await eventually { sent.all.count == before + 1 })
        guard case .beginLogin(.codex, let proof?)? = sent.all.last else {
            Issue.record("expected a proven beginLogin")
            return
        }
        #expect(proof.signedAt == Date(timeIntervalSince1970: 1_800_000_000))
        model.updateAgent(.codex)
        #expect(await eventually { sent.all.count == before + 2 })
        guard case .updateAgent(.codex, nil, _?)? = sent.all.last else {
            Issue.record("expected a proven updateAgent")
            return
        }
        #expect(signer.signed.suffix(2) == [.signIn(agent: .codex), .updateAgent(agent: .codex)])
    }

    @Test func theTerminalIsOnlyEverTheSignInWindow() {
        let model = openClaude()
        model.apply(hostFeatures: [.signInTerminal])
        model.beginLogin(.claude)
        // A window named before it was asked for is ignored.
        model.apply(.signInTerminal(agent: .claude, window: "login-claude"))
        #expect(model.agents.login?.phase == .terminal(.ready))
        model.openSignInTerminal()
        model.apply(.signInTerminal(agent: .codex, window: "login-codex"))
        #expect(model.agents.login?.phase == .terminal(.opening))
        model.apply(.signInTerminal(agent: .claude, window: "mc-demo-s-1"))
        #expect(model.agents.login?.phase == .failed("The Studio named another window, so it isn’t shown."))
    }

    @Test func anOldStudioOrNoConnectionDisablesTheTerminal() {
        let model = openClaude()
        let before = sent.all.count
        model.beginLogin(.claude)
        #expect(model.signInTerminalUnavailable?.hasPrefix("The Studio’s Octopod is too old") == true)
        model.openSignInTerminal()
        #expect(sent.all.count == before)
        model.apply(ConnectionState.reconnecting(attempt: 1))
        #expect(model.signInTerminalUnavailable == "Connect to the Studio first.")
        // Cancel before anything opened tells the host nothing.
        model.closeLogin()
        #expect(!sent.all.dropFirst(before).contains(.cancelLogin(agent: .claude)))
        // A second close has nothing to close.
        model.closeLogin()
        #expect(model.agents.login == nil)
    }

    @Test func cancellingARunningSignInTellsTheHost() {
        let model = openClaude()
        model.beginLogin(.codex)
        #expect(sent.all.last == .beginLogin(agent: .codex))
        model.closeLogin()
        #expect(sent.all.last == .cancelLogin(agent: .codex))
        model.apply(hostFeatures: [.signInTerminal])
        model.beginLogin(.claude)
        model.openSignInTerminal()
        model.closeLogin()
        #expect(sent.all.last == .cancelLogin(agent: .claude))
    }

    @Test func aFailedSignInCanBeRetried() {
        let model = openClaude()
        model.beginLogin(.codex, from: .settings)
        model.apply(.loginFailed(agent: .codex, reason: "The sign-in did not complete."))
        model.retryLogin()
        #expect(sent.all.filter { $0 == .beginLogin(agent: .codex) }.count == 2)
        #expect(model.agents.login == LoginFlow(agent: .codex, origin: .settings, phase: .starting))
        model.closeLogin()
        model.retryLogin()
        #expect(sent.all.filter { $0 == .beginLogin(agent: .codex) }.count == 2)
    }

    @Test func signingInNeedsTheHost() {
        let model = openClaude()
        model.apply(ConnectionState.reconnecting(attempt: 1))
        model.beginLogin(.claude)
        #expect(model.agents.login == nil)
        #expect(model.toast?.message == "Connect to the host to sign in.")
    }

    @Test func whileTheSheetIsUpOnlyEscapeIsTaken() {
        let model = openClaude()
        model.beginLogin(.claude)
        #expect(!model.handle(KeyInput(key: "j", modifiers: [])))
        #expect(!model.handle(KeyInput(key: KeyEquivalent.escape.character, modifiers: .shift)))
        #expect(model.handle(KeyInput(key: KeyEquivalent.escape.character, modifiers: [])))
        #expect(model.agents.login == nil)
        // A sheet in Settings leaves the main window's keys alone.
        model.beginLogin(.claude, from: .settings)
        model.isComposerFocused = false
        #expect(model.handle(KeyInput(key: "j", modifiers: [])))
    }

    /// A Studio from before structured sessions sends Codex's device code: it is shown with
    /// Copy, beside the link, as before.
    @Test func anOlderStudiosDeviceCodeIsShownWithCopy() throws {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("mc-l2-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        let model = openClaude()
        model.beginLogin(.codex)
        model.apply(.loginPrompt(agent: .codex, url: AgentFixtures.codexLink, userCode: "ABCD-12345", expiresAt: nil))
        #expect(model.agents.login?.prompt?.userCode == "ABCD-12345")
        let sheet = SignInSheet(model: model, flow: try #require(model.agents.login), pasteboard: pasteboard)
        SignInDeviceCode(code: "ABCD-12345", countdown: nil, onCopy: sheet.copy).copyCode()
        #expect(pasteboard.string(forType: .string) == "ABCD-12345")
        // Anything that is not a device code is dropped, not shown.
        model.apply(.loginPrompt(agent: .codex, url: AgentFixtures.codexLink, userCode: "ABCD 1234\u{1B}", expiresAt: nil))
        #expect(model.agents.login?.prompt?.userCode == nil)
        #expect(LoginPrompt.cleanCode(nil) == nil)
        #expect(LoginPrompt.cleanCode(String(repeating: "A", count: 17)) == nil)
        #expect(LoginPrompt.cleanCode("ÄBCD-1234") == nil)
    }

    /// On the Studio Codex's page just opens; nothing is typed back, and only a valid link
    /// is ever copied.
    @Test func codexsPageOpensOnTheStudio() async throws {
        let opener = RecordingOpener()
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("mc-l2-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        let model = AgentFixtures.model(sent: sent, ports: PortsModel(opener: opener))
        model.beginLogin(.codex)
        model.apply(.loginPrompt(agent: .codex, url: AgentFixtures.codexPage, userCode: nil, expiresAt: nil))
        #expect(model.agents.login?.prompt == LoginPrompt(link: LoginLink(AgentFixtures.codexPage), expiresAt: nil))
        await model.openLoginPageNow()
        #expect(opener.opened.map(\.absoluteString) == [AgentFixtures.codexPage])
        #expect(model.agents.login?.opening == .opened(forwardedPort: nil))
        let sheet = SignInSheet(model: model, flow: try #require(model.agents.login), pasteboard: pasteboard)
        SignInLinkStep(link: LoginLink(AgentFixtures.codexPage), onCopy: sheet.copy, onOpen: {}).copyLink()
        #expect(pasteboard.string(forType: .string) == AgentFixtures.codexPage)
        SignInLinkStep(link: LoginLink("http://evil.example"), onCopy: sheet.copy, onOpen: {}).copyLink()
        #expect(pasteboard.string(forType: .string) == AgentFixtures.codexPage)
        model.openLoginPage()
        #expect(await eventually { opener.opened.count == 2 })
        #expect(!sent.all.contains { if case .submitLoginCode = $0 { true } else { false } })
    }

    // MARK: Updates and inventory

    @Test func updatesAreSentOnceAtATime() {
        let model = openClaude()
        model.updateAgent(.codex)
        model.updateAgent(.codex)
        #expect(sent.all.filter { $0 == .updateAgent(agent: .codex) }.count == 1)
        #expect(model.updateStatus(of: .codex) == "Updating…")
        model.apply(.agentUpdate(agent: .codex, phase: .succeeded, message: "now 0.99.0"))
        #expect(model.updateStatus(of: .codex) == "Updated — now 0.99.0")
        model.apply(.agentUpdate(agent: .codex, phase: .failed, message: nil))
        #expect(model.updateStatus(of: .codex) == "Update failed")
        model.apply(.agentUpdate(agent: .codex, phase: .unknown, message: nil))
        #expect(model.updateStatus(of: .codex) == "Update in progress")
        #expect(model.updateStatus(of: .claude) == nil)
        model.refreshAgents()
        #expect(sent.all.last == .listAgents)
        model.apply(ConnectionState.reconnecting(attempt: 1))
        model.refreshAgents()
        model.apply(.agentUpdate(agent: .claude, phase: .failed, message: nil))
        model.updateAgent(.claude)
        #expect(sent.all.filter { $0 == .listAgents }.count == 1)
        #expect(!sent.all.contains(.updateAgent(agent: .claude)))
    }

    @Test func anErrorClearsASwitchInFlight() throws {
        let model = openClaude()
        model.chooseSessionModel("sonnet")
        model.apply(.error("session is busy"))
        #expect(!model.lifecycle(for: try row(model, "s-e5d2")).isSwitching)
        #expect(model.toast?.kind == .error)
    }

    @Test func theSessionMenuCommandsRestartAndResume() async throws {
        let rig = try ShellRig()
        let shell = AppShell(environment: rig.environment(), model: openClaude(AgentFixtures.lifecycle("s-e5d2", restart: true)))
        let actions = CommandActions(shell: shell)
        // Not running yet: nothing happens.
        #expect(!actions.canRestartSession)
        actions.restartSession()
        actions.resumeConversation()
        #expect(!shell.model.isComposingSession)
        #expect(!sent.all.contains(.restartSession(sessionId: "s-e5d2")))

        rig.store.save(role: .both, clientConfig: nil)
        let model = openClaude(AgentFixtures.lifecycle("s-e5d2", restart: true))
        let running = AppShell(environment: rig.environment(), model: model)
        // Starting lands on Home; the session is opened again.
        #expect(model.selection.area == .home)
        model.show(.sessions)
        let live = CommandActions(shell: running)
        #expect(live.canRestartSession)
        live.restartSession()
        #expect(model.agents.restarting == ["s-e5d2"])
        live.resumeConversation()
        #expect(model.isComposingSession)
        #expect(model.newSessionMode == .resume)
        _ = AppCommands(shell: running).body
        await running.shutdown()
    }
}

extension AppModel {
    var lifecycles: [String: SessionLifecycleState] { agents.lifecycles }
}
