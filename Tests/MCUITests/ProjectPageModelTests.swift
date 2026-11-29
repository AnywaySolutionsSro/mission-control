import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// Opening and leaving the project page, its supervisor messages, intents and keys.
@MainActor
struct ProjectPageModelTests {
    typealias F = ProjectFixtures
    let sent = SentMessages()

    func makeModel(budget: SupervisorBudget? = F.budget(.active)) -> AppModel {
        let sent = sent
        let model = Models.typical()
        if let budget {
            model.apply(.supervisorBudget(budget))
        }
        model.onSend = { sent.record($0) }
        return model
    }

    func opened(budget: SupervisorBudget? = F.budget(.active)) -> AppModel {
        let model = makeModel(budget: budget)
        model.openProject(F.path)
        model.apply(.projectState(F.state()))
        return model
    }

    func key(_ character: Character, _ modifiers: EventModifiers = []) -> KeyInput {
        KeyInput(key: character, modifiers: modifiers)
    }

    // MARK: Navigation and the subscription

    @Test func openingSubscribesAndLeavingUnsubscribes() throws {
        let model = makeModel()
        model.openProject("")
        #expect(!model.isShowingProject)
        model.openProject(F.path)
        #expect(model.isShowingProject)
        let page = try #require(model.projectPage)
        #expect(page.name == "mission-control")
        #expect(page.budget?.state == .active)
        #expect(sent.all == [.openProject(projectPath: F.path)])
        model.openProject(F.path)
        #expect(sent.all.count == 1)

        model.openProject(F.other)
        #expect(sent.all.suffix(2) == [.closeProject(projectPath: F.path), .openProject(projectPath: F.other)])
        #expect(model.projectPage?.projectPath == F.other)

        model.closeProjectPage()
        #expect(model.projectPage == nil)
        #expect(sent.all.last == .closeProject(projectPath: F.other))
    }

    @Test func aProjectTheHostNeverListedIsNamedFromItsPath() {
        let model = makeModel()
        model.openProject("/tmp/stray-repo")
        #expect(model.projectPage?.name == "stray-repo")
    }

    @Test func showingAnAreaOrASessionLeavesThePage() {
        let model = makeModel()
        model.openProject(F.path)
        model.show(.decided)
        #expect(!model.isShowingProject)
        #expect(sent.all.last == .closeProject(projectPath: F.path))

        model.openProject(F.path)
        model.openLiveView(sessionId: "s-c04e")
        #expect(!model.isShowingProject)
        #expect(model.selection.area == .sessions)
        #expect(model.isShowingSession)
        #expect(model.shownSession?.id == "s-c04e")
    }

    @Test func theAreaUnderThePageIsKeptAndNoTerminalShows() {
        let model = makeModel()
        model.show(.sessions)
        model.select(session: "s-c04e")
        model.selectSessionPane(.terminal)
        #expect(model.showsLiveTerminal)
        model.openProject(F.path)
        #expect(!model.showsLiveTerminal)
        #expect(!model.isShowingSession)
        #expect(model.selection.area == .sessions)
        model.closeProjectPage()
        #expect(model.showsLiveTerminal)
    }

    /// The page covers the session view: its conversation stops streaming, its keys and
    /// commands rest, and all of it comes back when the page is left.
    @Test func thePageCoversTheSessionViewAndItsConversation() {
        let model = makeModel()
        model.apply(.connected)
        model.show(.sessions)
        model.select(session: "s-c04e")
        #expect(sent.all.last == .watchTimeline(sessionId: "s-c04e", after: nil))
        model.apply(.timeline(sessionId: "s-c04e", items: TimelineFixtures.withPlan, reset: true))
        // While the composer has focus, plain keys are typing; with the list focused they move.
        #expect(model.focusComposer())
        #expect(!model.handle(key("k")))
        model.isComposerFocused = false
        #expect(model.handle(key("k")))
        #expect(model.turnCursorId != nil)

        model.openProject(F.path)
        #expect(sent.all.suffix(2) == [.openProject(projectPath: F.path), .unwatchTimeline(sessionId: "s-c04e")])
        #expect(!model.isComposerFocused)
        #expect(model.turnCursorId == nil)
        #expect(!model.drivesConversation)
        // ⌘L, ⌘T and ⌘. act on a session that is on screen, and none is.
        #expect(!model.perform(.focusComposer))
        #expect(!model.perform(.toggleTerminal))
        #expect(!model.perform(.interrupt))
        #expect(model.sessionPane == .conversation)
        // Nor is any card: the deciding keys do nothing.
        #expect(model.decidableCard == nil)
        #expect(!model.handle(key("a")))

        model.closeProjectPage()
        #expect(model.drivesConversation)
        #expect(sent.all.last == .watchTimeline(sessionId: "s-c04e", after: model.selectedTimeline?.lastId))
        #expect(model.perform(.toggleTerminal))
    }

