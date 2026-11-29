import Foundation
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

/// A thread message from the supervisor proposing a session.
extension ProjectFixtures {
    static func proposal(
        _ n: Int, prompt: String = "Add an e2e test that drops the host connection mid-approval.",
        idea: UUID? = Fixtures.id(101), age: TimeInterval = 200, role: ThreadMessage.Role = .supervisor
    ) -> ThreadMessage {
        ThreadMessage(
            id: Fixtures.id(200 + n), projectPath: path, role: role, body: "Here is a session for it.",
            at: Fixtures.ago(age), ideaId: nil, action: .startSession(ideaId: idea, prompt: prompt))
    }

    static var threadWithProposal: [ThreadMessage] {
        [message(1, .user, "Start a session with the first idea.", age: 260), proposal(2)]
    }
}

/// S4: "Start session" on an idea card or a thread proposal, the permission pick, and the start.
@MainActor
struct StartFromSupervisorTests {
    typealias F = ProjectFixtures
    let sent = SentMessages()

    func opened(thread: [ThreadMessage] = F.threadWithProposal, defaults: SessionDefaults? = nil) -> AppModel {
        let model = Models.projectPage(state: F.state(thread: thread))
        if let defaults {
            model.useSessionDefaults(defaults)
        }
        let sent = sent
        model.onSend = { sent.record($0) }
        return model
    }

    var starts: [ClientMessage] {
        sent.all.filter { if case .startSession = $0 { true } else { false } }
    }

    func key(_ character: Character, _ modifiers: EventModifiers = []) -> KeyInput {
        KeyInput(key: character, modifiers: modifiers)
    }

    // MARK: Models

