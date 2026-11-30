import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// A6: the goals board on the client. Edits show at once and go back when the Studio refuses
/// them; the host's board is the truth; nothing is asked of a host that does not serve it.
@MainActor
struct BoardStoreClientTests {
    typealias A = AssistantFixtures

    @Test func boardEditsApplyAtOnceAndRollBackOnAnError() throws {
        let (model, sent) = A.page([])
        let five = A.plan.steps[4]
        model.toggleStepDone(five)
        // On screen at once, before the host answers.
        #expect(model.board.goals[0].steps[4].manual == .done)
        #expect(A.sentWithoutBoard(sent) == [.setStep(id: five.id, status: .done)])
        // The host refuses it: the board is the host's again.
        model.apply(.failure(HostError(.refused, message: "no", subject: HostErrorSubject(request: "setStep", itemId: five.id.uuidString))))
        #expect(model.board.goals[0].steps[4].manual == .todo)
        // A mark the host's board shows is confirmed.
        model.toggleStepDone(five)
        model.apply(.goalUpdated(GoalWithSteps(goal: A.plan.goal, steps: A.plan.steps.map { $0.id == five.id ? $0.with(manual: .done) : $0 })))
        #expect(model.board.pending.isEmpty)
        // Another edit, confirmed by the host's goal: nothing waits once it shows the edit.
        model.toggleFollow(A.plan.goal)
        #expect(model.board.goals[0].goal.follows)
        #expect(model.board.pending.count == 1)
        model.apply(.goalUpdated(GoalWithSteps(goal: A.goal(follows: true), steps: A.plan.steps)))
        #expect(model.board.pending.isEmpty && model.board.goals[0].goal.follows)
        // A refusal of an edit nobody waits for, or from an older host without an item, changes nothing more.
        model.apply(.failure(HostError(.refused, message: "no", subject: HostErrorSubject(request: "followGoal", itemId: "x"))))
        #expect(model.board.goals[0].goal.follows)
    }

    @Test func everyEditKindShowsAtOnceAndIsConfirmedByTheHostsBoard() {
        let (model, sent) = A.page([])
        model.toggleGoalDone(A.plan.goal)
        #expect(model.board.goals[0].goal.status == .done)
        model.removeGoal(A.goalId)
        #expect(model.board.shownGoals.isEmpty)
        model.flushHeldAction()
        #expect(model.board.goals.isEmpty)
        #expect(A.sentWithoutBoard(sent) == [.saveGoal(A.goal(status: .done)), .removeGoal(id: A.goalId)])
        // The removal is shown by the host; the save of a goal that is gone leaves no ghost.
        model.apply(.goalRemoved(A.goalId))
        #expect(model.board.pending.isEmpty && model.board.goals.isEmpty)
        // A refusal that names no request and no item (an older host): every waiting edit goes.
        model.apply(.goalUpdated(A.plan))
        model.toggleFollow(A.goal())
        model.board.select(A.goalId)
        model.apply(.failure(HostError(.refused, message: "no", subject: HostErrorSubject(request: "followGoal"))))
        #expect(model.board.pending.isEmpty && model.board.selection == A.goalId)
        model.toggleFollow(A.goal())
        model.board.rollBack(request: nil, itemId: nil)
        #expect(model.board.pending.isEmpty && model.board.selection == A.goalId)
    }

