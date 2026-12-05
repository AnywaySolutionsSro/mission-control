import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// New session with two usable agents (the agent step), the Options row and resume mode.
@MainActor
struct NewSessionAgentTests {
    let sent = SentMessages()

    func path(_ name: String) -> String {
        "/Users/me/code/" + name
    }

    @discardableResult
    func press(_ model: AppModel, _ key: Character, _ modifiers: EventModifiers = []) -> Bool {
        model.handle(KeyInput(key: key, modifiers: modifiers))
    }

    static let enter = KeyEquivalent.return.character
    static let down = KeyEquivalent.downArrow.character
    static let right = KeyEquivalent.rightArrow.character
    static let tab = KeyEquivalent.tab.character

    // MARK: Agent step

    @Test func oneUsableAgentHasNoAgentStep() {
        let model = AgentFixtures.model(inventory: [AgentFixtures.claude(), AgentFixtures.codex(usable: false)], sent: sent)
        model.beginNewSession()
        #expect(model.newSessionSteps == [.project, .permissions, .name, .prompt])
        #expect(model.newSessionAgents == [.claude])
        model.goToNewSessionStep(.agent)
        #expect(model.newSessionStep == .project)
        // No inventory at all: Claude alone.
        let bare = AgentFixtures.model(inventory: [])
        #expect(bare.newSessionAgents == [.claude])
    }

    @Test func twoUsableAgentsShowTheStepWithClaudePreselected() {
        let model = AgentFixtures.model(sent: sent)
        model.beginNewSession()
        #expect(model.newSessionSteps == [.project, .agent, .permissions, .name, .prompt])
        #expect(model.newSessionAgents == [.claude, .codex])
        #expect(model.newSessionAgent == .claude)
        // Return walks every step in order: project, agent, permissions, name, then the prompt.
        press(model, Self.enter)
        #expect(model.newSessionStep == .agent)
        press(model, Self.enter)
        #expect(model.newSessionStep == .permissions)
        press(model, Self.enter)
        #expect(model.newSessionStep == .name)
        model.confirmNewSessionStep()
        #expect(model.newSessionStep == .prompt)
        model.newSessionPrompt = "Polish the grid"
        model.confirmNewSessionStep()
        #expect(sent.all.last == .startSession(projectPath: path("atelier"), prompt: "Polish the grid", permissionMode: .rules))
        #expect(!model.isComposingSession)
    }

    @Test func theAgentStepTakesArrowsAndDigits() {
        let model = AgentFixtures.model(sent: sent)
        model.beginNewSession()
        press(model, Self.enter)
        #expect(press(model, Self.right))
        #expect(model.newSessionAgent == .codex)
        #expect(model.newSessionStep == .agent)
        #expect(press(model, Self.right))
        #expect(model.newSessionAgent == .claude)
        #expect(press(model, "2"))
        #expect(model.newSessionAgent == .codex)
        #expect(model.newSessionStep == .permissions)
        model.goToNewSessionStep(.agent)
        #expect(!press(model, "3"))
        #expect(!press(model, "x"))
        #expect(!press(model, "1", .shift))
        #expect(press(model, "1"))
        #expect(model.newSessionAgent == .claude)
        // A digit past the list does nothing.
        model.goToNewSessionStep(.agent)
        let only = AgentFixtures.model(inventory: [AgentFixtures.claude()])
        only.beginNewSession()
        only.pickAgent(at: 1)
        #expect(only.newSessionAgent == .claude)
    }

    @Test func tabWalksTheVisibleStepsAndChoosingAProjectGoesToTheAgent() {
        let model = AgentFixtures.model()
        model.beginNewSession()
        press(model, Self.tab)
        #expect(model.newSessionStep == .agent)
        model.chooseProject(path("docs-site"))
        #expect(model.newSessionStep == .agent)
        AgentChoice(agent: .codex, index: 2, version: nil, isSelected: false, onChoose: model.chooseAgent).choose()
        #expect(model.newSessionAgent == .codex)
        #expect(model.newSessionStep == .permissions)
    }

