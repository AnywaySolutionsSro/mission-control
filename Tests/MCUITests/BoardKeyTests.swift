import AppKit
import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// A6: the keys of the board, of a thread's cards and of a focused card (spec §8.4, §8.5).
/// Every key comes from `ShortcutCatalog`; nothing takes the keyboard by itself.
@MainActor
struct BoardKeyTests {
    typealias A = AssistantFixtures

    static let optionUp = KeyInput(key: KeyEquivalent.upArrow.character, modifiers: .option)
    static let optionDown = KeyInput(key: KeyEquivalent.downArrow.character, modifiers: .option)

    func plan(_ n: Int) -> ThreadMessage {
        A.message(n, .savePlan(SupervisorCardTests.longPlan(steps: 2)))
    }

    @Test func noCardTakesFocusWhenItArrives() throws {
        let model = Models.supervisorPanel(thread: [])
        model.apply(hostFeatures: [.supervisorAssistant])
        model.supervisorPanel.isFocused = true
        model.supervisorPanel.draft = "half a thought"
        let message = A.message(10, .savePlan(SupervisorCardTests.longPlan(steps: 2)), project: ThreadMessage.globalThread)
        model.apply(.threadMessage(message))
        model.apply(.proposalUpdated(A.record(message)))
        #expect(model.supervisorPanel.isFocused && model.supervisorPanel.draft == "half a thought")
        #expect(model.assistantCards.focused == nil && !model.board.hasKeyboard)
        #expect(model.cardIds(on: .panel) == [A.record(message).id])
    }

    @Test func returnOnAFocusedCardSendsActOnProposalOnce() throws {
        let message = plan(11)
        let (model, sent) = A.page([message])
        let record = A.record(message)
        #expect(!model.cardKey(.return))
        #expect(model.threadKey(Self.optionUp, on: .project))
        #expect(model.assistantCards.focused == record.id)
        #expect(model.cardKey(.return) && model.cardKey(.return))
        #expect(A.sentWithoutBoard(sent) == [.actOnProposal(id: record.id, selection: nil, proof: nil)])
    }

    @Test func xDismissesTheFocusedCard() throws {
        let message = plan(12)
        let (model, sent) = A.page([message])
        let record = A.record(message)
        _ = model.threadKey(Self.optionUp, on: .project)
        #expect(model.cardKey(.character("x")))
        #expect(A.sentWithoutBoard(sent) == [.dismissProposalRecord(id: record.id)])
        // The keyboard went back to the composer; a second `x` is the composer's text.
        #expect(model.assistantCards.focused == nil && !model.cardKey(.character("x")))
    }

    @Test func acceptingTheNewestProposalTakesTwoChords() throws {
        let older = plan(13)
        let newest = plan(14)
        let (model, sent) = A.page([older, newest])
        var chords = 0
        for key in [Self.optionUp, KeyInput.return] {
            chords += 1
            _ = model.threadKey(key, on: .project) || model.cardKey(key)
        }
        #expect(chords == 2 && A.sentWithoutBoard(sent) == [.actOnProposal(id: A.record(newest).id)])
    }

    @Test func optionArrowsWalkTheCardsAndEscapeGoesBack() throws {
        let first = plan(15)
        let second = plan(16)
        let (model, _) = A.page([first, second])
        // ⌥↓ from the composer: nothing.
        #expect(!model.threadKey(Self.optionDown, on: .project))
        #expect(!model.threadKey(.up, on: .project))
        _ = model.threadKey(Self.optionUp, on: .project)
        _ = model.threadKey(Self.optionUp, on: .project)
        _ = model.threadKey(Self.optionUp, on: .project)
        #expect(model.assistantCards.focused == A.record(first).id)
        _ = model.threadKey(Self.optionDown, on: .project)
        #expect(model.assistantCards.focused == A.record(second).id)
        // ⌥↓ past the newest card: back to the composer.
        let token = model.projectPage?.composerFocusToken ?? 0
        _ = model.threadKey(Self.optionDown, on: .project)
        #expect(model.assistantCards.focused == nil && model.projectPage?.composerFocusToken == token + 1)
        // Escape on a card goes back too; a key a card does not have is not taken.
        _ = model.threadKey(Self.optionUp, on: .project)
        #expect(!model.cardKey(.character("q")))
        #expect(model.cardKey(.escape) && model.assistantCards.focused == nil)
        // In the panel, the panel's composer gets it back.
        let panel = Models.supervisorPanel(thread: [])
        panel.apply(hostFeatures: [.supervisorAssistant])
        let message = A.message(17, .savePlan(SupervisorCardTests.longPlan(steps: 2)), project: ThreadMessage.globalThread)
        panel.apply(.threadMessage(message))
        panel.apply(.proposalUpdated(A.record(message)))
        _ = panel.threadKey(Self.optionUp, on: .panel)
        #expect(!panel.supervisorPanel.isFocused)
        panel.leaveCard()
        #expect(panel.supervisorPanel.isFocused)
        panel.leaveCard()
        #expect(!panel.threadKey(Self.optionUp, on: .project))
    }