    @Test func editsOfOneGoalAreConfirmedInOrderAndRolledBackByTheirKind() {
        let (model, _) = A.page([])
        // Two follows: the host's first answer confirms the first only; the second still shows.
        model.toggleFollow(A.goal())
        model.toggleFollow(A.goal(follows: true))
        model.apply(.goalUpdated(GoalWithSteps(goal: A.goal(follows: true), steps: A.plan.steps)))
        #expect(model.board.pending.count == 1 && !model.board.goals[0].goal.follows)
        model.apply(.goalUpdated(A.plan))
        #expect(model.board.pending.isEmpty)
        // A title, then a follow: the title's confirmation never puts the follow back.
        model.beginEditGoal(A.goal())
        model.updateGoalEditor("Ship it")
        model.commitGoalEditor()
        model.toggleFollow(A.goal("Ship it"))
        model.apply(.goalUpdated(GoalWithSteps(goal: A.goal("Ship it"), steps: A.plan.steps)))
        #expect(model.board.goals[0].goal.title == "Ship it" && model.board.goals[0].goal.follows)
        // The follow is refused: that edit goes, not the title (which the host showed) nor anything else.
        model.toggleGoalDone(model.board.goals[0].goal)
        model.apply(.failure(HostError(.refused, message: "no", subject: HostErrorSubject(request: "followGoal", itemId: A.goalId.uuidString))))
        #expect(!model.board.goals[0].goal.follows && model.board.goals[0].goal.status == .done)
        // Two marks of one step, the older refused: the newer stays.
        let step = A.plan.steps[4]
        model.toggleStepDone(step)
        model.toggleStepDone(step.with(manual: .done))
        model.apply(.failure(HostError(.refused, message: "no", subject: HostErrorSubject(request: "setStep", itemId: step.id.uuidString))))
        #expect(model.board.pending.count == 2 && model.board.goals[0].steps[4].manual == .todo)
        // A refusal of another kind for the same item takes nothing.
        model.apply(.failure(HostError(.refused, message: "no", subject: HostErrorSubject(request: "removeGoal", itemId: step.id.uuidString))))
        #expect(model.board.pending.count == 2)
    }

    @Test func aLostLinkDropsWhatWaits() {
        let (model, _) = A.page([])
        model.toggleFollow(A.goal())
        model.beginNewGoal()
        model.apply(.reconnecting(attempt: 1))
        #expect(model.board.pending.isEmpty && !model.board.goals[0].goal.follows && model.boardEditor == nil)
    }

    @Test func theTitleFieldGivesTheKeyboardBackToTheBoardOnItsGoal() {
        let (model, sent) = A.page([])
        model.leaveBoard()
        model.beginEditGoal(A.goal())
        model.cancelGoalEditor()
        #expect(model.board.hasKeyboard && model.board.selection == A.goalId)
        model.leaveBoard()
        model.beginNewGoal()
        model.updateGoalEditor("Cut cold start")
        model.commitGoalEditor()
        guard case .saveGoal(let goal)? = A.sentWithoutBoard(sent).last else {
            Issue.record("expected the new goal")
            return
        }
        #expect(model.board.hasKeyboard && model.board.selection == goal.id)
    }

    @Test func anotherProjectsPageShowsItsGoalsOnTheSameBoard() {
        let (model, sent) = A.page([], board: [A.plan, GoalWithSteps(goal: A.goal("Other", id: Fixtures.id(905), project: ProjectFixtures.other), steps: [])])
        model.takeBoard(row: A.goalId)
        model.toggleCollapsed(A.goalId)
        model.showBoard(projectPath: ProjectFixtures.other)
        #expect(model.board.shownGoals.map(\.goal.title) == ["Other"] && model.board.selection == nil && model.board.collapsed.isEmpty)
        model.showBoard(projectPath: ProjectFixtures.other)
        // The view of the old page goes after the new one came: the board stays open.
        model.openBoard(projectPath: A.path)
        model.closeBoard()
        #expect(model.board.hasLoaded && sent.all.filter { $0 == .openBoard }.count == 1)
        model.closeBoard()
        model.closeBoard()
        #expect(!model.board.hasLoaded && sent.all.filter { $0 == .closeBoard }.count == 1)
    }