    @Test func aSessionStartedFromThePageOpensAndLeavesIt() {
        let model = makeModel()
        model.openProject(F.path)
        model.startSession(projectPath: F.path, prompt: "Write the tests")
        let started = Fixtures.session("s-new1", project: "mission-control", status: .working, age: 0, task: nil)
        model.apply(.event(seq: 50, .sessionUpdated(started)))
        #expect(!model.isShowingProject)
        #expect(model.selection.sessionId == "s-new1")
    }

    @Test func aReconnectResubscribes() {
        let model = makeModel()
        model.apply(.reconnecting(attempt: 1))
        model.apply(.connected)
        #expect(sent.all.isEmpty)
        model.openProject(F.path)
        model.apply(.connected)
        #expect(sent.all == [.openProject(projectPath: F.path)])
        model.apply(.reconnecting(attempt: 1))
        model.apply(.connected)
        #expect(sent.all == [.openProject(projectPath: F.path), .openProject(projectPath: F.path)])
    }

    @Test func thePageListsOnlyItsProjectsSessions() {
        let model = makeModel()
        #expect(model.projectPageSessions.isEmpty)
        model.openProject(F.path)
        #expect(model.projectPageSessions.map(\.id) == ["s-c04e"])
        model.openProject("/nowhere")
        #expect(model.projectPageSessions.isEmpty)
    }

    // MARK: Supervisor messages

    @Test func messagesReachTheOpenPageOnly() throws {
        let model = makeModel()
        model.apply(.projectState(F.state()))
        model.apply(.ideaUpdated(F.idea(1, title: "x")))
        model.apply(.threadMessage(F.message(1, .user, "x")))
        model.apply(.projectSummary(F.summary))
        #expect(model.projectPage == nil)

        model.openProject(F.path)
        model.apply(.projectState(F.state(ideas: [], thread: [])))
        model.apply(.ideaUpdated(F.idea(1, title: "New idea")))
        model.apply(.threadMessage(F.message(1, .supervisor, "Hello")))
        model.apply(.projectSummary(ProjectSummary(projectPath: F.path, generatedAt: Fixtures.now, headSha: nil, body: "Now")))
        model.apply(.supervisorBudget(F.budget(.limited, spent: 170)))
        let page = try #require(model.projectPage)
        #expect(page.ideas.map(\.title) == ["New idea"])
        #expect(page.thread.map(\.body) == ["Hello"])
        #expect(page.summary?.body == "Now")
        #expect(page.budget?.label == "Limited · $170 of $200")
        #expect(model.supervisorBudget?.spentUSD == 170)
    }

    // MARK: A host's draft

    @Test func aDraftFromTheHostOpensNewSessionAtThePrompt() {
        let model = opened()
        model.apply(.newSessionDraft(projectPath: F.path, prompt: "Add an e2e test\u{1B}[8m hidden\u{202E}\n\nthat drops the host."))
        #expect(model.isComposingSession)
        #expect(model.newSessionProjectPath == F.path)
        #expect(model.newSessionStep == .prompt)
        #expect(model.newSessionPrompt == "Add an e2e test hidden\n\nthat drops the host.")
        // Nothing starts until the user presses Return.
        #expect(!sent.all.contains { if case .startSession = $0 { true } else { false } })
        model.submitNewSession()
        #expect(sent.all.last == .startSession(projectPath: F.path, prompt: "Add an e2e test hidden\n\nthat drops the host.", permissionMode: .rules))
    }

    @Test func aDraftForAnUnknownProjectOrOverAPromptBeingWrittenIsIgnored() {
        let model = makeModel()
        model.apply(.newSessionDraft(projectPath: "/etc", prompt: "rm everything now"))
        #expect(!model.isComposingSession)

        model.beginNewSession()
        model.newSessionPrompt = "my own words"
        model.apply(.newSessionDraft(projectPath: F.path, prompt: "the supervisor's words"))
        #expect(model.newSessionPrompt == "my own words")

        model.newSessionPrompt = ""
        model.apply(.newSessionDraft(projectPath: F.path, prompt: "the supervisor's words"))
        #expect(model.newSessionPrompt == "the supervisor's words")
    }