    @Test func returnOnTheNextStepOpensItsBriefOrAsksForOne() throws {
        let (model, sent) = A.page([])
        let four = A.plan.steps[3]
        model.takeBoard(row: four.id)
        #expect(model.boardKey(.return))
        #expect(A.sentWithoutBoard(sent) == [.sendThreadMessage(projectPath: A.path, text: "Write the brief for step 4", ideaId: nil)])
        // With a brief for it open, Return puts the keyboard on that card instead.
        let message = A.message(18, .startBrief(A.brief("SessionBrain", step: four.id)))
        model.apply(.threadMessage(message))
        model.apply(.proposalUpdated(A.record(message)))
        _ = model.boardKey(.return)
        #expect(model.assistantCards.focused == A.record(message).id && !model.board.hasKeyboard)
        #expect(A.sentWithoutBoard(sent).count == 1)
        // A step with a session opens the session; a goal row or a done step asks for nothing.
        model.takeBoard(row: A.plan.steps[0].id)
        _ = model.boardKey(.return)
        model.takeBoard(row: A.goalId)
        _ = model.boardKey(.return)
        #expect(A.sentWithoutBoard(sent).count == 1)
        // A step of a goal of no project asks in the global thread (A7), not the page's.
        let other = GoalWithSteps(goal: A.goal("Tidy", id: Fixtures.id(901), project: nil), steps: [A.step(7, goal: Fixtures.id(901))])
        model.board.projectPath = nil
        model.apply(.goalUpdated(other))
        model.takeBoard(row: other.steps[0].id)
        _ = model.boardKey(.return)
        #expect(A.sentWithoutBoard(sent).filter { if case .sendThreadMessage = $0 { true } else { false } }.count == 1)
        #expect(A.sentWithoutBoard(sent).contains {
            if case .sendSupervisorMessage(let text, _) = $0 { text == "Write the brief for step 1 of the goal “Tidy”" } else { false }
        })
        // The page's own draft is left as it is.
        #expect(model.projectPage?.draft.isEmpty == true)
    }

    @Test func theBoardsKeysMoveEditFollowAndRemove() throws {
        let (model, sent) = A.page([])
        #expect(!model.boardKey(.character("q")))
        #expect(!model.boardKey(KeyInput(key: "n", modifiers: .command)))
        _ = model.boardKey(.character("j"))
        #expect(model.board.selection == A.goalId)
        _ = model.boardKey(.character("k"))
        #expect(model.board.selection == A.goalId)
        _ = model.boardKey(.down)
        #expect(model.board.selectedStep?.id == A.plan.steps[0].id)
        _ = model.boardKey(.character("x"))
        _ = model.boardKey(.character("f"))
        _ = model.boardKey(.character("e"))
        #expect(model.boardEditor?.goalId == A.goalId)
        model.cancelGoalEditor()
        _ = model.boardKey(.character("n"))
        #expect(model.boardEditor?.goalId == nil && model.boardEditor?.projectPath == A.path)
        model.cancelGoalEditor()
        model.board.select(A.goalId)
        _ = model.boardKey(.character("x"))
        // ⌫ on a step does nothing; on a goal it hides it behind an Undo toast, sent when it goes.
        model.board.select(A.plan.steps[1].id)
        _ = model.boardKey(.delete)
        #expect(model.board.hidden.isEmpty)
        model.board.select(A.goalId)
        _ = model.boardKey(.delete)
        #expect(model.board.shownGoals.isEmpty && model.toast?.canUndo == true)
        #expect(A.sentWithoutBoard(sent) == [
            .setStep(id: A.plan.steps[0].id, status: .todo), .followGoal(id: A.goalId, on: true),
            .saveGoal(A.goal(follows: true, status: .done)),
        ])
        model.undoToast()
        #expect(model.board.shownGoals.count == 1)
        model.board.select(A.goalId)
        _ = model.boardKey(.delete)
        model.flushHeldAction()
        #expect(A.sentWithoutBoard(sent).last == .removeGoal(id: A.goalId) && model.board.hidden.isEmpty)
        // Escape leaves the board; a fresh board's first k is its last row.
        model.takeBoard()
        let blur = model.blurToken
        _ = model.boardKey(.escape)
        #expect(!model.board.hasKeyboard && model.blurToken == blur + 1)
        let store = GoalBoardStore()
        _ = store.apply(.boardState([A.plan]))
        store.move(by: -1)
        #expect(store.selection == A.plan.steps[4].id)
        store.select(UUID())
        #expect(store.selection == nil)
        GoalBoardStore().move(by: 1)
    }

    @Test func everyHintComesFromTheShortcutCatalog() {
        func row(_ id: String) -> Shortcut? { ShortcutCatalog.all.first { $0.id == id } }
        #expect(AssistantKeys.hint(for: .cardPrimary, in: .proposalCard) == row("card-primary")?.hint)
        #expect(AssistantKeys.hint(for: .dismissCard, in: .proposalCard) == "X")
        #expect(AssistantKeys.hint(for: .previousCard, in: .thread) == "⌥↑")
        #expect(AssistantKeys.hint(for: .newGoal, in: .board) == "N" && AssistantKeys.hint(for: .removeGoal, in: .board) == "⌫")
        #expect(AssistantKeys.hint(for: .newGoal, in: .proposalCard) == nil)
        let board = GoalBoardStore()
        #expect(BoardView.newGoalHint(board) == nil)
        board.hasKeyboard = true
        #expect(BoardView.newGoalHint(board) == "N")
        #expect(GoalRow.followHelp(A.goal()).hasSuffix("(F)") && GoalRow.followHelp(A.goal(follows: true)).hasSuffix("(F)"))
        #expect(ShortcutGroup.title(for: .board) == "Goals board" && ShortcutGroup.title(for: .thread) == "Supervisor thread")
        #expect(ShortcutGroup.title(for: .proposalCard) == "Proposal card")
        #expect(ShortcutCatalog.collisions.isEmpty)
    }

    @Test func aStepSaysWhatItsSessionDerived() {
        func label(_ step: GoalStep, next: Bool = false) -> String { StepRow.status(step, isNext: next).label }
        #expect(label(A.step(1, manual: .done)) == "done" && label(A.step(1, manual: .skipped)) == "skipped")
        #expect(label(A.step(1, derived: .finished)) == "done" && label(A.step(1, derived: .running)) == "running")
        #expect(label(A.step(1, derived: .needsYou)) == "needs you" && label(A.step(1, derived: .failed)) == "failed")
        #expect(label(A.step(1, derived: .proposed)) == "brief proposed")
        #expect(label(A.step(1), next: true) == "next" && label(A.step(1)) == "to do")
        #expect(GoalRow.progress(A.plan) == "2 / 5" && GoalRow.title(A.goal("a\u{202E}b")) == "ab")
    }
}