    @Test func anIdeaStartsWithItsPromptElseItsTitleAndRationale() {
        let model = opened()
        let page = model.projectPage!
        #expect(page.idea(Fixtures.id(101))?.startPrompt == F.ideas[0].proposedPrompt)
        #expect(page.idea(Fixtures.id(102))?.startPrompt
            == "Should ended sessions stay listed for a day?\n\nEnded sessions vanish at once. Keeping them a day makes Resume easy, but the list grows.")
        let blank = IdeaCardModel(F.idea(9, title: "T\u{1B}[1m", rationale: "R\u{202E}", prompt: " \n "))
        #expect(blank.startPrompt == "T\n\nR")
    }

    @Test func onlyTheSupervisorsSessionProposalsAreShown() throws {
        let proposal = try #require(ThreadBubbleModel(F.proposal(1, prompt: "Go \u{1B}[2Jnow\u{202E}")).proposal)
        #expect(proposal == SessionProposalModel(.startSession(ideaId: Fixtures.id(101), prompt: "Go now")))
        #expect(proposal.prompt == "Go now" && proposal.ideaId == Fixtures.id(101))
        #expect(ThreadBubbleModel(F.proposal(2, role: .user)).proposal == nil)
        #expect(ThreadBubbleModel(F.proposal(3, prompt: "\u{1B}\u{202E}\n ")).proposal == nil)
        #expect(SessionProposalModel(.unknown) == nil)
        #expect(ThreadBubbleModel(F.message(4, .supervisor, "plain")).proposal == nil)
        let long = try #require(SessionProposalModel(.startSession(ideaId: nil, prompt: String(repeating: "a ", count: 3_000))))
        #expect(long.prompt.count <= SupervisorText.Limits.prompt + 1)
    }

    // MARK: The idea card flow

    @Test(arguments: PermissionModeStyle.startModes)
    func pickingAModeStartsTheIdeaInItsProjectAtOnce(mode: PermissionMode) {
        let model = opened()
        let page = model.projectPage!
        let target = StartTarget.idea(Fixtures.id(101))
        model.openStartPicker(target)
        #expect(page.startPicker == target)
        #expect(starts.isEmpty)
        model.startShown(target, mode: mode)
        #expect(sent.all == [
            .startSession(
                projectPath: F.path, prompt: F.ideas[0].proposedPrompt, permissionMode: mode,
                origin: StartOrigin(messageId: nil, ideaId: Fixtures.id(101)), title: "Cover the reconnect path with an end-to-end test"),
            .acceptIdea(id: Fixtures.id(101), startsSession: true),
        ])
        #expect(model.newSessionPermissionMode == mode)
        #expect(!model.isComposingSession)
        #expect(page.startPicker == nil)
        #expect(page.started == [target])
        // Started once: the card cannot start it again on this visit.
        model.openStartPicker(target)
        model.startShown(target, mode: mode)
        #expect(page.startPicker == nil)
        #expect(starts.count == 1)
    }

    @Test func theAcceptedIdeaShowsAcceptedAndNoNewSessionPanelOpens() {
        let model = opened()
        model.startShown(.idea(Fixtures.id(103)), mode: .rules)
        let accepted = F.idea(3, title: "A weekly digest of decided requests", status: .accepted, age: 1_800)
        model.apply(.ideaUpdated(accepted))
        #expect(model.projectPage?.idea(Fixtures.id(103))?.status == .accepted)
        #expect(!model.isComposingSession)
        #expect(model.isShowingProject)
    }

    @Test func theNewSessionOpensWhenItAppears() {
        let model = opened()
        model.startShown(.idea(Fixtures.id(101)), mode: .acceptEdits)
        let session = SessionInfo(
            id: "s-new", name: "mission-control-0042", projectPath: F.path, status: .working, lastActivity: Fixtures.now,
            task: nil)
        model.apply(.event(seq: 50, .sessionUpdated(session)))
        #expect(!model.isShowingProject)
        #expect(model.selection.area == .sessions)
        #expect(model.selection.sessionId == "s-new")
    }

    @Test func theRememberedModeIsTheDefaultAndAPickIsRemembered() {
        let scratch = ScratchDefaults()
        let defaults = SessionDefaults(defaults: scratch.defaults)
        defaults.save(permissionMode: .acceptEdits)
        let model = opened(defaults: defaults)
        #expect(model.newSessionPermissionMode == .acceptEdits)
        #expect(StartModePill.kind(.acceptEdits, remembered: model.newSessionPermissionMode) == .primary)
        #expect(StartModePill.kind(.rules, remembered: model.newSessionPermissionMode) == .outline)
        #expect(StartModePill.kind(.bypass, remembered: .bypass) == .deny)
        #expect(StartModePill.kind(.rules, remembered: .rules) == .primary)
        model.startShown(.idea(Fixtures.id(102)), mode: .rules)
        #expect(defaults.permissionMode == .rules)
    }

    @Test func nothingStartsWithoutTheHostOrForAnIdeaNoLongerShown() {
        let model = opened()
        model.openStartPicker(.idea(Fixtures.id(999)))
        model.openStartPicker(.message(Fixtures.id(201)))
        #expect(model.projectPage?.startPicker == nil)
        model.startShown(.idea(Fixtures.id(999)), mode: .rules)
        model.apply(.reconnecting(attempt: 1))
        model.openStartPicker(.idea(Fixtures.id(101)))
        #expect(model.projectPage?.startPicker == nil)
        model.startShown(.idea(Fixtures.id(101)), mode: .bypass)
        #expect(sent.all.isEmpty)
        model.closeProjectPage()
        model.cancelStartPicker()
        model.startShown(.idea(Fixtures.id(101)), mode: .rules)
        #expect(sent.all == [.closeProject(projectPath: F.path)])
    }

    // MARK: The thread's proposal

    @Test func aProposalStartsTheSameWayAndAcceptsItsIdea() {
        let model = opened()
        let page = model.projectPage!
        let target = StartTarget.message(Fixtures.id(202))
        model.openStartPicker(target)
        #expect(page.startPicker == target)
        model.startShown(target, mode: .rules)
        #expect(sent.all == [
            .startSession(
                projectPath: F.path, prompt: "Add an e2e test that drops the host connection mid-approval.",
                permissionMode: .rules, origin: StartOrigin(messageId: Fixtures.id(202), ideaId: Fixtures.id(101)), title: "Cover the reconnect path with an end-to-end test"),
            .acceptIdea(id: Fixtures.id(101), startsSession: true),
        ])
        #expect(page.started.contains(target))
    }

    @Test func aProposalWithoutAnIdeaOnThePageStartsWithoutAccepting() {
        let model = opened(thread: [F.proposal(1, idea: nil), F.proposal(2, prompt: "Other", idea: Fixtures.id(999))])
        model.startShown(.message(Fixtures.id(201)), mode: .acceptEdits)
        model.startShown(.message(Fixtures.id(202)), mode: .acceptEdits)
        #expect(sent.all == [
            .startSession(
                projectPath: F.path, prompt: "Add an e2e test that drops the host connection mid-approval.",
                permissionMode: .acceptEdits, origin: StartOrigin(messageId: Fixtures.id(201), ideaId: nil)),
            .startSession(
                projectPath: F.path, prompt: "Other", permissionMode: .acceptEdits,
                origin: StartOrigin(messageId: Fixtures.id(202), ideaId: Fixtures.id(999))),
        ])
    }

    // MARK: Keys

    @Test func sOpensThePickerAndADigitStarts() {
        let model = opened()
        let page = model.projectPage!
        let target = StartTarget.idea(Fixtures.id(101))
        #expect(!model.handleShownStartKey(key("1"), target: target))
        #expect(!model.handleShownStartKey(key("s", .command), target: target))
        #expect(model.handleShownStartKey(key("s"), target: target))
        #expect(page.startPicker == target)
        #expect(!model.handleShownStartKey(key("j"), target: target))
        #expect(!model.handleShownStartKey(key("4"), target: target))
        #expect(!model.handleShownStartKey(key("0"), target: target))
        #expect(model.handleShownStartKey(key("3"), target: target))
        #expect(sent.all.first == .startSession(
            projectPath: F.path, prompt: F.ideas[0].proposedPrompt, permissionMode: .bypass,
            origin: StartOrigin(messageId: nil, ideaId: Fixtures.id(101)), title: "Cover the reconnect path with an end-to-end test"))
        // Started: `s` does nothing more.
        #expect(!model.handleShownStartKey(key("s"), target: target))
    }

    @Test func escapeClosesThePickerAndOnlyThePicker() {
        let model = opened()
        let page = model.projectPage!
        let target = StartTarget.message(Fixtures.id(202))
        #expect(!model.handleShownStartKey(key(KeyEquivalent.escape.character), target: target))
        #expect(model.handleShownStartKey(key("s"), target: target))
        #expect(model.handleShownStartKey(key(KeyEquivalent.escape.character), target: target))
        #expect(page.startPicker == nil)
        #expect(model.isShowingProject)
        #expect(starts.isEmpty)
        // Picker on one card: the other card's digits are not its own.
        #expect(model.handleShownStartKey(key("s"), target: .idea(Fixtures.id(102))))
        #expect(!model.handleShownStartKey(key("2"), target: target))
        #expect(model.handleShownStartKey(key("2"), target: .idea(Fixtures.id(102))))
        #expect(starts == [.startSession(
            projectPath: F.path, prompt: model.projectPage!.idea(Fixtures.id(102))!.startPrompt, permissionMode: .acceptEdits,
            origin: StartOrigin(messageId: nil, ideaId: Fixtures.id(102)), title: "Should ended sessions stay listed for a day?")])
    }

    @Test func keysNeedAPageAndAConnection() {
        let model = opened()
        model.apply(.reconnecting(attempt: 1))
        #expect(!model.handleShownStartKey(key("s"), target: .idea(Fixtures.id(101))))
        model.closeProjectPage()
        #expect(!model.handleShownStartKey(key("s"), target: .idea(Fixtures.id(101))))
    }

    // MARK: Views, called directly

    @Test func theCardsButtonsAndKeys() {
        let model = opened()
        let page = model.projectPage!
        let idea = StartTarget.idea(Fixtures.id(101))
        StartSessionButton(model: model, target: idea, help: "", canStart: true).open()
        #expect(page.startPicker == idea)
        StartSessionPicker(model: model, target: idea, approvedPrompt: F.ideas[0].proposedPrompt ?? "").cancel()
        #expect(page.startPicker == nil)
        let keys = StartKeys(model: model, target: idea, approvedPrompt: F.ideas[0].proposedPrompt)
        #expect(keys.handle(FakeKeyPress(key: KeyEquivalent("s"), modifiers: [])) == .handled)
        keys.focusWhenOpened()
        #expect(keys.handle(FakeKeyPress(key: KeyEquivalent("x"), modifiers: [])) == .ignored)
        StartModePill(model: model, target: idea, mode: .acceptEdits, approvedPrompt: F.ideas[0].proposedPrompt ?? "").start()
        keys.focusWhenOpened()
        #expect(sent.all.first == .startSession(
            projectPath: F.path, prompt: F.ideas[0].proposedPrompt, permissionMode: .acceptEdits,
            origin: StartOrigin(messageId: nil, ideaId: Fixtures.id(101)), title: "Cover the reconnect path with an end-to-end test"))
        #expect(PermissionModeStyle.startModes.map(StartModePill.key) == ["1", "2", "3"])
        // A mode the pickers do not offer has no key.
        #expect(StartModePill.key(.plan) == nil)
    }
}

/// The idea card with its picker open and the thread's proposal card, dark and light.
@MainActor
@Suite(.serialized, .snapshots(record: .missing))
struct StartFromSupervisorSnapshotTests {
    typealias F = ProjectFixtures

    @Test func ideaCardPickerAndProposalCard() {
        let model = Models.projectPage(state: F.state(ideas: [F.ideas[0]], thread: F.threadWithProposal))
        model.openStartPicker(.idea(Fixtures.id(101)))
        assertAppearances(of: ProjectPageSnapshotTests.window(model), size: SnapshotSize.window, named: "project-start-picker")
    }

    @Test func proposalCardPickerAndAStartedIdea() {
        let model = Models.projectPage(state: F.state(ideas: [F.ideas[2]], thread: F.threadWithProposal))
        model.startShown(.idea(Fixtures.id(103)), mode: .rules)
        model.openStartPicker(.message(Fixtures.id(202)))
        assertAppearances(of: ProjectPageSnapshotTests.window(model), size: SnapshotSize.window, named: "project-proposal-picker")
    }
}
