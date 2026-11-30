import AppKit
import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// The goals board as drawn: while it loads, with a new goal's field, every state of a goal's
/// row, and its handlers (a click, the keyboard coming and going, another project's page).
@MainActor
@Suite(.timeLimit(.minutes(15))) struct BoardViewTests {
    typealias A = AssistantFixtures

    /// Lays `view` out once, offscreen, so its body runs.
    func render(_ view: some View, size: CGSize = CGSize(width: 640, height: 600)) {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        host.frame = CGRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        _ = host.fittingSize
    }

    @Test func aBoardStillLoadingSaysSoAndANewGoalGetsItsField() throws {
        let model = Models.projectPage()
        model.apply(hostFeatures: [.supervisorAssistant, .assistantEdits])
        let sent = SentMessages()
        model.onSend = { sent.record($0) }
        render(BoardView(model: model, projectPath: A.path))
        #expect(!model.board.hasLoaded && sent.all.contains(.openBoard))
        // A new goal's title field shows above the goals, bound to the editor.
        model.apply(.boardState([A.plan]))
        model.beginNewGoal()
        render(BoardView(model: model, projectPath: A.path))
        let field = GoalTitleField(model: model)
        field.text.wrappedValue = "Ship the release"
        #expect(model.boardEditor?.text == "Ship the release" && field.text.wrappedValue == "Ship the release")
        field.takeFocus()
        model.cancelGoalEditor()
        #expect(field.text.wrappedValue.isEmpty && model.boardEditor == nil)
    }

    @Test func theBoardsHandlersMoveTheKeyboardAndFollowTheProject() {
        let (model, _) = A.page([])
        let view = BoardView(model: model, projectPath: A.path)
        let step = A.plan.steps[3]
        view.take(step.id)
        #expect(model.board.hasKeyboard && model.board.selection == step.id)
        view.focusMoved(true, false)
        #expect(!model.board.hasKeyboard)
        view.focusMoved(false, true)
        #expect(model.board.hasKeyboard)
        view.blurred()
        #expect(!model.board.hasKeyboard)
        // Another project's page in the same place: that project's goals, nothing selected.
        view.projectChanged(A.path, SupervisorPageFixtures.otherProject)
        #expect(model.board.projectPath == SupervisorPageFixtures.otherProject && model.board.selection == nil)
    }

    @Test func aGoalsRowDrawsEachStateAndAClickNamesIt() {
        let (model, _) = A.page([])
        model.apply(hostFeatures: [.supervisorAssistant, .assistantEdits, .grants])
        model.apply(.grants(GrantsState(enabled: true, live: [], sessions: [])))
        var tapped: [UUID] = []
        for status in [Goal.Status.active, .paused, .done] {
            let plan = GoalWithSteps(goal: A.goal(follows: status == .done, status: status), steps: A.plan.steps)
            let row = GoalRow(model: model, plan: plan, isSelected: status == .active, onTap: { tapped.append($0) })
            render(row, size: CGSize(width: 520, height: 40))
            row.tap()
        }
        #expect(tapped == [A.goalId, A.goalId, A.goalId])
        // The goal being renamed is its title field instead.
        model.beginEditGoal(A.plan.goal)
        render(GoalRow(model: model, plan: A.plan, isSelected: true, onTap: { _ in }), size: CGSize(width: 520, height: 40))
        #expect(GoalTitleField(model: model).text.wrappedValue == A.plan.goal.title)
    }

    @Test func aStepsRowNamesItsStepOnAClick() {
        let (model, _) = A.page([])
        var tapped: UUID?
        let step = A.plan.steps[1]
        let row = StepRow(model: model, step: step, number: 2, isNext: false, isSelected: true, onTap: { tapped = $0 })
        render(row, size: CGSize(width: 520, height: 30))
        row.tap()
        #expect(tapped == step.id)
    }

    @Test func aHelpTextsKeyIsInBracketsOrLeftOut() {
        #expect(ShortcutCatalog.helpSuffix("X") == " (X)")
        #expect(ShortcutCatalog.helpSuffix(nil).isEmpty)
        #expect(GoalRow.followHelp(A.goal()).hasSuffix(ShortcutCatalog.helpSuffix(AssistantKeys.hint(for: .toggleFollow, in: .board))))
        // An intent with no key in a scope reads as the fallback given.
        #expect(AssistantKeys.hint(for: .revokeAllGrants, in: .board) == nil)
        #expect(AssistantKeys.hint(for: .revokeAllGrants, in: .board, or: "none") == "none")
        #expect(AppModel.stopHint == AssistantKeys.hint(for: .cancel, in: .thread))
    }
}
