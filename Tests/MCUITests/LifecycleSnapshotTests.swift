import AppKit
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

/// L2 in dark and light: New session with the agent step, its Options and the resume list;
/// the composer's model, effort and agent menus; the sign-in sheet for Claude and Codex;
/// the needs-login banner and Restart; Settings → Agents.
@MainActor
@Suite(.snapshots(record: .missing))
struct LifecycleSnapshotTests {
    static let sheet = CGSize(width: 620, height: 720)
    static let composer = CGSize(width: 760, height: 360)

    // MARK: New session

    @Test func newSessionWithAgentStep() {
        let model = AgentFixtures.model()
        model.beginNewSession()
        model.chooseProject("/Users/me/code/atelier")
        assertAppearances(of: NewSessionSheet(model: model), size: Self.sheet, named: "new-session-agent")
    }

    @Test func newSessionOptionsOpen() {
        let model = AgentFixtures.model()
        model.beginNewSession()
        model.chooseProject("/Users/me/code/atelier")
        model.chooseAgent(.codex)
        model.toggleNewSessionOptions()
        model.chooseNewSessionModel("gpt-6.2-sol")
        model.chooseNewSessionEffort("high")
        model.goToNewSessionStep(.prompt)
        model.newSessionPrompt = "Speed up the image pipeline"
        assertAppearances(of: NewSessionSheet(model: model), size: Self.sheet, named: "new-session-options")
    }

    @Test func resumeList() {
        let model = AgentFixtures.model()
        model.beginResume(projectPath: "/Users/me/code/atelier")
        model.apply(.conversations(projectPath: "/Users/me/code/atelier", items: AgentFixtures.conversations))
        assertAppearances(of: NewSessionSheet(model: model), size: Self.sheet, named: "new-session-resume")
        let loading = AgentFixtures.model()
        loading.beginResume(projectPath: "/Users/me/code/atelier")
        assertAppearances(of: NewSessionSheet(model: loading), size: Self.sheet, named: "new-session-resume-loading")
        loading.apply(.conversations(projectPath: "/Users/me/code/atelier", items: []))
        #expect(renderPNG(NSHostingController(rootView: NewSessionSheet(model: loading)), size: Self.sheet) != nil)
    }

    // MARK: Composer menus

    func composer(_ menu: ComposerMenu?, agent: AgentKind = .claude, pending: ModelChange? = nil, settled: Bool = true) -> some View {
        let lifecycle = SessionLifecycleModel(
            agent: agent, modelLabel: agent == .claude ? "Opus 5.5" : "GPT-6.2 Sol",
            model: agent == .claude ? "opus" : "gpt-6.2-sol", effort: "high",
            models: agent == .claude ? AgentFixtures.claudeModels : AgentFixtures.codexModels,
            efforts: agent == .claude ? ["low", "medium", "high", "xhigh"] : ["minimal", "low", "medium", "high"],
            pending: pending, isBusy: false, restartAvailable: true, needsLogin: false, isSettled: settled, isKnown: true)
        let actions = ComposerMenuActions(toggle: { _ in }, chooseModel: { _ in }, chooseEffort: { _ in }, restart: {}, signIn: {})
        return Canvas(alignment: .bottom) {
            Composer(
                text: .constant(""), isFocused: .constant(false), agent: agent, permissionMode: .rules,
                menus: ComposerMenus(lifecycle: lifecycle, open: menu, actions: actions), onSend: {})
        }
    }

    @Test func composerModelMenu() {
        assertAppearances(of: composer(.model), size: Self.composer, named: "composer-menu-model")
    }

    @Test func composerEffortMenu() {
        assertAppearances(of: composer(.effort, agent: .codex), size: Self.composer, named: "composer-menu-effort")
    }

    @Test func composerAgentMenu() {
        assertAppearances(of: composer(.agent, settled: false), size: Self.composer, named: "composer-menu-agent")
    }

    @Test func composerSwitching() {
        assertAppearances(
            of: composer(nil, pending: ModelChange(model: "sonnet", effort: nil)), size: Self.composer,
            named: "composer-switching")
    }

    // MARK: Sign-in

    func signIn(_ agent: AgentKind, _ messages: [ServerMessage], features: Set<HostFeature> = [.signInTerminal],
                opening: LoginOpening? = nil) -> some View {
        let model = AgentFixtures.model()
        model.apply(hostFeatures: features)
        model.beginLogin(agent)
        if agent == .claude, messages.contains(where: { if case .signInTerminal = $0 { true } else { false } }) {
            model.openSignInTerminal()
        }
        for message in messages {
            model.apply(message)
        }
        if let opening { model.agents.setLoginOpening(opening) }
        return SignInSheet(model: model, flow: model.agents.login!)
            .environment(\.terminalSurface, .preview)
    }

    @Test func signInClaude() {
        assertAppearances(of: signIn(.claude, []), size: Self.sheet, named: "sign-in-claude")
        let open = ServerMessage.signInTerminal(agent: .claude, window: "login-claude")
        assertAppearances(of: signIn(.claude, [open]), size: Self.sheet, named: "sign-in-claude-terminal")
    }

