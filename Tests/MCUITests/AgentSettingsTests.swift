import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// Settings → Agents: the rows, the defaults New session uses, and the buttons.
@MainActor
struct AgentSettingsTests {
    let sent = SentMessages()

    @Test func rowsDescribeEachAgent() {
        let model = AgentFixtures.model(inventory: [
            AgentFixtures.claude(loggedIn: true, expires: Fixtures.now.addingTimeInterval(3 * 86_400)),
            AgentFixtures.codex(loggedIn: false, update: true, latest: "0.99.0"),
            AgentFixtures.claude().with(agent: .unknown),
        ])
        let rows = model.agentSettingsRows()
        #expect(rows.map(\.id) == [.claude, .codex])
        #expect(rows[0].installation == "Installed · v2.1.4")
        #expect(rows[0].signIn == "Signed in · ends in 3d")
        #expect(!rows[0].isSignedOut)
        #expect(rows[0].update == nil)
        #expect(rows[1].signIn == "Signed out")
        #expect(rows[1].isSignedOut)
        #expect(rows[1].update == "v0.99.0 available")
        #expect(rows[1].canUpdate && rows[1].isUsable)
    }

    @Test(arguments: [
        (AgentFixtures.codex(installed: false, usable: false, loggedIn: nil), "Not installed", "Sign-in unknown"),
        (AgentFixtures.codex(usable: false, loggedIn: nil), "Installed, not answering", "Sign-in unknown"),
        (AgentFixtures.claude(loggedIn: true, expires: Fixtures.ago(10)), "Installed · v2.1.4", "Sign-in ended"),
        (AgentFixtures.claude(loggedIn: true), "Installed · v2.1.4", "Signed in"),
    ])
    func installationAndSignIn(status: AgentStatus, installation: String, signIn: String) {
        let model = AgentFixtures.model(inventory: [status])
        let row = model.agentSettingsRows()[0]
        #expect(row.installation == installation)
        #expect(row.signIn == signIn)
    }

    @Test func anUnsupportedCodexSaysWhy() {
        let status = AgentStatus(
            agent: .codex, installed: true, usable: false, path: nil, version: "0.180.0", loggedIn: true, loginExpiresAt: nil,
            updateAvailable: nil, latestVersion: nil, models: [], defaultModel: nil, defaultEffort: nil, isDefault: false,
            unusableReason: "Octopod supports Codex 0.172; this Mac has 0.180.0\u{1B}[31m")
        let row = AgentFixtures.model(inventory: [status]).agentSettingsRows()[0]
        #expect(row.installation == "Octopod supports Codex 0.172; this Mac has 0.180.0")
        #expect(!row.isUsable)
    }

    @Test func anUpdateWithoutAVersionStillShows() {
        let model = AgentFixtures.model(inventory: [AgentFixtures.codex(update: true)])
        #expect(model.agentSettingsRows()[0].update == "Update available")
        let unversioned = AgentStatus(
            agent: .codex, installed: true, usable: true, path: nil, version: nil, loggedIn: true, loginExpiresAt: nil,
            updateAvailable: nil, latestVersion: nil, models: [], defaultModel: nil, defaultEffort: nil, isDefault: false)
        #expect(AgentFixtures.model(inventory: [unversioned]).agentSettingsRows()[0].installation == "Installed")
    }

    @Test func defaultsAreSavedAndReadBack() {
        let defaults = AgentFixtures.defaults()
        let model = AgentFixtures.model(defaults: defaults)
        model.setDefaultAgent(.codex)
        model.setDefaultModel("opus", for: .claude)
        model.setDefaultEffort("xhigh", for: .claude)
        #expect(defaults.defaultAgent == .codex)
        #expect(defaults.model(for: .claude) == "opus")
        #expect(defaults.effort(for: .claude) == "xhigh")
        #expect(model.defaultEfforts(for: .claude) == ["low", "medium", "high", "xhigh"])
        // Sonnet takes no xhigh: the effort is dropped with the switch.
        model.setDefaultModel("sonnet", for: .claude)
        #expect(model.agentDefaults[.claude] == ModelChange(model: "sonnet", effort: nil))
        #expect(defaults.effort(for: .claude) == nil)
        // A second model reads them back.
        let again = AgentFixtures.model(defaults: defaults)
        #expect(again.defaultAgentSetting == .codex)
        #expect(again.agentDefaults[.claude]?.model == "sonnet")
        model.setDefaultAgent(nil)
        #expect(defaults.defaultAgent == nil)
        // Without stored defaults nothing is saved, but the choice still holds.
        let unsaved = AgentFixtures.model()
        unsaved.setDefaultModel("opus", for: .claude)
        #expect(unsaved.agentDefaults[.claude]?.model == "opus")
    }

    @Test func theButtonsCallTheModel() throws {
        let model = AgentFixtures.model(sent: sent)
        let row = try #require(model.agentSettingsRows().last)
        let card = AgentSettingsCard(model: model, row: row)
        card.update()
        #expect(sent.all.last == .updateAgent(agent: .codex))
        card.chooseModel("gpt-6.2-codex")
        card.chooseEffort("low")
        #expect(model.agentDefaults[.codex] == ModelChange(model: "gpt-6.2-codex", effort: "low"))
        card.signIn()
        #expect(sent.all.last == .beginLogin(agent: .codex))
        #expect(model.agents.login?.origin == .settings)
        DefaultAgentSegment(model: model, agent: .codex).select()
        #expect(model.defaultAgentSetting == .codex)
        DefaultAgentSegment(model: model, agent: nil).select()
        #expect(model.defaultAgentSetting == nil)
    }
}