    @Test func theDefaultAgentComesFromSettingsThenTheHost() {
        let defaults = AgentFixtures.defaults()
        defaults.save(defaultAgent: .codex)
        let model = AgentFixtures.model(defaults: defaults)
        model.beginNewSession()
        #expect(model.newSessionAgent == .codex)
        // Settings names an agent that is not usable: the host's default wins.
        model.setDefaultAgent(.codex)
        model.apply(.agentInventory([AgentFixtures.claude(isDefault: false), AgentFixtures.codex(usable: false, isDefault: true)]))
        model.beginNewSession()
        #expect(model.newSessionAgent == .claude)
        let hostCodex = AgentFixtures.model(inventory: [AgentFixtures.claude(isDefault: false), AgentFixtures.codex(isDefault: true)])
        hostCodex.beginNewSession()
        #expect(hostCodex.newSessionAgent == .codex)
        // An unknown stored agent reads as unset.
        defaults.defaults.set("unknown", forKey: SessionDefaults.defaultAgentKey)
        #expect(defaults.defaultAgent == nil)
        defaults.defaults.set("robot", forKey: SessionDefaults.defaultAgentKey)
        #expect(defaults.defaultAgent == nil)
    }

    // MARK: Options

    @Test func optionsAreCollapsedAndOffTheReturnPath() {
        let model = AgentFixtures.model(sent: sent)
        model.beginNewSession()
        #expect(!model.isNewSessionOptionsOpen)
        #expect(model.newSessionOptionsSummary == "Default model · default effort")
        model.git.separateWorktree = true
        #expect(model.newSessionOptionsSummary == "Default model · default effort · own worktree")
        model.git.separateWorktree = false
        model.toggleNewSessionOptions()
        #expect(model.isNewSessionOptionsOpen)
        model.chooseNewSessionModel("sonnet")
        model.chooseNewSessionEffort("low")
        #expect(model.newSessionOptionsSummary == "Sonnet 5.5 · Low effort")
        #expect(model.newSessionEfforts == ["low", "medium", "high"])
        // An effort the new model does not take goes back to the default.
        model.chooseNewSessionEffort("high")
        model.chooseNewSessionModel("haiku")
        #expect(model.newSessionEffort == nil)
        model.chooseNewSessionModel("opus")
        model.chooseNewSessionEffort("xhigh")
        model.chooseNewSessionModel("opus")
        #expect(model.newSessionEffort == "xhigh")
        model.submitNewSession()
        #expect(sent.all.last == .startSession(
            projectPath: path("atelier"), prompt: nil, permissionMode: .rules, model: "opus", effort: "xhigh"))
        // The next panel opens collapsed, at the defaults.
        model.beginNewSession()
        #expect(!model.isNewSessionOptionsOpen)
        #expect(model.newSessionModel == nil && model.newSessionEffort == nil)
    }

    @Test func anotherAgentResetsTheOptions() {
        let model = AgentFixtures.model()
        model.beginNewSession()
        model.chooseNewSessionModel("sonnet")
        model.chooseAgent(.claude)
        #expect(model.newSessionModel == "sonnet")
        model.chooseAgent(.codex)
        #expect(model.newSessionModel == nil)
        #expect(model.newSessionEfforts == ["minimal", "low", "medium", "high"])
    }

    @Test func settingsDefaultsAreSentWhileTheHostStillOffersThem() {
        let defaults = AgentFixtures.defaults()
        defaults.save(model: "sonnet", effort: "medium", for: .claude)
        let model = AgentFixtures.model(sent: sent, defaults: defaults)
        model.beginNewSession()
        #expect(model.newSessionOptionsSummary == "Sonnet 5.5 · Medium effort")
        model.submitNewSession()
        #expect(sent.all.last == .startSession(
            projectPath: path("atelier"), prompt: nil, permissionMode: .rules, model: "sonnet", effort: "medium"))
        // A default the host no longer lists is dropped: the host's own default applies.
        model.setDefaultModel("retired-model", for: .claude)
        model.beginNewSession()
        model.submitNewSession()
        #expect(sent.all.last == .startSession(projectPath: path("atelier"), prompt: nil, permissionMode: .rules, effort: "medium"))
    }

    // MARK: Resume

    @Test func resumeListsTheProjectsConversationsAndResumesTheHighlightedOne() {
        let model = AgentFixtures.model(sent: sent)
        model.beginNewSession()
        model.setNewSessionMode(.resume)
        model.setNewSessionMode(.resume)
        #expect(model.newSessionSteps == [.project, .permissions, .conversation])
        #expect(model.newSessionStep == .project)
        press(model, Self.enter)
        // The mode it resumes in is a step of its own, never a silent reuse.
        #expect(model.newSessionStep == .permissions)
        press(model, "2")
        #expect(model.newSessionPermissionMode == .acceptEdits)
        #expect(model.newSessionStep == .conversation)
        #expect(sent.all.last == .listConversations(projectPath: path("atelier")))
        #expect(model.isLoadingConversations)
        #expect(model.newSessionConversations.isEmpty)
        model.apply(.conversations(projectPath: path("atelier"), items: AgentFixtures.conversations))
        #expect(!model.isLoadingConversations)
        #expect(model.newSessionConversation?.agent == .codex)
        #expect(press(model, Self.down))
        #expect(press(model, "j"))
        #expect(model.newSessionConversation?.firstPrompt == nil)
        #expect(!press(model, "x"))
        #expect(!press(model, "j", .shift))
        press(model, Self.enter)
        #expect(sent.all.last == .resumeConversation(
            projectPath: path("atelier"), agent: .claude, conversationId: "0b6c1f7e-1111-4c1e-9a55-000000000003",
            permissionMode: .acceptEdits))
        #expect(!model.isComposingSession)
    }

    @Test func clickingAConversationResumesIt() {
        let model = AgentFixtures.model(sent: sent)
        model.beginResume(projectPath: path("docs-site"))
        #expect(model.newSessionMode == .resume)
        #expect(model.newSessionStep == .conversation)
        #expect(model.newSessionProjectPath == path("docs-site"))
        model.apply(.conversations(projectPath: path("docs-site"), items: AgentFixtures.conversations))
        ConversationChoice(item: AgentFixtures.conversations[0], now: Fixtures.now, isSelected: false, onChoose: model.chooseConversation).choose()
        #expect(sent.all.last == .resumeConversation(
            projectPath: path("docs-site"), agent: .claude, conversationId: AgentFixtures.conversations[0].id,
            permissionMode: .rules))
    }

    @Test func resumingWithNothingToResumeStaysOnTheList() {
        let model = AgentFixtures.model(sent: sent)
        model.beginResume()
        #expect(model.newSessionStep == .project)
        model.submitNewSession()
        #expect(model.newSessionStep == .conversation)
        #expect(model.isComposingSession)
        // Back to a new conversation: the steps come back.
        model.setNewSessionMode(.start)
        #expect(model.newSessionStep == .project)
        #expect(model.newSessionSteps == [.project, .agent, .permissions, .name, .prompt])
    }

    @Test func offlineTheListIsNotAskedFor() {
        let model = AgentFixtures.model(sent: sent)
        model.apply(ConnectionState.reconnecting(attempt: 1))
        model.beginResume(projectPath: path("atelier"))
        #expect(!sent.all.contains(.listConversations(projectPath: path("atelier"))))
        #expect(!model.isLoadingConversations)
        model.newSessionProjectPath = nil
        #expect(!model.isLoadingConversations)
        #expect(model.newSessionConversations.isEmpty)
    }

    @Test func modeAndStepLabels() {
        #expect(NewSessionMode.allCases.map(\.title) == ["New", "Resume"])
        #expect(Set(NewSessionMode.allCases.map(\.symbol)).count == 2)
        #expect(NewSessionStep.agent.title == "Agent")
        #expect(NewSessionStep.conversation.title == "Conversation")
        #expect(NewSessionStep.agent.keyHint == "←→ or 1–2 choose · ↩ next")
        #expect(NewSessionStep.conversation.keyHint == "↑↓ choose · ↩ resume")
        let steps = NewSessionMode.start.steps(showsAgent: true)
        #expect(NewSessionStepState(.project, current: .agent, steps: steps) == .done)
        #expect(NewSessionStepState(.permissions, current: .agent, steps: steps) == .upcoming)
        #expect(ConversationChoice.title(AgentFixtures.conversations[2]) == ConversationChoice.untitled)
        #expect(ConversationChoice.title(AgentFixtures.conversations[0]) == "Add dark mode to the gallery")
    }

    @Test func modeSegmentsAndOptionChipsCallTheModel() {
        let model = AgentFixtures.model()
        model.beginNewSession()
        NewSessionModeSegment(model: model, mode: .resume).select()
        #expect(model.newSessionMode == .resume)
        model.setNewSessionMode(.start)
        OptionValueChip(title: "Opus", value: "opus", selected: nil, onChoose: model.chooseNewSessionModel).choose()
        #expect(model.newSessionModel == "opus")
        OptionValueChip(title: "Default", value: nil, selected: "opus", onChoose: model.chooseNewSessionModel).choose()
        #expect(model.newSessionModel == nil)
    }
}
