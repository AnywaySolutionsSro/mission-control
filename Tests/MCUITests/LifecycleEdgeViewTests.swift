import AppKit
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// The less common corners of the L2 views and choices, rendered or asked directly.
@MainActor
struct LifecycleEdgeViewTests {
    func renders(_ view: some View, size: CGSize = CGSize(width: 760, height: 400)) -> Bool {
        renderPNG(NSHostingController(rootView: view), size: size) != nil
    }

    @Test func onlyCodexUsableIsPreselected() {
        let model = AgentFixtures.model(inventory: [AgentFixtures.claude(usable: false), AgentFixtures.codex()])
        model.beginNewSession()
        #expect(model.newSessionAgent == .codex)
        #expect(model.newSessionSteps == [.project, .permissions, .name, .prompt])
    }

    @Test func clearingTheModelChecksTheEffortAgainstTheDefault() {
        let defaults = AgentFixtures.defaults()
        defaults.save(model: "haiku", effort: "high", for: .claude)
        let model = AgentFixtures.model(defaults: defaults)
        model.beginNewSession()
        // Haiku takes no effort: Settings' effort is not sent.
        #expect(model.newSessionLaunchChoice.model == "haiku")
        #expect(model.newSessionLaunchChoice.effort == nil)
        model.chooseNewSessionModel("opus")
        model.chooseNewSessionEffort("xhigh")
        model.chooseNewSessionModel(nil)
        #expect(model.newSessionEffort == nil)
    }

    @Test func stepPositionsOfHiddenSteps() {
        #expect(NewSessionStepState.position(of: .agent, in: NewSessionMode.start.steps(showsAgent: false)) == 0)
        #expect(NewSessionStepState(.agent, current: .conversation) == .upcoming)
    }

    @Test func rareRenders() {
        #expect(renders(AgentChoice(agent: .codex, index: 2, version: nil, isSelected: true, onChoose: { _ in })))
        let noEffort = SessionLifecycleModel(
            agent: .claude, modelLabel: "Haiku 5", model: "haiku", effort: nil, models: AgentFixtures.claudeModels,
            efforts: [], pending: nil, isBusy: false, restartAvailable: true, needsLogin: false, isSettled: false,
            isKnown: true)
        #expect(renders(RestartAction(lifecycle: noEffort, onRestart: {})))
        let actions = ComposerMenuActions(toggle: { _ in }, chooseModel: { _ in }, chooseEffort: { _ in }, restart: {}, signIn: {})
        #expect(renders(ComposerChips(
            agent: .claude, permissionMode: .rules, modelName: nil, contextUsed: nil,
            menus: ComposerMenus(lifecycle: noEffort, open: nil, actions: actions))))
    }
}
