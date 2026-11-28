import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// The agent store's reducers, and the sign-in link and code checks.
@MainActor
struct AgentStoreTests {
    @Test func theInventoryIsSortedClaudeFirstAndRead() {
        let store = AgentStore()
        #expect(store.apply(.agentInventory(AgentFixtures.both + [AgentFixtures.claude(isDefault: false).with(agent: .unknown)])))
        #expect(store.inventory.map(\.agent) == [.claude, .codex, .unknown])
        #expect(store.usableAgents == [.claude, .codex, .unknown])
        #expect(store.hostDefaultAgent == .claude)
        #expect(store.status(of: .codex)?.version == "0.98.0")
        #expect(store.models(of: .claude).count == 3)
        #expect(store.modelLabel("opus", agent: .claude) == "Opus 5.5")
        #expect(store.modelLabel("custom-model", agent: .claude) == "custom-model")
        #expect(store.modelLabel(nil, agent: .claude) == nil)
        #expect(store.efforts(of: .claude, model: "sonnet") == ["low", "medium", "high"])
        // An unknown model offers every effort any model takes, once each.
        #expect(store.efforts(of: .claude, model: nil) == ["low", "medium", "high", "xhigh"])
        #expect(AgentStore().efforts(of: .claude, model: nil).isEmpty)
    }

    @Test func aHostDefaultCodexIsPreselectedOnlyWhenUsable() {
        let store = AgentStore()
        store.apply(.agentInventory([AgentFixtures.claude(isDefault: false), AgentFixtures.codex(isDefault: true)]))
        #expect(store.hostDefaultAgent == .codex)
        store.apply(.agentInventory([AgentFixtures.claude(isDefault: false), AgentFixtures.codex(usable: false, isDefault: true)]))
        #expect(store.hostDefaultAgent == .claude)
        #expect(store.usableAgents == [.claude])
    }

    @Test func conversationsArriveNewestFirstAndEndTheLoading() {
        let store = AgentStore()
        store.markLoadingConversations("/p")
        #expect(store.loadingConversations == ["/p"])
        store.apply(.conversations(projectPath: "/p", items: AgentFixtures.conversations))
        #expect(store.conversations["/p"]?.map(\.id.last) == ["2", "1", "3"])
        #expect(store.loadingConversations.isEmpty)
    }

    @Test func aSettledLifecycleConfirmsASwitchOrRestart() {
        let store = AgentStore()
        store.markSwitching("s", ModelChange(model: "sonnet", effort: nil))
        store.markRestarting("s")
        store.apply(.sessionLifecycle(AgentFixtures.lifecycle("s", busy: true)))
        #expect(store.switching["s"] != nil)
        #expect(store.restarting == ["s"])
        store.apply(.sessionLifecycle(AgentFixtures.lifecycle("s", model: "sonnet")))
        #expect(store.switching.isEmpty)
        #expect(store.restarting.isEmpty)
        #expect(store.lifecycles["s"]?.model == "sonnet")
    }

    @Test func goneSessionsAreForgotten() {
        let store = AgentStore()
        store.apply(.sessionLifecycle(AgentFixtures.lifecycle("a")))
        store.apply(.sessionLifecycle(AgentFixtures.lifecycle("b")))
        store.markSwitching("b", ModelChange(model: nil, effort: "low"))
        store.markRestarting("b")
        store.keepLifecycles(of: ["a"])
        #expect(Array(store.lifecycles.keys) == ["a"])
        #expect(store.switching.isEmpty)
        #expect(store.restarting.isEmpty)
    }

    @Test func theLoginFlowFollowsTheHost() throws {
        let store = AgentStore()
        // Nothing started here: a completion or failure for nobody is ignored.
        #expect(store.apply(.loginCompleted(agent: .claude)))
        #expect(store.apply(.loginFailed(agent: .claude, reason: "x")))
        #expect(store.login == nil)
        store.startLogin(.claude, origin: .settings)
        #expect(store.login == LoginFlow(agent: .claude, origin: .settings, phase: .starting))
        store.apply(.loginPrompt(agent: .claude, url: AgentFixtures.claudeLink, userCode: nil, expiresAt: nil))
        let prompt = try #require(store.login?.prompt)
        #expect(prompt.link.url?.absoluteString == AgentFixtures.claudeLink)
        #expect(store.login?.origin == .settings)
        store.markLoginSubmitting()
        #expect(store.login?.phase == .submitting)
        #expect(store.login?.prompt == nil)
        // Another agent's outcome does not touch this flow.
        store.apply(.loginCompleted(agent: .codex))
        #expect(store.login?.phase == .submitting)
        store.apply(.loginCompleted(agent: .claude))
        #expect(store.login?.phase == .succeeded)
        #expect(store.login?.isFinished == true)
        store.apply(.loginFailed(agent: .claude, reason: "The sign-in \u{1B}[31mtimed out."))
        #expect(store.login?.phase == .failed("The sign-in timed out."))
        store.endLogin()
        #expect(store.login == nil)
        store.markLoginSubmitting()
        #expect(store.login == nil)
    }