/// ⌥↑ in the real editors: the text view hands the key to the thread before it moves the
/// caret, in the panel's composer and in a project's Thread.
@MainActor
@Suite(.serialized)
struct ThreadCardKeyWindowTests {
    typealias A = AssistantFixtures

    func find<View: NSView>(_ type: View.Type, in view: NSView?) -> [View] {
        guard let view else { return [] }
        return (view as? View).map { [$0] } ?? [] + view.subviews.flatMap { find(type, in: $0) }
    }

    func window(_ view: some View) -> NSWindow {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 900, height: 900), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.makeKeyAndOrderFront(nil)
        return window
    }

    static func optionArrow(_ keyCode: UInt16, in window: NSWindow, modifiers: NSEvent.ModifierFlags = .option) -> NSEvent {
        let key = keyCode == 126 ? "\u{F700}" : "\u{F701}"
        return NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: keyCode)!
    }

    func editor(in window: NSWindow) async throws -> ComposerTextView {
        var found: ComposerTextView?
        for _ in 0..<50 where found == nil {
            try await Task.sleep(for: .milliseconds(40))
            found = find(ComposerTextView.self, in: window.contentView).first
        }
        return try #require(found)
    }

    @Test(.timeLimit(.minutes(1))) func optionUpInThePanelsComposerFocusesTheNewestCard() async throws {
        let model = Models.supervisorPanel(thread: [])
        model.apply(hostFeatures: [.supervisorAssistant])
        let message = A.message(40, .savePlan(SupervisorCardTests.longPlan(steps: 2)), project: ThreadMessage.globalThread)
        model.apply(.threadMessage(message))
        model.apply(.proposalUpdated(A.record(message)))
        let window = window(SupervisorPanelComposer(model: model, panel: model.supervisorPanel).frame(width: 400))
        defer { window.close() }
        let editor = try await editor(in: window)
        // ⌥⇧↑ is the text view's, not the thread's.
        editor.keyDown(with: Self.optionArrow(126, in: window, modifiers: [.option, .shift]))
        editor.keyDown(with: Self.optionArrow(125, in: window))
        #expect(model.assistantCards.focused == nil)
        editor.keyDown(with: Self.optionArrow(126, in: window))
        #expect(model.assistantCards.focused == A.record(message).id)
        #expect(ComposerTextView.optionArrow(Self.optionArrow(40, in: window)) == nil)
    }

    @Test(.timeLimit(.minutes(1))) func optionUpInAProjectsThreadFocusesItsCard() async throws {
        let message = A.message(41, .savePlan(SupervisorCardTests.longPlan(steps: 2)))
        let (model, _) = A.page([message])
        let page = try #require(model.projectPage)
        let window = window(ProjectSupervisorColumn(model: model, page: page).frame(width: 520, height: 860))
        defer { window.close() }
        let editor = try await editor(in: window)
        editor.keyDown(with: Self.optionArrow(126, in: window))
        #expect(model.assistantCards.focused == A.record(message).id)
    }
}

