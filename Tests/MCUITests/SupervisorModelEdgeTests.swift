import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// The Supervisor's client models at their edges: hostile or duplicate ids, a link that goes
/// while Touch ID is asked, a board that changes under an edit, and cards that fail closed.
@MainActor
@Suite(.timeLimit(.minutes(15))) struct SupervisorModelEdgeTests {
    typealias A = AssistantFixtures

    // MARK: The board

    @Test func aDoneGoalIsActiveAgainAndAnOfflineRemovalPutsItBack() {
        let (model, sent) = A.page([])
        sent.clear()
        let done = A.goal(status: .done)
        model.toggleGoalDone(done)
        #expect(A.sentWithoutBoard(sent) == [.saveGoal(done.with(status: .active))])
        model.apply(.reconnecting(attempt: 1))
        model.sendGoalRemoval(A.goalId)
        #expect(model.toast?.message == AppModel.goalNotRemovedMessage)
        #expect(model.board.shownGoals.contains { $0.id == A.goalId })
    }

    @Test func returnOnAStepWithALiveSessionOpensItOnTheProjectsPage() throws {
        let (model, _) = A.page([])
        let step = A.plan.steps[1]
        let session = SessionInfo(id: "s-2", name: "atelier", projectPath: A.path, status: .working, lastActivity: Fixtures.ago(5), task: nil)
        model.apply(.event(seq: 5, .snapshot(sessions: [session], pending: [])))
        model.takeBoard(row: step.id)
        #expect(model.isShowingProject)
        model.openSelectedStep()
        #expect(model.selection.sessionId == "s-2")
    }

    @Test func onlyABriefsRecordNamesAStepsBrief() {
        let plan = A.message(1, .savePlan(SupervisorCardTests.longPlan(steps: 2)))
        let (model, _) = A.page([plan])
        #expect(model.openBrief(for: A.plan.steps[3].id) == nil)
        #expect(AppModel.briefs(of: .unknown) == nil)
    }

    @Test func boardEditsReadAsTheHostWillShowThem() {
        let goal = A.goal()
        let other = A.goal("Other", id: Fixtures.id(903))
        let goals = [GoalWithSteps(goal: goal, steps: []), GoalWithSteps(goal: other, steps: [])]
        // A save of a goal the board lacks changes nothing unless it creates it.
        let ghost = A.goal("Ghost", id: Fixtures.id(904))
        #expect(BoardEdit.saveGoal(ghost, changes: .title).applied(to: goals) == goals)
        #expect(BoardEdit.saveGoal(ghost, changes: .created).applied(to: goals).count == 3)
        // Duplicate ids from a hostile list: the first of each moves.
        let twice = goals + [GoalWithSteps(goal: goal.with(title: "Twin"), steps: [])]
        #expect(BoardEdit.reordered(twice, [other.id, goal.id]).map(\.goal.title) == ["Other", "Ship the Supervisor brain", "Twin"])
        // A title and a status change is shown once both are.
        let both = BoardEdit.saveGoal(goal.with(title: "New", status: .paused), changes: [.title, .status])
        #expect(!both.isReflected(in: [GoalWithSteps(goal: goal.with(title: "New"), steps: [])]))
        #expect(both.isReflected(in: [GoalWithSteps(goal: goal.with(title: "New", status: .paused), steps: [])]))
        #expect(BoardEdit.removeGoal(goal.id).isReflected(in: [goals[1]]) && !BoardEdit.removeGoal(goal.id).isReflected(in: goals))
    }

    @Test func aSecondEditWaitsForTheFirstAndARefusalNamesItsItem() {
        let store = GoalBoardStore()
        let goal = A.goal()
        #expect(store.apply(.boardState([GoalWithSteps(goal: goal, steps: [])])))
        #expect(store.begin(.followGoal(id: goal.id, on: true)))
        #expect(store.begin(.saveGoal(goal.with(title: "Renamed"), changes: .title)))
        // The host shows the title but not yet the follow: both wait, in order.
        #expect(store.apply(.goalUpdated(GoalWithSteps(goal: goal.with(title: "Renamed"), steps: []))))
        #expect(store.pending.count == 2)
        // A refusal naming only the item takes that item's oldest edit.
        store.rollBack(request: nil, itemId: goal.id.uuidString)
        #expect(store.pending == [.saveGoal(goal.with(title: "Renamed"), changes: .title)])
        // One naming only the request takes that request's oldest edit.
        store.rollBack(request: RequestName.saveGoal, itemId: nil)
        #expect(store.pending.isEmpty)
        #expect(store.selectedStep == nil)
    }

    // MARK: Cards

    @Test func cardsAreOnlyMadeOfWhatTheyCanShow() {
        #expect(AssistantCardKind(.startBriefs([]), board: [], notes: [], brief: { BriefCardModel($1) }) == nil)
        let five = (0...BoardLimits.batch).map { A.brief("B\($0)") }
        #expect(AssistantCardKind(.startBriefs(five), board: [], notes: [], brief: { BriefCardModel($1) }) == nil)
        #expect(AssistantCardKind(.saveNote(projectPath: A.path, text: ""), board: [], notes: [], brief: { BriefCardModel($1) }) == nil)
        #expect(!AssistantCardKind.isCard(.startBriefs([])) && AssistantCardKind.isCard(.startBriefs([A.brief("One")])))
        #expect(!AssistantCardKind.isCard(.unknown))
        // A current plan with a duplicated step id numbers the first.
        let step = A.step(1)
        let current = GoalWithSteps(goal: A.goal(), steps: [step, step])
        let draft = PlanDraft(goalId: A.goalId, goalTitle: "G", projectPath: A.path,
                              steps: [DraftStep(stepId: step.id, title: "Step 1", workflow: .implement)], baseRevision: 3)
        #expect(GoalPlanCardModel(draft, current: current).rows.count == 1)
    }

    @Test func aRetirementOrANoteActsOnlyOnTextShownWhole() throws {
        let note = SupervisorNote(id: Fixtures.id(990), projectPath: A.path, text: "Tests run with make test.", createdAt: Fixtures.ago(9_000))
        let retire = A.message(4, .retireNote(noteId: note.id, reason: "Gone.", replacement: "Tests run with swift test."))
        let save = A.message(5, .saveNote(projectPath: A.path, text: "We ship on Fridays.", kind: .decision, reason: nil, scope: .project))
        let drop = A.message(6, .retireNote(noteId: note.id, reason: "Gone.", replacement: nil))
        let (model, _) = A.page([retire, save, drop])
        model.apply(.projectState(ProjectFixtures.state(thread: [retire, save, drop], notes: [note])))
        // Retiring a note this client holds needs no text opened.
        guard case .retire(let dropCard)? = model.assistantCard(messageId: drop.id, action: drop.action) else {
            Issue.record("expected the retirement")
            return
        }
        #expect(model.canAct(.retire(dropCard), id: try #require(model.proposalRecord(messageId: drop.id)).id))
        let retireRecord = try #require(model.proposalRecord(messageId: retire.id))
        let saveRecord = try #require(model.proposalRecord(messageId: save.id))
        guard case .retire(let card)? = model.assistantCard(messageId: retire.id, action: retire.action),
              case .note(let noteCard)? = model.assistantCard(messageId: save.id, action: save.action) else {
            Issue.record("expected the cards")
            return
        }
        model.openPayload(retireRecord.id)
        model.openPayload(saveRecord.id)
        #expect(model.canAct(.retire(card), id: retireRecord.id) && model.canAct(.note(noteCard), id: saveRecord.id))
    }

    @Test func aClosedRecordsCardIsNotWalked() throws {
        let open = A.message(1, .startBrief(A.brief("One")))
        let done = A.message(2, .startBrief(A.brief("Two")))
        let (model, _) = A.page([open, done], states: [.open, .done])
        #expect(model.cardIds(on: .project) == [try #require(model.proposalRecord(messageId: open.id)).id])
    }

    // MARK: Briefs and batches

    @Test func aBriefSheetIsKnownByItsProposal() {
        let draft = BriefSheetDraft(proposalId: Fixtures.id(1), brief: A.brief("One"))
        #expect(draft.id == Fixtures.id(1))
    }

    @Test(.timeLimit(.minutes(1))) func aBatchSignedAfterTheLinkWentIsRefusedAndFreed() async throws {
        let signer = HeldSigner()
        let batch = A.message(3, .startBriefs([A.brief("One"), A.brief("Two")]))
        let (model, sent) = A.page([batch])
        model.presenceSigner = signer
        let record = try #require(model.proposalRecord(messageId: batch.id))
        model.openPayload(record.id, row: 0)
        model.openPayload(record.id, row: 1)
        sent.clear()
        model.actOnCard(record.id)
        #expect(await waitUntil { signer.prompts == 1 })
        model.apply(.reconnecting(attempt: 1))
        signer.release()
        await confirmed(model)
        #expect(A.sentWithoutBoard(sent).isEmpty && !model.assistantCards.sending.contains(record.id))
    }

    @Test(.timeLimit(.minutes(1))) func aDeclinedStartOfOneBriefFreesTheCardAndClosesItsSheet() async throws {
        let signer = FakePresenceSigner()
        signer.declines = true
        let brief = A.message(2, .startBrief(A.brief("SessionBrain")))
        let (model, sent) = A.page([brief], signer: signer)
        let record = try #require(model.proposalRecord(messageId: brief.id))
        model.openBriefSheet(record.id)
        model.actOnCard(record.id)
        #expect(sent.all.contains(.actOnProposal(id: record.id)))
        model.apply(.newSessionDraft(projectPath: A.path, prompt: "Carry out the step with care.", brief: A.brief("SessionBrain"),
                                     origin: StartOrigin(proposal: record.id, brief: 0)))
        await confirmed(model)
        #expect(!model.assistantCards.sending.contains(record.id) && model.assistantCards.briefSheet == nil)
        #expect(!sent.all.contains { if case .startSession = $0 { true } else { false } })
    }

    @Test func anEditedSheetIsNotSentWhileItsCardIsSending() throws {
        let brief = A.message(2, .startBrief(A.brief("SessionBrain")))
        let (model, sent) = A.page([brief])
        let record = try #require(model.proposalRecord(messageId: brief.id))
        model.openBriefSheet(record.id)
        var edited = try #require(model.assistantCards.briefSheet)
        edited.title = "SessionBrain, smaller"
        model.updateBriefSheet(edited)
        // The card is already sending (a click a moment before): the edit waits.
        model.assistantCards.sending.insert(record.id)
        sent.clear()
        model.startBriefSheet()
        #expect(sent.all.isEmpty && model.assistantCards.briefSheet?.submitting == false)
    }

    // MARK: Controls

    @Test func aControlsCommandIsSignedOnlyWhenItNeedsPresence() {
        #expect(AppModel.commandStatement(.compact(instructions: nil), "s-1") == nil)
        let rewind = SessionCommand.rewindFiles(itemId: "i-1", dryRun: false)
        #expect(AppModel.commandStatement(rewind, "s-1") == .command(sessionId: "s-1", command: rewind))
    }

    @Test func aModelChangeOfAnUnlistedCurrentModelUsesTheAgentsEfforts() {
        let sent = SentMessages()
        let model = SessionControlFixtures.model(sent: sent)
        model.apply(.sessionLifecycle(AgentFixtures.lifecycle(SessionControlFixtures.idle, model: "retired-model", effort: "medium")))
        let proposal = SessionControlFixtures.proposal(.setModel(model: nil, effort: "high"), session: SessionControlFixtures.idle)
        #expect(model.controlAvailability(proposal) != .unavailable(AppModel.controlUnlistedModel))
    }

    // MARK: Threads and the palette

    @Test func aDeltaOrActivityOfAThreadNotShownIsDropped() {
        let (model, _) = A.page([])
        model.applyThreadDelta(thread: "/Users/me/code/elsewhere", messageId: Fixtures.id(1), offset: 0, text: "Hi")
        model.applyThreadActivity(thread: "/Users/me/code/elsewhere", messageId: Fixtures.id(1), activity: .ended)
        #expect(model.threadStreams.draft(for: "/Users/me/code/elsewhere") == nil)
    }

    @Test func aDraftPastItsLimitWaitsForTheWholeReply() {
        let draft = ThreadDraftModel(id: Fixtures.id(1), text: "")
        draft.apply(offset: 0, text: String(repeating: "x", count: ThreadStreamWire.maxDraftBytes + 1))
        #expect(draft.isWaiting && draft.text.isEmpty)
    }

    @Test func aHostWithoutTheAssistantListsOnlyTheBasicRows() {
        let basic = SupervisorPaletteRows.rows(hostServesAssistant: false)
        #expect(!basic.isEmpty && basic.count < SupervisorPaletteRows.all.count)
        #expect(basic.allSatisfy { if case .supervisor(let kind) = $0.action { !kind.needsAssistant } else { false } })
    }

    @Test func aFinishedGoalsContextNamesNoNextStep() {
        let steps = [A.step(1, manual: .done), A.step(2, manual: .done)]
        let context = SupervisorContextBuilder.goals([GoalWithSteps(goal: A.goal(), steps: steps)])
        #expect(context.excerpt.contains("2 / 2") && !context.excerpt.contains("next:"))
    }
}