    @Test func aPromptWithoutAStartedFlowOpensInTheSession() {
        let store = AgentStore()
        store.apply(.loginPrompt(agent: .codex, url: AgentFixtures.codexLink, userCode: "ABCD-12345", expiresAt: Fixtures.now))
        #expect(store.login?.origin == .session)
        #expect(store.login?.prompt?.userCode == "ABCD-12345")
        #expect(store.login?.isFinished == false)
    }

    @Test func updatesAreTrackedPerAgent() {
        let store = AgentStore()
        store.markUpdating(.codex)
        #expect(store.updates[.codex] == AgentUpdateProgress(phase: .started, message: nil))
        store.apply(.agentUpdate(agent: .codex, phase: .succeeded, message: "0.99.0"))
        #expect(store.updates[.codex] == AgentUpdateProgress(phase: .succeeded, message: "0.99.0"))
        #expect(!store.apply(.projects([])))
    }

    @Test func anErrorEndsWhatWaitsOnTheHost() {
        let store = AgentStore()
        store.markSwitching("s", ModelChange(model: "opus", effort: nil))
        store.markRestarting("s")
        store.markLoadingConversations("/p")
        store.startLogin(.claude, origin: .session)
        store.requestFailed()
        #expect(store.switching.isEmpty && store.restarting.isEmpty && store.loadingConversations.isEmpty)
        #expect(store.login?.phase == .failed("The host refused the sign-in."))
        // A prompt on screen is left alone (the error was about something else).
        store.apply(.loginPrompt(agent: .claude, url: AgentFixtures.claudeLink, userCode: nil, expiresAt: nil))
        store.requestFailed()
        #expect(store.login?.prompt != nil)
        store.markLoginSubmitting()
        store.requestFailed()
        #expect(store.login?.phase == .failed("The host refused the sign-in."))
    }

    // MARK: Link, code and countdown

    @Test(arguments: [
        AgentFixtures.claudeLink, AgentFixtures.codexLink, "HTTPS://claude.ai/x",
    ])
    func secureLinksAreShown(_ raw: String) {
        let link = LoginLink(raw)
        #expect(link.url != nil)
        #expect(link.display == link.url?.absoluteString)
    }

    @Test(arguments: [
        "http://claude.ai/oauth", "javascript:alert(1)", "https://user:pw@claude.ai/x", "https://claude.ai:8443/x",
        "https:///nohost", "https://claude.ai/a b", "https://claude.ai/\u{07}", "file:///etc/passwd", "",
        "https://claude.ai/" + String(repeating: "a", count: 5_000),
    ])
    func anythingElseIsNeverShownOrOpened(_ raw: String) {
        let link = LoginLink(raw)
        #expect(link == .invalid)
        #expect(link.url == nil)
        #expect(link.display.contains("isn’t a secure https address"))
    }

    @Test func deviceCodesAreCleaned() {
        #expect(LoginPrompt.cleanCode("ABCD-12345") == "ABCD-12345")
        #expect(LoginPrompt.cleanCode(nil) == nil)
        #expect(LoginPrompt.cleanCode("") == nil)
        #expect(LoginPrompt.cleanCode("ABCD 1234") == nil)
        #expect(LoginPrompt.cleanCode(String(repeating: "A", count: 17)) == nil)
        #expect(LoginPrompt.cleanCode("ÄBCD-1234") == nil)
    }

    @Test func theCountdownRunsDownToExpiry() {
        let prompt = LoginPrompt(link: .invalid, userCode: "ABCD-1234", expiresAt: Fixtures.now.addingTimeInterval(845))
        #expect(prompt.countdown(now: Fixtures.now) == "Expires in 14:05")
        #expect(prompt.countdown(now: Fixtures.now.addingTimeInterval(845)) == "Code expired — start again")
        #expect(LoginPrompt(link: .invalid, userCode: nil, expiresAt: nil).countdown(now: Fixtures.now) == nil)
    }

    @Test func pastedCodesAreCheckedLikeTheHostDoes() {
        #expect(LoginCode.clean("  abcDEF12#state \n") == "abcDEF12#state")
        #expect(LoginCode.problem("abcDEF12#state-._~") == nil)
        #expect(LoginCode.problem("   ") == "Paste the code the sign-in page shows.")
        #expect(LoginCode.problem("short") != nil)
        #expect(LoginCode.problem("has spaces inside it") != nil)
        #expect(LoginCode.problem(String(repeating: "a", count: 513)) != nil)
        #expect(LoginCode.problem("ünïcode-code-here") != nil)
    }

    @Test func storeOrderPutsUnknownLast() {
        #expect(AgentStore.order(.claude) < AgentStore.order(.codex))
        #expect(AgentStore.order(.codex) < AgentStore.order(.unknown))
    }
}

extension AgentStatus {
    /// The same status reported for another agent.
    func with(agent: AgentKind) -> AgentStatus {
        AgentStatus(
            agent: agent, installed: installed, usable: usable, path: path, version: version, loggedIn: loggedIn,
            loginExpiresAt: loginExpiresAt, updateAvailable: updateAvailable, latestVersion: latestVersion,
            models: models, defaultModel: defaultModel, defaultEffort: defaultEffort, isDefault: isDefault)
    }
}