/// The A6 client review: a plan card of an existing goal reads that goal first; a card that
/// has the keyboard walks on with ⌥↑ / ⌥↓ and lets go when it loses it; Escape goes back to
/// where the card was reached from.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct CardReviewTests {
    typealias A = AssistantFixtures

    @Test func aPlanForAGoalTheBoardLacksWaitsForThatGoalInThePanel() async throws {
        let model = Models.supervisorPanel(thread: [])
        model.apply(hostFeatures: [.supervisorAssistant, .assistantEdits])
        let sent = SentMessages()
        model.onSend = { sent.record($0) }
        let draft = PlanDraft(goalId: A.goalId, goalTitle: "Ship the Supervisor brain", projectPath: A.path,
                              steps: [DraftStep(stepId: A.plan.steps[3].id, title: "SessionBrain", workflow: .implement)], baseRevision: 3)
        let message = A.message(70, .savePlan(draft), project: ThreadMessage.globalThread)
        model.apply(.threadMessage(message))
        model.apply(.proposalUpdated(A.record(message)))
        guard case .plan(let waiting)? = model.assistantCard(messageId: message.id, action: message.action) else {
            Issue.record("expected a plan card")
            return
        }
        // No board yet: the removals cannot be shown, so Save does nothing and the card says why.
        #expect(!waiting.knowsCurrent && waiting.removed.isEmpty && !model.canAct(.plan(waiting), id: A.record(message).id))
        model.actOnCard(A.record(message).id)
        #expect(!sent.all.contains(.actOnProposal(id: A.record(message).id)))
        // Drawn, the card asks for the board; once its goal is there, Save works and shows the removals.
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: AssistantCard(model: model, messageId: message.id, kind: .plan(waiting), surface: .panel))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        while !sent.all.contains(.openBoard) { try await Task.sleep(for: .milliseconds(10)) }
        model.apply(.boardState([A.plan]))
        guard case .plan(let known)? = model.assistantCard(messageId: message.id, action: message.action) else { return }
        #expect(known.knowsCurrent && known.removed.count == 4 && model.canAct(.plan(known), id: A.record(message).id))
        model.actOnCard(A.record(message).id)
        #expect(sent.all.last == .actOnProposal(id: A.record(message).id))
        window.contentView = nil
        while !sent.all.contains(.closeBoard) { try await Task.sleep(for: .milliseconds(10)) }
    }

    @Test func aFocusedCardWalksOnAndLetsGo() {
        let first = A.message(71, .savePlan(SupervisorCardTests.longPlan(steps: 2)))
        let second = A.message(72, .savePlan(SupervisorCardTests.longPlan(steps: 2)))
        let (model, _) = A.page([first, second])
        let up = BoardKeyTests.optionUp
        let down = BoardKeyTests.optionDown
        _ = model.threadKey(up, on: .project)
        // The card has the keyboard: its own key handler walks on.
        #expect(model.cardKey(up) && model.assistantCards.focused == A.record(first).id)
        #expect(model.cardKey(down) && model.assistantCards.focused == A.record(second).id)
        let token = model.projectPage?.composerFocusToken ?? 0
        #expect(model.cardKey(down) && model.assistantCards.focused == nil && model.projectPage?.composerFocusToken == token + 1)
        // A card that loses the keyboard to a click elsewhere lets go; another card's loss does nothing.
        _ = model.threadKey(up, on: .project)
        model.cardLostFocus(A.record(first).id)
        #expect(model.assistantCards.focused == A.record(second).id)
        model.cardLostFocus(A.record(second).id)
        #expect(model.assistantCards.focused == nil && model.assistantCards.focusedSurface == nil)
    }

    @Test func escapeOnACardReachedFromTheBoardGoesBackToTheBoard() {
        let four = A.plan.steps[3]
        let message = A.message(73, .startBrief(A.brief("SessionBrain", step: four.id)))
        let (model, _) = A.page([message])
        model.takeBoard(row: four.id)
        _ = model.boardKey(.return)
        #expect(model.assistantCards.focused == A.record(message).id && model.assistantCards.focusOrigin == .board)
        _ = model.cardKey(.escape)
        #expect(model.board.hasKeyboard && model.board.selection == four.id && model.assistantCards.focusOrigin == .composer)
    }
}