    @Test func aNewGoalAndANewTitleAreTypedThenSaved() throws {
        let (model, sent) = A.page([])
        model.beginNewGoal()
        model.updateGoalEditor("   ")
        model.commitGoalEditor()
        #expect(model.boardEditor != nil && A.sentWithoutBoard(sent).isEmpty)
        model.updateGoalEditor(String(repeating: "x", count: BoardLimits.titleBytes * 2 + 1))
        #expect(model.boardEditor?.text == "   ")
        model.updateGoalEditor(String(repeating: "x", count: BoardLimits.titleBytes + 1))
        model.commitGoalEditor()
        #expect(model.boardEditor != nil && A.sentWithoutBoard(sent).isEmpty)
        model.updateGoalEditor("  Cut cold start  ")
        model.commitGoalEditor()
        guard case .saveGoal(let goal)? = A.sentWithoutBoard(sent).first else {
            Issue.record("expected a new goal")
            return
        }
        #expect(goal.title == "Cut cold start" && goal.projectPath == A.path && goal.status == .active && !goal.follows)
        #expect(model.board.shownGoals.map(\.goal.title) == ["Ship the Supervisor brain", "Cut cold start"])
        // A new title keeps the goal's revision; the same title sends nothing.
        model.beginEditGoal(A.plan.goal)
        model.commitGoalEditor()
        model.beginEditGoal(A.plan.goal)
        model.updateGoalEditor("Ship it")
        model.commitGoalEditor()
        #expect(A.sentWithoutBoard(sent).last == .saveGoal(A.goal("Ship it")))
        model.beginEditGoal(A.plan.goal)
        model.cancelGoalEditor()
        model.commitGoalEditor()
        #expect(model.boardEditor == nil && A.sentWithoutBoard(sent).count == 2)
    }

    @Test func nothingIsAskedOfAHostThatDoesNotServeTheBoard() {
        let model = Models.projectPage()
        let sent = SentMessages()
        model.onSend = { sent.record($0) }
        model.openBoard(projectPath: A.path)
        // One try of each board request: none is sent to a host that does not serve it.
        model.toggleStepDone(A.plan.steps[0])
        model.toggleGoalDone(A.goal())
        model.toggleFollow(A.goal())
        model.removeGoal(A.goalId)
        model.beginNewGoal()
        model.beginEditGoal(A.goal())
        #expect(!model.sendAssistant(.actOnProposal(id: A.goalId)) && !model.sendAssistant(.dismissProposalRecord(id: A.goalId)))
        #expect(!model.sendAssistant(.editNote(id: A.goalId, text: "x")) && !model.sendAssistant(.confirmNote(id: A.goalId)))
        #expect(sent.all.isEmpty && model.boardEditor == nil && !model.canEditBoard && model.board.pending.isEmpty)
        // A request that needs no feature still goes.
        #expect(model.sendAssistant(.listProjects) && sent.all == [.listProjects])
        sent.clear()
        // The host says it serves the board: the view that is open asks for it once.
        model.apply(hostFeatures: [.supervisorAssistant])
        model.apply(hostFeatures: [.supervisorAssistant])
        let board = { sent.all.filter { $0 == .openBoard || $0 == .closeBoard } }
        #expect(board() == [.openBoard])
        // A lost link forgets it was asked; the link back asks again; closing tells the host.
        model.apply(.reconnecting(attempt: 1))
        model.apply(.connected)
        #expect(board() == [.openBoard, .openBoard])
        model.closeBoard()
        model.closeBoard()
        #expect(board() == [.openBoard, .openBoard, .closeBoard])
        #expect(!model.board.hasLoaded)
    }

    @Test func theBoardsLimitsHold() {
        let store = GoalBoardStore()
        let goals = (0..<(GoalBoardStore.maxGoals + 5)).map { n in
            GoalWithSteps(goal: A.goal(id: Fixtures.id(5_000 + n)), steps: [])
        }
        _ = store.apply(.boardState(goals))
        #expect(store.confirmed.count == GoalBoardStore.maxGoals)
        _ = store.apply(.goalUpdated(GoalWithSteps(goal: A.goal(id: UUID()), steps: [])))
        #expect(store.confirmed.count == GoalBoardStore.maxGoals)
        #expect(!store.apply(.pong(nonce: 1)))
        for _ in 0..<GoalBoardStore.maxPending {
            #expect(store.begin(.followGoal(id: UUID(), on: true)))
        }
        #expect(!store.begin(.followGoal(id: UUID(), on: true)))
        store.reset()
        #expect(store.goals.isEmpty && !store.hasLoaded)
    }

    @Test func theNextStepIsDerivedAsTheHostDoes() {
        let plan = A.plan
        #expect(BoardProgress.next(in: plan.steps)?.id == plan.steps[3].id)
        #expect(BoardProgress.counts(plan).done == 2 && BoardProgress.counts(plan).total == 5)
        // A step whose dependency the plan does not hold is never next.
        let orphan = A.step(9, dependsOn: [UUID()])
        #expect(BoardProgress.next(in: [orphan]) == nil)
    }
}