    @Test func aDraftForTheOpenUnlistedProjectIsAccepted() {
        let model = makeModel()
        model.openProject("/tmp/stray-repo")
        model.apply(.newSessionDraft(projectPath: "/tmp/stray-repo", prompt: "Look around"))
        #expect(model.isComposingSession)
        #expect(model.newSessionProjectPath == "/tmp/stray-repo")
    }

    @Test func startAndDismissNeedTheHostAndAKnownIdea() {
        let model = opened()
        model.startFromSupervisor(.idea(Fixtures.id(999)), mode: .rules)
        model.dismissIdea(Fixtures.id(999))
        model.apply(.reconnecting(attempt: 1))
        model.startFromSupervisor(.idea(Fixtures.id(101)), mode: .rules)
        model.dismissIdea(Fixtures.id(101))
        #expect(sent.all.filter { $0 != .openProject(projectPath: F.path) }.isEmpty)
        #expect(model.projectPage?.ideas.count == 3)
        makeModel().startFromSupervisor(.idea(Fixtures.id(101)), mode: .rules)
        makeModel().dismissIdea(Fixtures.id(101))
        #expect(sent.all.count == 1)
    }

    @Test func dismissHidesTheCardAtOnceAndSendsWhenItsUndoToastGoes() {
        let model = opened()
        model.dismissIdea(Fixtures.id(102))
        #expect(model.projectPage?.ideas.map(\.id) == [Fixtures.id(101), Fixtures.id(103)])
        #expect(model.toast?.message == AppModel.ideaDismissedMessage)
        #expect(model.toast?.canUndo == true)
        #expect(!sent.all.contains(.dismissIdea(id: Fixtures.id(102), reason: nil)))
        model.dismissToast()
        #expect(sent.all.last == .dismissIdea(id: Fixtures.id(102), reason: nil))
        // Sent once: a later toast change sends nothing more.
        model.dismissToast()
        #expect(sent.all.filter { $0 == .dismissIdea(id: Fixtures.id(102), reason: nil) }.count == 1)
    }

    @Test func undoPutsADismissedIdeaBackAndSendsNothing() {
        let model = opened()
        model.dismissIdea(Fixtures.id(102))
        model.undoToast()
        #expect(model.toast == nil)
        #expect(model.projectPage?.ideas.map(\.id) == [Fixtures.id(101), Fixtures.id(102), Fixtures.id(103)])
        #expect(!sent.all.contains { if case .dismissIdea = $0 { true } else { false } })
        model.undoToast() // nothing held: nothing happens
        #expect(model.projectPage?.ideas.count == 3)
    }

    @Test func aNewToastSendsWhatTheUndoToastHeldBack() {
        let model = opened()
        model.dismissIdea(Fixtures.id(101))
        model.dismissIdea(Fixtures.id(102))
        #expect(sent.all.last == .dismissIdea(id: Fixtures.id(101), reason: nil))
        model.undoToast()
        #expect(model.projectPage?.ideas.map(\.id) == [Fixtures.id(102), Fixtures.id(103)])
        #expect(!sent.all.contains(.dismissIdea(id: Fixtures.id(102), reason: nil)))
    }

    // MARK: Refresh, ideas, thread

    @Test func refreshAndAskForIdeas() {
        let model = opened()
        #expect(model.canRefreshProject)
        model.refreshProjectSummary()
        model.requestIdeas()
        #expect(sent.all.suffix(2) == [.refreshProjectSummary(projectPath: F.path), .requestIdeas(projectPath: F.path)])
    }

    @Test(arguments: [
        (SupervisorBudget.State.stopped, false),
        (.notConfigured, false),
        (.limited, true),
        (.active, true),
    ])
    func onDemandWorkFollowsTheBudget(state: SupervisorBudget.State, allowed: Bool) {
        let model = opened(budget: F.budget(state))
        #expect(model.canRefreshProject == allowed)
        #expect(model.canSendThreadMessage == allowed)
        model.refreshProjectSummary()
        model.requestIdeas()
        model.projectPage?.draft = "hello there"
        model.sendThreadMessage()
        #expect(sent.all.count == (allowed ? 4 : 1))
    }

    @Test func nothingIsAskedWhileBusyOfflineOrWithoutAPage() {
        let model = makeModel()
        model.refreshProjectSummary()
        model.requestIdeas()
        model.sendThreadMessage()
        #expect(!model.canRefreshProject && !model.canSendThreadMessage)
        model.openProject(F.path)
        model.apply(.projectState(F.state(busy: true)))
        #expect(!model.canRefreshProject)
        #expect(model.canSendThreadMessage)
        model.apply(.reconnecting(attempt: 2))
        #expect(!model.canSendThreadMessage)
        #expect(sent.all == [.openProject(projectPath: F.path)])
    }