    @Test func signInCodex() {
        let prompt = ServerMessage.loginPrompt(
            agent: .codex, url: AgentFixtures.codexPage, userCode: nil, expiresAt: Fixtures.now.addingTimeInterval(545))
        assertAppearances(of: signIn(.codex, [prompt]), size: Self.sheet, named: "sign-in-codex")
        let device = ServerMessage.loginPrompt(
            agent: .codex, url: AgentFixtures.codexLink, userCode: "ABCD-12345", expiresAt: Fixtures.now.addingTimeInterval(845))
        assertAppearances(of: signIn(.codex, [device]), size: Self.sheet, named: "sign-in-codex-device-code")
        let failed = LoginOpening.failed(SignInModel.describeLogin(.noFreePort, port: 1455))
        assertAppearances(of: signIn(.codex, [prompt], opening: failed), size: Self.sheet, named: "sign-in-codex-no-forward")
    }

    @Test func signInOtherStates() {
        let invalid = ServerMessage.loginPrompt(agent: .codex, url: "http://evil.example/login", userCode: nil, expiresAt: nil)
        assertAppearances(of: signIn(.codex, [invalid]), size: Self.sheet, named: "sign-in-invalid-link")
        assertAppearances(
            of: signIn(.codex, [.loginFailed(agent: .codex, reason: "The sign-in did not complete.")]), size: Self.sheet,
            named: "sign-in-failed")
        assertAppearances(of: signIn(.claude, [], features: []), size: Self.sheet, named: "sign-in-claude-old-studio")
        // Starting, opening, waiting and signed in: rendered, not compared.
        let prompt = ServerMessage.loginPrompt(agent: .codex, url: AgentFixtures.codexPage, userCode: nil, expiresAt: nil)
        let views: [AnyView] = [
            AnyView(signIn(.codex, [])),
            AnyView(signIn(.codex, [prompt], opening: .opening)),
            AnyView(signIn(.codex, [prompt], opening: .opened(forwardedPort: 1455))),
            AnyView(signIn(.codex, [prompt], opening: .opened(forwardedPort: nil))),
            AnyView(signIn(.codex, [.loginCompleted(agent: .codex)])),
            AnyView(opening()),
        ]
        for view in views {
            #expect(renderPNG(NSHostingController(rootView: view), size: Self.sheet) != nil)
        }
    }

    /// Claude's terminal being opened.
    private func opening() -> some View {
        let model = AgentFixtures.model()
        model.apply(hostFeatures: [.signInTerminal])
        model.beginLogin(.claude)
        model.openSignInTerminal()
        return SignInSheet(model: model, flow: model.agents.login!)
    }

    // MARK: Session view

    @Test func needsLoginBannerAndRestart() {
        let model = AgentFixtures.model(states: [AgentFixtures.lifecycle("s-e5d2", needsLogin: true, restart: true)])
        model.show(.sessions)
        model.select(session: "s-e5d2")
        model.apply(.timeline(sessionId: "s-e5d2", items: TimelineFixtures.toolHeavy, reset: true))
        assertAppearances(
            of: RootView(model: model, terminalHost: HostAddress("studio.local")), size: SnapshotSize.window,
            named: "session-needs-login")
        #expect(SessionBanner.loginRequired(.claude).title(agentName: "Claude") == "Claude needs you to sign in")
    }

    @Test func signInSheetOverTheWindowAndRestarting() {
        let model = AgentFixtures.model(states: [AgentFixtures.lifecycle("s-e5d2", busy: true)])
        model.show(.sessions)
        model.select(session: "s-e5d2")
        model.apply(.timeline(sessionId: "s-e5d2", items: [], reset: true))
        model.toggleComposerMenu(.model)
        model.beginLogin(.claude)
        #expect(renderPNG(NSHostingController(rootView: RootView(model: model, terminalHost: nil)), size: SnapshotSize.window) != nil)
    }

    // MARK: Settings

    @Test func settingsAgents() throws {
        let rig = try ShellRig()
        let model = AgentFixtures.model(inventory: [
            AgentFixtures.claude(loggedIn: true, expires: Fixtures.now.addingTimeInterval(3 * 86_400)),
            AgentFixtures.codex(loggedIn: false, update: true, latest: "0.99.0"),
        ])
        var environment = rig.environment()
        environment.fontFamilies = { ["SF Mono"] }
        environment.home = rig.root.base.path
        let shell = AppShell(environment: environment, model: model)
        model.apply(.agentInventory([
            AgentFixtures.claude(loggedIn: true, expires: Fixtures.now.addingTimeInterval(3 * 86_400)),
            AgentFixtures.codex(loggedIn: false, update: true, latest: "0.99.0"),
        ]))
        model.setDefaultAgent(.claude)
        model.setDefaultModel("sonnet", for: .claude)
        model.setDefaultEffort("medium", for: .claude)
        model.updateAgent(.codex)
        assertAppearances(of: SettingsView(shell: shell, section: .agents), size: SettingsView.size, named: "settings-agents")
        // Waiting for the host, and a sign-in started here.
        model.apply(.agentInventory([]))
        #expect(renderPNG(NSHostingController(rootView: SettingsView(shell: shell, section: .agents)), size: SettingsView.size) != nil)
        model.beginLogin(.codex, from: .settings)
        #expect(renderPNG(NSHostingController(rootView: SettingsView(shell: shell, section: .agents)), size: SettingsView.size) != nil)
    }

}