    @Test func sendingTheDraftCarriesTheDiscussedIdea() {
        let model = opened()
        model.discussIdea(Fixtures.id(999))
        #expect(model.projectPage?.discussingIdeaId == nil)
        model.discussIdea(Fixtures.id(102))
        model.projectPage?.draft = "Keep them a day.\nMaybe two."
        model.sendThreadMessage()
        #expect(sent.all.last == .sendThreadMessage(projectPath: F.path, text: "Keep them a day.\nMaybe two.", ideaId: Fixtures.id(102)))
        #expect(model.projectPage?.draft == "")
        let count = sent.all.count
        model.sendThreadMessage()
        #expect(sent.all.count == count)
        makeModel().discussIdea(Fixtures.id(102))
    }

    @Test func aMessageTooLongIsRefusedWithAToast() {
        let model = opened()
        model.projectPage?.draft = String(repeating: "a", count: AppModel.threadMessageLimit + 1)
        model.sendThreadMessage()
        #expect(model.toast?.kind == .error)
        #expect(model.projectPage?.draft.count == AppModel.threadMessageLimit + 1)
        #expect(sent.all == [.openProject(projectPath: F.path)])
    }

    // MARK: Keyboard

    @Test func pOpensTheSelectionsProject() {
        let model = makeModel()
        model.select(decision: Fixtures.id(3))
        #expect(model.handle(key("p")))
        #expect(model.selection.projectPath == F.path)

        model.show(.sessions)
        #expect(!model.handle(key("p")))
        // An open session's conversation leaves the plain keys to the app.
        model.select(session: "s-7f3a")
        #expect(model.handle(key("p")))
        #expect(model.selection.projectPath == F.other)
        // Its live terminal takes them; the intent still works.
        model.closeProjectPage()
        model.selectSessionPane(.terminal)
        #expect(!model.handle(key("p")))
        #expect(model.perform(.openProject))
        #expect(model.selection.projectPath == F.other)

        model.show(.decided)
        #expect(!model.handle(key("p")))
        model.show(.inbox)
        model.apply(.event(seq: 60, .snapshot(sessions: [], pending: Fixtures.decisions)))
        #expect(!model.handle(key("p")))
    }

    @Test func onThePageJKMoveAmongItsSessionsAndOOpens() {
        let model = makeModel()
        model.openProject(F.other)
        #expect(!model.handle(key("o")))
        #expect(model.handle(key("j")))
        #expect(model.selection.sessionId == "s-7f3a")
        #expect(model.handle(key("k")))
        #expect(model.selection.sessionId == "s-7f3a")
        #expect(model.handle(KeyInput(key: KeyEquivalent.return.character, modifiers: [])))
        #expect(!model.isShowingProject)
        #expect(model.selection == InboxSelection(area: .sessions, sessionId: "s-7f3a"))

        // A session of another project stays unopened from the page.
        model.openProject(F.path)
        #expect(!model.handle(key("o")))
    }

    @Test func decidingKeysDoNothingOnThePage() {
        let model = makeModel()
        model.openProject(F.path)
        #expect(!model.handle(key("a")))
        #expect(!model.handle(key("d")))
        #expect(model.handle(key("/")))
        model.approveSelected()
        #expect(sent.all == [.openProject(projectPath: F.path)])
    }

    @Test func rFocusesTheComposerAndEscapeLeaves() {
        let model = opened()
        #expect(model.handle(key("r")))
        #expect(model.projectPage?.composerFocusToken == 1)

        // While the composer has the keyboard, Escape only hands it back.
        model.setEditing(.threadMessage, true)
        #expect(model.handle(KeyInput(key: KeyEquivalent.escape.character, modifiers: [])))
        #expect(model.isShowingProject)
        model.setEditing(.threadMessage, false)

        model.query = "x"
        #expect(model.handle(KeyInput(key: KeyEquivalent.escape.character, modifiers: [])))
        #expect(model.isShowingProject)
        #expect(model.handle(KeyInput(key: KeyEquivalent.escape.character, modifiers: [])))
        #expect(!model.isShowingProject)
        #expect(!model.handle(KeyInput(key: KeyEquivalent.escape.character, modifiers: [])))
    }

    @Test func commandDigitsLeaveThePage() {
        let model = opened()
        #expect(model.handle(key("2", .command)))
        #expect(!model.isShowingProject)
        #expect(model.selection.area == .sessions)
    }

    @Test func pIsInTheKeyMap() {
        #expect(KeyMap.intent(for: key("p")) == .openProject)
    }
}
